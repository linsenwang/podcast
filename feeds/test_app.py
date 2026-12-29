"""离线回归测试，可在仓库根目录运行 python3 -m unittest feeds.test_app。"""

from concurrent.futures import ThreadPoolExecutor
import gzip
from http.client import HTTPResponse
import io
import json
import os
from pathlib import Path
import socket
import tempfile
import threading
import time
import unittest
from unittest.mock import call, patch
import urllib.error

if __package__:
    from . import app
else:
    import app


class FeedTests(unittest.TestCase):
    def test_bad_item_does_not_drop_the_feed(self):
        xml = b'''<rss xmlns:itunes="urn:itunes"><channel>
            <itunes:image href="https://["/>
            <image><url>https://host/pod/cover.jpg</url></image>
            <item><guid>new</guid><enclosure url="https://["/></item>
            <item><guid>new</guid><enclosure url=""/><enclosure url="https://host/pod/new.mp3?key=x"/>
                <itunes:image href="https://["/><itunes:duration>NaN</itunes:duration>
                <pubDate>2026-01-02T00:00:00Z</pubDate></item>
            <item><guid>new</guid><enclosure url="duplicate"/></item>
            <item><enclosure url="https://host/pod/old.mp3"/>
                <itunes:duration>01:02:03.4</itunes:duration>
                <pubDate>Thu, 01 Jan 2026 00:00:00 GMT</pubDate></item>
        </channel></rss>'''
        newest, oldest = app.parse_feed(xml, 'pod', 'podsync')
        self.assertEqual(newest['g'], 'new')
        self.assertEqual(newest['u'], 'feeds/pod/new.mp3?key=x')
        self.assertEqual(newest['i'], 'feeds/pod/cover.jpg')
        self.assertEqual(newest['d'], 0)
        self.assertEqual(oldest['g'], 'https://host/pod/old.mp3')
        self.assertEqual(oldest['d'], 3723)
        self.assertEqual(newest['p'] - oldest['p'], 86400000)

    def test_all_malformed_enclosures_are_not_a_valid_empty_podcast(self):
        invalid = b'<rss><channel><item><enclosure url="https://["/></item></channel></rss>'
        with self.assertRaises(ValueError):
            app.parse_feed(invalid, 'pod', 'podsync')
        self.assertEqual(app.parse_feed(b'<rss><channel/></rss>', 'pod', 'podsync'), [])

    def test_unusable_enclosures_do_not_hide_valid_duplicates(self):
        for invalid in ('ftp://host/pod/old.mp3', 'file:///pod/old.mp3', 'https:///old.mp3',
                        'http://:80/a', 'https://bad host/a', '//host:bad/a', 'https://host:65536/a'):
            xml = f'''<channel>
                <item><guid>a</guid><enclosure url="{invalid}"/></item>
                <item><guid>a</guid><enclosure url="//cdn.example.org/clip.mp3"/></item>
                <item><guid>b</guid><enclosure url="{invalid}"/><enclosure url="next.mp3"/></item>
                <item><enclosure url="https://host:8443/pod/j.mp3?q=1"/></item>
            </channel>'''.encode()
            with self.subTest(invalid=invalid):
                items = app.parse_feed(xml, 'pod', 'podsync')
                self.assertEqual([item['u'] for item in items],
                                 ['//cdn.example.org/clip.mp3', 'next.mp3', 'feeds/pod/j.mp3?q=1'])

    def test_duration_fails_locally(self):
        for text in ('nan', '1:NaN', 'inf', '1e120', '1e1000', ':-', '-5', '1:-2', str(2**53)):
            with self.subTest(text=text):
                self.assertEqual(app._parse_dur(text), 0)
        self.assertEqual(app._parse_dur(' 42.6 '), 43)
        self.assertEqual(app._parse_dur('09:03'), 543)

    def test_only_complete_bounded_responses_are_accepted(self):
        with patch.object(app, 'FETCH_MAX_BYTES', 4):
            for status, body, headers in [
                (204, b'', {}),
                (206, b'123', {'Content-Length': '3'}),
                (200, b'123', {'Content-Range': 'bytes 0-2/4'}),
                (200, b'123', {'Content-Length': '+3'}),
                (200, b'12345', {}),
                (200, b'1234', {'Content-Length': '7'}),
                (200, b'123', {'Content-Length': '4'}),
                (200, b'1234', {'ETag': '"ok"'}),
            ]:
                stream = io.BytesIO(body)
                stream.status = status
                stream.headers = headers
                with self.subTest(status=status, body=body, headers=headers), \
                     patch.object(app.urllib.request, 'urlopen', return_value=stream):
                    if 'ETag' in headers:
                        self.assertEqual(app.http_get('/a.xml'), (body, '"ok"'))
                    else:
                        with self.assertRaises(ValueError):
                            app.http_get('/a.xml')
                    self.assertTrue(stream.closed)

    def test_continuous_short_reads_have_a_total_time_budget(self):
        class SlowBody(io.BytesIO):
            status = 200
            headers = {}
            elapsed = 0

            def read1(self, size):
                self.elapsed += 0.4
                return super().read1(min(1, size))

        for body in (b'1234', b'123456789'):
            stream = SlowBody(body)
            with self.subTest(body=body), patch.object(app, 'FETCH_TIMEOUT', 1), \
                 patch.object(app.urllib.request, 'urlopen', return_value=stream), patch.object(app, 'time') as clock:
                clock.monotonic.side_effect = lambda: stream.elapsed
                if len(body) == 4:
                    self.assertEqual(app.http_get('/test'), (body, None))
                else:
                    with self.assertRaises(TimeoutError):
                        app.http_get('/test')
                self.assertTrue(stream.closed)


class TemporaryCache(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.path = Path(root.name) / 'bundle.json'
        cache = patch.multiple(app, CACHE_FILE=str(self.path), TTL=300, FETCH_POOL=2)
        cache.start()
        self.addCleanup(cache.stop)
        self.store = app.Store()


class CacheTests(TemporaryCache):
    def test_stale_while_refreshing(self):
        started, release = threading.Event(), threading.Event()

        def slow():
            started.set()
            release.wait(3)

        self.store.payload = b'old'
        self.store.at = time.time() * 1000 - app.TTL * 1500
        with patch.object(self.store, '_refresh', side_effect=slow) as refresh:
            try:
                self.assertEqual(self.store.ensure(False)[0], b'old')
                self.assertTrue(started.wait(1))
                self.assertEqual(self.store.ensure(False)[0], b'old')
                self.assertFalse(release.is_set())
                refresh.assert_called_once()
            finally:
                release.set()
            with self.store.ready:
                self.assertTrue(self.store.ready.wait_for(lambda: not self.store.refreshing, 2))

    def test_waiter_can_leave_even_if_another_refresh_already_started(self):
        self.store.refreshing = True

        def delayed_wakeup(done):
            self.assertFalse(done())
            self.store.payload = b'new'
            self.store._run_refresh()
            # 在等待者重新拿到锁之前，另一位请求者抢先开启了下一轮。
            self.store.refreshing = True
            self.assertTrue(done())

        with patch.object(self.store, '_refresh', return_value=True), \
             patch.object(self.store.ready, 'wait_for', side_effect=delayed_wakeup):
            self.assertEqual(self.store.ensure(True)[0], b'new')

    def test_unchanged_xml_and_failed_refresh(self):
        source = dict(id='pod', kind='podsync', title='Show', path='/pod.xml')
        with patch.object(app, 'discover_sources', side_effect=lambda: [source.copy()]), \
             patch.object(app, 'http_get', side_effect=[(b'one', None), (b'one', None), OSError('offline')]), \
             patch.object(app, 'parse_feed', return_value=[{'g': 'one'}]) as parse, \
             patch.object(self.store, '_save_disk') as save:
            first = self.store.ensure(False)
            self.assertEqual(first, self.store.ensure(True))
            parse.assert_called_once()
            save.assert_called_once()
            self.assertIn(b'"g":"one"', self.store.ensure(True)[0])

    def test_conditional_refresh_and_recovery(self):
        src = dict(id='pod', kind='podsync', title='Show', path='/pod.xml')
        xml = b'<rss><channel><item><enclosure url="old"/></item></channel></rss>'
        responses = [
            (xml, 'W/"1"'),
            (None, 'W/"1"'),
            (None, 'W/"1"'),
            (b'<html/>', 'W/"bad"'),
            (None, 'W/"1"'),
            (xml.replace(b'old', b'new'), 'W/"2"'),
            (xml, 'W/"3"'),
        ]
        with patch.object(app, 'discover_sources', side_effect=lambda: [src.copy()]), \
             patch.object(app, 'http_get', side_effect=responses) as get, \
             patch.object(app, 'parse_feed', wraps=app.parse_feed) as parse, \
             patch.object(self.store, '_save_disk'):
            first = self.store.ensure(True)
            self.assertIn(b'"g":"old"', first[0])
            with patch.object(app.json, 'dumps', wraps=app.json.dumps) as encode:
                self.assertEqual(first, self.store.ensure(True))
                encode.assert_not_called()
            parse.assert_called_once()
            src['title'] = 'Renamed'
            renamed = self.store.ensure(True)
            self.assertIn(b'Renamed', renamed[0])
            failed = self.store.ensure(True)[0]
            self.assertIn(b'"err"', failed)
            self.assertIn(b'"g":"old"', failed)
            self.assertEqual(self.store.ensure(True), renamed)
            self.assertIn(b'"g":"new"', self.store.ensure(True)[0])
            src['path'] = '/moved/pod.xml'
            self.assertEqual(self.store.ensure(True), renamed)
            self.assertEqual(get.call_args_list, [
                call('/feeds/pod.xml', None),
                *[call('/feeds/pod.xml', 'W/"1"')] * 5,
                call('/feeds/moved/pod.xml', None),
            ])

    def test_http_304_requires_validator_and_closes_response(self):
        for tag in (None, 'W/"abc"'):
            stream = io.BytesIO()
            exc = urllib.error.HTTPError(app.ORIGIN, 304, 'Not Modified', {}, stream)
            with patch.object(app.urllib.request, 'urlopen', side_effect=exc) as fetch:
                if tag:
                    self.assertEqual(app.http_get('/a.xml', tag), (None, tag))
                else:
                    with self.assertRaises(urllib.error.HTTPError):
                        app.http_get('/a.xml')
                self.assertEqual(fetch.call_args.args[0].get_header('If-none-match'), tag)
                self.assertTrue(stream.closed)

    def test_incomplete_source_list_preserves_missing_subscriptions_until_recovery(self):
        upstream = {
            '/feeds/podsync.opml': b'<opml><body><outline xmlUrl="/pod.xml"/></body></opml>',
            '/external-feeds.tsv': b'other\tOther\thttps://example.org/rss\n',
            '/feeds/pod.xml': b'<channel><item><enclosure url="old"/></item></channel>',
            '/tts/feed.xml': b'<channel/>',
            '/ext/other/rss': b'<channel><item><enclosure url="external"/></item></channel>',
        }

        def fetch(path, etag=None):
            if upstream[path] is None:
                raise TimeoutError('offline')
            return upstream[path], None

        with patch.object(app, 'http_get', side_effect=fetch):
            first = self.store.ensure(True)
            self.assertIn(b'"g":"external"', first[0])
            store = app.Store()  # 重启后也只靠原有的 v1 缓存恢复。
            upstream['/external-feeds.tsv'] = None
            upstream['/feeds/pod.xml'] = upstream['/feeds/pod.xml'].replace(b'old', b'new')
            with self.assertLogs(app.LOG, 'WARNING'):
                feeds = json.loads(store.ensure(True)[0])['feeds']
            self.assertEqual(feeds[0]['episodes'][0]['g'], 'new')
            self.assertEqual(feeds[-1]['episodes'][0]['g'], 'external')
            self.assertTrue(feeds[-1].get('err'))
            upstream['/external-feeds.tsv'] = b'# empty\n'
            self.assertNotIn(b'"g":"external"', store.ensure(True)[0])

    def test_cold_unavailable_external_list_does_not_publish_a_partial_bundle(self):
        source = b'<opml><outline xmlUrl="/pod.xml"/></opml>'
        audio = b'<channel><item><enclosure url="episode.mp3"/></item></channel>'
        fetches = []
        busy = urllib.error.HTTPError(app.ORIGIN, 503, 'busy', {}, io.BytesIO())
        self.addCleanup(busy.close)
        replies = iter([TimeoutError('offline'), busy, b'other\tOther\thttps://example.org/rss\n'])

        def fetch(path, etag=None):
            if path == '/feeds/podsync.opml':
                return source, None
            if path == '/external-feeds.tsv':
                result = next(replies)
                if isinstance(result, Exception):
                    raise result
                return result, None
            fetches.append(path)
            return audio, None

        with patch.object(app, 'http_get', side_effect=fetch):
            with self.assertLogs(app.LOG, 'WARNING'):
                for _ in range(2):
                    self.assertIsNone(self.store.ensure(False))
                    self.assertFalse(self.path.exists())
            self.assertFalse(fetches)
            recovered = self.store.ensure(False)[0]
            self.assertEqual([f['id'] for f in json.loads(recovered)['feeds']], ['pod', 'tts', 'other'])
            self.assertEqual(self.path.read_bytes(), recovered)

    def test_optional_external_list_does_not_block_cold_start(self):
        # 生成 nginx 配置时允许不配置这个文件，合法空表和注释也都表示无外部源。
        def fetch(path, etag=None):
            if path == '/feeds/podsync.opml':
                return b'<opml><outline xmlUrl="/pod.xml"/></opml>', None
            if path == '/external-feeds.tsv':
                if listing is None:
                    with urllib.error.HTTPError(app.ORIGIN, 404, 'not configured', {}, io.BytesIO()) as exc:
                        raise exc
                return listing, None
            return b'<channel><item><enclosure url="episode.mp3"/></item></channel>', None

        with patch.object(app, 'http_get', side_effect=fetch):
            for listing in (None, b'', b'# empty\n', b'bad row\n'):
                with self.subTest(listing=listing):
                    store = app.Store()
                    self.assertIsNone(store.payload)
                    bundle = json.loads(store.ensure(False)[0])
                    self.assertEqual([f['id'] for f in bundle['feeds']], ['pod', 'tts'])
                    self.path.unlink()

    def test_one_bad_opml_url_does_not_block_valid_sources(self):
        opml = b'''<opml><body><outline xmlUrl="https://["/>
            <outline xmlUrl="/feeds/show.xml" title=" " text="Show"/></body></opml>'''
        with patch.object(app, 'http_get', side_effect=[(opml, None), (b'', None)]):
            sources = app.discover_sources()
        self.assertEqual([s['id'] for s in sources], ['show', 'tts'])
        self.assertEqual(sources[0]['title'], 'Show')
        self.assertEqual(app._source_url(sources[0]), '/feeds/show.xml')

    def test_missing_rss_urls_only_preserve_unconfirmed_opml_sources(self):
        tsv = b'other\tOther\thttps://example.org/rss\n'
        outline = b'<outline type="rss" xmlUrl="/aux.xml"/>'

        def fetch(path, etag=None):
            if path == '/feeds/podsync.opml':
                return b'<opml><outline xmlUrl="/pod.xml"/>' + outline + b'</opml>', None
            if path == '/external-feeds.tsv':
                return tsv, None
            return b'<channel><item><enclosure url="audio"/></item></channel>', None

        def ids():
            return [f['id'] for f in json.loads(self.store.ensure(True)[0])['feeds']]

        with patch.object(app, 'http_get', side_effect=fetch):
            self.assertEqual(ids(), ['pod', 'aux', 'tts', 'other'])
            tsv = b''  # 外部清单是完整的，应该移除 other。
            for bad in (b'', b'/aux/', b'/.xml'):
                outline = b'<outline type="rss" xmlUrl="' + bad + b'"/>'
                self.assertEqual(ids(), ['pod', 'aux', 'tts'])
            outline = b'<outline text="Folder"/>'
            self.assertEqual(ids(), ['pod', 'tts'])


class DiskCacheTests(TemporaryCache):
    source = dict(id='pod', kind='podsync', title='Show', path='/pod.xml')
    xml = b'<rss><channel><item><enclosure url="audio"/></item></channel></rss>'

    def setUp(self):
        super().setUp()
        discovery = patch.object(app, 'discover_sources', side_effect=lambda: [self.source.copy()])
        self.discover = discovery.start()
        self.addCleanup(discovery.stop)

    def test_cold_failure_is_retriable_and_never_cached(self):
        with patch.object(app, 'http_get', side_effect=[OSError('offline'), (self.xml, None)]):
            with self.assertLogs(app.LOG, 'WARNING'):
                self.assertIsNone(self.store.ensure(False))
            self.assertFalse(self.path.exists())
            self.assertIn(b'"g":"audio"', self.store.ensure(False)[0])
            self.assertTrue(self.path.exists())

    def test_concurrent_cold_and_manual_refresh_share_one_request(self):
        started, waiting, release = threading.Event(), threading.Event(), threading.Event()
        original_wait = self.store.ready.wait_for

        def fetch(*args):
            started.set()
            release.wait(3)
            return self.xml, None

        def wait_for(predicate):
            waiting.set()
            return original_wait(predicate, timeout=3)

        with patch.object(app, 'http_get', side_effect=fetch) as get, \
             patch.object(self.store.ready, 'wait_for', side_effect=wait_for), \
             ThreadPoolExecutor(max_workers=2) as pool:
            cold = pool.submit(self.store.ensure, False)
            try:
                self.assertTrue(started.wait(2))
                manual = pool.submit(self.store.ensure, True)
                self.assertTrue(waiting.wait(2))
            finally:
                release.set()
            self.assertEqual(cold.result(3), manual.result(3))
            self.assertIsNotNone(cold.result())
            get.assert_called_once()

    def test_valid_json_with_invalid_schema_is_not_served(self):
        feed = dict(id='pod', title='Show', episodes=[dict(u='audio')])
        cases = [
            {},
            {'v': 2, 'feeds': [feed]},
            {'v': 1, 'feeds': []},
            {'v': 1, 'feeds': [feed, feed]},
            {'v': 1, 'feeds': [dict(feed, episodes=[dict(u=5)])]},
            {'v': 1, 'feeds': [dict(feed, episodes=[dict(u='ftp://host/audio')])]},
            {'v': 1, 'feeds': [dict(feed, episodes=[dict(u='audio', d=float('nan'))])]},
            {'v': 1, 'feeds': [dict(feed, episodes=[dict(u='audio', d=-1)])]},
            {'v': 1, 'feeds': [dict(feed, episodes=[dict(u='audio', d=2**53)])]},
            {'v': 1, 'feeds': [dict(feed, episodes=[], err='offline')]},
        ]
        for data in cases:
            with self.subTest(data=data):
                self.path.write_text(json.dumps(data))
                with self.assertLogs(app.LOG, 'WARNING'):
                    store = app.Store()
                self.assertIsNone(store.payload)
                self.assertFalse(store.last_good)

    def test_invalid_cached_urls_keep_other_playable_episodes_and_revalidate(self):
        episodes = [dict(g='a', u='ftp://host/old.mp3'), dict(g='a', u='new.mp3'),
                    dict(g='a', u='duplicate.mp3'), dict(g='b', u=1), dict(g='c', u='/c.mp3')]
        feed = dict(id='pod', title='Show', episodes=episodes)
        original = json.dumps({'v': 1, 'feeds': [feed]}).encode()
        self.path.write_bytes(original)
        store = app.Store()
        self.discover.side_effect = OSError('offline')
        with self.assertLogs(app.LOG, 'WARNING'):
            raw, compressed, _ = store.ensure(False)
        self.discover.assert_called_once()
        self.assertEqual(self.path.read_bytes(), original)
        self.assertEqual(gzip.decompress(compressed), raw)
        self.assertEqual(json.loads(raw)['feeds'][0]['episodes'], [episodes[1], episodes[4]])
        self.assertEqual(store.last_good['pod'], [episodes[1], episodes[4]])
        self.discover.side_effect = lambda: [self.source.copy()]
        with patch.object(app, 'http_get', return_value=(self.xml, None)):
            recovered = store.ensure(True)
        self.assertEqual(self.path.read_bytes(), recovered[0])
        self.assertEqual(recovered, app.Store().ensure(False))

    def test_unusable_new_feed_cannot_replace_previous_episodes_after_restart(self):
        broken = self.xml.replace(b'url="audio"', b'url="ftp://host/bad.mp3"')
        with patch.object(app, 'http_get', side_effect=[(self.xml, None), (broken, None)]):
            self.store.ensure(True)
            with self.assertLogs(app.LOG):
                latest = self.store.ensure(True)
        reboot = app.Store()
        self.assertEqual(reboot.ensure(False), latest)
        self.assertEqual(reboot.last_good['pod'][0]['u'], 'audio')

    def test_placeholder_channel_keeps_previous_audio_until_source_recovers(self):
        blank = b'<rss><channel/></rss>'
        next_feed = self.xml.replace(b'url="audio"', b'url="new"')
        replies = [(self.xml, '"1"'), (blank, '"2"'), (next_feed, '"3"')]
        with patch.object(app, 'http_get', side_effect=replies) as get:
            self.store.ensure(True)
            stale = self.store.ensure(True)
            self.assertEqual(json.loads(stale[0])['feeds'][0]['episodes'][0]['u'], 'audio')
            self.assertEqual(app.Store().ensure(False), stale)
            self.assertIn(b'"g":"new"', self.store.ensure(True)[0])
            self.assertEqual(get.call_args.args[-1], '"1"')
        # 允许新订阅暂无内容，也允许发布方返回有节目信息的空列表。
        self.assertEqual(app.parse_feed(blank, 'pod', 'podsync'), [])
        named = b'<rss><channel><title>Coming soon</title></channel></rss>'
        self.assertEqual(app.parse_feed(named, 'pod', 'podsync', [{'g': 'old'}]), [])

    def test_only_still_listed_broken_guids_keep_previous_audio(self):
        first = b'''<channel>
            <item><guid>keep</guid><enclosure url="working.mp3"/></item>
            <item><guid>update</guid><enclosure url="old.mp3"/></item>
            <item><guid>removed</guid><enclosure url="removed.mp3"/></item>
        </channel>'''
        partial = b'''<channel>
            <item><guid>keep</guid><enclosure url="ftp://host/bad.mp3"/></item>
            <item><guid>update</guid><enclosure url=""/></item>
            <item><guid>update</guid><enclosure url="new.mp3"/></item>
        </channel>'''
        with patch.object(app, 'http_get', side_effect=[(first, None), (partial, None)]):
            self.store.ensure(True)
            reboot = app.Store()
            reboot.ensure(True)
        episodes = reboot.last_good['pod']
        self.assertEqual([(e['g'], e['u']) for e in episodes], [('update', 'new.mp3'), ('keep', 'working.mp3')])

    def test_unchanged_refresh_retries_failed_disk_write(self):
        with patch.object(app, 'http_get', return_value=(self.xml, None)):
            with patch.object(app.os, 'replace', side_effect=OSError('disk full')), \
                 self.assertLogs(app.LOG, 'WARNING'):
                snap = self.store.ensure(True)
            self.assertEqual(list(self.path.parent.iterdir()), [])
            with patch.object(app.json, 'dumps', wraps=app.json.dumps) as encode:
                self.assertEqual(snap, self.store.ensure(True))
                self.assertEqual(self.path.read_bytes(), snap[0])
                self.assertEqual(snap, app.Store().ensure(True))
                encode.assert_not_called()

    def test_unavailable_directory_does_not_block_memory_cache_or_recovery(self):
        path = self.path.parent / 'new' / 'bundle.json'
        with patch.object(app, 'CACHE_FILE', str(path)), \
             patch.object(app, 'http_get', return_value=(self.xml, None)):
            with patch.object(app.os, 'makedirs', side_effect=PermissionError('read only')), \
                 self.assertLogs(app.LOG, 'WARNING'):
                snap = self.store.ensure(True)
            self.assertIsNotNone(snap)
            self.assertFalse(path.exists())
            self.assertEqual(self.store.ensure(True), snap)
            self.assertEqual(path.read_bytes(), snap[0])

    def test_expired_cache_survives_outage_without_a_retry_storm(self):
        with patch.object(app, 'http_get', return_value=(self.xml, None)):
            snap = self.store.ensure(True)
        os.utime(self.path, (1, 1))
        store = app.Store()
        self.discover.reset_mock()
        self.discover.side_effect = OSError('offline')
        with self.assertLogs(app.LOG, 'WARNING'):
            self.assertEqual(snap, store.ensure(False))
            self.assertEqual(snap, store.ensure(False))
            self.discover.assert_called_once()
            self.assertEqual(snap, store.ensure(True))
            self.assertEqual(self.discover.call_count, 2)
        self.discover.side_effect = lambda: [self.source.copy()]
        with patch.object(app, 'http_get', return_value=(self.xml, None)), \
             patch.object(app.time, 'monotonic', return_value=time.monotonic() + 31):
            self.assertEqual(snap, store.ensure(False))
        self.assertGreater(self.path.stat().st_mtime, 1)
        self.assertEqual(self.discover.call_count, 3)


class HandlerTests(unittest.TestCase):
    raw = b'{"v":1,"feeds":[]}'

    def setUp(self):
        store = patch.object(app, 'STORE')
        self.store = store.start()
        self.addCleanup(store.stop)
        self.store.ensure.return_value = (self.raw, gzip.compress(self.raw), '"tag"')

    def request(self, *headers, path='/api/feeds.json', method='GET'):
        # socketpair 直连真实 HTTP 编解码器，不占端口，不需要 nginx 或上游。
        client, server = socket.socketpair()
        with client, server:
            client.settimeout(2)
            server.settimeout(2)
            request = [f'{method} {path} HTTP/1.1', 'Connection: close', *headers, '', '']
            client.sendall('\r\n'.join(request).encode('ascii'))
            app.Handler(server, ('127.0.0.1', 0), None)
            with HTTPResponse(client, method=method) as response:
                response.begin()
                return response.status, response.headers, response.read()

    def test_compression_respects_encoding_preferences(self):
        for enc, compress in [
            ('br, GZIP', True), ('gzip;q=0, *;q=1', False), ('foogzip', False),
            ('gzip;q=0.3, identity;q=1', False), ('*;q=0.5', True),
        ]:
            with self.subTest(encoding=enc):
                status, headers, body = self.request('Accept-Encoding: ' + enc)
                self.assertEqual(status, 200)
                self.assertEqual(headers.get('Vary'), 'Accept-Encoding')
                self.assertEqual(headers.get('Content-Encoding'), 'gzip' if compress else None)
                self.assertEqual(gzip.decompress(body) if compress else body, self.raw)

    def test_conditional_get_and_head(self):
        for value in ('"other", W/"tag"', '"tag"', '*'):
            with self.subTest(tag=value):
                status, headers, body = self.request('If-None-Match: ' + value)
                self.assertEqual(status, 304)
                self.assertEqual(headers.get('ETag'), '"tag"')
                self.assertEqual(body, b'')
        status, headers, body = self.request(method='HEAD')
        self.assertEqual(status, 200)
        self.assertEqual(int(headers['Content-Length']), len(self.raw))
        self.assertEqual(body, b'')

    def test_failure_does_not_invalidate_client_cache(self):
        self.store.ensure.return_value = None
        status, headers, _ = self.request('If-None-Match: *', path='/api/feeds.json?refresh=1')
        self.store.ensure.assert_called_once_with(True)
        self.assertEqual(status, 503)
        self.assertEqual(headers['Cache-Control'], 'no-store')


if __name__ == '__main__':
    unittest.main()
