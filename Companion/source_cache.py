"""Read-through MP4 byte cache. FFmpeg receives only a private loopback URL."""
from concurrent.futures import CancelledError, ThreadPoolExecutor
import contextlib
import json
import http.client
import re
import secrets
import socket
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class RangeNotSupported(ValueError):
    pass


class SourceCache:
    block_size = 256 * 1024

    def __init__(self, url, directory, cancelled, request, logger, reserve, progress=None, max_bytes=1024 ** 3, fetch_limit=None):
        self.directory, self.cancelled, self.request, self.log = directory, cancelled, request, logger
        self.progress = progress
        self.closed = False
        self.fetch_limit = fetch_limit
        self.fetched_bytes = 0
        self.last_error = None
        self.guard = threading.Condition()
        self.busy, self.connections, self.clients = set(), set(), set()
        self.full = directory / 'source.mp4'
        self.partial = directory / 'source.ranges'
        self.manifest = directory / 'source.ranges.json'
        with request(url, {'Range': 'bytes=0-7'}) as (response, final_url, _):
            if response.status != 206:
                raise RangeNotSupported('Video server does not support verified range playback.')
            match = re.fullmatch(r'bytes 0-7/(\d+)', response.getheader('Content-Range', ''))
            if not match:
                raise RangeNotSupported('Video server returned an unsupported range header.')
            self.total = int(match[1])
            if not 8 < self.total <= max_bytes:
                raise ValueError('Video exceeds the 1 GiB source limit.')
            if response.read(8)[4:8] != b'ftyp':
                raise ValueError('Video is not a direct MP4.')
            validator = response.getheader('ETag')
            if not validator or validator.startswith('W/'):
                validator = response.getheader('Last-Modified')
            if not validator or len(validator) > 200 or '\n' in validator or '\r' in validator:
                raise RangeNotSupported('Video server provides no stable range validator.')
            self.validator, self.remote_url = validator, final_url
        self.count = (self.total + self.block_size - 1) // self.block_size
        self.available = set()
        self.reset_cache = False
        try:
            if self.manifest.stat().st_size > 65536:
                raise ValueError('Range metadata too large.')
            saved = json.loads(self.manifest.read_text())
            blocks = saved['blocks']
            valid = (saved.get('block_size') == self.block_size and saved['total'] == self.total and saved['validator'] == self.validator
                     and self.partial.stat().st_size == self.total
                     and all(type(i) is int and 0 <= i < self.count for i in blocks))
            if valid: self.available = set(blocks)
            else: self.reset_cache = True
        except (OSError, ValueError, KeyError, TypeError):
            self.reset_cache = True
        if self.reset_cache:
            self.partial.unlink(missing_ok=True)
            reserve(self.total)
            with self.partial.open('wb') as file: file.truncate(self.total)
            self._save()
        self.complete = False
        if len(self.available) == self.count:
            try:
                self.partial.replace(self.full)
                self.complete = True
                self.manifest.unlink(missing_ok=True)
            except PermissionError:
                pass
        self.fetch_pool = ThreadPoolExecutor(max_workers=4, thread_name_prefix='source-range')
        owner = self
        self.secret = secrets.token_hex(16)

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_): pass

            def do_HEAD(self): self.serve(head=True)
            def do_GET(self): self.serve(head=False)

            def serve(self, head):
                if self.path != '/' + owner.secret + '/source.mp4' or self.headers.get('Origin'):
                    self.send_error(404)
                    return
                match = re.fullmatch(r'bytes=(\d+)-(\d*)', self.headers.get('Range', ''))
                if self.headers.get('Range') and not match:
                    self.send_error(416)
                    return
                start = int(match[1]) if match else 0
                end = min(owner.total - 1, int(match[2])) if match and match[2] else owner.total - 1
                if not 0 <= start <= end < owner.total:
                    self.send_error(416)
                    return
                with owner.guard: owner.clients.add(self.connection)
                pending = {}
                def requested(index):
                    owner._check()
                    # Bound read-ahead to four small ranges, rather than the entire episode.
                    for ahead in range(index, min(index + 4, end // owner.block_size + 1)):
                        if ahead not in pending:
                            pending[ahead] = owner.fetch_pool.submit(owner.block, ahead)
                    return pending.pop(index).result()
                try:
                    first = None if head else requested(start // owner.block_size)
                    self.send_response(206 if match else 200)
                    self.send_header('Content-Type', 'video/mp4')
                    self.send_header('Accept-Ranges', 'bytes')
                    self.send_header('Content-Length', str(end - start + 1))
                    self.send_header('Connection', 'close')
                    if match: self.send_header('Content-Range', f'bytes {start}-{end}/{owner.total}')
                    self.end_headers()
                    if head: return
                    position = start
                    while position <= end:
                        owner._check()
                        index = position // owner.block_size
                        data = first if position == start else requested(index)
                        offset = position % owner.block_size
                        portion = data[offset:min(len(data), offset + end - position + 1)]
                        self.wfile.write(portion)
                        position += len(portion)
                except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError, CancelledError):
                    pass  # FFmpeg closes a request when it seeks elsewhere.
                except (OSError, ValueError, http.client.HTTPException) as error:
                    if not owner.closed:
                        owner.last_error = str(error) if isinstance(error, ValueError) else f'Video connection failed ({type(error).__name__}).'
                        owner.log.error('On-demand source: %s', owner.last_error)
                    self.close_connection = True
                finally:
                    for future in pending.values(): future.cancel()
                    with owner.guard: owner.clients.discard(self.connection)

        self.server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.url = f'http://127.0.0.1:{self.server.server_port}/{self.secret}/source.mp4'
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.log.info('On-demand source ready: %.1f MiB total; only requested ranges will be fetched.', self.total / 1024 ** 2)

    def _check(self):
        if self.closed or self.cancelled.is_set(): raise ValueError('Video source stopped.')

    def _save(self):
        temporary = self.manifest.with_suffix('.tmp')
        temporary.write_text(json.dumps({'total': self.total, 'validator': self.validator, 'block_size': self.block_size, 'blocks': sorted(self.available)}))
        temporary.replace(self.manifest)

    def block(self, index):
        if not 0 <= index < self.count: raise ValueError('Invalid source range.')
        start = index * self.block_size
        length = min(self.block_size, self.total - start)
        with self.guard:
            while index in self.busy:
                self._check()
                self.guard.wait(.2)
            self._check()
            if index in self.available:
                with (self.full if self.complete else self.partial).open('rb') as file:
                    file.seek(start)
                    data = file.read(length)
                if len(data) != length: raise ValueError('Saved video range is incomplete.')
                return data
            if self.fetch_limit is not None and self.fetched_bytes + length > self.fetch_limit:
                raise ValueError('Background preload byte limit reached; playback can continue on demand.')
            self.fetched_bytes += length
            self.busy.add(index)
        try:
            headers = {'Range': f'bytes={start}-{start + length - 1}', 'If-Range': self.validator}
            for attempt in range(2):
                self._check()
                try:
                    with self.request(self.remote_url, headers) as (response, _, connection):
                        active_socket = connection.sock or getattr(getattr(getattr(response, 'fp', None), 'raw', None), '_sock', None)
                        with self.guard:
                            if active_socket: self.connections.add(active_socket)
                        try:
                            if response.status != 206 or response.getheader('Content-Range') != f'bytes {start}-{start + length - 1}/{self.total}':
                                raise ValueError(f'Video source changed or refused a range (HTTP {response.status}). Retry for a fresh link.')
                            data = bytearray()
                            while len(data) < length:
                                self._check()
                                part = response.read(min(65536, length - len(data)))
                                if not part: raise OSError('Video range ended early.')
                                data.extend(part)
                        finally:
                            with self.guard: self.connections.discard(active_socket)
                    break
                except (OSError, http.client.HTTPException):
                    if attempt: raise
                    self.log.warning('Retrying an interrupted source range.')
            with self.guard:
                self._check()
                with self.partial.open('r+b') as file:
                    file.seek(start)
                    file.write(data)
                self.available.add(index)
                self._save()
                received = sum(min(self.block_size, self.total - i * self.block_size) for i in self.available)
                if self.progress: self.progress(received, self.total)
                self.log.debug('Source cache: %.1f / %.1f MiB.', received / 1024 ** 2, self.total / 1024 ** 2)
                if len(self.available) == self.count:
                    try:
                        self.partial.replace(self.full)
                        self.complete = True
                        self.manifest.unlink(missing_ok=True)
                        self.log.info('Full PC source is now cached.')
                    except PermissionError:
                        self.log.debug('Source cache rename deferred while a file handle is open.')
            return bytes(data)
        finally:
            with self.guard:
                self.busy.discard(index)
                self.guard.notify_all()

    def close(self):
        with self.guard:
            self.closed = True
            sockets = list(self.clients) + list(self.connections)
        for connection in sockets:
            with contextlib.suppress(OSError): connection.shutdown(socket.SHUT_RDWR)
        self.fetch_pool.shutdown(wait=False, cancel_futures=True)
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)
        with self.guard: self.guard.wait_for(lambda: not self.busy, timeout=25)
