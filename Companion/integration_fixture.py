"""Local-only simulator fixture; no network source downloads or NVIDIA required."""
import json
from pathlib import Path
import shutil
import ssl
import subprocess
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest.mock import patch
from urllib.parse import urlencode

import companion as pc


def main():
    with tempfile.TemporaryDirectory(prefix='animecloud-fixture-') as temporary:
        root = Path(temporary)
        fixture = root / 'sample.mp4'
        subprocess.run(['ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=320x180:rate=24',
                        '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000', '-t', '18',
                        '-c:v', 'libx264', '-preset', 'ultrafast', '-c:a', 'aac', str(fixture)], check=True)
        cert, key, fingerprint = pc.certificate(root)
        app = pc.Companion(shutil.which('ffmpeg'), shutil.which('ffprobe'), root, software=True)
        api = ThreadingHTTPServer(('127.0.0.1', 47991), pc.Handler)
        api.app = app
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(cert, key)
        api.socket = context.wrap_socket(api.socket, server_side=True)
        link = 'animecloud-pc://pair?' + urlencode(dict(host='127.0.0.1', port=47991,
                                                       fingerprint=fingerprint, token=app.token))

        class Control(BaseHTTPRequestHandler):
            def log_message(self, *_): pass

            def do_GET(self):
                if self.path == '/sample.mp4':
                    body = fixture.read_bytes()
                    self.send_response(200)
                    self.send_header('Content-Type', 'video/mp4')
                    self.send_header('Content-Length', str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                if self.path != '/pairing':
                    self.send_error(404)
                    return
                body = json.dumps({'link': link}).encode()
                self.send_response(200)
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        def validate(source):
            if source != 'https://example.invalid/sample.mp4':
                raise ValueError('The fixture only serves its generated test clip.')

        def download(source, destination, cancelled):
            validate(source)
            shutil.copyfile(fixture, destination)

        control = ThreadingHTTPServer(('127.0.0.1', 47990), Control)
        with patch.object(pc, 'public_source', side_effect=validate), patch.object(pc, 'download_source', side_effect=download), patch.object(pc.Companion, 'check_space'):
            threading.Thread(target=api.serve_forever, daemon=True).start()
            print('Local simulator fixture ready (software transport test only).', flush=True)
            try:
                control.serve_forever()
            except KeyboardInterrupt:
                pass
            finally:
                api.shutdown()
                api.server_close()
                control.server_close()
                if app.session:
                    app.session.stop()


if __name__ == '__main__':
    main()
