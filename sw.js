// Service Worker: يخزّن واجهة التطبيق ليفتح بسرعة، ولا يخزّن أي طلب إلى Supabase
const CACHE = 'attendance-v1';
const SHELL = ['index.html', 'manifest.json', 'icon.svg'];

self.addEventListener('install', event => {
  event.waitUntil(caches.open(CACHE).then(cache => cache.addAll(SHELL)));
  self.skipWaiting();
});

self.addEventListener('activate', event => {
  event.waitUntil(self.clients.claim());
});

self.addEventListener('fetch', event => {
  const url = new URL(event.request.url);
  // نتعامل فقط مع ملفات الموقع نفسه، وليس مع Supabase أو مكتبات CDN
  if (event.request.method !== 'GET' || url.origin !== self.location.origin) return;
  event.respondWith(
    fetch(event.request).catch(() => caches.match(event.request))
  );
});
