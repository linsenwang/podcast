/* 极简播客客户端
 * 数据源：/api/feeds.json（服务端把 40+ 个 RSS 解析成精简条目包）
 * 缓存：订阅列表与单集一起存入 IndexedDB，兼容原来的 localStorage 索引
 * 进度：localStorage + 跨设备同步（每台设备一个文件，按条目逻辑版本合并）
 * 完播 = 播到 98% 以上或手动标记
 */
'use strict';

/* ================= 常量 ================= */
const API_URL = new URL('api/feeds.json', document.baseURI).href; // 服务端打好包的订阅
const SYNC_BASE = new URL('sync/', document.baseURI).href;  // nginx WebDAV 目录
const THUMB_BASE = new URL('thumb', document.baseURI).href;  // 服务端缩略图接口
const COVER_FALLBACK = new URL('icons/icon-192.png', document.baseURI).href; // 没封面时的占位图（PWA 图标）
const REFRESH_TIMEOUT_MS = 45000;   // 整包最多等这么久；服务端回源慢也不能一直挂着
const CACHE_TIMEOUT_MS = 3000;      // IndexedDB 打开或事务阻塞时仍要能从网络打开订阅
const SYNC_TIMEOUT_MS = 15000;     // 单个同步请求的上限；网络差时 5 秒容易把设备文件截断
const SYNC_BOOT_WAIT_MS = 1500;    // 启动时最多等同步这么久，剩下的转到后台
const PAGE_SIZE = 60;              // 列表分批渲染，避免一次塞几千个节点
const DONE_RATIO = 0.98;           // 播到这里就算完播
const SPEEDS_REV = 2;               // 倍速预设表改版号：rev 2 起固定为 1.25/1.5/2/3
const DEFAULT_SPEEDS = [1.25, 1.5, 2, 3];
const DEFAULT_SPEED = 2;            // 默认播放倍速
const THEMES = ['auto', 'light', 'dark'];
const BACK_SEC = 10;                // 后退秒数，与 icons/replay_10.svg 上的数字一致
const FWD_SEC = 30;                 // 前进秒数，与 icons/forward_30.svg 上的数字一致
const PUSH_EVERY = 20 * 1000;       // 播放中最多这么久推进一次云端
const PULL_EVERY = 60 * 1000;       // 回到前台时，距上次拉取超过这么久才再拉
// 真机诊断用：每次改播放逻辑都改一下这个标记，才能从同步文件里确认手机上
// 跑的到底是哪一版（iOS 的 PWA 可能几天都不重新加载页面）。
const BUILD = '2026-12-29.5-sync';
const LS_INDEX = 'podcast.index';
const LS_FEED_REQUEST = 'podcast.feedRequestAt';
const LS_SETTINGS = 'podcast.settings';
const LS_PROGRESS = 'podcast.progress';
const LS_PINS = 'podcast.pins';     // 置顶状态（按单集记版本），和进度一起跨设备合并
const LS_CURRENT = 'podcast.current'; // 上次播放的单集（iOS 后台被回收后用来把播放器摆回来）
const LS_DEVICE = 'podcast.device';
const LS_SETTINGS_AT = 'podcast.settingsAt';
const LS_SETTINGS_V = 'podcast.settingsV';
const LS_LAMPORT = 'podcast.lamport';
const LS_SYNC_SEEN = 'podcast.syncSeenV3'; // 每台设备上次成功合并的文件时间和大小
const LS_SYNC_PENDING = 'podcast.syncPending'; // 退出前没来得及上传，重启后接着传
const LS_DIAG = 'podcast.diag';     // 最近一段播放事件，跟同步一起上传，供真机排查

const nativePlayback = window.webkit?.messageHandlers?.podcastPlayback || null;

const $ = (id) => document.getElementById(id);
const sentinel = $('sentinel');
const delay = (ms) => new Promise((r) => setTimeout(r, ms));

/* ================= 本地存储 ================= */
// 同源标签页共用一个设备文件。只在落盘、上传或回前台时比较原始串，
// 内容没变就不重复解析整份进度，也不在每次 timeupdate 中扫描历史。
const sharedValues = new Map([[LS_PROGRESS, null], [LS_PINS, null], [LS_SETTINGS, null]]);
function readLS(key, def) {
  try {
    const v = localStorage.getItem(key);
    if (sharedValues.has(key)) sharedValues.set(key, v);
    return v == null ? def : JSON.parse(v);
  } catch (_) { return def; }
}
let canSaveSyncStamps = true;
let syncSeen = readLS(LS_SYNC_SEEN, {});
if (!isObject(syncSeen)) syncSeen = {};
function forgetSyncStamps() {
  syncSeen = {};
  try { localStorage.removeItem(LS_SYNC_SEEN); } catch (_) {}
}
function writeLS(key, val) {
  try {
    const raw = JSON.stringify(val);
    localStorage.setItem(key, raw);
    if (sharedValues.has(key)) sharedValues.set(key, raw);
    return true;
  } catch (_) {
    if ([LS_PROGRESS, LS_PINS, LS_SETTINGS, LS_SETTINGS_V, LS_SETTINGS_AT].includes(key)) {
      // 例如配额用满，合并结果只留在内存。重开时需要重新核对服务器上的备份。
      canSaveSyncStamps = false;
      forgetSyncStamps();
    }
    return false;
  }
}

// 和 iOS 同步协议及本页的倍速编辑器保持一致。错误倍速可能让 WebKit 直接抛异常。
function validSpeed(v) { return Number.isFinite(v) && v >= 0.5 && v <= 4; }
function validSpeeds(list) {
  return Array.isArray(list) && list.length > 0 && list.length <= 12 && list.every(validSpeed);
}
function isObject(v) { return v !== null && typeof v === 'object' && !Array.isArray(v); }
function validVersion(v) { return Number.isSafeInteger(v) && v >= 0 && v < Number.MAX_SAFE_INTEGER; }
function validTime(t) { return Number.isFinite(t) && t >= 0 && t <= Number.MAX_SAFE_INTEGER; }
// 旧客户端可以缺少预设。已有的本机预设损坏时，不能让修复用的默认值沿用旧版本。
function validLocalSettings(value, version, at) {
  return validSpeed(value?.speed) && validVersion(version) && validTime(at)
    && (value.speeds == null || validSpeeds(value.speeds))
    && (value.speedsRev == null || (validVersion(value.speedsRev) && value.speedsRev > 0));
}
function validRecord(item, pin) {
  if (!isObject(item) || (item.v != null && !validVersion(item.v))
      || (item.dv != null && typeof item.dv !== 'string')) return false;
  if (item.f != null && item.f !== 0 && item.f !== 1) return false;
  if (item.on != null && item.on !== 0 && item.on !== 1) return false;
  if (pin ? item.on == null : item.p == null && item.f == null) return false;
  return (item.p == null || validTime(item.p)) && (item.d == null || validTime(item.d))
    && (item.c == null || validTime(item.c)) && (item.u == null || validTime(item.u));
}
function readRecords(key, pin) {
  const data = readLS(key, null);
  const records = Object.create(null);
  let intact = isObject(data);
  if (intact) {
    for (const id in data) {
      if (validRecord(data[id], pin)) records[id] = data[id];
      else intact = false;
    }
  }
  if (!intact) {
    // 本地数据丢失或损坏后，不能再凭旧文件标记跳过云端备份。
    forgetSyncStamps();
    writeLS(key, records);
  }
  return records;
}

const savedSettings = readLS(LS_SETTINGS, null);
let settings = Object.assign(
  { hideFinished: true, sortDesc: true, feed: '', speed: DEFAULT_SPEED, speeds: null, speedsRev: 1, theme: 'auto', doneView: false, pinned: [], pinnedCollapsed: false },
  isObject(savedSettings) ? savedSettings : {}
);
// 兜住历史数据 / 手改坏的值
if (!validSpeeds(settings.speeds)) settings.speeds = DEFAULT_SPEEDS.slice();
if (!validVersion(settings.speedsRev) || !settings.speedsRev) settings.speedsRev = 1;
if (THEMES.indexOf(settings.theme) < 0) settings.theme = 'auto';
if (!validSpeed(settings.speed)) settings.speed = DEFAULT_SPEED;
settings.pinned = Array.isArray(settings.pinned)
  ? settings.pinned.filter((id) => typeof id === 'string' && id.indexOf('/') > 0)
  : [];
settings.pinnedCollapsed = !!settings.pinnedCollapsed;   // 置顶栏是否收起，只存本机

const progress = readRecords(LS_PROGRESS, false);
// 倍速预设的版本/时间：优先用逻辑版本（和进度用同一个时钟），时间只作老数据的兜底
let settingsAt = settings.settingsAt ?? readLS(LS_SETTINGS_AT, 0);
let settingsV = settings.settingsV ?? readLS(LS_SETTINGS_V, 0);
if (!validLocalSettings(savedSettings, settingsV, settingsAt)) {
  // 先接收已有设备的倍速，避免给默认值生成比备份更高的版本。
  settingsAt = settingsV = 0;
  settings.speedsRev = SPEEDS_REV;
  forgetSyncStamps();
  writeLS(LS_SETTINGS, { ...settings, settingsAt, settingsV });
}

let lastSave = 0;
// 播放中 timeupdate 很密，进度最多 5 秒落一次盘；落盘顺带把同步推送排上
function saveProgress(force) {
  const now = Date.now();
  if (!force && now - lastSave < 5000) return;
  lastSave = now;
  mergeOtherTabs();
  writeLS(LS_PROGRESS, progress);
  writeLS(LS_LAMPORT, lamport);      // 逻辑时钟跟着进度一起落盘
  schedulePush(force ? 1500 : PUSH_EVERY);
}
function saveSettings(updateVersion = false) {
  if (!updateVersion) mergeOtherTabs();
  // 倍速和版本必须一起落盘。只在成功后更新老客户端读取的独立版本键。
  if (!writeLS(LS_SETTINGS, { ...settings, settingsAt, settingsV }) || !updateVersion) return;
  writeLS(LS_SETTINGS_AT, settingsAt);
  writeLS(LS_SETTINGS_V, settingsV);
}

/* ================= 跨设备同步 =================
 * 存储端是 nginx 的 WebDAV 目录 /sync/（见 podcast/nginx.conf）。
 * 每台设备只写自己那个文件（dev-xxxx.json），读的时候把别人的全拉下来合并，
 * 所以没有"谁把谁覆盖了"的问题。合并规则：
 *   - 单集进度：逐条比逻辑版本 v，大的赢 —— 不按墙上时钟算
 *   - 倍速预设：整块比逻辑版本 settingsV，同样按动作先后，老数据才退回比时间
 *
 * 为什么进度不能用时间：设备间时钟可能差十几分钟，而"动作的先后"才是真语义。
 * 典型翻车：手机播完了一集（动作 5），但那次上传卡住没上去；电脑上那条更早的
 * "未播"记录（动作 2）却因为电脑时钟快而被判成"更新"，完播就这么丢了。
 * 改用 Lamport 逻辑时钟：本地每改一次进度 v+1；合并时把本地时钟推到见过的
 * 最大版本之后，于是"后发生的动作"一定拿到更大的 v，跟时钟准不准无关。
 * v 相同时（两台设备并发改同一条）再用设备标签 dv 定序，保证各设备算出同一个结果。
 */
let deviceId = readLS(LS_DEVICE, null);
const knownDevice = typeof deviceId === 'string' && /^dev-[a-z0-9]+$/.test(deviceId);
if (!knownDevice) {
  deviceId = 'dev-' + Math.random().toString(36).slice(2, 10);
  writeLS(LS_DEVICE, deviceId);
}
const DEVICE_FILE = deviceId + '.json';
const DEV_TAG = deviceId.slice(-3);          // 版本相同时的确定性裁决依据

let lamport = readLS(LS_LAMPORT, 0);
if (!validVersion(lamport)) lamport = 0;

function nextVersion() {
  if (lamport < Number.MAX_SAFE_INTEGER - 1) lamport++;
  return lamport;
}

// 置顶状态：按单集记 { on, v, dv }，和进度一样按逻辑版本合并。
// 老版本只把 id 数组存在 settings.pinned 里，第一次启动时迁移成带版本的记录；
// 迁移出来的 v 按原数组顺序递增，所以先置顶的仍然排在前面。
const pins = readRecords(LS_PINS, true);
// localStorage 多个键不能原子提交。页面在写到一半时被回收，下次也要从最大版本接着走。
bumpLamport(settingsV);
for (const id in progress) bumpLamport(progress[id]?.v);
for (const id in pins) bumpLamport(pins[id]?.v);
if (!Object.keys(pins).length
    && Array.isArray(settings.pinned) && settings.pinned.length) {
  for (const id of settings.pinned) {
    if (typeof id === 'string' && id.indexOf('/') > 0) {
      pins[id] = { on: 1, v: nextVersion(), dv: DEV_TAG };
    }
  }
  writeLS(LS_PINS, pins);
  writeLS(LS_LAMPORT, lamport);
}

// 排序、绘制及连播共用一份名次表，避免在每次比较单集时遍历置顶列表。
let pinRanks;
function rebuildPinned() {
  settings.pinned = Object.keys(pins)
    .filter((id) => pins[id] && pins[id].on === 1)
    .sort((a, b) => {
      const va = Number(pins[a].v) || 0, vb = Number(pins[b].v) || 0;
      if (va !== vb) return va - vb;
      const da = String(pins[a].dv || ''), db = String(pins[b].dv || '');
      if (da !== db) return da < db ? -1 : 1;
      return a < b ? -1 : a > b ? 1 : 0;
    });
  pinRanks = new Map(settings.pinned.map((id, i) => [id, i]));
}
rebuildPinned();

// 合并时调用：把本地时钟推到所有见过的版本之后
function bumpLamport(v) {
  if (validVersion(v) && v > lamport) lamport = v;
}

// 候选 remote 能不能盖掉 local：版本大的赢；版本相同用设备标签定序
function versionWins(remote, local) {
  if (!local) return true;
  const rv = Number(remote.v) || 0, lv = Number(local.v) || 0;
  if (rv !== lv) return rv > lv;
  return String(remote.dv || '') > String(local.dv || '');
}

// 唯一的进度写入口：打上逻辑版本 + 设备标签，再更新墙上时钟（后者只用于展示）
function touchProgress(id, patch) {
  const pr = progress[id] || { p: 0, d: 0 };
  if (patch) Object.assign(pr, patch);
  pr.v = nextVersion();
  pr.dv = DEV_TAG;
  pr.u = Date.now();
  progress[id] = pr;
  return pr;
}

// 标记/取消完播。c 是"完播时间"，只在 0->1 那一次记下来，
// 「最近完播」按它排序；取消完播时清掉，撤回后就不该再出现在那个列表里。
function setFinished(id, on) {
  // 必须写回 progress：条目还不存在时（手动点勾就是这条路径）只改局部对象会直接丢掉
  const pr = progress[id] || (progress[id] = { p: 0, d: 0 });
  if (on) {
    if (pr.f !== 1) pr.c = Date.now();
    pr.f = 1;
  } else {
    pr.f = 0;
    pr.c = 0;
    pr.p = 0;
  }
  return pr;
}

let pushing = false;
let pulling = false;
let pushTimer = 0;
let pushDueAt = 0;
let lastPull = 0;
// 上传和拉取可以并行完成，任一方向成功都不能清掉另一方向的故障。
const syncErrors = new Map();
let syncPending = readLS(LS_SYNC_PENDING, false) === true;
let pushFailures = 0;
let importedRevision = 0;
// 升级或恢复损坏的本地数据时，慢网下不能用空进度覆盖还没下载到的本机备份。
let checkOwnBackup = knownDevice && syncSeen[DEVICE_FILE] !== 'self';

function syncPayload() {
  return {
    v: 2,
    device: deviceId,
    at: Date.now(),
    settingsAt: settingsAt,
    settingsV: settingsV,
    settings: { speed: settings.speed, speeds: settings.speeds, speedsRev: settings.speedsRev },
    progress: progress,
    pins: pins,
    diag: diag.slice(-60),
  };
}

// 定时器只保留"最早那个到期时间"：播放中每 5 秒落一次盘，
// 如果每次都 clearTimeout 重排，20 秒的推送会被无限推迟。
function schedulePush(delay) {
  if (!syncPending || !readLS(LS_SYNC_PENDING, false)) {
    syncPending = true;
    writeLS(LS_SYNC_PENDING, true);
  }
  const due = Date.now() + delay;
  if (pushTimer && pushDueAt <= due) return;
  clearTimeout(pushTimer);
  pushDueAt = due;
  pushTimer = setTimeout(() => { pushTimer = 0; pushDueAt = 0; syncPush(); }, delay);
}

function retryPendingPush() {
  if (syncPending && navigator.onLine !== false && pushFailures < 2) schedulePush(++pushFailures * 10000);
}

// 同步请求的兜底超时：它是优先级最高的网络动作，但不能因为服务端不回包
// 就一直占着 pushing / pulling 状态，把后面的同步全部堵死。
async function fetchSync(url, opts, read = (res) => res.json()) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => { try { ctrl.abort(); } catch (_) {} }, SYNC_TIMEOUT_MS);
  try {
    const res = await fetch(url, { ...opts, signal: ctrl.signal });
    if (!res.ok) throw new Error('HTTP ' + res.status);
    if (res.status === 206 || res.headers.has('Content-Range')) throw new Error('同步数据不完整');
    // fetch 在收到响应头时就会 resolve。读完正文再清除超时，否则慢连接会一直锁住同步。
    return await read(res);
  } finally {
    clearTimeout(timer);
  }
}

async function syncPush() {
  if (pushing) { schedulePush(1500); return; }
  if (checkOwnBackup) {
    if (!pulling) await syncPull();
    return;
  }
  pushing = true;
  try {
    mergeOtherTabs();
    const uploadedRevision = importedRevision;
    await fetchSync(SYNC_BASE + DEVICE_FILE, {
      method: 'PUT',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(syncPayload()),
    }, (res) => res.text());
    // 另一标签的改动可能在等待 PUT 时就被 focus 或 storage 事件合并了。
    mergeOtherTabs();
    if (importedRevision !== uploadedRevision) schedulePush(1500);
    else if (!pushTimer && syncPending) {
      syncPending = false;
      writeLS(LS_SYNC_PENDING, false);
    }
    pushFailures = 0;
    syncErrors.delete('push');
  } catch (err) {
    reportSyncError('push', err);
    retryPendingPush();
  } finally {
    pushing = false;
  }
}

function reportSyncError(direction, err) {
  const message = String(err?.message || err);
  if (syncErrors.get(direction) !== message) setStatus('同步未完成：' + message);
  syncErrors.set(direction, message);
}

// 本机文件读回后会被下一次 PUT 整体替换。只在恢复本机备份时额外核对每条记录。
function intactBackup(doc) {
  for (const id in doc.progress) if (!validRecord(doc.progress[id], false)) return false;
  for (const id in doc.pins) if (!validRecord(doc.pins[id], true)) return false;
  return doc.settings == null || validLocalSettings(doc.settings, doc.settingsV ?? 0, doc.settingsAt ?? 0);
}

// 设备文件按 mtime 从新到旧拉：最新的进度通常就在最近更新的那台设备上，
// 先拉先合并。网络差时不用等几十个文件全部下完才看到断点。
async function syncPull() {
  if (pulling) return;                 // 启动和回到前台可能同时触发，别拉两遍
  pulling = true;
  lastPull = Date.now();
  const baseline = presetBaseline();
  try {
    let list, serverTime;
    try {
      list = await fetchSync(SYNC_BASE, { cache: 'no-store' }, (res) => {
        serverTime = Date.parse(res.headers.get('Date'));
        return res.json();
      });
      if (!Array.isArray(list) || list.some((f) => typeof f?.name !== 'string')) throw new Error('设备列表格式不对');
    } catch (err) {
      reportSyncError('pull', err);
      return;
    }

    const files = list
      .filter((f) => (f.type == null || f.type === 'file') && /^dev-[a-z0-9]+\.json$/.test(f.name))
      .map((f) => ({ name: f.name, mtime: typeof f.mtime === 'string' ? Date.parse(f.mtime) || 0 : 0, size: f.size }));
    // WebDAV 只有秒精度，当秒仍可能有等长写入。用服务端时钟判断该秒是否已经结束，
    // 缺 Date 时保守复查最新一秒。每台设备单独记录，失败的文件下次再取。
    const cutoff = serverTime || files.reduce((m, f) => Math.max(m, f.mtime), 0);
    const nextSeen = {};
    const todo = [];
    for (const f of files) {
      if (f.name === DEVICE_FILE) f.stamp = 'self'; // 本机备份升级后核对一次
      else if (f.mtime && f.mtime + 1000 <= cutoff && Number.isSafeInteger(f.size) && f.size >= 0) {
        f.stamp = f.mtime + '-' + f.size;
      }
      if (f.stamp && f.stamp === syncSeen[f.name]) nextSeen[f.name] = f.stamp;
      else todo.push(f);
    }
    todo.sort((a, b) => b.mtime - a.mtime || (a.name < b.name ? -1 : a.name > b.name ? 1 : 0));

    // 每 8 个文件合并一次：第一批通常就是最近更新的设备，断点能先出来。
    // Promise.all 保留输入顺序。版本、时间相同的设置由文件顺序裁决，不受网速影响。
    let incomplete = 0;
    for (let i = 0; i < todo.length; i += 8) {
      const batch = todo.slice(i, i + 8);
      const results = await Promise.all(batch.map(async (f) => {
        try {
          const doc = await fetchSync(SYNC_BASE + f.name, { cache: 'no-store' });
          if (!isObject(doc)) return;
          const parts = [doc.progress, doc.pins, doc.settings];
          if (!parts.some(isObject)) return;
          // 合并可用部分，但不把坏文件标成已同步，下次仍会尝试恢复。
          if (parts.some((part) => part != null && !isObject(part))
              || (f.name === DEVICE_FILE && !intactBackup(doc))) incomplete++;
          else if (f.stamp) nextSeen[f.name] = f.stamp;
          return doc;
        } catch (_) { /* 保留其他成功文件，出错的设备不写标记 */ }
      }));
      const docs = results.filter(Boolean);
      incomplete += batch.length - docs.length;
      if (docs.length) mergeDocs(docs, { baseline });
    }

    syncSeen = nextSeen;
    if (canSaveSyncStamps) writeLS(LS_SYNC_SEEN, syncSeen);
    if (checkOwnBackup && (nextSeen[DEVICE_FILE] || !files.some((f) => f.name === DEVICE_FILE))) {
      checkOwnBackup = false;
      if (syncPending) schedulePush(1500);
    }
    if (checkOwnBackup) reportSyncError('pull', '暂时无法完整读取本机备份');
    else if (incomplete) reportSyncError('pull', '有 ' + incomplete + ' 份收听记录尚未同步');
    else syncErrors.delete('pull');
  } finally {
    pulling = false;
    if (checkOwnBackup && syncErrors.has('pull')) retryPendingPush();
  }
}

// 没到 5 秒落盘间隔，播放计时可能已经把内存版本推到了另一个标签的操作之后。
// 仅当同一设备相对上次落盘明确改变完播状态时，保留两者：本页位置和新的标记。
function keepTabCompletion(records, previous) {
  if (!current) return;
  const id = current.id, local = progress[id], item = records[id];
  if (local?.dv !== DEV_TAG || item?.dv !== DEV_TAG || item.f == null || !validRecord(item, false)
      || item.f === (local.f || 0) || versionWins(item, local)) return;
  const saved = previous && JSON.parse(previous)?.[id];
  if (!versionWins(item, saved) || item.f === (saved?.f || 0)) return;
  records[id] = { ...local, f: item.f, c: item.c || 0, v: nextVersion(), u: Date.now() };
}

function mergeOtherTabs() {
  const doc = {};
  for (const [key, previous] of sharedValues) {
    try {
      const raw = localStorage.getItem(key);
      if (raw === previous) continue;
      sharedValues.set(key, raw);
      const value = JSON.parse(raw);
      if (!isObject(value)) continue;
      if (key === LS_PROGRESS) {
        doc.progress = value;
        keepTabCompletion(value, previous);
      } else if (key === LS_PINS) doc.pins = value;
      else {
        doc.settingsV = value.settingsV ?? readLS(LS_SETTINGS_V, 0);
        doc.settingsAt = value.settingsAt ?? readLS(LS_SETTINGS_AT, 0);
        if (validLocalSettings(value, doc.settingsV, doc.settingsAt)) doc.settings = value;
      }
    } catch (_) {}
  }
  return !!(doc.progress || doc.pins || doc.settings) && mergeDocs([doc], { fromStorage: true });
}

function presetBaseline() {
  return { settingsV, settingsAt, speeds: settings.speeds.slice(), speedsRev: settings.speedsRev };
}

function mergeDocs(docs, { fromStorage = false, baseline } = {}) {
  if (!fromStorage) mergeOtherTabs();
  // 分批拉取时，旧客户端的最新速度可以生效，但不能留下前一批次里次新记录的预设。
  // 两批之间若用户或另一标签页改了设置，改用那次编辑后的预设作为回退值。
  if (baseline && (baseline.settingsV !== settingsV || baseline.settingsAt !== settingsAt)) {
    Object.assign(baseline, presetBaseline());
  }
  let merged = 0;
  let currentChanged = false;

  for (const d of docs) {
    if (!isObject(d?.progress)) continue;
    for (const id in d.progress) {
      const remote = d.progress[id];
      if (!validRecord(remote, false)) continue;
      bumpLamport(remote.v);                       // 见过就推进本地时钟
      const local = progress[id];
      if (versionWins(remote, local)) {
        progress[id] = remote;
        if (id === current?.id) currentChanged = true;
        merged++;
      }
    }
  }

  // 置顶按单集合并：on/off 用逻辑版本比，取消置顶留墓碑，
  // 避免别的设备上的旧记录把刚取消的置顶又推回来。
  let pinMerged = 0;
  for (const d of docs) {
    if (!isObject(d?.pins)) continue;
    for (const id in d.pins) {
      const remote = d.pins[id];
      if (!validRecord(remote, true)) continue;
      bumpLamport(remote.v);
      const local = pins[id];
      if (!local || versionWins(remote, local)) { pins[id] = remote; pinMerged++; }
    }
  }
  if (pinMerged) {
    rebuildPinned();
    if (!fromStorage) {
      writeLS(LS_PINS, pins);
      saveSettings();
    }
    merged++;
  }

  // 设置块也按"动作"比：先比逻辑版本，两边都没有（老数据）才退回比时间
  const rankOf = (v, at) => [Number(v) || 0, Number(at) || 0];
  const rankGt = (a, b) => (a[0] !== b[0] ? a[0] > b[0] : a[1] > b[1]);
  const mineRank = rankOf(settingsV, settingsAt);

  let best = null;
  for (const d of docs) {
    if (!d || !d.settings || !validSpeed(d.settings.speed)) continue;
    if (d.settingsV != null && !validVersion(d.settingsV)) continue;
    if (d.settingsAt != null && !validTime(d.settingsAt)) continue;
    if (!rankGt(rankOf(d.settingsV, d.settingsAt), mineRank)) continue;
    if (!best || rankGt(rankOf(d.settingsV, d.settingsAt), rankOf(best.settingsV, best.settingsAt))) {
      best = d;
    }
  }
  if (best) {
    settingsAt = best.settingsAt || 0;
    settingsV = best.settingsV || 0;
    bumpLamport(settingsV);          // 本地时钟跟上去，本地下次改一定"更晚"
    settings.speed = best.settings.speed;
    // 预设表只接受不比本地旧的版本（rev 2 起不能被老客户端推回来的表覆盖）
    const remoteRev = validVersion(best.settings.speedsRev) ? best.settings.speedsRev : 1;
    if (validSpeeds(best.settings.speeds) && remoteRev >= (baseline || settings).speedsRev) {
      settings.speeds = best.settings.speeds;
      settings.speedsRev = remoteRev;
    } else if (baseline) {
      settings.speeds = baseline.speeds.slice();
      settings.speedsRev = baseline.speedsRev;
    }
    if (baseline) {
      baseline.settingsV = settingsV;
      baseline.settingsAt = settingsAt;
    }
    if (!fromStorage) saveSettings(true);
    applySpeed(settings.speed);
    renderSpeedMenu();
    merged++;
  }

  if (!merged) return false;
  // 另一个标签页已把改动落盘。这里只刷新内存，别来回触发新的存储和同步请求。
  if (fromStorage) importedRevision++;
  else {
    saveProgress(true);
    setStatus('已从其它设备同步');
  }
  if (currentChanged) syncRestoredPosition();
  render();
  return true;
}

// 尚未装源时直接更新恢复位置。用户明确暂停后，只更新界面和下次播放的目标，
// 避免 WebKit 在暂停、锁屏保活期间因设置 currentTime 而重新拉流或触发 timeupdate。
function syncRestoredPosition({ localCompletion = false } = {}) {
  if (!current || wantPlay || nativeTrackID === current.id || audio.seeking
      || lastAsState === 'interrupted' || backgroundResumeAt != null) return;
  const pr = progress[current.id];
  if (userPaused) {
    if (!audio.paused && !mediaPausedAtZeroRate) return;
    if (localCompletion) {
      // 本机明确撤回完播要从零开始。撤回整批则按撤回后恢复的书签继续。
      pendingSeek = null;
      userPaused.position = savedPosition(current);
    } else {
      if (pendingSeek != null) return;
      userPaused.position = isFinished(pr) ? null : pr?.p ?? null;
    }
  } else {
    if (audio.getAttribute('src') || audio.readyState >= 1) return;
    // 重开后第一下播放前也可以快进、后退。元数据到达前保留用户选好的目标。
    if (!localCompletion && manualSeekAt && pendingSeek != null) return;
    const p = savedPosition(current) || null;
    if (pendingSeek === p) return;
    pendingSeek = p;
  }
  updateTimes();
  updateSeekBar();
  updatePositionState(true);
}

/* ================= IndexedDB：单集缓存 ================= */
const FEED_INDEX_KEY = 0; // 订阅 ID 都是字符串。用数字键保存同一事务的索引，不用升级库版本。
let dbPromise = null;
function getDB() {
  if (!dbPromise) {
    const opening = new Promise((res, rej) => {
      const req = indexedDB.open('podcast', 1);
      const timer = setTimeout(() => rej(new Error('缓存暂不可用')), CACHE_TIMEOUT_MS);
      req.onblocked = () => { clearTimeout(timer); rej(new Error('缓存被其他页面占用')); };
      req.onupgradeneeded = () => {
        const d = req.result;
        if (!d.objectStoreNames.contains('feeds')) d.createObjectStore('feeds', { keyPath: 'id' });
      };
      req.onsuccess = () => {
        clearTimeout(timer);
        const db = req.result;
        if (dbPromise !== opening) { db.close(); return; } // 前面的等待已超时
        // Safari 清理后台连接后同一页面还会刷新，别一直复用已经关闭的句柄。
        const release = () => { if (dbPromise === opening) dbPromise = null; };
        db.onclose = release;
        db.onversionchange = () => { db.close(); release(); };
        res(db);
      };
      req.onerror = () => { clearTimeout(timer); rej(req.error); };
    });
    dbPromise = opening;
    opening.catch(() => { if (dbPromise === opening) dbPromise = null; });
  }
  return dbPromise;
}
async function feedTransaction(mode, enqueue) {
  const connection = getDB();
  const db = await connection;
  return new Promise((resolve, reject) => {
    const tx = db.transaction('feeds', mode);
    const abort = (err) => {
      clearTimeout(timer);
      try { tx.abort(); } catch (_) {}
      if (dbPromise === connection) dbPromise = null;
      db.close();
      reject(err);
    };
    const timer = setTimeout(() => abort(new Error('缓存事务超时')), CACHE_TIMEOUT_MS);
    tx.onabort = tx.onerror = () => { clearTimeout(timer); reject(tx.error); };
    try {
      const request = enqueue(tx.objectStore('feeds'), abort);
      tx.oncomplete = () => { clearTimeout(timer); resolve(request?.result); };
    } catch (err) { abort(err); }
  });
}
async function dbGetAll() {
  try { return await feedTransaction('readonly', (store) => store.getAll()) || []; }
  catch (_) { return []; }
}
function feedRequestTime() {
  // 系统时间精度较低时，两个标签页可能在同一毫秒开始刷新。
  const now = Date.now();
  const last = readLS(LS_FEED_REQUEST, 0);
  const at = Number.isFinite(last) && last >= now && last < now + 1000 ? last + 1 : now;
  writeLS(LS_FEED_REQUEST, at);
  return at;
}
function newerIndex(previous, next) {
  // 系统时间向后调整后，不能被很久以后的时间戳永久阻止写入。
  return Number.isFinite(previous?.startedAt) && previous.startedAt > next.startedAt
    && previous.startedAt <= Date.now() + REFRESH_TIMEOUT_MS;
}
async function commitFeedCache(index, records) {
  try {
    let saved = false;
    // 同源多个标签页的读写事务依次执行，比较和提交之间不能插入另一页的写入。
    const previous = await feedTransaction('readwrite', (store, abort) => {
      const read = store.get(FEED_INDEX_KEY);
      read.onsuccess = () => {
        if (newerIndex(read.result, index)) return;
        try {
          if (records) {
            store.clear();
            store.put({ ...index, id: FEED_INDEX_KEY });
            for (const r of records) store.put(r);
          } else {
            // 内容未变时只推进请求时间。另一页可能已写入不同版本，不能盲目沿用索引。
            const saved = read.result;
            if (saved?.etag !== index.etag || saved?.url !== API_URL || !Array.isArray(saved.feeds)
                || saved.feeds.length !== feeds.length || !saved.feeds.every((f, i) =>
                  f?.id === feeds[i].id && f.episodeCount === feeds[i].episodes.length)) return;
            store.put({ ...read.result, startedAt: index.startedAt });
          }
          saved = true;
        } catch (error) { abort(error); }
      };
      return read;
    });
    if (newerIndex(previous, index)) return 'superseded';
    if (!saved) return 'unavailable';
    if (records && !newerIndex(readLS(LS_INDEX, null), index)) writeLS(LS_INDEX, index);
    return 'saved';
  } catch (_) { return 'unavailable'; } // 配额不足也保留上次成功提交的整包
}

/* ================= 状态 ================= */
let feeds = [];          // [{id,title,fetchedAt,episodes,err}]
let beforeNoStore = null; // 临时内容不能随下一次失败源回退而间接写盘。
let feedTag = null;      // 本页与 IndexedDB 都持有完整副本时，才可跳过同版本的解析和重绘。
let view = [];           // 当前可见条目（已排序，含被折叠的置顶）
let renderItems = [];    // 实际铺到列表里的条目（置顶收起时不含置顶部分）
let rendered = 0;
let listScope = [];
const rowsByEpisode = new Map();
let current = null;      // 正在播放的条目
let refreshing = false;
const bars = new Map();  // 单集 id -> 进度条 <i>
let openRow = null;      // 左右抽屉展开着的那一行（同时只允许一行）
let readAllUndo = null;  // 最近一次「已读本节目」的批次，供「最近完播」撤回

/* ================= 小工具 ================= */
function fmtDur(sec) {
  sec = Math.round(sec || 0);
  if (!Number.isSafeInteger(sec) || sec < 0) sec = 0;
  const h = Math.floor(sec / 3600), m = Math.floor((sec % 3600) / 60), s = sec % 60;
  const p = (x) => String(x).padStart(2, '0');
  return h ? h + ':' + p(m) + ':' + p(s) : m + ':' + p(s);
}
// 仅用本地年月日比较日期，跨午夜和夏令时的长短日都按日历算。
function calendarDay(date) {
  return Date.UTC(date.getFullYear(), date.getMonth(), date.getDate()) / 86400000;
}
function fmtDate(ms) {
  if (!ms) return '';
  const d = new Date(ms), now = new Date();
  if (!Number.isFinite(d.getTime())) return '';
  const p = (x) => String(x).padStart(2, '0');
  const days = calendarDay(now) - calendarDay(d);
  if (days === 0 || days === 1) return (days ? '昨天 ' : '今天 ') + p(d.getHours()) + ':' + p(d.getMinutes());
  if (days > 1 && days < 7) return days + ' 天前';
  const md = p(d.getMonth() + 1) + '-' + p(d.getDate());
  return d.getFullYear() === now.getFullYear() ? md : d.getFullYear() + '-' + md;
}
// 相对地址（服务端已经改写成 feeds/xxx、/tts/xxx）按页面地址补全，
// 外部源的绝对地址原样保留
function toLocal(u) {
  if (!u) return '';
  try { return new URL(u, document.baseURI).href; } catch (_) { return u; }
}
// 封面图：远端的 http 图在 HTTPS 页面会被当混合内容拦掉，统一升到 https
// （hdslb 的 https 是通的，只认 Referer；referrer 策略见 index.html）
function imgUrl(u) {
  const s = toLocal(u);
  if (location.protocol === 'https:' && s.slice(0, 5) === 'http:') return 'https:' + s.slice(5);
  return s;
}
// 封面一律走服务端的缩略图接口（见 podcast/thumbs/）：原站大图动不动上百 KB，
// 让客户端每打开一次列表就去拉一批，既慢又跟音频抢带宽。
// 服务端抓一次、缩到长边 600px 落盘，之后所有设备都拿这张图。
function thumbUrl(u) {
  const abs = imgUrl(u);
  if (!abs) return '';
  // 本来就在本站的（已经缩过的 / podsync 自己出的图）不必再绕一圈
  if (abs.indexOf(location.origin + '/') === 0) return abs;
  return THUMB_BASE + '?v=2&u=' + encodeURIComponent(abs);
}
// 缩略图服务临时无法取得原图时也会返回 200，此时用应用图标代替单像素占位图。
function installCoverFallback(img) {
  const fallback = () => {
    if (img.src !== COVER_FALLBACK) img.src = COVER_FALLBACK;
  };
  img.addEventListener('error', fallback);
  img.addEventListener('load', () => {
    if (img.naturalWidth === 1 || img.naturalHeight === 1) fallback();
  });
}
function epId(feedId, ep) { return feedId + '/' + (ep.g || ep.u); }
// 置顶时列表缓存可能仍指向 CDN。用原始 GUID 定位服务器发布的文件，
// 不把地址作为新的进度键。已是本站相对地址的节目沿用原路径。
function playbackURL(it) {
  const source = toLocal(it.e.u);
  if (pins[it.id]?.on !== 1 || !/^https?:\/\//i.test(it.e.u)) return source;
  const url = new URL('feeds/api/pinned.mp3', document.baseURI);
  // iOS 恢复的队列项只有复合 ID 和绝对 URL，GUID 本身也可能含斜杠。
  const split = it.id.indexOf('/');
  if (split < 1 || source.startsWith(url.origin + '/')) return source;
  url.searchParams.set('feed', it.id.slice(0, split));
  url.searchParams.set('guid', it.id.slice(split + 1));
  return url.href;
}

function isFinished(pr) {
  return !!pr && (pr.f === 1 || (pr.d > 0 && pr.p / pr.d >= DONE_RATIO));
}
// 顶栏消息只短暂停留：每来一条新消息就重新计时，2 秒后淡出并收起状态行。
// STATUS_FADE 与 style.css 里 .status 的 transition 时长一致，收起完再清空文字。
const STATUS_TTL = 2000;
const STATUS_FADE = 300;
let statusTimer = 0;
function setStatus(s) {
  const el = $('status');
  clearTimeout(statusTimer);
  if (!s) {
    el.textContent = '';
    el.classList.add('hide');
    return;
  }
  el.classList.remove('hide');
  el.textContent = s;
  statusTimer = setTimeout(() => {
    el.classList.add('hide');
    statusTimer = setTimeout(() => { el.textContent = ''; }, STATUS_FADE);
  }, STATUS_TTL);
}

/* ================= 拉取与刷新 ================= */
// 刷新整包：服务端已经把 40+ 个 RSS 解析好，这里一次拿完。
// 用户主动刷新用 no-store 确保回源；启动/自动刷新用 no-cache + ETag，
// 没有新单集时只收一个 304，在 Tailscale 网络差的时候又快一截。
async function loadBundle(force, signal, startedAt) {
  // 仅限制等响应头的时间。收到响应后，大包下载仍可用完剩余的总预算。
  // 手动强刷可能需要服务器重新抓取 RSS，不能用短超时或重复触发回源。
  for (let attempt = 0; ; attempt++) {
    if (signal.aborted) throw new DOMException('取消刷新', 'AbortError');
    const request = new AbortController();
    const cancel = () => request.abort();
    signal.addEventListener('abort', cancel);
    const timer = !nativePlayback && !force && attempt < 2 ? setTimeout(cancel, attempt ? 9000 : 4000) : null;
    try {
      const res = await fetch(API_URL + (force ? '?refresh=1' : ''), {
        cache: force ? 'no-store' : 'no-cache', signal: request.signal,
      });
      clearTimeout(timer);
      if (res.status === 304 && feeds.length) return null;
      if (!res.ok) throw Object.assign(new Error('HTTP ' + res.status), { status: res.status });
      if (res.status === 206 || res.headers.has('Content-Range')) throw new Error('订阅包不完整');
      // 浏览器自动重验证后，脚本看到的仍可能是带完整正文的 200。
      const cacheable = !/\bno-store\b/i.test(res.headers.get('Cache-Control'));
      const etag = cacheable ? res.headers.get('ETag') : null;
      if (etag && etag === feedTag && !res.headers.has('X-Podcast-Offline')
          && await commitFeedCache({ etag, startedAt }) === 'saved') {
        res.body?.cancel().catch(() => {});
        return null;
      }
      return await parseBundle(res, etag, cacheable);
    } catch (err) {
      if (signal.aborted) throw new DOMException('取消刷新', 'AbortError');
      const transient = request.signal.aborted || err instanceof TypeError ||
        err.name === 'NetworkError' || [502, 503, 504].includes(err.status);
      if (!transient || attempt >= 2) throw err;
      setStatus('正在重新连接播客服务器…');
    } finally {
      clearTimeout(timer);
      signal.removeEventListener('abort', cancel);
    }
    await delay(500 * (attempt + 1));
    force = false;
  }
}

async function parseBundle(res, etag, cacheable) {
  const data = await res.json();
  if (!data || !Array.isArray(data.feeds)) throw new Error('订阅包格式不对');
  return { feeds: data.feeds, etag, cacheable, offline: res.headers.get('X-Podcast-Offline') === '1' };
}

// 播放优先：刷新整包只有一次请求，正在下载时直接撤掉，把连接让给音频。
let refreshCtrl = null;
let refreshFailed = false;
let managedFeedsChanged = false;

function refreshManagedFeeds() {
  if (refreshing) managedFeedsChanged = true;
  else refresh(true);
}

function recoverFeeds() {
  if (refreshFailed && !refreshing && !document.hidden) refresh(false);
}
function holdFeedsForPlayback() {
  if (!refreshCtrl) return;
  try { refreshCtrl.abort(); } catch (_) {}
}

function playableEpisodes(list) {
  if (!Array.isArray(list)) return [];
  const seen = new Set();
  return list.filter((e) => {
    if (typeof e?.u !== 'string' || !e.u.trim()) return false;
    const key = e.g || e.u;
    if (seen.has(key)) return false;
    try {
      const url = new URL(e.u, document.baseURI);
      if (url.protocol !== 'http:' && url.protocol !== 'https:') return false;
    } catch (_) { return false; }
    seen.add(key);
    return true;
  });
}

// 只处理显示文案，保留缓存里的原始标题和单集标识。标题没变时不复制整条数据。
function displayFeed(feed) {
  const clean = (value, fallback) => typeof value === 'string' ? value.replaceAll('·', ' ') : fallback;
  return { ...feed, title: clean(feed.title, feed.id), episodes: feed.episodes.map((e) => {
    const t = clean(e.t, '(无标题)');
    return t === e.t ? e : { ...e, t };
  }) };
}

function showFeeds(next, etag = null, cacheable = true) {
  beforeNoStore = cacheable ? null : beforeNoStore ?? feeds;
  feedTag = etag;
  feeds = next.map(displayFeed);
  syncFeedSelect();
  if (!restorePlayer()) render();
}

async function restoreCachedFeeds() {
  const cached = new Map((await dbGetAll()).filter(Boolean).map((r) => [r.id, r]));
  const saved = cached.get(FEED_INDEX_KEY);
  const index = new Map();
  const collect = (list) => {
    if (!Array.isArray(list)) return;
    for (const f of list) {
      if (typeof f?.id === 'string' && f.id && !index.has(f.id)) index.set(f.id, f);
    }
  };
  collect(saved?.feeds);
  let complete = saved?.url === API_URL && Number.isFinite(saved.fetchedAt) && index.size > 0
    && index.size === saved.feeds.length && index.size + 1 === cached.size;
  if (!complete) {
    // 同一次提交的备用索引可补回节目名和顺序。旧版缓存允许显示，但先联网核对一次。
    const backup = readLS(LS_INDEX, null);
    if (Array.isArray(backup?.feeds) && (!saved || backup.fetchedAt === saved.fetchedAt)) {
      const partial = [...index.values()];
      index.clear();
      collect(backup.feeds);
      collect(partial);
    }
    if (saved) collect([...cached.values()].filter((r) => r.fetchedAt === saved.fetchedAt));
  }
  const next = [...index.values()].map((f) => {
    const c = cached.get(f.id);
    const episodes = playableEpisodes(c?.episodes);
    if (!c || c.fetchedAt !== saved?.fetchedAt || episodes.length !== f.episodeCount ||
        episodes.length !== c.episodes?.length) complete = false;
    return { id: f.id, title: f.title, episodes, fetchedAt: c?.fetchedAt || 0, err: '' };
  });
  if (next.length) showFeeds(next, complete ? saved.etag : null);
}

function countNew(oldEps, newEps) {
  if (!oldEps || !oldEps.length) return newEps.length;
  const seen = new Set(oldEps.map((e) => e.g || e.u));
  let n = 0;
  for (const e of newEps) if (!seen.has(e.g || e.u)) n++;
  return n;
}

async function refresh(force) {
  if (refreshing) return;
  const startedAt = feedRequestTime();
  refreshing = true;
  refreshFailed = false;
  $('refresh').disabled = true;
  const ctrl = new AbortController();
  refreshCtrl = ctrl;
  let timedOut = false;
  const timer = setTimeout(() => {
    timedOut = true;
    try { ctrl.abort(); } catch (_) {}
  }, REFRESH_TIMEOUT_MS);

  try {
    setStatus(force ? '更新订阅…' : '读取订阅…');
    const bundle = await loadBundle(force, ctrl.signal, startedAt);
    if (bundle?.offline) {
      refreshFailed = true; // 下次联网自动回源核对
      if (feeds.some((f) => f.episodes.length)) { setStatus('离线，显示上次的订阅'); return; }
    } else if (syncErrors.size) {
      if (syncErrors.has('pull')) syncPull();
      if (syncPending) schedulePush(1500);
    }
    if (!bundle) { setStatus('订阅已是最新'); return; }

    const fallback = bundle.cacheable ? beforeNoStore ?? feeds : feeds;
    const cached = new Map(fallback.map((f) => [f.id, f]));
    const at = Date.now();
    const next = [];
    const ids = new Set();
    let complete = true;
    let failed = 0, fresh = 0;

    for (const raw of bundle.feeds) {
      if (typeof raw?.id !== 'string' || !raw.id || ids.has(raw.id)) continue;
      ids.add(raw.id);
      const old = cached.get(raw.id);
      const list = playableEpisodes(raw.episodes);
      if (list.length !== raw.episodes?.length || (!list.length && old?.episodes.length)) complete = false;
      if (raw.err) failed++;
      // 服务端这次没抓到源时会把上次的条目带回来；万一它连磁盘缓存都没有，
      // 先保留本地 IndexedDB 里的旧数据，别因为一次上游故障把列表清空。
      const episodes = (!list.length && old && old.episodes.length) ? old.episodes : list;
      fresh += countNew(old && old.episodes, episodes);
      next.push({
        id: raw.id,
        title: raw.title || raw.id,
        fetchedAt: at,
        episodes: episodes,
        err: raw.err || '',
      });
    }
    if (!next.length || (!next.some((f) => f.episodes.length) && feeds.some((f) => f.episodes.length))) {
      throw new Error('订阅包为空');
    }

    if (bundle.offline || !bundle.cacheable) {
      showFeeds(next, null, bundle.cacheable);
      if (bundle.offline) { setStatus('离线，显示上次的订阅'); return; }
    } else {
      // 空白首屏无需等写盘。已有列表先等事务判定新旧，避免过期响应清空筛选或改变播放器。
      const initial = !settings.feed && !current && !feeds.some((f) => f.episodes.length);
      if (initial) showFeeds(next);
      const etag = complete && !failed && next.length === bundle.feeds.length ? bundle.etag : null;
      const index = { startedAt, fetchedAt: at, url: API_URL, etag,
        feeds: next.map((f) => ({ id: f.id, title: f.title, episodeCount: f.episodes.length })) };
      const stored = await commitFeedCache(index, next.map((f) => ({
        id: f.id, fetchedAt: f.fetchedAt, episodes: f.episodes,
      })));
      if (stored === 'superseded') {
        await restoreCachedFeeds();
        setStatus('订阅已在其他页面更新');
        return;
      }
      if (!initial) showFeeds(next);
      if (stored === 'saved') feedTag = etag;
    }

    const stamp = new Date().toTimeString().slice(0, 5);
    if (failed) setStatus(stamp + ' 更新完成，' + failed + ' 个源失败');
    else if (fresh) setStatus(stamp + ' 已更新，' + fresh + ' 个新单集');
    else setStatus(stamp + ' 已更新');
  } catch (err) {
    refreshFailed = timedOut || !ctrl.signal.aborted;
    if (err && err.name === 'AbortError') {
      // 让位给播放，或者超过 REFRESH_TIMEOUT_MS：旧数据不动，下次再补
      setStatus(timedOut ? '更新超时，稍后再试' : '更新已暂停，优先播放');
    } else {
      setStatus('离线：' + String((err && err.message) || err));
    }
  } finally {
    clearTimeout(timer);
    if (refreshCtrl === ctrl) refreshCtrl = null;
    refreshing = false;
    $('refresh').disabled = false;
    if (managedFeedsChanged) {
      managedFeedsChanged = false;
      refresh(true);
    }
  }
}

/* ================= 列表渲染 ================= */
function visibleEpisodes() {
  const out = [];
  const doneView = !!settings.doneView;
  for (const f of feeds) {
    if (settings.feed && settings.feed !== f.id) continue;
    for (const e of f.episodes) {
      const id = epId(f.id, e);
      const pr = progress[id] || null;
      const fin = isFinished(pr);
      if (doneView) {
        if (!fin) continue;                  // 「最近完播」只看完播过的
      } else if (settings.hideFinished && fin) {
        continue;
      }
      out.push({
        id: id, e: e, f: f, pr: pr, fin: fin,
        pinRank: pinRanks.size ? pinRanks.get(id) ?? Infinity : Infinity,
        c: (pr && pr.c) || 0,
        pct: pr && pr.d > 0 ? Math.min(100, (pr.p / pr.d) * 100) : 0,
      });
    }
  }
  if (doneView) {
    // 按"完播时间"倒序 —— 这个视图的用途就是点错了能立刻翻到、撤回
    out.sort((a, b) => (b.c - a.c) || (b.e.p - a.e.p));
  } else {
    // 置顶的是单集：被置顶的那几集排在最前（顺序按置顶先后），其余按发布时间排
    const direction = settings.sortDesc ? 1 : -1;
    out.sort((a, b) => a.pinRank !== b.pinRank
      ? a.pinRank - b.pinRank
      : ((b.e.p || 0) - (a.e.p || 0)) * direction);
  }
  return out;
}

/* 行内左右抽屉：默认都收在屏幕外。向右拉露出「置顶 / 已读本节目」，
   向左拉露出「标记完播」。竖直方向完全交给列表滚动（.ep 上的
   touch-action: pan-y），只有横向位移明显大于竖直时才接管手势，免得一碰
   就把列表锁死。 */
const DRAWER_SLOP = 8;   // 超过这个位移才判断方向，手抖不算

function setRowOpen(row, side) {
  if (!row) return;
  const track = row.querySelector('.ep-track');
  if (track) track.style.transform = '';   // 去掉拖动时的行内位移，交回 CSS 的开合类
  row.classList.toggle('open-left', side === 'left');
  row.classList.toggle('open-right', side === 'right');
  if (side) {
    if (openRow && openRow !== row) setRowOpen(openRow, null);
    openRow = row;
  } else if (openRow === row) {
    openRow = null;
  }
}

function attachRowDrawer(row, it, slide) {
  const track = row.querySelector('.ep-track');
  const done = row.querySelector('.ep-done');
  const pin = row.querySelector('.ep-pin');
  const readAll = row.querySelector('.ep-readall');
  const widthOf = (sel) => {
    const d = row.querySelector(sel);
    return (d && d.offsetWidth) || 0;
  };
  let pid = null;            // 正在跟踪的 pointerId（null = 没有进行中的手势）
  let startX = 0, startY = 0;
  let baseX = 0, curX = 0;
  let limL = 0, limR = 0;
  let decided = false, dragging = false, swallowClick = false;

  // 键盘 Tab 到抽屉里的按钮时把对应一侧拉开，否则焦点落在看不见的按钮上
  slide.addEventListener('focus', () => {
    // 鼠标点在已打开的行上时，仍由 click 先收起抽屉，避免误播。
    if (pid === null && openRow) setRowOpen(openRow, null);
  });
  row.addEventListener('keydown', (event) => {
    if (event.key === 'Escape' && openRow === row) {
      setRowOpen(row, null);
      slide.focus({ preventScroll: true });
    }
  });
  done.addEventListener('focus', () => {
    if (!row.classList.contains('open-right')) setRowOpen(row, 'right');
  });
  for (const btn of [pin, readAll]) {
    if (!btn) continue;
    btn.addEventListener('focus', () => {
      if (!row.classList.contains('open-left')) setRowOpen(row, 'left');
    });
  }

  row.addEventListener('pointerdown', (ev) => {
    swallowClick = false;
    if (ev.pointerType === 'mouse' && ev.button !== 0) return;
    if (ev.target.closest('.ep-drawer, .ep-left-drawer')) return;  // 按钮自己处理点击
    pid = ev.pointerId;
    startX = ev.clientX;
    startY = ev.clientY;
    limL = widthOf('.ep-left-drawer');
    limR = widthOf('.ep-drawer');
    baseX = row.classList.contains('open-left') ? limL
      : row.classList.contains('open-right') ? -limR : 0;
    curX = baseX;
    decided = false;
    dragging = false;
  });

  row.addEventListener('pointermove', (ev) => {
    if (pid === null || ev.pointerId !== pid) return;
    const dx = ev.clientX - startX;
    const dy = ev.clientY - startY;
    if (!decided) {
      if (Math.abs(dx) < DRAWER_SLOP && Math.abs(dy) < DRAWER_SLOP) return;
      if (Math.abs(dy) >= Math.abs(dx)) { pid = null; return; }  // 竖滑 → 让列表滚
      decided = true;
      dragging = true;
      track.style.transition = 'none';
      if (openRow && openRow !== row) setRowOpen(openRow, null);
      try { row.setPointerCapture(ev.pointerId); } catch (_) {}
    }
    curX = Math.max(-limR, Math.min(limL, baseX + dx));
    track.style.transform = curX ? 'translateX(' + curX + 'px)' : '';
  });

  row.addEventListener('pointerup', (ev) => {
    if (pid === null || ev.pointerId !== pid) return;
    if (dragging) {
      track.style.transition = '';
      let side = null;
      if (limR > 0 && curX <= -limR / 2) side = 'right';
      else if (limL > 0 && curX >= limL / 2) side = 'left';
      setRowOpen(row, side);
      swallowClick = true;
      // 有些浏览器抬手后不再派发 click，留个兜底，别把下一次点击吃掉
      setTimeout(() => { swallowClick = false; }, 400);
    }
    pid = null;
    decided = false;
    dragging = false;
  });

  row.addEventListener('pointercancel', (ev) => {
    if (pid === null || ev.pointerId !== pid) return;
    if (dragging) track.style.transform = '';  // 回到原来的开合位置
    track.style.transition = '';
    pid = null;
    decided = false;
    dragging = false;
  });

  row.addEventListener('click', (ev) => {
    if (swallowClick) { swallowClick = false; return; }   // 拖动结束的抬手不算点击
    if (ev.target.closest('.ep-done')) { toggleDone(it); return; }
    if (ev.target.closest('.ep-pin')) { togglePin(it); return; }
    if (ev.target.closest('.ep-readall')) { readAllFeed(it.f); return; }
    if (row.classList.contains('open-left') || row.classList.contains('open-right')) {
      setRowOpen(row, null);
      return;
    }
    play(it);
  });
}

// 点列表外面（工具栏、播放器）或者滚动列表时，把展开的抽屉收起来
document.addEventListener('pointerdown', (ev) => {
  if (openRow && !openRow.contains(ev.target)) setRowOpen(openRow, null);
}, true);
$('list').addEventListener('scroll', () => {
  if (openRow) setRowOpen(openRow, null);
}, { passive: true });

// 切集只更新高亮与进度，不替换用户刚用键盘或辅助功能选中的播放按钮。
function showRowProgress(entry, playing, pct) {
  const { row, it, slide, main } = entry;
  entry.playing = playing;
  entry.pct = pct;
  row.className = 'ep' + (it.fin ? ' done' : '') + (playing ? ' playing' : '');
  slide.setAttribute('aria-current', String(playing));
  let fill = bars.get(it.id);
  if (!playing && !pct) {
    if (fill) {
      fill.parentNode.remove();
      bars.delete(it.id);
    }
    return;
  }
  if (!fill) {
    const bar = document.createElement('span');
    bar.className = 'ep-bar';
    fill = document.createElement('i');
    bar.appendChild(fill);
    main.appendChild(bar);
    bars.set(it.id, fill);
  }
  fill.style.width = pct.toFixed(1) + '%';
}

function rowEl(it) {
  const pinned = it.pinRank !== Infinity;
  const row = document.createElement('article');
  row.dataset.id = it.id;

  // 封面走服务端缩略图（见 podcast/thumbs/）：原站大图一次都不该由客户端去拉 ——
  // 又慢又跟音频抢带宽。referrerpolicy 保留作兜底：将来若直接回退原图，
  // bilibili 图床对"非 bilibili 的 Referer"会 403，不带 Referer 才给图。
  const cover = document.createElement('img');
  cover.className = 'ep-img';
  cover.alt = '';
  cover.loading = 'lazy';
  cover.decoding = 'async';
  cover.referrerPolicy = 'no-referrer';
  cover.fetchPriority = 'low';        // 永远别跟音频抢带宽
  const coverSrc = thumbUrl(it.e.i);
  installCoverFallback(cover);
  cover.src = coverSrc || COVER_FALLBACK;

  const main = document.createElement('span');
  main.className = 'ep-main';

  const meta = document.createElement('span');
  meta.className = 'ep-meta';
  // 「最近完播」视图里显示完播时间 —— 列表就是按它排的
  meta.textContent = it.f.title + '  '
    + (settings.doneView ? '完播于 ' + fmtDate(it.c) : fmtDate(it.e.p))
    + (it.e.d ? '  ' + fmtDur(it.e.d) : '');
  if (pinned) {
    const mark = document.createElement('span');
    mark.className = 'ico ico-pin ep-pin-mark';
    mark.title = '已置顶';
    meta.insertBefore(mark, meta.firstChild);
  }

  const title = document.createElement('span');
  title.className = 'ep-title';
  title.textContent = it.e.t;

  main.appendChild(meta);
  main.appendChild(title);

  const done = document.createElement('button');
  done.className = 'ep-done';
  done.type = 'button';
  const doneIco = document.createElement('span');
  doneIco.className = 'ico ico-check';
  done.appendChild(doneIco);
  done.setAttribute('aria-pressed', String(!!it.fin));
  done.title = it.fin ? '取消已完播' : '标记为已完播';
  done.setAttribute('aria-label', done.title + '：' + it.e.t);

  const drawer = document.createElement('div');
  drawer.className = 'ep-drawer';
  drawer.appendChild(done);

  // 左侧抽屉：「全读」作用于整个节目，「置顶」只作用于这一集
  const pin = document.createElement('button');
  pin.className = 'ep-pin';
  pin.type = 'button';
  pin.setAttribute('aria-pressed', String(pinned));
  pin.title = (pinned ? '取消置顶：' : '置顶：') + it.e.t;
  pin.setAttribute('aria-label', pin.title);
  const pinIco = document.createElement('span');
  pinIco.className = 'ico ico-pin';
  pin.appendChild(pinIco);

  const readAll = document.createElement('button');
  readAll.className = 'ep-readall';
  readAll.type = 'button';
  readAll.title = '把本节目全部标为已读';
  readAll.setAttribute('aria-label', readAll.title + '：' + it.f.title);
  const readAllIco = document.createElement('span');
  readAllIco.className = 'ico ico-done-all';
  readAll.appendChild(readAllIco);

  const leftDrawer = document.createElement('div');
  leftDrawer.className = 'ep-left-drawer';
  leftDrawer.appendChild(pin);
  leftDrawer.appendChild(readAll);

  const slide = document.createElement('button');
  slide.type = 'button';
  slide.className = 'ep-slide';
  slide.setAttribute('aria-label', '播放' + it.e.t + '，' + meta.textContent +
    (pinned ? '，置顶' : '') + (it.fin ? '，已完播' : ''));
  slide.appendChild(cover);
  slide.appendChild(main);

  const track = document.createElement('div');
  track.className = 'ep-track';
  track.appendChild(leftDrawer);
  track.appendChild(slide);
  track.appendChild(drawer);
  row.appendChild(track);

  attachRowDrawer(row, it, slide);
  const entry = { row, slide, main, it };
  showRowProgress(entry, it.id === current?.id, it.pct);
  rowsByEpisode.set(it.e, entry);
  return row;
}

// 「最近完播」顶部那条撤回提示。只反映最近一批，重新批量已读会覆盖它。
function undoBannerEl() {
  const batch = readAllUndo;
  const box = document.createElement('div');
  box.className = 'undo-banner';

  const text = document.createElement('span');
  text.className = 'undo-text';
  text.textContent = '已把《' + batch.title + '》' + batch.count + ' 集标为已读';

  const btn = document.createElement('button');
  btn.type = 'button';
  btn.className = 'undo-btn';
  btn.textContent = '撤回';
  btn.addEventListener('click', undoReadAll);

  box.appendChild(text);
  box.appendChild(btn);
  return box;
}

// 顶栏的置顶折叠按钮：有可见置顶时显示。
// 展开 / 收起只改 title 和 aria-expanded，按钮底色始终和刷新按钮一致，
// 不随状态变白或加高亮。收起只影响列表怎么铺（renderItems），不影响连播顺序。
function syncPinToggle(count) {
  const btn = $('pinToggle');
  if (!btn) return;
  btn.hidden = !count;
  const open = !settings.pinnedCollapsed;
  const label = (open ? '收起置顶' : '展开置顶') + (count ? '（' + count + '）' : '');
  btn.setAttribute('aria-expanded', String(open));
  btn.title = label;
  btn.setAttribute('aria-label', label);
}

// 同一份目录里切集、同步进度或移动置顶时，保留滚动深度、封面和未变行的事件处理器。
// 先移除失效行，再从哨兵向前补齐，移除一集时无需逐个移动后面的所有节点。
function updateRenderedRows(list) {
  rendered = Math.min(Math.max(PAGE_SIZE, rendered), renderItems.length);
  const keep = new Set();
  for (let i = 0; i < rendered; i++) {
    const it = renderItems[i];
    const previous = rowsByEpisode.get(it.e);
    if (!previous) continue;
    const old = previous.it;
    if (it.f !== old.f || it.fin !== old.fin || it.c !== old.c ||
        (it.pinRank === Infinity) !== (old.pinRank === Infinity)) continue;
    const playing = it.id === current?.id;
    if (playing !== previous.playing || it.pct !== previous.pct) showRowProgress(previous, playing, it.pct);
    keep.add(it.e);
  }
  for (const [episode, entry] of rowsByEpisode) {
    if (keep.has(episode)) continue;
    entry.row.remove();
    bars.delete(entry.it.id);
    rowsByEpisode.delete(episode);
  }
  let before = sentinel;
  for (let i = rendered - 1; i >= 0; i--) {
    const it = renderItems[i];
    const row = rowsByEpisode.get(it.e)?.row ?? rowEl(it);
    if (row.nextSibling !== before) list.insertBefore(row, before);
    before = row;
  }
}

function render() {
  view = visibleEpisodes();
  // 置顶项按排序一定在列表最前；收起时只把它们从 DOM 里拿掉，
  // view 仍保留完整列表（连播、查找当前集还要用）。
  let pinnedCount = 0;
  if (!settings.doneView) {
    while (pinnedCount < view.length
        && view[pinnedCount].pinRank !== Infinity) pinnedCount++;
  }
  renderItems = pinnedCount && settings.pinnedCollapsed ? view.slice(pinnedCount) : view;
  if (openRow) setRowOpen(openRow, null);
  const list = $('list');
  const scope = [feeds, settings.feed, settings.doneView, settings.hideFinished, settings.sortDesc,
    settings.pinnedCollapsed, settings.doneView && readAllUndo, new Date().toDateString()];
  if (rendered && scope.every((value, i) => value === listScope[i])) {
    updateRenderedRows(list);
  } else {
    rendered = 0;
    bars.clear();
    rowsByEpisode.clear();
    list.innerHTML = '';
    list.appendChild(sentinel);
    if (settings.doneView && readAllUndo) list.insertBefore(undoBannerEl(), sentinel);
    renderMore();
  }
  listScope = scope;
  syncPinToggle(pinnedCount);
  fill();

  if (nativePlayback) syncNativeQueue();

  $('empty').hidden = view.length > 0;
  if (!view.length) {
    if (!feeds.length) {
      $('empty').textContent = '正在加载订阅…';
    } else if (settings.doneView) {
      $('empty').textContent = '还没有完播记录。';
    } else {
      $('empty').textContent = settings.hideFinished
        ? '没有未播放的单集了。关掉「隐藏已完播」可以看历史。'
        : '这里没有单集。';
    }
  }
}

function renderMore() {
  if (rendered >= renderItems.length) return;
  const end = Math.min(rendered + PAGE_SIZE, renderItems.length);
  const frag = document.createDocumentFragment();
  for (let i = rendered; i < end; i++) frag.appendChild(rowEl(renderItems[i]));
  $('list').insertBefore(frag, sentinel);
  rendered = end;
}

// 首屏把可视区填满，剩下的交给滚动
function fill() {
  const list = $('list');
  let guard = 0;
  while (rendered < renderItems.length && guard++ < 100) {
    if (sentinel.getBoundingClientRect().top > list.getBoundingClientRect().bottom + 600) break;
    renderMore();
  }
}

// 点播放器顶部回到列表里正在播的那一集。列表是分批渲染的，目标还没铺到就
// 继续往下铺到它出现，再把它滚到屏幕中间。
function jumpToPlaying() {
  if (!current) return;
  let idx = renderItems.findIndex((it) => it.id === current.id);
  // 当前集被收起的置顶栏挡住了：先展开再跳，别只提示"不在列表里"
  if (idx < 0 && !settings.doneView && settings.pinnedCollapsed
      && pinRanks.has(current.id)
      && view.some((it) => it.id === current.id)) {
    settings.pinnedCollapsed = false;
    saveSettings();
    render();
    idx = renderItems.findIndex((it) => it.id === current.id);
  }
  if (idx < 0) {
    setStatus('正在播放的单集不在当前列表里');
    return;
  }
  while (rendered <= idx && rendered < renderItems.length) renderMore();
  const row = $('list').querySelector('.ep.playing');
  const reduceMotion = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  if (row) row.scrollIntoView({ block: 'center', behavior: reduceMotion ? 'auto' : 'smooth' });
}

function toggleDone(it) {
  mergeOtherTabs();
  const wasDone = isFinished(progress[it.id]);
  const base = progress[it.id] || {};
  // 取消完播写成"墓碑"（f=0、位置归零）而不是删掉 —— 删掉的条目会被别的设备的
  // 旧记录同步回来，那就永远取消不掉了。
  const pr = setFinished(it.id, !wasDone);
  pr.d = base.d || it.e.d || 0;
  pr.p = wasDone ? 0 : (base.p || 0);
  touchProgress(it.id, null);        // 记一个新版本，撤回也会正确传播到其它设备
  saveProgress(true);
  if (current?.id === it.id) syncRestoredPosition({ localCompletion: true });
  setStatus(wasDone ? '已撤回完播：' + it.e.t : '已标记完播：' + it.e.t);
  render();
}

// 置顶只作用于单集：被置顶的条目排到列表最前，取消后回到正常排序。
// 置顶状态按单集记版本，跟进度一样跨设备同步；取消置顶写一个 on=0 的墓碑，
// 避免别的设备上的旧记录把刚取消的置顶又推回来。
function togglePin(it) {
  mergeOtherTabs();
  const on = !(pins[it.id] && pins[it.id].on === 1);
  pins[it.id] = { on: on ? 1 : 0, v: nextVersion(), dv: DEV_TAG };
  writeLS(LS_PINS, pins);
  writeLS(LS_LAMPORT, lamport);
  rebuildPinned();
  if (on) settings.pinnedCollapsed = false;   // 刚置顶的条目要能看见
  saveSettings();
  setStatus((on ? '已置顶：' : '已取消置顶：') + it.e.t);
  render();
  schedulePush(1200);
}

// 把某个节目的所有未读单集一次标为已读，并记住改之前的进度，供「最近完播」撤回。
function readAllFeed(f) {
  mergeOtherTabs();
  const items = [];
  for (const e of f.episodes) {
    const id = epId(f.id, e);
    const pr = progress[id];
    if (isFinished(pr)) continue;
    // 快照必须是拷贝：setFinished 会原地改 progress[id]
    const prev = pr
      ? { f: pr.f || 0, c: pr.c || 0, p: pr.p || 0, d: pr.d || 0 }
      : null;
    const np = setFinished(id, true);
    np.d = (prev && prev.d) || e.d || 0;
    touchProgress(id, null);
    items.push({ id, prev, v: np.v });
  }

  if (!items.length) {
    setStatus('《' + f.title + '》没有未读的单集');
    render();
    return;
  }

  readAllUndo = { feedId: f.id, title: f.title, count: items.length, items: items };
  saveProgress(true);
  if (current && items.some((it) => it.id === current.id)) syncRestoredPosition({ localCompletion: true });
  setStatus('已读《' + f.title + '》' + items.length + ' 集，可在「最近完播」撤回');
  render();
}

function undoReadAll() {
  mergeOtherTabs();
  const batch = readAllUndo;
  if (!batch) return;
  let restored = 0;
  let currentRestored = false;
  for (const it of batch.items) {
    // 批量标记之后本机可能继续收听，别的设备也可能上传新断点。撤回只动未改过的记录。
    const pr = progress[it.id];
    if (!pr || pr.v !== it.v || pr.dv !== DEV_TAG) continue;
    // 和 toggleDone 一样写墓碑：删掉条目会被别的设备的旧记录同步回来
    if (it.prev) {
      pr.f = it.prev.f;
      pr.c = it.prev.c;
      pr.p = it.prev.p;
      pr.d = it.prev.d || pr.d;
    } else {
      pr.f = 0;
      pr.c = 0;
      pr.p = 0;
    }
    touchProgress(it.id, null);
    if (it.id === current?.id) currentRestored = true;
    restored++;
  }
  readAllUndo = null;
  if (restored) saveProgress(true);
  if (currentRestored) syncRestoredPosition({ localCompletion: true });
  setStatus('已撤回《' + batch.title + '》' + restored + ' 集的批量已读');
  render();
}

/* ================= 播放器 ================= */
// 用文档里的 <audio>（见 index.html），不要 new Audio()：iOS 装到桌面的 PWA
// 切后台时会把脱离文档的媒体元素挂起，后台播放/锁屏控制/暂停后恢复全都失效。
// 兜底兼容旧缓存里的 index.html（没有这个节点时自己建一个并挂到 body）。
const audio = $('player-audio') || (() => {
  const el = document.createElement('audio');
  el.id = 'player-audio';
  document.body.appendChild(el);
  return el;
})();
audio.preload = 'metadata';
audio.preservesPitch = true;
if ('mozPreservesPitch' in audio) audio.mozPreservesPitch = true;
if ('webkitPreservesPitch' in audio) audio.webkitPreservesPitch = true;

let pendingSeek = null;
let issuedSeek = null;     // 当前进行中的定位目标
let seekRaf = 0;           // 播放中推进进度条的 rAF 句柄（见 startSeekTicker）
let stallTimer = 0;
let stallRetry = 0;
let stallFrom = 0;
// 用户的播放意图。不能拿 audio.paused 当"是不是该在播"：
// 切后台/来电/加载失败都可能让元素停在 paused=false 却没声音的状态，
// 之后点播放反而执行 pause，于是"暂停了再也回不来"。
let wantPlay = false;
let userPaused = null;      // 只记录用户主动暂停，系统中断、断流和换源不参与跨设备续播

// iOS 的 <audio> 一旦自然播完（ended），WebKit 会关掉本页的 audio session：
// 前台还能重新 play()，后台会被直接拒绝，锁屏/控制中心的按钮随之全部失灵。
// 让元素永远 loop，在它回卷到 0 的那一刻同步切下一集 —— 没有 ended，
// session 就不会被关掉（WebKit bug 261858 / 243258）。
audio.loop = true;
let lastTime = 0;          // 上一次 timeupdate 的位置，用来识别"回卷"
let lastTimeAt = 0;        // lastTime 更新时的时间戳，用于判断跨后台后是否真能到达结尾
let manualSeekAt = 0;      // 本页主动定位的时间，别把拖动误判成自然播完
let seekNearEnd = false;   // 用户主动拖到了结尾附近，这次的"回卷"算播完
let wrapping = false;      // 正在切下一集，防止 seeking/timeupdate 重复触发
let needReload = false;    // 断流后元素停在截断的结尾，下次播放必须先 load()
let playedThisPage = false; // 本页是否真的出过声（见 requestPlay 里的 iOS 26 兜底）
let sourceFresh = false;    // src 是不是刚在同一个手势里设过，别再重设一次
let lastAudioMoveAt = 0;    // currentTime 最近一次推进的时间
let lastPlayStartAt = 0;    // 最近一次发起 play() 的时间
let lastForegroundAt = 0;   // 最近一次回前台的时间，用于防抖与判断前台存活
let playWatchdog = 0;       // play() resolve 了却一直没声音时的兜底定时器
let playAttempt = 0;        // 每次播放尝试的编号，防止旧定时器误伤新尝试
let playRetried = false;    // 当前尝试是否已经走过换源重试
let playDeniedHidden = false; // 后台 play() 已收到 NotAllowedError，避免 canplay 重复撞墙
let backgroundResumeAt = null; // 锁屏续播前的位置，实际时间推进后才清除
// 后台暂停时把播放速率降到 0：元素保持 playing，媒体会话不会被拆掉，
// 控制中心再点播放时只要恢复原速率就能接着出声。iOS 18.7 上真正 pause()
// 之后，后台 play() 会 resolve、进度也走，但解码器不再出声（真机录音复现）。
// 光降速率不够：后台停留久了 WebKit 会挂起媒体管线，恢复速率时间轴仍不动。
// 暂停期间再放一条独立静音轨，让音频会话和管线一直有输出（真机录音验证）。
let mediaPausedAtZeroRate = false;
let keepAlive = null;
let playCall = 0;          // 忽略之前的播放请求异步返回的失败
let hiddenAt = 0;           // 切到后台的时间，回来时判断离开了多久
let wasHidden = false;      // 页面是否进过后台，区分冷启动 pageshow 与真实回前台
let preloadAudio = null;    // 预加载下一集用的第二个元素（只 load，不 play）
let preloadForId = '';      // 已经为哪一集预加载过下一集
let lastPosStateAt = 0;     // setPositionState 的节流时间
let rearmPending = false;   // ambient -> playback 切换正在异步进行中
let lastAsState = '';       // 上一次观测到的 audioSession.state（iOS 26+）

const STALL_RETRY_MAX = 3;
const STALL_WAIT_MS = 5000;          // 第 n 次重试等 n*5 秒
const PLAY_ALIVE_MS = 5000;          // 前台超过这么久没推进就当作没在响
const BACKGROUND_RESUME_MS = 1800;  // 锁屏恢复时尽快识别虚假的 playing
const PLAY_WATCHDOG_MS = 4000;       // play() 之后多久还没声音就强制换源重试
const PLAY_WATCHDOG_MAX = 15000;     // 一直在“加载中”时最多等这么久，之后按卡死处理
const NEXT_PRELOAD_LEAD = 180;       // 剩这么多秒时预载下一集，后台切集不用现等网络

/* ================= 真机播放诊断 =================
 * iOS 的后台播放失败没法在本地复现，也没有任何页面能观测的“是否真的出声”信号。
 * 这里记一个很小的环形事件表（最后 80 条），随同步请求一起写到 /sync/dev-*.json。
 * 出问题后从服务器上读那台设备的 diag 就能知道：是 currentTime 停了、还是
 * 一直在推进但静音、audioSession 停在哪一类、页面有没有收到回前台事件。
 * 字段：ts 秒级时间戳；e 事件名；ct 播放位置；p 是否 paused；rs/ns readyState/
 * networkState；h 是否 document.hidden；wp 播放意图；as audioSession 类别；
 * ms mediaSession.playbackState。
 */
const DIAG_MAX = 80;
let diag = readLS(LS_DIAG, []);
if (!Array.isArray(diag)) diag = [];
let diagSampleAt = 0;

function diagSnap() {
  const as = navigator.audioSession;
  return {
    ct: Math.round((audio.currentTime || 0) * 10) / 10,
    rate: audio.playbackRate,
    dur: Math.round((audio.duration || 0) * 10) / 10,
    p: audio.paused ? 1 : 0,
    rs: audio.readyState,
    ns: audio.networkState,
    err: audio.error ? audio.error.code : 0,
    h: document.hidden ? 1 : 0,
    wp: wantPlay ? 1 : 0,
    zr: mediaPausedAtZeroRate ? 1 : 0,
    as: as ? (as.type || '?') : '-',
    ast: as ? (as.state || '-') : '-',
    ms: navigator.mediaSession ? (navigator.mediaSession.playbackState || '-') : '-',
  };
}
function diagEvent(e, extra) {
  diag.push(Object.assign({ ts: Math.round(Date.now() / 1000), e: e }, diagSnap(), extra || {}));
  if (diag.length > DIAG_MAX) diag.splice(0, diag.length - DIAG_MAX);
  writeLS(LS_DIAG, diag);
}
diagEvent('boot', {
  build: BUILD,
  sa: navigator.standalone ? 1 : 0,
  secure: window.isSecureContext ? 1 : 0,
  hasAS: navigator.audioSession ? 1 : 0,
  hasMS: navigator.mediaSession ? 1 : 0,
});
window.__podcastDiag = () => diag;
// iOS 26 才暴露 state；18.7 上这个属性不存在，加了也只是为了记录。
// 如果中断结束（interrupted -> inactive/active）且用户意图仍在播放，试着接回来。
try {
  if (!nativePlayback && navigator.audioSession && navigator.audioSession.addEventListener) {
    lastAsState = navigator.audioSession.state || '';
    navigator.audioSession.addEventListener('statechange', () => {
      const cur = navigator.audioSession.state || '';
      const prev = lastAsState;
      lastAsState = cur;
      diagEvent('as-state', { prev: prev || '-' });
      if (prev === 'interrupted' && cur && cur !== 'interrupted'
          && current && wantPlay && audio.paused) {
        if (document.hidden) requestPlay();
        else resumeIfNeeded(0);
      }
    });
  }
} catch (_) {}

// 网络断流时浏览器会把"已经缓冲到哪"当成整个音频资源的结尾：duration 会变成一个
// 明显偏小的值（也可能直接是 NaN / Infinity），播到那儿就触发 ended。
// 这和"真播完了"完全不是一回事，绝不能拿它当完播、更不能自动跳下一集。
// 判据：媒体时长必须有限、大于 0，且不能明显短于 feed 里声明的时长。
function mediaDurationOk() {
  const dur = audio.duration;
  if (!isFinite(dur) || dur <= 0) return false;
  const declared = current && current.e.d ? current.e.d : 0;
  return !(declared > 0 && dur < declared * 0.9);
}
// 显示/算百分比用的时长：媒体时长不可信就退回 feed 声明的，免得按错误总长算
function displayDuration() {
  if (nativePlayback) return (nativeState && nativeState.id === current?.id ? nativeState.duration : 0) || current?.e.d || 0;
  if (mediaDurationOk()) return audio.duration;
  return (current && current.e.d) || 0;
}
// 这次是不是真的播到结尾了
function playbackCompleted() {
  if (!current || audio.error || !mediaDurationOk()) return false;
  return audio.currentTime >= audio.duration - 2;
}

function cancelResume() {
  if (stallTimer) { clearTimeout(stallTimer); stallTimer = 0; }
}

// 元素现在是不是真的能出声：paused 不可信（见前面 wantPlay 的注释），
// 有数据、没错误才算数。
function isMediaAlive() {
  return !audio.error && audio.readyState >= 2;
}

// iOS 16.4+ 的 Audio Session API：显式声明"这是媒体播放"，系统才按播放类
// 应用处理音频路由和后台生命周期。必须在用户手势的同步路径里设置，
// 不支持这个 API 的浏览器直接跳过。
function armAudioSession() {
  try {
    if (navigator.audioSession) navigator.audioSession.type = 'playback';
  } catch (_) {}
}

// iOS 18.7 的 WebKit bug 323104：GPU 进程重启后，Web 进程里缓存的 audio
// session 类别不会失效。页面之前把类型钉在 'playback'，再设一次会被去重，
// 系统侧却已经退回 ambient（被静音键硬静音）—— 表现就是"显示在播但没声音"。
// 先切到 ambient，再在下个任务切回 playback，强制把 SetCategory 重新发一遍。
// 仅在 watchdog 确认卡住后使用；切换落地后才重载音源。
function rearmAudioSession(after) {
  if (!navigator.audioSession || document.hidden || rearmPending) {
    after();
    return;
  }
  diagEvent('rearm');
  try {
    navigator.audioSession.type = 'ambient';
  } catch (_) {
    armAudioSession();
    after();
    return;
  }
  rearmPending = true;
  setTimeout(() => {
    rearmPending = false;
    armAudioSession();
    diagEvent('rearm-done');
    after();
  }, 0);
}

// play() 在旧 WebKit 上可能不返回 Promise，统一走这里，别让同步异常
// 把后面的逻辑打断。
function callPlay() {
  const call = ++playCall;
  const startedHidden = document.hidden;
  const reject = (err) => {
    if (call === playCall && wantPlay) onPlayError(err, startedHidden);
  };
  lastPlayStartAt = Date.now();
  let p;
  try { p = audio.play(); } catch (err) { reject(err); return; }
  if (p && typeof p.catch === 'function') p.catch(reject);
}

function clearPlayWatchdog() {
  if (playWatchdog) { clearTimeout(playWatchdog); playWatchdog = 0; }
  playAttempt++;
}

// 播放位置：源还没加载时（比如 PWA 被回收后重开、播放器只是摆回来）
// 用 pendingSeek / 已保存的进度，别让界面显示成 0:00。
function currentPosition() {
  if (pendingSeek != null) return pendingSeek;
  if (userPaused?.position != null) return userPaused.position;
  if (nativePlayback) return nativeState && nativeState.id === current?.id ? nativeState.position : 0;
  return isFinite(audio.currentTime) ? Math.max(audio.currentTime, 0) : 0;
}

function savedPosition(it) {
  const pr = it && progress[it.id];
  return pr && !isFinished(pr) && pr.p > 0 ? pr.p : 0;
}

function safeResumePos(fallback) {
  if (pendingSeek != null || userPaused?.position != null) return currentPosition();
  if (audio.readyState >= 1 && !audio.error) return currentPosition();
  return lastTime || savedPosition(current) || fallback || 0;
}

function confirmPendingSeek() {
  if (pendingSeek == null || audio.readyState < 1 || audio.seeking) return;
  if (Math.abs(audio.currentTime - pendingSeek) <= 0.25) pendingSeek = null;
}

// 保留目标直到 seeked 或媒体位置确认，切源期间仍用这个位置显示。
function applyPendingSeek() {
  if (pendingSeek == null || audio.readyState < 1 || audio.seeking) return;
  if (mediaDurationOk()) {
    pendingSeek = Math.min(pendingSeek, Math.max(0, audio.duration - 0.5));
  }
  confirmPendingSeek();
  if (pendingSeek == null || (isFinite(audio.duration) && pendingSeek >= audio.duration)) return;
  manualSeekAt = Date.now();
  issuedSeek = pendingSeek;
  try { audio.currentTime = pendingSeek; } catch (_) {}
}

// 元素此刻是不是真的在响（或刚发起起播/刚回前台还在缓冲窗口内）。
// 不能只看 wantPlay（iOS 上 play() 可能 resolve 却卡住），也不能只看 readyState
// 或过期太久的 lastAudioMoveAt（刚点播放缓冲中、刚从锁屏回到前台时按钮显示着
// 暂停图标，用户再点应该执行暂停，而不是又撞一次 requestPlay）。
function isActuallyPlaying() {
  if (!wantPlay || audio.ended || audio.error || audio.paused) return false;
  if (document.hidden) return true;
  const ref = Math.max(lastAudioMoveAt, lastPlayStartAt, lastForegroundAt);
  if (!ref) return isMediaAlive();
  return Date.now() - ref < PLAY_ALIVE_MS;
}

// WebKit 可能发出 playing，但媒体时间卡在暂停点。锁屏续播也检查实际位置；
// 若 iOS 冻结了 JS 计时器，回前台时计时器可以接着检查。
function armPlayWatchdog(at, retried) {
  clearPlayWatchdog();
  playRetried = !!retried;
  const token = playAttempt;
  const armedAt = Date.now();
  const check = () => {
    playWatchdog = 0;
    if (token !== playAttempt || !wantPlay || !current) return;
    const backgroundResume = backgroundResumeAt != null;
    if (document.hidden && !backgroundResume) return;
    const waited = Date.now() - armedAt;
    // 还没拿到可用数据、网络仍在加载：慢网先继续等。但这里不能像以前一样
    // 直接 return —— 那样这个 watchdog 就永久作废了，元素真卡死在加载态时
    // 没人再兜底。最多等到 PLAY_WATCHDOG_MAX，之后按卡死处理。
    if (audio.readyState < 2 && audio.networkState === 2) {
      if (waited < PLAY_WATCHDOG_MAX) {
        playWatchdog = setTimeout(check, 2000);
        return;
      }
      diagEvent('watch-stuck', { waited: Math.round(waited / 1000) });
    }
    if (backgroundResume && confirmBackgroundResume()) return;
    if (backgroundResume && document.hidden) {
      if (!retried && !audio.error && audio.readyState >= 1 && !audio.seeking && pendingSeek == null) {
        // 同值不会更新底层播放器。重新下发非零速率，保留已缓冲的源和锁屏会话。
        refreshBackgroundRate();
        armPlayWatchdog(backgroundResumeAt, true);
      } else {
        audio.playbackRate = settings.speed;
        diagEvent('ms-wait-foreground');
      }
      return;
    }
    const moved = isFinite(at) && audio.currentTime > at + 0.2;
    if (!backgroundResume && audio.paused && lastAudioMoveAt >= armedAt) return;
    if (!backgroundResume && !audio.paused && isMediaAlive() && pendingSeek == null
        && (moved || lastAudioMoveAt >= armedAt)) return;
    if (playRetried && !backgroundResume) {
      diagEvent('watch-giveup');
      backgroundResumeAt = null;
      wantPlay = false;
      audio.pause();
      setPlayIcon(false);
      syncPlaybackState();
      setStatus('播放没起来，点播放继续');
      return;
    }
    const pos = backgroundResume ? (pendingSeek ?? backgroundResumeAt) : safeResumePos(at);
    diagEvent('watch-reload', { pos: Math.round(pos) });
    // 先做一次 ambient -> playback 的类别切换（WebKit bug 323104），
    // 再换源。有些"play() resolve 了但没起来"其实是 GPU 进程重启后
    // 类别缓存失效，只重载音源救不回来。
    rearmAudioSession(() => {
      if (token !== playAttempt || !wantPlay || !current || document.hidden) return;
      if (backgroundResume && confirmBackgroundResume()) return;
      backgroundResumeAt = null;
      reloadAt(backgroundResume ? pos : safeResumePos(pos), true);
    });
  };
  playWatchdog = setTimeout(check, backgroundResumeAt == null ? PLAY_WATCHDOG_MS : BACKGROUND_RESUME_MS);
}

// 当前位置是不是"从结尾回卷到了开头"。用户自己拖进度条不算；
// GPU 重启 / 内部 load() 把 2000s 突然清回 0 也不算，必须检查元素还在正常播放态
// 且从上次记录位置起确实来得及播到结尾。
function maybeWrapped(from, to) {
  if (wrapping || !current || pendingSeek != null) return false;
  if (Date.now() - manualSeekAt < 1500 && !seekNearEnd) return false;
  if (!isFinite(from) || !isFinite(to) || from <= 3 || to >= 1.5 || from - to <= 2) return false;
  if (seekNearEnd) return true;
  if (audio.paused || audio.readyState < 2) return false;
  const dur = audio.duration;
  if (isFinite(dur) && dur > 0) {
    // 锁屏后 timeupdate 可能被系统节流几十秒，按经过时间 * 倍速 + 15s 容差判断是否可能到达结尾
    const elapsed = lastTimeAt ? (Date.now() - lastTimeAt) / 1000 : 10;
    const maxPos = from + Math.max(0, elapsed) * (audio.playbackRate || 2) + 15;
    if (from < dur - 10 && maxPos < dur) return false;
  }
  return true;
}

// 重新走一遍资源选择，再定位回断点播放。
// 后台被系统挂起/中断之后，元素可能停在"请求过播放但没有任何数据"甚至 error 的状态，
// 这时光调 play() 不会重新拉流，必须 load()。
// hard 只在两种情况传 true：iOS 26 的 PWA 重开后"有 src 却不出声"（WebKit bug
// 295518），以及 watchdog 确认元素卡死。那种情况下要先清空 src 再设回同一个地址，
// 才能强制 WebKit 重新走加载流程。普通恢复不要清 src —— 重建音源会丢掉现有的
// audio session 和缓冲，在 iOS 后台反而更容易把播放掐断。
function reloadAt(pos, hard) {
  if (!current) return;
  mediaPausedAtZeroRate = false;
  keepAliveStop();
  diagEvent('reload', { pos: Math.round(pos), hard: hard ? 1 : 0, hidden: document.hidden ? 1 : 0 });
  wantPlay = true;                 // 音频优先，刷新包别再来抢连接
  playDeniedHidden = false;
  holdFeedsForPlayback();          // 正在下载的条目包当场撤掉
  clearPlayWatchdog();
  cancelResume();
  pendingSeek = pos;
  audio.loop = true;
  needReload = false;
  lastTime = 0;
  lastTimeAt = Date.now();
  seekNearEnd = false;
  sourceFresh = false;
  armAudioSession();
  if (hard && !document.hidden && audio.getAttribute('src')) {
    audio.removeAttribute('src');
    audio.load();
  }
  audio.src = playbackURL(current);
  audio.load();
  audio.playbackRate = settings.speed;
  // hard 就是"已经重试过一轮"的标记：watchdog 再失败一次就直接提示用户，
  // 不要无限换源重试。
  armPlayWatchdog(pendingSeek || 0, !!hard);
  callPlay();
}

function resumePausedPosition() {
  const position = userPaused?.position;
  userPaused = null;
  if (position == null) return false;
  pendingSeek = position;
  return true;
}

// 想继续播（锁屏播放键、回来点播放、从后台恢复）都走这里
function requestPlay() {
  if (nativePlayback) { if (current) playNative(current); return; }
  if (!current) return;
  resumePausedPosition();
  const fromZeroRate = mediaPausedAtZeroRate;
  mediaPausedAtZeroRate = false;
  if (fromZeroRate) keepAliveStop();
  armAudioSession();
  cancelResume();                      // 用户/系统主动操作了，撤掉待执行的自动重试
  wantPlay = true;
  playDeniedHidden = false;
  holdFeedsForPlayback();              // 音频要起播，正在下载的条目包先让路
  audio.loop = true;                   // 任何路径都不要让元素自然 ended
  if (!fromZeroRate) audio.playbackRate = settings.speed;
  const at = safeResumePos(0);
  // 上次加载失败、系统把 src 清掉了、断流停在截断的结尾，或这是本页第一次播放：
  // 直接 play() 救不回来。iOS 26 的 PWA 重开后尤其明显，必须在 play() 前
  // 重新走一遍加载（WebKit bug 295518）。
  const coldStart = !playedThisPage && !sourceFresh;
  const broken = !audio.getAttribute('src') || !!audio.error || needReload
    || audio.src !== playbackURL(current);
  // 浏览器在后台回收过媒体元素（例如 GPU 进程重启后自己 load()）时，
  // src 还在、也没报错，但 currentTime 已经回到 0。
  // 前台直接重载定位；后台则保留现有音源不调用 load()，靠 pendingSeek 在 loadedmetadata 定位回去，
  // 避免在后台重建音源被 iOS 拒绝或丢掉 Now Playing。
  const reset = !sourceFresh && at > 5
    && audio.readyState < 1 && audio.networkState !== 2;
  const needReset = broken || (!document.hidden && (reset || coldStart));
  diagEvent('request', {
    cold: coldStart ? 1 : 0, broken: broken ? 1 : 0, reset: reset ? 1 : 0,
    resetting: needReset ? 1 : 0, hidden: document.hidden ? 1 : 0,
  });
  sourceFresh = false;
  if (needReset) {
    if (document.hidden && backgroundResumeAt != null) {
      diagEvent('ms-wait-foreground');
      return;
    }
    reloadAt(at, coldStart && !document.hidden);
    return;
  }
  if (at > 0 && audio.readyState < 1) pendingSeek = at;
  applyPendingSeek();
  if (fromZeroRate) {
    // 先提交同步断点，再解冻音频，避免从旧位置短暂出声。
    audio.playbackRate = settings.speed;
    // 元素在 0 倍速期间从没 pause 过，恢复速率不会再派发 play/playing，
    // 播放器图标和媒体会话状态得在这里补上。
    setPlayIcon(true);
    syncPlaybackState();
    updatePositionState(true);
    startSeekTicker();
    diagEvent('zero-rate-resume');
  }
  armPlayWatchdog(at, false);
  callPlay();
}

function cancelPlaybackIntent(byUser = false) {
  userPaused = byUser ? userPaused || { position: null } : null;
  backgroundResumeAt = null;
  wantPlay = false;
  playCall++;
  playDeniedHidden = false;
  clearPlayWatchdog();
  cancelResume();
}

// 用户主动暂停：清掉播放意图，回到前台时不会被自动恢复
function userPause() {
  if (nativePlayback) { wantPlay = false; nativeCommand('pause'); return; }
  diagEvent('user-pause');
  mediaPausedAtZeroRate = false;
  keepAliveStop();
  if (backgroundResumeAt != null) audio.playbackRate = settings.speed;
  cancelPlaybackIntent(true);
  audio.pause();
  syncPlaybackState();
  setupMediaSession();
  saveProgress(true);
}

// 从后台回到前台 / bfcache 恢复：意图是播放、元素却没了声音，就补一下。
// 系统在后台把 WebContent 挂起时，定时器也会一起冻住，自动重试用不上，
// 只能等回到前台补这一下。
function resumeIfNeeded(awayMs) {
  if (!current || !wantPlay || document.hidden) {
    diagEvent('resume-skip', {
      why: !current ? 'noc' : !wantPlay ? 'nowant' : 'hidden',
      away: Math.round((awayMs || 0) / 1000),
    });
    return;
  }
  if (backgroundResumeAt != null && !confirmBackgroundResume() && !playWatchdog) {
    const pos = pendingSeek ?? backgroundResumeAt;
    backgroundResumeAt = null;
    reloadAt(pos, false);
    return;
  }
  // 后台排下的重试定时器会被冻住。离开很久回来时直接接手续播，
  // 不再干等那个已经过期的定时器；短时间离开还是让它自己跑完。
  if (stallTimer) {
    if (awayMs > 60000) cancelResume();
    else { diagEvent('resume-wait', { away: Math.round((awayMs || 0) / 1000) }); return; }
  }
  const at = safeResumePos(0);
  // 浏览器自己 load() 过（GPU 进程重启 / 媒体会话被拆）时 currentTime 会回到 0，
  // 但 src 还在、也不报错；不补这一下就会从头开始或者卡在 0 不动。
  const wasReset = audio.readyState < 1 && audio.networkState !== 2;
  // 正在正常播放，别打扰。后台可能没有 timeupdate，所以这里不更新
  // lastAudioMoveAt：回到前台后由真实的 timeupdate 证明它还在响。
  // 但也挂一个 watchdog：如果元素只是"报 paused=false"却没声音，
  // 4 秒后检查时间轴是否推进。
  if (playedThisPage && !needReload && !audio.paused && isMediaAlive()) {
    diagEvent('resume-alive', { away: Math.round((awayMs || 0) / 1000) });
    if (!playWatchdog) armPlayWatchdog(audio.currentTime, playRetried);
    return;
  }
  // 只有元素真的坏了（没源 / 报错 / 断流 / 被浏览器重置 / bfcache 恢复）才重建音源。
  // 离开多久都不作为重建的理由：iOS 只是把元素暂停时，原地 play() 就能接回来，
  // 而重设 src 会丢掉 audio session 和缓冲，反而可能把后台播放彻底弄断。
  if (!audio.getAttribute('src') || audio.error || needReload || wasReset || !playedThisPage) {
    diagEvent('resume-reload', { reset: wasReset ? 1 : 0, err: audio.error ? audio.error.code : 0, cold: playedThisPage ? 0 : 1 });
    reloadAt(at, !playedThisPage);
    return;
  }
  armAudioSession();
  applyPendingSeek();
  diagEvent('resume-play', { away: Math.round((awayMs || 0) / 1000) });
  armPlayWatchdog(at, false);
  callPlay();
}

// 快播完时预载下一集：后台没有用户手势，换源后要尽快有数据，
// 否则 iOS 容易把"新音源还没就绪"当成播放失败。这里只 load 不 play，
// muted 保证它不会抢当前这一集的 Now Playing。
function preloadNextEpisode() {
  if (!current || preloadForId === current.id) return;
  const d = audio.duration;
  if (!isFinite(d) || d <= 0 || d - audio.currentTime > NEXT_PRELOAD_LEAD) return;
  preloadForId = current.id;
  const next = nextEpisode();
  if (!next) return;
  if (!preloadAudio) {
    preloadAudio = document.createElement('audio');
    preloadAudio.preload = 'metadata';  // 只热身连接/元数据，不跟正在播的音频抢带宽
    preloadAudio.muted = true;
    preloadAudio.setAttribute('aria-hidden', 'true');
    document.body.appendChild(preloadAudio);
  }
  try {
    preloadAudio.src = playbackURL(next);
    preloadAudio.load();
  } catch (_) {}
}

// 换集时把预载元素停掉：它预载的往往正是刚切过来的这一集，
// 不取消的话它会和主播放器同时下载同一个文件，把起播拖慢。
function resetPreload() {
  preloadForId = '';
  if (!preloadAudio) return;
  try {
    preloadAudio.pause();
    preloadAudio.removeAttribute('src');
    preloadAudio.load();
  } catch (_) {}
}

// 断流不跳集，改成从断点重试拉流（退避重试，最多 3 次）
let stallAt = 0;

function resetStallState() {
  stallRetry = 0;
  stallFrom = 0;
  stallAt = 0;
}

function stopPlaybackOnGiveUp(msg) {
  backgroundResumeAt = null;
  mediaPausedAtZeroRate = false;
  keepAliveStop();
  wantPlay = false;
  clearPlayWatchdog();
  try { audio.pause(); } catch (_) {}
  setPlayIcon(false);
  syncPlaybackState();
  setStatus(msg);
}

// loop 回卷到 0：这不是用户拖动，可能是真的播完了，也可能是网络断流时
// 浏览器把"已缓冲的末尾"当成整个音频的结尾。必须在这个事件里同步处理，
// 不能丢给 setTimeout —— 后台的定时器会被冻住。
function onTrackWrapped() {
  if (!current || wrapping) return;
  diagEvent('wrap', { ok: mediaDurationOk() ? 1 : 0, hidden: document.hidden ? 1 : 0 });
  wrapping = true;
  try {
    const id = current.id;
    // 时长明显短于 feed 声明 → 断流，不是完播：停下来等网络恢复后从断点重试。
    if (!mediaDurationOk()) {
      // 不要关掉 loop：一旦 loop 被关，元素下次就可能在后台自然 ended，
      // WebKit 会顺手关掉本页的 audio session，锁屏控制和续播全都回不来。
      const at = Math.max(savedPosition(current), lastTime || 0);
      if (document.hidden && stallRetry < STALL_RETRY_MAX) {
        stallRetry++;
        stallAt = Date.now();
        stallFrom = at;
        reloadAt(at, false);
        return;
      }
      try { audio.pause(); } catch (_) {}
      needReload = true;             // 下次 play() 必须重新 load，回到断点
      manualSeekAt = Date.now();
      try { audio.currentTime = at; } catch (_) {}
      scheduleResume('音频被网络中断');
      return;
    }
    const d = audio.duration;
    touchProgress(id, { p: d, d: d });
    setFinished(id, true);
    saveProgress(true);
    const next = nextEpisode();
    if (next) {
      play(next);
      return;
    }
    wantPlay = false;
    try { audio.pause(); } catch (_) {}
    if (d > 0) {
      // 停在结尾附近，别让 loop 把界面又拽回 0:00
      try { manualSeekAt = Date.now(); audio.currentTime = Math.max(0, d - 0.5); } catch (_) {}
    }
    setStatus('列表里没有可接着播的单集了');
    render();
  } finally {
    wrapping = false;
    seekNearEnd = false;
  }
}

function scheduleResume(reason) {
  if (!current || stallTimer) return;
  const id = current.id;
  if (stallRetry >= STALL_RETRY_MAX) {
    stopPlaybackOnGiveUp(reason + '，重试 ' + STALL_RETRY_MAX + ' 次仍未恢复，点播放可继续');
    return;
  }
  stallRetry++;
  stallAt = Date.now();
  const wait = STALL_WAIT_MS * stallRetry;
  setStatus(reason + '，' + Math.round(wait / 1000) + ' 秒后从断点重试（'
            + stallRetry + '/' + STALL_RETRY_MAX + '）');
  stallTimer = setTimeout(() => {
    stallTimer = 0;
    if (!current || current.id !== id || !wantPlay) return; // 已经换集、关掉或暂停了
    if (!audio.paused && isMediaAlive()) return; // 已经自己在放了
    stallFrom = safeResumePos(0);
    reloadAt(stallFrom);
  }, wait);
}

audio.addEventListener('loadedmetadata', () => {
  if (!mediaPausedAtZeroRate) audio.playbackRate = settings.speed;
  diagEvent('meta', { seek: pendingSeek == null ? -1 : Math.round(pendingSeek), dur: Math.round((audio.duration || 0) * 10) / 10 });
  applyPendingSeek();
  lastTime = audio.currentTime;
  lastTimeAt = Date.now();
  if (current && userPaused?.position == null) {
    const d = displayDuration();
    if (d > 0) {
      touchProgress(current.id, { d: d });
      saveProgress(true);
    }
  }
  updateTimes();
  updateSeekBar();
  updatePositionState(true);
  preloadNextEpisode();
});

// 某些 iOS WebKit 版本在 loadedmetadata 阶段 seekable 尚未就绪，会忽略 currentTime 赋值；
// 在 loadeddata / canplay 时补一次，确保断点一定落地。
audio.addEventListener('loadeddata', () => {
  if (pendingSeek != null) applyPendingSeek();
});

// 数据已经能播了，但元素还停在 paused（play() 在元数据到之前被丢掉，
// 或者后台切集 / 重载后等数据就绪再起播）。用户意图仍是播放时补一次。
audio.addEventListener('canplay', () => {
  if (pendingSeek != null) applyPendingSeek();
  if (!wantPlay || !audio.paused || playDeniedHidden) return;
  diagEvent('canplay-play', { hidden: document.hidden ? 1 : 0 });
  armAudioSession();
  if (!playWatchdog && !document.hidden) {
    armPlayWatchdog(safeResumePos(0), playRetried);
  }
  callPlay();
});

audio.addEventListener('emptied', () => {
  diagEvent('emptied');
  // 自己换源会先清 lastTime；WebKit 自行卸载时保留最后确认的位置。
  if (current && pendingSeek == null && userPaused?.position == null && lastTime > 0) {
    pendingSeek = lastTime;
    lastTime = 0;
  }
  setupMediaSession();
});

// loop 回卷时先改 currentTime 再发事件，seeking / timeupdate 哪个先到都接住。
// 两处都只认 maybeWrapped()，用户拖动由 manualSeekAt 排除。
audio.addEventListener('seeking', () => {
  if (maybeWrapped(lastTime, audio.currentTime)) onTrackWrapped();
});
audio.addEventListener('seeked', () => {
  confirmPendingSeek();
  // 上一次拖动尚未结束时，锁屏或页面可能已提交新的目标。
  if (pendingSeek != null && pendingSeek !== issuedSeek) applyPendingSeek();
  setupMediaSession();
  lastTime = audio.currentTime;      // 手动定位后同步基准，避免下次误判
  lastTimeAt = Date.now();
  updateTimes();
  updateSeekBar();
  updatePositionState(true);
});

audio.addEventListener('timeupdate', () => {
  // 20 秒留一个采样点，区分后台时间仍在推进和媒体元素卡住。
  if (Date.now() - diagSampleAt > 20000) { diagSampleAt = Date.now(); diagEvent('tick'); }
  if (!current || !audio.duration || audio.seeking || userPaused?.position != null) return;
  confirmPendingSeek();
  if (pendingSeek != null) return;
  if (maybeWrapped(lastTime, audio.currentTime)) { onTrackWrapped(); return; }
  if (!audio.paused && audio.currentTime > lastTime) lastAudioMoveAt = Date.now();
  confirmBackgroundResume();
  lastTime = audio.currentTime;
  lastTimeAt = Date.now();
  const d = displayDuration();
  if (!d) return;
  updateSeekBar();
  updateTimes();

  touchProgress(current.id, { p: audio.currentTime, d: d });
  // 时长可信时才判断完播：断流造成的假结尾不能落成完播记录。
  // setFinished 只在 0->1 那一次记完播时间 c，所以重复调用不会把 c 冲成"最后一次写入时间"。
  if (mediaDurationOk() && audio.currentTime / audio.duration >= DONE_RATIO) setFinished(current.id, true);
  saveProgress(false);

  // 重试后稳定播放 30 秒才算恢复，把重试计数清零
  if (stallRetry && stallAt && Date.now() - stallAt > 30000 && audio.readyState >= 3) {
    resetStallState();
  }

  const fillEl = bars.get(current.id);
  if (fillEl) fillEl.style.width = ((audio.currentTime / d) * 100).toFixed(1) + '%';

  updatePositionState(false);
  preloadNextEpisode();
});

// 浏览器自己认定"拿不到数据"了。注意：缓冲已满（readyState >= 3）且正在播时，
// 浏览器停下 Range 下载也会派发 stalled，不能当成断流计次，否则 3 次后就会误杀 wantPlay。
audio.addEventListener('stalled', () => {
  diagEvent('stalled');
  if (!current || !wantPlay || document.hidden) return;
  if (!audio.paused && audio.readyState >= 3) return;
  scheduleResume('音频缓冲中断');
});
audio.addEventListener('waiting', () => diagEvent('waiting'));

// force=false 时最多一秒上报一次：锁屏面板会自己按上次的位置外推，
// 不需要跟着 timeupdate 每 250ms 喂一次，高频 IPC 反而更容易被系统挂起。
function updatePositionState(force, posOverride) {
  if (nativePlayback) return;
  if (!('mediaSession' in navigator) || !navigator.mediaSession.setPositionState) return;
  if (!current) return;
  const now = Date.now();
  if (!force && now - lastPosStateAt < 1000) return;
  const d = displayDuration();
  if (!(d > 0)) return;
  lastPosStateAt = now;
  const pos = posOverride != null ? Math.max(0, posOverride) : currentPosition();
  try {
    navigator.mediaSession.setPositionState({
      duration: d,
      position: Math.min(pos, d),
      playbackRate: audio.playbackRate || settings.speed,
    });
  } catch (_) {}
}

// 定位的唯一入口：锁屏拖动、快进和后退都走它。
// 元数据还没到时先记进 pendingSeek（loadedmetadata 会应用），
// 否则 currentTime 赋值会被元素直接丢掉。
function seekTo(t) {
  if (!current || !isFinite(t)) return;
  if (userPaused) userPaused.position = null;
  t = Math.max(0, t);
  const d = displayDuration();
  // 不要正好拖到 duration：loop 下会被当成回卷，自动跳到下一集。
  if (d > 0) t = Math.min(t, Math.max(0, d - 0.5));
  if (nativePlayback) {
    pendingSeek = t;
    if (nativeTrackID === current.id) {
      nativeCommand('seek', { position: t });
    } else {
      touchProgress(current.id, { p: t, d: d });
      saveProgress(true);
    }
    updateTimes(t);
    paintSeek(t, d);
    return;
  }
  seekNearEnd = d > 0 && t >= d - 1;  // 拖到结尾附近：这次的"回卷"按播完处理
  manualSeekAt = Date.now();          // 标记成本页主动定位，别被识别成自然播完
  pendingSeek = t;
  if (backgroundResumeAt != null) backgroundResumeAt = t;
  lastTime = t;
  lastTimeAt = manualSeekAt;
  applyPendingSeek();
  cancelResume();                 // 用户自己定位了，撤掉待执行的自动重试
  touchProgress(current.id, { p: t });
  saveProgress(true);
  updateTimes(t);
  paintSeek(t, d);
  updatePositionState(true, t);
}

function seekBy(delta) {
  if (!current) return;
  seekTo(currentPosition() + delta);
}

function syncPlaybackState() {
  if (nativePlayback) return;
  if ('mediaSession' in navigator) {
    navigator.mediaSession.playbackState = !current ? 'none'
      : (audio.paused || mediaPausedAtZeroRate ? 'paused' : 'playing');
  }
}

function refreshBackgroundRate() {
  const rate = audio.playbackRate === 1 ? 1.01 : 1;
  try {
    audio.playbackRate = rate;
  } catch (_) {}
  diagEvent('ms-rate-refresh');
}

function confirmBackgroundResume() {
  if (backgroundResumeAt == null || audio.paused || audio.seeking || pendingSeek != null
      || audio.currentTime <= backgroundResumeAt + 0.25) return false;
  backgroundResumeAt = null;
  audio.playbackRate = settings.speed;
  clearPlayWatchdog();
  diagEvent('ms-resumed');
  syncPlaybackState();
  updatePositionState(true);
  return true;
}
function setPlayIcon(playing) {
  $('plIcon').className = 'ico ' + (playing ? 'ico-pause' : 'ico-play');
  $('plPlay').setAttribute('aria-label', playing ? '暂停' : '播放');
}
// 后台 0 倍速暂停期间维持媒体会话用的静音轨。只 load 不主动播放；
// 必须等主音频先出过声，iOS 才允许在后台 play() 它。
function keepAlivePrepare() {
  if (keepAlive) return;
  keepAlive = new Audio(new URL('silence.mp3', document.baseURI).href);
  keepAlive.loop = true;
  keepAlive.preload = 'auto';
  keepAlive.setAttribute('aria-hidden', 'true');
  keepAlive.load();               // 前台正常播放时先取回来，第一次暂停就不用等网络
}
function keepAliveStart() {
  keepAlivePrepare();
  keepAlive.play().catch((err) => {
    diagEvent('ka-reject', { name: (err && err.name) || '?' });
  });
}
function keepAliveStop() {
  if (!keepAlive || keepAlive.paused) return;
  try { keepAlive.pause(); } catch (_) {}
}
audio.addEventListener('play', () => {
  if (!current || audio.paused) return;
  // 0 倍速冻结期间元素本来就是 playing，不该因为一次内部 play 事件就恢复出声。
  if (mediaPausedAtZeroRate) { try { audio.playbackRate = 0; } catch (_) {} return; }
  keepAliveStop();
  wantPlay = true;    // 系统默认控件直接 play() 时也把意图接回来
  if (resumePausedPosition()) applyPendingSeek();
  playDeniedHidden = false;
  lastPlayStartAt = Date.now();
  if (audio.playbackRate !== settings.speed) audio.playbackRate = settings.speed;
  diagEvent('play');
  holdFeedsForPlayback();          // 不管是哪条路径触发，音频都优先拿连接
  setPlayIcon(true);
  syncPlaybackState();
  updatePositionState(true);
  startSeekTicker();
});
audio.addEventListener('playing', () => {
  if (!current || audio.paused) return;
  // 缓冲恢复之类的内部事件不能把 0 倍速改回原速，否则会在后台偷偷出声。
  if (mediaPausedAtZeroRate) { try { audio.playbackRate = 0; } catch (_) {} return; }
  keepAliveStop();
  keepAlivePrepare();              // 前台先把静音轨取回来，第一次后台暂停不用等网络
  diagEvent('playing');
  if (backgroundResumeAt != null && document.hidden && !playRetried && audio.playbackRate === settings.speed) {
    refreshBackgroundRate();
  } else if (backgroundResumeAt == null && audio.playbackRate !== settings.speed) {
    audio.playbackRate = settings.speed;
  }
  playedThisPage = true;           // iOS 26 的"重开后静默失败"兜底可以收工了
  playDeniedHidden = false;
  audio.loop = true;               // 任何路径都不要让元素自然 ended
  cancelResume();                  // 自己缓冲好了，不用再重试
  armAudioSession();
  // iOS 会忽略"媒体真正开始播放之前"注册的 MediaSession handler。
  // 先把 metadata / playbackState 摆好，再注册 handler，顺序稳一点。
  if (current) updateMediaSession(current, true);
  syncPlaybackState();
  updatePositionState(true);
  setupMediaSession();
  preloadNextEpisode();
  const st = $('status').textContent;
  if (st.slice(0, 4) === '播放失败' || st.indexOf('重试') >= 0) setStatus('');
});
audio.addEventListener('pause', () => {
  if (!current || !audio.paused) return;
  // 耳机等系统控件可能直接暂停元素。保留换源、断流和结束时的恢复逻辑。
  if (wantPlay && audio.readyState >= 1 && !audio.error && !audio.ended && !needReload) {
    diagEvent('native-pause');
    cancelPlaybackIntent();
    touchProgress(current.id, { p: currentPosition(), d: displayDuration() });
  }
  mediaPausedAtZeroRate = false;
  keepAliveStop();
  diagEvent('pause');
  stopSeekTicker();
  updateSeekBar();           // 停在准确位置，别留最后一帧
  updateTimes();
  setPlayIcon(false);
  saveProgress(true);
  syncPlaybackState();
  updatePositionState(true); // 暂停后锁屏面板要停在这个位置，否则滑条会回跳到旧值
  // 暂停状态下锁屏面板还要能再点播放：iOS 可能在后台把 handler 丢掉，
  // 这里再补注册一次，播放键才不会没反应。
  setupMediaSession();
});
audio.addEventListener('ended', () => {
  diagEvent('ended');
  stopSeekTicker();
  // ended 一旦放出去，WebKit 就会关掉 audio session（后台无法再打开）。
  // 正常路径有 loop 兜着不会走到这里；这里只是最后的保险。
  audio.loop = true;
  if (current && !playbackCompleted()) {
    // 网络断流被当成"播完"了：记下位置，不标完播、不跳集，改成等网络恢复续播
    const at = Math.max(savedPosition(current), audio.currentTime || 0);
    touchProgress(current.id, { p: at });
    saveProgress(true);
    if (document.hidden && stallRetry < STALL_RETRY_MAX) {
      stallRetry++;
      stallAt = Date.now();
      stallFrom = at;
      reloadAt(at, false);
      return;
    }
    scheduleResume('音频被网络中断');
    return;
  }
  if (current) {
    const pr = setFinished(current.id, true);
    if (pr.d) pr.p = pr.d;
    touchProgress(current.id, {});
    saveProgress(true);
    render();
  }
  wantPlay = false;          // 这一集确实播完了，别再被前台恢复逻辑拉起来
  clearPlayWatchdog();
  const next = nextEpisode();
  if (next) play(next);
  else setStatus('列表里没有可接着播的单集了');
});
audio.addEventListener('error', () => {
  if (!current || !audio.getAttribute('src') || !audio.error) return;
  diagEvent('error', { code: audio.error ? audio.error.code : -1, hidden: document.hidden ? 1 : 0 });
  // 只是启动时摆回来的播放器、用户还没点播放：不重试，也别弹错误
  if (!wantPlay) return;
  if (audio.src.includes('/api/pinned.mp3?')) {
    const source = audio.src;
    fetch(source, { method: 'HEAD', cache: 'no-store' }).then((r) => {
      if (r.status === 503 && audio.src === source && audio.error) {
        cancelResume();
        stopPlaybackOnGiveUp('置顶节目等待本地音频，请在订阅管理中查看下载进度');
      }
    }).catch(() => {});
  }
  const why = '音频加载失败（code ' + (audio.error ? audio.error.code : '?') + '）';
  if (document.hidden && backgroundResumeAt != null) {
    clearPlayWatchdog();
    return;
  }
  // 后台的 setTimeout 会被冻住，等退避重试等于永远不会重试。
  // 在 error 事件里当场重建一次音源，还有机会接住网络抖动；重试次数照常受限。
  if (document.hidden && stallRetry < STALL_RETRY_MAX) {
    stallRetry++;
    stallAt = Date.now();
    const at = safeResumePos(0);
    stallFrom = at;
    reloadAt(at, false);
    return;
  }
  // 加载失败同样不跳集，交给重试
  scheduleResume(why);
});

function updateTimes(posOverride) {
  // 用 displayDuration()：媒体时长被截断/读不出来时退回 feed 声明的时长，
  // 免得时间轴显示成 "0:12 / 0:12" 这种假的总长。
  // 位置用 currentPosition()：PWA 被回收后重开、播放器只是摆回来时，
  // 元素还没有 src，不能显示成 0:00。
  const pos = posOverride != null ? posOverride : currentPosition();
  $('plTime').textContent = fmtDur(pos) + ' / ' + fmtDur(displayDuration());
}

function updateSeekBar() {
  paintSeek(currentPosition(), displayDuration());
}

// 值没变就不碰 DOM：长音频里 1000 级刻度每帧只走一小格，没必要重绘轨道
function paintSeek(pos, d) {
  const seek = $('plSeek');
  const v = d > 0 ? Math.round((pos / d) * seek.max) : 0;
  if (seek.value !== v) seek.value = v;
}

// 播放时按屏幕刷新率推进进度条，暂停或切集时由 timeupdate / seeked 兜底。
function tickSeek() {
  seekRaf = 0;
  if (audio.paused || mediaPausedAtZeroRate || audio.ended || !current) return;
  updateSeekBar();
  seekRaf = requestAnimationFrame(tickSeek);
}
function startSeekTicker() {
  if (!seekRaf) seekRaf = requestAnimationFrame(tickSeek);
}
function stopSeekTicker() {
  if (!seekRaf) return;
  cancelAnimationFrame(seekRaf);
  seekRaf = 0;
}

function updateMediaSession(it, force) {
  if (nativePlayback) return;
  if (!('mediaSession' in navigator) || typeof MediaMetadata === 'undefined') return;
  const curMeta = navigator.mediaSession.metadata;
  if (!force && curMeta && curMeta.title === it.e.t && curMeta.artist === it.f.title) return;
  const art = [];
  // 用缩略图：MediaMetadata 的图走 CORS 拉取，同源的缩略图一定能过，
  // 而且不用为了锁屏去拉一张上百 KB 的原图
  const img = thumbUrl(it.e.i) || COVER_FALLBACK;
  if (img) art.push({ src: img, sizes: '200x200' });
  navigator.mediaSession.metadata = new MediaMetadata({
    title: it.e.t, artist: it.f.title, album: '播客', artwork: art,
  });
}

// 锁屏/控制中心的按钮。启动时先注册一次，之后每次 playing 再注册一遍：
// iOS 只认媒体进入 Now Playing 之后注册的 handler，只在启动时注册等于没注册。
// 重复 setActionHandler 是幂等的，代价可以忽略。
function setupMediaSession() {
  if (nativePlayback) return;
  if (!('mediaSession' in navigator)) return;
  const on = (action, fn) => {
    // 不支持的 action 会抛 NotSupportedError，别让一个失败拖垮后面的注册
    try { navigator.mediaSession.setActionHandler(action, fn); } catch (_) {}
  };
  on('play', () => {
    diagEvent('ms-play');
    if (!current || (backgroundResumeAt != null && playWatchdog)) return;
    if (document.hidden) {
      backgroundResumeAt = safeResumePos(0);
    }
    requestPlay();
  });
  on('pause', () => {
    diagEvent('ms-pause');
    // 后台暂停改走 0 倍速冻结：元素保持 playing，媒体会话和锁屏卡片都还在。
    // 真正 pause() 之后，iOS 18.7 的后台 play() 会 resolve、进度也走，
    // 但解码器不再出声；恢复速率这条路已经过真机数字录音验证。
    if (!current || audio.paused || !document.hidden) { userPause(); return; }
    try {
      audio.playbackRate = 0;
      if (audio.playbackRate !== 0) { userPause(); return; }
    } catch (_) {
      userPause();
      return;
    }
    mediaPausedAtZeroRate = true;
    keepAliveStart();
    cancelPlaybackIntent(true);
    stopSeekTicker();
    updateSeekBar();
    updateTimes();
    touchProgress(current.id, { p: audio.currentTime, d: displayDuration() });
    saveProgress(true);
    setPlayIcon(false);
    syncPlaybackState();
    updatePositionState(true);
    setupMediaSession();
    diagEvent('zero-rate-pause');
  });
  on('seekbackward', (d) => { diagEvent('ms-back'); seekBy(-((d && d.seekOffset) || BACK_SEC)); });
  on('seekforward', (d) => { diagEvent('ms-fwd'); seekBy((d && d.seekOffset) || FWD_SEC); });
  // iOS 的锁屏进度条只认 seekto；没有它，拖动进度条完全没反应
  on('seekto', (d) => {
    if (d && isFinite(d.seekTime)) { diagEvent('ms-seek'); seekTo(d.seekTime); }
  });
}

// 播放器用 absolute 压在列表上（见 style.css 的 .player），列表底部要留出它的高度，
// 否则最后一条会被盖住。倍速编辑面板展开/收起会改高度，用 ResizeObserver 跟着量。
function syncPlayerInset() {
  const p = $('player');
  document.documentElement.style.setProperty('--player-h', (p.hidden ? 0 : p.offsetHeight) + 'px');
}
if (window.ResizeObserver) new ResizeObserver(syncPlayerInset).observe($('player'));

// 顶栏 + 工具栏合并成的 .bars 还是 fixed 浮层，列表顶部同样要让出它的高度。
// 这里只量顶栏自身的高度：状态栏安全区那截由 .list 用 env() 自己补（见 style.css），
// 因为 iOS 启动瞬间 env(safe-area-inset-top) 可能还没生效，跟着一起量会少一截，
// 第一行就会钻到顶栏底下。
function syncBarsInset() {
  const b = $('bars');
  const pad = b ? parseFloat(getComputedStyle(b).paddingTop) || 0 : 0;
  document.documentElement.style.setProperty('--top-h', (b ? b.offsetHeight - pad : 0) + 'px');
}
if (window.ResizeObserver) new ResizeObserver(syncBarsInset).observe($('bars'));
syncBarsInset();   // 首次量一遍，别等 ResizeObserver 的异步回调

// 播放器封面是常驻元素，换集会反复改 src，所以错误回退得一直挂着。
// feed 里给的封面地址可能根本不存在（本地 TTS 的 /tts/cover.jpg 就是），
// 加载失败就退回 PWA 图标，别让播放器左上角空一块。
const plImg = $('plImg');
installCoverFallback(plImg);

// 把播放器界面摆到某一集（音源由调用方负责）
function showPlayer(it) {
  $('player').hidden = false;
  syncPlayerInset();
  $('plTitle').textContent = it.e.t;
  $('plSub').textContent = it.f.title + '  ' + fmtDate(it.e.p);
  plImg.src = thumbUrl(it.e.i) || COVER_FALLBACK;
  updateTimes();
  updateSeekBar();
  updateMediaSession(it, true);
  render();
}

function play(it) {
  if (nativePlayback) { playNative(it); return; }
  const same = !!(current && current.id === it.id);
  // 点当前正在播的这一条不当作暂停：列表点两下很容易误触，
  // 暂停请用播放器上的按钮。已经在正常出声就别重复折腾元素。
  if (same) {
    if (isActuallyPlaying()) return;
    requestPlay();
    return;
  }

  userPaused = null;
  wantPlay = true;                         // 音频优先，刷新包别再来抢连接
  mediaPausedAtZeroRate = false;
  keepAliveStop();
  playDeniedHidden = false;
  holdFeedsForPlayback();                  // 正在下载的条目包当场撤掉
  armAudioSession();                       // 必须在用户手势里、动音源之前
  cancelResume();                          // 用户自己操作了，撤掉待执行的自动重试
  clearPlayWatchdog();                     // 上一次尝试的兜底定时器作废
  audio.loop = true;
  needReload = false;
  lastTime = 0;
  lastTimeAt = Date.now();
  manualSeekAt = 0;
  seekNearEnd = false;
  wrapping = false;
  // 这里设了 src 就标记一下：requestPlay() 在同一个手势里会直接 play()，
  // 不再重复走一遍"清空 src 再重设"的冷启动兜底。
  backgroundResumeAt = null;
  resetStallState();
  resetPreload();
  pendingSeek = savedPosition(it);
  audio.src = playbackURL(it);
  audio.load();
  sourceFresh = true;
  current = it;
  audio.playbackRate = settings.speed;
  writeLS(LS_CURRENT, { id: it.id });       // iOS 后台被回收后靠它把播放器摆回来

  showPlayer(it);
  requestPlay();
}

// 快速切集 / 暂停会把上一次 play() 的 promise 以 AbortError 打断，这是正常现象，
// 报了反而像出错。真正的失败（格式不支持、源 404）才提示。
function onPlayError(err, startedHidden) {
  if (err && err.name === 'AbortError') return;
  diagEvent('playerr', { name: (err && err.name) || String(err), hidden: document.hidden ? 1 : 0 });
  clearPlayWatchdog();
  // 后台被拒绝（NotAllowedError）时保留播放意图：回到前台还能自动接上。
  // 这里若清掉 wantPlay，回前台 resumeIfNeeded() 会直接早退，就永远续不上了。
  if (err && err.name === 'NotAllowedError' && startedHidden && document.hidden) {
    backgroundResumeAt = null;
    playDeniedHidden = true;
    if (audio.paused) { setPlayIcon(false); syncPlaybackState(); }
    return;
  }
  if (audio.error) {
    if (document.hidden && backgroundResumeAt != null) return;
    if (!stallTimer) scheduleResume('音频加载失败（code ' + audio.error.code + '）');
    return;
  }
  backgroundResumeAt = null;
  // 没真正开始播，就把意图清掉，否则按钮会卡在"暂停"、下一次点击又被当成暂停
  wantPlay = false;
  if (audio.paused) { setPlayIcon(false); syncPlaybackState(); }
  cancelResume();
  if (err && err.name === 'NotAllowedError') {
    setStatus('点播放继续');
    return;
  }
  setStatus('播放失败：' + ((err && err.message) || err));
}

// 列表顺序的排序键：[置顶名次, 时间]。字典序越小越靠前，和 visibleEpisodes()
// 的排序保持一致；置顶的条目按置顶先后排在前面。
function listOrderKey(id, p) {
  return [pinRanks.get(id) ?? Infinity, (p || 0) * (settings.sortDesc ? -1 : 1)];
}
function keyBefore(a, b) {
  return a[0] !== b[0] ? a[0] < b[0] : a[1] < b[1];
}

// 播完自动接当前列表里的下一条：严格按照列表的显示顺序（置顶优先，其余按时间），
// 这样播完置顶 1 会接着播置顶 2。筛了单个源就是同节目接续。
function* upcomingEpisodes() {
  if (!current) return;
  // 用排序键而不是数组下标定位：当前这条因为完播被隐藏了也照样能算出下一条
  const curKey = listOrderKey(current.id, current.e.p);
  let passedCurrent = false;
  for (const f of feeds) {
    if (settings.feed && settings.feed !== f.id) continue;
    for (const e of f.episodes) {
      const id = epId(f.id, e);
      if (id === current.id) { passedCurrent = true; continue; }
      if (isFinished(progress[id])) continue;
      const key = listOrderKey(id, e.p);
      // 同时发布或都没有日期的单集，沿用列表稳定排序保留的源内遍历顺序。
      if (keyBefore(curKey, key) || (passedCurrent && !keyBefore(key, curKey))) yield { key, id, e, f };
    }
  }
}

function nextEpisode() {
  let best = null;
  for (const episode of upcomingEpisodes()) {
    if (!best || keyBefore(episode.key, best.key)) best = episode;
  }
  return best;
}

// WKWebView 负责界面和既有同步协议，锁屏命令、连播和断点落盘由 iOS 执行。
let nativeState = null;
let nativeTrackID = null;
let nativeSequence = 0;
let nativeRevision = 0;
let nativeQueueJSON = '';
let nativeReady = null;

function nativeCommand(action, fields) {
  nativePlayback.postMessage({ ...fields, action, sequence: ++nativeSequence });
}

const volumeInput = $('plVolume');
const volumeControl = $('plVolumeControl');
const volumeButton = $('plVolumeButton');
const volumePanel = $('plVolumePanel');
const mixButton = $('mixBtn');

function showPodcastVolume(percent) {
  const label = `${percent}%`;
  volumeInput.value = percent;
  volumeInput.setAttribute('aria-valuetext', label);
  volumeInput.style.setProperty('--pct', `${percent / Number(volumeInput.max) * 100}%`);
  $('plVolumeValue').textContent = label;
}

function setVolumePanelOpen(open) {
  volumePanel.hidden = !open;
  volumeButton.setAttribute('aria-expanded', String(open));
}

if (nativePlayback) {
  const filter = $('filterBtn');
  filter.title = '设置';
  filter.setAttribute('aria-label', '设置');
  volumeControl.parentElement.prepend($('plSpeed').parentElement);
  mixButton.addEventListener('click', () => {
    const enabled = mixButton.getAttribute('aria-checked') !== 'true';
    mixButton.setAttribute('aria-checked', String(enabled));
    nativeCommand('mixing', { mixesWithMusic: enabled });
  });
  volumeButton.addEventListener('click', () => setVolumePanelOpen(volumePanel.hidden));
  volumeInput.addEventListener('input', () => {
    const percent = volumeInput.valueAsNumber;
    showPodcastVolume(percent);
    nativeCommand('volume', { volume: percent / 100 });
  });
  document.addEventListener('click', (ev) => {
    if (!volumePanel.hidden && !volumeControl.contains(ev.target)) setVolumePanelOpen(false);
  });
  volumeControl.addEventListener('keydown', (ev) => {
    if (ev.key !== 'Escape' || volumePanel.hidden) return;
    setVolumePanelOpen(false);
    volumeButton.focus();
  });
}

function nativeEpisode(it) {
  return {
    id: it.id, url: playbackURL(it), title: it.e.t, artist: it.f.title,
    artwork: thumbUrl(it.e.i) || COVER_FALLBACK, duration: Number(it.e.d) || 0,
    published: Number(it.e.p) || 0, position: savedPosition(it),
  };
}

function playNative(it) {
  const same = current?.id === it.id;
  if (same && wantPlay) return;
  const resumeLoaded = same && nativeTrackID === it.id
    && nativeState?.episode?.url === playbackURL(it);
  const position = same ? currentPosition() : savedPosition(it);
  current = it;
  pendingSeek = position;
  wantPlay = true;
  writeLS(LS_CURRENT, { id: it.id });
  holdFeedsForPlayback();
  if (resumeLoaded) nativeCommand('play');
  else {
    nativeTrackID = it.id;
    nativeCommand('load', { episode: { ...nativeEpisode(it), position }, speed: settings.speed });
  }
  setPlayIcon(true);
  showPlayer(it);
}

function syncNativeQueue() {
  if (!current || !feeds.length) return;
  const upcoming = Array.from(upcomingEpisodes()).filter((it) => it.e.u);
  upcoming.sort((a, b) => keyBefore(a.key, b.key) ? -1 : keyBefore(b.key, a.key) ? 1 : 0);
  const episodes = upcoming.map(nativeEpisode);
  const queueJSON = JSON.stringify([current.id, episodes]);
  if (queueJSON === nativeQueueJSON) return;
  nativeQueueJSON = queueJSON;
  nativePlayback.postMessage({ action: 'queue', id: current.id, episodes });
}

if (nativePlayback) window.receivePodcastPlayback = (state) => {
  let finished = false;
  for (const entry of state.progress) {
    if (entry.revision <= nativeRevision) continue;
    touchProgress(entry.id, { p: entry.position, d: entry.duration });
    if (entry.finished && progress[entry.id].f !== 1) {
      setFinished(entry.id, true);
      finished = true;
    }
    nativeRevision = entry.revision;
  }
  if (state.progress.length) {
    // 本地保存成功后才允许原生播放器移除这批断点。
    mergeOtherTabs();
    if (writeLS(LS_PROGRESS, progress) && writeLS(LS_LAMPORT, lamport)) {
      nativePlayback.postMessage({ action: 'ack', revision: nativeRevision });
      schedulePush(PUSH_EVERY);
    }
  }
  if (nativeReady) { nativeReady(); nativeReady = null; }
  if (state.sequence < nativeSequence) return;
  mixButton.setAttribute('aria-checked', String(state.mixesWithMusic));
  $('playbackSettings').hidden = false;
  const volume = Math.round(state.volume * 100);
  if (volumeControl.hidden || volumeInput.valueAsNumber !== volume) showPodcastVolume(volume);
  if (volumeControl.hidden) {
    volumeControl.hidden = false;
    syncPlayerInset();
  }
  const previous = nativeState;
  nativeState = state;
  nativeTrackID = state.id || null;
  wantPlay = state.playing;
  if (!state.id) return;
  pendingSeek = null;
  setPlayIcon(wantPlay);
  if (current?.id !== state.id) {
    const track = state.episode;
    current = {
      id: state.id,
      e: { t: track.title, u: track.url, i: '', d: track.duration, p: track.published },
      f: { title: track.artist },
    };
    writeLS(LS_CURRENT, { id: state.id });
    showPlayer(current);
    plImg.src = track.artwork || COVER_FALLBACK;
  } else {
    updateTimes();
    updateSeekBar();
    if (finished) render();
    else {
      const bar = bars.get(current.id);
      if (bar && state.duration > 0) {
        bar.style.width = (Math.min(1, state.position / state.duration) * 100).toFixed(1) + '%';
      }
    }
  }
  if (state.buffering || previous?.buffering) {
    $('plSub').textContent = state.buffering ? '正在缓冲音频…' : current.f.title + '  ' + fmtDate(current.e.p);
  }
  if (state.error && state.error !== previous?.error) setStatus(state.error);
  if (state.ended && !previous?.ended) setStatus('列表里没有可接着播的单集了');
  if (previous?.playing && !state.playing && state.progress.length) schedulePush(1500);
};

// 只改播放速率和界面（同步合并回来时用，不刷新 settingsAt）
function applySpeed(v) {
  settings.speed = v;
  // 0 倍速冻结期间只记设置，别把速率改回非零——那会在后台偷偷恢复出声。
  if (nativePlayback) nativePlayback.postMessage({ action: 'speed', speed: v });
  else if (!mediaPausedAtZeroRate) audio.playbackRate = v;
  $('plSpeed').textContent = v + '×';
  for (const b of $('speedMenu').children) {
    if (b.dataset.v == null) continue;       // 「编辑…」没有倍速值
    const on = Number(b.dataset.v) === v;
    b.classList.toggle('on', on);
    b.setAttribute('aria-checked', String(on));
  }
}

// 倍速属于同步设置：改一次就记一个逻辑版本，别的设备按"动作先后"跟进，
// 不看墙上时钟（设备时钟差得多也不会误判谁更新）
function bumpSettings() {
  settingsAt = Date.now();
  settingsV = nextVersion();
  saveSettings(true);
  writeLS(LS_LAMPORT, lamport);
}

function setSpeed(v) {
  mergeOtherTabs();
  applySpeed(v);
  bumpSettings();
  schedulePush(1200);
}

// 预设表改版：老数据（包括历史上手改过的列表）一次性换成新默认表，
// 并记一次设置变更让别的设备也跟随；之后再编辑就尊重用户自己的列表。
function applySpeedPresetRev() {
  if ((Number(settings.speedsRev) || 1) >= SPEEDS_REV) return;
  settings.speedsRev = SPEEDS_REV;
  settings.speeds = DEFAULT_SPEEDS.slice();
  if (settings.speeds.indexOf(settings.speed) < 0) settings.speed = DEFAULT_SPEED;
  bumpSettings();
  applySpeed(settings.speed);
  renderSpeedMenu();
  schedulePush(1500);
}

// 点倍速数字弹出的预设菜单（在按钮上方），末尾一项进入预设编辑
function renderSpeedMenu() {
  const menu = $('speedMenu');
  menu.innerHTML = '';
  for (const v of settings.speeds) {
    const b = document.createElement('button');
    b.type = 'button';
    b.className = 'menu-item';
    b.dataset.v = String(v);
    b.setAttribute('role', 'menuitemradio');
    b.textContent = v + '×';
    const on = v === settings.speed;
    b.classList.toggle('on', on);
    b.setAttribute('aria-checked', String(on));
    b.addEventListener('click', () => {
      setSpeed(v);
      closeSpeedMenu();
    });
    menu.appendChild(b);
  }
  const add = document.createElement('button');
  add.type = 'button';
  add.className = 'menu-item speed-add';
  add.setAttribute('role', 'menuitem');
  add.textContent = '编辑…';
  add.addEventListener('click', () => {
    closeSpeedMenu();
    openSpeedEdit();
  });
  menu.appendChild(add);
}

function closeSpeedMenu() {
  const menu = $('speedMenu');
  if (menu.hidden) return;
  menu.hidden = true;
  $('plSpeed').setAttribute('aria-expanded', 'false');
}

function toggleSpeedMenu() {
  const menu = $('speedMenu');
  if (!menu.hidden) { closeSpeedMenu(); return; }
  closeFilterMenu();
  closeFeedMenu();                 // 三个浮层别同时开着
  menu.hidden = false;
  $('plSpeed').setAttribute('aria-expanded', 'true');
}

function closeFilterMenu() {
  const menu = $('filterMenu');
  if (menu.hidden) return;
  menu.hidden = true;
  $('filterBtn').setAttribute('aria-expanded', 'false');
}

function toggleFilterMenu() {
  const menu = $('filterMenu');
  if (!menu.hidden) { closeFilterMenu(); return; }
  closeSpeedMenu();
  closeFeedMenu();
  menu.hidden = false;
  $('filterBtn').setAttribute('aria-expanded', 'true');
}

// 订阅源下拉：菜单内容由 syncFeedSelect() 按 feeds 生成
function closeFeedMenu() {
  const menu = $('feedMenu');
  if (menu.hidden) return;
  menu.hidden = true;
  $('feedBtn').setAttribute('aria-expanded', 'false');
}

function toggleFeedMenu() {
  const menu = $('feedMenu');
  if (!menu.hidden) { closeFeedMenu(); return; }
  closeFilterMenu();
  closeSpeedMenu();
  menu.hidden = false;
  $('feedBtn').setAttribute('aria-expanded', 'true');
  // 订阅多到要滚时，把当前选中项带到可见处
  const on = menu.querySelector('.menu-item.on');
  if (on && on.scrollIntoView) on.scrollIntoView({ block: 'nearest' });
}

function openSpeedEdit() {
  $('speedInput').value = settings.speeds.join(', ');
  $('speedErr').textContent = '';
  $('speedEdit').hidden = false;
  syncPlayerInset();
  $('speedInput').focus();
}
function closeSpeedEdit() {
  $('speedEdit').hidden = true;
  syncPlayerInset();
}

function parseSpeeds(text) {
  const parts = String(text).split(/[,，、;；\s]+/).filter(Boolean);
  const out = [];
  for (const p of parts) {
    const v = Number(p.replace(/[x×]/gi, ''));
    if (!isFinite(v) || v < 0.5 || v > 4) return { err: '「' + p + '」不在 0.5–4 范围内' };
    if (out.indexOf(v) < 0) out.push(v);
  }
  if (!out.length) return { err: '至少填一个倍速' };
  if (out.length > 12) return { err: '最多 12 个' };
  out.sort((a, b) => a - b);
  return { speeds: out };
}

function saveSpeedEdit() {
  mergeOtherTabs();
  const r = parseSpeeds($('speedInput').value);
  if (r.err) { $('speedErr').textContent = r.err; return; }
  settings.speeds = r.speeds;
  settings.speed = r.speeds.indexOf(settings.speed) >= 0 ? settings.speed : r.speeds[0];
  bumpSettings();
  applySpeed(settings.speed);
  renderSpeedMenu();
  closeSpeedEdit();
  schedulePush(1200);
}

/* ================= 主题（跟随系统 / 浅色 / 深色） ================= */
const mqLight = window.matchMedia('(prefers-color-scheme: light)');
const THEME_LABEL = { auto: '跟随系统', light: '浅色', dark: '深色' };

function applyTheme() {
  const t = settings.theme === 'auto' ? (mqLight.matches ? 'light' : 'dark') : settings.theme;
  document.documentElement.dataset.theme = t;
  $('themeIco').className = 'ico ico-' + settings.theme;
  const btn = $('theme');
  btn.title = '主题：' + THEME_LABEL[settings.theme] + '（点击切换）';
  btn.setAttribute('aria-label', btn.title);
  // 浏览器/系统状态栏颜色跟着走：用顶栏的 --panel 色（不是页面底色），
  // iOS 15+ / 安卓都靠 theme-color 给状态栏上色
  const meta = document.querySelector('meta[name=theme-color]');
  if (meta) meta.setAttribute('content', t === 'light' ? '#ffffff' : '#171a21');
}

/* ================= 交互绑定 ================= */
$('refresh').addEventListener('click', () => refresh(true));

// 在当前页面覆盖管理面板，保持音频元素、播放进度和列表滚动位置。
$('manage')?.addEventListener('click', async () => {
  closeFilterMenu();
  const trigger = $('manage');
  trigger.disabled = true;
  const panel = document.createElement('dialog');
  panel.id = 'management';
  panel.setAttribute('aria-label', '订阅管理');
  try {
    const { mount } = await import('./manage.js');
    const host = document.createElement('div');
    panel.append(host);
    document.body.append(panel);
    panel.showModal();
    const dispose = mount(host, () => panel.close(), settings.feed);
    panel.addEventListener('close', async () => {
      const changed = dispose();
      panel.remove();
      trigger.disabled = false;
      $('filterBtn').focus({ preventScroll: true });
      if (await changed) refreshManagedFeeds();
    }, { once: true });
  } catch (err) {
    panel.remove();
    trigger.disabled = false;
    $('filterBtn').focus({ preventScroll: true });
    setStatus('无法打开订阅管理，请检查网络后重试');
  }
});
const pinToggle = $('pinToggle');
if (pinToggle) pinToggle.addEventListener('click', () => {
  settings.pinnedCollapsed = !settings.pinnedCollapsed;
  saveSettings();
  render();
});

$('plPlay').addEventListener('click', () => {
  if (nativePlayback) {
    if (wantPlay) userPause();
    else requestPlay();
    return;
  }
  // 用"是否真的在响"而不是 wantPlay：iOS 上元素可能 play() 过却静音停住，
  // 这时点按钮应该重新拉起来，而不是再执行一次暂停。
  if (wantPlay && (playWatchdog || isActuallyPlaying())) userPause();
  else requestPlay();
});
$('plBack').addEventListener('click', () => seekBy(-BACK_SEC));
$('plFwd').addEventListener('click', () => seekBy(FWD_SEC));
$('plClose').addEventListener('click', () => {
  if (nativePlayback) {
    setVolumePanelOpen(false);
    nativeCommand('clear');
    nativeTrackID = null;
    closeSpeedMenu();
    closeSpeedEdit();
    current = null;
    pendingSeek = null;
    wantPlay = false;
    nativeQueueJSON = '';
    writeLS(LS_CURRENT, null);
    $('player').hidden = true;
    syncPlayerInset();
    render();
    return;
  }
  backgroundResumeAt = null;
  mediaPausedAtZeroRate = false;
  keepAliveStop();
  wantPlay = false;
  playCall++;
  playDeniedHidden = false;
  clearPlayWatchdog();
  cancelResume();
  resetPreload();
  closeSpeedMenu();
  closeSpeedEdit();
  saveProgress(true);
  audio.pause();
  userPaused = null;
  pendingSeek = null;
  playedThisPage = false;          // 下次再播还是按冷启动处理
  sourceFresh = false;
  try { audio.removeAttribute('src'); audio.load(); } catch (_) {}
  writeLS(LS_CURRENT, null);       // 主动关掉播放器：下次启动不用再摆回来
  current = null;
  syncPlaybackState();
  try { if ('mediaSession' in navigator) navigator.mediaSession.metadata = null; } catch (_) {}
  $('player').hidden = true;
  syncPlayerInset();
  render();
});

// 点播放器顶部（封面/标题）回到列表里正在播的那一集；关闭按钮有自己的行为
document.querySelector('.pl-top').addEventListener('click', (ev) => {
  if (ev.target.closest('button')) return;
  jumpToPlaying();
});

// 点速度数字弹出预设菜单；点页面别处收起
$('plSpeed').addEventListener('click', toggleSpeedMenu);
document.addEventListener('click', (ev) => {
  if (!ev.target.closest('.speed-wrap')) closeSpeedMenu();
  if (!ev.target.closest('.filter-wrap')) closeFilterMenu();
  if (!ev.target.closest('.feed-wrap')) closeFeedMenu();
});

$('theme').addEventListener('click', () => {
  settings.theme = THEMES[(THEMES.indexOf(settings.theme) + 1) % THEMES.length];
  saveSettings();          // 主题是各设备自己的偏好，不进同步
  applyTheme();
});
mqLight.addEventListener('change', () => { if (settings.theme === 'auto') applyTheme(); });

$('speedSave').addEventListener('click', saveSpeedEdit);
$('speedCancel').addEventListener('click', closeSpeedEdit);
$('speedInput').addEventListener('keydown', (ev) => {
  if (ev.key === 'Enter') { ev.preventDefault(); saveSpeedEdit(); }
  else if (ev.key === 'Escape') { ev.preventDefault(); closeSpeedEdit(); }
});

$('feedBtn').addEventListener('click', toggleFeedMenu);

$('filterBtn').addEventListener('click', toggleFilterMenu);

$('sortBtn').addEventListener('click', () => {
  settings.sortDesc = !settings.sortDesc;
  saveSettings();
  syncToolbar();
  render();
});

$('hideBtn').addEventListener('click', () => {
  settings.hideFinished = !settings.hideFinished;
  saveSettings();
  syncToolbar();
  render();
});

$('doneBtn').addEventListener('click', () => {
  settings.doneView = !settings.doneView;
  saveSettings();
  syncToolbar();
  render();
});

// 切后台/关页面：落盘 + 推一次云端；回到前台先补一下播放（系统可能在后台
// 掐掉或中断过），再顺手拉一次别的设备的新数据。
function handleForeground(awayMs, fromPersisted, returnedFromHide) {
  const now = Date.now();
  if (!fromPersisted && !returnedFromHide && awayMs === 0 && now - lastForegroundAt < 400) return;
  lastForegroundAt = now;
  mergeOtherTabs();
  onForeground(awayMs);
  recoverFeeds();
  if (returnedFromHide || fromPersisted || awayMs > 0) {
    schedulePush(1500);   // 把后台期间记下的诊断事件一起带上去
    if (Date.now() - lastPull > PULL_EVERY) syncPull();
  }
}

document.addEventListener('visibilitychange', () => {
  if (document.hidden) {
    // 避免切到后台时计时器冻结，把仍在使用的音频会话留在 ambient。
    if (!nativePlayback && rearmPending) armAudioSession();
    diagEvent('hide');
    hiddenAt = Date.now();
    wasHidden = true;
    saveProgress(true);
    updatePositionState(true);
  } else {
    const away = hiddenAt ? Date.now() - hiddenAt : 0;
    const fromHide = wasHidden || hiddenAt > 0;
    hiddenAt = 0;
    wasHidden = false;
    diagEvent('show', { away: Math.round(away / 1000) });
    handleForeground(away, false, fromHide);
  }
});
// iOS 的 PWA 从后台回来不一定触发 visibilitychange（页面可能整个被还原/进 bfcache），
// 这两条一起兜住。系统也可能在后台丢掉 MediaSession 的 handler，一并补注册。
function onForeground(awayMs) {
  if (nativePlayback) { syncBarsInset(); return; }
  diagEvent('foreground', { away: Math.round((awayMs || 0) / 1000) });
  playDeniedHidden = false;
  if (current) {
    updateMediaSession(current, !isMediaAlive() || audio.paused);
    syncPlaybackState();
    updatePositionState(true);
  } else {
    syncPlaybackState();
  }
  setupMediaSession();
  // 保持仍在播放的系统会话。只有恢复尝试卡死时才重置音频类别。
  resumeIfNeeded(awayMs);
  // 从后台回来时状态栏安全区可能变过（通话、热点），顺手重量一下
  syncBarsInset();
}
window.addEventListener('pageshow', (ev) => {
  diagEvent('pageshow', { persisted: ev.persisted ? 1 : 0 });
  // 初次加载的 pageshow（persisted=false 且没进过后台）不需要走回前台恢复
  if (!ev.persisted && !wasHidden && !hiddenAt) return;
  const away = hiddenAt ? Date.now() - hiddenAt : 0;
  const fromHide = wasHidden || hiddenAt > 0;
  hiddenAt = 0;
  wasHidden = false;
  handleForeground(away, !!ev.persisted, fromHide);
});
window.addEventListener('focus', () => {
  if (document.hidden) return;
  diagEvent('focus');
  const away = hiddenAt ? Date.now() - hiddenAt : 0;
  const fromHide = wasHidden || hiddenAt > 0;
  hiddenAt = 0;
  wasHidden = false;
  handleForeground(away, false, fromHide);
});
window.addEventListener('storage', (ev) => {
  if (ev.key === LS_LAMPORT) bumpLamport(Number(ev.newValue));
  if (ev.key === LS_PROGRESS && current) mergeOtherTabs();
});
window.addEventListener('pagehide', () => {
  diagEvent('pagehide');
  if (!hiddenAt) hiddenAt = Date.now();
  wasHidden = true;
  saveProgress(true);
});
window.addEventListener('online', () => {
  if (syncPending) schedulePush(1500);
  if (syncErrors.has('pull') || Date.now() - lastPull > PULL_EVERY) syncPull();
  recoverFeeds();
  if (nativePlayback) return;
  if (!current || !wantPlay) return;
  if (!audio.error && !needReload && !stallTimer && (!audio.paused && isMediaAlive())) return;
  diagEvent('online-recover', { hidden: document.hidden ? 1 : 0 });
  cancelResume();
  resetStallState();
  if (document.hidden) {
    reloadAt(safeResumePos(0), false);
  } else {
    resumeIfNeeded(0);
  }
});

setupMediaSession();

// iOS 不认 viewport 里的 user-scalable=no / maximum-scale=1，双指缩放只能自己拦。
// 本页面没有需要缩放的内容，直接掐掉 WebKit 的 gesture 事件。
document.addEventListener('gesturestart', (e) => e.preventDefault());
document.addEventListener('gesturechange', (e) => e.preventDefault());

function syncToolbar() {
  const sortValue = $('sortValue') || $('sortBtn');
  sortValue.textContent = settings.sortDesc ? '最新在前' : '最早在前';
  $('hideBtn').setAttribute('aria-checked', String(settings.hideFinished));
  $('doneBtn').setAttribute('aria-checked', String(!!settings.doneView));
  // 完播视图自带固定排序、也只看完播过的，那两个开关在这个视图里没意义，先收起来
  $('sortBtn').hidden = !!settings.doneView;
  $('hideBtn').hidden = !!settings.doneView;
  // 有非默认状态时给「筛选」加个高亮，收起后也能看出列表被筛过
  const custom = !!settings.doneView || !settings.sortDesc || !settings.hideFinished;
  $('filterBtn').classList.toggle('on', custom);
}

function syncFeedSelect() {
  if (settings.feed && !feeds.some((f) => f.id === settings.feed)) settings.feed = '';
  const menu = $('feedMenu');
  menu.innerHTML = '';

  const addItem = (id, title) => {
    const b = document.createElement('button');
    b.type = 'button';
    b.className = 'menu-item';
    b.dataset.feed = id;
    b.setAttribute('role', 'menuitemradio');
    const on = id === settings.feed;
    b.classList.toggle('on', on);
    b.setAttribute('aria-checked', String(on));
    b.textContent = title;
    b.addEventListener('click', () => {
      settings.feed = id;
      saveSettings();
      closeFeedMenu();
      syncFeedSelect();      // 刷新按钮上的当前项和菜单里的选中态
      render();
    });
    menu.appendChild(b);
  };

  addItem('', '全部订阅');
  for (const f of feeds) addItem(f.id, f.title);

  // 按钮上显示当前订阅源，名字长了靠 .feed-label 省略
  const cur = feeds.find((f) => f.id === settings.feed);
  const label = cur ? cur.title : '全部订阅';
  $('feedLabel').textContent = label;
  $('feedBtn').setAttribute('aria-label', '选择订阅源，当前：' + label);
}

// iOS 后台常把整个 PWA 回收掉，重开时内存里的 current 已经没了。
// 按上次记住的单集把播放器摆回来（不自动播放，位置从进度里带出），
// 用户点一下就能接着听。
function restorePlayer() {
  // 离线重开后可能等到联网才拿到这集。
  const saved = current || readLS(LS_CURRENT, null);
  if (typeof saved?.id !== 'string') return false;
  let hit = null;
  for (const f of feeds) {
    if (!saved.id.startsWith(f.id + '/')) continue;
    for (const e of f.episodes) {
      if (epId(f.id, e) === saved.id) { hit = { id: saved.id, e: e, f: f }; break; }
    }
    if (hit) break;
  }
  if (!hit) return false;
  if (current && (wantPlay || nativeTrackID === current.id || audio.getAttribute('src') || audio.readyState >= 1)) {
    // 同一 GUID 的签名地址和时长可能变化。保留正在使用的音源和断点，重试时取新地址。
    current = hit;
    return false;
  }
  if (!current) {
    manualSeekAt = 0;
    pendingSeek = savedPosition(hit) || null;
  }
  current = hit;
  // 这里不要设置 src / load()。iOS 26 的 PWA 重开后，先给 <audio> 装源、
  // 之后再 play() 会卡成"play() resolve 但完全没声音"（WebKit bug 295518）；
  // 音源留到用户点播放、在同一个手势里再设（见 requestPlay / play）。
  // 界面上的进度用 pendingSeek 显示，不需要元数据也能摆对。
  wantPlay = false;
  playedThisPage = false;
  sourceFresh = false;
  showPlayer(hit);
  setupMediaSession();
  return true;
}

/* ================= 启动 ================= */
async function boot() {
  // 后台安装外壳，不必等一次最长 45 秒的订阅刷新完成。
  if (!nativePlayback && 'serviceWorker' in navigator) {
    navigator.serviceWorker.register('sw.js').catch(() => {});
  }
  applySpeedPresetRev();   // 预设表改版要赶在第一次渲染/同步之前
  applyTheme();
  renderSpeedMenu();
  applySpeed(settings.speed);
  syncToolbar();

  // 先用缓存渲染，秒开；再去后台对账
  await restoreCachedFeeds();

  // 缓存列表滚动不依赖同步和刷新完成。
  new IntersectionObserver((entries) => {
    if (entries.some((e) => e.isIntersecting)) renderMore();
  }, { root: $('list'), rootMargin: '600px' }).observe(sentinel);

  if (nativePlayback) {
    await Promise.race([new Promise((resolve) => {
      nativeReady = resolve;
      nativePlayback.postMessage({ action: 'ready' });
    }), delay(SYNC_BOOT_WAIT_MS)]);
  }

  // 同步优先，但启动只等一小会儿：拿到最新进度就够，慢的部分转到后台。
  await Promise.race([syncPull(), delay(SYNC_BOOT_WAIT_MS)]);
  if (syncPending) schedulePush(1500);
  await refresh(false);
  if (!feeds.length) syncFeedSelect();

  // 本机已有置顶（包括刚迁移出来的旧数据）就回写一次设备文件，
  // 别的设备下次同步才能拿到；置顶记录不多，一次 PUT 很便宜。
  if (Object.keys(pins).length) schedulePush(2500);
}

boot();
