#!/usr/bin/env python3
"""HTTP/2 without TLS, WebSocket over HTTP/2 and HTTP/3, request trailers, QUIC
Retry, connections that change workers, and reloads that finish open requests.

Usage: protocol_gaps_e2e.py ZHTTPD TRAILERS_APP [part...]"""
import asyncio
import http.client
import http.server
import json
import os
from pathlib import Path
import signal
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time

import h2.config
import h2.connection
import h2.errors
import h2.events
from hyperframe.frame import GoAwayFrame
from aioquic.asyncio import connect, QuicConnectionProtocol
from aioquic.h3.connection import H3Connection
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.connection import QuicConnection
from aioquic.quic.events import ConnectionTerminated, StreamReset
from e2e_common import free_port, running

ROOT = Path(__file__).resolve().parents[1]
BINARY, APP = (Path(p).resolve() for p in sys.argv[1:3])
PARTS = sys.argv[3:]
OPENSSL = os.environ.get('OPENSSL_BIN', str(ROOT / 'deps/openssl-install/bin/openssl'))
REUSEPORT = sys.platform == 'linux'
CONNECT_PROTOCOL = 0x8  # SETTINGS_ENABLE_CONNECT_PROTOCOL


def fields(path, method='GET', scheme='https', extra=()):
    return [(b':method', method.encode()), (b':scheme', scheme.encode()),
            (b':authority', b'localhost'), (b':path', path.encode()), *extra]


def tunnel(path, scheme='https', protocol=b'websocket', version=b'13'):
    return fields(path, 'CONNECT', scheme, [(b':protocol', protocol), (b'sec-websocket-version', version)])


def frame(op, data=b''):
    """A masked client WebSocket frame."""
    mask = os.urandom(4)
    size = bytes([len(data) | 128]) if len(data) < 126 else b'\xfe' + struct.pack('!H', len(data))
    return bytes([128 | op]) + size + mask + bytes(x ^ mask[i % 4] for i, x in enumerate(data))


def reply(op, data=b''):
    size = bytes([len(data)]) if len(data) < 126 else b'\x7e' + struct.pack('!H', len(data))
    return bytes([128 | op]) + size + data


class Stream:
    def __init__(self):
        self.status, self.fields, self.body, self.ended, self.reset = None, {}, bytearray(), False, None


class H2:
    """One HTTP/2 connection, with TLS or by prior knowledge."""

    def __init__(self, port, tls=True, split=None):
        self.sock = socket.create_connection(('127.0.0.1', port), timeout=15)
        self.scheme = 'https' if tls else 'http'
        if tls:
            ctx = ssl._create_unverified_context()
            ctx.set_alpn_protocols(['h2'])
            self.sock = ctx.wrap_socket(self.sock, server_hostname='localhost')
            assert self.sock.selected_alpn_protocol() == 'h2'
        self.h = h2.connection.H2Connection(config=h2.config.H2Configuration(
            validate_outbound_headers=False, normalize_outbound_headers=False))
        self.streams, self.goaway, self.closed = {}, [], False
        # h2 takes GOAWAY for the end of the connection, but streams up to its
        # last ID go on (RFC 9113 6.8).
        self.h._frame_dispatch_table[GoAwayFrame] = self.on_goaway
        self.h.initiate_connection()
        if split:
            data = self.h.data_to_send()
            self.sock.sendall(data[:split])
            time.sleep(.1)
            self.sock.sendall(data[split:])
        self.flush()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.sock.close()

    def on_goaway(self, frame):
        self.goaway.append((frame.error_code, frame.last_stream_id))
        return [], []

    def flush(self):
        if data := self.h.data_to_send():
            self.sock.sendall(data)

    def open(self, head, end=True):
        sid = self.h.get_next_available_stream_id()
        self.streams[sid] = Stream()
        self.h.send_headers(sid, head, end_stream=end)
        self.flush()
        return sid

    def send(self, sid, data, end=False):
        while data:
            self.until(lambda: self.h.local_flow_control_window(sid) > 0, 'flow control')
            n = min(len(data), self.h.local_flow_control_window(sid), self.h.max_outbound_frame_size)
            self.h.send_data(sid, data[:n], end_stream=end and n == len(data))
            self.flush()
            data = data[n:]

    def step(self):
        try:
            data = self.sock.recv(65536)
        except ConnectionResetError:
            data = b''
        if not data:
            self.closed = True
            return
        for e in self.h.receive_data(data):
            s = self.streams.get(getattr(e, 'stream_id', None))
            if s is None:
                continue
            if isinstance(e, h2.events.ResponseReceived):
                s.fields = dict(e.headers)
                s.status = int(s.fields[b':status'])
            elif isinstance(e, h2.events.DataReceived):
                s.body.extend(e.data)
                self.h.acknowledge_received_data(e.flow_controlled_length, e.stream_id)
            elif isinstance(e, h2.events.StreamEnded):
                s.ended = True
            elif isinstance(e, h2.events.StreamReset):
                s.reset = e.error_code
        try:
            self.flush()
        except OSError:
            pass

    def until(self, done, what):
        deadline = time.monotonic() + 15
        while not done():
            assert not self.closed, f'connection closed while waiting for {what}'
            assert time.monotonic() < deadline, f'timeout while waiting for {what}'
            self.step()

    def finish(self, sid):
        s = self.streams[sid]
        self.until(lambda: s.ended or s.reset is not None, f'stream {sid}')
        assert s.reset is None, f'stream {sid} reset: {s.reset}'
        return s.status, bytes(s.body)

    def get(self, path):
        return self.finish(self.open(fields(path, scheme=self.scheme)))


class H3(QuicConnectionProtocol):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.http = H3Connection(self._quic)
        self.streams, self.terminated, self.changed = {}, None, asyncio.Event()

    def quic_event_received(self, event):
        if isinstance(event, ConnectionTerminated):
            self.terminated = event
        elif isinstance(event, StreamReset) and event.stream_id in self.streams:
            self.streams[event.stream_id].reset = event.error_code
        for e in self.http.handle_event(event):
            s = self.streams.get(getattr(e, 'stream_id', None))
            if s is None:
                continue
            if isinstance(e, HeadersReceived):
                s.fields = dict(e.headers)
                s.status = int(s.fields[b':status'])
            elif isinstance(e, DataReceived):
                s.body.extend(e.data)
            s.ended = s.ended or e.stream_ended
        self.changed.set()

    def open(self, head, end=True):
        sid = self._quic.get_next_available_stream_id()
        self.streams[sid] = Stream()
        self.http.send_headers(sid, head, end_stream=end)
        self.transmit()
        return sid

    def send(self, sid, data, end=False):
        self.http.send_data(sid, data, end_stream=end)
        self.transmit()

    async def until(self, done, what, closed=False):
        async def wait():
            while not done():
                assert closed or self.terminated is None, f'{self.terminated} while waiting for {what}'
                self.changed.clear()
                await self.changed.wait()
        try:
            await asyncio.wait_for(wait(), 15)
        except asyncio.TimeoutError:
            raise AssertionError(f'timeout while waiting for {what}') from None

    async def finish(self, sid):
        s = self.streams[sid]
        await self.until(lambda: s.ended or s.reset is not None, f'stream {sid}')
        assert s.reset is None, f'stream {sid} reset: {s.reset}'
        return s.status, bytes(s.body)

    async def get(self, path):
        return await self.finish(self.open(fields(path)))


def h3(port, **kwargs):
    cfg = QuicConfiguration(is_client=True, alpn_protocols=['h3'], verify_mode=ssl.CERT_NONE, **kwargs)
    return connect('127.0.0.1', port, configuration=cfg, create_protocol=H3)


def h1(port, path, tls=False):
    conn = (http.client.HTTPSConnection('127.0.0.1', port, timeout=10, context=ssl._create_unverified_context())
            if tls else http.client.HTTPConnection('127.0.0.1', port, timeout=10))
    try:
        conn.request('GET', path)
        r = conn.getresponse()
        return r.status, r.read()
    finally:
        conn.close()


# HTTP/2 without TLS and WebSocket

def toml(temp, port, cert=None, retry=False):
    config = temp / f'{port}.toml'
    text = f'[server]\ncompatibility = "self"\n[http]\nlisten = "127.0.0.1:{port}"\nresponse = "plain"\nhttp2 = true\n'
    if cert:
        text += 'http3 = true\n' + ('quic_retry = true\n' if retry else '')
        text += f'[http.tls]\ncertificate = "{cert[0]}"\nkey = "{cert[1]}"\n'
    text += '[[http.routes]]\npath = "/ws"\nwebsocket = true\n'
    config.write_text(text)
    return [BINARY, '-c', config]


def h2_websocket(client):
    assert client.get('/') == (200, b'plain')
    assert client.h.remote_settings.get(CONNECT_PROTOCOL) == 1, 'extended CONNECT is not offered'
    sid = client.open(tunnel('/ws', client.scheme), end=False)
    s = client.streams[sid]
    client.until(lambda: s.status is not None, 'the tunnel')
    assert s.status == 200 and not s.ended, (s.status, s.ended)
    assert b'sec-websocket-accept' not in s.fields and b'upgrade' not in s.fields, s.fields
    # Other requests go on beside an open tunnel.
    assert client.get('/') == (200, b'plain')
    # A cancelled tunnel leaves the connection alone.
    client.h.reset_stream(sid)
    sid = client.open(tunnel('/ws', client.scheme), end=False)
    s = client.streams[sid]
    big = os.urandom(40000)
    whole, first = frame(2, big), frame(1, b'hello')
    # A frame may be split anywhere.
    client.send(sid, first[:3])
    client.send(sid, first[3:])
    client.until(lambda: len(s.body) >= len(reply(1, b'hello')), 'the echo')
    assert bytes(s.body) == reply(1, b'hello'), s.body
    del s.body[:]
    for i in range(0, len(whole), 9000):
        client.send(sid, whole[i:i + 9000])
    client.until(lambda: len(s.body) >= len(reply(2, big)), 'the large echo')
    assert bytes(s.body) == reply(2, big)
    del s.body[:]
    client.send(sid, frame(8, struct.pack('!H', 1000)))
    assert client.finish(sid) == (200, reply(8, struct.pack('!H', 1000)))
    # Not a WebSocket location.
    assert client.finish(client.open(tunnel('/', client.scheme), end=False))[0] == 501
    # A tunnel for another protocol ends only its own stream.
    other = client.streams[client.open(tunnel('/ws', client.scheme, protocol=b'connect-udp'), end=False)]
    client.until(lambda: other.reset is not None, 'the reset')
    assert client.finish(client.open(tunnel('/ws', client.scheme, version=b'12'), end=False))[0] == 400
    assert client.get('/') == (200, b'plain')


async def h3_websocket(port):
    async with h3(port) as client:
        assert await client.get('/') == (200, b'plain')
        assert client.http.received_settings.get(CONNECT_PROTOCOL) == 1, 'extended CONNECT is not offered'
        sid = client.open(tunnel('/ws'), end=False)
        s = client.streams[sid]
        await client.until(lambda: s.status is not None, 'the tunnel')
        assert s.status == 200 and not s.ended, (s.status, s.ended)
        assert await client.get('/') == (200, b'plain')
        for data in (b'hello', os.urandom(40000)):
            whole = frame(2, data)
            for i in range(0, len(whole), 9000):
                client.send(sid, whole[i:i + 9000])
            want = reply(2, data)
            await client.until(lambda: len(s.body) >= len(want), 'the echo')
            assert bytes(s.body) == want
            del s.body[:]
        client.send(sid, frame(8, struct.pack('!H', 1000)))
        assert await client.finish(sid) == (200, reply(8, struct.pack('!H', 1000)))
        assert (await client.finish(client.open(tunnel('/'), end=False)))[0] == 501
        other = client.streams[client.open(tunnel('/ws', protocol=b'connect-udp'), end=False)]
        await client.until(lambda: other.reset is not None, 'the reset')
        assert await client.get('/') == (200, b'plain')


def part_h2c(temp, cert):
    port = free_port()
    with running(toml(temp, port), port):
        with H2(port, tls=False) as client:
            h2_websocket(client)
        for split in (1, 3, 23, 24, 30):
            with H2(port, tls=False, split=split) as client:
                assert client.get('/') == (200, b'plain')
        assert h1(port, '/') == (200, b'plain')
        # Looks like the preface, but is not.
        with socket.create_connection(('127.0.0.1', port), timeout=5) as sock:
            sock.sendall(b'PRI * HTTP/2.0\r\n\r\nXX\r\n\r\n')
            assert not sock.recv(100).startswith(b'\x00'), 'answered with HTTP/2'


def part_websocket(temp, cert):
    port = free_port()
    with running(toml(temp, port, cert), port):
        with H2(port) as client:
            h2_websocket(client)
        asyncio.run(h3_websocket(port))


# QUIC Retry

class RetryCounter(H3):
    retries = 0

    def datagram_received(self, data, addr):
        # Long header, version 1, packet type 3.
        if data[0] & 0xf0 == 0xf0 and data[1:5] == b'\0\0\0\1':
            type(self).retries += 1
        super().datagram_received(data, addr)


async def h3_retry(port, expected):
    RetryCounter.retries = 0
    cfg = QuicConfiguration(is_client=True, alpn_protocols=['h3'], verify_mode=ssl.CERT_NONE)
    async with connect('127.0.0.1', port, configuration=cfg, create_protocol=RetryCounter) as client:
        assert await client.get('/') == (200, b'plain')
    assert RetryCounter.retries == expected, RetryCounter.retries


def part_retry(temp, cert):
    for retry in (False, True):
        port = free_port()
        with running(toml(temp, port, cert, retry), port):
            asyncio.run(h3_retry(port, int(retry)))


# Request trailers

def h1_trailers(port, trailers):
    sock = socket.create_connection(('127.0.0.1', port), timeout=10)
    with ssl._create_unverified_context().wrap_socket(sock, server_hostname='localhost') as sock:
        sock.sendall(b'POST /trailers HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n'
                     b'4\r\nbody\r\n0\r\n' + trailers + b'\r\n')
        data = b''
        while part := sock.recv(65536):
            data += part
    head, body = data.split(b'\r\n\r\n', 1)
    return int(head.split()[1]), body


async def h3_trailers(port, trailers):
    async with h3(port) as client:
        sid = client.open(fields('/trailers', 'POST'), end=False)
        client.send(sid, b'body')
        client.http.send_headers(sid, trailers, end_stream=True)
        client.transmit()
        return await client.finish(sid)


def h2_trailers(port, trailers):
    with H2(port) as client:
        sid = client.open(fields('/trailers', 'POST'), end=False)
        client.send(sid, b'body')
        client.h.send_headers(sid, trailers, end_stream=True)
        client.flush()
        return client.finish(sid)


def part_trailers(temp, cert):
    port = free_port()
    want = {'body': 'body', 'checksum': 'abc', 'count': 1}
    none = {'body': 'body', 'checksum': None, 'count': 0}
    # Fields that decide about a request before its body are left out.
    fine, forbidden = [(b'x-checksum', b'abc'), (b'cookie', b'a=1')], [(b'authorization', b'Bearer x')]
    with running([APP, f'127.0.0.1:{port}', *cert], port):
        for call in (h2_trailers, lambda p, t: asyncio.run(h3_trailers(p, t)),
                     lambda p, t: h1_trailers(p, b''.join(n + b': ' + v + b'\r\n' for n, v in t))):
            for trailers, expected in ((fine, want), (forbidden, none)):
                status, body = call(port, trailers)
                assert status == 200 and json.loads(body) == expected, (status, body)
        assert h1_trailers(port, b'broken line\r\n')[0] == 400


# Reload, several workers

class Upstream(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def answer(self, body):
        self.send_response(200)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        time.sleep(2)
        self.answer(b'slow')

    def do_POST(self):
        self.answer(self.rfile.read(int(self.headers['Content-Length'])))

    def log_message(self, *_):
        pass


class Cluster:
    """Two workers, HTTP/2 and HTTP/3 on one port, reloaded at will."""

    def __init__(self, temp, cert, upstream):
        self.port, self.temp, self.generation = free_port(), temp, 1
        self.file, self.cert, self.upstream = temp / 'cluster.conf', cert, upstream
        self.write()

    def write(self):
        reuseport = ' reuseport' if REUSEPORT else ''
        self.file.write_text(f'''worker_processes 2;
pid {self.temp}/cluster.pid;
events {{ worker_connections 256; }}
http {{
    access_log off;
    http2 on;
    server {{
        listen 127.0.0.1:{self.port} ssl;
        listen 127.0.0.1:{self.port} quic{reuseport};
        ssl_certificate {self.cert[0]};
        ssl_certificate_key {self.cert[1]};
        location = /generation {{ return 200 "{self.generation}"; }}
        location = /pid {{ return 200 "$pid"; }}
        location / {{ proxy_pass http://127.0.0.1:{self.upstream}; }}
    }}
}}
''')

    def running(self):
        return running([BINARY, '-p', f'{self.temp}/', '-c', self.file], self.port, pid_file=self.temp / 'cluster.pid')

    def reload(self, process):
        self.generation += 1
        self.write()
        process.send_signal(signal.SIGHUP)
        deadline = time.monotonic() + 10
        while h1(self.port, '/generation', tls=True)[1] != str(self.generation).encode():
            assert time.monotonic() < deadline, 'reload did not happen'
            time.sleep(.02)


def part_h2_reload(temp, cert):
    with upstream() as port:
        cluster = Cluster(temp, cert, port)
        with cluster.running() as process, H2(cluster.port) as client, H2(cluster.port) as idle:
            assert client.get('/generation') == (200, b'1') and idle.get('/generation') == (200, b'1')
            slow = client.open(fields('/slow'))
            upload = client.open(fields('/upload', 'POST', extra=[(b'content-length', b'8')]), end=False)
            client.send(upload, b'half')
            time.sleep(.3)
            cluster.reload(process)
            # The rest of a body still arrives after the reload.
            client.send(upload, b'half', end=True)
            assert client.finish(upload) == (200, b'halfhalf')
            assert client.finish(slow) == (200, b'slow')
            for c in (client, idle):
                while not c.closed:
                    c.step()
                assert c.goaway and all(code == h2.errors.ErrorCodes.NO_ERROR for code, _ in c.goaway), c.goaway
            assert client.goaway[-1][1] == max(client.streams), client.goaway


async def h3_reload(cluster, process):
    loop = asyncio.get_running_loop()
    async with h3(cluster.port) as client, h3(cluster.port) as other:
        assert await client.get('/generation') == (200, b'1') and await other.get('/generation') == (200, b'1')
        work = []
        for c in (client, other):
            slow = c.open(fields('/slow'))
            upload = c.open(fields('/upload', 'POST', extra=[(b'content-length', b'8')]), end=False)
            c.send(upload, b'half')
            work.append((c, slow, upload))
        await asyncio.sleep(.3)
        # Two reloads: three generations read the same sockets' datagrams.
        for _ in range(2):
            await loop.run_in_executor(None, cluster.reload, process)
            # A new client is served by the new generation meanwhile.
            for _ in range(6):
                async with h3(cluster.port) as new:
                    assert await new.get('/generation') == (200, str(cluster.generation).encode())
        for c, slow, upload in work:
            c.send(upload, b'half', end=True)
            assert await c.finish(upload) == (200, b'halfhalf')
            assert await c.finish(slow) == (200, b'slow')
        for c, _, _ in work:
            await c.until(lambda: c.terminated is not None, 'the close', closed=True)
            assert c.terminated.error_code == 0x100, c.terminated


def part_h3_reload(temp, cert):
    with upstream() as port:
        cluster = Cluster(temp, cert, port)
        with cluster.running() as process:
            asyncio.run(h3_reload(cluster, process))


async def h3_quit(cluster, process):
    """A graceful stop waits for the requests of every generation."""
    loop = asyncio.get_running_loop()
    async with h3(cluster.port) as old:
        assert await old.get('/generation') == (200, b'1')
        first = old.open(fields('/slow'))
        await asyncio.sleep(.2)
        await loop.run_in_executor(None, cluster.reload, process)
        async with h3(cluster.port) as new:
            assert await new.get('/generation') == (200, b'2')
            second = new.open(fields('/slow'))
            await asyncio.sleep(.2)
            process.send_signal(signal.SIGQUIT)
            assert await old.finish(first) == (200, b'slow')
            assert await new.finish(second) == (200, b'slow')
    code = await loop.run_in_executor(None, lambda: process.wait(timeout=10))
    assert code == 0, code


def part_quit(temp, cert):
    with upstream() as port:
        cluster = Cluster(temp, cert, port)
        with cluster.running() as process:
            asyncio.run(h3_quit(cluster, process))


async def h3_migration(port):
    """The kernel picks a reuseport socket by the client's address, so a client
    that changes it can reach another worker than the one it is connected to."""
    loop = asyncio.get_running_loop()
    cfg = QuicConfiguration(is_client=True, alpn_protocols=['h3'], verify_mode=ssl.CERT_NONE)
    protocol = H3(QuicConnection(configuration=cfg))
    paths = [(await loop.create_datagram_endpoint(lambda: protocol, local_addr=('127.0.0.1', 0)))[0]]
    try:
        protocol.connect(('127.0.0.1', port))
        await asyncio.wait_for(protocol.wait_connected(), 10)
        status, pid = await protocol.get('/pid')
        assert status == 200
        # One of ten new ports misses the first worker with near certainty.
        for i in range(10):
            paths.append((await loop.create_datagram_endpoint(lambda: protocol, local_addr=('127.0.0.1', 0)))[0])
            if i % 3 == 0:
                protocol._quic.change_connection_id()
            assert await protocol.get('/pid') == (200, pid), 'served by another worker'
        protocol.close()
        await protocol.wait_closed()
    finally:
        for transport in paths:
            transport.close()


def part_migration(temp, cert):
    with upstream() as port:
        cluster = Cluster(temp, cert, port)
        with cluster.running():
            asyncio.run(h3_migration(cluster.port))


class upstream:
    def __enter__(self):
        self.server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Upstream)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        return self.server.server_port

    def __exit__(self, *_):
        self.server.shutdown()
        self.server.server_close()


def main():
    parts = {name[5:]: f for name, f in globals().items() if name.startswith('part_')}
    for name in PARTS or parts:
        with tempfile.TemporaryDirectory(prefix='zhttpd-gaps-') as temp:
            temp = Path(temp)
            cert = temp / 'cert.pem', temp / 'key.pem'
            subprocess.run([OPENSSL, 'req', '-config', '/dev/null', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
                            '-subj', '/CN=localhost', '-keyout', str(cert[1]), '-out', str(cert[0])],
                           check=True, capture_output=True)
            parts[name](temp, cert)
        print(f'PASS: {name}', flush=True)


if __name__ == '__main__':
    main()
