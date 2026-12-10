// @ts-nocheck
// دالة push لتطبيق تشغيل كوفي درب: إشعارات Web Push بدون مكتبات تشفير خارجية
import { createClient } from 'npm:@supabase/supabase-js@2';


const enc = new TextEncoder();

function b64u(bytes) {
  let s = '';
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function unb64u(str) {
  const s = str.replace(/-/g, '+').replace(/_/g, '/');
  const bin = atob(s + '='.repeat((4 - (s.length % 4)) % 4));
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function concat(...parts) {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let o = 0;
  for (const p of parts) { out.set(p, o); o += p.length; }
  return out;
}

async function hkdf(salt, ikm, info, length) {
  const key = await crypto.subtle.importKey('raw', ikm, 'HKDF', false, ['deriveBits']);
  const bits = await crypto.subtle.deriveBits({ name: 'HKDF', hash: 'SHA-256', salt, info }, key, length * 8);
  return new Uint8Array(bits);
}

// مفتاح P-256 خاص بصيغة JWK من النقطة العامة (65 بايت) والعدد الخاص (32 بايت)
function jwkFromRaw(publicRaw, privateRaw) {
  return {
    kty: 'EC', crv: 'P-256',
    x: b64u(publicRaw.slice(1, 33)), y: b64u(publicRaw.slice(33, 65)),
    ...(privateRaw ? { d: b64u(privateRaw) } : {}),
    ext: true,
  };
}

// ---------- مفاتيح VAPID ----------
async function generateVapidKeys() {
  const pair = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, ['sign', 'verify']);
  const publicRaw = new Uint8Array(await crypto.subtle.exportKey('raw', pair.publicKey));
  const privateJwk = await crypto.subtle.exportKey('jwk', pair.privateKey);
  return { publicKey: b64u(publicRaw), privateJwk };
}

function importVapidPrivate(privateJwk) {
  const { kty, crv, x, y, d } = privateJwk;
  return crypto.subtle.importKey('jwk', { kty, crv, x, y, d, ext: true }, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign']);
}

// ترويسة Authorization لخدمة الإشعارات: توقيع JWT صالح 12 ساعة لأصل الرابط
async function vapidAuthorization(endpoint, publicKeyB64u, privateKey, subject, nowSec = Math.floor(Date.now() / 1000)) {
  const aud = new URL(endpoint).origin;
  const header = b64u(enc.encode(JSON.stringify({ typ: 'JWT', alg: 'ES256' })));
  const claims = b64u(enc.encode(JSON.stringify({ aud, exp: nowSec + 12 * 3600, sub: subject })));
  const unsigned = `${header}.${claims}`;
  const sig = new Uint8Array(await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, privateKey, enc.encode(unsigned)));
  return `vapid t=${unsigned}.${b64u(sig)}, k=${publicKeyB64u}`;
}

// ---------- تشفير المحتوى (aes128gcm) ----------
// test: لتمرير salt ومفتاح المرسل الثابتين من متجهات الاختبار في RFC 8291
async function encryptPayload(plaintext, p256dhB64u, authB64u, test = null) {
  const uaPublic = unb64u(p256dhB64u);
  const authSecret = unb64u(authB64u);
  if (uaPublic.length !== 65 || uaPublic[0] !== 4) throw new Error('bad p256dh');
  if (authSecret.length < 16) throw new Error('bad auth');

  let asPrivate, asPublic;
  if (test) {
    asPublic = unb64u(test.asPublic);
    asPrivate = await crypto.subtle.importKey('jwk', jwkFromRaw(asPublic, unb64u(test.asPrivate)),
      { name: 'ECDH', namedCurve: 'P-256' }, false, ['deriveBits']);
  } else {
    const pair = await crypto.subtle.generateKey({ name: 'ECDH', namedCurve: 'P-256' }, true, ['deriveBits']);
    asPrivate = pair.privateKey;
    asPublic = new Uint8Array(await crypto.subtle.exportKey('raw', pair.publicKey));
  }
  const uaKey = await crypto.subtle.importKey('raw', uaPublic, { name: 'ECDH', namedCurve: 'P-256' }, false, []);
  const ecdhSecret = new Uint8Array(await crypto.subtle.deriveBits({ name: 'ECDH', public: uaKey }, asPrivate, 256));

  const keyInfo = concat(enc.encode('WebPush: info\0'), uaPublic, asPublic);
  const ikm = await hkdf(authSecret, ecdhSecret, keyInfo, 32);
  const salt = test ? unb64u(test.salt) : crypto.getRandomValues(new Uint8Array(16));
  const cek = await hkdf(salt, ikm, enc.encode('Content-Encoding: aes128gcm\0'), 16);
  const nonce = await hkdf(salt, ikm, enc.encode('Content-Encoding: nonce\0'), 12);

  const data = typeof plaintext === 'string' ? enc.encode(plaintext) : plaintext;
  const padded = concat(data, new Uint8Array([2]));      // 0x02: آخر سجل، بلا حشو
  const aesKey = await crypto.subtle.importKey('raw', cek, 'AES-GCM', false, ['encrypt']);
  const cipher = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv: nonce }, aesKey, padded));

  const rs = 4096;
  const header = concat(salt, new Uint8Array([rs >>> 24, (rs >>> 16) & 255, (rs >>> 8) & 255, rs & 255, asPublic.length]), asPublic);
  return concat(header, cipher);
}

// إرسال إشعار واحد. يعيد رمز حالة HTTP (0 عند فشل الاتصال)
async function sendWebPush(sub, payload, vapid, opts = {}) {
  const body = await encryptPayload(payload, sub.p256dh, sub.auth);
  const authorization = await vapidAuthorization(sub.endpoint, vapid.publicKey, vapid.privateKey, vapid.subject);
  const headers = {
    Authorization: authorization,
    'Content-Encoding': 'aes128gcm',
    'Content-Type': 'application/octet-stream',
    TTL: String(opts.ttl ?? 86400),
    Urgency: opts.urgency || 'high',
  };
  if (opts.topic) headers.Topic = opts.topic;
  try {
    const res = await fetch(sub.endpoint, { method: 'POST', headers, body, signal: AbortSignal.timeout(15000) });
    await res.body?.cancel().catch(() => {});
    return res.status;
  } catch (_) {
    return 0;
  }
}

// ---------- دالة الخادم ----------
// GET: يعيد مفتاح VAPID العام (ويولّد المفتاحين أول مرة ويحفظهما في قاعدة البيانات)
// POST: يرسل الإشعارات المنتظرة في push_outbox. تستدعيه قاعدة البيانات عبر pg_net.
// لا يحتاج تسجيل دخول: لا يقبل أي محتوى من الطلب، ولا يرسل إلا ما في قاعدة البيانات.

const SUBJECT = 'https://yahlaa77.github.io/attendance-app/';
const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
};

function adminKey() {
  try {
    const keys = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') ?? '{}');
    if (keys.default) return keys.default;
  } catch (_) { /* المفاتيح القديمة */ }
  return Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
}

const db = createClient(Deno.env.get('SUPABASE_URL'), adminKey(), {
  auth: { persistSession: false, autoRefreshToken: false },
});

let vapidCache = null;
async function vapid() {
  if (vapidCache) return vapidCache;
  let { data, error } = await db.rpc('push_get_keys');
  if (error) throw error;
  if (!data) {
    const k = await generateVapidKeys();
    ({ data, error } = await db.rpc('push_set_keys', { p_public: k.publicKey, p_private: k.privateJwk }));
    if (error) throw error;
  }
  vapidCache = { publicKey: data.public_key, privateKey: await importVapidPrivate(data.private_jwk), subject: SUBJECT };
  return vapidCache;
}

async function flush() {
  const v = await vapid();
  let sent = 0, failed = 0;
  for (let round = 0; round < 10; round++) {
    const { data: rows, error } = await db.rpc('push_claim', { p_limit: 50 });
    if (error) throw error;
    if (!rows || !rows.length) break;
    const results = await Promise.all(rows.map(async r => {
      const st = await sendWebPush(r, r.payload, v, { ttl: r.ttl, urgency: 'high' });
      if (st >= 200 && st < 300) sent++; else failed++;
      return { m: r.message_id, s: r.subscription_id, st };
    }));
    const done = await db.rpc('push_done', { p_results: results });
    if (done.error) throw done.error;
  }
  return { sent, failed };
}

Deno.serve(async req => {
  if (req.method === 'OPTIONS') return new Response(null, { headers: CORS });
  try {
    if (req.method === 'GET') {
      const v = await vapid();
      return Response.json({ publicKey: v.publicKey }, { headers: { ...CORS, 'Cache-Control': 'public, max-age=300' } });
    }
    if (req.method === 'POST') return Response.json(await flush(), { headers: CORS });
    return new Response('Method not allowed', { status: 405, headers: CORS });
  } catch (e) {
    console.error(e);
    return Response.json({ error: String((e && e.message) || e) }, { status: 500, headers: CORS });
  }
});
