import io
import threading
import urllib.error
import time
import unittest
from unittest.mock import call, patch

import app


class CacheTests(unittest.TestCase):
    def setUp(self):
        with patch.object(app.Store, '_load_disk'):
            self.store = app.Store()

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
