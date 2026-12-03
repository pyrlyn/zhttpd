#!/usr/bin/env python3
"""zhttpd vs nginx, natively on macOS (no VM): build check, run, report. Python standard library only.

    python3 bench/macos/run_macos.py run              # Go load generator (primary), write docs/benchmarks/macos/
    python3 bench/macos/run_macos.py run --quick      # smoke: 1 repetition, short windows
    python3 bench/macos/run_macos.py run --client oha # same method with oha; writes docs/benchmarks/macos/oha/
    python3 bench/macos/run_macos.py report RUN_DIR [--docs-subdir DIR]
    python3 bench/macos/run_macos.py compare GO_DIR OHA_DIR   # side-by-side table

Prerequisites (built in the repository, except oha when --client oha is used):
    mise run build          # zig-out/bin/zhttpd
    mise run deps:nginx     # tools/nginx/sbin/nginx (pinned nginx source in deps/)
    Go from mise.toml builds the load generator bench/macos/loadgen (standard library only).
    --client oha needs `mise use -g aqua:hatoo/oha` (nothing else is installed).

Both servers read one rendered bench/macos/nginx.conf.in: same worker count, same document
root and payloads, same loopback port, access and error logs off. Each repetition starts
each server once and runs every scenario on it; the server order alternates (ABBA). Every
keep-alive scenario has a warm-up (Go: on the same connections; oha: a discarded 3 s run)
before the 10 s measured window. oha keep-alive-off cannot use a 10 s window on macOS:
new connections exhaust the ephemeral port range (TIME_WAIT, EADDRNOTAVAIL). Those runs
drain TIME_WAIT, then use a request count that fits in the range. The Go generator closes
with SO_LINGER 0 and can measure keep-alive-off for the full window.
"""
import json
import os
import platform
import shutil
import signal
import socket
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
sys.path.insert(0, str(HERE))
import report_macos  # noqa: E402

RUNS = ROOT / 'bench' / 'results'
WORK = ROOT / 'bench' / 'run' / 'macos'
WWW = WORK / 'www'
LOADGEN_SRC = HERE / 'loadgen'
LOADGEN = ROOT / '.run' / 'loadgen'
ZHTTPD = Path(os.environ.get('ZHTTPD', ROOT / 'zig-out' / 'bin' / 'zhttpd'))
NGINX = Path(os.environ.get('NGINX', ROOT / 'tools' / 'nginx' / 'sbin' / 'nginx'))
SERVERS = ('zhttpd', 'nginx')

HOST = '127.0.0.1'
PORT = int(os.environ.get('PORT', '48080'))
WORKERS = int(os.environ.get('WORKERS', '4'))           # worker processes, identical for both servers
# GOMAXPROCS of the load generator: on loopback the client is bound by kernel time, and 4 gave the
# highest requests/s for both servers on an M3 Max (8 and 12 were lower).
LOADGEN_PROCS = int(os.environ.get('LOADGEN_PROCS', '4'))
DURATION_S = float(os.environ.get('DURATION', '10'))
WARMUP_S = float(os.environ.get('WARMUP', '3'))
REPS = int(os.environ.get('REPS', '5'))
STARTUP_REPS = int(os.environ.get('STARTUP_REPS', '10'))
# Keep-alive-off with oha: request count must stay under the macOS ephemeral range
# (49152-65535, 16384 ports). A 10 s duration run already fails with EADDRNOTAVAIL.
NOKA_REQUESTS = int(os.environ.get('NOKA_REQUESTS', '10000'))
NOKA_WARMUP_REQUESTS = int(os.environ.get('NOKA_WARMUP_REQUESTS', '500'))
TIME_WAIT_LIMIT = 1500
TIME_WAIT_POLL_S = 0.5
TIME_WAIT_MAX_S = 90.0
OHA_REQUEST_TIMEOUT_S = 10
QUICK = {'DURATION_S': 3.0, 'WARMUP_S': 1.0, 'REPS': 1, 'STARTUP_REPS': 3,
         'NOKA_REQUESTS': 2000, 'NOKA_WARMUP_REQUESTS': 100}
CLIENTS = ('loadgen', 'oha')
# Cross-check subset: size-class keep-alive, tiny dynamic response, 1 KiB keep-alive off.
CROSSCHECK = ('1k-ka-c64', '100k-ka-c64', '1m-ka-c64', '10m-ka-c64', 'dyn-ka-c64', '1k-noka-c64')

SAMPLE_INTERVAL_S = 0.1    # server RSS / CPU sampling period during the window
READY_TIMEOUT_S = 10.0     # server must answer within this after spawn
READY_POLL_S = 0.001       # startup probe period
STOP_TIMEOUT_S = 10.0
COOLDOWN_S = 1.0           # idle gap between scenarios
LOADGEN_SLACK_S = 30.0     # load generator must exit this long after its window
KIB = 1024
MIB = KIB * KIB
PAYLOAD_SEED = 42

PAYLOADS = {'1k.bin': KIB, '100k.bin': 100 * KIB, '1m.bin': MIB, '10m.bin': 10 * MIB}
PROBE_PATH = '/static/1k.bin'

# name, path, keep-alive, connections, group, size key
SCENARIOS = [
    ('1k-ka-c64', '/static/1k.bin', True, 64, 'size', '1k'),
    ('100k-ka-c64', '/static/100k.bin', True, 64, 'size', '100k'),
    ('1m-ka-c64', '/static/1m.bin', True, 64, 'size', '1m'),
    ('10m-ka-c64', '/static/10m.bin', True, 64, 'size', '10m'),
    ('1k-noka-c64', '/static/1k.bin', False, 64, 'size', '1k'),
    ('100k-noka-c64', '/static/100k.bin', False, 64, 'size', '100k'),
    ('1m-noka-c64', '/static/1m.bin', False, 64, 'size', '1m'),
    ('10m-noka-c64', '/static/10m.bin', False, 64, 'size', '10m'),
    ('dyn-ka-c64', '/baseline11', True, 64, 'dynamic', 'dyn'),
    ('1k-ka-c1', '/static/1k.bin', True, 1, 'sweep', '1k@c1'),
    ('1k-ka-c16', '/static/1k.bin', True, 16, 'sweep', '1k@c16'),
    ('1k-ka-c256', '/static/1k.bin', True, 256, 'sweep', '1k@c256'),
]


def sh_out(*cmd):
    p = subprocess.run([str(c) for c in cmd], capture_output=True, text=True)
    return (p.stdout + p.stderr).strip()


def mise_env():
    env = dict(os.environ, MISE_AUTO_INSTALL='false', MISE_EXEC_AUTO_INSTALL='false',
               MISE_TASK_RUN_AUTO_INSTALL='false')
    return env


def build_loadgen():
    LOADGEN.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(['mise', 'exec', '--', 'go', '-C', str(LOADGEN_SRC), 'build', '-o', str(LOADGEN), '.'],
                   check=True, env=mise_env(), cwd=ROOT)


def make_payloads():
    import random
    static = WWW / 'static'
    static.mkdir(parents=True, exist_ok=True)
    rng = random.Random(PAYLOAD_SEED)
    for name, size in PAYLOADS.items():
        p = static / name
        if not p.exists() or p.stat().st_size != size:
            p.write_bytes(rng.randbytes(size))


def render_conf():
    text = (HERE / 'nginx.conf.in').read_text()
    for k, v in {'@ROOT@': ROOT, '@WWW@': WWW, '@PORT@': PORT, '@WORKERS@': WORKERS}.items():
        text = text.replace(k, str(v))
    conf = WORK / 'nginx.conf'
    conf.write_text(text)
    return conf


def port_busy():
    with socket.socket() as s:
        s.settimeout(READY_POLL_S * 100)
        return s.connect_ex((HOST, PORT)) == 0


def probe():
    """True once the server answers GET PROBE_PATH with 200."""
    try:
        with socket.create_connection((HOST, PORT), timeout=1) as s:
            s.sendall(f'GET {PROBE_PATH} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n'.encode())
            return s.recv(16).startswith(b'HTTP/1.1 200')
    except OSError:
        return False


def start(server, conf, log):
    prefix = WORK / server
    (prefix / 'logs').mkdir(parents=True, exist_ok=True)
    if server == 'zhttpd':
        cmd = [ZHTTPD, '-p', f'{prefix}/', '-c', conf, '-q']
    else:
        cmd = [NGINX, '-p', f'{prefix}/', '-c', conf, '-g', 'daemon off;']
    env = {k: v for k, v in os.environ.items() if k != 'NGINX'}
    t0 = time.monotonic()
    proc = subprocess.Popen([str(c) for c in cmd], stdout=log, stderr=subprocess.STDOUT, env=env)
    while not probe():
        if proc.poll() is not None:
            raise RuntimeError(f'{server} exited with {proc.returncode} before it answered')
        if time.monotonic() - t0 > READY_TIMEOUT_S:
            proc.kill()
            raise RuntimeError(f'{server} did not answer within {READY_TIMEOUT_S} s')
        time.sleep(READY_POLL_S)
    return proc, time.monotonic() - t0


def stop(proc):
    proc.send_signal(signal.SIGTERM)
    try:
        proc.wait(timeout=STOP_TIMEOUT_S)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
    deadline = time.monotonic() + STOP_TIMEOUT_S
    while port_busy() and time.monotonic() < deadline:
        time.sleep(READY_POLL_S * 10)


def parse_cputime(text):
    secs = 0.0
    for part in text.split(':'):
        secs = secs * 60 + float(part)
    return secs


def tree(root_pid):
    """{pid: (rss_kib, cpu_s)} for root_pid and all descendants (ps, macOS and Linux)."""
    rows = {}
    for line in subprocess.run(['ps', '-A', '-o', 'pid=,ppid=,rss=,time='], capture_output=True,
                               text=True).stdout.splitlines():
        pid, ppid, rss, cpu = line.split()
        rows[int(pid)] = (int(ppid), int(rss), parse_cputime(cpu))
    keep, frontier = {root_pid}, [root_pid]
    while frontier:
        parent = frontier.pop()
        for pid, (ppid, _, _) in rows.items():
            if ppid == parent and pid not in keep:
                keep.add(pid)
                frontier.append(pid)
    return {pid: rows[pid][1:] for pid in keep if pid in rows}


def resolve_oha():
    path = os.environ.get('OHA') or sh_out('mise', 'which', 'oha') or shutil.which('oha')
    if not path or not Path(path).exists():
        sys.exit('oha not found: install it with `mise use -g aqua:hatoo/oha`')
    return Path(path)


def file_type(path):
    return sh_out('file', '-b', path)


def count_time_wait():
    """TIME_WAIT sockets that mention the bench port (both ends of loopback may appear)."""
    n = 0
    suffix = f'.{PORT}'
    out = subprocess.run(['netstat', '-an', '-p', 'tcp'], capture_output=True, text=True).stdout
    for line in out.splitlines():
        if 'TIME_WAIT' not in line:
            continue
        if any(part.endswith(suffix) for part in line.split()):
            n += 1
    return n


def wait_time_wait():
    deadline = time.monotonic() + TIME_WAIT_MAX_S
    while True:
        n = count_time_wait()
        if n < TIME_WAIT_LIMIT or time.monotonic() >= deadline:
            return n
        time.sleep(TIME_WAIT_POLL_S)


def sample_window(proc, child, slack_s):
    """Sample server RSS while child runs; return (elapsed_s, first, last, samples)."""
    t0 = time.monotonic()
    first = tree(proc.pid)
    samples = []
    while child.poll() is None:
        snap = tree(proc.pid)
        samples.append(sum(r for r, _ in snap.values()))
        if time.monotonic() - t0 > slack_s:
            child.kill()
            raise RuntimeError('load generator did not finish')
        time.sleep(SAMPLE_INTERVAL_S)
    last = tree(proc.pid)
    return time.monotonic() - t0, first, last, samples


def attach_samples(result, proc, elapsed, first, last, samples, name, server, rep, client):
    cpu = sum(c for _, c in last.values()) - sum(c for pid, (_, c) in first.items() if pid in last)
    result.update({
        'scenario': name, 'server': server, 'rep': rep, 'client': client,
        'server_processes': len(last),
        'server_cpu_cores': cpu / elapsed if elapsed else None,
        'peak_rss_kib': max(samples) if samples else None,
        'mean_rss_kib': sum(samples) / len(samples) if samples else None,
        'rss_samples': len(samples),
    })
    return result


def parse_oha(raw, path, ka, conns):
    """Translate an oha JSON document into the load generator's result shape."""
    d = json.loads(raw)
    summary = d['summary']
    codes = d.get('statusCodeDistribution') or {}
    errs = d.get('errorDistribution') or {}
    total = sum(codes.values()) + sum(errs.values())
    good = sum(v for k, v in codes.items() if str(k).startswith('2'))
    lat = d.get('latencyPercentiles') or {}
    elapsed = summary.get('total') or DURATION_S
    return {
        'connections': conns, 'keepalive': ka, 'path': path,
        'duration_s': elapsed, 'warmup_s': WARMUP_S,
        'requests': total, 'non_2xx': total - good - sum(errs.values()),
        'errors': sum(errs.values()), 'body_bytes': summary.get('totalData') or 0,
        'requests_per_s': (summary['requestsPerSec'] * good / total) if total else 0.0,
        'mib_per_s': (summary.get('sizePerSec') or 0) / MIB,
        'latency_ms': {k: v * 1000 for k, v in lat.items()},
        'latency_mean_ms': (summary.get('average') or 0) * 1000,
        'latency_max_ms': (summary.get('slowest') or 0) * 1000,
        'success_rate': summary.get('successRate'),
        'error_distribution': errs,
    }


def oha_cmd(path, ka, conns, duration=None, requests=None):
    url = f'http://{HOST}:{PORT}{path}'
    cmd = [str(resolve_oha()), '-c', str(conns), '--no-tui', '--output-format', 'json',
           '-w', '-t', f'{OHA_REQUEST_TIMEOUT_S}s', '--http-version', '1.1']
    if duration is not None:
        cmd += ['-z', f'{duration}s']
    else:
        cmd += ['-n', str(requests)]
    if not ka:
        cmd.append('--disable-keepalive')
    cmd.append(url)
    return cmd


def run_oha_once(cmd, dest=subprocess.DEVNULL):
    p = subprocess.run(cmd, stdout=subprocess.PIPE if dest is subprocess.DEVNULL else open(dest, 'wb'),
                       stderr=subprocess.PIPE)
    if p.returncode != 0:
        err = p.stderr.decode() if isinstance(p.stderr, bytes) else (p.stderr or '')
        raise RuntimeError(f'oha failed ({p.returncode}): {err}')
    return p.stdout.decode() if p.stdout is not None else None


def run_scenario_oha(proc, scenario, out, rep, server):
    name, path, ka, conns, _, _ = scenario
    if not ka:
        # No duration warm-up: a 3 s new-connection burst already fills TIME_WAIT
        # (EADDRNOTAVAIL on the measurement). The server is already warm from the
        # keep-alive scenarios in this repetition. Drain leftover TIME_WAIT, then
        # send a request count that fits in the macOS ephemeral range.
        wait_time_wait()
        cmd = oha_cmd(path, ka, conns, requests=NOKA_REQUESTS)
        slack = TIME_WAIT_MAX_S + LOADGEN_SLACK_S
    else:
        run_oha_once(oha_cmd(path, ka, conns, duration=WARMUP_S))
        cmd = oha_cmd(path, ka, conns, duration=DURATION_S)
        slack = DURATION_S + LOADGEN_SLACK_S
    child = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    elapsed, first, last, samples = sample_window(proc, child, slack)
    stdout, stderr = child.communicate()
    if child.returncode != 0:
        raise RuntimeError(f'oha failed: {stderr.decode()}')
    result = parse_oha(stdout.decode(), path, ka, conns)
    if not ka:
        result['warmup_s'] = 0
        result['noka_requests'] = NOKA_REQUESTS
    attach_samples(result, proc, elapsed, first, last, samples, name, server, rep, 'oha')
    (out / f'{name}.{server}.r{rep}.json').write_text(json.dumps(result, indent=1) + '\n')
    return result


def run_scenario(proc, scenario, out, rep, server, client):
    if client == 'oha':
        return run_scenario_oha(proc, scenario, out, rep, server)
    name, path, ka, conns, _, _ = scenario
    cmd = [LOADGEN, '-addr', f'{HOST}:{PORT}', '-path', path, '-c', conns, '-d', f'{DURATION_S}s',
           '-warmup', f'{WARMUP_S}s', f'-keepalive={"true" if ka else "false"}', '-procs', LOADGEN_PROCS]
    lg = subprocess.Popen([str(c) for c in cmd], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    line = lg.stderr.readline().strip()
    if line != 'measure-start':
        lg.kill()
        raise RuntimeError(f'load generator: {line}{lg.stderr.read()}')
    elapsed, first, last, samples = sample_window(proc, lg, DURATION_S + LOADGEN_SLACK_S)
    stdout, stderr = lg.communicate()
    if lg.returncode != 0:
        raise RuntimeError(f'load generator failed: {stderr}')
    result = json.loads(stdout)
    attach_samples(result, proc, elapsed, first, last, samples, name, server, rep, 'loadgen')
    (out / f'{name}.{server}.r{rep}.json').write_text(json.dumps(result, indent=1) + '\n')
    return result


def environment_base(conf):
    sysctl = lambda key: sh_out('sysctl', '-n', key)
    return {
        'date_utc': datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'),
        'machine': sysctl('machdep.cpu.brand_string'),
        'cpus': int(sysctl('hw.ncpu')),
        'performance_cores': int(sysctl('hw.perflevel0.physicalcpu') or 0),
        'efficiency_cores': int(sysctl('hw.perflevel1.physicalcpu') or 0),
        'memory_gib': int(sysctl('hw.memsize')) / (KIB ** 3),
        'os': f"macOS {platform.mac_ver()[0]} ({platform.machine()})",
        'kernel': platform.release(),
        'power': sh_out('pmset', '-g', 'batt').splitlines()[0] if shutil.which('pmset') else '',
        'zhttpd_version': sh_out(ZHTTPD, '-V'),
        'nginx_version': sh_out(NGINX, '-v').removeprefix('nginx version: nginx/'),
        'nginx_build': sh_out(NGINX, '-V'),
        'loadgen': f"bench/macos/loadgen ({sh_out('mise', 'exec', '--', 'go', 'version')})",
        'python': platform.python_version(),
        'git_commit': sh_out('git', '-C', ROOT, 'rev-parse', 'HEAD'),
        'workers': WORKERS, 'loadgen_procs': LOADGEN_PROCS, 'duration_s': DURATION_S,
        'warmup_s': WARMUP_S, 'reps': REPS, 'startup_reps': STARTUP_REPS,
        'binary_bytes': {'zhttpd': ZHTTPD.stat().st_size, 'nginx': NGINX.stat().st_size},
        'nginx_conf': conf.read_text(),
    }


def environment(conf, client='loadgen', scenarios=None):
    env = environment_base(conf)
    env['client'] = client
    env['scenarios'] = [s[0] for s in (scenarios or SCENARIOS)]
    env['power_end'] = sh_out('pmset', '-g', 'batt').splitlines()[0] if shutil.which('pmset') else ''
    if client == 'oha':
        oha = resolve_oha()
        env['oha'] = sh_out(oha, '--version')
        env['oha_path'] = str(oha)
        env['oha_file'] = file_type(oha)
        env['noka_requests'] = NOKA_REQUESTS
        env['noka_warmup_requests'] = NOKA_WARMUP_REQUESTS
    return env


def select_scenarios(names):
    if not names:
        return list(SCENARIOS)
    wanted = list(names)
    by_name = {s[0]: s for s in SCENARIOS}
    missing = [n for n in wanted if n not in by_name]
    if missing:
        sys.exit(f'unknown scenarios: {", ".join(missing)}')
    return [by_name[n] for n in wanted]


def run(quick, client='loadgen', docs_subdir=None, scenario_names=None, skip_startup=False):
    if quick:
        globals().update(QUICK)
    if client not in CLIENTS:
        sys.exit(f'client must be one of {CLIENTS}')
    for tool in (ZHTTPD, NGINX):
        if not tool.exists():
            sys.exit(f'missing {tool}: run `mise run build` and `mise run deps:nginx` first')
    if client == 'oha':
        resolve_oha()
    if port_busy():
        sys.exit(f'port {PORT} is already in use')
    if client == 'loadgen':
        build_loadgen()
    make_payloads()
    conf = render_conf()
    scenarios = select_scenarios(scenario_names)
    prefix = 'macos-oha-' if client == 'oha' else 'macos-'
    out = RUNS / (prefix + datetime.now().strftime('%Y%m%d-%H%M%S'))
    out.mkdir(parents=True)
    shutil.copy2(conf, out / 'nginx.conf')
    check = subprocess.run([str(ZHTTPD), '-t', '-p', f'{WORK / "zhttpd"}/', '-c', str(conf)],
                           capture_output=True, text=True)
    (out / 'zhttpd-t.txt').write_text(check.stdout + check.stderr)
    env = environment(conf, client, scenarios)
    (out / 'env.json').write_text(json.dumps(env, indent=1) + '\n')
    log = open(out / 'servers.log', 'ab')

    startup = []
    if not skip_startup:
        for rep in range(1, STARTUP_REPS + 1):
            for server in SERVERS if rep % 2 else reversed(SERVERS):
                proc, secs = start(server, conf, log)
                idle = sum(r for r, _ in tree(proc.pid).values())
                startup.append({'server': server, 'rep': rep, 'startup_ms': secs * 1000, 'idle_rss_kib': idle})
                stop(proc)
    (out / 'startup.json').write_text(json.dumps(startup, indent=1) + '\n')

    for rep in range(1, REPS + 1):
        for server in SERVERS if rep % 2 else reversed(SERVERS):
            proc, _ = start(server, conf, log)
            try:
                for scenario in scenarios:
                    r = run_scenario(proc, scenario, out, rep, server, client)
                    print(f"r{rep} {client:8} {server:6} {scenario[0]:14} {r['requests_per_s']:>12,.0f} req/s "
                          f"p99 {r['latency_ms'].get('p99', 0):8.3f} ms  cpu {r['server_cpu_cores']:.2f}  "
                          f"rss {(r['peak_rss_kib'] or 0) / KIB:.1f} MiB  err {r['errors'] + r['non_2xx']}",
                          flush=True)
                    time.sleep(COOLDOWN_S)
            finally:
                stop(proc)
    env['power_end'] = sh_out('pmset', '-g', 'batt').splitlines()[0] if shutil.which('pmset') else ''
    (out / 'env.json').write_text(json.dumps(env, indent=1) + '\n')
    docs = report_macos.DOCS if docs_subdir is None else report_macos.DOCS / docs_subdir
    if docs_subdir is None and client == 'oha':
        docs = report_macos.DOCS / 'oha'
    report_macos.report(out, scenarios, SERVERS, out_dir=docs)
    return out


def parse_cli(argv):
    if not argv:
        sys.exit(__doc__)
    cmd, rest = argv[0], argv[1:]
    opts = {'quick': False, 'client': 'loadgen', 'docs_subdir': None, 'scenarios': None,
            'skip_startup': False, 'paths': []}
    i = 0
    while i < len(rest):
        a = rest[i]
        if a == '--quick':
            opts['quick'] = True
        elif a == '--skip-startup':
            opts['skip_startup'] = True
        elif a == '--client' and i + 1 < len(rest):
            i += 1
            opts['client'] = rest[i]
        elif a == '--docs-subdir' and i + 1 < len(rest):
            i += 1
            opts['docs_subdir'] = rest[i]
        elif a == '--scenarios' and i + 1 < len(rest):
            i += 1
            opts['scenarios'] = [n for n in rest[i].split(',') if n]
        elif a.startswith('-'):
            sys.exit(f'unknown argument: {a}')
        else:
            opts['paths'].append(a)
        i += 1
    if cmd == 'run':
        run(opts['quick'], opts['client'], opts['docs_subdir'], opts['scenarios'], opts['skip_startup'])
    elif cmd == 'report' and len(opts['paths']) == 1:
        docs = report_macos.DOCS if not opts['docs_subdir'] else report_macos.DOCS / opts['docs_subdir']
        report_macos.report(Path(opts['paths'][0]), SCENARIOS, SERVERS, out_dir=docs)
    elif cmd == 'compare' and len(opts['paths']) == 2:
        print(report_macos.compare_clients(Path(opts['paths'][0]), Path(opts['paths'][1]), SERVERS))
    else:
        sys.exit(__doc__)


if __name__ == '__main__':
    parse_cli(sys.argv[1:])
