/* 极简播客客户端 service worker：网络优先 + 离线回退缓存 */
'use strict';

// 图标被 SW 缓存优先接管了（见下面 cacheFirst），所以换图标必须提版本号，
// 否则已经装过 PWA 的客户端会一直用缓存里那套旧图。
const CACHE_NUMBER = 22;
const VERSION = 'podcast-v' + CACHE_NUMBER;
const FEED_PATH = new URL('api/feeds.json', self.registration.scope).pathname;
const ICONS_PATH = new URL('icons/', self.registration.scope).pathname;
const FONTS_PATH = new URL('fonts/', self.registration.scope).pathname;
// 后台 0 倍速暂停时维持媒体会话的静音轨，必须离线可用
const SILENCE_PATH = new URL('silence.mp3', self.registration.scope).pathname;

const SHELL = [
  './',
  './index.html',
  './app.js',
  './style.css',
  './manage.css',
  './manage.js',
  './manage.html',
  './manifest.webmanifest',
  './silence.mp3',
  './icons/icon-192.png',
  './icons/icon-512.png',
  './icons/icon-maskable-512.png',
  './icons/apple-touch-icon.png',
  './icons/play_arrow.svg',
  './icons/pause.svg',
  './icons/refresh.svg',
  './icons/close.svg',
  './icons/check.svg',
  './icons/replay_10.svg',
  './icons/forward_30.svg',
  './icons/add.svg',
  './icons/arrow_drop_down.svg',
  './icons/filter_list.svg',
  './icons/push_pin.svg',
  './icons/push_pin_outline.svg',
  './icons/done_all.svg',
  './icons/brightness_auto.svg',
  './icons/light_mode.svg',
  './icons/dark_mode.svg',
];
const SHELL_PATHS = new Set(SHELL.map((path) => new URL(path, self.registration.scope).pathname));

self.addEventListener('install', (e) => {
  e.waitUntil(
    caches.open(VERSION)
      .then((c) => c.addAll(SHELL))
      .then(() => self.skipWaiting())
  );
});

const version = (key) => Number(/^podcast-v(\d+)$/.exec(key)?.[1]);
async function olderCaches() {
  // 同源其他应用及回滚时留下的更新版本均不读取、不清理。
  return (await caches.keys()).filter((k) => version(k) < CACHE_NUMBER);
}

async function priorFeed(key, names, { migrating = false } = {}) {
  const date = (r) => Date.parse(r.headers.get('Date')) || 0;
  for (const name of [...names].sort((a, b) => version(b) - version(a))) {
    try {
      // 旧版按地址分别缓存普通刷新和强刷。Date 只有秒精度，同秒优先后写的副本。
      const prior = await (await caches.open(name)).matchAll(key, { ignoreSearch: true });
      for (const res of [...prior].reverse().sort((a, b) => date(b) - date(a))) {
        if (await validFeed(res, { migrating })) return res;
      }
    } catch (err) {
      // 升级时读取失败必须保留旧缓存。离线读取时则继续尝试更早的版本。
      if (migrating) throw err;
    }
  }
}

async function upgradeCache() {
  const old = await olderCaches();
  if (!old.length) return;
  const key = self.location.origin + FEED_PATH;
  const current = await caches.open(VERSION);
  if (!await validFeed(await current.match(key), { migrating: true })) {
    const prior = await priorFeed(key, old, { migrating: true });
    // 迁移失败（如配额不足）直接退出，离线时仍能从旧缓存恢复，不带入旧脚本。
    if (prior) await current.put(key, prior);
  }
  await Promise.all(old.map((name) => caches.delete(name)));
}

self.addEventListener('activate', (e) => {
  e.waitUntil(upgradeCache().catch(() => {}).then(() => self.clients.claim()));
});

// Cache Storage 可能被禁用或写满，不能因此把原本正常的网络响应变成错误。
// 写入交给 fetch 事件保活，不让页面等待整个订阅包落盘。206 不能写入 Cache。
async function cached(key) {
  try { return await (await caches.open(VERSION)).match(key); }
  catch (_) { return null; }
}

async function cachedFeed(key) {
  const hit = await cached(key);
  if (await validFeed(hit)) return hit;
  try { return await priorFeed(key, await olderCaches()); }
  catch (_) { return null; }
}

// 不同标签页同时刷新时，网络和解析仍并行。只串行处理订阅缓存的校验与提交，
// 以请求发起顺序为准。坏包、超时、写盘失败不影响另一个请求保存可用结果。
let feedRequest = 0, savedRequest = 0;
let feedCache = Promise.resolve();
function withFeedCache(fn) {
  const operation = feedCache.then(fn);
  feedCache = operation.catch(() => {});
  return operation;
}
function playable(item) {
  if (typeof item?.u !== 'string' || !item.u.trim()) return false;
  try {
    const url = new URL(item.u, self.registration.scope);
    return url.protocol === 'http:' || url.protocol === 'https:';
  } catch (_) { return false; }
}
function cacheable(res, feed) {
  return res?.status === 200 && !res.headers.has('Content-Range') && !/\bno-store\b/i.test(res.headers.get('Cache-Control'))
    && (!feed || /^application\/json(?:\s*;|$)/i.test(res.headers.get('Content-Type')));
}
async function validFeed(res, { migrating = false } = {}) {
  if (!cacheable(res, true)) return false;
  try {
    const data = await res.clone().json();
    return Array.isArray(data?.feeds) && data.feeds.some((f) =>
      typeof f?.id === 'string' && f.id && Array.isArray(f.episodes) && f.episodes.some(playable));
  } catch (err) {
    // 暂时无法读取缓存正文，升级时不能当作坏包删除。
    if (migrating && err.name !== 'SyntaxError') throw err;
    return false;
  }
}
async function remember(key, res, order = 0) {
  if (!cacheable(res, order > 0)) return;
  try {
    const copy = res.clone();
    const cache = await caches.open(VERSION);
    if (!order) {
      await cache.put(key, copy);
      return;
    }
    // Worker 重启后首次复用 ETag 时核对磁盘副本，以后仅校验变化的包。
    const tag = copy.headers.get('ETag');
    const unchanged = tag && await withFeedCache(async () => {
      if (order < savedRequest) return true;
      const hit = await cache.match(key);
      if (hit?.headers.get('ETag') !== tag || (!savedRequest && !await validFeed(hit))) return false;
      savedRequest = order;
      return true;
    });
    if (order < savedRequest || unchanged) {
      copy.body?.cancel().catch(() => {});
      return;
    }
    if (!await validFeed(copy)) return;
    await withFeedCache(async () => {
      if (order < savedRequest) return;
      await cache.put(key, copy);
      savedRequest = order;
    });
  } catch (_) {}
}

// 只限制等响应头的时长。页面给播放让路、主动取消时，正文和缓存写入也要停。
const NET_TIMEOUT_MS = 35000;
async function networkFirst(event, key, isFeed) {
  const req = event.request;
  const order = isFeed ? ++feedRequest : 0;
  const ctrl = new AbortController();
  const cancel = () => ctrl.abort();
  const timer = setTimeout(cancel, NET_TIMEOUT_MS);
  if (req.signal?.aborted) cancel();
  else req.signal?.addEventListener('abort', cancel);
  let write = Promise.resolve();
  try {
    const res = await fetch(req, { signal: ctrl.signal });
    if (!isFeed && res.status >= 500) return await cached(key) || res;
    write = remember(key, res, order);
    return res;
  } catch (err) {
    if (req.signal?.aborted) throw err;
    const hit = isFeed ? await cachedFeed(key) : await cached(key);
    if (!hit) return new Response('', { status: 504, statusText: 'offline' });
    if (!isFeed) return hit;
    // 缓存副本可能比页面里的 IndexedDB 还旧。让页面决定是否需要它，别报成刷新成功。
    return new Response(hit.body, { headers: { 'Content-Type': 'application/json', 'X-Podcast-Offline': '1' } });
  } finally {
    clearTimeout(timer);
    event.waitUntil(write.finally(() => req.signal?.removeEventListener('abort', cancel)));
  }
}

// 仅用于预缓存的 30 KB 静音轨。WebKit 会先探测前两个字节，再请求剩余内容。
// 普通播客音频始终走浏览器原生 Range，不会整段读进内存。
async function silenceRange(hit, range) {
  const match = /^bytes=(\d*)-(\d*)$/i.exec(range);
  if (!match || (!match[1] && !match[2])) return hit;
  const data = await hit.arrayBuffer();
  const size = data.byteLength;
  const start = match[1] ? Number(match[1]) : Math.max(0, size - Number(match[2]));
  const end = match[1] && match[2] ? Math.min(Number(match[2]), size - 1) : size - 1;
  if (start > end) return new Response(null, { status: 416, headers: { 'Content-Range': 'bytes */' + size } });
  return new Response(data.slice(start, end + 1), {
    status: 206, headers: {
      'Content-Type': 'audio/mpeg', 'Accept-Ranges': 'bytes',
      'Content-Length': String(end - start + 1),
      'Content-Range': 'bytes ' + start + '-' + end + '/' + size,
    },
  });
}

async function cacheFirst(event, key) {
  const req = event.request;
  const hit = await cached(key);
  if (hit) {
    const range = req.headers.get('range');
    return range ? silenceRange(hit, range) : hit;
  }
  const res = await fetch(req);
  event.waitUntil(remember(key, res));
  return res;
}

self.addEventListener('fetch', (e) => {
  const req = e.request;
  if (req.method !== 'GET') return;
  const url = new URL(req.url);
  if (url.origin !== self.location.origin) return;
  const path = url.pathname;
  // 缓存键去掉查询串，尤其要让强刷 ?refresh=1 和自动刷新共享最新的一份订阅。
  // 实际网络请求仍使用原始 req，完整保留查询参数和请求头。
  const key = url.origin + path;
  if (path === SILENCE_PATH) {
    e.respondWith(cacheFirst(e, key));
    return;
  }
  if (req.destination === 'audio' || req.headers.has('range')) return;
  if (path.startsWith(ICONS_PATH) || path.startsWith(FONTS_PATH)) {
    e.respondWith(cacheFirst(e, key));
    return;
  }
  // 只缓存明确列出的外壳和订阅包。WebDAV、订阅管理、封面和媒体都交还浏览器。
  if (path === FEED_PATH || SHELL_PATHS.has(path)) {
    e.respondWith(networkFirst(e, key, path === FEED_PATH));
  }
});
