"""离线回归测试。可在仓库根目录运行 python3 -m unittest thumbs.test_thumbs。"""

import io
import tempfile
import threading
import unittest
import urllib.error
from concurrent.futures import Future, ThreadPoolExecutor
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
from unittest.mock import Mock, patch

from PIL import Image

# 两个服务都叫 app.py，按路径加载，避免同时发现 feeds 测试时复用错误的模块。
spec = spec_from_file_location('thumbs_app', Path(__file__).with_name('app.py'))
app = module_from_spec(spec)
spec.loader.exec_module(app)


URL = 'https://i0.hdslb.com/cover.jpg'


def picture(mode='RGB', size=(80, 40), fmt='JPEG', color=0, **options):
    stream = io.BytesIO()
    Image.new(mode, size, color).save(stream, fmt, **options)
    return stream.getvalue()


def request(path='/thumb?u=' + URL, send=None):
    handler = object.__new__(app.Handler)
    handler.path = path
    handler._send = send or (lambda *args: args)
    return handler._route()


class ThumbnailTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        cache = patch.object(app, 'CACHE_DIR', directory.name)
        cache.start()
        self.addCleanup(cache.stop)
        self.path = Path(app.cache_path(URL))
        self.original = picture()

    def test_simultaneous_requests_share_success_and_failure(self):
        # 一个抓取者和三个等待者都到场才放行，避免靠 sleep 猜测线程调度。
        barrier = threading.Barrier(4, timeout=5)

        class SharedFuture(Future):
            def result(self, timeout=None):
                barrier.wait()
                return super().result(timeout)

        def fetch(_):
            barrier.wait()
            if failing:
                raise OSError('offline')
            return self.original

        with patch.object(app, 'Future', SharedFuture), ThreadPoolExecutor(4) as pool, self.assertLogs(app.LOG):
            for failing in (True, False):
                with patch.object(app, 'fetch_upstream', side_effect=fetch) as upstream:
                    replies = list(pool.map(lambda _: request(), range(4)))
                    upstream.assert_called_once_with(URL)
                self.assertEqual(replies, [replies[0]] * 4)
                status, body, mime, policy = replies[0]
                self.assertEqual((status, mime), (200, 'image/jpeg'))
                if failing:
                    self.assertEqual((body, policy), (app.PLACEHOLDER, 'no-store'))
                    self.assertFalse(self.path.exists())
                else:
                    self.assertEqual((body, policy), (self.path.read_bytes(), app.CACHE_CONTROL_HIT))

    def test_waiter_timeout_leaves_shared_download_running(self):
        started, release = threading.Event(), threading.Event()

        def fetch(_):
            started.set()
            self.assertTrue(release.wait(5))
            return self.original

        with patch.object(app, 'fetch_upstream', side_effect=fetch) as upstream, ThreadPoolExecutor(1) as pool:
            first = pool.submit(request)
            try:
                self.assertTrue(started.wait(5))
                with patch.object(app, 'FETCH_TIMEOUT', 0):
                    self.assertEqual(request(), (200, app.PLACEHOLDER, 'image/jpeg', 'no-store'))
            finally:
                release.set()
            self.assertEqual(first.result(), request())
            upstream.assert_called_once_with(URL)

    def test_different_covers_fetch_in_parallel(self):
        barrier = threading.Barrier(2, timeout=5)

        def fetch(_):
            barrier.wait()
            return self.original

        with patch.object(app, 'fetch_upstream', side_effect=fetch), ThreadPoolExecutor(2) as pool:
            results = list(pool.map(app.get_thumb, [URL, URL + '?other']))
        self.assertEqual(results, [self.path.read_bytes()] * 2)

    def test_slot_released_before_sending_response(self):
        slots = threading.BoundedSemaphore(1)

        def send(*_):
            self.assertTrue(slots.acquire(blocking=False))
            slots.release()

        with patch.object(app, 'FETCH_SEM', slots), patch.object(app, 'fetch_upstream', return_value=self.original):
            request(send=send)

    def test_truncated_cache_rebuilt_then_served_without_fetch_slot(self):
        self.path.write_bytes(self.original[:-4])
        with patch.object(app, 'fetch_upstream', return_value=self.original) as fetch, self.assertLogs(app.LOG):
            thumb = app.get_thumb(URL)
            self.assertEqual(thumb, self.path.read_bytes())
            with patch.object(app, 'FETCH_SEM', threading.Semaphore(0)), patch.object(app, 'FETCH_TIMEOUT', 0):
                self.assertEqual(app.get_thumb(URL), thumb)
                self.assertIsNone(app.get_thumb(URL + '?other'))
            fetch.assert_called_once_with(URL)

    def test_tracking_pixel_is_not_cached_and_next_request_recovers(self):
        # 极端横幅缩放后也可能只剩一像素高，客户端同样无法把它当成封面。
        images = [picture(size=(1, 1), fmt='PNG'), picture(size=(2400, 2)), self.original]
        with patch.object(app, 'fetch_upstream', side_effect=images) as fetch:
            with self.assertLogs(app.LOG, 'WARNING'):
                for _ in range(2):
                    self.assertEqual(request(), (200, app.PLACEHOLDER, 'image/jpeg', 'no-store'))
                    self.assertFalse(self.path.exists())
            self.assertEqual(request(), (200, app.make_thumb(self.original), 'image/jpeg',
                                         app.CACHE_CONTROL_HIT))
            self.assertEqual(fetch.call_count, 3)

    def test_legacy_one_pixel_cache_is_rebuilt_without_decoding_valid_hits(self):
        self.path.write_bytes(picture(size=(1, 1), optimize=True))
        with patch.object(app, 'fetch_upstream', return_value=self.original) as fetch, self.assertLogs(app.LOG):
            expected = app.make_thumb(self.original)
            self.assertEqual(app.get_thumb(URL), expected)
            self.assertEqual(self.path.read_bytes(), expected)
            with patch.object(Image.Image, 'load', side_effect=AssertionError('decoded cached image')):
                self.assertEqual(app.get_thumb(URL), expected)
            fetch.assert_called_once_with(URL)

    def test_oversized_cached_image_is_rebuilt_before_immutable_response(self):
        oversized = picture(size=(app.MAX_EDGE + 1, 40))
        # JPEG 尾部追加垃圾后仍可读取图像头。文件大小也应有独立限制。
        padded = self.original + bytes(2 * 1024 * 1024) + b'\xff\xd9'
        for content in (oversized, padded):
            with self.subTest(size=len(content)):
                self.path.write_bytes(content)
                with patch.object(app, 'fetch_upstream', return_value=self.original) as fetch, self.assertLogs(app.LOG):
                    self.assertEqual(app.get_thumb(URL), app.make_thumb(self.original))
                    fetch.assert_called_once_with(URL)
                    self.assertEqual(self.path.read_bytes(), app.make_thumb(self.original))

    def test_cache_write_failure_keeps_valid_thumbnail(self):
        with patch.object(app, 'fetch_upstream', return_value=self.original), \
             patch.object(app.os, 'replace', side_effect=OSError('disk full')), self.assertLogs(app.LOG):
            status, body, _, policy = request()
        self.assertEqual((status, policy), (200, app.CACHE_CONTROL_HIT))
        self.assertEqual(body, app.make_thumb(self.original))
        self.assertFalse(list(self.path.parent.iterdir()))

    def test_missing_cache_directory_does_not_block_startup_or_recovery(self):
        cache = self.path.parent / 'new' / 'thumbs'
        with patch.object(app, 'CACHE_DIR', str(cache)), \
             patch.object(app, 'fetch_upstream', return_value=self.original) as fetch:
            with patch.object(app.os, 'makedirs', side_effect=PermissionError('read only')), \
                 patch.object(app, 'ThreadingHTTPServer') as server, \
                 patch.object(app.logging, 'basicConfig'), self.assertLogs(app.LOG):
                app.main()
                server.return_value.serve_forever.assert_called_once()
                first = app.get_thumb(URL)
            self.assertEqual(first, app.make_thumb(self.original))
            self.assertFalse(cache.exists())
            self.assertEqual(app.get_thumb(URL), first)
            self.assertEqual(Path(app.cache_path(URL)).read_bytes(), first)
            self.assertEqual(app.get_thumb(URL), first)
            self.assertEqual(fetch.call_count, 2)

    def test_partial_responses_are_not_cached_even_if_image_decodes(self):
        for status, headers in [(206, {}), (200, {'Content-Range': 'bytes 0-799/1000'}),
                                (200, {'Content-Length': 'invalid'})]:
            response = io.BytesIO(self.original)
            response.status = status
            response.headers = headers
            response.read1 = Mock(wraps=response.read1)
            with self.subTest(status=status, headers=headers), \
                 patch.object(app.urllib.request, 'urlopen', return_value=response), self.assertLogs(app.LOG):
                self.assertEqual(request(), (200, app.PLACEHOLDER, 'image/jpeg', 'no-store'))
                response.read1.assert_not_called()
                self.assertTrue(response.closed)
                self.assertFalse(self.path.exists())
        with patch.object(app, 'fetch_upstream', return_value=self.original):
            self.assertEqual(app.get_thumb(URL), app.make_thumb(self.original))
            self.assertTrue(self.path.exists())

    def test_http_error_response_is_closed_and_not_cached(self):
        stream = io.BytesIO(b'failed')
        error = urllib.error.HTTPError(URL, 503, 'unavailable', {}, stream)
        with patch.object(app.urllib.request, 'urlopen', side_effect=error), self.assertLogs(app.LOG):
            self.assertEqual(request(), (200, app.PLACEHOLDER, 'image/jpeg', 'no-store'))
        self.assertTrue(stream.closed)
        self.assertFalse(self.path.exists())

    def test_declared_and_actual_size_limits(self):
        for length, body in [('6', b''), ('5', b'ab'), (None, b'abcdef')]:
            with self.subTest(length=length), patch.object(app, 'MAX_FETCH_BYTES', 5):
                response = io.BytesIO(body)
                response.status = 200
                response.headers = {'Content-Length': length}
                response.read1 = Mock(wraps=response.read1)
                with patch.object(app.urllib.request, 'urlopen', return_value=response), self.assertRaises(ValueError):
                    app.fetch_upstream(URL)
                if length == '6':
                    response.read1.assert_not_called()
                else:
                    response.read1.assert_any_call(6)
                self.assertTrue(response.closed)

    def test_slow_response_frees_the_slot_and_allows_retry(self):
        class SlowImage(io.BytesIO):
            status = 200
            headers = {}
            elapsed = 0

            def read1(self, size):
                self.elapsed += 0.4
                return super().read1(min(32, size))

        stream = SlowImage(self.original)
        slots = threading.BoundedSemaphore(1)
        with patch.object(app, 'FETCH_SEM', slots), patch.object(app, 'FETCH_TIMEOUT', 1), \
             patch.object(app.urllib.request, 'urlopen', return_value=stream), patch.object(app, 'time') as clock:
            clock.monotonic.side_effect = lambda: stream.elapsed
            with self.assertLogs(app.LOG):
                self.assertEqual(request(), (200, app.PLACEHOLDER, 'image/jpeg', 'no-store'))
            self.assertTrue(stream.closed)
            self.assertFalse(self.path.exists())
            with patch.object(app, 'fetch_upstream', return_value=self.original):
                self.assertEqual(app.get_thumb(URL), app.make_thumb(self.original))

    def test_jpeg_dimensions_orientation_and_palette(self):
        exif = Image.Exif()
        exif[274] = 6
        for data, expected in [
            (self.original, (80, 40)),
            (picture(size=(3000, 2400), exif=exif), (480, 600)),
            (picture('P', (1000, 500), 'PNG'), (600, 300)),
            (picture('RGBA', (50, 50), 'PNG'), (50, 50)),
        ]:
            with Image.open(io.BytesIO(app.make_thumb(data))) as thumb:
                self.assertEqual((thumb.format, thumb.mode, thumb.size), ('JPEG', 'RGB', expected))
                thumb.load()

    def test_transparent_png_preserves_rgb_when_downsized(self):
        data = picture('RGBA', (1200, 600), 'PNG', (255, 255, 255, 0))
        with Image.open(io.BytesIO(app.make_thumb(data))) as thumb:
            self.assertEqual(thumb.getpixel((0, 0)), (255, 255, 255))

    def test_excess_pixels_rejected_before_resize(self):
        with patch.object(app, 'MAX_SOURCE_PIXELS', 100), patch.object(Image.Image, 'thumbnail') as resize, \
             patch.object(app, 'fetch_upstream', return_value=self.original), self.assertLogs(app.LOG):
            self.assertEqual(request(), (200, app.PLACEHOLDER, 'image/jpeg', 'no-store'))
            resize.assert_not_called()
            self.assertFalse(self.path.exists())


if __name__ == '__main__':
    unittest.main()
