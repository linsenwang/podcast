// 无需浏览器和外部依赖。运行 node --test tests/web/*.test.js
const assert = require('node:assert/strict');
const { existsSync, readFileSync } = require('node:fs');
const { join } = require('node:path');
const { test } = require('node:test');
const vm = require('node:vm');

const root = join(__dirname, '../../www');
const source = readFileSync(join(root, 'sw.js'), 'utf8');
const scope = 'https://podcast.test/app/';
const request = (path, options) => new Request(new URL(path, scope), options);

function memoryCache() {
  const entries = new Map();
  const key = (req) => new URL(req.url || req, scope).href;
  return {
    async match(req) { return entries.get(key(req))?.clone(); },
    async matchAll(req, options = {}) {
      const normalize = (input) => {
        const url = new URL(key(input));
        if (options.ignoreSearch) url.search = '';
        return url.href;
      };
      return Array.from(entries).filter(([url]) => normalize(req) === normalize(url)).map(([, res]) => res.clone());
    },
    async put(req, value) {
      entries.delete(key(req));
      entries.set(key(req), value);
    },
    async addAll(paths) {
      for (const path of paths) assert.ok(existsSync(join(root, path)), path);
    },
  };
}

// 不同版本的缓存相互独立。重启 Worker 时保留 Cache Storage，不保留脚本中的变量。
function worker(previous) {
  const handlers = {};
  const deleted = previous?.deleted ?? [];
  const names = ['podcast-v1', 'podcast-v21', 'podcast-v23', 'notes-v2', 'other-app'];
  const stores = previous?.stores ?? new Map(names.map((n) => [n, memoryCache()]));
  const caches = {
    async open(name) {
      if (!stores.has(name)) stores.set(name, memoryCache());
      return stores.get(name);
    },
    async keys() { return [...stores.keys()]; },
    async delete(k) { deleted.push(k); return stores.delete(k); },
  };
  const context = vm.createContext({
    self: {
      location: new URL('sw.js', scope), registration: { scope },
      addEventListener(name, fn) { handlers[name] = fn; },
      clients: { async claim() {} }, async skipWaiting() {},
    },
    caches,
    fetch: async () => { throw new TypeError('offline'); },
    URL, Response, Request, Headers, AbortController, clearTimeout, setTimeout,
  });
  vm.runInContext(source, context, { filename: 'sw.js' });
  const version = vm.runInContext('VERSION', context);
  if (!stores.has(version)) stores.set(version, memoryCache());
  const cache = stores.get(version);
  async function dispatch(type, req) {
    let result;
    const tasks = [];
    handlers[type]({
      request: req,
      waitUntil(promise) { tasks.push(promise); },
      respondWith(promise) { result = promise; },
    });
    const response = await result;
    await Promise.all(tasks);
    return response;
  }
  return { cache, caches, stores, context, deleted, dispatch, get: (path, options) => dispatch('fetch', request(path, options)) };
}

test('安装的资源均存在，激活时只清理此应用的旧缓存', async () => {
  const w = worker();
  await w.dispatch('install');
  await w.dispatch('activate');
  assert.deepEqual(w.deleted, ['podcast-v1', 'podcast-v21']);
});

const feed = (id) => Response.json({ feeds: [{ id, episodes: [{ u: 'ep.mp3' }] }] }, { headers: { ETag: id } });
const feedKey = 'api/feeds.json';
const invalidFeed = (tag) => new Response('{"feeds":[', { headers: { 'Content-Type': 'application/json', ETag: tag } });
async function offlineID(w) {
  const fallback = await w.get(feedKey + '?refresh=1');
  assert.equal(fallback.headers.get('X-Podcast-Offline'), '1');
  return (await fallback.json()).feeds[0].id;
}

test('升级时从旧普通刷新和强刷响应里保留日期最新、内容有效的离线副本', async () => {
  const w = worker();
  const old = (day, content) => {
    content.headers.set('Date', new Date(2026, 1, day).toUTCString());
    return content;
  };
  const prior = await w.caches.open('podcast-v21');
  await prior.put(feedKey, old(2, feed('current')));
  await prior.put(feedKey + '?refresh=1', old(3, Response.json({ feeds: [] })));
  await prior.put(feedKey + '?old', old(1, feed('stale')));
  await w.dispatch('activate');
  assert.equal(await offlineID(w), 'current');
  assert.ok(!w.stores.has('podcast-v21'));
});

test('升级写入失败后保留旧包，重启后仍可离线读取，恢复写入后优先使用新包', async () => {
  const w = worker();
  await (await w.caches.open('podcast-v21')).put(feedKey + '?refresh=1', feed('previous'));
  const put = w.cache.put;
  w.cache.put = async () => { throw new Error('quota'); };
  await w.dispatch('activate');
  assert.ok(w.stores.has('podcast-v21'));
  assert.equal(await offlineID(w), 'previous');
  const restart = worker(w);
  assert.equal(await offlineID(restart), 'previous');
  restart.cache.put = put;
  restart.context.fetch = async () => feed('updated');
  await restart.get(feedKey);
  assert.equal(await offlineID(worker(restart)), 'updated');
});

test('损坏的同版本副本即使 ETag 相同也能由旧包或在线响应修复', async () => {
  for (const fromOld of [true, false]) {
    const w = worker();
    await w.cache.put(feedKey, invalidFeed('same'));
    if (fromOld) await (await w.caches.open('podcast-v21')).put(feedKey, feed('same'));
    await w.dispatch('activate');
    if (!fromOld) {
      w.context.fetch = async () => feed('same');
      await w.get(feedKey);
    }
    assert.equal(await offlineID(worker(w)), 'same');
    assert.ok(!w.stores.has('podcast-v21'));
  }
});

test('升级时旧缓存暂不可读不会丢失，恢复可读后可排除残包并按同秒写入顺序回退', async () => {
  const w = worker();
  const prior = await w.caches.open('podcast-v21');
  const hidden = feed('no-store');
  hidden.headers.set('Cache-Control', 'private, no-store');
  await prior.put(feedKey, feed('earlier'));
  await prior.put(feedKey + '?refresh=1', feed('last'));
  await prior.put(feedKey + '?bad', invalidFeed('bad'));
  await prior.put(feedKey + '?hidden', hidden);
  const read = prior.matchAll;
  prior.matchAll = async () => { throw new Error('blocked'); };
  await w.dispatch('activate');
  assert.ok(w.stores.has('podcast-v21'));
  prior.matchAll = read;
  assert.equal(await offlineID(w), 'last');
});

test('迁移时旧包的正文读取中断，离线仍能使用同一缓存里的另一个可用副本', async () => {
  const w = worker();
  const prior = await w.caches.open('podcast-v21');
  await prior.put(feedKey, feed('available'));
  const broken = new ReadableStream({ start(controller) { controller.error(new Error('read failed')); } });
  await prior.put(feedKey + '?refresh=1', new Response(broken, { headers: { 'Content-Type': 'application/json' } }));
  await w.dispatch('activate');
  assert.ok(w.stores.has('podcast-v21'));
  assert.equal(await offlineID(w), 'available');
});

test('回滚不读取也不删除较新版本的订阅，已有有效当前副本不降级', async () => {
  for (const present of [true, false]) {
    const w = worker();
    await (await w.caches.open('podcast-v23')).put(feedKey, feed('future'));
    if (present) {
      await w.cache.put(feedKey, feed('current'));
      await (await w.caches.open('podcast-v21')).put(feedKey, feed('stale'));
    }
    await w.dispatch('activate');
    assert.ok(w.stores.has('podcast-v23'));
    if (present) assert.equal(await offlineID(w), 'current');
    else assert.equal((await w.get(feedKey)).status, 504);
  }
});

test('正常刷新和手动强刷共用最新的离线订阅，离线回退有标识', async () => {
  const w = worker();
  let count = 0;
  w.context.fetch = async () => Response.json({ feeds: [{ id: String(++count), episodes: [{ u: 'ep.mp3' }] }] });
  await w.get('api/feeds.json');
  await w.get('api/feeds.json?refresh=1');
  w.context.fetch = async () => { throw new TypeError('offline'); };
  const fallback = await w.get('api/feeds.json');
  assert.equal((await fallback.json()).feeds[0].id, '2');
  assert.equal(fallback.headers.get('X-Podcast-Offline'), '1');
});

test('两个标签并发刷新，迟到的旧响应不能替换更新的离线订阅', async () => {
  for (const unchanged of [true, false]) {
    const w = worker();
    const key = 'api/feeds.json';
    if (unchanged) await w.cache.put(key, feed('fresh'));
    let release;
    w.context.fetch = (req) => req.url.endsWith('?refresh=1') ? feed('fresh') :
      new Promise((resolve) => { release = resolve; });
    const slow = w.get(key);
    await w.get(key + '?refresh=1');
    release(feed('old'));
    assert.equal((await (await slow).json()).feeds[0].id, 'old');
    assert.equal((await w.cache.match(key)).headers.get('ETag'), 'fresh');
  }
});

test('较新的刷新若返回坏包或写入失败，仍接受之前请求的可用结果', async () => {
  for (const bad of [true, false]) {
    const w = worker();
    const key = 'api/feeds.json';
    let release;
    const put = w.cache.put;
    w.cache.put = async (key, value) => {
      if (value.headers.get('ETag') === 'failed') throw new Error('quota');
      return put(key, value);
    };
    w.context.fetch = (req) => req.url.endsWith('?refresh=1') ?
      (bad ? Response.json({ feeds: [] }) : feed('failed')) :
      new Promise((resolve) => { release = resolve; });
    const slow = w.get(key);
    await w.get(key + '?refresh=1');
    release(feed('good'));
    await slow;
    assert.equal((await w.cache.match(key)).headers.get('ETag'), 'good');
  }
});

test('配额不足或浏览器禁用 Cache Storage 时在线资源仍可用', async () => {
  const w = worker();
  w.context.fetch = async () => new Response('online');
  w.cache.put = async () => { throw new Error('quota'); };
  assert.equal(await (await w.get('app.js')).text(), 'online');
  assert.equal(await (await w.get('fonts/a.woff2')).text(), 'online');
  w.caches.open = async () => { throw new Error('blocked'); };
  assert.equal(await (await w.get('app.js')).text(), 'online');
  assert.equal(await (await w.get('icons/a.svg')).text(), 'online');
});

test('不接管音频、同步、管理接口、封面及其他应用的请求', async () => {
  const w = worker();
  for (const path of ['ep.mp3', 'recording.wav', 'sync/dev-me.json', 'feeds/api/dashboard',
    'thumb?u=abc', '/another-app/index.html', 'https://cdn.test/foo.jpg']) {
    assert.equal(await w.get(path), undefined, path);
  }
  assert.equal(await w.get('feeds/x', { headers: { Range: 'bytes=0-2' } }), undefined);
  assert.equal(await w.get('app.js', { method: 'POST' }), undefined);
});

test('后台保活静音轨离线支持字节区间和无效区间', async () => {
  const w = worker();
  await w.cache.put('silence.mp3', new Response('0123456789', { headers: { 'Content-Type': 'audio/mpeg' } }));
  const getRange = (range) => w.get('silence.mp3', { headers: { Range: 'bytes=' + range } });
  const part = await getRange('1-3');
  assert.equal(part.status, 206);
  assert.equal(part.headers.get('Content-Range'), 'bytes 1-3/10');
  assert.equal(part.headers.get('Content-Length'), '3');
  assert.equal(await part.text(), '123');
  assert.equal(await (await getRange('8-')).text(), '89');
  assert.equal(await (await getRange('-2')).text(), '89');
  const beyond = await getRange('20-');
  assert.equal(beyond.status, 416);
  assert.equal(beyond.headers.get('Content-Range'), 'bytes */10');
});

test('损坏、空或禁止存储的订阅包不能顶掉上一次可用的离线副本', async () => {
  const w = worker();
  const good = { feeds: [{ id: 'ok', episodes: [{ u: 'one.mp3' }] }] };
  w.context.fetch = async () => Response.json(good);
  await w.get('api/feeds.json');
  for (const unavailable of [
    Response.json({ error: 'not ready' }),
    Response.json({ feeds: [] }),
    new Response('{"feeds":[', { headers: { 'Content-Type': 'application/json' } }),
    Response.json({ feeds: [{ id: 'empty', episodes: [null] }] }),
    Response.json({ feeds: [{ id: 'empty', episodes: [{ u: '  ' }, { u: 'file:///empty.wav' }] }] }),
    Response.json({ feeds: [{ id: 'hidden', episodes: [{ u: 'private.mp3' }] }] }, { headers: { 'Cache-Control': 'private, no-store' } }),
  ]) {
    w.context.fetch = async () => unavailable;
    await w.get('api/feeds.json?refresh=1');
    w.context.fetch = async () => { throw new TypeError('offline'); };
    assert.deepEqual(await (await w.get('api/feeds.json')).json(), good);
  }
});

test('主动取消订阅刷新时不错误地把缓存结果交回页面', async () => {
  const w = worker();
  const ctrl = new AbortController();
  await w.cache.put('api/feeds.json', Response.json({ feeds: [] }));
  w.context.fetch = async (req, { signal }) => {
    ctrl.abort();
    signal.throwIfAborted();
  };
  await assert.rejects(w.get('api/feeds.json', { signal: ctrl.signal }), { name: 'AbortError' });
});
