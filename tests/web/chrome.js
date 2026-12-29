// 可选的真实浏览器回归。测试只访问回环服务，不使用现有浏览器配置或订阅。
'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { spawn } = require('node:child_process');
const { once } = require('node:events');
const { readFileSync, mkdtempSync, rmSync } = require('node:fs');
const { createServer } = require('node:http');
const { tmpdir } = require('node:os');
const { join } = require('node:path');
const { gzipSync } = require('node:zlib');

const read = (name) => readFileSync(join(__dirname, '../../www', name));
const mime = {
  html: 'text/html', css: 'text/css', js: 'text/javascript', webmanifest: 'application/manifest+json',
  mp3: 'audio/mpeg', png: 'image/png', svg: 'image/svg+xml', woff2: 'font/woff2',
};
const chrome = process.env.CHROME_BIN || (process.platform === 'darwin'
  ? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome' : 'chromium');

// 本函数的源码在临时页面中执行。每个 frame 都是同源但独立的应用实例。
async function exercise(version) {
  const check = (ok, message) => { if (!ok) throw new Error(message); };
  const frame = () => new Promise((resolve) => {
    const element = document.createElement('iframe');
    element.src = '/frame';
    element.onload = () => resolve(element.contentWindow);
    document.body.append(element);
  });
  const bundle = (id) => Response.json({
    feeds: [{ id: 'show', title: id, episodes: [{ g: id, t: id, u: 'audio.mp3' }] }],
  }, { headers: { ETag: '"' + id + '"' } });
  const until = async (condition) => {
    for (let i = 0; i < 150; i++) {
      if (await condition()) return;
      await new Promise((resolve) => setTimeout(resolve, 40));
    }
    throw new Error('等待状态变化超时');
  };
  try {
    const a = await frame(), b = await frame();
    let release;
    a.fetch = () => new Promise((resolve) => { release = resolve; });
    b.fetch = async () => bundle('new');
    const slow = a.refresh(false);
    await b.refresh(true);
    release(bundle('old'));
    await slow;
    const index = JSON.parse(localStorage.getItem('podcast.index'));
    const stored = (await a.dbGetAll()).find((r) => r.id === 'show');
    check([a.firstTitle(), b.firstTitle(), index?.feeds[0].title, stored?.episodes[0].g]
      .every((name) => name === 'new'), '慢页面覆盖了新目录');
    localStorage.removeItem('podcast.index');
    const c = await frame();
    await c.restoreCachedFeeds();
    check(c.firstTitle() === 'new', '缺少 localStorage 索引时未从 IndexedDB 恢复');

    const path = '/api/feeds.json';
    const oldVersion = 'podcast-v' + (version - 1);
    const prior = await caches.open(oldVersion);
    for (const [id, suffix, age] of [['latest', '?refresh=1', 5], ['previous', '', 15]]) {
      const res = bundle(id);
      res.headers.set('Date', new Date(Date.now() - age * 1000).toUTCString());
      await prior.put(path + suffix, res);
    }
    await caches.open('unrelated-cache');
    await navigator.serviceWorker.register('/sw.js');
    await navigator.serviceWorker.ready;
    await until(() => navigator.serviceWorker.controller);
    const offline = async () => {
      const res = await fetch(path + '?offline=1', { cache: 'no-store' });
      check(res.headers.get('X-Podcast-Offline') === '1', '缺少离线标志');
      return (await res.json()).feeds[0].title;
    };
    check(await offline() === 'latest', '升级未迁移较新的强刷目录');
    const keys = await caches.keys();
    check(!keys.includes(oldVersion) && keys.includes('unrelated-cache'), '升级清理范围有误');

    // 让旧请求等到新包真正写入 Cache Storage 后才返回，无需猜测网络和写盘延迟。
    const older = fetch(path + '?id=slow', { cache: 'no-store' });
    await fetch('/seen');
    await (await fetch(path + '?id=fresh&refresh=1', { cache: 'no-store' })).json();
    const cache = await caches.open('podcast-v' + version);
    await until(async () => (await (await cache.match(path))?.json())?.feeds[0].title === 'fresh');
    await fetch('/release');
    await (await older).json();
    check(await offline() === 'fresh', 'Worker 回退到了较早的响应');

    const range = await fetch('/silence.mp3', { headers: { Range: 'bytes=0-1' } });
    check(range.status === 206 && /^bytes 0-1\/[0-9]+$/.test(range.headers.get('Content-Range')) &&
      (await range.arrayBuffer()).byteLength === 2, '离线媒体分段读取失败');
    const cold = await frame();
    cold.fetch = async (url) => String(url).endsWith('/') ? Response.json([])
      : fetch(path + '?offline=1', { cache: 'no-store' });
    await cold.boot();
    check(cold.firstTitle() === 'new', '离线重开时覆盖了已有的本地目录');

    // 用真实行按钮操作长列表，音频仅用仓库的静音轨，浏览器进程也保持静音。
    const page = await frame();
    page.showFeeds([{ id: 'long', title: '长列表', episodes: Array.from({ length: 360 }, (_, i) => ({
      g: String(i), t: '单集' + i, p: 360 - i, u: 'silence.mp3',
    })) }]);
    for (let i = 0; i < 4; i++) page.renderMore();
    const list = page.document.getElementById('list');
    const row = (i) => list.querySelector('[data-id="long/' + i + '"]');
    list.scrollTop = row(278).offsetTop - 60;
    const top = list.scrollTop, neighbor = row(277);
    check(top > 10000, '没有进入长列表深处');
    const play = row(278).querySelector('.ep-slide');
    check(play.tagName === 'BUTTON' && play.getAttribute('aria-label').includes('单集278'), '播放按钮不可访问');
    const done = row(278).querySelector('.ep-done');
    done.focus({ preventScroll: true });
    check(row(278).classList.contains('open-right'), '键盘没有展开操作项');
    done.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }));
    check(!row(278).classList.contains('open-right') && page.document.activeElement === play, '退出抽屉后焦点丢失');
    row(278).querySelector('.ep-title').click();
    check(row(278)?.classList.contains('playing') && row(277) === neighbor, '播放时重建了其余行');
    check(play.getAttribute('aria-current') === 'true' && page.document.activeElement === play, '切集后焦点丢失');
    check(Math.abs(list.scrollTop - top) < 100, '切集时丢失滚动位置');
    row(279).querySelector('.ep-done').click();
    check(!row(279) && row(277) === neighbor && Math.abs(list.scrollTop - top) < 100, '完播时丢失滚动位置');
    page.document.getElementById('plClose').click();
    await fetch('/result', { method: 'POST', body: 'ok' });
  } catch (error) {
    await fetch('/result', { method: 'POST', body: error.stack || String(error) });
  }
}

test('Chrome 两页刷新、旧缓存升级、离线重开、静音轨 Range 和长列表播放', async (t) => {
  const html = read('index.html').toString().replace('src="app.js"', 'src="frame.js"');
  // 只延后自动启动，并提供一个只读断言入口。应用、数据库、Worker 均使用仓库源码。
  const app = read('app.js').toString().replace(/\nboot\(\);\s*$/, '\nwindow.firstTitle = () => feeds[0]?.title;');
  const version = Number(/const CACHE_NUMBER = (\d+)/.exec(read('sw.js'))?.[1]);
  assert.ok(version && app.includes('window.firstTitle'));
  const profile = mkdtempSync(join(tmpdir(), 'podcast-browser-'));
  const { promise, resolve, reject } = Promise.withResolvers();
  const seen = Promise.withResolvers(), release = Promise.withResolvers();
  const server = createServer(async (req, res) => {
    const { pathname: path, searchParams } = new URL(req.url, 'http://127.0.0.1');
    const send = (data, type = 'text/html') => {
      res.setHeader('Content-Type', type);
      res.end(data);
    };
    if (path === '/run') return send('<!doctype html><meta charset="utf-8"><body><script>(' +
      exercise.toString() + ')(' + version + ')</script>');
    if (path === '/frame') return send(html);
    if (path === '/frame.js') return send(app, mime.js);
    if (path === '/seen') { await seen.promise; return send('ok'); }
    if (path === '/release') { release.resolve(); return send('ok'); }
    if (path === '/result' && req.method === 'POST') {
      let report = '';
      for await (const chunk of req) report += chunk;
      send('ok');
      return resolve(report);
    }
    if (path === '/api/feeds.json') {
      if (searchParams.has('offline')) return req.socket.destroy();
      const id = searchParams.get('id');
      if (id === 'slow') { seen.resolve(); await release.promise; }
      res.setHeader('Content-Encoding', 'gzip');
      res.setHeader('Cache-Control', 'no-cache');
      res.setHeader('ETag', '"' + id + '"');
      const data = { feeds: [{ id: 'show', title: id, episodes: [{ g: id, u: 'sample.mp3' }] }] };
      return send(gzipSync(JSON.stringify(data)), 'application/json');
    }
    const name = path === '/' ? 'index.html' : path.slice(1);
    if (/^(?:icons\/|fonts\/)?[\w-]+\.[\w]+$/.test(name) && Object.hasOwn(mime, name.split('.').pop())) {
      try { return send(read(name), mime[name.split('.').pop()]); } catch {}
    }
    res.writeHead(404).end();
  });
  let child, timer;
  t.after(async () => {
    clearTimeout(timer);
    release.resolve();
    seen.resolve();
    server.close();
    server.closeAllConnections();
    if (child?.pid && child.exitCode === null && !child.signalCode) {
      const closed = once(child, 'close');
      child.kill('SIGTERM');
      const force = setTimeout(() => child.kill('SIGKILL'), 3000);
      await closed;
      clearTimeout(force);
    }
    rmSync(profile, { recursive: true, force: true, maxRetries: 5 });
  });
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  timer = setTimeout(() => reject(new Error('Chrome 测试超时')), 45000);
  child = spawn(chrome, ['--headless', '--user-data-dir=' + profile, '--disable-background-networking',
    '--disable-sync', '--no-first-run', '--no-default-browser-check', '--disable-extensions', '--mute-audio',
    '--disable-component-update', '--no-proxy-server', '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
    'http://127.0.0.1:' + server.address().port + '/run'], { stdio: 'ignore' });
  child.once('error', reject);
  child.once('exit', (code) => reject(new Error('Chrome 提前退出 ' + code)));
  assert.equal(await promise, 'ok');
});
