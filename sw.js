const cacheName = 'rmp-v3-' + self.registration.scope;
const catalogUrl = new URL('produtos.json', self.registration.scope).href;

self.addEventListener('install', event => {
  event.waitUntil((async () => {
    const cache = await caches.open(cacheName);
    await cache.addAll(['./', 'index.html', 'config.js', 'manifest.json', 'img/campanha-rubi.jpg', 'img/presenca.jpg', 'img/presenca-mobile.jpg', 'icons/icon-192.png', 'icons/icon-512.png', catalogUrl]);
    const catalog = await (await cache.match(catalogUrl)).json();
    const photos = catalog.products.map(product => product.img).filter(path => path?.startsWith('img/'));
    await cache.addAll([...new Set(photos)]);
    await self.skipWaiting();
  })());
});

self.addEventListener('activate', event => {
  event.waitUntil((async () => {
    await caches.delete('rmp-v1');
    await caches.delete('rmp-v2-' + self.registration.scope);
    await self.clients.claim();
  })());
});

self.addEventListener('fetch', event => {
  const request = event.request;
  if (request.method !== 'GET' || !request.url.startsWith(self.registration.scope)) return;
  event.respondWith((async () => {
    const cache = await caches.open(cacheName);
    try {
      const response = await fetch(request);
      if (response.ok) await cache.put(request, response.clone());
      return response;
    } catch {
      const cached = await cache.match(request);
      if (cached) return cached;
      if (request.mode === 'navigate') return await cache.match('index.html') || Response.error();
      return Response.error();
    }
  })());
});
