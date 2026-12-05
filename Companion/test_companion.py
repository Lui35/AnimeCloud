import contextlib
from concurrent.futures import ThreadPoolExecutor
import http.client
import hashlib
import json
import os
from pathlib import Path
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

import companion as pc


class CompanionTests(unittest.TestCase):
    def test_pairing_qr_page_is_local_and_preserves_credentials(self):
        pairing = 'animecloud-pc://pair?host=192.168.1.2&port=47991&fingerprint=' + 'a' * 64 + '&token=' + 'b' * 43
        with tempfile.TemporaryDirectory() as temporary:
            page = pc.pairing_page(pairing, Path(temporary) / 'pairing.html').read_text()
            self.assertIn('<svg', page)
            self.assertIn(pairing.replace('&', '&amp;'), page)
            self.assertNotIn('<script', page)
            self.assertNotIn('src="http', page)
            hotspot = pairing.replace('192.168.1.2', '192.168.137.1')
            page = pc.pairing_page(pairing, Path(temporary) / 'hotspot.html', [('Wi-Fi hotspot', '192.168.137.1', hotspot)]).read_text()
            self.assertIn('Wi-Fi hotspot: 192.168.137.1', page)
            self.assertIn(hotspot.replace('&', '&amp;'), page)

    def test_temporary_cache_cleans_old_episodes_without_other_files(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            library = root / 'library'
            old = library / ('a' * 64)
            old.mkdir(parents=True)
            (old / 'source.mp4').write_bytes(b'old')
            unrelated = library / 'notes.txt'
            unrelated.write_text('keep')
            app = pc.Companion('ffmpeg', 'ffprobe', root, software=True)
            self.assertTrue(old.exists())  # A second instance must claim its port before cleanup.
            app.clear_library()
            self.assertTrue(old.exists(), 'Recent cache must survive companion restarts')
            os.utime(old, (time.time() - pc.SESSION_TTL - 1,) * 2)
            app.clear_library()
            self.assertFalse(old.exists())
            current = library / ('b' * 64)
            current.mkdir()
            (current / 'source.ranges').write_bytes(b'current')
            app.clear_library(keep=current)
            self.assertTrue(current.exists())
            self.assertEqual(unrelated.read_text(), 'keep')
            app.remove_episode(current)
            self.assertFalse(current.exists())
            with self.assertRaises(ValueError): app.remove_episode(root)

    def test_lookahead_is_bounded_redirects_on_seek_and_stops_on_exit(self):
        with tempfile.TemporaryDirectory() as temporary:
            app = pc.Companion('ffmpeg', 'ffprobe', Path(temporary), software=True)
            session = pc.Session(app, 'upload', episode='lookahead')
            session.status, session.duration = 'ready', 600
            rendered = []
            first_started, release_first, finished = threading.Event(), threading.Event(), threading.Event()
            def render(index, exporting=False, prefetch_anchor=None):
                rendered.append(index)
                if index == 1:
                    first_started.set()
                    release_first.wait(timeout=5)
                if index == 53:
                    finished.set()
            with patch.object(session, 'segment', side_effect=render):
                session.prefetch_anchor = 0
                session.prefetch(0)
                self.assertTrue(first_started.wait(timeout=2))
                # A seek must discard sections 2/3 and warm only the new three-section window.
                with session.prefetch_condition:
                    session.prefetch_anchor = 50
                    session.prefetch_ready = False
                session.prefetch(0)  # A late old response must not reset the new seek cursor.
                self.assertEqual(session.prefetch_anchor, 50)
                session.prefetch(50)
                release_first.set()
                self.assertTrue(finished.wait(timeout=2))
                session.stop()
                self.assertEqual(rendered, [1, 51, 52, 53])
                self.assertFalse(session.prefetch_worker.is_alive())
                session.prefetch(80)
                self.assertEqual(rendered, [1, 51, 52, 53])
            self.assertTrue(session.directory.exists())
            marker = session.directory / 'last-used'
            # Recent use protects a cache even if its folder creation/modification time is old.
            os.utime(session.directory, (time.time() - pc.SESSION_TTL - 1,) * 2)
            app.clear_library()
            self.assertTrue(marker.exists())
            os.utime(marker, (time.time() - pc.SESSION_TTL - 1,) * 2)
            app.clear_library()
            self.assertFalse(session.directory.exists())

    def test_small_audio_tail_difference_uses_on_demand_copy(self):
        with tempfile.TemporaryDirectory() as temporary:
            app = pc.Companion('ffmpeg', 'ffprobe', Path(temporary), software=True)
            session = pc.Session(app, 'upload', episode='audio-tail', preloading=True)
            session.duration = 1427.766667
            session.source.write_bytes(b'fixture')
            audio = {'codec_type': 'audio', 'codec_name': 'aac', 'profile': 'LC', 'channels': 2,
                     'sample_rate': '44100', 'duration': '1427.620998', 'start_time': '0.000000'}
            streams = [{'codec_type': 'video', 'avg_frame_rate': '30/1', 'duration': str(session.duration)}, audio]
            result = subprocess.CompletedProcess([], 0, json.dumps({'streams': streams}).encode())
            with patch.object(session, 'run_metadata', return_value=result), patch.object(pc.subprocess, 'Popen', side_effect=AssertionError('Must not prepare the full episode audio')):
                session.prepare_stream()
                self.assertTrue(session.lazy_audio)
                audio['duration'] = str(session.duration - 1)
                result.stdout = json.dumps({'streams': streams}).encode()
                with self.assertRaisesRegex(ValueError, 'foreground preparation'):
                    session.prepare_stream()
            session.stop()

    def test_metadata_probe_can_be_cancelled_without_waiting_for_its_timeout(self):
        with tempfile.TemporaryDirectory() as temporary:
            app = pc.Companion('ffmpeg', 'ffprobe', Path(temporary), software=True)
            session = pc.Session(app, 'upload', episode='cancel-metadata')
            errors = []
            def probe():
                try:
                    session.run_metadata([sys.executable, '-c', 'import time; time.sleep(30)'])
                except ValueError as error:
                    errors.append(str(error))
            session.worker = threading.Thread(target=probe)
            session.worker.start()
            for _ in range(100):
                if session.process is not None: break
                time.sleep(.01)
            self.assertIsNotNone(session.process)
            started = time.monotonic()
            session.stop()
            self.assertLess(time.monotonic() - started, 4)
            self.assertFalse(session.worker.is_alive())
            self.assertEqual(errors, ['Session stopped.'])

    def test_background_source_cache_budget_can_be_released_on_promotion(self):
        import io
        from types import SimpleNamespace
        payload = b'xxxxftyp' + b'x' * (pc.SourceCache.block_size * 5 - 8)
        calls = []
        @contextlib.contextmanager
        def request(url, headers):
            start, end = map(int, headers['Range'].removeprefix('bytes=').split('-'))
            calls.append((start, end))
            response = SimpleNamespace(status=206, read=io.BytesIO(payload[start:end+1]).read,
                getheader=lambda key, default=None: {'Content-Range': f'bytes {start}-{end}/{len(payload)}', 'ETag': '"fixture"'}.get(key, default))
            yield response, url, SimpleNamespace(sock=None)
        with tempfile.TemporaryDirectory() as temporary:
            cache = pc.SourceCache('https://example.org/video.mp4', Path(temporary), threading.Event(), request,
                pc.LOGGER, lambda needed: None, fetch_limit=pc.SourceCache.block_size * 2)
            try:
                cache.block(0)
                cache.block(1)
                count = len(calls)
                with self.assertRaisesRegex(ValueError, 'byte limit'):
                    cache.block(2)
                self.assertEqual(len(calls), count)
                cache.fetch_limit = None
                self.assertEqual(cache.block(2), payload[2*cache.block_size:3*cache.block_size])
            finally:
                cache.close()

    def test_active_and_preloaded_sessions_expire_without_touching_live_work(self):
        with tempfile.TemporaryDirectory() as temporary:
            app = pc.Companion('ffmpeg', 'ffprobe', Path(temporary), software=True)
            current = pc.Session(app, 'upload', episode='current-idle')
            warm = pc.Session(app, 'upload', episode='next-idle', preloading=True)
            app.session, app.preloaded = current, warm
            warm.touched -= pc.SESSION_TTL + 1
            app.expire_sessions()
            self.assertIs(app.session, current)
            self.assertTrue(current.directory.exists())
            self.assertIsNone(app.preloaded)
            self.assertFalse(warm.directory.exists())
            warm = pc.Session(app, 'upload', episode='next-idle-again', preloading=True)
            app.preloaded = warm
            current.touched -= pc.SESSION_TTL + 1
            app.expire_sessions()
            self.assertIsNone(app.session)
            self.assertIsNone(app.preloaded)
            self.assertFalse(current.directory.exists())
            self.assertFalse(warm.directory.exists())

    def test_intro_warming_yields_to_playback_and_kills_timed_out_work(self):
        with tempfile.TemporaryDirectory() as temporary:
            app = pc.Companion('ffmpeg', 'ffprobe', Path(temporary), software=True)
            session = pc.Session(app, 'upload', episode='intro-priority')
            session.status, session.duration = 'ready', 60
            session.source.write_bytes(b'fixture')
            self.assertFalse(session.warm_has_headroom())
            with self.assertRaises(pc.WarmBusy): session.segment(7, warming=True)
            session.prefetch_anchor, session.prefetch_ready = 0, True
            (session.stream_directory / '1.ts').write_bytes(b'cached')
            with self.assertRaises(pc.WarmBusy): session.segment(7, warming=True)
            (session.stream_directory / '2.ts').write_bytes(b'cached')
            self.assertTrue(session.warm_has_headroom(), 'Intro warming must not wait for the rolling third section')
            original_popen = subprocess.Popen
            processes = []
            def popen(*args, **kwargs):
                process = original_popen(*args, **kwargs)
                processes.append(process)
                return process
            with patch.object(pc, 'WARM_SECONDS', .02), patch.object(pc, 'segment_command',
                    return_value=[sys.executable, '-c', 'import time; time.sleep(30)']), patch.object(pc.subprocess, 'Popen', side_effect=popen):
                with self.assertRaises(pc.WarmBusy): session.segment(7, warming=True)
            self.assertTrue(processes)
            self.assertTrue(all(process.poll() is not None for process in processes))
            self.assertEqual(session.prefetch_anchor, 0, 'Intro warming must not redirect ordinary look-ahead')
            self.assertFalse((session.stream_directory / '7.ts').exists())
            session.stop()

    def test_metadata_failure_logs_stderr_without_private_links(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            app = pc.Companion('ffmpeg', 'ffprobe', root, software=True)
            error = subprocess.CalledProcessError(1, ['ffprobe'], stderr=b'Permission denied https://example.org/private.mp4?token=secret')
            def download(_url, destination, cancelled, progress=None): destination.write_bytes(b'fixture')
            with patch.object(app, 'check_space'), patch.object(pc, 'download_source', side_effect=download), patch.object(pc, 'probe', side_effect=error), self.assertLogs(pc.LOGGER, level='ERROR') as logs:
                session = pc.Session(app, 'https://example.org/private.mp4')
                session.worker.join(timeout=5)
            self.assertEqual(session.status, 'failed')
            self.assertIn('Permission denied', '\n'.join(logs.output))
            self.assertNotIn('secret', '\n'.join(logs.output))
            session.stop(keep_cache=False)
            self.assertFalse(session.directory.exists())

    def test_private_networks_include_hotspot_and_exclude_public_peers(self):
        for address in ('127.0.0.1', '10.0.0.2', '172.16.1.1', '192.168.100.104', '192.168.137.2'):
            self.assertTrue(pc.private_ipv4(address))
        for address in ('8.8.8.8', '0.0.0.0', '169.254.1.2', '::1', 'example.org'):
            self.assertFalse(pc.private_ipv4(address))

    def test_pairing_identity_survives_restarts_and_reset_revokes_it(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary) / 'pairing'
            first = pc.saved_identity(root)
            original_key = first[1].read_bytes()
            second = pc.saved_identity(root)
            self.assertEqual(first[2:], second[2:])
            self.assertEqual(second[1].read_bytes(), original_key)
            reset = pc.saved_identity(root, reset=True)
            self.assertNotEqual(first[2], reset[2])
            self.assertNotEqual(first[3], reset[3])

    def test_log_redacts_links_and_credentials_and_persists(self):
        import io
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            with patch('sys.stdout', new=io.StringIO()) as console:
                pc.configure_logging(root)
                pc.LOGGER.error('%s', pc.safe_error(ValueError('https://example.org/private.mp4?token=secret bearer abcdef')))
                for handler in pc.LOGGER.handlers:
                    handler.flush()
                logged = (root / 'companion.log').read_text()
                self.assertIn('[private link]', logged)
                self.assertIn('[credential]', console.getvalue())
                self.assertNotIn('secret', logged)
                self.assertNotIn('abcdef', logged)
                for handler in pc.LOGGER.handlers[:]:
                    handler.close()
                    pc.LOGGER.removeHandler(handler)

    def test_source_cache_fetches_only_requested_ranges_and_reuses_them(self):
        import io
        from types import SimpleNamespace
        payload = b'\0\0\0\x18ftyp' + b'x' * (9 * 1024 ** 2)
        requests = []
        class Response:
            status = 206
            def __init__(self, start, end):
                self.body = io.BytesIO(payload[start:end + 1])
                self.headers = {'Content-Range': f'bytes {start}-{end}/{len(payload)}', 'ETag': '"fixed"'}
            def getheader(self, name, default=None): return self.headers.get(name, default)
            def read(self, amount): return self.body.read(amount)
        @contextlib.contextmanager
        def request(url, headers):
            start, end = map(int, headers['Range'][6:].split('-'))
            requests.append((start, end))
            yield Response(start, end), url, SimpleNamespace(sock=None)
        with tempfile.TemporaryDirectory() as temporary:
            folder = Path(temporary)
            stopped = threading.Event()
            cache = pc.SourceCache('https://example.org/source.mp4', folder, stopped, request, pc.LOGGER, lambda n: None)
            try:
                self.assertEqual(cache.block(0), payload[:cache.block_size])
                self.assertLess(sum(end - start + 1 for start, end in requests), len(payload))
                self.assertFalse((folder / 'source.mp4').exists())
                from urllib.request import Request, urlopen
                end = 4 * cache.block_size - 1
                with urlopen(Request(cache.url, headers={'Range': f'bytes=0-{end}'}), timeout=10) as response:
                    self.assertEqual(response.status, 206)
                    self.assertEqual(response.read(), payload[:end + 1])
                self.assertLess(sum(b - a + 1 for a, b in requests), len(payload))
            finally: cache.close()
            previous = len(requests)
            cache = pc.SourceCache('https://example.org/source.mp4', folder, stopped, request, pc.LOGGER, lambda n: None)
            try:
                self.assertEqual(cache.block(0), payload[:cache.block_size])
                self.assertEqual(len(requests), previous + 1)  # Only the source validation header was fetched again.
                for index in range(cache.count): cache.block(index)
                self.assertEqual((folder / 'source.mp4').read_bytes(), payload)
                stopped.set()
                with self.assertRaisesRegex(ValueError, 'stopped'): cache.block(0)
            finally: cache.close()

    def test_truncated_nonrange_downloads_fail(self):
        import io
        class Response:
            status = 200
            def __init__(self): self.body = io.BytesIO(b'\0\0\0\x18ftyp' + b'x' * 1024)
            def getheader(self, name): return '9000' if name == 'Content-Length' else None
            def read(self, amount): return self.body.read(amount)
        @contextlib.contextmanager
        def request(*args): yield Response(), 'https://example.org/source.mp4', None
        with tempfile.TemporaryDirectory() as temporary, patch.object(pc, 'source_request', request):
            with self.assertRaisesRegex(ValueError, 'ended early'):
                pc.download_source('https://example.org/source.mp4', Path(temporary) / 'source.mp4', threading.Event())

    def test_source_policy_and_dns_pinning(self):
        for source in ('file:///etc/passwd', 'http://example.org/video.mp4',
                       'https://user:password@example.org/video.mp4', 'https://example.org:8080/video.mp4'):
            with self.assertRaises(ValueError):
                pc.public_source(source)
        for ip in ('127.0.0.1', '192.168.1.1', '169.254.169.254', '::1', '224.0.0.1'):
            with patch('socket.getaddrinfo', return_value=[(socket.AF_INET, 1, 6, '', (ip, 443))]):
                with self.assertRaises(ValueError):
                    pc.public_source('https://example.org/video.mp4')
        with patch('socket.getaddrinfo', return_value=[(socket.AF_INET, 1, 6, '', ('93.184.215.14', 443))]):
            parts, address = pc.public_source('https://example.org/video.mp4')
            self.assertEqual(address, '93.184.215.14')
            self.assertEqual(parts.hostname, 'example.org')

    def test_ffmpeg_receives_local_input_and_fixed_shader_only(self):
        command = pc.segment_command('ffmpeg', Path('/tmp/a file.mp4'), Path('/tmp/chunk.ts'),
                                     3, 6, 1920, 1080, False)
        self.assertIn('h264_nvenc', command)
        self.assertEqual(command[command.index('-ss') + 1], '18')
        self.assertEqual(command[command.index('-protocol_whitelist') + 1], 'file')
        self.assertIn('custom_shader_path=anime4k.glsl', command[command.index('-vf') + 1])
        self.assertIn(str(Path('/tmp/a file.mp4')), command)
        proxy = 'http://127.0.0.1:47999/' + 'a' * 32 + '/source.mp4'
        self.assertIn('http,tcp', pc.input_options(proxy))
        for invalid in ('https://example.org/video.mp4', 'http://169.254.169.254/source.mp4', 'http://127.0.0.1:47999/other.mp4'):
            with self.assertRaises(ValueError): pc.input_options(invalid)

    def test_three_output_profiles_keep_aahq_and_correct_encoder_budgets(self):
        for height, width, target, maximum in ((1080, 1920, '12M', '20M'), (1440, 2560, '18M', '30M'), (2160, 3840, '24M', '40M')):
            command = pc.segment_command('ffmpeg', Path('source.mp4'), Path('section.ts'), 0, 6, width, height, False)
            self.assertEqual(command[command.index('-b:v') + 1], target)
            self.assertEqual(command[command.index('-maxrate') + 1], maximum)
            self.assertIn('custom_shader_path=anime4k.glsl', command[command.index('-vf') + 1])
            self.assertEqual(command[command.index('-cq') + 1], '17')
        self.assertEqual(pc.output_profile(3840, 1600), pc.OUTPUT_PROFILES[2160])
        self.assertEqual(pc.output_profile(2560, 1066), pc.OUTPUT_PROFILES[1440])

    def test_full_aahq_chain_is_packaged_in_official_order(self):
        with tempfile.TemporaryDirectory() as temporary:
            pc.write_shader(Path(temporary))
            shader = (Path(temporary) / 'anime4k.glsl').read_text()
            self.assertEqual(len(pc.AA_HQ_SHADERS), 7)
            self.assertTrue('Restore-CNN-(VL)' in shader)
            self.assertTrue('Upscale-CNN-x2-(VL)' in shader)
            self.assertLess(shader.index('Restore-CNN-(VL)'), shader.index('Upscale-CNN-x2-(VL)'))

    @unittest.skipUnless(shutil.which('ffmpeg') and shutil.which('ffprobe'), 'FFmpeg required')
    def test_audio_and_fractional_frame_timestamps_are_continuous(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / 'source.mp4'
            subprocess.run(['ffmpeg', '-v', 'error', '-y', '-f', 'lavfi', '-i',
                            'testsrc2=size=160x90:rate=24000/1001', '-f', 'lavfi', '-i',
                            'sine=frequency=440:sample_rate=44100', '-t', '18', '-c:v', 'libx264',
                            '-preset', 'ultrafast', '-c:a', 'aac', str(source)], capture_output=True, check=True)
            app = pc.Companion('ffmpeg', 'ffprobe', root, software=True)
            with patch.object(app, 'check_space'), patch.object(pc, 'download_source',
                    side_effect=lambda url, path, cancelled, progress=None: shutil.copyfile(source, path)):
                session = pc.Session(app, 'https://example.org/continuous.mp4')
                session.worker.join(timeout=30)
                self.assertEqual(session.status, 'ready', session.error)
                self.assertAlmostEqual(session.segment_seconds, 6.006)
                session.width, session.height = 160, 90
                # Independently sliced AAC must retain the continuous stream's exact frame sequence.
                window_packets = []
                for index in range(3):
                    target = root / f'window-{index}.ts'
                    subprocess.run(pc.audio_window_command('ffmpeg', session.source, target, index,
                        session.segment_seconds, session.duration), capture_output=True, check=True)
                    result = subprocess.run(['ffprobe', '-v', 'error', '-select_streams', 'a', '-show_packets',
                        '-show_data_hash', 'sha256', '-show_entries', 'packet=pts_time,duration_time,data_hash', '-of', 'json', str(target)], capture_output=True, check=True)
                    window_packets.extend(json.loads(result.stdout)['packets'])
                reference_packets = []
                for audio_file in sorted((session.stream_directory / 'audio').glob('*.ts'), key=lambda p: int(p.stem)):
                    result = subprocess.run(['ffprobe', '-v', 'error', '-select_streams', 'a', '-show_packets',
                        '-show_data_hash', 'sha256', '-show_entries', 'packet=pts_time,duration_time,data_hash', '-of', 'json',
                        str(audio_file)], capture_output=True, check=True)
                    reference_packets.extend(json.loads(result.stdout)['packets'])
                self.assertEqual([p['data_hash'] for p in window_packets], [p['data_hash'] for p in reference_packets[:len(window_packets)]])
                self.assertLessEqual(len(reference_packets) - len(window_packets), 1)
                for actual, expected in zip(window_packets, reference_packets):
                    self.assertAlmostEqual(float(actual['pts_time']), float(expected['pts_time']), delta=2/90000)
                # Simulate an old library: the source is reusable, obsolete stream chunks are not.
                (session.directory / '0.ts').write_bytes(b'old broken audio')
                for index in (2, 0, 1):
                    session.segment(index)
                cached_bytes = session.segment(0)
                # Cached seeking must not wait behind an unrelated render/export.
                with ThreadPoolExecutor(max_workers=1) as executor:
                    with session.lock, app.render_lock:
                        cached = executor.submit(session.segment, 0)
                        self.assertEqual(cached.result(timeout=1), cached_bytes)
                served = [session.segment(i) for i in range(3)]
                counters = {}
                for data in served:
                    self.assertEqual(pc.continuous_transport_stream(data), data)
                    for offset in range(0, len(data), 188):
                        self.assertEqual(data[offset], 0x47)
                        pid = ((data[offset + 1] & 31) << 8) | data[offset + 2]
                        if pid == 8191: continue
                        counter = data[offset + 3] & 15
                        payload = bool(data[offset + 3] & 0x10)
                        if pid in counters:
                            self.assertEqual(counter, (counters[pid] + payload) % 16, f'PID {pid} continuity')
                        counters[pid] = counter
                for i, data in enumerate(served):
                    fixed = root / f'served-{i}.ts'
                    fixed.write_bytes(data)
                    def packets(file):
                        result = subprocess.run(['ffprobe', '-v', 'error', '-show_packets', '-show_data_hash', 'sha256',
                            '-show_entries', 'packet=codec_type,pts,dts,duration,data_hash', '-of', 'json', str(file)],
                            capture_output=True, check=True)
                        return json.loads(result.stdout)['packets']
                    self.assertEqual(packets(fixed), packets(session.stream_directory / f'{i}.ts'))
                previous = {}
                for index in range(3):
                    result = subprocess.run(['ffprobe', '-v', 'error', '-show_packets', '-show_entries',
                        'packet=codec_type,pts_time,duration_time', '-of', 'json',
                        str(session.stream_directory / f'{index}.ts')], capture_output=True, check=True)
                    packets = json.loads(result.stdout)['packets']
                    for kind, tolerance in (('audio', 1/48000), ('video', 1/90000)):
                        track = [p for p in packets if p['codec_type'] == kind]
                        if kind in previous:
                            end = float(previous[kind]['pts_time']) + float(previous[kind]['duration_time'])
                            self.assertAlmostEqual(float(track[0]['pts_time']), end, delta=tolerance)
                        previous[kind] = track[-1]
                self.assertEqual(session.playlist().count(b'#EXTINF:'), 3)
                self.assertNotIn(b'DISCONTINUITY', session.playlist())
                # Whole-stream decoding catches repeated AAC encoder padding as excess samples.
                joined = root / 'joined.ts'
                joined.write_bytes(b''.join(served))
                pcm = subprocess.run(['ffmpeg', '-v', 'error', '-i', str(joined), '-vn', '-ac', '1',
                                      '-f', 'f32le', '-'], capture_output=True, check=True).stdout
                reference = subprocess.run(['ffmpeg', '-v', 'error', '-i', str(session.stream_directory / 'audio/index.m3u8'),
                                            '-ac', '1', '-f', 'f32le', '-'], capture_output=True, check=True).stdout
                self.assertEqual(pcm, reference[:len(pcm)])
                # AAC can place its final padding frame just beyond the video duration.
                self.assertLessEqual(len(reference) - len(pcm), 1024 * 4)
                session.stop()

    @unittest.skipUnless(shutil.which('ffmpeg') and shutil.which('ffprobe'), 'FFmpeg required')
    def test_authenticated_tls_stream_seek_cache_and_cleanup(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fixture = root / 'fixture.mp4'
            subprocess.run(['ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=320x180:rate=24',
                            '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000', '-t', '14',
                            '-c:v', 'libx264', '-preset', 'ultrafast', '-c:a', 'aac', str(fixture)],
                           check=True, capture_output=True)
            space = patch.object(pc.Companion, 'check_space')
            space.start()
            self.addCleanup(space.stop)
            app = pc.Companion(shutil.which('ffmpeg'), shutil.which('ffprobe'), root, software=True)
            cert, key, fingerprint = pc.certificate(root)
            self.assertEqual(len(fingerprint), 64)
            server = pc.ThreadingHTTPServer(('127.0.0.1', 0), pc.Handler)
            server.app = app
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(cert, key)
            server.socket = context.wrap_socket(server.socket, server_side=True)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()

            def request(path, method='GET', body=None, auth=True, origin=False):
                context = ssl.create_default_context(cafile=str(cert))
                context.check_hostname = False  # Fixture certificate: trust its exact cert.
                with contextlib.closing(http.client.HTTPSConnection('127.0.0.1', server.server_port, context=context, timeout=90)) as connection:
                    headers = {'Authorization': 'Bearer ' + app.token} if auth else {}
                    if origin:
                        headers['Origin'] = 'https://untrusted.example'
                    connection.request(method, path, body if isinstance(body, bytes) else json.dumps(body) if body is not None else None, headers)
                    response = connection.getresponse()
                    return response.status, response.read()

            def download(_url, destination, cancelled, progress=None):
                shutil.copyfile(fixture, destination)

            try:
                diagnostic = {'session': 'a' * 64, 'event': 'failure', 'position': '1261.26', 'duration': '1441.27',
                    'domain': 'NSURLErrorDomain', 'code': '-1005', 'detail': 'https://example.org/private.mp4?token=secret Bearer hidden'}
                self.assertEqual(request('/v1/diagnostics/playback', 'POST', diagnostic, auth=False)[0], 401)
                self.assertEqual(request('/v1/diagnostics/playback', 'POST', diagnostic, origin=True)[0], 401)
                with self.assertLogs(pc.LOGGER, level='WARNING') as logs:
                    self.assertEqual(request('/v1/diagnostics/playback', 'POST', diagnostic)[0], 200)
                self.assertIn('1261.26s', '\n'.join(logs.output))
                self.assertNotIn('private.mp4', '\n'.join(logs.output))
                self.assertNotIn('secret', '\n'.join(logs.output))
                self.assertNotIn('hidden', '\n'.join(logs.output))
                self.assertEqual(request('/v1/diagnostics/playback', 'POST', {**diagnostic, 'position': 'NaN'})[0], 400)
                self.assertEqual(request('/v1/diagnostics/playback', 'POST', {**diagnostic, 'detail': 'x' * 601})[0], 400)
                self.assertEqual(request('/v1/status', auth=False)[0], 401)
                self.assertEqual(request('/v1/status', origin=True)[0], 401)
                self.assertEqual(request('/v1/status')[0], 200)
                capabilities = json.loads(request('/v1/status')[1])
                self.assertEqual(capabilities['outputResolutions'], [1080, 1440, 2160])
                self.assertTrue(capabilities['connectionBenchmark'])
                benchmark = '/v1/benchmark/bytes/524288'
                self.assertEqual(request(benchmark, auth=False)[0], 401)
                self.assertEqual(request(benchmark, origin=True)[0], 401)
                status, sample = request(benchmark)
                self.assertEqual(status, 200)
                self.assertEqual(len(sample), 524288)
                self.assertEqual(sample, app.benchmark_payload)
                self.assertIsNone(app.session)
                self.assertFalse(any(app.library.iterdir()))
                self.assertEqual(request('/v1/benchmark/bytes/16777217')[0], 400)
                with app.benchmark_lock:
                    self.assertEqual(request(benchmark)[0], 409)

                self.assertEqual(request('/v1/sessions', 'POST', {'source': 'file:///etc/passwd'})[0], 400)
                with patch.object(pc, 'public_source'), patch.object(pc, 'download_source', side_effect=download):
                    status, response = request('/v1/sessions', 'POST', {'source': 'https://example.org/video.mp4', 'episode': 'seek-retry-fixture'})
                    self.assertEqual(status, 201)
                    session_id = json.loads(response)['id']
                    for _ in range(100):
                        if app.session.status != 'preparing':
                            break
                        time.sleep(.05)
                self.assertEqual(app.session.status, 'ready', app.session.error)
                path = '/v1/sessions/' + session_id
                status, playlist = request(path + '/index.m3u8')
                self.assertEqual(status, 200)
                self.assertIn(b'#EXT-X-ENDLIST', playlist)
                self.assertNotIn(b'#EXT-X-DISCONTINUITY', playlist)
                self.assertIn(b'#EXTINF:2.000000,', playlist)
                self.assertTrue(capabilities['introSeekPreparation'])
                self.assertEqual(request(path + '/intro/2.ts')[0], 202)
                self.assertIsNone(app.session.prefetch_anchor)
                # Seek to the last segment before generating the first.
                status, last = request(path + '/2.ts')
                self.assertEqual(status, 200)
                self.assertGreater(len(last), 188)
                self.assertFalse((app.session.stream_directory / '0.ts').exists())
                self.assertEqual(request(path + '/2.ts')[1], last)
                anchor = app.session.prefetch_anchor
                self.assertEqual(request(path + '/intro/2.ts')[1], last)
                self.assertEqual(app.session.prefetch_anchor, anchor)

                status, first = request(path + '/0.ts')
                self.assertEqual(status, 200)
                chunk = root / 'check.ts'
                chunk.write_bytes(first)
                info = subprocess.run(['ffprobe', '-v', 'error', '-show_streams', '-of', 'json', str(chunk)],
                                      capture_output=True, check=True)
                streams = json.loads(info.stdout)['streams']
                self.assertEqual({s['codec_name'] for s in streams}, {'h264', 'aac'})
                self.assertEqual(next(s for s in streams if s['codec_type'] == 'video')['width'], 1920)
                self.assertEqual(request(path + '/999.ts')[0], 422)
                # Preparing the next episode never replaces the currently watched session.
                warm_episode = 'next-preload-fixture'
                warm_identity = warm_episode + ':1080:aahq-v1:True'
                warm_directory = app.library / hashlib.sha256(warm_identity.encode()).hexdigest()
                warm_directory.mkdir()
                shutil.copyfile(fixture, warm_directory / 'source.mp4')
                warm_body = {'source': 'https://example.org/next.mp4', 'episode': warm_episode, 'resolution': '1080'}
                self.assertEqual(request('/v1/sessions/' + 'f' * 64 + '/preload', 'POST', warm_body)[0], 409)
                current = app.session
                self.assertEqual(request(path + '/preload', 'POST', warm_body)[0], 202)
                warm = app.preloaded
                for _ in range(300):
                    if warm.status != 'preparing': break
                    time.sleep(.02)
                self.assertEqual(warm.status, 'ready', warm.error)
                self.assertIs(app.session, current)
                self.assertFalse(list(warm.stream_directory.glob('*.ts')), 'Preload must not use the GPU')
                self.assertEqual(request(path + '/preload', 'POST', warm_body)[0], 200)
                self.assertIs(app.preloaded, warm)
                # Ordinary close cancels both; advancing preserves only the bounded next slot.
                self.assertEqual(request(path, 'DELETE')[0], 200)
                self.assertTrue(warm.cancelled.is_set())
                self.assertIsNone(app.preloaded)
                body = {'source': 'cached', 'episode': 'seek-retry-fixture', 'playback': 'd' * 32}
                current_id = json.loads(request('/v1/sessions', 'POST', body)[1])['id']
                path = '/v1/sessions/' + current_id
                for _ in range(300):
                    if app.session.status != 'preparing': break
                    time.sleep(.02)
                self.assertEqual(request(path + '/preload', 'POST', warm_body)[0], 202)
                warm = app.preloaded
                for _ in range(300):
                    if warm.status != 'preparing': break
                    time.sleep(.02)
                self.assertEqual(warm.status, 'ready', warm.error)
                self.assertEqual(request(path, 'DELETE', {'keepPreload': 'true'})[0], 200)
                self.assertIs(app.preloaded, warm)
                promoted = json.loads(request('/v1/sessions', 'POST', {'source': 'cached', 'episode': warm_episode, 'playback': 'e' * 32})[1])
                self.assertEqual(promoted['status'], 'ready')
                self.assertIs(app.session, warm)
                self.assertIsNone(app.preloaded)
                self.assertNotEqual(promoted['id'], current_id)
                self.assertEqual(request(path, 'DELETE')[0], 404)
                # A quick reopen must wait for the old session's file writers to stop.
                closing = app.session
                entered, released = threading.Event(), threading.Event()
                original_stop = closing.stop
                def delayed_stop(*args, **kwargs):
                    entered.set()
                    released.wait(timeout=3)
                    original_stop(*args, **kwargs)
                with patch.object(closing, 'stop', side_effect=delayed_stop), ThreadPoolExecutor(max_workers=2) as executor:
                    closing_request = executor.submit(request, '/v1/sessions/' + closing.id, 'DELETE')
                    self.assertTrue(entered.wait(timeout=2))
                    reopening = executor.submit(request, '/v1/sessions', 'POST', {'source': 'cached', 'episode': warm_episode, 'playback': 'f' * 32})
                    try:
                        time.sleep(.1)
                        self.assertFalse(reopening.done(), 'Reopen must not race old file writers')
                    finally:
                        released.set()
                    self.assertEqual(closing_request.result(timeout=5)[0], 200)
                    self.assertEqual(reopening.result(timeout=5)[0], 201)
                # A delayed close from an old player must not stop a reopened copy of the same episode.
                body = {'source': 'cached', 'episode': 'seek-retry-fixture', 'playback': 'a' * 32}
                first_id = json.loads(request('/v1/sessions', 'POST', body)[1])['id']
                body['playback'] = 'b' * 32
                second_id = json.loads(request('/v1/sessions', 'POST', body)[1])['id']
                self.assertNotEqual(first_id, second_id)
                self.assertEqual(request('/v1/sessions/' + first_id, 'DELETE')[0], 404)
                self.assertEqual(request('/v1/sessions/' + second_id)[0], 200)
                path = '/v1/sessions/' + second_id
                directory = app.session.directory
                self.assertEqual(request(path, 'DELETE')[0], 200)
                self.assertTrue(directory.exists())
                self.assertEqual(request(path + '/0.ts')[0], 404)
                # Reopening gets a fresh session identity and reuses the completed source/sections.
                reopened = json.loads(request('/v1/sessions', 'POST', body)[1])['id']
                self.assertTrue(directory.exists())
                self.assertEqual(request('/v1/sessions/' + reopened, 'DELETE')[0], 200)
                app.clear_library()
                self.assertTrue(directory.exists())
                os.utime(directory / 'last-used', (time.time() - pc.SESSION_TTL - 1,) * 2)
                app.clear_library()
                self.assertFalse(directory.exists())
                # Upload a downloaded episode, reject corruption, render an offline MP4, and reuse it.
                data = fixture.read_bytes()
                self.assertEqual(json.loads(request('/v1/sessions', 'POST', {'source': 'cached', 'episode': 'missing-fixture'})[1])['status'], 'missing')
                upload_body = {'source': 'upload', 'episode': 'downloaded-fixture', 'resolution': '1080',
                               'sha256': hashlib.sha256(data).hexdigest()}
                status, response = request('/v1/sessions', 'POST', upload_body)
                self.assertEqual(status, 201)
                upload_id = json.loads(response)['id']
                upload_path = '/v1/sessions/' + upload_id
                self.assertEqual(request(upload_path + '/source', 'PUT', b'corrupt')[0], 422)
                self.assertFalse((app.session.directory / 'source.mp4').exists())
                self.assertEqual(request(upload_path + '/source', 'PUT', b'unauthorized', auth=False)[0], 401)
                self.assertEqual(request(upload_path + '/source', 'PUT', data)[0], 200)
                self.assertTrue(json.loads(request('/v1/status')[1])['cancellableExports'])
                # A real long-running encoder process must end when the authenticated phone cancels.
                partial = app.session.directory / 'enhanced.partial'
                slow = [sys.executable, '-c',
                        'import sys,time;from pathlib import Path;Path(sys.argv[1]).write_bytes(b"partial");time.sleep(60)', str(partial)]
                with patch.object(pc, 'export_command', return_value=slow):
                    self.assertEqual(request(upload_path + '/export', 'POST', {'reuseSegments': 'false'})[0], 202)
                    for _ in range(100):
                        if app.session.export_process is not None: break
                        time.sleep(.02)
                    process = app.session.export_process
                    self.assertIsNotNone(process)
                    self.assertEqual(request(upload_path + '/export/cancel', 'POST', auth=False)[0], 401)
                    started = time.monotonic()
                    self.assertEqual(request(upload_path + '/export/cancel', 'POST')[0], 200)
                    self.assertLess(time.monotonic() - started, 8)
                    self.assertIsNotNone(process.poll())
                    self.assertEqual(app.session.export_status, 'cancelled')
                    self.assertFalse(partial.exists())
                    self.assertEqual(app.session.source.read_bytes(), data)
                    self.assertEqual(request(upload_path + '/export/cancel', 'POST')[0], 200)
                    self.assertEqual(request(upload_path + '/index.m3u8')[0], 200)
                    # If the phone vanishes, stop the export after its status-poll lease expires.
                    self.assertEqual(request(upload_path + '/export', 'POST', {'reuseSegments': 'false'})[0], 202)
                    for _ in range(100):
                        if app.session.export_process is not None: break
                        time.sleep(.02)
                    abandoned = app.session.export_process
                    self.assertIsNotNone(abandoned)
                    app.session.export_touched = time.monotonic() - pc.EXPORT_LEASE_SECONDS - 1
                    app.session.export_worker.join(timeout=5)
                    self.assertEqual(app.session.export_status, 'cancelled')
                    self.assertIsNotNone(abandoned.poll())
                    self.assertFalse(partial.exists())
                self.assertEqual(request(upload_path + '/export', 'POST', {'reuseSegments': 'false'})[0], 202)
                for _ in range(600):
                    result = json.loads(request(upload_path)[1])
                    if result['exportStatus'] != 'rendering':
                        break
                    time.sleep(.05)
                self.assertEqual(result['exportStatus'], 'ready', result.get('exportError'))
                status, enhanced = request(upload_path + '/enhanced.mp4')
                self.assertEqual(status, 200)
                file = root / 'enhanced-check.mp4'
                file.write_bytes(enhanced)
                duration, width, height = pc.probe(app.ffprobe, file)
                self.assertAlmostEqual(duration, 14, delta=.25)
                self.assertEqual((width, height), (1920, 1080))
                self.assertEqual(request(upload_path, 'DELETE')[0], 200)
                # Phone copies survive; completed PC files remain during the idle grace period.
                self.assertTrue(file.exists())
                cached = json.loads(request('/v1/sessions', 'POST', {'source': 'cached', 'episode': 'downloaded-fixture'})[1])
                self.assertNotEqual(cached['status'], 'missing')
                # Leaving during an export stops its process but retains completed working files.
                status, response = request('/v1/sessions', 'POST', {**upload_body, 'episode': 'closing-fixture'})
                closing_path = '/v1/sessions/' + json.loads(response)['id']
                self.assertEqual(request(closing_path + '/source', 'PUT', data)[0], 200)
                closing_directory = app.session.directory
                slow[-1] = str(closing_directory / 'enhanced.partial')
                with patch.object(pc, 'export_command', return_value=slow):
                    self.assertEqual(request(closing_path + '/export', 'POST', {'reuseSegments': 'false'})[0], 202)
                    for _ in range(100):
                        if app.session.export_process is not None: break
                        time.sleep(.02)
                    closing_process = app.session.export_process
                    self.assertIsNotNone(closing_process)
                    self.assertEqual(request(closing_path, 'DELETE')[0], 200)
                    self.assertIsNotNone(closing_process.poll())
                    self.assertTrue(closing_directory.exists())
                    self.assertFalse((closing_directory / 'enhanced.partial').exists())
                self.assertEqual(request('/v1/sessions', 'POST', {**upload_body, 'resolution': '9999'})[0], 400)
            finally:
                server.shutdown()
                server.server_close()


if __name__ == '__main__':
    unittest.main()
