// 在独立全局环境中加载真实 app.js。没有真实计时器、网络或持久化数据。
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { test } = require('node:test');
const vm = require('node:vm');

const source = readFileSync(join(__dirname, '../../www/app.js'), 'utf8');
const flush = () => new Promise((resolve) => setImmediate(resolve));

function app(seed = {}) {
  const storage = new Map(Object.entries(seed).map(([k, v]) => [k, JSON.stringify(v)]));
  const timers = new Map();
  let sequence = 0;
  const nodes = new Map();
  class Element extends EventTarget {
    dataset = {};
    children = [];
    paused = true;
    readyState = 0;
    textContent = '';
    style = { setProperty() {} };
    classList = { add() {}, remove() {}, toggle() {} };
    setAttribute(k, v) { this[k] = v; }
    getAttribute(k) { return this[k]; }
    get nextSibling() {
      const list = this.parentNode?.children;
      return list?.[list.indexOf(this) + 1] ?? null;
    }
    set innerHTML(_) { for (const child of [...this.children]) child.remove(); }
    remove() {
      if (this.parentNode) {
        const list = this.parentNode.children;
        list.splice(list.indexOf(this), 1);
        this.parentNode = null;
      }
    }
    appendChild(child) { return this.insertBefore(child, null); }
    insertBefore(child, before) {
      if (child.fragment) {
        for (const node of [...child.children]) this.insertBefore(node, before);
      } else {
        child.remove();
        const index = before ? this.children.indexOf(before) : this.children.length;
        assert.ok(index >= 0);
        this.children.splice(index, 0, child);
        child.parentNode = this;
      }
      return child;
    }
    querySelector() { return new Element(); }
    getBoundingClientRect() { return { top: 1000, bottom: 0 }; }
  }
  const node = (id) => {
    if (!nodes.has(id)) nodes.set(id, new Element());
    return nodes.get(id);
  };
  const window = Object.assign(new EventTarget(), { matchMedia: () => new EventTarget() });
  const location = new URL('https://podcast.test/app/');
  const document = Object.assign(new Element(), {
    baseURI: location.href, documentElement: new Element(), getElementById: node,
    createElement: () => new Element(), createDocumentFragment: () => Object.assign(new Element(), { fragment: true }),
  });
  const context = vm.createContext({
    window, document, location, navigator: {}, getComputedStyle: () => ({ paddingTop: '0' }),
    IntersectionObserver: class { observe() {} },
    URL, AbortController, Response, DOMException, TypeError,
    localStorage: { getItem: (k) => storage.get(k), setItem: (k, v) => storage.set(k, v), removeItem: (k) => storage.delete(k) },
    setTimeout(fn, ms) { timers.set(++sequence, { fn, ms }); return sequence; },
    clearTimeout(id) { timers.delete(id); },
    fetch: async () => { throw new TypeError('offline'); },
  });
  const run = (expr) => vm.runInContext(expr, context, { filename: 'app.js' });
  run(source.replace(/\nboot\(\);\s*$/, '\n'));
  function fire(ms) {
    const jobs = [...timers].filter(([, timer]) => timer.ms === ms);
    assert.ok(jobs.length, '没有 ' + ms + 'ms 定时器');
    for (const [id, timer] of jobs) if (timers.delete(id)) timer.fn();
  }
  return { context, run, fire, storage, node, window };
}

test('收到响应头后同步正文仍有超时保护，阻塞不会锁死下一次上传', async () => {
  const a = app();
  a.context.fetch = async (url, { signal }) => ({
    ok: true, headers: new Headers(),
    text: () => new Promise((resolve, reject) => {
      signal.addEventListener('abort', () => reject(signal.reason));
    }),
  });
  const pending = a.run('syncPush()');
  await flush();
  a.fire(15000);
  await pending;
  assert.equal(a.run('pushing'), false);
  assert.equal(a.run('syncErrors.size > 0'), true);
});

test('断网时的本地听播进度在恢复联网后补传', async () => {
  const a = app();
  a.run("touchProgress('show/1', {p: 42}); saveProgress(true)");
  a.fire(1500);
  await flush();
  const writes = [];
  a.context.fetch = async (url, opts) => {
    if (opts.method === 'PUT') writes.push(JSON.parse(opts.body));
    return Response.json([]);
  };
  a.window.dispatchEvent(new Event('online'));
  await flush();
  a.fire(1500);
  await flush();
  assert.equal(writes.length, 1);
  assert.equal(writes[0].progress['show/1'].p, 42);
});

test('离线退出后仍记得待上传任务，重启补传后清除', async () => {
  const a = app({ 'podcast.settings': { speedsRev: 2 } });
  a.run("touchProgress('show/1', {p: 23}); saveProgress(true)");
  const b = app(Object.fromEntries([...a.storage].map(([k, v]) => [k, JSON.parse(v)])));
  const writes = [];
  b.context.fetch = async (url, opts) => {
    if (opts.method === 'PUT') writes.push(JSON.parse(opts.body));
    return Response.json(url.endsWith('feeds.json') ? { feeds: [{ id: 'show', episodes: [] }] } : []);
  };
  await b.run('boot()');
  b.fire(1500);
  await flush();
  assert.equal(writes[0].progress['show/1'].p, 23);
  assert.notEqual(b.storage.get('podcast.syncPending'), 'true');
});

test('离线订阅不能覆盖较新的本地数据，重新联网会自动刷新', async () => {
  const a = app();
  a.run("feeds = [{id:'show', title:'节目', episodes:[{g:'new', t:'新', u:'new.mp3'}]}]");
  a.context.fetch = async () => Response.json(
    { feeds: [{ id: 'show', episodes: [{ g: 'old', t: '旧', u: 'old.mp3' }] }] },
    { headers: { 'X-Podcast-Offline': '1' } },
  );
  await a.run('refresh(false)');
  assert.equal(a.run('feeds[0].episodes[0].g'), 'new');
  assert.equal(a.run('refreshFailed'), true);
  assert.match(a.node('status').textContent, /离线/);
  a.context.fetch = async () => Response.json({ feeds: [{ id: 'show', episodes: [{ g: 'online', u: 'online.mp3' }] }] });
  a.window.dispatchEvent(new Event('online'));
  await flush();
  assert.equal(a.run('feeds[0].episodes[0].g'), 'online');
  assert.equal(a.run('refreshFailed'), false);
});

test('没有 IndexedDB 时仍能从离线订阅恢复列表，不误报更新', async () => {
  const a = app();
  a.context.fetch = async () => Response.json(
    { feeds: [{ id: 'show', episodes: [{ g: 'ep', t: '标题', u: 'ep.mp3' }] }] },
    { headers: { 'X-Podcast-Offline': '1' } },
  );
  await a.run('refresh(false)');
  assert.equal(a.run('feeds[0].episodes[0].g'), 'ep');
  assert.match(a.node('status').textContent, /离线/);
  assert.equal(a.storage.has('podcast.index'), false);
});

test('退出管理页时已有普通刷新在途，提交成功后只补一次强制刷新', async () => {
  const a = app();
  let release;
  const requests = [];
  a.context.fetch = async (url) => {
    requests.push(new URL(url).search);
    if (requests.length === 1) await new Promise((resolve) => { release = resolve; });
    return Response.json({ feeds: [{ id: 'show', episodes: [{ g: String(requests.length), u: 'ep.mp3' }] }] });
  };
  const initial = a.run('refresh(false)');
  a.run('refreshManagedFeeds(); refreshManagedFeeds()');
  assert.deepEqual(requests, ['']);
  release();
  await initial;
  await flush();
  assert.deepEqual(requests, ['', '?refresh=1']);
  assert.equal(a.run('feeds[0].episodes[0].g'), '2');
});

test('封面服务返回单像素占位图或报错时回退，切换单集后正常图保持不变', () => {
  const a = app();
  const img = a.node('plImg');
  for (const [width, height, event] of [[1, 1, 'load'], [2, 1, 'load'], [0, 0, 'error'], [600, 400, 'load']]) {
    Object.assign(img, { src: 'cover.jpg', naturalWidth: width, naturalHeight: height });
    img.dispatchEvent(new Event(event));
    assert.equal(img.src, width === 600 ? 'cover.jpg' : a.run('COVER_FALLBACK'));
  }
});

// 模拟同源页面共享同一个数据库；每次读取取得独立副本，写入在事务完成后才可见。
function feedDatabase() {
  const entries = new Map();
  const writes = [];
  const install = (tab) => {
    tab.context.indexedDB = {
      open() {
        const req = { result: { close() {}, transaction(_, mode) {
          const working = new Map(entries);
          const store = {
            getAll: () => ({ result: structuredClone([...working.values()]) }),
            get(id) {
              const request = { result: structuredClone(working.get(id)) };
              queueMicrotask(() => request.onsuccess?.());
              return request;
            },
            clear() { working.clear(); },
            put(record) { writes.push(record.id); working.set(record.id, structuredClone(record)); },
          };
          const tx = { objectStore: () => store };
          queueMicrotask(() => queueMicrotask(() => {
            if (mode === 'readwrite') {
              entries.clear();
              for (const [key, value] of working) entries.set(key, value);
            }
            tx.oncomplete();
          }));
          return tx;
        } } };
        queueMicrotask(() => req.onsuccess());
        return req;
      },
    };
  };
  return { entries, install, writes };
}

test('浏览器将未变更的订阅返回为 200 时，跳过正文、单集写入和重复渲染', async () => {
  const db = feedDatabase();
  const a = app();
  db.install(a);
  let parses = 0;
  const fetch = async () => {
    const result = Response.json({ feeds: [{ id: 'show', title: '本地', episodes: [{ u: 'ok.mp3' }] }] },
      { headers: { ETag: '"same"' } });
    const json = result.json.bind(result);
    result.json = () => { parses++; return json(); };
    return result;
  };
  a.context.fetch = fetch;
  await a.run('refresh(false)');
  a.run('const original = feeds');
  await a.run('refresh(true)');
  assert.equal(a.run('feeds === original'), true);
  const b = app();
  db.install(b);
  b.context.fetch = fetch;
  await b.run('restoreCachedFeeds()');
  await b.run('refresh(false)');
  assert.equal(parses, 1);
  assert.equal(db.writes.filter((id) => id === 'show').length, 1);
  db.entries.delete('show');
  await b.run('restoreCachedFeeds()');
  await b.run('refresh(false)');
  assert.equal(parses, 2, '记录缺失时不能继续使用已有的 ETag');
  assert.equal(db.entries.get('show').episodes.length, 1);
});

test('索引缺行、重复或缓存单集被截断时，仍会解析同一 ETag 的正常包进行修复', async () => {
  const corruptions = [
    (db) => { db.get(0).feeds.pop(); },
    (db) => { db.get(0).feeds[0].id = 'b'; },
    (db) => { db.get('a').episodes.pop(); },
    (db) => { db.get(0).feeds = 'broken'; },
    (db) => { delete db.get(0).feeds[0].episodeCount; }, // 旧版索引
  ];
  for (const damage of corruptions) {
    const a = app(), b = app(), db = feedDatabase();
    b.context.localStorage = a.context.localStorage;
    db.install(a);
    db.install(b);
    a.context.fetch = b.context.fetch = async () => Response.json({
      feeds: ['a', 'b'].map((id) => ({ id, episodes: [{ u: id + '.mp3' }] })),
    }, { headers: { ETag: '"same"' } });
    await a.run('refresh(false)');
    damage(db.entries);
    await b.run('restoreCachedFeeds()');
    assert.equal(b.run('feedTag'), null, String(damage));
    assert.equal(b.run('feeds.map(f => f.id).join()'), 'a,b');
    await b.run('refresh(false)');
    assert.equal(b.run('feeds.map(f => f.episodes.length).join()'), '1,1');
    assert.equal(db.entries.get('a').episodes.length, 1);
    assert.equal(db.entries.get(0).feeds[0].episodeCount, 1);
    assert.equal(b.run('feedTag'), '"same"');
  }
});

test('两页在同一毫秒开始刷新时，慢响应不应先清空所选节目再切回新目录', async () => {
  const a = app(), b = app(), db = feedDatabase();
  b.context.localStorage = a.context.localStorage;
  for (const tab of [a, b]) {
    db.install(tab);
    tab.run('Date.now = () => 1000');
  }
  const bundle = (...ids) => Response.json({ feeds: ids.map((id) => ({ id, episodes: [{ u: id + '.mp3' }] })) });
  a.context.fetch = async () => bundle('chosen', 'common');
  await a.run('refresh(false)');
  a.run("settings.feed = 'chosen'; syncFeedSelect()");
  let release;
  a.context.fetch = () => new Promise((resolve) => { release = resolve; });
  const pending = a.run('refresh(false)');
  b.context.fetch = async () => bundle('chosen', 'common', 'new');
  await b.run('refresh(true)');
  release(bundle('common'));
  await pending;
  assert.equal(a.run('feeds.map(f => f.id).join()'), 'chosen,common,new');
  assert.equal(a.run('settings.feed'), 'chosen');
  assert.equal(a.node('feedLabel').textContent, 'chosen');
  assert.equal(db.entries.get('new').episodes.length, 1);
});

test('标为 no-store 的整包只在本页显示，不更新标签或覆盖离线数据', async () => {
  const a = app(), b = app(), db = feedDatabase();
  db.install(a);
  db.install(b);
  const bundle = (id, policy) => Response.json({ feeds: [{ id, episodes: [{ u: id + '.mp3' }] }] },
    { headers: { ETag: '"v1"', 'Cache-Control': policy } });
  a.context.fetch = async () => bundle('saved', 'no-cache');
  await a.run('refresh(false)');
  a.context.fetch = async () => bundle('private', 'private, No-Store');
  await a.run('refresh(true)');
  assert.equal(a.run('feeds[0].id'), 'private');
  assert.equal(a.run('feedTag'), null);
  await b.run('restoreCachedFeeds()');
  assert.equal(b.run('feeds[0].id'), 'saved');
  assert.equal(JSON.parse(a.storage.get('podcast.index')).feeds[0].id, 'saved');
});

test('源更新失败时只能从允许保存的上次内容回退，不能间接写入 no-store 数据', async () => {
  const a = app(), b = app(), db = feedDatabase();
  db.install(a);
  db.install(b);
  const show = (id, u) => ({ id, episodes: u ? [{ u }] : [], err: u ? '' : '暂不可用' });
  for (const url of ['saved.mp3', 'one.mp3', 'two.mp3']) {
    a.context.fetch = async () => Response.json({ feeds: [show('saved', url), show('other', url)] },
      { headers: { 'Cache-Control': url === 'saved.mp3' ? 'no-cache' : 'no-store' } });
    await a.run('refresh(false)');
    assert.equal(a.run('feeds[0].episodes[0].u'), url);
  }
  a.context.fetch = async () => Response.json({ feeds: [show('saved'), show('other', 'fresh.mp3')] });
  await a.run('refresh(false)');
  await b.run('restoreCachedFeeds()');
  for (const tab of [a, b]) {
    assert.equal(tab.run('feeds.map(f => f.episodes[0].u).join()'), 'saved.mp3,fresh.mp3');
  }
});

test('较新的页面重验证时内容未变，也要挡住早先请求里迟到的旧包', async () => {
  const a = app(), b = app(), db = feedDatabase();
  b.context.localStorage = a.context.localStorage;
  db.install(a);
  db.install(b);
  const feed = (tag) => Response.json({ feeds: [{ id: 'show', title: tag, episodes: [{ u: tag }] }] },
    { headers: { ETag: tag } });
  b.context.fetch = async () => feed('current');
  b.run('Date.now = () => 1000');
  await b.run('refresh(false)');
  let release;
  a.context.fetch = () => new Promise((resolve) => { release = resolve; });
  a.run('Date.now = () => 1100');
  const slow = a.run('refresh(false)');
  b.run('Date.now = () => 1200');
  await b.run('refresh(false)');
  release(feed('old'));
  await slow;
  assert.equal(a.run('feeds[0].title'), 'current');
  assert.equal(db.entries.get('show').episodes[0].u, 'current');
});

test('没有可播放内容的异常目录不能抹掉上一份完整订阅', async () => {
  const a = app(), db = feedDatabase();
  db.install(a);
  a.context.fetch = async () => Response.json({ feeds: [{ id: 'show', episodes: [{ u: 'ok.mp3' }] }] });
  await a.run('refresh(false)');
  a.context.fetch = async () => Response.json({ feeds: [{ id: 'broken', episodes: [null] }] });
  await a.run('refresh(true)');
  assert.equal(a.run('refreshFailed'), true);
  assert.equal(a.run('feeds[0].id'), 'show');
  assert.equal(db.entries.get('show').episodes[0].u, 'ok.mp3');
});

test('多标签并发刷新时旧响应不能回写较新的目录，离线重启仍显示新单集', async () => {
  const db = feedDatabase();
  const a = app(), b = app();
  b.context.localStorage = a.context.localStorage;
  db.install(a);
  db.install(b);
  a.run('Date.now = () => 1000');
  b.run('Date.now = () => 1100');
  const bundle = (id) => Response.json({ feeds: [{ id: 'show', title: id, episodes: [{ u: 'a.mp3', g: id }] }] });
  let release;
  a.context.fetch = () => new Promise((resolve) => { release = resolve; });
  b.context.fetch = async () => bundle('new');
  const slow = a.run('refresh(false)');
  await b.run('refresh(true)');
  a.run('Date.now = () => 1200');
  release(bundle('old'));
  await slow;
  assert.equal(db.entries.get('show').episodes[0].g, 'new');
  assert.equal(JSON.parse(a.storage.get('podcast.index')).feeds[0].title, 'new');
  assert.equal(a.run('feeds[0].title'), 'new');
  const offline = app();
  offline.context.localStorage = a.context.localStorage;
  db.install(offline);
  offline.context.fetch = async (url) => url.endsWith('/') ? Response.json([]) :
    Response.json({ feeds: [] }, { headers: { 'X-Podcast-Offline': '1' } });
  await offline.run('boot()');
  assert.equal(offline.run('feeds[0].episodes[0].g'), 'new');
});

test('索引与单集同一次提交，清理退订源，localStorage 写满后仍能离线读取', async () => {
  const db = feedDatabase();
  db.entries.set('gone', { id: 'gone', episodes: [{ u: 'old.mp3' }] });
  const a = app();
  db.install(a);
  a.context.localStorage.setItem = () => { throw new Error('quota'); };
  a.context.fetch = async () => Response.json({ feeds: [{ id: 'show', title: '新节目', episodes: [{ u: 'new.mp3' }] }] });
  await a.run('refresh(false)');
  assert.equal(db.entries.has('gone'), false);
  const b = app();
  db.install(b);
  b.context.fetch = async (url) => url.endsWith('/') ? Response.json([]) :
    Response.json({ feeds: [] }, { headers: { 'X-Podcast-Offline': '1' } });
  await b.run('boot()');
  assert.equal(b.run('feeds[0].title'), '新节目');
  assert.equal(b.run('feeds[0].episodes[0].u'), 'new.mp3');
});

test('中途失败的单集缓存事务不更新索引，刷新可以再次启动', async () => {
  const a = app({ 'podcast.index': { feeds: [{ id: 'old' }] } });
  const tx = { objectStore: () => ({ get() { return {}; }, clear() {}, put() {} }) };
  a.context.indexedDB = {
    open() {
      const req = { result: { transaction: () => tx } };
      queueMicrotask(() => req.onsuccess());
      return req;
    },
  };
  a.context.fetch = async () => Response.json({ feeds: [{ id: 'new', episodes: [{ g: 'ep', u: 'ep.mp3' }] }] });
  const updating = a.run('refresh(false)');
  await flush();
  assert.equal(typeof tx.onabort, 'function');
  tx.onabort();
  await updating;
  assert.equal(a.run('refreshing'), false);
  assert.equal(JSON.parse(a.storage.get('podcast.index')).feeds[0].id, 'old');
  assert.equal(a.run('feeds[0].id'), 'new');
});

test('本地时钟从旧进度、置顶与倍速中恢复，后续新设置版本也会保留', () => {
  const a = app({
    'podcast.progress': { 'show/1': { p: 10, v: 42 } },
    'podcast.pins': { 'show/2': { v: 52, on: 1 } },
    'podcast.settingsV': 25,
    'podcast.lamport': 3,
  });
  a.run('setSpeed(1.25)');
  assert.equal(a.run('settingsV'), 53);
  assert.equal(JSON.parse(a.storage.get('podcast.lamport')), 53);
});

test('倍速遵循 iOS 端的范围校验，坏设置不能污染后续版本', () => {
  const a = app({ 'podcast.settings': { speed: 50, speeds: [-1, 1] } });
  assert.equal(a.run('settings.speed'), 2);
  a.run("mergeDocs([{settingsV: 200, settings:{ speed: 9 }}, {settingsV: 10, settings:{speed: 1.25, speeds: [0, 5], speedsRev: 2}}])");
  assert.equal(a.run('settings.speed'), 1.25);
  assert.equal(a.run('settingsV'), 10);
  assert.equal(a.run('settings.speeds.join()'), '1.25,1.5,2,3');
});

test('预设或版本损坏时先恢复本机备份，避免给默认预设生成更高版本', async () => {
  for (const bad of [{ speeds: [] }, { speeds: [1, 500] }, { speedsRev: 'oops' },
    { speedsRev: 0 }, { settingsV: 'broken' }, { settingsAt: -20 }]) {
    const a = app({
      'podcast.device': 'dev-local', 'podcast.pins': {}, 'podcast.progress': {},
      'podcast.settings': { speed: 1.75, speeds: [1, 1.75], speedsRev: 2, theme: 'dark', settingsV: 20, ...bad },
      'podcast.syncSeenV3': { 'dev-local.json': 'self' },
    });
    a.run('applySpeedPresetRev()');
    assert.equal(a.run('settingsV'), 0, JSON.stringify(bad));
    assert.equal(a.run('checkOwnBackup'), true);
    a.context.fetch = async (url) => url.endsWith('/') ? Response.json([
      { name: 'dev-local.json', type: 'file', size: 155, mtime: new Date(123000).toUTCString() },
    ]) : Response.json({ settingsV: 18, settings: { speed: 1.5, speeds: [1, 1.5, 3], speedsRev: 2 } });
    await a.run('syncPull()');
    assert.equal(a.run('settingsV'), 18);
    assert.equal(a.run('settings.speed'), 1.5);
    assert.equal(a.run('settings.speeds.join()'), '1,1.5,3');
    assert.equal(a.run('settings.theme'), 'dark');
  }
});

test('缺少预设的老设置沿用独立版本键，其他标签的损坏设置不能覆盖它', () => {
  const a = app({
    'podcast.settings': { speed: 1.75, speedsRev: 2 }, 'podcast.settingsV': 17,
    'podcast.pins': {}, 'podcast.progress': {},
  });
  a.storage.set('podcast.settings', JSON.stringify({ speed: 3, speeds: [], settingsV: 18 }));
  a.run('mergeOtherTabs()');
  assert.equal(a.run('settingsV'), 17);
  assert.equal(a.run('settings.speed'), 1.75);
});

test('同一发布时间及缺失发布时间的单集按列表顺序自动接续', () => {
  const a = app();
  a.run(`
    feeds = [{ id: 'a', episodes: [{ g: '1', p: 3 }, { g: '2', p: 3 }, { g: '3', p: 0 }] },
      { id: 'b', episodes: [{ g: '1', p: 0 }, { g: '2', p: 0 }] }];
    current = visibleEpisodes()[0];
  `);
  assert.equal(a.run('nextEpisode().id'), 'a/2');
  a.run("current = visibleEpisodes()[2]; setFinished('b/1', true)");
  assert.equal(a.run('nextEpisode().id'), 'b/2');
  a.run("settings.sortDesc = false; current = visibleEpisodes()[0]");
  assert.equal(a.run('nextEpisode().id'), 'b/2');
});

test('撤回批量完播只恢复本批次，保留后来从其他设备同步的新进度', () => {
  const a = app();
  a.run(`
    feeds = [{ id: 'show', title: '节目', episodes: [{ g: '1' }, { g: '2' }] }];
    touchProgress('show/2', {p: 12});
    readAllFeed(feeds[0]);
    mergeDocs([{progress:{'show/1':{p:55,d:100,v:100,dv:'xyz'}}}]);
    undoReadAll();
  `);
  assert.equal(a.run("progress['show/1'].p"), 55);
  assert.equal(a.run("progress['show/1'].v"), 100);
  assert.equal(a.run("progress['show/2'].p"), 12);
  assert.equal(a.run("isFinished(progress['show/2'])"), false);
});

test('同步按设备记成功的文件，失败设备单独重试，旧时间的新文件也会导入', async () => {
  const a = app({ 'podcast.device': 'dev-local' });
  const stamp = (name, second) => ({
    name: 'dev-' + name + '.json', type: 'file', size: 158, mtime: new Date(second * 1000).toUTCString(),
  });
  const list = [stamp('a', 300), stamp('b', 100), stamp('local', 200)];
  const requests = [];
  let failOnce = true;
  a.context.fetch = async (url) => {
    if (url.endsWith('/')) return Response.json(list, { headers: { Date: new Date(400000).toUTCString() } });
    const device = url.split('/').pop().slice(4, -5);
    requests.push(device);
    if (device === 'b' && failOnce) { failOnce = false; return new Response('', { status: 503 }); }
    return Response.json({ progress: { ['show/' + device]: { p: 15 } } });
  };
  await a.run('syncPull()');
  assert.equal(a.run("progress['show/local'].p"), 15);
  assert.equal(a.run("progress['show/b']"), undefined);
  requests.length = 0;
  await a.run('syncPull()');
  assert.deepEqual(requests, ['b']);
  requests.length = 0;
  list.push(stamp('restored', 50));
  list[0].size++;
  await a.run('syncPull()');
  assert.deepEqual(requests.sort(), ['a', 'restored']);
  assert.equal(a.run("progress['show/restored'].p"), 15);
});

test('拉取和上传的故障分别恢复，成功的另一方向不能清掉错误状态', async () => {
  const a = app();
  let pullOK = false, pushOK = true;
  a.context.fetch = async (url, opts) => {
    if (opts.method === 'PUT') return new Response(null, { status: pushOK ? 204 : 503 });
    if (url.endsWith('/')) return Response.json([{ name: 'dev-peer.json', type: 'file', size: 50 }]);
    if (!pullOK) return new Response('', { status: 503 });
    return Response.json({ progress: { 'show/good': { p: 10, v: 2 } } });
  };
  await a.run('syncPull()');
  assert.equal(a.run('syncErrors.size > 0'), true);
  await a.run('syncPush()');
  assert.equal(a.run('syncErrors.size > 0'), true, '上传成功不代表已拉到另一台设备的进度');
  pullOK = true;
  a.window.dispatchEvent(new Event('online'));
  await flush();
  assert.equal(a.run("progress['show/good'].p"), 10);
  assert.equal(a.run('syncErrors.size > 0'), false);
  pushOK = false;
  await a.run('syncPush()');
  await a.run('syncPull()');
  assert.equal(a.run('syncErrors.size > 0'), true, '拉取成功不代表上次上传成功');
  pushOK = true;
  await a.run('syncPush()');
  assert.equal(a.run('syncErrors.size > 0'), false);
});

test('本机备份分区类型损坏时可取出正常进度，完整读回前不覆盖原文件', async () => {
  const a = app({ 'podcast.device': 'dev-own', 'podcast.syncPending': true });
  let repaired = false;
  const puts = [];
  a.context.fetch = async (url, opts) => {
    if (opts.method === 'PUT') {
      puts.push(JSON.parse(opts.body));
      return new Response(null, { status: 204 });
    }
    if (url.endsWith('/')) return Response.json([{ name: 'dev-own.json', type: 'file', size: 80 }]);
    return Response.json({ progress: { 'show/old': { p: 57, v: 7 } },
      pins: repaired ? { 'show/old': { on: 1, v: 8 } } : 'broken' });
  };
  await a.run('syncPull()');
  assert.equal(a.run("progress['show/old'].p"), 57);
  assert.equal(a.run('checkOwnBackup'), true);
  assert.equal(a.run('syncSeen[DEVICE_FILE]'), undefined);
  assert.match(a.node('status').textContent, /备份/);
  await a.run('syncPush()');
  assert.equal(puts.length, 0);
  repaired = true;
  await a.run('syncPull()');
  assert.equal(a.run('checkOwnBackup'), false);
  a.fire(1500);
  await flush();
  assert.equal(puts[0].pins['show/old'].on, 1);
  assert.equal(puts[0].progress['show/old'].p, 57);
});

test('本机备份单项损坏时保留其余记录并延后写入，兼容没有预设表的旧设备', async () => {
  for (const bad of [
    { progress: { 'show/bad': { p: -1 } } },
    { pins: { 'show/bad': { on: 4 } } },
    { settings: { speed: 2, speeds: [0, 2] }, settingsV: 9 },
  ]) {
    const a = app({ 'podcast.device': 'dev-own' });
    let repaired = false;
    a.context.fetch = async (url) => {
      if (url.endsWith('/')) return Response.json([{ name: 'dev-own.json', type: 'file' }]);
      const doc = repaired ? { settings: { speed: 1.5 }, settingsV: 10 } : bad;
      return Response.json({ ...doc, progress: { 'show/ok': { p: 33 }, ...doc.progress } });
    };
    await a.run('syncPull()');
    assert.equal(a.run("progress['show/ok'].p"), 33);
    assert.equal(a.run("progress['show/bad'] || pins['show/bad']"), undefined);
    assert.equal(a.run('checkOwnBackup'), true);
    repaired = true;
    await a.run('syncPull()');
    assert.equal(a.run('settings.speed'), 1.5);
    assert.equal(a.run('checkOwnBackup'), false);
  }
});

test('其他设备的损坏分区可单独重试，未损坏的置顶即时生效', async () => {
  const a = app();
  let attempts = 0;
  a.context.fetch = async (url) => {
    if (url.endsWith('/')) return Response.json([{
      name: 'dev-peer.json', size: 150, mtime: new Date(123000).toUTCString(),
    }], { headers: { Date: new Date(125000).toUTCString() } });
    return Response.json({ progress: ++attempts === 1 ? [] : { 'show/ok': { p: 15, v: 3 } },
      pins: { 'show/ok': { on: 1, v: 4 } } });
  };
  await a.run('syncPull()');
  assert.equal(a.run("pins['show/ok'].on"), 1);
  assert.equal(a.run("syncErrors.has('pull')"), true);
  await a.run('syncPull()');
  assert.equal(a.run("progress['show/ok'].p"), 15);
  assert.equal(a.run("syncErrors.has('pull')"), false);
  await a.run('syncPull()');
  assert.equal(attempts, 2);
});

test('服务端同秒同大小的二次写入会再核对一次，稳定后不重复拉取', async () => {
  const a = app();
  let listed = 123000;
  let reads = 0;
  a.context.fetch = async (url) => {
    if (url.endsWith('/')) return Response.json([{
      name: 'dev-peer.json', type: 'file', size: 155, mtime: new Date(123000).toUTCString(),
    }], { headers: { Date: new Date(listed).toUTCString() } });
    return Response.json({ progress: { 'show/1': { p: 40 + reads, v: ++reads } } });
  };
  await a.run('syncPull()');
  listed += 1000;
  await a.run('syncPull()');
  await a.run('syncPull()');
  assert.equal(a.run("progress['show/1'].p"), 41);
  assert.equal(reads, 2);
});

test('异常进度、时间或版本不能阻塞后续有效记录，兼容无版本的旧进度与取消置顶', () => {
  const a = app({ 'podcast.lamport': -5, 'podcast.progress': { 'show/old': 'bad' } });
  a.run(`
    mergeDocs([{
      progress: {
        'show/1': { p: 1, v: Number.MAX_SAFE_INTEGER + 1 },
        'show/boundary': { p: 10, v: Number.MAX_SAFE_INTEGER },
        'show/2': { p: -1, v: 45 },
        'show/3': { p: 33, d: Infinity, v: 66 },
        'show/4': { f: 2, v: 67 },
        'show/empty': { v: 68 },
        'show/invalid': { p: 0, c: -1, v: 70 },
        'show/future': { p: 16, v: 2.5 },
      },
      pins: { 'show/1': { on: 2, v: 68 }, 'show/2': { on: 1, u: -2, v: 69 } },
      settings: { speed: 3 }, settingsV: 1e99
    }, {
      progress: { 'show/1': { p: 9, v: 4 }, 'show/2': { f: 1 }, 'show/3': { p: 7 } },
      pins: { 'show/1': { on: 0, v: 5 } },
      settings: { speed: 1.5 }, settingsV: 3
    }]);
  `);
  assert.equal(a.run('Object.keys(progress).sort().join()'), 'show/1,show/2,show/3');
  assert.equal(a.run("progress['show/1'].p"), 9);
  assert.equal(a.run('settings.speed'), 1.5);
  assert.equal(a.run('settings.pinned.length'), 0);
  assert.equal(a.run('nextVersion()'), 6);
});

test('上传中的新改动不会被上一轮完成误清除', async () => {
  const a = app();
  const writes = [];
  let finish;
  a.context.fetch = async (url, opts) => {
    writes.push(JSON.parse(opts.body));
    if (writes.length === 1) await new Promise((resolve) => { finish = resolve; });
    return new Response(null, { status: 204 });
  };
  a.run("touchProgress('show/1', {p:10}); saveProgress(true)");
  a.fire(1500);
  a.run("touchProgress('show/1', {p:20}); saveProgress(true)");
  finish();
  await flush();
  assert.equal(a.storage.get('podcast.syncPending'), 'true');
  a.fire(1500);
  await flush();
  assert.deepEqual(writes.map((item) => item.progress['show/1'].p), [10, 20]);
  assert.equal(a.storage.get('podcast.syncPending'), 'false');
});

test('缓存打开超时后释放迟到的连接，后续能重新打开和处理版本切换', async () => {
  const a = app();
  const requests = [];
  let closed = 0;
  a.context.indexedDB = {
    open() {
      const req = { result: { close() { closed++; } } };
      requests.push(req);
      return req;
    },
  };
  const first = a.run('dbGetAll()');
  a.fire(3000);
  assert.equal((await first).length, 0);
  const second = a.run('getDB()');
  requests[0].onsuccess();
  assert.equal(closed, 1);
  requests[1].onsuccess();
  const db = await second;
  assert.equal(db, requests[1].result);
  db.onversionchange();
  assert.equal(closed, 2);
  assert.equal(a.run('dbPromise'), null);
});

test('损坏的缓存索引和单条坏数据不阻断新订阅，显示标题不修改原记录', async () => {
  const a = app({ 'podcast.index': { feeds: 'broken' } });
  a.context.fetch = async (url) => {
    if (url.endsWith('/')) return Response.json([]);
    return Response.json({
      feeds: [null, { id: 12 }, { id: 'show', title: 'A·B', episodes: [
        null, { u: null }, { u: 'good.mp3', t: '1·2' }, { u: 'ok.mp3', t: 42 },
      ] }],
    });
  };
  await a.run('boot()');
  assert.equal(a.run("visibleEpisodes().map(it=>it.e.t).join('/')"), '1 2/(无标题)');
  assert.equal(a.run('feeds[0].title'), 'A B');
  assert.equal(a.run("const raw = { episodes: [{t:'A·B'}] }; displayFeed(raw); raw.episodes[0].t"), 'A·B');
});

test('本地落盘失败不保留同步标记，重启时可从各设备重新核对', async () => {
  const a = app({ 'podcast.syncSeenV3': { 'dev-old.json': 'prior' } });
  const setItem = a.context.localStorage.setItem;
  a.context.localStorage.setItem = (key, value) => {
    if (key === 'podcast.progress') throw new Error('quota');
    setItem(key, value);
  };
  a.context.fetch = async (url) => url.endsWith('/') ? Response.json([
    { name: 'dev-peer.json', type: 'file', size: 155, mtime: new Date(123000).toUTCString() },
  ], { headers: { Date: new Date(124000).toUTCString() } }) : Response.json({ progress: { 'show/1': { p: 5 } } });
  await a.run('syncPull()');
  assert.equal(a.run("progress['show/1'].p"), 5);
  assert.equal(a.storage.has('podcast.syncSeenV3'), false);
});

test('发布日期按当地日历区分今天、昨天和前天，不用滚动的 24 小时窗口', () => {
  const a = app();
  a.run('const SystemDate = Date');
  const format = (published, now) => a.run('Date = class extends SystemDate { constructor(ms = ' +
    now.getTime() + ') { super(ms); } }; fmtDate(' + published.getTime() + ')');
  const midnight = new Date(2026, 0, 1, 0, 1);
  assert.equal(format(new Date(2025, 11, 31, 23, 58), midnight), '昨天 23:58');
  assert.equal(format(new Date(2025, 11, 30, 23, 58), midnight), '2 天前');
  assert.equal(format(new Date(2026, 0, 1, 12), midnight), '今天 12:00');
  assert.equal(format(new Date(2026, 0, 2, 12), midnight), '01-02');
  assert.equal(format(new Date(2025, 10, 1), midnight), '2025-11-01');
  assert.equal(format(new Date(2026, 2, 7, 23, 30), new Date(2026, 2, 9, 0, 10)), '2 天前');
  assert.equal(format(new Date(2026, 10, 1, 0, 10), new Date(2026, 10, 2, 23, 50)), '昨天 00:10');
  assert.equal(a.run('fmtDate(9e15)'), '');
  assert.equal(a.run('fmtDur(Infinity)'), '0:00');
});

test('切集和完播保留已加载页数，置顶移动后行、播放标记和进度条仍对应原单集', () => {
  const a = app();
  a.run(`
    settings.hideFinished = true;
    showFeeds([{ id: 'show', title: '测试', episodes: Array.from({length: 240}, (_, i) =>
      ({ g: String(i), u: i + '.mp3', t: '标题' + i, p: 300 - i, d: 100 })) }]);
    renderMore();
    renderMore();
  `);
  const list = a.node('list');
  const rows = () => list.children.filter((el) => el.dataset.id);
  const playing = () => rows().filter((el) => el.className.includes('playing')).map((el) => el.dataset.id);
  const checkOrder = () => {
    assert.equal(rows().map((el) => el.dataset.id).join(), a.run('renderItems.slice(0, rendered).map(it => it.id).join()'));
    assert.equal(list.children.at(-1), a.node('sentinel'));
  };
  const first = rows()[0], adjacent = rows()[139], selected = rows()[140];
  assert.equal(rows().length, 180);
  a.run('current = renderItems[140]; render()');
  assert.equal(rows().length, 180);
  assert.equal(rows()[0], first);
  assert.equal(rows()[139], adjacent);
  assert.equal(rows()[140], selected, '开始播放不能替换刚选中的行');
  assert.deepEqual(playing(), ['show/140']);
  assert.equal(a.run("bars.has('show/140')"), true);
  a.run('current = renderItems[141]; render()');
  assert.deepEqual(playing(), ['show/141']);
  assert.equal(rows()[140], selected, '切换单集后保留原按钮');
  assert.equal(a.run("bars.has('show/140')"), false);
  a.run('toggleDone(renderItems[140])');
  assert.equal(rows().length, 180);
  assert.equal(rows()[139], adjacent);
  assert.deepEqual(playing(), ['show/141']);
  checkOrder();
  a.run('togglePin(renderItems[150])');
  assert.equal(rows()[0].dataset.id, 'show/151');
  assert.equal(rows()[1], first);
  checkOrder();
  a.run('togglePin(renderItems[0]); renderMore()');
  assert.equal(rows().length, 239);
  checkOrder();
  a.run('settings.sortDesc = false; render()');
  assert.equal(rows().length, 60, '主动切换顺序后从第一页开始');
  assert.equal(a.run('bars.size'), 0);
  checkOrder();
});

test('刷新节目资料会更换同 ID 的旧按钮，最近完播与撤回提示可正常移除', () => {
  const a = app();
  a.run(`
    function catalog(name) {
      showFeeds([{id:'show', title:name, episodes:[{u:'same.mp3', t:name, g:'one'}]}]);
    }
    catalog('旧标题');
  `);
  const list = a.node('list');
  const first = list.children[0];
  a.run("catalog('新标题')");
  assert.notEqual(first, list.children[0]);
  assert.equal(list.children[0].dataset.id, 'show/one');
  a.run('readAllFeed(feeds[0]); settings.doneView = true; render(); render()');
  assert.deepEqual(list.children.map((el) => el.className || ''), ['undo-banner', 'ep done', '']);
  a.run('undoReadAll()');
  assert.deepEqual(list.children, [a.node('sentinel')]);
});

test('置顶名次同时用于列表、折叠和连播，取消置顶后恢复发布时间顺序', () => {
  const a = app();
  a.run(`
    feeds = [{ id: 'a', episodes: [{ g: '1', p: 3 }, { g: '2', p: 2 }, { g: '3', p: 1 }] }];
    const [first, second, third] = visibleEpisodes();
    togglePin(third); togglePin(second); current = third;
    settings.pinnedCollapsed = true; render();
  `);
  assert.equal(a.run("view.map(x => x.id).join()"), 'a/3,a/2,a/1');
  assert.equal(a.run("renderItems.map(x => x.id).join()"), 'a/1');
  assert.equal(a.run('nextEpisode().id'), 'a/2');
  a.run('togglePin(third); togglePin(second)');
  assert.equal(a.run("renderItems.map(x => x.id).join()"), 'a/1,a/2,a/3');
});

test('有同步标记但本地进度已丢失或损坏时重新拉取服务器备份', async () => {
  for (const value of [undefined, { 'show/1': 'bad' }]) {
    const a = app({
      'podcast.device': 'dev-local',
      'podcast.settings': { speed: 2, speedsRev: 2 },
      'podcast.progress': value,
      'podcast.pins': {},
      'podcast.syncSeenV3': { 'dev-local.json': 'self', 'dev-peer.json': '123000-155' },
    });
    a.context.fetch = async (url) => url.endsWith('/') ? Response.json(['local', 'peer'].map((name) => ({
      name: 'dev-' + name + '.json', type: 'file', size: 155, mtime: new Date(123000).toUTCString(),
    })), { headers: { Date: new Date(124000).toUTCString() } }) : Response.json({
      progress: { [url.includes('local') ? 'show/1' : 'show/2']: { p: 5, v: 15 } },
    });
    await a.run('syncPull()');
    assert.equal(a.run("progress['show/1'].p"), 5);
    assert.equal(a.run("progress['show/2'].p"), 5);
  }
});

test('倍速和版本同一次落盘，设置写入失败后重启仍能接受这次同步', async () => {
  const a = app({
    'podcast.settings': { speed: 2, speedsRev: 2 },
    'podcast.settingsV': 10, 'podcast.pins': {}, 'podcast.progress': {},
  });
  const setItem = a.context.localStorage.setItem;
  a.context.localStorage.setItem = (key, value) => {
    if (key === 'podcast.settings') throw new Error('quota');
    setItem(key, value);
  };
  const incoming = 'mergeDocs([{settingsV:15, settingsAt:1234, settings:{speed:1.5}}])';
  a.run(incoming);
  assert.equal(a.run('settings.speed'), 1.5);
  assert.equal(a.storage.get('podcast.settingsV'), '10');
  const b = app(Object.fromEntries([...a.storage].map(([k, v]) => [k, JSON.parse(v)])));
  b.run(incoming);
  assert.equal(b.run('settings.speed'), 1.5);
  assert.equal(JSON.parse(b.storage.get('podcast.settings')).settingsV, 15);
});

test('后台旧标签页关闭和补传时保留其他标签的新进度、置顶和倍速', async () => {
  const seed = {
    'podcast.device': 'dev-local', 'podcast.progress': {}, 'podcast.pins': {},
    'podcast.settings': { speed: 2, speedsRev: 2 }, 'podcast.syncSeenV3': { 'dev-local.json': 'self' },
  };
  const a = app(seed);
  const b = app(seed);
  b.context.localStorage = a.context.localStorage;
  a.run(`
    touchProgress('show/1', {p:50,d:120}); saveProgress(true);
    togglePin({id:'show/1',e:{t:'ep'}}); setSpeed(1.5);
  `);
  let uploaded;
  b.context.fetch = async (url, opts) => {
    uploaded = JSON.parse(opts.body);
    return new Response(null, { status: 204 });
  };
  b.window.dispatchEvent(new Event('pagehide'));
  assert.equal(JSON.parse(a.storage.get('podcast.progress'))['show/1'].p, 50);
  a.run("touchProgress('show/2', {p:30,d:120}); saveProgress(true)");
  b.fire(1500);
  await flush();
  assert.equal(uploaded.progress['show/1'].p, 50);
  assert.equal(uploaded.progress['show/2'].p, 30);
  assert.equal(uploaded.pins['show/1'].on, 1);
  assert.equal(uploaded.settings.speed, 1.5);
});

test('启动超时不阻挡订阅展示，读到本机备份前禁止空进度覆盖它', async () => {
  const a = app({
    'podcast.device': 'dev-local', 'podcast.progress': null, 'podcast.pins': {},
    'podcast.settings': { speed: 2, speedsRev: 2 }, 'podcast.syncPending': true,
    'podcast.syncSeenV3': { 'dev-local.json': 'self' },
  });
  let release;
  const writes = [];
  a.context.fetch = async (url, opts) => {
    if (opts.method === 'PUT') {
      writes.push(JSON.parse(opts.body));
      return new Response(null, { status: 204 });
    }
    if (url.endsWith('feeds.json')) return Response.json({ feeds: [{ id: 'show', episodes: [] }] });
    if (url.endsWith('dev-local.json')) return Response.json({ progress: { 'show/1': { p: 51, v: 11 } } });
    await new Promise((resolve) => { release = resolve; });
    return Response.json([{ name: 'dev-local.json', type: 'file', size: 70, mtime: new Date().toUTCString() }]);
  };
  const booted = a.run('boot()');
  await flush();
  a.fire(1500);
  await booted;
  assert.equal(a.run('feeds[0].id'), 'show');
  a.fire(1500);
  await flush();
  assert.equal(writes.length, 0);
  release();
  await flush();
  a.fire(1500);
  await flush();
  assert.equal(writes[0].progress['show/1'].p, 51);
});

test('较新的旧版倍速记录只更新速度，不因同批、跨批或到达顺序改变本机预设', async () => {
  for (const [older, winner, edit] of [[1, 7], [1, 9], [9, 1], [1, 9, true]]) {
    const a = app({
      'podcast.settings': { speed: 1.5, speeds: [1, 1.5, 2.5], speedsRev: 2 },
      'podcast.settingsV': 2,
    });
    const list = Array.from({ length: 9 }, (_, i) => ({
      name: 'dev-' + (i + 1) + '.json', type: 'file', size: 110, mtime: new Date((20 - i) * 1000).toUTCString(),
    }));
    a.context.fetch = async (url) => {
      if (url.endsWith('/')) return Response.json(list);
      const number = Number(url.match(/dev-(\d+)/)[1]);
      if (number === older) return Response.json({ settingsV: 5, settings: { speed: 1, speeds: [1, 2], speedsRev: 2 } });
      if (number !== winner) return Response.json({ progress: {} });
      if (edit) {
        a.node('speedInput').value = '1, 1.5, 2, 3';
        a.run('saveSpeedEdit()');
      }
      return Response.json({ settingsV: 8, settings: { speed: 3, speeds: [1, 3], speedsRev: 1 } });
    };
    await a.run('syncPull()');
    assert.equal(a.run('settings.speed'), 3);
    assert.equal(a.run('settings.speeds.join()'), edit ? '1,1.5,2,3' : '1,1.5,2.5', [older, winner, edit].join());
    assert.equal(a.run('settings.speedsRev'), 2);
  }
});

test('残缺设备列表和失败的备份不会解锁上传，重试时兼容无 type 目录项', async () => {
  const a = app({
    'podcast.device': 'dev-local', 'podcast.progress': { 'show/1': { p: 50, v: 4 } },
    'podcast.pins': {}, 'podcast.settings': { speed: 2, speedsRev: 2 }, 'podcast.syncPending': true,
  });
  let listings = 0;
  const writes = [];
  a.context.fetch = async (url, opts) => {
    if (opts.method === 'PUT') {
      writes.push(JSON.parse(opts.body));
      return new Response(null, { status: 204 });
    }
    if (url.endsWith('/')) {
      if (++listings === 1) return Response.json([], { status: 206, headers: { 'Content-Range': 'bytes 0-1/80' } });
      return Response.json([{ name: 'dev-local.json', size: 80, mtime: new Date().toUTCString() }]);
    }
    if (listings === 2) return new Response('', { status: 502 });
    return Response.json({ progress: { 'show/1': { p: 77, v: 7 } } });
  };
  await a.run('syncPull()');
  assert.equal(a.run('syncErrors.size > 0'), true);
  a.fire(10000);
  await flush();
  assert.equal(writes.length, 0);
  assert.match(a.node('status').textContent, /备份/);
  a.fire(20000);
  await flush();
  a.fire(1500);
  await flush();
  assert.equal(writes[0].progress['show/1'].p, 77);
});

test('读写事务没有回调时会中止并释放连接，不锁死订阅加载和刷新按钮', async () => {
  const a = app({ 'podcast.index': { feeds: [{ id: 'show', title: '旧' }] } });
  const aborted = [];
  a.context.indexedDB = {
    open() {
      const req = { result: { close() {}, transaction(store, mode) {
        return {
          abort: () => aborted.push(mode),
          objectStore: () => ({ getAll() { return {}; }, get() { return {}; }, put() {} }),
        };
      } } };
      queueMicrotask(() => req.onsuccess());
      return req;
    },
  };
  a.context.fetch = async (url) => Response.json(url.endsWith('/') ? [] : { feeds: [{ id: 'show', title: '新', episodes: [] }] });
  const boot = a.run('boot()');
  await flush();
  a.fire(3000);
  await flush();
  assert.equal(a.run('feeds[0].title'), '新');
  a.fire(3000);
  await boot;
  assert.deepEqual(aborted, ['readonly', 'readwrite']);
  assert.equal(a.node('refresh').disabled, false);
});

test('联网补回播放器，刷新音频地址不自动播放，撤回完播后从零开始', async () => {
  const a = app({ 'podcast.current': { id: 'show/1' }, 'podcast.progress': { 'show/1': { p: 50, d: 100 } } });
  let version = 0;
  a.context.fetch = async () => Response.json({
    feeds: [{ id: 'show', episodes: [{ g: '1', u: (++version) + '.mp3', t: '测试', d: 100 }] }],
  });
  await a.run('refresh(false)');
  assert.equal(a.run('current?.id'), 'show/1');
  assert.equal(a.run('pendingSeek'), 50);
  await a.run('refresh(false)');
  assert.equal(a.run('current.e.u'), '2.mp3');
  assert.equal(a.run('wantPlay'), false);
  assert.equal(a.run("audio.getAttribute('src')"), undefined);
  a.run('toggleDone(current); toggleDone(current)');
  assert.equal(a.run('currentPosition()'), 0);
});

test('相同设置版本及时间按文件更新时间降序、文件名升序裁决，不受响应先后影响', async () => {
  const a = app();
  const list = [['b', 2], ['a', 1], ['ab', 2]].map(([name, second]) => ({
    name: 'dev-' + name + '.json', type: 'file', size: 100, mtime: new Date(second * 1000).toUTCString(),
  }));
  const order = [];
  a.context.fetch = async (url) => {
    if (url.endsWith('/')) return Response.json(list);
    const name = url.match(/dev-(\w+)/)[1];
    order.push(name);
    if (name === 'ab') await flush();
    return Response.json({ settingsV: 12, settingsAt: 567, settings: {
      speed: { a: 1, b: 2, ab: 3 }[name], speeds: [1, 2, 3], speedsRev: 2,
    } });
  };
  await a.run('syncPull()');
  assert.deepEqual(order, ['ab', 'b', 'a']);
  assert.equal(a.run('settings.speed'), 3);
});

function loadedPlayer() {
  const a = app({ 'podcast.progress': { 'show/1': { p: 20, d: 120, v: 1, dv: 'one' } } });
  const audio = a.node('player-audio');
  const loads = [], starts = [];
  Object.assign(audio, {
    src: 'https://podcast.test/app/old.mp3', currentTime: 20, duration: 120, readyState: 4, paused: false,
    pause() { this.paused = true; },
    load() { loads.push(this.src); },
    play() { starts.push(this.currentTime); this.paused = false; return Promise.resolve(); },
  });
  a.run(`
    feeds = [{ id: 'show', title: '节目', episodes: [{ g: '1', u: 'old.mp3', t: '单集', d: 120 }] }];
    current = visibleEpisodes()[0];
    lastTime = 20; playedThisPage = true; wantPlay = true;
  `);
  return { ...a, audio, loads, starts };
}

test('暂停后接收最新断点，旧 timeupdate 不覆盖它，继续播放时才定位', () => {
  const a = loadedPlayer();
  a.run(`
    userPause();
    mergeDocs([{progress: {'show/1': {p: 65, d: 120, v: 4}}}]);
    mergeDocs([{progress: {'show/1': {p: 80, d: 120, v: 5}}}]);
  `);
  a.audio.dispatchEvent(new Event('timeupdate'));
  assert.equal(a.audio.currentTime, 20);
  assert.equal(a.run("progress['show/1'].v"), 5);
  assert.equal(a.run('currentPosition()'), 80);
  assert.equal(a.node('plTime').textContent, '1:20 / 2:00');
  assert.deepEqual(a.starts, []);
  a.run('requestPlay()');
  assert.deepEqual(a.starts, [80]);
  assert.deepEqual(a.loads, []);
  a.audio.dispatchEvent(new Event('seeked'));
  a.audio.currentTime = 81;
  a.audio.dispatchEvent(new Event('timeupdate'));
  assert.equal(a.run("progress['show/1'].p"), 81);
});

test('跨端进度不打断播放、系统中断或用户正在进行的定位', () => {
  for (const [prepare, position] of [
    ['', 20],
    ['audio.paused = true', 20],
    ["userPause(); lastAsState = 'interrupted'", 20],
    ['userPause(); audio.seeking = true', 20],
    ['userPause(); seekTo(35)', 35],
  ]) {
    const a = loadedPlayer();
    a.run(prepare);
    a.run("mergeDocs([{progress: {'show/1': {p: 80, d: 120, v: 5}}}])");
    assert.equal(a.run('currentPosition()'), position, prepare);
    assert.equal(a.audio.currentTime, position, prepare);
    assert.deepEqual(a.starts, []);
    assert.deepEqual(a.loads, []);
  }
});

test('暂停后远端可以重置到零，随后手动定位优先于待恢复的断点', () => {
  const a = loadedPlayer();
  a.run("userPause(); mergeDocs([{progress: {'show/1': {p: 0, d: 120, v: 5}}}])");
  assert.equal(a.run('currentPosition()'), 0);
  a.run('seekTo(45); requestPlay()');
  assert.deepEqual(a.starts, [45]);
});

test('相同 GUID 的地址和时长更新不打断播放，旧地址失效后重试用新地址', async () => {
  const a = loadedPlayer();
  a.context.fetch = async () => Response.json({
    feeds: [{ id: 'show', title: '节目', episodes: [{ g: '1', u: 'new.mp3', t: '单集', d: 90 }] }],
  });
  await a.run('refresh(true)');
  assert.equal(a.run('current.e.d'), 90);
  assert.equal(a.run('wantPlay'), true);
  assert.equal(a.audio.src, 'https://podcast.test/app/old.mp3');
  assert.deepEqual(a.loads, []);
  assert.deepEqual(a.starts, []);
  Object.assign(a.audio, { readyState: 0, error: { code: 4 }, paused: true, currentTime: 0 });
  a.run('wantPlay = false; play(visibleEpisodes()[0])');
  assert.deepEqual(a.loads, ['https://podcast.test/app/new.mp3']);
  assert.equal(a.run('pendingSeek'), 20);
});

test('锁屏零倍速暂停期间保持冻结，收到新断点后先定位再恢复速率', () => {
  const a = loadedPlayer();
  const actions = {};
  a.context.navigator.mediaSession = {
    setActionHandler(name, fn) { actions[name] = fn; },
    setPositionState() {},
  };
  a.context.requestAnimationFrame = () => 1;
  a.run(`
    document.hidden = true;
    keepAlive = { play() { return Promise.resolve(); }, pause() {} };
    setupMediaSession();
  `);
  actions.pause();
  assert.equal(a.audio.playbackRate, 0);
  assert.equal(a.audio.paused, false);
  a.run("mergeDocs([{progress: {'show/1': {p: 80, d: 120, v: 5}}}])");
  a.audio.dispatchEvent(new Event('loadedmetadata'));
  a.audio.dispatchEvent(new Event('timeupdate'));
  assert.equal(a.audio.playbackRate, 0);
  assert.equal(a.audio.currentTime, 20);
  assert.equal(a.run("progress['show/1'].v"), 5);
  const rates = [];
  Object.defineProperty(a.audio, 'playbackRate', {
    get() { return rates.at(-1)?.rate ?? 0; },
    set(rate) { rates.push({ rate, at: this.currentTime }); },
  });
  actions.play();
  assert.deepEqual(rates[0], { rate: 2, at: 80 });
  assert.deepEqual(a.starts, [80]);
});

test('暂停后系统回收音源，分批到达的最新断点仍用于重新装源', () => {
  const a = loadedPlayer();
  a.run("userPause(); mergeDocs([{progress: {'show/1': {p: 65, d: 120, v: 4}}}])");
  Object.assign(a.audio, { src: '', readyState: 0, currentTime: 0 });
  a.audio.dispatchEvent(new Event('emptied'));
  a.run("mergeDocs([{progress: {'show/1': {p: 80, d: 120, v: 5}}}]); requestPlay()");
  assert.deepEqual(a.loads, ['https://podcast.test/app/old.mp3']);
  assert.equal(a.run('pendingSeek'), 80);
});

test('重开后还没装源，快进手势的目标不会被稍后完成的同步改写', () => {
  const a = app({ 'podcast.current': { id: 'show/1' }, 'podcast.progress': { 'show/1': { p: 20, v: 1 } } });
  a.run(`
    feeds = [{ id: 'show', title: '节目', episodes: [{ g: '1', u: 'one.mp3', t: '单集', d: 120 }] }];
    restorePlayer();
    seekBy(30);
    mergeDocs([{progress: {'show/1': {p: 80, d: 120, v: 5}}}]);
  `);
  assert.equal(a.run('currentPosition()'), 50);
  assert.equal(a.run("audio.getAttribute('src')"), undefined);
});

function siblingTab(a) {
  const b = app(Object.fromEntries([...a.storage].map(([k, v]) => [k, JSON.parse(v)])));
  b.context.localStorage = a.context.localStorage;
  return b;
}

test('后台播放期间保留另一个标签的完播和撤回，尚未落盘的计时更新不抢占操作', () => {
  for (const ticks of [0, 3]) {
    const a = loadedPlayer();
    const b = siblingTab(a);
    a.context.document.hidden = true;
    a.context.document.dispatchEvent(new Event('visibilitychange'));
    function advance() {
      a.audio.currentTime++;
      a.audio.dispatchEvent(new Event('timeupdate'));
    }
    for (const done of [1, 0]) {
      for (let i = 0; i < ticks; i++) advance();
      const position = a.audio.currentTime;
      b.run("toggleDone({ id: 'show/1', e: { t: '单集', d: 120 } })");
      for (const key of ['podcast.progress', 'podcast.lamport']) {
        a.window.dispatchEvent(Object.assign(new Event('storage'), { key, newValue: a.storage.get(key) }));
      }
      advance();
      a.run('saveProgress(true)');
      const item = JSON.parse(a.storage.get('podcast.progress'))['show/1'];
      assert.equal(item.f, done);
      assert.equal(item.p, position + 1);
      assert.equal(a.audio.paused, false);
    }
  }
});

test('提交旧快照期间已吸收另一标签的新改动，旧请求完成后仍须补传', async () => {
  const a = app({
    'podcast.device': 'dev-local', 'podcast.pins': {}, 'podcast.progress': {},
    'podcast.settings': { speed: 2, speedsRev: 2 }, 'podcast.syncSeenV3': { 'dev-local.json': 'self' },
  });
  const b = siblingTab(a);
  const uploads = [];
  let release;
  a.context.fetch = async (url, opts) => {
    uploads.push(JSON.parse(opts.body).progress);
    if (uploads.length === 1) await new Promise((resolve) => { release = resolve; });
    return new Response(null, { status: 204 });
  };
  a.run("touchProgress('show/1', {p: 12}); saveProgress(true)");
  a.fire(1500);
  b.run("toggleDone({id:'show/2', e:{t:'单集', d:120}})");
  b.window.dispatchEvent(new Event('pagehide'));
  a.window.dispatchEvent(new Event('focus'));
  assert.equal(a.run("progress['show/2'].f"), 1);
  release();
  await flush();
  assert.equal(a.storage.get('podcast.syncPending'), 'true');
  a.fire(1500);
  await flush();
  assert.equal(uploads.length, 2);
  assert.equal(uploads[0]['show/2'], undefined);
  assert.equal(uploads[1]['show/2'].f, 1);
  assert.equal(a.storage.get('podcast.syncPending'), 'false');
});

test('暂停后本机撤销完播从零开始，撤销整批则恢复批次前的断点', () => {
  for (const [operation, expected] of [
    ['toggleDone(current); toggleDone(current)', 0],
    ['readAllFeed(feeds[0]); undoReadAll()', 80],
  ]) {
    const a = loadedPlayer();
    a.run("userPause(); mergeDocs([{progress: {'show/1': {p: 80, d: 120, v: 5}}}])");
    a.run(operation);
    a.audio.dispatchEvent(new Event('timeupdate'));
    assert.equal(a.run('currentPosition()'), expected);
    assert.equal(a.run("progress['show/1'].p"), expected);
    assert.equal(a.audio.currentTime, 20);
    a.run('requestPlay()');
    assert.deepEqual(a.starts, [expected]);
  }
});

test('单集完播和批量撤销不改变正在播放的位置，也不重载音频', () => {
  const a = loadedPlayer();
  a.run('toggleDone(current); toggleDone(current); readAllFeed(feeds[0]); undoReadAll()');
  assert.equal(a.run('currentPosition()'), 20);
  assert.equal(a.audio.paused, false);
  assert.deepEqual(a.loads, []);
  assert.deepEqual(a.starts, []);
});
