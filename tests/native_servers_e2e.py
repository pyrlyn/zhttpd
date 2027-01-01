#!/usr/bin/env python3
"""Several servers and addresses in one native TOML file: names, certificates,
defaults, Alt-Svc, ACME and reload. The ACME part uses cached certificates and no CA."""
import asyncio
from pathlib import Path
import signal
import socket
import ssl
import subprocess
import sys
import tempfile
import time

from aioquic.asyncio import connect, QuicConnectionProtocol
from aioquic.h3.connection import H3Connection
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic.quic.configuration import QuicConfiguration
from e2e_common import free_port, running
from tls_common import atomic, der, pair, pem_cert, pem_key

BINARY = Path(sys.argv[1]).resolve()


def exchange(sock, host, path):
    sock.sendall(f'GET {path} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n'.encode())
    data = b''
    while part := sock.recv(65536):
        data += part
    head, body = data.split(b'\r\n\r\n', 1)
    lines = head.decode().split('\r\n')
    fields = [tuple(line.split(': ', 1)) for line in lines[1:]]
    return int(lines[0].split()[1]), {k.lower(): v for k, v in fields}, body


def plain(port, host='localhost', path='/', address='127.0.0.1'):
    with socket.create_connection((address, port), timeout=5) as sock:
        return exchange(sock, host, path)


def secure(port, sni, path='/', host=None, address='127.0.0.1'):
    """The certificate and the answer for a server name."""
    ctx = ssl._create_unverified_context()
    with socket.create_connection((address, port), timeout=5) as raw, ctx.wrap_socket(raw, server_hostname=sni) as sock:
        return sock.getpeercert(binary_form=True), exchange(sock, host or sni, path)


class H3(QuicConnectionProtocol):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.http, self.fields, self.body = H3Connection(self._quic), {}, b''
        self.done = asyncio.get_running_loop().create_future()

    def quic_event_received(self, event):
        for e in self.http.handle_event(event):
            if isinstance(e, HeadersReceived):
                self.fields = {k.decode(): v.decode() for k, v in e.headers}
            elif isinstance(e, DataReceived):
                self.body += e.data
            if getattr(e, 'stream_ended', False) and not self.done.done():
                self.done.set_result(None)


async def h3(port, host):
    cfg = QuicConfiguration(is_client=True, alpn_protocols=['h3'], server_name=host, verify_mode=ssl.CERT_NONE)
    async with connect('127.0.0.1', port, configuration=cfg, create_protocol=H3) as client:
        sid = client._quic.get_next_available_stream_id()
        client.http.send_headers(sid, [(b':method', b'GET'), (b':scheme', b'https'), (b':authority', host.encode()),
                                       (b':path', b'/')], end_stream=True)
        client.transmit()
        await asyncio.wait_for(client.done, 10)
        return der(client._quic.tls._peer_certificate), client.fields, client.body


def write_pair(root, name):
    cert, key = pair()
    atomic(root / f'{name}.crt', pem_cert(cert))
    atomic(root / f'{name}.key', pem_key(key))
    return der(cert)


def manual(root):
    first, second, web = free_port(), free_port(), free_port()
    one, two = write_pair(root, 'one'), write_pair(root, 'two')
    (root / 'public').mkdir()
    (root / 'public/index.html').write_text('files')
    config = root / 'config.toml'
    text = f'''[server]
compatibility = "self"
pid = "master.pid"

[http]
listen = ["127.0.0.1:{first}", "127.0.0.1:{second}"]
server_names = ["one.test", "www.one.test"]
http2 = true
http3 = true
alt_svc = true
response = "one"
[http.tls]
certificate = "one.crt"
key = "one.key"

[[http.servers]]
listen = "127.0.0.1:{first}"
server_names = ["*.two.test"]
alt_svc = 'h3=":443"'
[http.servers.tls]
certificate = "two.crt"
key = "two.key"
[[http.servers.routes]]
path = "/"
response = "two"
[[http.servers.routes]]
path = "/gone"
status = 410
response = "gone"

[[http.servers]]                 # plain, although [http] turns HTTP/3 on
listen = ["127.0.0.1:{web}", "127.0.0.2:{web}"]
server_names = ["one.test"]
root = "public"
[[http.servers]]
listen = "127.0.0.1:{web}"
response = "anyone"
'''
    if sys.platform != 'linux':  # other systems have only 127.0.0.1
        text = text.replace(f', "127.0.0.2:{web}"', '')
    config.write_text(text)
    subprocess.run([BINARY, '-t', '-c', config], check=True)
    with running([BINARY, '-c', config], first, pid_file=root / 'master.pid') as process:
        for port in (first, second):
            for name in ('one.test', 'www.one.test'):
                cert, (status, fields, body) = secure(port, name)
                assert (cert, status, body) == (one, 200, b'one'), (port, name, status, body)
                # The port the client reached, not a fixed one.
                assert fields['alt-svc'] == f'h3=":{port}"; ma=86400', fields
        cert, (status, fields, body) = secure(first, 'a.two.test')
        assert (cert, status, body) == (two, 200, b'two') and fields['alt-svc'] == 'h3=":443"', (status, fields, body)
        assert secure(first, 'a.two.test', '/gone')[1][0] == 410
        # Unknown names get the first server, also where the second is not served.
        assert secure(first, 'unknown.test')[0] == one and secure(first, 'two.test')[1][2] == b'one'
        assert secure(second, 'a.two.test')[0] == one
        # The advertised address answers HTTP/3 with the right certificate.
        for port, name, want in ((first, 'one.test', one), (second, 'one.test', one), (first, 'a.two.test', two)):
            cert, fields, body = asyncio.run(h3(port, name))
            assert cert == want and body == (b'one' if want == one else b'two'), (port, name, body)
        status, fields, body = plain(web, 'one.test')
        assert (status, body) == (200, b'files') and 'alt-svc' not in fields, (status, fields, body)
        assert plain(web, 'other.test')[2] == b'anyone'
        if sys.platform == 'linux':
            # Only the first of the two is on this address, so it takes every name.
            assert plain(web, 'other.test', address='127.0.0.2')[2] == b'files'
        # A reload can add a server and an address.
        added = free_port()
        config.write_text(text + f'''[[http.servers]]
listen = ["127.0.0.1:{web}", "127.0.0.1:{added}"]
server_names = ["new.test"]
response = "new"
''')
        process.send_signal(signal.SIGHUP)
        deadline = time.monotonic() + 10
        while plain(web, 'new.test')[2] != b'new':
            assert time.monotonic() < deadline, 'the new server did not appear'
            time.sleep(.05)
        assert plain(added, 'any.test')[2] == b'new'
        assert plain(web, 'one.test')[2] == b'files' and secure(first, 'a.two.test')[0] == two


def acme(root):
    """ACME, manual and plain servers in one file."""
    port, web = free_port(), free_port()
    storage = root / 'cache/certificates'
    storage.mkdir(parents=True)
    managed, own = write_pair(storage, 'managed.test'), write_pair(root, 'own')
    config = root / 'config.toml'
    servers = f'''[server]
compatibility = "self"
[[http.servers]]
listen = "127.0.0.1:{port}"
server_names = ["managed.test"]
response = "managed"
[http.servers.tls]
acme = true
[[http.servers]]
listen = "127.0.0.1:{port}"
server_names = ["own.test"]
response = "own"
[http.servers.tls]
certificate = "own.crt"
key = "own.key"
[[http.servers]]
listen = "127.0.0.1:{web}"
server_names = ["managed.test"]
[[http.servers.routes]]
path = "/"
status = 301
response = "https://managed.test/"
'''
    record = f'''[[acme.certificates]]
name = "managed"
domain = "managed.test"
email = "test@example.test"
accept_terms = true
client = "./no-client"
storage = "cache"
http_port = {free_port()}
renew_before_days = 1
check_interval_seconds = 3600
'''
    config.write_text(servers + record)
    with running([BINARY, '-c', config], port):
        cert, answer = secure(port, 'managed.test')
        assert cert == managed and answer[2] == b'managed', answer
        cert, answer = secure(port, 'own.test')
        assert cert == own and answer[2] == b'own', answer
        status, fields, _ = plain(web, 'managed.test')
        assert status == 301 and fields['location'] == 'https://managed.test/', (status, fields)
    # A managed server needs a certificate for each of its names.
    config.write_text(servers.replace('server_names = ["managed.test"]', 'server_names = ["managed.test", "more.test"]', 1) + record)
    result = subprocess.run([BINARY, '-t', '-c', config], capture_output=True, text=True)
    assert result.returncode != 0 and 'cover every name' in result.stdout + result.stderr, result
    config.write_text(servers.replace('acme = true', 'acme = false') + record)
    assert subprocess.run([BINARY, '-t', '-c', config], capture_output=True).returncode != 0


for part in (manual, acme):
    with tempfile.TemporaryDirectory(prefix='zhttpd-servers-') as directory:
        part(Path(directory))
print('PASS: several native servers, addresses, names, certificates, defaults, Alt-Svc, HTTP/3, ACME selection and reload')
