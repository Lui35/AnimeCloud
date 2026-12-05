"""Local-only simulator fixture; no network source downloads or NVIDIA required."""
import argparse
import json
import contextlib
import io
import re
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


def main(intro_ui=False):
    with tempfile.TemporaryDirectory(prefix='animecloud-fixture-') as temporary:
        root = Path(temporary)
        fixture = root / 'sample.mp4'
        command = ['ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=320x180:rate=24']
        if intro_ui:
            command += ['-t', '72']  # Silent clip isolates the UI test from simulator audio hardware.
        else:
            command += ['-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000', '-t', '18', '-c:a', 'aac']
        subprocess.run(command + ['-c:v', 'libx264', '-preset', 'ultrafast', str(fixture)], check=True)
        cert, key, fingerprint, token = pc.saved_identity(root / "pairing")
        app = pc.Companion(shutil.which('ffmpeg'), shutil.which('ffprobe'), root, software=True)
        app.token = token
        app.progressive = True
        blocked_session = None
        original_segment = pc.Session.segment

        def segment(session, index, *args, **kwargs):
            nonlocal blocked_session
            if intro_ui and kwargs.get('warming') and session.episode == 'ui-second':
                if blocked_session is None:
                    blocked_session = session.id
                    print('Speculative intro transfers are unavailable for the cold session.', flush=True)
                if blocked_session == session.id:
                    raise pc.WarmBusy('Fixture: no headroom for background intro preparation.')
            return original_segment(session, index, *args, **kwargs)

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

        def download(source, destination, cancelled, progress=None):
            validate(source)
            shutil.copyfile(fixture, destination)

        @contextlib.contextmanager
        def source_request(source, headers, **_options):
            validate(source)
            match = re.fullmatch(r'bytes=(\d+)-(\d+)', headers.get('Range', ''))
            start, end = map(int, match.groups())
            data = fixture.read_bytes()
            class Response:
                status = 206
                body = io.BytesIO(data[start:end + 1])
                def getheader(self, name, default=None):
                    return {'Content-Range': f'bytes {start}-{end}/{len(data)}', 'ETag': '"fixture"'}.get(name, default)
                def read(self, amount): return self.body.read(amount)
            class Connection: sock = None
            yield Response(), source, Connection()

        control = ThreadingHTTPServer(('127.0.0.1', 47990), Control)
        with patch.object(pc, 'public_source', side_effect=validate), patch.object(pc, 'source_request', side_effect=source_request), patch.object(pc, 'download_source', side_effect=download), patch.object(pc.Companion, 'check_space'), patch.object(pc.Session, 'segment', segment):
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
    parser = argparse.ArgumentParser()
    parser.add_argument("--intro-ui", action="store_true")
    main(parser.parse_args().intro_ui)
