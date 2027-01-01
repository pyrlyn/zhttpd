#!/usr/bin/env python3
"""Upstream connections: reuse and its limits, choice of server, https and Unix sockets."""
import concurrent.futures
import contextlib
import http.client
import os
from pathlib import Path
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time
from e2e_common import free_port, running

binary = Path(sys.argv[1]).resolve()
KEEP = b'HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok'


class Request:
    def __init__(self, line, headers, body, connection, number):
        self.method, self.target = line.split()[:2]
        self.headers, self.body, self.connection, self.number = headers, body, connection, number


class Backend:
    """An HTTP/1.1 server that numbers its connections. `answer(request)` returns raw
    bytes, or (bytes, True) to close the connection afterwards."""
    def __init__(self, answer=lambda request: KEEP, path=None, context=None):
        self.answer, self.context = answer, context
        self.lock = threading.Lock()
        self.accepted, self.open, self.requests, self.names = 0, 0, [], []
        if path:
            self.socket = socket.socket(socket.AF_UNIX); self.socket.bind(str(path))
        else:
            self.socket = socket.socket(); self.socket.bind(('127.0.0.1', 0))
            self.port = self.socket.getsockname()[1]
        self.socket.listen(64)
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        with contextlib.suppress(OSError):
            while True:
                peer, _ = self.socket.accept()
                with self.lock:
                    self.accepted += 1; self.open += 1
                    number = self.accepted
                threading.Thread(target=self.serve, args=(peer, number), daemon=True).start()

    def serve(self, peer, number):
        try:
            peer.settimeout(30)
            if self.context: peer = self.context.wrap_socket(peer, server_side=True)
            self.exchange(peer, number)
        except (OSError, ValueError):
            pass
        finally:
            with self.lock: self.open -= 1
            peer.close()

    def exchange(self, peer, number):
        with peer.makefile('rb') as stream:
            while line := stream.readline():
                headers = http.client.parse_headers(stream)
                body = stream.read(int(headers.get('Content-Length', 0)))
                request = Request(line.decode(), headers, body, peer, number)
                with self.lock: self.requests.append(request)
                reply = self.answer(request)
                data, close = reply if isinstance(reply, tuple) else (reply, False)
                peer.sendall(data)
                if close: return

    def close(self):
        # Wakes the thread that waits in accept().
        with contextlib.suppress(OSError): self.socket.shutdown(socket.SHUT_RDWR)
        self.socket.close()


def fetch(port, target='/', method='GET', body=None, headers=None):
    client = http.client.HTTPConnection('127.0.0.1', port, timeout=20)
    try:
        client.request(method, target, body, headers or {})
        response = client.getresponse()
        return response.status, response.read()
    finally:
        client.close()


@contextlib.contextmanager
def server(root, blocks, locations, native=False, env=None):
    port = free_port()
    config = root/'upstream.conf'
    config.write_text(f'''error_log "{root}/error.log" info;
events {{}}
http {{
  access_log off;
  {blocks}
  server {{ listen 127.0.0.1:{port}; client_max_body_size 32m; {locations} }}
}}
''')
    (root/'error.log').unlink(missing_ok=True)
    with running([binary, '-c', config], port, env=env):
        yield port


def eventually(check, message):
    for _ in range(200):
        if check(): return
        time.sleep(.02)
    raise AssertionError(message)


def reuse(root):
    chunked = b'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n'
    replies = {
        '/chunked': (chunked, b'abc', 200), '/none': (b'HTTP/1.1 204 No Content\r\n\r\n', b'', 204),
        '/early': (b'HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 103 Early Hints\r\nLink: </a>\r\n\r\n' + KEEP, b'ok', 200),
    }
    backend = Backend(lambda request: replies.get(request.target, (KEEP,))[0] if request.method != 'HEAD' else b'HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n')
    with server(root, '', f'location / {{ proxy_pass http://127.0.0.1:{backend.port}; }}') as port:
        for _ in range(3):
            assert fetch(port) == (200, b'ok')
            assert fetch(port, '/', 'HEAD') == (200, b'')
            assert fetch(port, '/post', 'POST', b'x' * 200000) == (200, b'ok')
            for target, (_, body, status) in replies.items(): assert fetch(port, target) == (status, body), target
        assert backend.accepted == 1, backend.accepted
        assert all('Connection' not in request.headers for request in backend.requests)
        assert [len(request.body) for request in backend.requests if request.method == 'POST'] == [200000] * 3
    eventually(lambda: backend.open == 0, 'the connection outlived the server')

    # A limit on idle connections, on requests for each, and on idle time.
    slow = Backend(lambda request: (time.sleep(.3), KEEP)[1])
    with server(root, f'upstream slow {{ server 127.0.0.1:{slow.port}; keepalive 2; keepalive_timeout 1s; }}',
                'location / { proxy_pass http://slow; }') as port:
        with concurrent.futures.ThreadPoolExecutor(6) as pool:
            assert [r[0] for r in pool.map(lambda _: fetch(port), range(6))] == [200] * 6
        assert slow.accepted == 6
        eventually(lambda: slow.open == 2, 'more idle connections than `keepalive`')
        eventually(lambda: slow.open == 0, '`keepalive_timeout` is not applied')
    for settings, connections, header in (('keepalive_requests 3;', 3, None), ('keepalive 0;', 7, 'close')):
        backend = Backend()
        with server(root, f'upstream app {{ server 127.0.0.1:{backend.port}; {settings} }}', 'location / { proxy_pass http://app; }') as port:
            for _ in range(7): assert fetch(port) == (200, b'ok')
            assert backend.accepted == connections, (settings, backend.accepted)
            assert {request.headers.get('Connection') for request in backend.requests} == {header}


def unsafe(root):
    """What one response leaves on a connection must never reach the next request."""
    poison = b'HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nPOISON'
    replies = {
        '/extra': KEEP + poison,
        '/chunked-extra': b'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n' + poison,
        '/both': b'HTTP/1.1 200 OK\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nok\r\n0\r\n\r\n',
        '/no-body': b'HTTP/1.1 204 No Content\r\n\r\n' + poison,
        '/close': b'HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 2\r\n\r\nok',
        '/old': b'HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\nok',
        '/until-close': (b'HTTP/1.1 200 OK\r\n\r\nok', True),
    }
    def late(request):
        if request.target == '/late':
            request.connection.sendall(KEEP)
            time.sleep(.1)
            return poison
        return replies.get(request.target, KEEP)
    backend = Backend(late)
    with server(root, '', f'location / {{ proxy_pass http://127.0.0.1:{backend.port}; }}') as port:
        for target in replies:
            before = backend.accepted
            status, body = fetch(port, target)
            assert (status, body) == ((204, b'') if target == '/no-body' else (200, b'ok')), (target, body)
            assert fetch(port, '/next') == (200, b'ok'), target
            assert backend.requests[-1].number != backend.requests[-2].number, target
            assert backend.accepted > before, target
        # The same when the excess comes while the connection is idle.
        assert fetch(port, '/late') == (200, b'ok')
        time.sleep(.3)
        assert fetch(port, '/next') == (200, b'ok')
        assert backend.requests[-1].number != backend.requests[-2].number

    # The server closes the connection: while idle, or as the next request arrives.
    seen = {}
    def closing(request):
        if request.target == '/idle': return KEEP, True
        if request.target == '/race':
            seen[request.number] = seen.get(request.number, 0) + 1
            if seen[request.number] > 1: return b'', True
        return KEEP
    backend = Backend(closing)
    with server(root, '', f'location / {{ proxy_pass http://127.0.0.1:{backend.port}; }}') as port:
        for method in ('GET', 'POST', 'GET', 'POST'): assert fetch(port, '/idle', method, b'data') == (200, b'ok')
        for _ in range(4): assert fetch(port, '/race') == (200, b'ok')
        # A POST may have been carried out, so it is not sent a second time.
        count = len(backend.requests)
        assert [fetch(port, '/race', 'POST', b'x')[0] for _ in range(2)].count(502) == 1
        assert len(backend.requests) == count + 2


def balance(root):
    one, two, spare = Backend(), Backend(), Backend()
    dead = free_port()
    with server(root, f'''upstream app {{
        server 127.0.0.1:{one.port} weight=3;
        server 127.0.0.1:{two.port};
        server 127.0.0.1:{spare.port} backup;
        server 127.0.0.1:{dead} down;
      }}''', 'location / { proxy_pass http://app; }') as port:
        for _ in range(16): assert fetch(port)[0] == 200
        assert (len(one.requests), len(two.requests), len(spare.requests)) == (12, 4, 0)
        assert (one.accepted, two.accepted) == (1, 1)

    # A failed server is left alone for fail_timeout, then tried again.
    attempts = []
    broken = Backend(lambda request: (attempts.append(1), (b'', True))[1])
    spare = Backend()
    with server(root, f'upstream app {{ server 127.0.0.1:{broken.port} max_fails=2 fail_timeout=2s; server 127.0.0.1:{spare.port} backup; }}',
                'location / { proxy_pass http://app; } location /once { proxy_next_upstream off; proxy_pass http://app; }') as port:
        for _ in range(6): assert fetch(port) == (200, b'ok')
        assert len(attempts) == 2 and len(spare.requests) == 6, (len(attempts), len(spare.requests))
        time.sleep(2.6)
        assert fetch(port) == (200, b'ok')
        assert len(attempts) == 3, len(attempts)
        time.sleep(2.6)
        assert fetch(port, '/once')[0] == 502

    # A request that is not idempotent goes to another server only if none has seen it.
    broken, spare = Backend(lambda request: (b'', True)), Backend()
    with server(root, f'upstream app {{ server 127.0.0.1:{broken.port}; server 127.0.0.1:{spare.port} backup; }}'
                f'upstream gone {{ server 127.0.0.1:{dead}; server 127.0.0.1:{spare.port} backup; }}',
                'location / { proxy_pass http://app; } location /gone { proxy_pass http://gone; }') as port:
        assert fetch(port, '/gone', 'POST', b'x') == (200, b'ok')
        assert fetch(port, '/', 'POST', b'x')[0] == 502 and len(spare.requests) == 1

    # Timeouts count as failures too.
    hung, spare = Backend(lambda request: (time.sleep(3), KEEP)[1]), Backend()
    with server(root, f'upstream app {{ server 127.0.0.1:{hung.port}; server 127.0.0.1:{spare.port} backup; }}',
                'proxy_read_timeout 1s; location / { proxy_pass http://app; }') as port:
        assert fetch(port) == (200, b'ok') and fetch(port) == (200, b'ok')
        assert len(hung.requests) == 1 and len(spare.requests) == 2

    # max_conns limits what is in progress; the server is free again afterwards.
    slow = Backend(lambda request: (time.sleep(.5), KEEP)[1])
    with server(root, f'upstream app {{ server 127.0.0.1:{slow.port} max_conns=2; }}', 'location / { proxy_pass http://app; }') as port:
        with concurrent.futures.ThreadPoolExecutor(5) as pool:
            assert sorted(r[0] for r in pool.map(lambda _: fetch(port), range(5))) == [200, 200, 502, 502, 502]
        assert fetch(port) == (200, b'ok')


def certificate(root, name, subject):
    key, cert = root/f'{name}.key', root/f'{name}.pem'
    subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2', '-keyout', key, '-out', cert,
                    '-subj', '/CN=zhttpd test', '-addext', f'subjectAltName={subject}'], check=True, capture_output=True)
    return key, cert


def https(root):
    if not tls_build(root):
        print('upstream E2E: no TLS in this build, https upstreams are refused')
        return
    key, cert = certificate(root, 'backend', 'DNS:backend.test,DNS:localhost,IP:127.0.0.1')
    _, other = certificate(root, 'other', 'DNS:backend.test')
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    names = []
    context.sni_callback = lambda peer, name, _: names.append(name)
    large = os.urandom(3 * 1024 * 1024)
    def answer(request):
        body = {'/large': large, '/echo': request.body}.get(request.target.replace('/right', ''), b'ok')
        return b'HTTP/1.1 200 OK\r\nContent-Length: %d\r\n\r\n' % len(body) + body
    backend = Backend(answer, context=context)
    target = f'https://127.0.0.1:{backend.port}/'
    trusted = f'proxy_ssl_trusted_certificate "{cert}";'
    with server(root, f'upstream backend.test {{ server 127.0.0.1:{backend.port}; }}', f'''
        location /right/ {{ {trusted} proxy_pass https://backend.test/; }}
        location /address/ {{ {trusted} proxy_pass {target}; }}
        location /named/ {{ {trusted} proxy_ssl_name localhost; proxy_pass {target}; }}
        location /wrong-name/ {{ {trusted} proxy_ssl_name elsewhere.test; proxy_pass {target}; }}
        location /no-name/ {{ {trusted} proxy_ssl_name $arg_none; proxy_pass {target}; }}
        location /wrong-ca/ {{ proxy_ssl_trusted_certificate "{other}"; proxy_pass {target}; }}
        location /unchecked/ {{ proxy_ssl_verify off; proxy_ssl_server_name off; proxy_ssl_name elsewhere.test; proxy_pass {target}; }}
        location /plain/ {{ proxy_pass http://127.0.0.1:{backend.port}/; }}
    ''') as port:
        assert fetch(port, '/right/') == (200, b'ok') and names == ['backend.test']
        assert backend.requests[-1].headers['Host'] == 'backend.test'
        assert fetch(port, '/right/large') == (200, large)
        assert fetch(port, '/right/echo', 'POST', large) == (200, large)
        assert backend.accepted == 1, 'the TLS connection was not reused'
        assert fetch(port, '/address/') == (200, b'ok') and names[1:] == [None]
        assert fetch(port, '/named/') == (200, b'ok') and names[2:] == ['localhost']
        served = len(backend.requests)
        for refused in ('/wrong-name/', '/no-name/', '/wrong-ca/'): assert fetch(port, refused)[0] == 502, refused
        # Not even over a connection that another route has already checked.
        assert fetch(port, '/named/') == (200, b'ok') and fetch(port, '/wrong-name/')[0] == 502
        assert len(backend.requests) == served + 1
        assert fetch(port, '/unchecked/') == (200, b'ok') and names[-1] is None
        assert fetch(port, '/plain/')[0] == 502
        log = (root/'error.log').read_text().lower()
        assert 'hostname mismatch' in log and 'self-signed certificate' in log, log

    # The system's certificates are used when the configuration names none.
    for file, status in ((cert, 200), (other, 502)):
        with server(root, '', f'location / {{ proxy_pass https://localhost:{backend.port}; }}', env={**os.environ, 'SSL_CERT_FILE': str(file)}) as port:
            assert fetch(port)[0] == status, file

    port = free_port()
    config = root/'config.toml'
    config.write_text(f'''[server]
compatibility = "self"
[http]
listen = "127.0.0.1:{port}"
[[http.routes]]
path = "/"
proxy = "{target}"
proxy_ca = "backend.pem"
''')
    with running([binary, '-c', config], port): assert fetch(port) == (200, b'ok')
    config.write_text(config.read_text().replace('backend.pem', 'absent.pem'))
    checked = subprocess.run([binary, '-t', '-c', config], capture_output=True, text=True)
    assert checked.returncode != 0 and 'cannot load trusted certificates' in checked.stderr, checked.stderr


def tls_build(root):
    config = root/'probe.conf'
    config.write_text('events {} http { server { listen 127.0.0.1:1; location / { proxy_ssl_verify off; proxy_pass https://127.0.0.1:1; } } }')
    checked = subprocess.run([binary, '-t', '-c', config], capture_output=True, text=True)
    if checked.returncode: assert 'require a build with TLS' in checked.stderr, checked.stderr
    return checked.returncode == 0


class FastCgi(Backend):
    """Answers with the script name, and keeps the connection if it is asked to."""
    def exchange(self, peer, number):
        def record(kind, data): return struct.pack('!BBHHBx', 1, kind, 1, len(data), 0) + data
        with peer.makefile('rb') as stream:
            keep, parameters = False, b''
            while header := stream.read(8):
                _, kind, _, size, padding = struct.unpack('!BBHHBx', header)
                data = stream.read(size); stream.read(padding)
                if kind == 1: keep, parameters = bool(data[2] & 1), b''
                elif kind == 4: parameters += data
                elif kind == 5 and not data:
                    with self.lock: self.requests.append(number)
                    text = b'Content-Type: text/plain\r\n\r\n' + (b'script' if b'SCRIPT_NAME' in parameters else b'')
                    peer.sendall(record(6, text) + record(6, b'') + record(3, bytes(8)))
                    if not keep: return


def unix_sockets(root):
    plain = Backend(path=root/'http.sock')
    app = FastCgi(path=root/'app.sock')
    kept = FastCgi()
    with server(root, f'upstream kept {{ server 127.0.0.1:{kept.port}; keepalive 4; }} upstream mixed {{ server unix:{root}/http.sock; }}', f'''
        location / {{ proxy_pass http://unix:{root}/http.sock:/base/; }}
        location /mixed {{ proxy_pass http://mixed; }}
        location /app {{ fastcgi_pass unix:{root}/app.sock; fastcgi_keep_conn on; }}
        location /kept {{ fastcgi_pass kept; fastcgi_keep_conn on; }}
        location /single {{ fastcgi_pass kept; }}
        location /gone {{ fastcgi_pass unix:{root}/absent.sock; }}
    ''') as port:
        assert fetch(port, '/x') == (200, b'ok') and plain.requests[-1].target == '/base/x'
        assert plain.requests[-1].headers['Host'] == 'localhost'
        assert fetch(port, '/mixed') == (200, b'ok')
        for _ in range(5):
            assert fetch(port, '/app') == (200, b'script') and fetch(port, '/kept', 'POST', b'body') == (200, b'script')
        assert app.accepted == 1 and kept.accepted == 1, (app.accepted, kept.accepted)
        # By default the application is told to close: the first request ends the idle one.
        for _ in range(3): assert fetch(port, '/single') == (200, b'script')
        assert kept.accepted == 3 and fetch(port, '/gone')[0] == 502

    port = free_port()
    config = root/'config.toml'
    config.write_text(f'''[server]
compatibility = "self"
[http]
listen = "127.0.0.1:{port}"
[[http.routes]]
path = "/kept"
fastcgi = "unix:app.sock"
upstream_keepalive = 2
[[http.routes]]
path = "/single"
fastcgi = "unix:app.sock"
''')
    before = app.accepted
    with running([binary, '-c', config], port):
        for _ in range(4): assert fetch(port, '/kept') == (200, b'script')
        assert app.accepted == before + 1
        for _ in range(3): assert fetch(port, '/single') == (200, b'script')
        assert app.accepted == before + 4


with tempfile.TemporaryDirectory(prefix='zhttpd-up-') as d:
    for check in (reuse, unsafe, balance, https, unix_sockets): check(Path(d))
print('upstream E2E: reuse, limits, unsafe responses, balance, https, Unix sockets')
