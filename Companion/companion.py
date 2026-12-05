"""Experimental single-phone LAN companion. Run --help before first use."""
from __future__ import annotations

import argparse
import contextlib
import datetime as dt
from fractions import Fraction
import hashlib
import html
import http.client
import ipaddress
import json
import logging
from logging.handlers import RotatingFileHandler
import sys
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
from source_cache import SourceCache, RangeNotSupported

PRIVATE_NETWORKS = tuple(ipaddress.ip_network(value) for value in (
    "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8"))
OUTPUT_PROFILES = {1080: (12, 20), 1440: (18, 30), 2160: (24, 40)}
BENCHMARK_SIZES = (524288, 2097152, 8388608, 16777216)
SEGMENT_SECONDS = 6
WARM_SECONDS = 8
MAX_SOURCE_BYTES = 1024 ** 3
MAX_CACHE_BYTES = 8 * 1024 ** 3
MAX_LIBRARY_BYTES = 20 * 1024 ** 3
AA_HQ_SHADERS = (
    "Restore/Anime4K_Clamp_Highlights.glsl",
    "Restore/Anime4K_Restore_CNN_VL.glsl",
    "Upscale/Anime4K_Upscale_CNN_x2_VL.glsl",
    "Restore/Anime4K_Restore_CNN_M.glsl",
    "Upscale/Anime4K_AutoDownscalePre_x2.glsl",
    "Upscale/Anime4K_AutoDownscalePre_x4.glsl",
    "Upscale/Anime4K_Upscale_CNN_x2_M.glsl",
)


def private_ipv4(value):
    try:
        address = ipaddress.ip_address(value)
        return address.version == 4 and any(address in network for network in PRIVATE_NETWORKS)
    except ValueError:
        return False


def continuous_transport_stream(data):
    """Wrap PID counters using whole PSI repeats and lossless adaptation stuffing."""
    if not data or len(data) % 188:
        raise ValueError('Invalid stream packet size.')
    counts, candidates = {}, {}
    for offset in range(0, len(data), 188):
        if data[offset] != 0x47:
            raise ValueError('Invalid stream packet sync.')
        pid = ((data[offset + 1] & 31) << 8) | data[offset + 2]
        control = (data[offset + 3] >> 4) & 3
        if control == 0:
            raise ValueError('Invalid stream packet header.')
        start = 4 + (1 + data[offset + 4] if control & 2 else 0)
        if start > 188 or (control & 1 and start == 188):
            raise ValueError('Invalid stream adaptation field.')
        if control & 1 and pid != 8191:
            counts[pid] = counts.get(pid, 0) + 1
            length = 188 - start
            if length > candidates.get(pid, (0, 0))[1]:
                candidates[pid] = (offset, length)
    padding = {candidates[pid][0]: (-count) % 16 for pid, count in counts.items() if count % 16}
    counters, output = {}, bytearray()
    for offset in range(0, len(data), 188):
        packet = bytearray(data[offset:offset + 188])
        pid = ((packet[1] & 31) << 8) | packet[2]
        control = (packet[3] >> 4) & 3
        if pid == 8191:
            output.extend(packet)
            continue
        extra = padding.get(offset, 0)
        packets = [packet]
        if extra and pid in (0, 17, 4096):
            # FFmpeg's PAT, SDT and PMT fit one packet; repeat whole tables, never orphan stuffing.
            packets = [bytearray(packet) for _ in range(extra + 1)]
        elif extra:
            start = 4 + (1 + packet[4] if control & 2 else 0)
            payload = packet[start:]
            if len(payload) < extra + 1:
                raise ValueError('Stream packet payload is too short.')
            # Retain the complete PES/PSI header in the first packet when possible.
            first = min(64, len(payload) - extra)
            sizes = [first] + [(len(payload) - first) // extra + (i < (len(payload) - first) % extra) for i in range(extra)]
            packets, position = [], 0
            for index, size in enumerate(sizes):
                header = bytearray(packet[:4])
                if index:
                    header[1] &= ~0x40  # Only the original packet starts a PES/PSI unit.
                header[3] = (header[3] & 0xcf) | 0x30
                adaptation = packet[5:start] if index == 0 and control & 2 and packet[4] else b'\0'
                length = 183 - size
                packets.append(header + bytes([length]) + adaptation + b'\xff' * (length - len(adaptation)) + payload[position:position + size])
                position += size
        for part in packets:
            counter = counters.get(pid, 0)
            if (part[3] >> 4) & 1:
                part[3] = (part[3] & 0xf0) | counter
                counters[pid] = (counter + 1) & 15
            else:
                part[3] = (part[3] & 0xf0) | ((counter - 1) & 15)
            output.extend(part)
    return bytes(output)


LOGGER = logging.getLogger('AnimeCloud')


def safe_error(error):
    text = re.sub(r'(?:https?|animecloud-pc)://\S+', '[private link]', str(error))
    return re.sub(r'(?i)(?:bearer\s+\S+|(?:token|fingerprint)=\S+)', '[credential]', text).replace('\n', ' ').replace('\r', ' ')[:600]


def configure_logging(directory):
    directory.mkdir(parents=True, exist_ok=True)
    LOGGER.setLevel(logging.DEBUG)
    for handler in LOGGER.handlers[:]:
        handler.close()
        LOGGER.removeHandler(handler)
    formatter = logging.Formatter('%(asctime)s %(levelname)s %(message)s', datefmt='%Y-%m-%d %H:%M:%S')
    console = logging.StreamHandler(sys.stdout)
    console.setLevel(logging.INFO)
    file = RotatingFileHandler(directory / 'companion.log', maxBytes=1024 ** 2, backupCount=2, encoding='utf-8')
    for handler in (console, file):
        handler.setFormatter(formatter)
        LOGGER.addHandler(handler)
    LOGGER.propagate = False
    LOGGER.info('Persistent log: %s', directory / 'companion.log')


def log_process_error(label, path):
    try:
        with path.open('rb') as report:
            report.seek(max(0, path.stat().st_size - 4096))
            detail = report.read(4096).decode('utf-8', errors='replace')
        LOGGER.error('%s: %s', label, safe_error(detail[-600:]))
    except OSError:
        LOGGER.error('%s; no process diagnostic file was available.', label)


def saved_identity(directory, reset=False):
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes
    directory.mkdir(parents=True, exist_ok=True)
    if os.name == 'nt':
        output = subprocess.check_output(['whoami', '/user', '/fo', 'csv', '/nh'], text=True)
        sid = re.search(r'S-1-5-[0-9-]+', output).group(0)
        subprocess.run(['icacls', str(directory), '/inheritance:r', '/grant:r',
                        f'*{sid}:(OI)(CI)F', '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F'],
                       capture_output=True, check=True, timeout=10)
    else:
        directory.chmod(0o700)
    cert, key, token_file = directory / 'cert.pem', directory / 'key.pem', directory / 'token'
    if reset:
        for file in (cert, key, token_file): file.unlink(missing_ok=True)
        LOGGER.warning('Pairing reset requested; phones must pair again.')
    present = [file.exists() for file in (cert, key, token_file)]
    if any(present) and not all(present):
        raise ValueError('Saved pairing is incomplete. Use --reset-pairing to create a new identity.')
    if not any(present):
        certificate(directory, valid_days=3650)
        token_file.write_text(secrets.token_urlsafe(32), encoding='ascii')
        token_file.chmod(0o600)
        LOGGER.info('Created persistent pairing identity. Pair the phone once.')
    token = token_file.read_text(encoding='ascii').strip()
    if not re.fullmatch('[A-Za-z0-9_-]{32,128}', token):
        raise ValueError('Saved pairing is invalid. Use --reset-pairing to replace it.')
    info = x509.load_pem_x509_certificate(cert.read_bytes())
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    return cert, key, info.fingerprint(hashes.SHA256()).hex(), token


def connection_addresses(primary):
    addresses = [("Primary network", primary)]
    try:
        if os.name == 'nt':
            command = '[Console]::OutputEncoding=[Text.UTF8Encoding]::new();Get-NetIPAddress -AddressFamily IPv4 | Select-Object InterfaceAlias,IPAddress | ConvertTo-Json -Compress'
            rows = json.loads(subprocess.check_output(['powershell', '-NoProfile', '-NonInteractive', '-Command', command], timeout=10, encoding='utf-8'))
            if isinstance(rows, dict): rows = [rows]
            addresses += [(row['InterfaceAlias'], row['IPAddress']) for row in rows]
        else:
            addresses += [('Network', row[4][0]) for row in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET)]
    except (OSError, ValueError, subprocess.SubprocessError):
        LOGGER.warning('Could not enumerate extra adapters; primary address remains available.')
    unique = {}
    for label, address in addresses:
        if private_ipv4(address) and not address.startswith('127.'):
            unique.setdefault(address, label)
    return [(label, address) for address, label in unique.items()]


def write_shader(cache):
    root = Path(__file__).resolve().parents[1] / "ThirdParty/anime4k-metal/Anime4KMetalCore/Resources/glsl"
    (cache / "anime4k.glsl").write_text("\n".join((root / name).read_text() for name in AA_HQ_SHADERS))
SESSION_TTL = 15 * 60
PREFETCH_SECTIONS = 3
EXPORT_LEASE_SECONDS = 30


def pairing_page(pairing, destination, alternatives=()):
    """Keep pairing credentials local; no hosted QR generator or page assets."""
    image = qrcode.make(pairing, image_factory=SvgPathFillImage, border=4)
    svg = image.to_string(encoding='unicode')
    extra = ''
    for label, address, link in alternatives:
        code = qrcode.make(link, image_factory=SvgPathFillImage, border=4).to_string(encoding='unicode')
        extra += '<details><summary>Connect using ' + html.escape(label + ': ' + address) + '</summary><div class="qr">' + code + '</div><input aria-label="Private pairing link for this address" readonly value="' + html.escape(link, quote=True) + '"></details>'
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
Scan this code once. The app checks the secure connection and remembers your PC automatically.</p>
<div class="qr" role="img" aria-label="Private PC pairing QR code">''' + svg + '''</div>
<p>Using Windows Mobile Hotspot? Connect the iPhone to it and turn on <strong>Use Windows hotspot</strong> in the app. Its usual PC address is 192.168.137.1. Different addresses can be set under Advanced without rescanning.
Keep the companion terminal open and this PC awake while watching.
Normal companion restarts keep this pairing valid. Reset pairing only to revoke phone access.</p>
<label for="pairing">Or copy the private pairing link</label><input id="pairing" readonly value="'''
        + html.escape(pairing, quote=True) + '''">
<p>Keep this page private. Anyone with the code or link can use this companion.
Close this page when pairing is complete; Ctrl+C in the terminal stops the companion.</p>''' + extra + '</main></html>', encoding='utf-8')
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
    def __init__(self, host, address, timeout=20):
        super().__init__(host, timeout=timeout, context=ssl.create_default_context())
        self.address = address

    def connect(self):
        raw = socket.create_connection((self.address, 443), self.timeout)
        try:
            self.sock = self._context.wrap_socket(raw, server_hostname=self.host)
        except Exception:
            raw.close()
            raise


@contextlib.contextmanager
def source_request(url, headers, timeout=20, cancelled=None):
    for _ in range(6):
        if cancelled is not None and cancelled.is_set():
            raise ValueError('Video source stopped.')
        parts, address = public_source(url)
        with contextlib.closing(SourceConnection(parts.hostname, address, timeout=timeout)) as connection:
            path = (parts.path or '/') + ('?' + parts.query if parts.query else '')
            connection.request('GET', path, headers={'Accept-Encoding': 'identity', 'User-Agent': 'AnimeCloud/1.0 iOS', **headers})
            response = connection.getresponse()
            LOGGER.debug('Video source HTTP %s.', response.status)
            if response.status in (301, 302, 303, 307, 308):
                location = response.getheader('Location')
                if not location: raise ValueError('Video source redirect is missing its destination.')
                url = urljoin(url, location)
                continue
            yield response, url, connection
            return
    raise ValueError('Video source redirected too many times.')


def download_source(url, destination, cancelled, progress=None):
    """Compatibility fallback for sources without trustworthy byte-range support."""
    started, last = time.monotonic(), 0
    with source_request(url, {}) as (response, _, _):
        if response.status != 200:
            raise ValueError(f'Video source returned HTTP {response.status}. Retry for a fresh video link.')
        header = response.getheader('Content-Length')
        total = int(header) if header else None
        if total is not None and not 0 < total <= MAX_SOURCE_BYTES:
            raise ValueError('Source exceeds the 1 GiB limit or is empty.')
        size = 0
        LOGGER.info('Source requires a full download before playback; byte ranges are unavailable.')
        with destination.open('wb') as output:
            while block := response.read(256 * 1024):
                if cancelled.is_set(): raise ValueError('Source download stopped.')
                size += len(block)
                elapsed = time.monotonic() - started
                if size > MAX_SOURCE_BYTES or elapsed > 600:
                    raise ValueError('Source exceeded the 1 GiB / 10 minute download limit.')
                output.write(block)
                if progress: progress(size, total)
                if elapsed - last >= 5:
                    LOGGER.info('Source download %.1f MiB; %.0fs elapsed.', size / 1024 ** 2, elapsed)
                    last = elapsed
        if total is not None and size != total:
            raise ValueError(f'Video download ended early ({size} of {total} bytes).')
        with destination.open('rb') as source:
            if source.read(8)[4:8] != b'ftyp': raise ValueError('Video source is not a direct MP4.')


def input_options(source):
    value = str(source)
    if value.startswith('http'):
        if not re.fullmatch(r'http://127\.0\.0\.1:[0-9]{1,5}/[0-9a-f]{32}/source\.mp4', value):
            raise ValueError('Only the companion-owned loopback source is allowed.')
        return ['-protocol_whitelist', 'http,tcp', '-http_proxy', '', '-rw_timeout', '20000000', '-probesize', '131072', '-analyzeduration', '0', '-f', 'mov', '-i', value]
    return ['-protocol_whitelist', 'file', '-f', 'mov', '-i', value]


def audio_window_command(ffmpeg, source, target, index, seconds, duration):
    start, end = index * seconds, min(duration, (index + 1) * seconds)
    command = [ffmpeg, '-nostdin', '-v', 'error', '-y', '-copyts']
    if start > 0: command += ['-ss', str(max(0, start - 2))]
    command += input_options(source)
    # Packet selection retains the original AAC bitstream and global sample timeline.
    select = f"noise=amount=0:drop='lt(pts*tb,{-1 if index == 0 else start})+gte(pts*tb,{end})'"
    return command + ['-map', '0:a:0', '-vn', '-sn', '-dn', '-c:a', 'copy', '-bsf:a', select,
        '-to', str(end), '-output_ts_offset', '1', '-mpegts_copyts', '1', '-muxdelay', '0', '-f', 'mpegts', str(target)]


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


def probe(ffprobe, source, resolution=1080, run=subprocess.run):
    result = run([ffprobe, '-v', 'error', *input_options(source),
                             '-show_format', '-show_streams', '-of', 'json'],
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
    scale = min((resolution * 16 / 9) / width, resolution / height)
    return duration, max(2, int(width * scale) // 2 * 2), max(2, int(height * scale) // 2 * 2)


def output_profile(width, height):
    resolution = 2160 if width > 2560 or height > 1440 else 1440 if width > 1920 or height > 1080 else 1080
    return OUTPUT_PROFILES[resolution]


def segment_command(ffmpeg, source, output, index, duration, width, height, software, start=None):
    start = index * SEGMENT_SECONDS if start is None else start
    command = [ffmpeg, '-nostdin', '-hide_banner', '-loglevel', 'error', '-y']
    if not software:
        command += ['-init_hw_device', 'vulkan=gpu:NVIDIA', '-filter_hw_device', 'gpu']
    command += ['-ss', str(start), *input_options(source), '-t', f'{duration:.6f}', '-map', '0:v:0']
    if software:
        command += ['-vf', f'scale={width}:{height},setsar=1', '-c:v', 'libx264', '-preset', 'ultrafast', '-crf', '20']
    else:
        target_mbps, max_mbps = output_profile(width, height)
        command += ['-vf', f'format=yuv420p,hwupload,libplacebo=w={width}:h={height}:custom_shader_path=anime4k.glsl,'
                    'hwdownload,format=yuv420p,setsar=1',
                    '-c:v', 'h264_nvenc', '-preset', 'p6', '-rc', 'vbr', '-cq', '17', '-b:v', f'{target_mbps}M',
                    '-maxrate', f'{max_mbps}M', '-bufsize', f'{max_mbps * 2}M']
    # Keep the source frame grid and global timestamps; never restart an audio encoder here.
    command += ['-pix_fmt', 'yuv420p', '-bf', '0', '-fps_mode', 'passthrough', '-an',
                '-output_ts_offset', str(1 + start),
                '-mpegts_copyts', '1', '-muxdelay', '0',
                '-sn', '-dn', '-metadata', 'title=', '-f', 'mpegts', str(output)]
    return command


def export_command(ffmpeg, source, output, duration, width, height, software, progress):
    command = segment_command(ffmpeg, source, output, 0, duration, width, height, software)
    # MP4 export needs one encoder lifetime, continuous audio and no TS timestamp offset.
    for option in ('-an',):
        command.remove(option)
    for option in ('-output_ts_offset', '-mpegts_copyts', '-muxdelay'):
        index = command.index(option)
        del command[index:index + 2]
    command[command.index('-f', command.index('-metadata')) + 1] = 'mp4'
    command[-1:-1] = ['-map', '0:a:0?', '-c:a', 'aac', '-b:a', '192k', '-ac', '2',
                      '-movflags', '+faststart', '-progress', str(progress)]
    return command


class WarmBusy(ValueError):
    pass


class Session:
    def __init__(self, app, source_url, episode=None, resolution=1080, digest=None, playback=None, preloading=False):
        self.app = app
        self.episode = episode
        self.preloading = preloading
        self.resolution = resolution
        self.digest = digest
        identity = (episode or source_url) + ':' + str(resolution) + ':aahq-v1:' + str(app.software)
        cache_id = hashlib.sha256(identity.encode()).hexdigest()
        self.id = hashlib.sha256((identity + ":" + playback).encode()).hexdigest() if playback else cache_id
        self.directory = app.library / cache_id
        app.clear_library(keep=self.directory)
        self.directory.mkdir(parents=True, exist_ok=True)
        self.source = self.directory / 'source.mp4'
        self.source_proxy = None
        self.lazy_audio = False
        # Preserve original uploads, but do not reuse the old independently encoded audio chunks.
        self.stream_directory = self.directory / 'stream-v2'
        self.stream_directory.mkdir(exist_ok=True)
        self.cancelled = threading.Event()
        self.lock = threading.Lock()
        self.status = 'awaiting-upload' if source_url == 'upload' and not self.source.exists() else 'preparing'
        self.error = None
        self.touched = time.monotonic()
        self.last_cache_touch = 0
        self.prefetch_condition = threading.Condition()
        self.prefetch_anchor = None
        self.prefetch_ready = False
        self.prefetch_worker = None
        self.touch_cache()
        self.duration = 0
        self.stage = "Waiting for source"
        self.download_bytes = 0
        self.download_total = None
        self.segment_seconds = SEGMENT_SECONDS
        self.process = None
        self.width = self.height = 0
        self.export_status = 'ready' if (self.directory / 'enhanced.mp4').exists() else 'idle'
        self.export_progress = 0
        self.export_error = None
        self.export_worker = None
        self.export_cancelled = threading.Event()
        self.export_process = None
        self.export_guard = threading.RLock()
        self.export_done = threading.Event()
        self.export_touched = time.monotonic()
        self.worker = threading.Thread(target=self.prepare, args=(source_url,), daemon=True)
        if self.status != 'awaiting-upload':
            self.worker.start()

    def touch_cache(self):
        now = time.time()
        if now - self.last_cache_touch >= 30:
            (self.directory / 'last-used').touch()
            self.last_cache_touch = now

    def prefetch(self, index):
        with self.prefetch_condition:
            if self.cancelled.is_set():
                return
            if self.prefetch_anchor != index:
                return  # A newer seek/request won while this section was being delivered.
            self.prefetch_ready = True
            if self.prefetch_worker is None:
                self.prefetch_worker = threading.Thread(target=self.prefetch_sections, daemon=True)
                self.prefetch_worker.start()
            self.prefetch_condition.notify_all()

    def prefetch_sections(self):
        completed_anchor = None
        while not self.cancelled.is_set():
            with self.prefetch_condition:
                self.prefetch_condition.wait_for(lambda: self.cancelled.is_set() or (self.prefetch_ready and self.prefetch_anchor != completed_anchor))
                if self.cancelled.is_set():
                    return
                anchor = self.prefetch_anchor
            for index in range(anchor + 1, min(anchor + 1 + PREFETCH_SECTIONS,
                    math.ceil(self.duration / self.segment_seconds - 1e-9))):
                if self.cancelled.is_set() or self.prefetch_anchor != anchor or not self.prefetch_ready:
                    break
                try:
                    self.segment(index, prefetch_anchor=anchor)
                except Exception as error:
                    if not self.cancelled.is_set():
                        LOGGER.warning('[%s] Look-ahead section %s deferred: %s.', self.id[:8], index, safe_error(error))
                    break  # The actual player request can retry; never spin on a failing source.
            completed_anchor = anchor

    @property
    def input(self):
        return self.source if self.source.exists() else self.source_proxy.url

    def download_progress(self, received, total):
        self.download_bytes, self.download_total = received, total

    def request_source(self, url, headers):
        return source_request(url, headers, timeout=5 if self.preloading else 20, cancelled=self.cancelled)

    def run_metadata(self, command, capture_output=True, check=True, timeout=30):
        # Metadata probes must stop immediately when the phone leaves, just like encoders.
        process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.process = process
        try:
            if self.cancelled.is_set():
                process.terminate()
            stdout, stderr = process.communicate(timeout=timeout)
            if self.cancelled.is_set():
                raise ValueError('Session stopped.')
            if check and process.returncode:
                raise subprocess.CalledProcessError(process.returncode, command, stdout, stderr)
            return subprocess.CompletedProcess(command, process.returncode, stdout, stderr)
        finally:
            if process.poll() is None:
                process.kill()
                process.communicate()
            if self.process is process:
                self.process = None

    def prepare(self, source_url):
        started = time.monotonic()
        try:
            with keep_awake():
                if not self.source.exists() and self.app.progressive:
                    self.stage = 'Opening video for on-demand playback'
                    try:
                        self.source_proxy = SourceCache(source_url, self.directory, self.cancelled,
                            self.request_source, LOGGER, self.app.check_space, self.download_progress, MAX_SOURCE_BYTES,
                            fetch_limit=8 * 1024 ** 2 if self.preloading else None)
                        if self.cancelled.is_set():
                            self.source_proxy.close()
                            raise ValueError('Session stopped.')
                        if self.source_proxy.reset_cache:
                            shutil.rmtree(self.stream_directory, ignore_errors=True)
                            self.stream_directory.mkdir()
                    except RangeNotSupported as error:
                        LOGGER.warning('%s', error)
                if not self.source.exists() and self.source_proxy is None:
                    if self.preloading:
                        raise ValueError('This source requires foreground preparation; background preload skipped.')
                    self.stage = 'Downloading video directly on PC'
                    self.app.check_space(MAX_SOURCE_BYTES)
                    temporary = self.directory / ('source-' + secrets.token_hex(8) + '.partial')
                    try:
                        download_source(source_url, temporary, self.cancelled, progress=self.download_progress)
                        if self.cancelled.is_set(): raise ValueError('Session stopped.')
                        self.stage = 'Checking downloaded video'
                        probe(self.app.ffprobe, temporary, self.resolution, run=self.run_metadata)
                        if self.cancelled.is_set(): raise ValueError('Session stopped.')
                        temporary.replace(self.source)
                    finally:
                        temporary.unlink(missing_ok=True)
                elif self.source.exists():
                    LOGGER.info('[%s] Reusing saved PC source.', self.id[:8])
                self.stage = 'Reading video information'
                self.duration, self.width, self.height = probe(self.app.ffprobe, self.input, self.resolution, run=self.run_metadata)
                if self.cancelled.is_set(): raise ValueError('Session stopped.')
                self.stage = 'Preparing continuous audio'
                LOGGER.info('[%s] Preparing audio; duration %.1fs.', self.id[:8], self.duration)
                self.prepare_stream()
                self.stage = 'Ready'
                self.status = 'ready'
                LOGGER.info('[%s] Ready for playback in %.1fs.', self.id[:8], time.monotonic() - started)
        except Exception as error:
            if self.cancelled.is_set():
                self.status = 'cancelled'
                LOGGER.info('[%s] Preparation cancelled.', self.id[:8])
                return
            if isinstance(error, subprocess.CalledProcessError) and error.stderr:
                LOGGER.error('[%s] Process diagnostic: %s', self.id[:8], safe_error(error.stderr.decode('utf-8', errors='replace')))
            self.error = str(error) if isinstance(error, ValueError) else f'PC {self.stage.lower()} failed ({type(error).__name__}). See companion.log.'
            (LOGGER.info if self.preloading else LOGGER.error)('[%s] %s failed: %s: %s', self.id[:8], self.stage, type(error).__name__, safe_error(error))
            self.status = 'failed'

    def playlist(self):
        lines = ['#EXTM3U', '#EXT-X-VERSION:3', f'#EXT-X-TARGETDURATION:{math.ceil(self.segment_seconds)}',
                 '#EXT-X-MEDIA-SEQUENCE:0', '#EXT-X-PLAYLIST-TYPE:VOD', '#EXT-X-INDEPENDENT-SEGMENTS']
        for index in range(math.ceil(self.duration / self.segment_seconds - 1e-9)):
            length = min(self.segment_seconds, self.duration - index * self.segment_seconds)
            lines.extend([f'#EXTINF:{length:.6f},', f'{index}.ts'])
        return ('\n'.join(lines + ['#EXT-X-ENDLIST', ''])).encode()

    def read_segment(self, target):
        if target.stat().st_size > 64 * 1024 ** 2:
            raise ValueError('Segment exceeds the prototype size limit.')
        data = continuous_transport_stream(target.read_bytes())
        if len(data) > 64 * 1024 ** 2:
            raise ValueError("Segment exceeds the prototype size limit.")
        return data

    def warm_has_headroom(self):
        anchor = self.prefetch_anchor
        if anchor is None or not self.prefetch_ready:
            return False
        # Leave one look-ahead slot for the intro when playback is already two sections ahead.
        following = min(PREFETCH_SECTIONS - 1, math.ceil(self.duration / self.segment_seconds - 1e-9) - anchor - 1)
        return following > 0 and all((self.stream_directory / f'{index}.ts').exists()
            for index in range(anchor + 1, anchor + 1 + following))

    def segment(self, index, exporting=False, prefetch_anchor=None, warming=False):
        if self.status != 'ready' or not 0 <= index < math.ceil(self.duration / self.segment_seconds - 1e-9):
            raise ValueError('Segment is not available.')
        if self.cancelled.is_set() or (exporting and self.export_cancelled.is_set()):
            raise ValueError('Session stopped.')
        target = self.stream_directory / f'{index}.ts'
        # Completed files are atomic and immutable; a cache hit must not queue behind GPU work.
        if target.exists():
            LOGGER.debug('[%s] Cached section %s.', self.id[:8], index)
            return None if prefetch_anchor is not None else self.read_segment(target)
        if warming and (self.export_status == 'rendering' or not self.warm_has_headroom()):
            raise WarmBusy('Current playback has priority.')
        deadline = None
        def timeout(limit):
            return limit if deadline is None else max(.01, min(limit, deadline - time.monotonic()))
        with self.lock, self.app.render_lock, keep_awake():
            if warming and (self.export_status == 'rendering' or not self.warm_has_headroom()):
                raise WarmBusy('Current playback has priority.')
            if warming:
                deadline = time.monotonic() + WARM_SECONDS
            # A seek replaces queued look-ahead before it can claim GPU work.
            if prefetch_anchor is not None and (self.prefetch_anchor != prefetch_anchor or not self.prefetch_ready):
                return None
            if self.cancelled.is_set() or (exporting and self.export_cancelled.is_set()):
                raise ValueError('Session stopped.')
            target = self.stream_directory / f'{index}.ts'
            if not target.exists():
                self.app.check_space(64 * 1024 ** 2)
                if sum(p.stat().st_size for p in self.directory.rglob('*') if p.is_file()) > MAX_CACHE_BYTES:
                    raise ValueError('This episode exceeds the 8 GiB PC storage limit.')
                render_started = time.monotonic()
                LOGGER.info('[%s] Rendering section %s at %.1fs (%sp).', self.id[:8], index, index * self.segment_seconds, self.resolution)
                temporary = target.with_suffix('.partial')
                length = min(self.segment_seconds, self.duration - index * self.segment_seconds)
                video = self.stream_directory / 'video.partial'
                command = segment_command(self.app.ffmpeg, self.input, video, index, length,
                                          self.width, self.height, self.app.software, index * self.segment_seconds)
                try:
                    diagnostics = self.app.cache / "render-error.log"
                    with diagnostics.open("wb") as errors:
                        process = subprocess.Popen(command, cwd=self.app.cache, stdout=subprocess.DEVNULL, stderr=errors)
                    self.process = process
                    if exporting:
                        self.export_process = process
                    if self.cancelled.is_set() or (exporting and self.export_cancelled.is_set()):
                        process.terminate()
                    try:
                        process.wait(timeout=timeout(90))
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait()
                        raise
                    finally:
                        self.process = None
                        if exporting:
                            self.export_process = None
                    if process.returncode:
                        raise subprocess.CalledProcessError(process.returncode, command)
                    if self.cancelled.is_set() or (exporting and self.export_cancelled.is_set()):
                        raise ValueError('Session stopped.')
                    audio = self.stream_directory / 'audio' / f'{index}.ts'
                    if self.lazy_audio:
                        audio_folder = self.stream_directory / 'audio-windows'
                        audio_folder.mkdir(exist_ok=True)
                        audio = audio_folder / f'{index}.ts'
                        if not audio.exists():
                            audio_temp = audio.with_suffix('.partial')
                            audio_command = audio_window_command(self.app.ffmpeg, self.input, audio_temp, index,
                                self.segment_seconds, self.duration)
                            audio_log = self.app.cache / 'audio-window-error.log'
                            try:
                                with audio_log.open('wb') as errors:
                                    audio_process = subprocess.Popen(audio_command, stdout=subprocess.DEVNULL, stderr=errors)
                                self.process = audio_process
                                if exporting: self.export_process = audio_process
                                try:
                                    if self.cancelled.is_set() or (exporting and self.export_cancelled.is_set()):
                                        audio_process.terminate()
                                    audio_process.wait(timeout=timeout(60))
                                    if audio_process.returncode:
                                        log_process_error('On-demand audio failed', audio_log)
                                        raise subprocess.CalledProcessError(audio_process.returncode, audio_command)
                                finally:
                                    if audio_process.poll() is None:
                                        audio_process.kill()
                                        audio_process.wait()
                                    self.process = None
                                    if exporting: self.export_process = None
                                if self.cancelled.is_set(): raise ValueError('Session stopped.')
                                audio_temp.replace(audio)
                            finally:
                                audio_temp.unlink(missing_ok=True)
                    if audio.exists():
                        command = [self.app.ffmpeg, '-nostdin', '-v', 'error', '-y', '-copyts',
                                   '-protocol_whitelist', 'file', '-f', 'mpegts', '-i', str(video),
                                   '-protocol_whitelist', 'file', '-f', 'mpegts', '-i', str(audio), '-map', '0:v:0', '-map', '1:a:0',
                                   '-c', 'copy', '-mpegts_copyts', '1', '-muxdelay', '0', '-f', 'mpegts', str(temporary)]
                        subprocess.run(command, capture_output=True, check=True, timeout=timeout(30))
                    else:
                        video.replace(temporary)
                    temporary.replace(target)
                    LOGGER.info('[%s] %s %s ready in %.2fs.', self.id[:8],
                                'Intro section' if warming else 'Section', index, time.monotonic() - render_started)
                except (subprocess.SubprocessError, OSError) as error:
                    temporary.unlink(missing_ok=True)
                    if self.cancelled.is_set() or (exporting and self.export_cancelled.is_set()):
                        raise ValueError('Session stopped.') from None
                    if warming and isinstance(error, subprocess.TimeoutExpired):
                        raise WarmBusy('Current playback has priority; intro preparation deferred.') from None
                    log_process_error(f'[{self.id[:8]}] Section {index} failed', self.app.cache / 'render-error.log')
                    if self.source_proxy is not None and self.source_proxy.last_error:
                        raise ValueError(self.source_proxy.last_error) from None
                    raise ValueError('Enhancement failed. Check NVIDIA drivers, NVENC, Vulkan and FFmpeg libplacebo support.') from None
                finally:
                    video.unlink(missing_ok=True)
            return None if prefetch_anchor is not None else self.read_segment(target)

    def prepare_stream(self):
        info = self.run_metadata([self.app.ffprobe, '-v', 'error', *input_options(self.input),
                               '-show_streams', '-of', 'json'],
                              capture_output=True, check=True, timeout=30)
        streams = json.loads(info.stdout)['streams']
        video = next(stream for stream in streams if stream['codec_type'] == 'video')
        try:
            rate = Fraction(video.get('avg_frame_rate', '0/1'))
        except (ValueError, ZeroDivisionError):
            rate = 0
        if 0 < rate <= 240:
            self.segment_seconds = float(max(1, round(SEGMENT_SECONDS * rate)) / rate)
        try:
            duration = float(video.get('duration', self.duration))
        except ValueError:
            duration = self.duration
        if math.isfinite(duration) and 0 < duration <= self.duration + 1:
            self.duration = duration
        audio = self.stream_directory / 'audio'
        if (audio / 'index.m3u8').exists():
            return
        audio_stream = next((stream for stream in streams if stream['codec_type'] == 'audio'), None)
        if audio_stream is None:
            return
        # Preserve compatible AAC packets instead of encoding the whole episode before playback.
        try:
            copy_audio = (audio_stream.get('codec_name') == 'aac' and audio_stream.get('profile') == 'LC'
                          and audio_stream.get('channels') in (1, 2)
                          and int(audio_stream.get('sample_rate', 0)) in (44100, 48000)
                          and abs(float(audio_stream.get('start_time', 0))) < .001
                          and abs(float(audio_stream.get('duration', 0)) - self.duration) <= .5)
        except (ValueError, TypeError):
            copy_audio = False
        if copy_audio and (self.source_proxy is not None or self.preloading):
            self.lazy_audio = True
            LOGGER.info('[%s] AAC will be copied on demand; no whole-episode audio wait.', self.id[:8])
            return
        if self.preloading:
            raise ValueError('This audio needs foreground preparation; background preload skipped.')
        LOGGER.info('[%s] Audio needs a continuous preparation pass before playback.', self.id[:8])
        self.app.check_space(math.ceil(self.duration * 32000) + 1024 ** 2)
        partial = self.stream_directory / 'audio.partial'
        shutil.rmtree(partial, ignore_errors=True)
        partial.mkdir()
        command = [self.app.ffmpeg, '-nostdin', '-v', 'error', '-y', *input_options(self.input),
                   '-map', '0:a:0', '-vn', '-sn', '-dn']
        command += (['-c:a', 'copy'] if copy_audio else
                    ['-af', 'aresample=48000:async=1:first_pts=0,apad', '-c:a', 'aac', '-b:a', '192k', '-ac', '2'])
        command += ['-t', str(self.duration), '-output_ts_offset', '1', '-f', 'hls',
                   '-hls_time', str(self.segment_seconds), '-hls_list_size', '0', '-hls_playlist_type', 'vod',
                   '-hls_segment_options', 'mpegts_copyts=1:mpegts_flags=+resend_headers',
                   '-hls_segment_filename', str(partial / '%d.ts'), str(partial / 'index.m3u8')]
        diagnostics = self.app.cache / 'audio-error.log'
        with diagnostics.open('wb') as errors:
            process = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=errors)
        self.process = process
        try:
            if self.cancelled.is_set():
                process.terminate()
            process.wait(timeout=300)
            if process.returncode or self.cancelled.is_set():
                if process.returncode and not self.cancelled.is_set():
                    log_process_error(f'[{self.id[:8]}] Audio preparation failed', diagnostics)
                raise ValueError('Could not prepare continuous audio. Try original playback.')
            partial.replace(audio)
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
            self.process = None
            shutil.rmtree(partial, ignore_errors=True)

    def upload(self, stream, length):
        with self.lock, keep_awake():
            if self.status != 'awaiting-upload' or self.cancelled.is_set():
                raise ValueError('This session does not need an upload.')
            self.app.check_space(length)
            temporary = self.source.with_suffix('.partial')
            digest = hashlib.sha256()
            remaining = length
            try:
                with temporary.open('wb') as output:
                    while remaining:
                        block = stream.read(min(256 * 1024, remaining))
                        if not block or self.cancelled.is_set():
                            raise ValueError('Upload interrupted. Try again.')
                        digest.update(block)
                        output.write(block)
                        remaining -= len(block)
                if digest.hexdigest() != self.digest:
                    raise ValueError('Upload checksum did not match. Try again.')
                with temporary.open('rb') as source:
                    if source.read(8)[4:8] != b'ftyp':
                        raise ValueError('Upload an MP4 video.')
                self.duration, self.width, self.height = probe(self.app.ffprobe, temporary, self.resolution)
                temporary.replace(self.source)
                self.prepare_stream()
                self.status = 'ready'
            finally:
                temporary.unlink(missing_ok=True)

    def export(self, reuse_segments=True, lease=False):
        with self.export_guard, self.lock:
            if self.status != 'ready':
                raise ValueError('Wait for the episode to finish preparing.')
            if self.export_status in ('rendering', 'ready'):
                return
            if self.export_worker and self.export_worker.is_alive():
                raise ValueError('Wait for the previous export to stop.')
            self.export_cancelled.clear()
            self.export_done.clear()
            self.export_touched = time.monotonic()
            self.export_progress = 0
            self.export_status = 'rendering'
            self.export_error = None
            self.export_worker = threading.Thread(target=self.render_export, args=(reuse_segments,), daemon=True)
            self.export_worker.start()
            if lease:
                threading.Thread(target=self.watch_export, args=(self.export_worker,), daemon=True).start()

    def watch_export(self, worker):
        # A phone that disappears cannot leave an hours-long GPU job running unattended.
        while worker.is_alive() and not self.export_done.wait(1):
            if time.monotonic() - self.export_touched > EXPORT_LEASE_SECONDS:
                try:
                    self.cancel_export(expected_worker=worker)
                except ValueError:
                    pass  # Encoder is stopped; a file-lock cleanup failure remains visible in status.
                return

    def cancel_export(self, expected_worker=None):
        with self.export_guard:
            if expected_worker is not None and self.export_worker is not expected_worker:
                return
            self.export_cancelled.set()
            process = self.export_process
            if process and process.poll() is None:
                try:
                    process.terminate()
                    process.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=3)
                except OSError:
                    pass
            worker = self.export_worker
            if worker and worker.is_alive():
                worker.join(timeout=6)
                if worker.is_alive():
                    raise ValueError('The PC is still stopping this export. Try Cancel again.')
            if (self.directory / 'enhanced.partial').exists():
                raise ValueError('The PC stopped, but its unfinished file is still in use. Try Cancel again.')
            if self.export_status != 'ready':
                self.export_status = 'cancelled'
                self.export_progress = 0
                self.export_error = None

    def render_export(self, reuse_segments):
        temporary = self.directory / 'enhanced.partial'
        progress = self.directory / 'export-progress.txt'
        progress.unlink(missing_ok=True)
        try:
            count = math.ceil(self.duration / self.segment_seconds - 1e-9)
            cached = all((self.stream_directory / f'{index}.ts').exists() for index in range(count))
            if reuse_segments or cached:
                for index in range(count):
                    if self.export_cancelled.is_set():
                        return
                    self.segment(index, exporting=True)
                    self.export_progress = (index + 1) / (count + 1)
                manifest = self.directory / 'segments.txt'
                manifest.write_text(''.join(f"file 'stream-v2/{index}.ts'\nduration {min(self.segment_seconds, self.duration - index * self.segment_seconds):.6f}\n" for index in range(count)))
                command = [self.app.ffmpeg, '-nostdin', '-v', 'error', '-y', '-protocol_whitelist', 'file',
                           '-f', 'concat', '-safe', '1', '-i', str(manifest),
                           *input_options(self.input),
                           '-map', '0:v:0', '-map', '1:a:0?', '-c:v', 'copy', '-c:a', 'aac', '-b:a', '192k',
                           '-t', str(self.duration), '-movflags', '+faststart', '-f', 'mp4', str(temporary)]
            else:
                command = export_command(self.app.ffmpeg, self.input, temporary, self.duration,
                                         self.width, self.height, self.app.software, progress)
            with self.app.render_lock, keep_awake():
                if self.export_cancelled.is_set() or self.cancelled.is_set():
                    return
                # Reserve a bounded output budget before starting a full-episode encoder.
                needed = (sum(p.stat().st_size for p in self.stream_directory.glob('*.ts'))
                          if reuse_segments or cached else math.ceil(self.duration * (output_profile(self.width, self.height)[1] * 125000 + 32000)))
                used = sum(p.stat().st_size for p in self.directory.rglob('*') if p.is_file())
                if used + needed > MAX_CACHE_BYTES:
                    raise ValueError('This export would exceed the 8 GiB episode storage limit. Try 1080p.')
                self.app.check_space(needed)
                process = subprocess.Popen(command, cwd=self.app.cache, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                self.export_process = process
                started = time.monotonic()
                position = 0
                try:
                    while process.poll() is None:
                        if self.export_cancelled.is_set() or self.cancelled.is_set():
                            process.terminate()
                            break
                        if time.monotonic() - started > max(600, self.duration * 3):
                            raise ValueError('The PC render took too long. Try 1080p.')
                        if progress.exists():
                            with progress.open() as report:
                                report.seek(position)
                                lines = report.read().splitlines()
                                position = report.tell()
                            for line in lines:
                                if line.startswith('out_time_us='):
                                    value = line.split('=', 1)[1]
                                    if value.isdigit():
                                        self.export_progress = min(.99, int(value) / 1000000 / self.duration)
                        self.export_cancelled.wait(.2)
                    if self.export_cancelled.is_set() or self.cancelled.is_set():
                        return
                    if process.returncode:
                        raise ValueError('Could not finish the enhanced file. Check PC storage and FFmpeg.')
                finally:
                    if process.poll() is None:
                        try:
                            process.wait(timeout=3)
                        except subprocess.TimeoutExpired:
                            process.kill()
                            process.wait()
                    self.export_process = None
                duration, _, _ = probe(self.app.ffprobe, temporary)
                if abs(duration - self.duration) > max(2, count * .06):
                    raise ValueError('Enhanced file duration did not match the original.')
                if self.export_cancelled.is_set() or self.cancelled.is_set():
                    return
                temporary.replace(self.directory / 'enhanced.mp4')
                self.export_progress = 1
                self.export_status = 'ready'
        except Exception as error:
            self.export_status = 'failed'
            self.export_error = str(error) if isinstance(error, ValueError) else 'PC export failed. Check storage and FFmpeg.'
        finally:
            # Windows can retain encoder/scanner file handles briefly after termination.
            for file in (temporary, progress):
                for attempt in range(20):
                    try:
                        file.unlink(missing_ok=True)
                        break
                    except PermissionError:
                        if attempt < 19:
                            time.sleep(.1)
                        else:
                            self.export_error = 'The PC stopped, but its unfinished file is still in use. Try Cancel again.'
                            self.export_status = 'failed'
            if self.export_cancelled.is_set() or self.cancelled.is_set():
                self.export_status = 'ready' if (self.directory / 'enhanced.mp4').exists() else 'cancelled'
                self.export_progress = 1 if self.export_status == 'ready' else 0
                self.export_error = None
                if temporary.exists():
                    self.export_status = 'failed'
                    self.export_error = 'The PC stopped, but its unfinished file is still in use. Try Cancel again.'
            self.export_done.set()

    def stop(self, keep_cache=True):
        LOGGER.info('[%s] Session closed; stopping its work.', self.id[:8])
        self.cancelled.set()
        with self.prefetch_condition:
            self.prefetch_condition.notify_all()
        self.cancel_export()
        process = self.process
        if process and process.poll() is None:
            try:
                process.terminate()
                try:
                    process.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=3)
            except OSError:
                pass
        if self.source_proxy is not None:
            self.source_proxy.close()
        if self.worker.is_alive():
            self.worker.join(timeout=25)
        if self.export_worker and self.export_worker.is_alive():
            self.export_worker.join(timeout=25)
        if self.prefetch_worker and self.prefetch_worker.is_alive():
            self.prefetch_worker.join(timeout=25)
        if keep_cache:
            self.last_cache_touch = 0
            self.touch_cache()
            LOGGER.info('[%s] Cached episode retained for 15 idle minutes.', self.id[:8])
        else:
            with self.lock:
                self.app.remove_episode(self.directory)


class Companion:
    def __init__(self, ffmpeg, ffprobe, cache, software=False, library=None):
        self.ffmpeg, self.ffprobe, self.cache, self.software = ffmpeg, ffprobe, cache, software
        self.library = (library or cache / 'library').expanduser().resolve()
        self.library.mkdir(parents=True, exist_ok=True)
        self.progressive = not software
        self.home_address = None
        self.render_benchmarks = []
        self.benchmark_lock = threading.Lock()
        self.benchmark_payload = os.urandom(BENCHMARK_SIZES[0])
        self.render_lock = threading.Lock()
        self.token = secrets.token_urlsafe(32)
        self.session = None
        self.preloaded = None
        self.lock = threading.Lock()

    def remove_episode(self, directory):
        directory = directory.resolve()
        if directory.parent != self.library or not re.fullmatch('[0-9a-f]{64}', directory.name):
            raise ValueError('Invalid episode cache directory.')
        try:
            if directory.exists():
                shutil.rmtree(directory)
                LOGGER.info('Removed temporary episode cache: %s.', directory.name[:8])
        except OSError as error:
            LOGGER.warning('Episode cache cleanup deferred until next session: %s.', type(error).__name__)

    def clear_library(self, keep=None):
        keep = {path.resolve() for path in (keep if isinstance(keep, (tuple, list)) else [keep]) if path is not None}
        # Only app-created episode folders are disposable; leave all other paths intact.
        for directory in self.library.iterdir():
            if directory not in keep and re.fullmatch('[0-9a-f]{64}', directory.name) and directory.is_dir() and not directory.is_symlink():
                marker = directory / 'last-used'
                last_used = (marker if marker.exists() else directory).stat().st_mtime
                if time.time() - last_used >= SESSION_TTL:
                    self.remove_episode(directory)

    def expire_sessions(self):
        with self.lock:
            expired = self.session and self.session.export_status != 'rendering' and time.monotonic() - self.session.touched > SESSION_TTL
            if expired:
                self.session.stop(keep_cache=False)
                self.session = None
            if self.preloaded and (expired or time.monotonic() - self.preloaded.touched > SESSION_TTL):
                self.preloaded.stop(keep_cache=False)
                self.preloaded = None
            self.clear_library(keep=[item.directory for item in (self.session, self.preloaded) if item])

    def check_space(self, needed):
        used = sum(p.stat().st_size for p in self.library.rglob('*') if p.is_file())
        if used + needed > MAX_LIBRARY_BYTES or shutil.disk_usage(self.library).free < needed + 256 * 1024 ** 2:
            raise ValueError('PC library storage is full (20 GiB limit). Remove old episode folders from the library and try again.')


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
        if not private_ipv4(self.client_address[0]) or self.headers.get('Origin') or not secrets.compare_digest(supplied.encode(), ('Bearer ' + self.server.app.token).encode()):
            self.reply(401, {'error': 'Pair this phone with the PC again.'})
            return False
        return True

    def do_GET(self):
        if not self.authorized():
            return
        app = self.server.app
        if self.path == '/v1/status':
            self.reply(200, {'name': socket.gethostname(), 'mode': 'software-test' if app.software else 'nvidia-anime4k', 'version': 1, 'apiVersion': 2, 'preset': 'A+A HQ', 'cancellableExports': True, 'isolatedPlayback': True, 'persistentPairing': True, 'temporaryCache': True, 'cacheIdleSeconds': SESSION_TTL, 'prefetchSections': PREFETCH_SECTIONS, 'nextEpisodePreload': True, 'introSeekPreparation': True, 'outputResolutions': list(OUTPUT_PROFILES), 'connectionBenchmark': True, 'renderBenchmarks': app.render_benchmarks, 'homeAddress': app.home_address})
            return
        benchmark = re.fullmatch(r'/v1/benchmark/bytes/([0-9]{1,8})', self.path)
        if benchmark:
            size = int(benchmark[1])
            if size not in BENCHMARK_SIZES:
                self.reply(400, {'error': 'Unsupported connection-test size.'})
                return
            if not app.benchmark_lock.acquire(blocking=False):
                self.reply(409, {'error': 'Another connection test is running. Try again shortly.'})
                return
            try:
                self.send_response(200)
                self.send_header('Content-Type', 'application/octet-stream')
                self.send_header('Content-Length', str(size))
                self.send_header('Cache-Control', 'no-store')
                self.send_header('Connection', 'close')
                self.end_headers()
                started = time.monotonic()
                for _ in range(size // len(app.benchmark_payload)):
                    if time.monotonic() - started > 12: break
                    self.wfile.write(app.benchmark_payload)
            except OSError:
                pass  # A cancelled phone test must release the transfer slot.
            finally:
                app.benchmark_lock.release()
            return
        match = re.fullmatch(r'/v1/sessions/([A-Za-z0-9_-]+)(?:/(index\.m3u8|\d+\.ts|intro/\d+\.ts|enhanced\.mp4))?', self.path)
        with app.lock:
            session = app.session
            if not match or not session or match[1] != session.id or session.cancelled.is_set():
                self.reply(404, {'error': 'Session expired. Start playback again.'})
                return
            session.touched = time.monotonic()
            session.touch_cache()
        try:
            if match[2] is None:
                session.export_touched = time.monotonic()
                self.reply(200, {'id': session.id, 'status': session.status, 'error': session.error, 'duration': session.duration, 'segmentSeconds': session.segment_seconds, 'exportStatus': session.export_status,
                                 'exportProgress': session.export_progress, 'exportError': session.export_error, 'stage': session.stage,
                                 'downloadBytes': session.download_bytes, 'downloadTotal': session.download_total})
            elif session.status != 'ready':
                self.reply(409, {'error': session.error or 'Episode is still preparing.'})
            elif match[2] == 'enhanced.mp4':
                if session.export_status != 'ready':
                    self.reply(409, {'error': 'The enhanced copy is still rendering.'})
                    return
                file = session.directory / 'enhanced.mp4'
                self.send_response(200)
                self.send_header('Content-Type', 'video/mp4')
                self.send_header('Content-Length', str(file.stat().st_size))
                self.send_header('Cache-Control', 'no-store')
                self.end_headers()
                with file.open('rb') as source:
                    shutil.copyfileobj(source, self.wfile, 256 * 1024)
            elif match[2].startswith('intro/'):
                index = int(match[2].split('/')[-1][:-3])
                self.reply(200, session.segment(index, warming=True), 'video/mp2t')
            elif match[2] == 'index.m3u8':
                self.reply(200, session.playlist(), 'application/vnd.apple.mpegurl')
            else:
                index = int(match[2][:-3])
                # Update the cursor before waiting for the renderer, so old seek work is discarded.
                with session.prefetch_condition:
                    session.prefetch_anchor = index
                    session.prefetch_ready = False
                self.reply(200, session.segment(index), 'video/mp2t')
                session.prefetch(index)
        except WarmBusy:
            self.reply(202, {'status': 'waiting'})
        except ValueError as error:
            self.reply(422, {'error': str(error)})

    def do_POST(self):
        if not self.authorized():
            return
        if self.path == '/v1/diagnostics/playback':
            try:
                length = int(self.headers.get('Content-Length', '0'))
                if self.headers.get('Transfer-Encoding') or not 0 < length <= 8192:
                    raise ValueError('Invalid diagnostic size.')
                body = json.loads(self.rfile.read(length))
                if not isinstance(body, dict):
                    raise ValueError('Invalid diagnostic.')
                session = body['session']
                event = body['event']
                position, duration = float(body['position']), float(body['duration'])
                domain, detail, code = body['domain'], body['detail'], int(body['code'])
                if (not isinstance(session, str) or not re.fullmatch('[A-Za-z0-9_-]{20,64}', session)
                        or event not in ('stall', 'failure') or not math.isfinite(position) or not math.isfinite(duration)
                        or not 0 <= position <= 14400 or not 0 <= duration <= 14400
                        or not isinstance(domain, str) or not re.fullmatch('[A-Za-z0-9._-]{1,128}', domain)
                        or not isinstance(detail, str) or len(detail) > 600 or not -(2**31) <= code < 2**31):
                    raise ValueError('Invalid diagnostic fields.')
                LOGGER.warning('[%s] Phone %s at %.2fs / %.2fs from %s; %s:%s; %s',
                    session[:8], event, position, duration, self.client_address[0], domain, code, safe_error(detail))
                self.reply(200, {'accepted': True})
            except (ValueError, KeyError, TypeError):
                self.reply(400, {'error': 'Invalid playback diagnostic.'})
            return
        export = re.fullmatch(r'/v1/sessions/([A-Za-z0-9_-]+)/export(/cancel)?', self.path)
        if export:
            with self.server.app.lock:
                session = self.server.app.session
                if not session or session.id != export[1]:
                    self.reply(200 if export[2] else 404, {'status': 'cancelled'} if export[2] else {'error': 'Session expired.'})
                    return
                try:
                    if export[2]:
                        session.cancel_export()
                        self.reply(200, {'status': session.export_status})
                    else:
                        length = int(self.headers.get('Content-Length', '0'))
                        if self.headers.get('Transfer-Encoding') or not 0 <= length <= 1024:
                            raise ValueError('Invalid export request.')
                        body = json.loads(self.rfile.read(length)) if length else {}
                        if not isinstance(body, dict):
                            raise ValueError('Invalid export request.')
                        reuse = body.get('reuseSegments', 'true')
                        if reuse not in ('true', 'false'):
                            raise ValueError('Invalid export mode.')
                        session.export(reuse_segments=reuse == 'true', lease=True)
                        self.reply(202, {'status': session.export_status})
                except ValueError as error:
                    self.reply(409, {'error': str(error)})
            return
        preload = re.fullmatch(r'/v1/sessions/([A-Za-z0-9_-]+)/preload', self.path)
        if self.path != '/v1/sessions' and not preload:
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
            resolution = int(body.get('resolution', '1080'))
            episode = body.get('episode')
            digest = body.get('sha256')
            playback = body.get('playback')
            if playback is not None and (not isinstance(playback, str) or not re.fullmatch('[0-9a-f]{32}', playback)):
                raise ValueError('Invalid playback identity.')
            if resolution not in OUTPUT_PROFILES or (episode is not None and (not isinstance(episode, str) or not 1 <= len(episode) <= 512)):
                raise ValueError('Invalid episode or resolution.')
            if preload and (source in ('upload', 'cached') or not episode):
                raise ValueError('Preload requires an episode and an online HTTPS link.')
            if source == 'upload':
                if not isinstance(digest, str) or not re.fullmatch('[0-9a-f]{64}', digest):
                    raise ValueError('Upload requires a SHA-256 checksum.')
            elif source != 'cached':
                LOGGER.info('Checking a new video link before preparation.')
                public_source(source)
            elif not episode:
                raise ValueError('A cached episode needs its ID.')
            identity = (episode or source) + ':' + str(resolution) + ':aahq-v1:' + str(self.server.app.software)
            cache_id = hashlib.sha256(identity.encode()).hexdigest()
            session_id = hashlib.sha256((identity + ':' + playback).encode()).hexdigest() if playback else cache_id
            with self.server.app.lock:
                app = self.server.app
                previous = app.session
                warm = app.preloaded
                if preload:
                    if not previous or previous.id != preload[1] or previous.status != 'ready' or previous.cancelled.is_set() or previous.export_status == 'rendering':
                        self.reply(409, {'error': 'Preload no longer belongs to the active episode.'})
                        return
                    if resolution != previous.resolution or episode == previous.episode:
                        raise ValueError('Preload must target a different episode at the current quality.')
                    if warm and warm.directory == app.library / cache_id and not warm.cancelled.is_set():
                        self.reply(200, {'status': warm.status})
                        return
                    if warm:
                        warm.stop()
                    app.preloaded = Session(app, source, episode, resolution, preloading=True)
                    LOGGER.info('[%s] Preparing next episode metadata (8 MiB limit; no GPU render).', app.preloaded.id[:8])
                    self.reply(202, {'status': 'preparing'})
                    return
                promotable = warm and warm.directory == app.library / cache_id and warm.status == 'ready' and not warm.cancelled.is_set()
                if source == 'cached' and not promotable and not (app.library / cache_id / 'source.mp4').exists():
                    self.reply(200, {'status': 'missing'})
                    return
                if previous and previous.id == session_id and not previous.cancelled.is_set() and previous.status != 'failed':
                    self.reply(200, {'id': previous.id, 'status': previous.status})
                    return
                if previous and previous.export_status == 'rendering':
                    self.reply(409, {'error': 'The PC is saving another enhanced episode. Wait for it to finish.'})
                    return
                if previous:
                    previous.stop()
                if promotable:
                    session = warm
                    app.preloaded = None
                    session.id = session_id
                    session.preloading = False
                    if session.source_proxy is not None:
                        session.source_proxy.fetch_limit = None
                    session.touched = time.monotonic()
                    LOGGER.info('[%s] Reusing next-episode preparation (%s).', session.id[:8], session.status)
                else:
                    if warm:
                        warm.stop()
                        app.preloaded = None
                    session = Session(app, source, episode, resolution, digest, playback)
                app.session = session
            self.reply(201, {'id': session.id, 'status': session.status})
        except (ValueError, KeyError, TypeError, OSError) as error:
            LOGGER.warning('Session request rejected: %s: %s', type(error).__name__, safe_error(error))
            self.reply(400, {'error': str(error) if isinstance(error, ValueError) else 'Could not check the video source. See the PC companion log.'})

    def do_PUT(self):
        if not self.authorized():
            return
        match = re.fullmatch(r'/v1/sessions/([A-Za-z0-9_-]+)/source', self.path)
        with self.server.app.lock:
            session = self.server.app.session
            if not match or not session or session.id != match[1]:
                self.reply(404, {'error': 'Session expired.'})
                return
        try:
            length = int(self.headers.get('Content-Length', '0'))
            if self.headers.get('Transfer-Encoding') or not 0 < length <= MAX_SOURCE_BYTES:
                raise ValueError('MP4 uploads must be between 1 byte and 1 GiB.')
            self.connection.settimeout(600)
            session.upload(self.rfile, length)
            self.reply(200, {'status': session.status})
        except (ValueError, OSError, subprocess.SubprocessError) as error:
            self.reply(422, {'error': str(error) if isinstance(error, ValueError) else 'Upload failed. Try again.'})

    def do_DELETE(self):
        if not self.authorized():
            return
        with self.server.app.lock:
            session = self.server.app.session
            if not session or self.path != '/v1/sessions/' + session.id:
                self.reply(404, {'error': 'Session not found.'})
                return
            try:
                length = int(self.headers.get('Content-Length', '0'))
            except ValueError:
                length = -1
            if self.headers.get('Transfer-Encoding') or not 0 <= length <= 128:
                self.reply(400, {'error': 'Invalid close request.'})
                return
            try:
                body = json.loads(self.rfile.read(length)) if length else {}
                if not isinstance(body, dict) or body.get('keepPreload', 'false') not in ('true', 'false'):
                    raise ValueError()
            except (ValueError, TypeError):
                self.reply(400, {'error': 'Invalid close request.'})
                return
            self.server.app.session = None
            warm = self.server.app.preloaded if body.get('keepPreload') != 'true' else None
            if warm:
                self.server.app.preloaded = None
            # Reopening must not reuse these files until all old writers have stopped.
            session.stop()
            if warm:
                warm.stop()
        self.reply(200, {'stopped': True})


def certificate(directory, valid_days=7):
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.x509.oid import NameOID
    key = ec.generate_private_key(ec.SECP256R1())
    now = dt.datetime.now(dt.timezone.utc)
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, 'AnimeCloud Home PC')])
    cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
            .serial_number(x509.random_serial_number()).not_valid_before(now - dt.timedelta(minutes=5))
            .not_valid_after(now + dt.timedelta(days=valid_days)).sign(key, hashes.SHA256()))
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
    results = []
    try:
        subprocess.run([ffmpeg, '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=1920x1080:rate=24',
                        '-t', '6', '-c:v', 'mpeg4', str(source)], capture_output=True, timeout=30, check=True)
        for width, height in ((1920, 1080), (2560, 1440), (3840, 2160)):
            started = time.monotonic()
            subprocess.run(segment_command(ffmpeg, source, output, 0, 6, width, height, False),
                           cwd=cache, capture_output=True, timeout=180, check=True)
            elapsed = time.monotonic() - started
            results.append({'resolution': height, 'clipSeconds': 6, 'renderSeconds': elapsed, 'outputBytes': output.stat().st_size})
            print(f'A+A HQ {height}p 6-second synthetic 1080p clip processed in {elapsed:.1f}s (includes shader startup; test real episodes too).', flush=True)
        return results
    except subprocess.SubprocessError:
        raise ValueError('The NVIDIA + Anime4K smoke check failed. Update NVIDIA drivers and verify FFmpeg has working Vulkan, libplacebo and h264_nvenc support.') from None
    finally:
        source.unlink(missing_ok=True)
        output.unlink(missing_ok=True)


def main():
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, 'reconfigure'):
            stream.reconfigure(encoding='utf-8', errors='backslashreplace')
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--library', type=Path, default=Path(os.environ.get('LOCALAPPDATA', str(Path.home()))) / 'AnimeCloud' / 'library')
    parser.add_argument('--host', help='Restrict the listener to this private IPv4 address; default accepts LAN and hotspot peers')
    parser.add_argument('--port', default=47991, type=int)
    parser.add_argument('--ffmpeg', default='ffmpeg')
    parser.add_argument('--ffprobe', default='ffprobe')
    parser.add_argument('--software-test', action='store_true', help='Transport test only: CPU scaling, no Anime4K/NVIDIA enhancement')
    parser.add_argument('--reset-pairing', action='store_true', help='Revoke saved phone access and create a new pairing')
    args = parser.parse_args()
    configure_logging(args.library.parent / 'logs')
    bind_host = args.host or '0.0.0.0'
    if not args.host:
        try:
            args.host = default_address()
        except OSError:
            parser.error('Could not find your home-network address. Supply --host, e.g. --host 192.168.1.20.')
    if not private_ipv4(args.host):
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
        render_benchmarks = []
        if not args.software_test:
            write_shader(cache)
            try:
                render_benchmarks = hardware_check(args.ffmpeg, cache)
            except ValueError as error:
                parser.error(str(error))
        app = Companion(args.ffmpeg, args.ffprobe, cache, args.software_test, args.library)
        app.home_address = args.host
        app.render_benchmarks = render_benchmarks
        server = ThreadingHTTPServer((bind_host, args.port), Handler)
        app.clear_library()
        cert_path, key_path, fingerprint, token = saved_identity(args.library.parent / "pairing", args.reset_pairing)
        app.token = token
        server.app = app
        server.timeout = 1
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.load_cert_chain(cert_path, key_path)
        server.socket = context.wrap_socket(server.socket, server_side=True)
        pairing = 'animecloud-pc://pair?' + urlencode(dict(host=args.host, port=args.port, fingerprint=fingerprint, token=app.token))
        print('\nAnimeCloud Home PC — experimental ' + ('SOFTWARE TRANSPORT TEST' if args.software_test else 'NVIDIA + Anime4K A+A HQ'))
        print(f'Temporary episode files: {app.library} (20 GiB safety limit)')
        print('Keep this window open. Pairing is saved across normal restarts.\n')
        print('On iPhone: You → Home PC enhancement → paste this private pairing link:\n')
        print(pairing + '\n', flush=True)
        print('Do not share the pairing link. Ctrl+C stops the companion. Press I to refresh PC addresses.', flush=True)
        page = cache / 'pairing.html'
        def refresh_addresses():
            alternatives = []
            for label, address in connection_addresses(args.host):
                LOGGER.info('PC address — %s: %s (port %s)', label, address, args.port)
                if address != args.host and bind_host == '0.0.0.0':
                    link = 'animecloud-pc://pair?' + urlencode(dict(host=address, port=args.port, fingerprint=fingerprint, token=app.token))
                    alternatives.append((label, address, link))
            pairing_page(pairing, page, alternatives)
        refresh_addresses()
        print(f'Private QR pairing page: {page}\n', flush=True)
        try:
            webbrowser.open(page.as_uri())
        except webbrowser.Error:
            print('Open the private QR pairing page above in your browser, or paste the link into the app.')
        if os.name == 'nt':
            import msvcrt
        try:
            while True:
                if os.name == 'nt' and sys.stdin.isatty() and msvcrt.kbhit() and msvcrt.getwch().lower() == 'i':
                    refresh_addresses()
                    LOGGER.info('Addresses refreshed. Refresh the PC pairing page to see its address-specific QR codes.')
                server.handle_request()
                app.expire_sessions()
        except KeyboardInterrupt:
            pass
        finally:
            server.server_close()
            if app.session:
                app.session.stop()
            if app.preloaded:
                app.preloaded.stop()


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        LOGGER.error('Companion stopped: %s: %s', type(error).__name__, safe_error(error))
        raise
