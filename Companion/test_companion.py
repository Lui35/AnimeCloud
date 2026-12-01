import contextlib
import http.client
import hashlib
import json
from pathlib import Path
import shutil
import socket
import ssl
import subprocess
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
        self.assertIn('/tmp/a file.mp4', command)

    def test_full_aahq_chain_is_packaged_in_official_order(self):
        with tempfile.TemporaryDirectory() as temporary:
            pc.write_shader(Path(temporary))
            shader = (Path(temporary) / 'anime4k.glsl').read_text()
            self.assertEqual(len(pc.AA_HQ_SHADERS), 7)
            self.assertTrue('Restore-CNN-(VL)' in shader)
            self.assertTrue('Upscale-CNN-x2-(VL)' in shader)
            self.assertLess(shader.index('Restore-CNN-(VL)'), shader.index('Upscale-CNN-x2-(VL)'))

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
                    status, response = request('/v1/sessions', 'POST', {'source': 'https://example.org/video.mp4'})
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
                self.assertIn(b'#EXTINF:2.000000,', playlist)
                # Seek to the last segment before generating the first.
                status, last = request(path + '/2.ts')
                self.assertEqual(status, 200)
                self.assertGreater(len(last), 188)
                self.assertFalse((app.session.directory / '0.ts').exists())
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
                self.assertEqual(request(upload_path + '/export', 'POST')[0], 202)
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
