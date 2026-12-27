// Service Worker: يخزّن واجهة التطبيق ومكتباتها ليفتح بسرعة وبدون إنترنت، ولا يخزّن أي طلب إلى Supabase،
// ويعرض الإشعارات التي يرسلها الخادم.
// عند تغيير أي ملف من هذه القائمة ارفع رقم النسخة ليحمّل الهاتف الملفات الجديدة.
const CACHE = 'attendance-v8';
const SHELL = [
  'index.html',
  'privacy.html',
  'manifest.json',
  'icon.svg',
  'icon-192.png',
  'icon-512.png',
  'icon-maskable-512.png',
  'apple-touch-icon.png',
  'badge-96.png',
];

self.addEventListener('install', event => {
  event.waitUntil(caches.open(CACHE).then(cache => cache.addAll(SHELL)));
  self.skipWaiting();
});

self.addEventListener('activate', event => {
  // نحذف النسخ القديمة حتى لا تتراكم الملفات على الهاتف
  event.waitUntil(
    caches.keys()
      .then(keys => Promise.all(keys.filter(k => k !== CACHE).map(k => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

// مكتبات الواجهة من jsDelivr تُخزَّن أيضاً ليفتح التطبيق بدون إنترنت
const CDN = 'https://cdn.jsdelivr.net/';

self.addEventListener('fetch', event => {
  const req = event.request;
  const url = new URL(req.url);
  const sameOrigin = url.origin === self.location.origin;
  // نتعامل فقط مع ملفات الموقع نفسه ومكتبات CDN، وليس مع Supabase
  if (req.method !== 'GET' || (!sameOrigin && !req.url.startsWith(CDN))) return;
  event.respondWith(
    fetch(req)
      .then(response => {
        // نحفظ كل رد ناجح ليبقى أحدث نسخة متاحة بدون إنترنت (ردود CDN قد تكون opaque)
        if (response.ok || response.type === 'opaque') {
          const copy = response.clone();
          caches.open(CACHE).then(cache => cache.put(req, copy)).catch(() => {});
        }
        return response;
      })
      .catch(() =>
        // ignoreSearch: حتى يطابق index.html?source=pwa نسخة index.html
        caches.match(req, { ignoreSearch: sameOrigin }).then(cached => {
          if (cached) return cached;
          // فتح التطبيق من "/" أو أي صفحة بدون إنترنت يعرض index.html
          if (sameOrigin && req.mode === 'navigate') return caches.match('index.html');
          return Response.error();
        })
      )
  );
});

// ---------- الإشعارات ----------
// المحتوى يصل مشفّراً من الخادم: { title, body, url, tag, kind, lang }
self.addEventListener('push', event => {
  let d = {};
  try {
    d = event.data ? event.data.json() : {};
  } catch (_) {
    d = { body: event.data ? event.data.text() : '' };
  }
  event.waitUntil((async () => {
    await self.registration.showNotification(d.title || 'تشغيل كوفي درب', {
      body: d.body || '',
      icon: 'icon-192.png',
      badge: 'badge-96.png',
      tag: d.tag || undefined,
      renotify: !!d.tag,
      lang: d.lang || 'ar',
      dir: d.lang === 'ar' || !d.lang ? 'rtl' : 'auto',
      data: { url: d.url || 'index.html' },
    });
    // إن كان التطبيق مفتوحاً يحدّث التعاميم أو المهام فوراً
    const wins = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    wins.forEach(c => c.postMessage({ type: 'push', kind: d.kind }));
  })());
});

// الضغط على الإشعار: يفتح التطبيق (أو يعيده للواجهة) على التعاميم أو المهام
self.addEventListener('notificationclick', event => {
  event.notification.close();
  const target = new URL((event.notification.data && event.notification.data.url) || 'index.html', self.registration.scope);
  event.waitUntil((async () => {
    const wins = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    const win = wins.find(c => c.url.startsWith(self.registration.scope));
    if (win) {
      await win.focus().catch(() => {});
      win.postMessage({ type: 'open', hash: target.hash });
      return;
    }
    await self.clients.openWindow(target.href);
  })());
});
