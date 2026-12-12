import threading
import time
import unittest
from unittest.mock import patch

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
             patch.object(app, 'http_get', side_effect=[b'one', b'one', OSError('offline')]), \
             patch.object(app, 'parse_feed', return_value=[{'g': 'one'}]) as parse, \
             patch.object(self.store, '_save_disk') as save:
            first = self.store.ensure(False)
            self.assertEqual(first, self.store.ensure(True))
            parse.assert_called_once()
            save.assert_called_once()
            self.assertIn(b'"g":"one"', self.store.ensure(True)[0])
