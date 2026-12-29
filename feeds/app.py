#!/usr/bin/env python3
"""服务端把 40+ 个 RSS 解析成一份精简的条目包，客户端刷新时一次拿完。

为什么要这个服务（而不是继续让前端逐个拉 XML）：
  1. 现在 42 个 podsync 源加本地 TTS，原始 XML 一共 10.6 MiB、2200 多集，
     手机上走 Tailscale 经常要十几秒；条目只保留客户端真正用到的字段
     （g/t/p/u/d/i），gzip 后约 220 KiB，小了将近 10 倍。
  2. 43 个请求变成 1 个，省掉几十次往返；网络差时往返本身就占大头。
  3. 回源时用单源 ETag 跳过未变的 XML。即使 XML 变了，也未必有新单集。
     这里按真正下发的字段算 ETag，没变化时直接回 304。

只监听宿主回环 127.0.0.1:8102，由 podcast(nginx) 的 /api/feeds.json 反代进来。
所有 RSS 都经 nginx 取（/feeds/、/ext/、/tts/），这样外部源和 TTS 的地址
改写规则与原来前端看到的完全一致，不用在这里重复实现一遍。

接口：
  GET 或 HEAD /api/feeds.json[?refresh=1]
      200 application/json（客户端支持 gzip 时带 Content-Encoding: gzip）
          {"v":1,"feeds":[{"id","title","episodes":[{"g","t","p","u","d","i"}]}]}
      304  If-None-Match 与当前包一致
      503  还没有任何可用的包（第一次启动就连不上 nginx/podsync）
  GET 或 HEAD /healthz -> 200 纯文本
"""

from __future__ import annotations

import gzip
import hashlib
import io
import json
import logging
import os
import re
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# 监听地址、回源地址、缓存目录都可以用环境变量覆盖，默认值对应 docker-compose.yml。
LISTEN = os.environ.get('LISTEN', '127.0.0.1:8102')
ORIGIN = os.environ.get('ORIGIN', 'http://127.0.0.1:8100').rstrip('/')
CACHE_DIR = os.environ.get('CACHE_DIR', '/app/cache')
CACHE_FILE = os.path.join(CACHE_DIR, 'bundle.json')

TTL = float(os.environ.get('TTL', '300'))       # 包最多缓存这么久，过期再回源
FETCH_TIMEOUT = float(os.environ.get('FETCH_TIMEOUT', '8'))
FETCH_POOL = int(os.environ.get('FETCH_POOL', '8'))
# 单个 RSS 通常为 1 MiB 以内，并发抓取时也要限定异常响应占用的内存。
FETCH_MAX_BYTES = int(os.environ.get('FETCH_MAX_BYTES', 16 * 1024 * 1024))
# 单集时长可能进入播放进度，和网页端、iOS 同步记录使用同一数值上限。
MAX_SAFE_INTEGER = 2**53 - 1
UA = 'podcast-feeds/1.0'

LOG = logging.getLogger('feeds')


# ================= XML 小工具 =================

def _local(tag):
    """去掉 ElementTree 的 {namespace} 前缀，只看标签名。"""
    return tag.rpartition('}')[2]


def _child(elem, name):
    for c in elem:
        if _local(c.tag) == name:
            return c
    return None


def _child_text(elem, name):
    c = _child(elem, name)
    return (c.text or '').strip() if c is not None else ''


def _parse_dur(s):
    """纯数字按秒，冒号格式按 时:分:秒（沿用旧前端的解析规则）。"""
    if not s:
        return 0
    total = 0.0
    for part in s.split(':'):
        try:
            value = float(part)
        except ValueError:
            return 0
        total = total * 60 + value
        # float 接受 NaN、inf 和超大指数，不能让单条异常时长拖垮整个源或客户端。
        if value < 0 or not 0 <= total <= MAX_SAFE_INTEGER:
            return 0
    return round(total)


def _parse_date(s):
    """RSS 的 RFC 2822 为主，顺手兼容 Atom 的 ISO 8601；失败按 0 处理。"""
    if not s:
        return 0
    s = s.strip()
    try:
        dt = parsedate_to_datetime(s)
    except (TypeError, ValueError, OverflowError):
        try:
            dt = datetime.fromisoformat(s.replace('Z', '+00:00'))
        except ValueError:
            return 0
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    try:
        return int(dt.timestamp() * 1000)
    except (OverflowError, OSError, ValueError):
        return 0


# ================= 拉取与解析 =================

def http_get(path, etag=None):
    req = urllib.request.Request(ORIGIN + path, headers={'User-Agent': UA})
    if etag:
        req.add_header('If-None-Match', etag)
    deadline = time.monotonic() + 2 * FETCH_TIMEOUT
    try:
        with urllib.request.urlopen(req, timeout=FETCH_TIMEOUT) as resp:
            # 这里从不发 Range。204 或 206 的 TSV 也可能恰好是完整的若干行。
            if resp.status != 200 or 'Content-Range' in resp.headers:
                raise ValueError('未收到完整的订阅响应（HTTP %s）' % resp.status)
            length = resp.headers.get('Content-Length')
            if length is not None and not length.strip().isdecimal():
                raise ValueError('订阅响应长度无效')
            expected = int(length) if length is not None else None
            if expected is not None and expected > FETCH_MAX_BYTES:
                raise ValueError('订阅响应超过 %d 字节' % FETCH_MAX_BYTES)
            # 套接字只限制单次等待。分块检查总耗时，让缓慢但持续返回的源也能释放刷新队列。
            buf = io.BytesIO()
            while buf.tell() <= FETCH_MAX_BYTES:
                if time.monotonic() > deadline:
                    raise TimeoutError('订阅响应耗时过长')
                chunk = resp.read1(min(256 * 1024, FETCH_MAX_BYTES + 1 - buf.tell()))
                if not chunk:
                    break
                buf.write(chunk)
            data = buf.getvalue()
            if len(data) > FETCH_MAX_BYTES:
                raise ValueError('订阅响应超过 %d 字节' % FETCH_MAX_BYTES)
            # 连接提前关闭时可能只读到部分内容，包括一个看似合法的 TSV。
            if expected is not None and len(data) != expected:
                raise ValueError('订阅响应长度不完整')
            return data, resp.headers.get('ETag')
    except urllib.error.HTTPError as exc:
        with exc:
            if exc.code == 304 and etag:
                return None, etag
            raise


def _source_url(src):
    if src['kind'] == 'podsync':
        path = src['path']
        # OPML 里的 xmlUrl 一般指 podsync 根路径；万一以后改成同源 /feeds/ 前缀，
        # 别拼成 /feeds/feeds/...
        if not path.startswith('/'):
            path = '/' + path
        return path if path.startswith('/feeds/') else '/feeds' + path
    if src['kind'] == 'tts':
        return '/tts/feed.xml'
    return '/ext/' + src['id'] + '/rss'


class _IncompleteSources(list):
    """仅更新能确认的源，不能根据不完整的清单推断退订。"""

    def __init__(self, sources, kinds, unavailable):
        super().__init__(sources)
        self.kinds = kinds
        self.unavailable = unavailable


def discover_sources():
    """列出所有订阅源。podsync 的 OPML 拿不到就直接失败，保留上一次的包。"""
    sources = []
    seen = set()
    incomplete = set()

    try:
        root = ET.fromstring(http_get('/feeds/podsync.opml')[0])
    except Exception as exc:
        raise RuntimeError('读取 podsync.opml 失败: %s' % exc)
    for node in root.iter():
        if _local(node.tag) != 'outline':
            continue
        xml_url = (node.get('xmlUrl') or '').strip()
        if not xml_url:
            if node.get('type', '').strip().lower() == 'rss':
                incomplete.add('podsync')
            continue
        try:
            path = urllib.parse.urlsplit(xml_url).path
        except ValueError:
            incomplete.add('podsync')
            continue
        fid = path.rsplit('/', 1)[-1]
        if fid.lower().endswith('.xml'):
            fid = fid[:-4]
        if not fid:
            incomplete.add('podsync')
            continue
        if fid in seen:
            continue
        seen.add(fid)
        title = (node.get('title') or '').strip() or (node.get('text') or '').strip() or fid
        sources.append({'id': fid, 'title': title, 'kind': 'podsync', 'path': path})

    if not any(src['kind'] == 'podsync' for src in sources):
        # 空 OPML 通常说明 podsync 刚重启/还没准备好，别把整包订阅清空
        raise RuntimeError('podsync.opml 里没有订阅')

    # 本地 TTS：不在 podsync 的 OPML 里，固定补一条（和原前端一致）。
    if 'tts' not in seen:
        seen.add('tts')
        sources.append({'id': 'tts', 'title': '本地 TTS', 'kind': 'tts'})

    # 外部订阅补充列表：podsync 处理不了的源才在这里，路径由 nginx 的 /ext/ 反代。
    unavailable = False
    try:
        text = http_get('/external-feeds.tsv')[0].decode('utf-8-sig')
        for line in text.splitlines():
            if not line.strip() or line.lstrip().startswith('#'):
                continue
            cols = line.split('\t')
            fid = cols[0].strip()
            # 与 gen-external-feeds.sh 使用相同的三列格式及地址约束。
            if (not re.fullmatch(r'[a-z0-9_-]+', fid) or len(cols) < 3
                    or not re.fullmatch(r'https?://\S+', cols[2].strip())):
                incomplete.add('ext')
                continue
            if fid in seen:
                continue
            title = cols[1].strip()
            seen.add(fid)
            sources.append({'id': fid, 'title': title or fid, 'kind': 'ext'})
    except Exception as exc:
        # gen-external-feeds.sh 允许不配置这个文件（nginx 返回 404）。
        # 与有明确响应的空表不同，读取失败时不据此删除之前已知的外部源。
        if not (isinstance(exc, urllib.error.HTTPError) and exc.code == 404):
            unavailable = True
            LOG.warning('读取 external-feeds.tsv 失败: %s', exc)
        incomplete.add('ext')

    return _IncompleteSources(sources, incomplete, unavailable) if incomplete else sources


_PLAIN_HOST = re.compile(r'[^:@\s]+')


def _media_parts(url):
    """与客户端一致，只接受 HTTP(S) 和相对地址。无效地址不能抢占 GUID。"""
    if not url or not url.strip():
        return None
    try:
        parts = urllib.parse.urlsplit(url)
        if parts.scheme not in ('', 'http', 'https'):
            return None
        if (parts.scheme or url.startswith('//')) and not _PLAIN_HOST.fullmatch(parts.netloc):
            # 带端口或用户信息时再拆主机，urlsplit 仅在读取 port 时才校验端口。
            host = parts.hostname
            if not host or re.search(r'\s', host) or parts.port == 0:
                return None
        return parts
    except ValueError:
        return None


def _rewrite_url(url, fid, kind):
    """把 podsync 的绝对地址换成同源相对路径，播放时才能避开混合内容。

    enclosure 是写死的 http://100.97.117.78:8000/<id>/x.mp3，HTTPS 页面直接
    拿来播放会被浏览器拦掉；变成 feeds/<id>/x.mp3 后由 nginx 的 /feeds/ 反代。
    只认 /<id>/ 这个路径前缀，不依赖 podsync 具体监听在哪个 IP。
    """
    parts = _media_parts(url)
    if parts is None:
        return ''
    if kind != 'podsync' or not parts.path.startswith('/' + fid + '/'):
        return url
    out = 'feeds' + parts.path
    return out + ('?' + parts.query if parts.query else '')


def parse_feed(data, fid, kind, previous=()):
    root = ET.fromstring(data)
    channel = _child(root, 'channel')
    if channel is None:
        # 有些网关会把错误页当作 200 返回。不能把它缓存成成功的空订阅。
        if _local(root.tag) != 'channel' and _child(root, 'item') is None:
            raise ValueError('响应不是 RSS 订阅')
        channel = root

    feed_img = ''
    for c in channel:
        if _local(c.tag) != 'image':
            continue
        href = _rewrite_url((c.get('href') or '').strip(), fid, kind)
        if href:
            feed_img = href
            break
        feed_img = _rewrite_url(_child_text(c, 'url'), fid, kind) or feed_img

    out = []
    seen = set()
    unavailable = set()
    has_enclosure = False
    for it in root.iter():
        if _local(it.tag) != 'item':
            continue
        # 一次扫描提取需要的字段，避免对每个 item 反复遍历带命名空间的标签。
        fields = {}
        raw_url = None
        url = ep_img = ''
        for c in it:
            name = _local(c.tag)
            if name == 'enclosure' and not url:
                has_enclosure = True
                raw_url = (c.get('url') or '').strip()
                url = _rewrite_url(raw_url, fid, kind)
            elif name == 'image' and not ep_img:
                ep_img = _rewrite_url((c.get('href') or '').strip(), fid, kind)
            elif name in {'guid', 'title', 'pubDate', 'date', 'duration'} and name not in fields:
                fields[name] = (c.text or '').strip()
        if not url:
            if previous and raw_url is not None and fields.get('guid'):
                unavailable.add(fields['guid'])
            continue

        # 没有 guid 的源用原始 enclosure 地址当身份，和旧前端保持一致，
        # 这样历史播放进度的 epId 不会因为地址被改写而失配。
        guid = fields.get('guid') or raw_url
        if guid in seen:
            continue
        seen.add(guid)

        out.append({
            'g': guid,
            't': fields.get('title') or '(无标题)',
            'p': _parse_date(fields.get('pubDate') or fields.get('date')),
            'u': url,
            'd': _parse_dur(fields.get('duration')),
            'i': ep_img or feed_img,
        })

    if has_enclosure and not out:
        # 全都无效时应保留旧条目，不能用空列表覆盖缓存。
        raise ValueError('订阅中的音频地址均无效')
    if previous and not out and len(channel) == 0:
        # 服务启动时可能先返回 <channel/>。有节目元数据的空列表仍按正常结果处理。
        raise ValueError('订阅暂时只有空频道')
    if unavailable:
        # 仅补回仍在清单中、明确同一 GUID 且没有其它可用地址的单集，不恢复已下架的内容。
        unavailable.difference_update(seen)
        out.extend(item for item in previous if item.get('g') in unavailable)
    out.sort(key=lambda e: e.get('p', 0), reverse=True)   # 播完接下一集依赖时间倒序
    return out


@dataclass(frozen=True)
class ParsedFeed:
    etag: str | None
    digest: bytes
    episodes: list


def fetch_source(src, previous, last_good=()):
    """校验器与成功解析的条目一起更新；失败时保留上一对，下一轮仍可重试。"""
    path = _source_url(src)
    key = (src['id'], src['kind'], path)
    cached = previous.get(key)
    src['key'] = key
    src['parsed'] = cached
    try:
        data, etag = http_get(path, cached.etag if cached else None)
        if data is None:
            src['not_modified'] = True
        else:
            digest = hashlib.sha256(data).digest()
            episodes = (cached.episodes if cached and cached.digest == digest else
                        parse_feed(data, src['id'], src['kind'], last_good))
            src['parsed'] = ParsedFeed(etag, digest, episodes)
        src['episodes'] = src['parsed'].episodes
        src['err'] = ''
    except Exception as exc:
        src['episodes'] = None
        src['err'] = str(getattr(exc, 'reason', None) or exc) or type(exc).__name__


# ================= 包的缓存与刷新 =================

def _bundle_bytes(feeds):
    return json.dumps({'v': 1, 'feeds': feeds}, ensure_ascii=False, separators=(',', ':')).encode('utf-8')


def _valid_cached_episode(item):
    if (not isinstance(item, dict) or not item.get('u')
            or any(not isinstance(item.get(k, ''), str) for k in ('u', 'g', 't', 'i'))):
        return False
    # 大多数缓存是本服务已改写的相对地址，无需逐条重新解析。
    if not item['u'].startswith('feeds/') and _media_parts(item['u']) is None:
        return False
    for n, minimum in ((item.get('p', 0), -MAX_SAFE_INTEGER), (item.get('d', 0), 0)):
        if type(n) not in (int, float) or not minimum <= n <= MAX_SAFE_INTEGER:
            return False
    return True


def _cached_feeds(raw):
    """订阅清单必须完整。单集损坏时只过滤这一条，其余内容可继续离线使用。"""
    data = json.loads(raw.decode('utf-8'))
    if not isinstance(data, dict) or data.get('v') != 1:
        raise ValueError('缓存版本不匹配')
    feeds = data.get('feeds')
    if not isinstance(feeds, list) or not feeds:
        raise ValueError('缓存没有订阅')
    seen = set()
    repaired = False
    for feed in feeds:
        if (not isinstance(feed, dict) or not isinstance(feed.get('id'), str)
                or not feed['id'] or feed['id'] in seen
                or not isinstance(feed.get('title'), str)
                or not isinstance(feed.get('err', ''), str)
                or not isinstance(feed.get('episodes'), list)):
            raise ValueError('订阅信息损坏')
        seen.add(feed['id'])
        guids = set()
        episodes = []
        for item in feed['episodes']:
            if not _valid_cached_episode(item):
                continue
            guid = item.get('g') or item['u']
            if guid not in guids:
                guids.add(guid)
                episodes.append(item)
        if len(episodes) != len(feed['episodes']):
            repaired = True
            feed['episodes'] = episodes
            feed['err'] = feed.get('err') or '缓存中的部分单集不可用'
    if not any(f['episodes'] for f in feeds) and any(f.get('err') for f in feeds):
        raise ValueError('订阅回源失败且没有可用单集')
    return feeds, repaired


class Store:
    def __init__(self):
        self.ready = threading.Condition()
        self.refreshing = False
        self.completed = 0
        self.parsed = {}
        self.feeds = None
        self.payload = None              # 未压缩 JSON
        self.gz = None
        self.etag = '"0"'
        self.at = 0                      # 包的生成时间（毫秒）
        self.disk_at = 0                 # 0 表示当前包尚未成功落盘
        self.retry_at = 0                # 回源整体失败后，自动刷新稍作退避
        self.last_good = {}              # feed id -> episodes，单源失败时兜底
        self._load_disk()

    def _load_disk(self):
        try:
            with open(CACHE_FILE, 'rb') as f:
                raw = f.read()
                mtime = os.fstat(f.fileno()).st_mtime
            feeds, repaired = _cached_feeds(raw)
            if repaired:
                raw = _bundle_bytes(feeds)
                mtime = 0  # 下次立即回源，成功前不覆盖原磁盘文件。
            compressed = gzip.compress(raw, 5, mtime=0)
            # 时间戳不放进下发的包（否则每次刷新 ETag 都会变，304 就失效了），
            # 启动时用文件 mtime 当 TTL 起点。
            self.at = self.disk_at = int(min(mtime, time.time()) * 1000)
            self.feeds = feeds
            self.last_good = {f['id']: f['episodes'] for f in feeds if f['episodes']}
            self.payload = raw
            self.gz = compressed
            self.etag = '"%s"' % hashlib.sha1(raw).hexdigest()
            LOG.info('载入磁盘缓存 %s（%d 字节，%d 个源）',
                     CACHE_FILE, len(raw), len(feeds))
        except FileNotFoundError:
            pass
        except Exception as exc:
            LOG.warning('磁盘缓存不可用（%s），等首次回源: %s', CACHE_FILE, exc)

    def _snapshot(self):
        return None if self.payload is None else (self.payload, self.gz, self.etag)

    def ensure(self, force):
        # 并发刷新共享一次回源。超过两轮 TTL 的缓存先等待刷新，避免低频访问总看到旧列表。
        with self.ready:
            age = (time.time() * 1000 - self.at) / 1000
            cached = self.payload is not None and not force
            fresh = time.monotonic() < self.retry_at if self.retry_at else age < TTL
            if cached and fresh:
                return self._snapshot()
            stale_ok = cached and age < 2 * TTL
            if self.refreshing:
                if not stale_ok:
                    # 等本轮结束即可。被唤醒前可能有新请求先拿到锁并开始下一轮。
                    completed = self.completed
                    self.ready.wait_for(lambda: self.completed != completed)
                return self._snapshot()
            self.refreshing = True
            if stale_ok:
                try:
                    threading.Thread(target=self._run_refresh, daemon=True).start()
                except RuntimeError:
                    self.refreshing = False
                    LOG.exception('无法启动后台刷新，保留旧列表')
                return self._snapshot()
        # 冷启动和手动刷新本来就要等待，直接用当前请求线程处理。
        self._run_refresh()
        with self.ready:
            return self._snapshot()

    def _run_refresh(self):
        ok = False
        try:
            ok = self._refresh()
        except Exception:
            LOG.exception('刷新异常，保留旧列表')
        finally:
            with self.ready:
                # 有旧包才退避，冷启动仍可由客户端立即重试。手动刷新不受影响。
                self.retry_at = (time.monotonic() + min(30, TTL)
                                 if not ok and self.payload is not None else 0)
                self.refreshing = False
                self.completed += 1
                self.ready.notify_all()

    def _refresh(self):
        try:
            sources = discover_sources()
        except Exception as exc:
            # 源列表都拿不到（nginx/podsync 没起来）时，继续发上一次的包
            LOG.warning('刷新失败，保留上一份包: %s', exc)
            return False

        if not self.feeds and isinstance(sources, _IncompleteSources) and sources.unavailable:
            # 客户端整表替换。没有旧包可补全时暂回 503，联网重试不必等一轮 TTL。
            return False
        with ThreadPoolExecutor(max_workers=FETCH_POOL) as pool:
            list(pool.map(lambda s: fetch_source(s, self.parsed, self.last_good.get(s['id'], ())), sources))
        if isinstance(sources, _IncompleteSources):
            # 只为受影响的清单保留缺失项。重启后 v1 缓存没有来源类型，等清单完整再判定。
            found = {s['id'] for s in sources}
            previous = {k[0]: (k, v) for k, v in self.parsed.items()}
            for index, old in enumerate(self.feeds or ()):
                if old['id'] in found:
                    continue
                key, parsed = previous.get(old['id'], (None, None))
                if key is None or key[1] in sources.kinds:
                    sources.insert(index, {'id': old['id'], 'title': old['title'],
                                           'key': key, 'parsed': parsed, 'err': '订阅清单不完整'})
        hits = sum(bool(s.get('not_modified')) for s in sources)

        feeds = []
        good = {}
        failed = 0
        total = 0
        for src in sources:
            episodes = src.get('episodes')
            err = src.get('err') or ''
            if episodes is None:
                failed += 1
                episodes = self.last_good.get(src['id'])
                if episodes is None:
                    episodes = []
                else:
                    LOG.info('保留 %s 上次的 %d 集', src['id'], len(episodes))
            if episodes:
                good[src['id']] = episodes
            entry = {'id': src['id'], 'title': src['title'], 'episodes': episodes}
            if err:
                entry['err'] = err
            feeds.append(entry)
            total += len(episodes)
        if not feeds or (failed and not total):
            LOG.warning('回源失败且没有可用单集，保留上一份包')
            return False

        at = int(time.time() * 1000)
        # 注意包里不放 at：客户端不需要，而且放进去会让每次刷新的 ETag 都变，
        # "没有新单集就回 304" 的优化就白做了。
        # 未变化的源复用同一个 episodes 列表。标题、顺序、错误状态也要参与比较。
        changed = feeds != self.feeds
        if changed:
            payload = _bundle_bytes(feeds)
            compressed = gzip.compress(payload, 5, mtime=0)
            etag = '"%s"' % hashlib.sha1(payload).hexdigest()
        with self.ready:
            if changed:
                self.payload, self.gz, self.etag = payload, compressed, etag
            self.at = at
        self.parsed = {s['key']: s['parsed'] for s in sources if s['parsed'] is not None}
        self.last_good = good
        self.feeds = feeds
        self._sync_disk(changed)
        LOG.info('%s：%d 个源 / %d 集 / %d 字节（gzip %d），304 命中 %d，失败 %d',
                 '刷新完成' if changed else '列表未变', len(feeds), total,
                 len(self.payload), len(self.gz), hits, failed)
        return failed < len(sources)

    def _sync_disk(self, changed):
        if not changed and self.disk_at:
            # 内容没变也要记录验证时间，否则重启时会将刚验证过的包当作过期。
            if self.at - self.disk_at < TTL * 1000:
                return
            try:
                os.utime(CACHE_FILE, None)
                self.disk_at = self.at
                return
            except FileNotFoundError:
                pass
            except OSError as exc:
                LOG.warning('更新磁盘缓存时间失败: %s', exc)
                return
        self.disk_at = self.at if self._save_disk(self.payload) else 0

    def _save_disk(self, payload):
        tmp = '%s.%d.tmp' % (CACHE_FILE, threading.get_ident())
        try:
            # 仅落盘时建目录。挂载暂时不可写时仍能用内存包启动并提供服务。
            os.makedirs(os.path.dirname(CACHE_FILE) or '.', exist_ok=True)
            with open(tmp, 'wb') as f:
                f.write(payload)
            os.replace(tmp, CACHE_FILE)
            return True
        except OSError as exc:
            LOG.warning('磁盘缓存写入失败 %s: %s', CACHE_FILE, exc)
            try:
                os.remove(tmp)
            except OSError:
                pass
            return False


STORE = None   # 在 main() 里配置好日志之后再加载磁盘缓存，否则载入日志会被吞掉


# ================= HTTP =================

def _accepts_gzip(headers):
    """显式的 gzip 权重优先于通配符，尤其不能给 gzip;q=0 的客户端发压缩包。"""
    weights = {}
    for value in headers.get_all('Accept-Encoding', []):
        for part in value.lower().split(','):
            match = re.fullmatch(
                r'(gzip|identity|\*)(?:\s*;\s*q\s*=\s*(0(?:\.\d*)?|1(?:\.0*)?))?', part.strip()
            )
            if match:
                weights[match[1]] = float(match[2] or 1)
    quality = weights.get('gzip', weights.get('*', 0))
    return quality > 0 and quality >= weights.get('identity', 0)


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'   # 客户端只发一个请求，复用连接意义不大，但没坏处
    server_version = 'podcast-feeds'
    sys_version = ''

    def log_message(self, fmt, *args):
        pass    # 刷新结果在 Store 里打，不要 http.server 那套逐请求日志

    def do_GET(self):
        path, _, query = self.path.partition('?')
        if path == '/healthz':
            return self._send(200, b'ok\n', 'text/plain; charset=utf-8', 'no-store')
        if path not in ('/api/feeds.json', '/feeds.json'):
            return self._send(404, b'not found\n', 'text/plain; charset=utf-8', 'no-store')

        force = urllib.parse.parse_qs(query).get('refresh', ['0'])[0] not in ('', '0', 'false')
        snap = STORE.ensure(force)
        if snap is None:
            # 还没有任何可用的包：让前端保留 IndexedDB 里的旧数据，不要 200 空包
            return self._send(503, b'{"err":"feed source unavailable"}',
                              'application/json', 'no-store')

        raw, gz, etag = snap
        inm = {x.strip() for value in self.headers.get_all('If-None-Match', [])
               for x in value.split(',')}
        if '*' in inm or etag in inm or 'W/' + etag in inm:
            return self._send(304, b'', None, 'no-cache', etag=etag)

        if _accepts_gzip(self.headers):
            return self._send(200, gz, 'application/json', 'no-cache',
                              etag=etag, encoding='gzip')
        return self._send(200, raw, 'application/json', 'no-cache', etag=etag)

    do_HEAD = do_GET

    def _send(self, status, body, ctype, cache_control, etag=None, encoding=None):
        try:
            self.send_response(status)
            if ctype:
                self.send_header('Content-Type', ctype)
            if status != 304:
                self.send_header('Content-Length', str(len(body)))
            self.send_header('Cache-Control', cache_control)
            if etag:
                self.send_header('ETag', etag)
                # 同一份数据会按 Accept-Encoding 发 gzip 或原文，缓存要分开放
                self.send_header('Vary', 'Accept-Encoding')
            if encoding:
                self.send_header('Content-Encoding', encoding)
            self.end_headers()
            if body and self.command != 'HEAD':
                self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            # 客户端提前断开（比如播放抢带宽时前端主动 abort），不算故障
            pass


def main():
    global STORE
    logging.basicConfig(
        stream=sys.stdout,
        level=logging.INFO,
        format='%(asctime)s %(levelname)s %(message)s',
    )
    STORE = Store()
    host, _, port = LISTEN.rpartition(':')
    srv = ThreadingHTTPServer((host, int(port)), Handler)
    srv.daemon_threads = True
    srv.socket.listen(128)
    LOG.info('监听 http://%s，回源 %s，缓存 %s，TTL %ds，并发 %d',
             LISTEN, ORIGIN, CACHE_FILE, TTL, FETCH_POOL)
    srv.serve_forever()


if __name__ == '__main__':
    main()
