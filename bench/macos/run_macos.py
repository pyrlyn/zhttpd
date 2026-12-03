#!/usr/bin/env python3
"""zhttpd vs nginx, natively on macOS (no VM): build check, run, report. Python standard library only.

    python3 bench/macos/run_macos.py run              # one command: load generator build, run, report
    python3 bench/macos/run_macos.py run --quick      # smoke: 1 repetition, short windows
    python3 bench/macos/run_macos.py report RUN_DIR   # rebuild docs/benchmarks/macos/ from a run

Prerequisites (built in the repository, nothing is installed on the host):
    mise run build          # zig-out/bin/zhttpd
    mise run deps:nginx     # tools/nginx/sbin/nginx (pinned nginx source in deps/)
    Go from mise.toml builds the load generator bench/macos/loadgen (standard library only).

Both servers read one rendered bench/macos/nginx.conf.in: same worker count, same document
root and payloads, same loopback port, access and error logs off. Each repetition starts
each server once and runs every scenario on it; the server order alternates (ABBA). Every
scenario has a warm-up on the same connections before the measured window.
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
QUICK = {'DURATION_S': 3.0, 'WARMUP_S': 1.0, 'REPS': 1, 'STARTUP_REPS': 3}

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


def run_scenario(proc, scenario, out, rep, server):
    name, path, ka, conns, _, _ = scenario
    cmd = [LOADGEN, '-addr', f'{HOST}:{PORT}', '-path', path, '-c', conns, '-d', f'{DURATION_S}s',
           '-warmup', f'{WARMUP_S}s', f'-keepalive={"true" if ka else "false"}', '-procs', LOADGEN_PROCS]
    lg = subprocess.Popen([str(c) for c in cmd], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    line = lg.stderr.readline().strip()
    if line != 'measure-start':
        lg.kill()
        raise RuntimeError(f'load generator: {line}{lg.stderr.read()}')
    t0 = time.monotonic()
    first = tree(proc.pid)
    samples = []
    while lg.poll() is None:
        snap = tree(proc.pid)
        samples.append(sum(r for r, _ in snap.values()))
        if time.monotonic() - t0 > DURATION_S + LOADGEN_SLACK_S:
            lg.kill()
            raise RuntimeError('load generator did not finish')
        time.sleep(SAMPLE_INTERVAL_S)
    last = tree(proc.pid)
    elapsed = time.monotonic() - t0
    stdout, stderr = lg.communicate()
    if lg.returncode != 0:
        raise RuntimeError(f'load generator failed: {stderr}')
    result = json.loads(stdout)
    cpu = sum(c for _, c in last.values()) - sum(c for pid, (_, c) in first.items() if pid in last)
    result.update({
        'scenario': name, 'server': server, 'rep': rep,
        'server_processes': len(last),
        'server_cpu_cores': cpu / elapsed,
        'peak_rss_kib': max(samples) if samples else None,
        'mean_rss_kib': sum(samples) / len(samples) if samples else None,
        'rss_samples': len(samples),
    })
    (out / f'{name}.{server}.r{rep}.json').write_text(json.dumps(result, indent=1) + '\n')
    return result


def environment(conf):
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


def run(quick):
    if quick:
        globals().update(QUICK)
    for tool in (ZHTTPD, NGINX):
        if not tool.exists():
            sys.exit(f'missing {tool}: run `mise run build` and `mise run deps:nginx` first')
    if port_busy():
        sys.exit(f'port {PORT} is already in use')
    build_loadgen()
    make_payloads()
    conf = render_conf()
    out = RUNS / ('macos-' + datetime.now().strftime('%Y%m%d-%H%M%S'))
    out.mkdir(parents=True)
    shutil.copy2(conf, out / 'nginx.conf')
    check = subprocess.run([str(ZHTTPD), '-t', '-p', f'{WORK / "zhttpd"}/', '-c', str(conf)],
                           capture_output=True, text=True)
    (out / 'zhttpd-t.txt').write_text(check.stdout + check.stderr)
    env = environment(conf)
    (out / 'env.json').write_text(json.dumps(env, indent=1) + '\n')
    log = open(out / 'servers.log', 'ab')

    startup = []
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
                for scenario in SCENARIOS:
                    r = run_scenario(proc, scenario, out, rep, server)
                    print(f"r{rep} {server:6} {scenario[0]:14} {r['requests_per_s']:>12,.0f} req/s "
                          f"p99 {r['latency_ms'].get('p99', 0):8.3f} ms  cpu {r['server_cpu_cores']:.2f}  "
                          f"rss {(r['peak_rss_kib'] or 0) / KIB:.1f} MiB  err {r['errors'] + r['non_2xx']}",
                          flush=True)
                    time.sleep(COOLDOWN_S)
            finally:
                stop(proc)
    report_macos.report(out, SCENARIOS, SERVERS)


if __name__ == '__main__':
    args = sys.argv[1:]
    if args[:1] == ['run']:
        run('--quick' in args)
    elif args[:1] == ['report'] and len(args) == 2:
        report_macos.report(Path(args[1]), SCENARIOS, SERVERS)
    else:
        sys.exit(__doc__)
