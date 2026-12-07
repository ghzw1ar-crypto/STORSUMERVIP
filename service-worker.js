const CACHE = 'sumer-rest-pwa-v11';

const SHELL = [
  './',
  './index.html',
  './inventory-count.html',
  './operations-test.html',
  './purchase-list.html',
  './fonts/arabic.css',
  './icons/ui.svg',
  './icons/ui.svg?v=theme',
  './icons/ui.css',
  './theme.css',
  './theme.js',
  './fonts/IBMPlexSansArabic-Regular.woff2',
  './manifest.json',
  './icons/icon-192.png',
  './icons/icon-512.png',
  './icons/icon-180.png'
];

self.addEventListener('install', event => {
  event.waitUntil(
    caches.open(CACHE)
      .then(cache => cache.addAll(SHELL))
      .then(() => self.skipWaiting())
  );
});

self.addEventListener('activate', event => {
  event.waitUntil(
    caches.keys()
      .then(keys =>
        Promise.all(
          keys
            .filter(key => key !== CACHE)
            .map(key => caches.delete(key))
        )
      )
      .then(() => self.clients.claim())
  );
});

self.addEventListener('fetch', event => {
  const req = event.request;
  const url = new URL(req.url);

  // لا نخزن Supabase/API/auth
  if (
    url.pathname.includes('/rest/') ||
    url.pathname.includes('/auth/') ||
    url.hostname.includes('supabase.co')
  ) {
    return;
  }

  if (req.method !== 'GET') return;

  // جلب صفحات التطبيق من الشبكة أولاً
  const page = url.pathname.split('/').pop();
  const appPage =
    url.origin === self.location.origin &&
    (['index.html','inventory-count.html','operations-test.html','purchase-list.html'].includes(page) ||
      url.pathname.endsWith('/STORSUMERVIP/') || page === 'STORSUMERVIP');

  if (appPage) {
    event.respondWith(
      fetch(req, { cache: 'no-store' })
        .then(response => {
          if (response.ok) {
            const copy = response.clone();
            caches.open(CACHE).then(cache => cache.put(req, copy));
          }
          return response;
        })
        .catch(() =>
          caches.match(req).then(
            cached => cached || caches.match(page.endsWith('.html') ? './' + page : './index.html')
          )
        )
    );
    return;
  }

  // باقي الملفات: الكاش أولاً ثم الشبكة
  event.respondWith(
    caches.match(req).then(cached =>
      cached ||
      fetch(req).then(response => {
        if (response.ok && url.origin === self.location.origin) {
          const copy = response.clone();
          caches.open(CACHE).then(cache => cache.put(req, copy));
        }
        return response;
      }).catch(() => caches.match('./index.html'))
    )
  );
});
