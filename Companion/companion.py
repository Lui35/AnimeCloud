"""Experimental single-phone LAN companion. Run --help before first use."""
from __future__ import annotations

import argparse
import contextlib
import datetime as dt
import hashlib
import html
import http.client
import ipaddress
import json
import math
import os
from pathlib import Path
import re
import secrets
import shutil
import socket
import ssl
import subprocess
import tempfile
import threading
import time
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlencode, urljoin, urlsplit

import qrcode
from qrcode.image.svg import SvgPathFillImage

SEGMENT_SECONDS = 6
MAX_SOURCE_BYTES = 1024 ** 3
MAX_CACHE_BYTES = 2 * 1024 ** 3
SESSION_TTL = 1800


def pairing_page(pairing, destination):
    """Keep pairing credentials local; no hosted QR generator or page assets."""
    image = qrcode.make(pairing, image_factory=SvgPathFillImage, border=4)
    svg = image.to_string(encoding='unicode')
    destination.write_text('''<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="referrer" content="no-referrer"><title>Pair AnimeCloud Home PC</title>
<style>
body{background:#101319;color:#f4f5f7;font:18px/1.6 system-ui,sans-serif;margin:0;padding:32px}
main{max-width:620px;margin:auto}h1{line-height:1.2}p{color:#c3c8d2}
.qr{background:white;width:min(100%,420px);margin:28px 0}.qr svg{display:block;width:100%;height:auto}
input{box-sizing:border-box;width:100%;font:16px monospace;padding:14px;background:#202630;color:white;border:1px solid #647084;border-radius:8px}
input:focus{outline:3px solid #8ebaff}label{display:block;margin:24px 0 8px}
</style><main><p>ANIMECLOUD · HOME PC</p><h1>Connect your iPhone</h1>
<p>On the same home network, open <strong>You → Home PC enhancement → Scan PC QR code</strong>.
Point your phone at this code, then tap <strong>Pair PC</strong>.</p>
<div class="qr" role="img" aria-label="Private PC pairing QR code">''' + svg + '''</div>
<p>Keep the companion terminal open and this PC awake while watching.
This code changes whenever the companion restarts.</p>
<label for="pairing">Or copy the private pairing link</label><input id="pairing" readonly value="'''
        + html.escape(pairing, quote=True) + '''">
<p>Keep this page private. Anyone with the code or link can use this companion.
Close this page when pairing is complete; Ctrl+C in the terminal stops the companion.</p></main></html>''', encoding='utf-8')
    return destination


def public_source(url):
    parts = urlsplit(url)
    if (parts.scheme != 'https' or not parts.hostname or parts.username or parts.password
            or parts.port not in (None, 443) or len(url) > 8192):
        raise ValueError('Home PC currently supports public HTTPS MP4 sources only.')
    addresses = list(dict.fromkeys(item[4][0] for item in socket.getaddrinfo(
        parts.hostname, 443, type=socket.SOCK_STREAM)))
    if not addresses or any(not ipaddress.ip_address(ip).is_global or ipaddress.ip_address(ip).is_multicast for ip in addresses):
        raise ValueError('Private or reserved source addresses are not allowed.')
    return parts, addresses[0]


class SourceConnection(http.client.HTTPSConnection):
    """Connect to the checked IP while retaining hostname certificate verification."""
    def __init__(self, host, address):
        super().__init__(host, timeout=20, context=ssl.create_default_context())
        self.address = address

    def connect(self):
        raw = socket.create_connection((self.address, 443), self.timeout)
        try:
            self.sock = self._context.wrap_socket(raw, server_hostname=self.host)
        except Exception:
            raw.close()
            raise


def download_source(url, destination, cancelled):
    started = time.monotonic()
    for _ in range(6):
        parts, address = public_source(url)
        with contextlib.closing(SourceConnection(parts.hostname, address)) as connection:
            path = parts.path or '/'
            if parts.query:
                path += '?' + parts.query
            connection.request('GET', path, headers={'Accept-Encoding': 'identity'})
            response = connection.getresponse()
            if response.status in (301, 302, 303, 307, 308):
                location = response.getheader('Location')
                if not location:
                    raise ValueError('The episode source returned an invalid redirect.')
                url = urljoin(url, location)
                continue
            if response.status != 200:
                raise ValueError('The PC could not download this episode. Try original playback.')
            size = 0
            with destination.open('wb') as output:
                while block := response.read(256 * 1024):
                    if cancelled.is_set():
                        raise ValueError('Session stopped.')
                    size += len(block)
                    if size > MAX_SOURCE_BYTES or time.monotonic() - started > 600:
                        raise ValueError('The source exceeds the prototype download limit (1 GiB / 10 minutes).')
                    output.write(block)
            with destination.open('rb') as source:
                if source.read(8)[4:8] != b'ftyp':
                    raise ValueError('This source is not a direct MP4. Use original playback for HLS or other formats.')
            return
    raise ValueError('The episode source redirected too many times.')


@contextlib.contextmanager
def keep_awake():
    if os.name == 'nt':
        import ctypes
        ctypes.windll.kernel32.SetThreadExecutionState(0x80000001)
    try:
        yield
    finally:
        if os.name == 'nt':
            ctypes.windll.kernel32.SetThreadExecutionState(0x80000000)


def probe(ffprobe, source):
    result = subprocess.run([ffprobe, '-v', 'error', '-protocol_whitelist', 'file',
                             '-f', 'mov', '-show_format', '-show_streams', '-of', 'json', str(source)],
                            capture_output=True, timeout=30, check=True)
    info = json.loads(result.stdout)
    videos = [s for s in info['streams'] if s['codec_type'] == 'video']
    if len(videos) != 1 or any(s['codec_type'] == 'subtitle' for s in info['streams']):
        raise ValueError('Use an MP4 with one video track and burned-in subtitles for this prototype.')
    duration = float(info['format']['duration'])
    if not math.isfinite(duration) or not 0 < duration <= 14400:
        raise ValueError('Unsupported episode duration.')
    video = videos[0]
    width, height = int(video['width']), int(video['height'])
    if not (0 < width <= 8192 and 0 < height <= 8192):
        raise ValueError('Unsupported video dimensions.')
    scale = min(1920 / width, 1080 / height)
    return duration, max(2, int(width * scale) // 2 * 2), max(2, int(height * scale) // 2 * 2)


def segment_command(ffmpeg, source, output, index, duration, width, height, software):
    command = [ffmpeg, '-nostdin', '-hide_banner', '-loglevel', 'error', '-y']
    if not software:
        command += ['-init_hw_device', 'vulkan=gpu:NVIDIA', '-filter_hw_device', 'gpu']
    command += ['-ss', str(index * SEGMENT_SECONDS), '-protocol_whitelist', 'file',
                '-f', 'mov', '-i', str(source), '-t', f'{duration:.6f}', '-map', '0:v:0', '-map', '0:a:0?']
    if software:
        command += ['-vf', f'scale={width}:{height},setsar=1', '-c:v', 'libx264', '-preset', 'ultrafast', '-crf', '20']
    else:
        command += ['-vf', f'format=yuv420p,hwupload,libplacebo=w={width}:h={height}:custom_shader_path=anime4k.glsl,'
                    'hwdownload,format=yuv420p,setsar=1',
                    '-c:v', 'h264_nvenc', '-preset', 'p4', '-rc', 'vbr', '-cq', '19', '-b:v', '8M', '-maxrate', '12M', '-bufsize', '24M']
    # Independent TS files use explicit playlist discontinuities, including after seeks.
    command += ['-pix_fmt', 'yuv420p', '-c:a', 'aac', '-b:a', '192k', '-ac', '2',
                '-sn', '-dn', '-metadata', 'title=', '-f', 'mpegts', str(output)]
    return command


class Session:
    def __init__(self, app, source_url):
        self.app = app
        self.id = secrets.token_urlsafe(24)
        self.directory = Path(tempfile.mkdtemp(prefix='episode-', dir=app.cache))
        self.source = self.directory / 'source.mp4'
        self.cancelled = threading.Event()
        self.lock = threading.Lock()
        self.status = 'preparing'
        self.error = None
        self.touched = time.monotonic()
        self.duration = 0
        self.process = None
        self.width = self.height = 0
        self.worker = threading.Thread(target=self.prepare, args=(source_url,), daemon=True)
        self.worker.start()

    def prepare(self, source_url):
        try:
            with keep_awake():
                download_source(source_url, self.source, self.cancelled)
                self.duration, self.width, self.height = probe(self.app.ffprobe, self.source)
                self.status = 'ready'
        except Exception as error:
            self.error = str(error) if isinstance(error, ValueError) else 'The PC could not prepare this source. Check the source and FFmpeg installation.'
            self.status = 'failed'

    def playlist(self):
        lines = ['#EXTM3U', '#EXT-X-VERSION:3', f'#EXT-X-TARGETDURATION:{SEGMENT_SECONDS}',
                 '#EXT-X-MEDIA-SEQUENCE:0', '#EXT-X-PLAYLIST-TYPE:VOD', '#EXT-X-INDEPENDENT-SEGMENTS']
        for index in range(math.ceil(self.duration / SEGMENT_SECONDS)):
            if index:
                lines.append('#EXT-X-DISCONTINUITY')
            length = min(SEGMENT_SECONDS, self.duration - index * SEGMENT_SECONDS)
            lines.extend([f'#EXTINF:{length:.6f},', f'{index}.ts'])
        return ('\n'.join(lines + ['#EXT-X-ENDLIST', ''])).encode()

    def segment(self, index):
        if self.status != 'ready' or not 0 <= index < math.ceil(self.duration / SEGMENT_SECONDS):
            raise ValueError('Segment is not available.')
        with self.lock, keep_awake():
            if self.cancelled.is_set():
                raise ValueError('Session stopped.')
            target = self.directory / f'{index}.ts'
            if not target.exists():
                if sum(p.stat().st_size for p in self.directory.iterdir() if p.is_file()) > MAX_CACHE_BYTES:
                    # Cache may be regenerated after a seek; retain only the source.
                    for cached in self.directory.glob('*.ts'):
                        cached.unlink(missing_ok=True)
                temporary = target.with_suffix('.partial')
                length = min(SEGMENT_SECONDS, self.duration - index * SEGMENT_SECONDS)
                command = segment_command(self.app.ffmpeg, self.source, temporary, index, length,
                                          self.width, self.height, self.app.software)
                try:
                    process = subprocess.Popen(command, cwd=self.app.cache, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                    self.process = process
                    if self.cancelled.is_set():
                        process.terminate()
                    try:
                        process.wait(timeout=90)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait()
                        raise
                    finally:
                        self.process = None
                    if process.returncode:
                        raise subprocess.CalledProcessError(process.returncode, command)
                    if self.cancelled.is_set():
                        raise ValueError('Session stopped.')
                    temporary.replace(target)
                except (subprocess.SubprocessError, OSError):
                    temporary.unlink(missing_ok=True)
                    raise ValueError('Enhancement failed. Check NVIDIA drivers, NVENC, Vulkan and FFmpeg libplacebo support.') from None
            if target.stat().st_size > 32 * 1024 ** 2:
                raise ValueError('Segment exceeds the prototype size limit.')
            return target.read_bytes()

    def stop(self):
        self.cancelled.set()
        process = self.process
        if process and process.poll() is None:
            try:
                process.terminate()
            except OSError:
                pass
        self.worker.join(timeout=25)
        with self.lock:
            shutil.rmtree(self.directory, ignore_errors=True)


class Companion:
    def __init__(self, ffmpeg, ffprobe, cache, software=False):
        self.ffmpeg, self.ffprobe, self.cache, self.software = ffmpeg, ffprobe, cache, software
        self.token = secrets.token_urlsafe(32)
        self.session = None
        self.lock = threading.Lock()


class Handler(BaseHTTPRequestHandler):
    server_version = 'AnimeCloudCompanion/0.1'

    def setup(self):
        self.request.settimeout(15)
        super().setup()

    def log_message(self, *_):
        pass  # Never log source URLs or credentials.

    def reply(self, status, data, kind='application/json'):
        if not isinstance(data, bytes):
            data = json.dumps(data).encode()
        self.send_response(status)
        self.send_header('Content-Type', kind)
        self.send_header('Content-Length', str(len(data)))
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Connection', 'close')
        self.end_headers()
        self.wfile.write(data)

    def authorized(self):
        supplied = self.headers.get('Authorization', '')
        if self.headers.get('Origin') or not secrets.compare_digest(supplied.encode(), ('Bearer ' + self.server.app.token).encode()):
            self.reply(401, {'error': 'Pair this phone with the PC again.'})
            return False
        return True

    def do_GET(self):
        if not self.authorized():
            return
        app = self.server.app
        if self.path == '/v1/status':
            self.reply(200, {'name': socket.gethostname(), 'mode': 'software-test' if app.software else 'nvidia-anime4k', 'version': 1})
            return
        match = re.fullmatch(r'/v1/sessions/([A-Za-z0-9_-]+)(?:/(index\.m3u8|\d+\.ts))?', self.path)
        with app.lock:
            session = app.session
            if not match or not session or match[1] != session.id or session.cancelled.is_set():
                self.reply(404, {'error': 'Session expired. Start playback again.'})
                return
            session.touched = time.monotonic()
        try:
            if match[2] is None:
                self.reply(200, {'id': session.id, 'status': session.status, 'error': session.error, 'duration': session.duration})
            elif session.status != 'ready':
                self.reply(409, {'error': session.error or 'Episode is still preparing.'})
            elif match[2] == 'index.m3u8':
                self.reply(200, session.playlist(), 'application/vnd.apple.mpegurl')
            else:
                self.reply(200, session.segment(int(match[2][:-3])), 'video/mp2t')
        except ValueError as error:
            self.reply(422, {'error': str(error)})

    def do_POST(self):
        if not self.authorized():
            return
        if self.path != '/v1/sessions':
            self.reply(404, {'error': 'Unknown endpoint.'})
            return
        try:
            length = int(self.headers.get('Content-Length', '0'))
            if not 0 < length <= 16384:
                raise ValueError('Invalid request size.')
            body = json.loads(self.rfile.read(length))
            source = body['source']
            if not isinstance(source, str):
                raise ValueError('Invalid source.')
            public_source(source)
            with self.server.app.lock:
                previous = self.server.app.session
                if previous:
                    previous.cancelled.set()
                session = Session(self.server.app, source)
                self.server.app.session = session
            if previous:
                threading.Thread(target=previous.stop, daemon=True).start()
            self.reply(201, {'id': session.id})
        except (ValueError, KeyError, TypeError, OSError):
            self.reply(400, {'error': 'Use a public HTTPS MP4 source (up to 1 GiB). Private addresses and other protocols are blocked.'})

    def do_DELETE(self):
        if not self.authorized():
            return
        with self.server.app.lock:
            session = self.server.app.session
            if not session or self.path != '/v1/sessions/' + session.id:
                self.reply(404, {'error': 'Session not found.'})
                return
            self.server.app.session = None
        session.stop()
        self.reply(200, {'stopped': True})


def certificate(directory):
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.x509.oid import NameOID
    key = ec.generate_private_key(ec.SECP256R1())
    now = dt.datetime.now(dt.timezone.utc)
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, 'AnimeCloud Home PC')])
    cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
            .serial_number(x509.random_serial_number()).not_valid_before(now - dt.timedelta(minutes=5))
            .not_valid_after(now + dt.timedelta(days=7)).sign(key, hashes.SHA256()))
    key_path, cert_path = directory / 'key.pem', directory / 'cert.pem'
    key_path.write_bytes(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
    key_path.chmod(0o600)
    cert_path.write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    return cert_path, key_path, cert.fingerprint(hashes.SHA256()).hex()


def default_address():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as connection:
        # Route lookup only; connect on UDP does not send a packet.
        connection.connect(('192.0.2.1', 9))
        return connection.getsockname()[0]


def hardware_check(ffmpeg, cache):
    source = cache / 'check.mp4'
    output = cache / 'check.ts'
    try:
        subprocess.run([ffmpeg, '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=640x360:rate=24',
                        '-t', '1', '-c:v', 'mpeg4', str(source)], capture_output=True, timeout=30, check=True)
        started = time.monotonic()
        subprocess.run(segment_command(ffmpeg, source, output, 0, 1, 1920, 1080, False),
                       cwd=cache, capture_output=True, timeout=90, check=True)
        print(f'NVIDIA + Anime4K smoke check passed in {time.monotonic() - started:.1f}s (not a sustained playback benchmark).')
    except subprocess.SubprocessError:
        raise ValueError('The NVIDIA + Anime4K smoke check failed. Update NVIDIA drivers and verify FFmpeg has working Vulkan, libplacebo and h264_nvenc support.') from None
    finally:
        source.unlink(missing_ok=True)
        output.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--host', help='PC LAN IPv4 address; defaults to the primary network adapter')
    parser.add_argument('--port', default=47991, type=int)
    parser.add_argument('--ffmpeg', default='ffmpeg')
    parser.add_argument('--ffprobe', default='ffprobe')
    parser.add_argument('--software-test', action='store_true', help='Transport test only: CPU scaling, no Anime4K/NVIDIA enhancement')
    args = parser.parse_args()
    if not args.host:
        try:
            args.host = default_address()
        except OSError:
            parser.error('Could not find your home-network address. Supply --host, e.g. --host 192.168.1.20.')
    try:
        address = ipaddress.ip_address(args.host)
    except ValueError:
        parser.error('--host must be a private LAN IPv4 address.')
    networks = [ipaddress.ip_network(value) for value in ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '127.0.0.0/8')]
    if address.version != 4 or not any(address in network for network in networks):
        parser.error('--host must be a private LAN IPv4 address.')
    for name in ('ffmpeg', 'ffprobe'):
        executable = shutil.which(getattr(args, name))
        if not executable:
            parser.error(f'{name} was not found. See Companion/README.md.')
        setattr(args, name, executable)
    if not args.software_test:
        filters = subprocess.run([args.ffmpeg, '-hide_banner', '-filters'], capture_output=True, check=True).stdout
        encoders = subprocess.run([args.ffmpeg, '-hide_banner', '-encoders'], capture_output=True, check=True).stdout
        if b'libplacebo' not in filters or b'h264_nvenc' not in encoders:
            parser.error('FFmpeg must include libplacebo and h264_nvenc. See README.md.')
    with tempfile.TemporaryDirectory(prefix='animecloud-pc-') as temporary:
        cache = Path(temporary)
        shader = Path(__file__).resolve().parents[1] / 'ThirdParty/anime4k-metal/Anime4KMetalCore/Resources/glsl/Upscale/Anime4K_Upscale_CNN_x2_M.glsl'
        if not args.software_test:
            shutil.copyfile(shader, cache / 'anime4k.glsl')
            try:
                hardware_check(args.ffmpeg, cache)
            except ValueError as error:
                parser.error(str(error))
        cert_path, key_path, fingerprint = certificate(cache)
        app = Companion(args.ffmpeg, args.ffprobe, cache, args.software_test)
        server = ThreadingHTTPServer((args.host, args.port), Handler)
        server.app = app
        server.timeout = 1
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.load_cert_chain(cert_path, key_path)
        server.socket = context.wrap_socket(server.socket, server_side=True)
        pairing = 'animecloud-pc://pair?' + urlencode(dict(host=args.host, port=args.port, fingerprint=fingerprint, token=app.token))
        print('\nAnimeCloud Home PC — experimental ' + ('SOFTWARE TRANSPORT TEST' if args.software_test else 'NVIDIA + Anime4K'))
        print('Keep this window open. Pairing changes after every restart.\n')
        print('On iPhone: You → Home PC enhancement → paste this private pairing link:\n')
        print(pairing + '\n', flush=True)
        print('Do not share the link. Anyone holding it can use this companion. Ctrl+C stops it.\n', flush=True)
        page = pairing_page(pairing, cache / 'pairing.html')
        print(f'Private QR pairing page: {page}\n', flush=True)
        try:
            webbrowser.open(page.as_uri())
        except webbrowser.Error:
            print('Open the private QR pairing page above in your browser, or paste the link into the app.')
        try:
            while True:
                server.handle_request()
                with app.lock:
                    expired = app.session if app.session and time.monotonic() - app.session.touched > SESSION_TTL else None
                    if expired:
                        app.session = None
                if expired:
                    expired.stop()
        except KeyboardInterrupt:
            pass
        finally:
            server.server_close()
            if app.session:
                app.session.stop()


if __name__ == '__main__':
    main()
