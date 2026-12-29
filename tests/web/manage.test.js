// 加载真正的管理面板，仅替换 DOM、请求与时钟，不连接服务或触发真实操作。
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { test } = require('node:test');
const vm = require('node:vm');
const source = readFileSync(join(__dirname, '../../www/manage.js'), 'utf8');
const flush = () => new Promise((resolve) => setImmediate(resolve));
const sample = {
  Paused: false, Capacity: 1000, Free: 800,
  Channels: [{ ID: 'a', Title: '节目·A', Provider: 'rss', Ready: 1, Total: 2, Failed: 1, Pending: 0, Errors: null }],
  State: { a: { Enabled: true, Busy: false } },
};

function panel({ legacy = false } = {}) {
  const jobs = new Set(), nodes = new Map(), requests = [];
  const node = (id) => {
    if (!nodes.has(id)) nodes.set(id, {
      style: {}, value: '', hidden: true,
      showModal() { this.open = true; }, close() { this.open = false; },
    });
    return nodes.get(id);
  };
  const root = {
    querySelector: (selector) => node(selector.slice(1)),
    addEventListener(type, handle) { this[type] = handle; },
  };
  const document = Object.assign(new EventTarget(), { baseURI: 'https://podcast.test/client/' });
  const context = vm.createContext({
    document, URL, AbortController,
    AbortSignal: legacy ? {} : AbortSignal,
    fetch(url, options) {
      assert.equal(url.href, 'https://podcast.test/client/feeds/api/dashboard');
      return new Promise((answer, reject) => requests.push({
        ...options, answer, reject, json: (body) => answer(Response.json(body)),
      }));
    },
    setTimeout(fn, ms) { const job = { fn, ms }; jobs.add(job); return job; },
    clearTimeout(job) { jobs.delete(job); },
  });
  vm.runInContext(source.replace('export function mount', 'function mount'), context, { filename: 'manage.js' });
  const dispose = context.mount({ attachShadow: () => root }, () => {});
  function fire(ms) {
    const waiting = [...jobs].filter((j) => j.ms === ms);
    assert.equal(waiting.length, 1, ms + 'ms 定时器数量有误');
    jobs.delete(waiting[0]);
    waiting[0].fn();
  }
  const click = (dataset) => root.click({ target: { closest: () => ({ dataset }) } });
  function visible(show) {
    document.hidden = !show;
    document.dispatchEvent(new Event('visibilitychange'));
  }
  return { node, requests, jobs, click, fire, visible, dispose };
}

test('单源状态、错误明细或节目大小缺失时仍可阅读，状态未知的源不可提交', async () => {
  const p = panel();
  p.requests[0].json({
    ...sample, Channels: [...sample.Channels, { ...sample.Channels[0], ID: 'b' }],
    Tasks: [{ Stage: 'download', Title: '下载' }, { Stage: 'queued', Title: '等待' }],
  });
  await flush();
  assert.equal(p.node('problem').hidden, true);
  assert.match(p.node('rows').innerHTML, /节目 A/);
  assert.match(p.node('rows').innerHTML, /data-id="b" disabled/);
  assert.doesNotMatch(p.node('cards').innerHTML + p.node('jobs').innerHTML, /NaN|undefined/);
  assert.match(p.node('tabs').innerHTML, /进行中 1.*排队 1/);
  p.click({ tab: 'failed' });
  assert.match(p.node('jobs').innerHTML, /1 集失败/);
  p.click({ action: 'retry', id: 'b' });
  assert.equal(p.requests.length, 1);
  assert.equal(p.dispose(), false);
});

test('轮询失败保留上次列表，切换筛选不会重新启用旧操作，恢复后可再次提交', async () => {
  const p = panel();
  p.requests[0].json(sample);
  await flush();
  p.fire(5000);
  p.requests[1].json({ Channels: [null] });
  await flush();
  assert.equal(p.node('problem').hidden, false);
  p.node('query').oninput();
  p.click({ tab: 'failed' });
  assert.match(p.node('rows').innerHTML, /data-id="a" disabled/);
  assert.equal(p.node('all').disabled, true);
  p.click({ action: 'refresh', id: 'a' });
  assert.equal(p.requests.length, 2);
  p.fire(5000);
  p.requests[2].json(sample);
  await flush();
  assert.equal(p.node('problem').hidden, true);
  assert.equal(p.node('all').disabled, false);
  p.dispose();
});

test('重复的订阅 ID 和局部响应不能替换管理列表或开启提交按钮', async () => {
  const p = panel();
  p.requests[0].json(sample);
  await flush();
  for (const reply of [
    Response.json({ ...sample, Channels: [...sample.Channels, ...sample.Channels] }),
    Response.json({ ...sample, Channels: [] }, { headers: { 'Content-Range': 'bytes 0-99/1050' } }),
  ]) {
    p.fire(5000);
    p.requests.at(-1).answer(reply);
    await flush();
    assert.equal(p.node('problem').hidden, false);
    assert.equal(p.node('all').disabled, true);
    assert.match(p.node('rows').innerHTML, /节目 A/);
    assert.match(p.node('rows').innerHTML, /data-id="a" disabled/);
  }
  assert.equal(p.dispose(), false);
});

test('不完整或格式错误的回执不算提交成功，随后仅查询一次状态', async () => {
  for (const response of [
    Response.json({ accepted: '1' }), Response.json({ accepted: -1 }),
    Response.json({ accepted: 1 }, { headers: { 'Content-Range': 'bytes 0-20/40' } }),
    Response.json({ message: 'queued' }),
  ]) {
    const p = panel();
    p.requests[0].json(sample);
    await flush();
    p.click({ action: 'refresh', id: 'a' });
    p.requests[1].answer(response);
    await flush();
    assert.match(p.node('notice').textContent, /请求未确认/);
    assert.equal(p.requests.length, 3);
    assert.equal(p.requests[2].method, undefined);
    assert.equal(p.dispose(), false);
  }
});

test('提交取代轮询，旧响应不回写，确认后仅在读回新状态时重新启用操作', async () => {
  const p = panel();
  p.requests[0].json(sample);
  await flush();
  p.fire(5000);
  p.click({ action: 'retry', id: 'a' });
  p.click({ action: 'retry', id: 'a' });
  assert.equal(p.requests[1].signal.aborted, true);
  assert.equal(p.requests.length, 3);
  assert.equal(p.requests[2].method, 'POST');
  assert.equal(p.requests[2].headers['X-Podcast-Action'], 'manage');
  assert.deepEqual(JSON.parse(p.requests[2].body), { Action: 'retry', Feed: 'a' });
  p.requests[1].json({ ...sample, Channels: [] });
  p.requests[2].json({ accepted: 1 });
  await flush();
  assert.match(p.node('rows').innerHTML, /data-id="a" disabled/);
  p.click({ action: 'retry', id: 'a' });
  assert.equal(p.requests.length, 4);
  p.requests[3].json(sample);
  await flush();
  assert.equal(p.node('all').disabled, false);
  assert.equal(p.dispose(), true);
  assert.equal(p.jobs.size, 0);
});

test('关闭面板等待已提交动作，仅抓取或重试确实受理时通知播放器刷新', async () => {
  for (const [action, accepted, changed] of [['refresh', 2, true], ['retry', 0, false], ['pause', 1, false]]) {
    const p = panel();
    p.requests[0].json(sample);
    await flush();
    if (action === 'pause') {
      p.node('pause').onclick();
      assert.equal(p.requests.length, 1);
      p.node('yes').onclick();
    } else p.click({ action, id: 'a' });
    const done = p.dispose();
    p.requests[1].json({ accepted });
    assert.equal(await done, changed);
    await flush();
    assert.equal(p.requests.length, 2);
    assert.equal(p.node('notice').hidden, true);
    assert.equal(p.jobs.size, 0);
  }
});

test('没有 AbortSignal.timeout 时仍覆盖响应正文超时，关闭面板取消正在进行的读取', async () => {
  const p = panel({ legacy: true });
  const read = p.requests[0];
  read.answer({ ok: true, status: 200, headers: new Headers(), json: () => new Promise((resolve, reject) => {
    read.signal.addEventListener('abort', () => reject(read.signal.reason));
  }) });
  await flush();
  p.fire(12000);
  await flush();
  assert.equal(p.node('problem').hidden, false);
  p.fire(5000);
  assert.equal(p.dispose(), false);
  assert.equal(p.requests[1].signal.aborted, true);
  p.requests[1].json(sample);
  await flush();
  assert.equal(p.node('problem').hidden, false);
  assert.equal(p.jobs.size, 0);
});

test('提交超时只查询状态，不自动重发，也不误报订阅已更新', async () => {
  const p = panel();
  p.requests[0].json(sample);
  await flush();
  p.node('all').onclick();
  assert.equal(p.requests.length, 1);
  p.node('yes').onclick();
  const post = p.requests[1];
  assert.deepEqual(JSON.parse(post.body), { Action: 'refresh', Feed: '*' });
  post.signal.addEventListener('abort', () => post.reject(post.signal.reason));
  p.fire(12000);
  await flush();
  assert.match(p.node('notice').textContent, /请求未确认/);
  assert.equal(p.requests.length, 3);
  assert.equal(p.requests[2].method, undefined);
  p.requests[2].json(sample);
  await flush();
  assert.equal(p.node('all').disabled, false);
  assert.equal(p.dispose(), false);
  assert.equal(p.jobs.size, 0);
});

test('面板转到后台不轮询，保留已提交的动作，回到前台立即校验一次', async () => {
  const p = panel();
  p.requests[0].json(sample);
  await flush();
  p.visible(false);
  assert.equal(p.jobs.size, 0);
  p.visible(true);
  assert.equal(p.node('all').disabled, true);
  p.requests[1].json(sample);
  await flush();
  p.click({ action: 'refresh', id: 'a' });
  p.visible(false);
  assert.equal(p.requests[2].signal.aborted, false);
  p.requests[2].json({ accepted: 1 });
  await flush();
  assert.equal(p.requests.length, 3);
  p.visible(true);
  assert.equal(p.requests.length, 4);
  p.requests[3].json(sample);
  await flush();
  assert.equal(p.dispose(), true);
  p.visible(false);
  p.visible(true);
  assert.equal(p.requests.length, 4);
});
