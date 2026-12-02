import contextlib
from concurrent.futures import ThreadPoolExecutor
import http.client
import hashlib
import json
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

    def test_private_networks_include_hotspot_and_exclude_public_peers(self):
        for address in ('127.0.0.1', '10.0.0.2', '172.16.1.1', '192.168.100.104', '192.168.137.2'):
            self.assertTrue(pc.private_ipv4(address))
        for address in ('8.8.8.8', '0.0.0.0', '169.254.1.2', '::1', 'example.org'):
            self.assertFalse(pc.private_ipv4(address))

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
                    side_effect=lambda url, path, cancelled: shutil.copyfile(source, path)):
                session = pc.Session(app, 'https://example.org/continuous.mp4')
                session.worker.join(timeout=30)
                self.assertEqual(session.status, 'ready', session.error)
                self.assertAlmostEqual(session.segment_seconds, 6.006)
                session.width, session.height = 160, 90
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

            def download(_url, destination, cancelled):
                shutil.copyfile(fixture, destination)

            try:
                self.assertEqual(request('/v1/status', auth=False)[0], 401)
                self.assertEqual(request('/v1/status', origin=True)[0], 401)
                self.assertEqual(request('/v1/status')[0], 200)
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
                # Seek to the last segment before generating the first.
                status, last = request(path + '/2.ts')
                self.assertEqual(status, 200)
                self.assertGreater(len(last), 188)
                self.assertFalse((app.session.stream_directory / '0.ts').exists())
                self.assertEqual(request(path + '/2.ts')[1], last)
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
                # Reconstruct from the persisted library, without sending the original file again.
                status, response = request('/v1/sessions', 'POST', {'source': 'cached', 'episode': 'downloaded-fixture'})
                self.assertEqual(json.loads(response)['id'], upload_id)
                for _ in range(100):
                    if app.session.status != 'preparing': break
                    time.sleep(.02)
                self.assertEqual(app.session.status, 'ready')
                self.assertEqual(app.session.export_status, 'ready')
                self.assertEqual(request(upload_path + '/enhanced.mp4')[1], enhanced)
                self.assertEqual(request('/v1/sessions', 'POST', {**upload_body, 'resolution': '9999'})[0], 400)
            finally:
                server.shutdown()
                server.server_close()


if __name__ == '__main__':
    unittest.main()
