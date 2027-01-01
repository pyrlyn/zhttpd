#!/usr/bin/env python3
"""nginx directives that protect a server: what they refuse, not only that they parse."""
import base64
import concurrent.futures
import grp
import gzip
import http.client
import os
from pathlib import Path
import pwd
import signal
import subprocess
import sys
import tempfile
import time
from e2e_common import free_port, running

binary = Path(sys.argv[1]).resolve()
USERS = '''# comments and other lines are skipped
alice:$apr1$saltsalt$voRShzMAFKf107t9MT50w1
bob:{PLAIN}secret
carol:$2y$05$abcdefghijklmnopqrstuuOQiyCxlgf/oeuTqixKmWdcYUh4Hjl0a
old:rqXexS6ZhobKA
'''
PHRASE = 'correct horse: battery'


def basic(user, password):
    return {'Authorization': 'Basic ' + base64.b64encode(f'{user}:{password}'.encode()).decode()}


def request(port, target, headers=None, method='GET', extra=()):
    client = http.client.HTTPConnection('127.0.0.1', port, timeout=5)
    client.putrequest(method, target, skip_accept_encoding=True)
    for name, value in [*(headers or {}).items(), *extra]:
        client.putheader(name, value)
    client.endheaders()
    response = client.getresponse()
    body = response.read()
    client.close()
    return response.status, body, response


def status(*args, **kwargs):
    return request(*args, **kwargs)[0]


def authentication(root):
    port = free_port()
    (root/'users').write_text(USERS)
    config = root/'auth.conf'
    config.write_text(f'''events {{}}
http {{
  log_format user '$remote_user $status';
  access_log "{root}/auth.log" user;
  error_log "{root}/auth-error.log" info;
  server {{
    listen 127.0.0.1:{port};
    root "{root}/www";
    auth_basic "a \\"site\\"";
    auth_basic_user_file "{root}/users";
    error_page 401 /login.html;
    location = /login.html {{ auth_basic off; }}
    location /page {{ try_files /index.html =404; }}
    location /open {{ auth_basic off; try_files /index.html =404; }}
    location /unreadable {{ auth_basic_user_file "{root}/absent"; }}
    location /write {{ auth_basic off; limit_except GET {{ auth_basic writers; }} return 405; }}
    location /limited {{ auth_basic off; limit_except GET {{ auth_basic writers; }} try_files /index.html =404; }}
    location /any {{ satisfy any; allow 127.0.0.0/8; deny all; try_files /index.html =404; }}
    location /any-user {{ satisfy any; deny all; try_files /index.html =404; }}
    location /all {{ deny all; try_files /index.html =404; }}
  }}
}}
''')
    with running([binary, '-c', config], port):
        code, body, response = request(port, '/page')
        assert code == 401 and body == b'login page', (code, body)
        assert response.getheader('WWW-Authenticate') == 'Basic realm="a \\"site\\""', response.getheaders()
        for user, password in (('alice', PHRASE), ('bob', 'secret'), ('carol', 'secret')):
            code, body, response = request(port, '/page', basic(user, password))
            assert code == 200 and body == b'index page', (user, code)
            assert response.getheader('WWW-Authenticate') is None
            assert status(port, '/page', basic(user, password + 'x')) == 401, user
        for headers in (basic('nobody', 'secret'), basic('', ''), basic('bob', ''), {'Authorization': 'Bearer secret'},
                        {'Authorization': 'Basic !!!'}, {'Authorization': 'Basic'}):
            assert status(port, '/page', headers) == 401, headers
        right = basic('bob', 'secret')['Authorization']
        assert status(port, '/page', extra=[('Authorization', right), ('Authorization', 'Basic eDp5')]) == 401
        # A hash that cannot be checked is an error, never a pass.
        assert status(port, '/page', basic('old', 'secret')) == 500
        assert status(port, '/unreadable', basic('bob', 'secret')) == 403
        assert status(port, '/missing') == 401
        assert status(port, '/open') == 200
        assert status(port, '/limited') == 200 and status(port, '/limited', method='HEAD') == 200
        assert status(port, '/limited', method='DELETE') == 401
        assert status(port, '/limited', basic('bob', 'secret'), method='DELETE') != 401
        assert status(port, '/any') == 200
        assert status(port, '/any-user') == 401
        assert status(port, '/any-user', basic('bob', 'secret')) == 200
        assert status(port, '/all', basic('bob', 'secret')) == 403
        # The file is read again for each request.
        (root/'users').write_text('bob:{PLAIN}changed\n')
        assert status(port, '/page', basic('bob', 'secret')) == 401
        assert status(port, '/page', basic('bob', 'changed')) == 200
    assert 'bob 200' in (root/'auth.log').read_text().splitlines()


def rate_limit(root):
    port = free_port()
    config = root/'limit.conf'
    config.write_text(f'''worker_processes 4;
events {{}}
http {{
  access_log off;
  error_log "{root}/limit-error.log";
  limit_req_zone $binary_remote_addr zone=peer:1m rate=1r/m;
  limit_req_zone $arg_key zone=key:1m rate=1r/m;
  limit_req_zone $binary_remote_addr zone=dry:1m rate=1r/m;
  server {{
    listen 127.0.0.1:{port};
    root "{root}/www";
    location /peer {{ limit_req zone=peer burst=4 nodelay; try_files /index.html =404; }}
    location /key {{ limit_req zone=key; limit_req_status 429; try_files /index.html =404; }}
    location /dry {{ limit_req zone=dry; limit_req_dry_run on; try_files /index.html =404; }}
    location /free {{ try_files /index.html =404; }}
  }}
}}
''')
    with running([binary, '-c', config], port) as process:
        # The count is one for all four workers, whichever accepts the connection.
        with concurrent.futures.ThreadPoolExecutor(8) as pool:
            codes = list(pool.map(lambda _: status(port, '/peer'), range(60)))
        assert codes.count(200) == 5 and codes.count(503) == 55, codes
        assert [status(port, '/key?key=a') for _ in range(3)] == [200, 429, 429]
        assert status(port, '/key?key=b') == 200
        assert [status(port, '/key') for _ in range(3)] == [200] * 3  # an empty key is not limited
        assert [status(port, '/dry') for _ in range(3)] == [200] * 3
        assert [status(port, '/free') for _ in range(9)] == [200] * 9
        log = (root/'limit-error.log').read_text()
        assert 'limiting requests by zone "peer"' in log and 'limiting requests, dry run, by zone "dry"' in log, log
        assert process.poll() is None


def compression(root):
    port = free_port()
    config = root/'gzip.conf'
    config.write_text(f'''events {{}}
http {{
  access_log off;
  types {{ text/html html; text/css css; image/png png; }}
  gzip on;
  server {{
    listen 127.0.0.1:{port};
    root "{root}/www";
    location /css/ {{ gzip_types text/css; gzip_min_length 100; alias "{root}/www/"; }}
    location /all/ {{ gzip_types *; alias "{root}/www/"; }}
    location /off/ {{ gzip off; alias "{root}/www/"; }}
  }}
}}
''')
    text = (root/'www/big.html').read_bytes()
    with running([binary, '-c', config], port):
        def encoded(target, accept='gzip'):
            code, body, response = request(port, target, {'Accept-Encoding': accept})
            assert code == 200, (target, code)
            packed = response.getheader('Content-Encoding') == 'gzip'
            assert (gzip.decompress(body) if packed else body) == (root/'www'/target.rsplit('/', 1)[1]).read_bytes(), target
            return packed
        assert encoded('/big.html') and not encoded('/big.html', 'identity')
        assert not encoded('/tiny.html') and not encoded('/big.css')
        assert encoded('/css/big.css') and encoded('/css/big.html') and not encoded('/css/index.html')
        assert encoded('/all/big.png') and not encoded('/css/big.png')
        assert not encoded('/off/big.html')
        assert len(text) > 1000


def workers_of(master):
    out = subprocess.run(['ps', '-o', 'pid=,ppid=,uid=,gid=', '-A'], stdout=subprocess.PIPE, text=True, check=True).stdout
    rows = [tuple(map(int, line.split())) for line in out.splitlines()]
    return [(pid, uid, gid) for pid, ppid, uid, gid in rows if ppid == master]


def privileges(root):
    port = free_port()
    account = pwd.getpwnam('nobody')
    group = grp.getgrgid(account.pw_gid).gr_name
    logs = root/'root-logs'
    logs.mkdir(mode=0o755)
    secret = root/'www/secret.html'
    secret.write_text('secret')
    secret.chmod(0o600)
    # Lets the other account reach the files below the private temporary directory.
    root.chmod(0o755)
    config = root/'user.conf'
    config.write_text(f'''user nobody {group};
worker_processes 2;
pid "{root}/user.pid";
error_log "{logs}/error.log";
events {{}}
http {{
  access_log "{logs}/access.log";
  server {{ listen 127.0.0.1:{port}; root "{root}/www"; }}
}}
''')
    if os.geteuid() != 0:
        with running([binary, '-c', config], port):
            assert status(port, '/index.html') == 200
        checked = subprocess.run([binary, '-t', '-c', config], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=10)
        assert checked.returncode == 0 and 'super-user privileges, ignored' in checked.stdout, checked.stdout
        print('nginx access E2E: not root, so only the warning of "user" is checked')
        return
    with running([binary, '-c', config], port, pid_file=root/'user.pid') as process:
        assert status(port, '/index.html') == 200
        assert status(port, '/secret.html') == 403, 'the worker still reads files as root'
        # The other worker may still be starting; it serves nothing before it has switched.
        for _ in range(100):
            workers = workers_of(process.pid)
            if len(workers) == 2 and all(worker[1:] == (account.pw_uid, account.pw_gid) for worker in workers): break
            time.sleep(.02)
        else:
            raise AssertionError(workers)
        if Path('/proc/self/status').exists():
            for pid, _, _ in workers:
                fields = dict(line.split(':', 1) for line in Path(f'/proc/{pid}/status').read_text().splitlines())
                assert set(fields['Uid'].split()) == {str(account.pw_uid)} and set(fields['Gid'].split()) == {str(account.pw_gid)}
                assert '0' not in fields['Groups'].split(), fields['Groups']
                assert int(fields['CapEff'], 16) == 0, fields['CapEff']
        access = logs/'access.log'
        for _ in range(100):
            if access.stat().st_size: break
            time.sleep(.02)
        assert 'GET /index.html' in access.read_text()
        # The directory belongs to root: the master creates the new file for its workers.
        access.replace(logs/'old.log')
        os.kill(process.pid, signal.SIGUSR1)
        for _ in range(100):
            assert status(port, '/index.html') == 200
            if access.exists() and access.stat().st_size: break
            time.sleep(.03)
        assert 'GET /index.html' in access.read_text() and access.stat().st_uid == account.pw_uid
    config.write_text(config.read_text().replace('user nobody', 'user no-such-user-here'))
    checked = subprocess.run([binary, '-t', '-c', config], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=10)
    assert checked.returncode != 0 and 'unknown user' in checked.stdout, checked.stdout


def refused(root):
    config = root/'refused.conf'
    for line, name in (('auth_request /check;', 'auth_request'), ('ssl_verify_client on;', 'ssl_verify_client'),
                       ('ssl_verify_client optional_no_ca;', 'ssl_verify_client')):
        config.write_text(f'events {{}} http {{ {line} server {{ listen 127.0.0.1:{free_port()}; }} }}')
        checked = subprocess.run([binary, '-t', '-c', config], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=10)
        assert checked.returncode != 0 and f'"{name}" is not implemented' in checked.stdout, (line, checked.stdout)


with tempfile.TemporaryDirectory(prefix='zhttpd-nginx-access-') as d:
    root = Path(d)
    (root/'www').mkdir()
    for name, text in (('index.html', 'index page'), ('login.html', 'login page'), ('tiny.html', 'tiny'),
                       ('big.html', 'text ' * 1000), ('big.css', 'a{} ' * 1000), ('big.png', 'png ' * 1000)):
        (root/'www'/name).write_text(text)
    for check in (authentication, rate_limit, compression, privileges, refused):
        check(root)
print('nginx access E2E: authentication, rate limit, compression, privileges, refusals')
