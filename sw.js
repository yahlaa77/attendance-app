// Service Worker: يخزّن واجهة التطبيق ليفتح بسرعة، ولا يخزّن أي طلب إلى Supabase
// عند تغيير أي ملف من هذه القائمة ارفع رقم النسخة ليحمّل الهاتف الملفات الجديدة.
const CACHE = 'attendance-v3';
const SHELL = [
  'index.html',
  'privacy.html',
  'manifest.json',
  'icon.svg',
  'icon-192.png',
  'icon-512.png',
  'icon-maskable-512.png',
  'apple-touch-icon.png',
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

self.addEventListener('fetch', event => {
  const url = new URL(event.request.url);
  // نتعامل فقط مع ملفات الموقع نفسه، وليس مع Supabase أو مكتبات CDN
  if (event.request.method !== 'GET' || url.origin !== self.location.origin) return;
  event.respondWith(
    fetch(event.request).catch(() => caches.match(event.request))
  );
});
