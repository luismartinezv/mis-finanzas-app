// La app abre sin conexión. Los datos nunca pasan por aquí: los guarda nube.js.
const V='mf-12',BASE=['./','config.js','nube.js','manifest.webmanifest','icono-192.png','apple-touch-icon.png'];
self.addEventListener('install',e=>e.waitUntil(caches.open(V).then(c=>c.addAll(BASE)).then(()=>self.skipWaiting())));
self.addEventListener('activate',e=>e.waitUntil(caches.keys().then(k=>Promise.all(k.filter(x=>x!==V).map(x=>caches.delete(x)))).then(()=>self.clients.claim())));
self.addEventListener('fetch',e=>{const u=new URL(e.request.url),cdn=u.host==='cdn.jsdelivr.net';if(e.request.method!=='GET'||!(cdn||u.origin===location.origin))return;
e.respondWith((async()=>{const c=await caches.open(V),k=e.request.mode==='navigate'?'./':e.request,g=await c.match(k);if(cdn&&g)return g;
const r=fetch(e.request).then(x=>{if(x.ok)c.put(k,x.clone());return x});if(!g)return r;
return Promise.race([r.catch(()=>g),new Promise(s=>setTimeout(()=>s(g),2500))])})())});
