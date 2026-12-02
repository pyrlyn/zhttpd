#!/usr/bin/env python3
"""zhttpd vs the latest stable nginx: setup, run and report (Linux VM only).

    python3 bench/zhttpd_vs_nginx.py setup            # build tools inside the VM
    python3 bench/zhttpd_vs_nginx.py run              # bench/run.sh + report
    python3 bench/zhttpd_vs_nginx.py report RESULT_DIR

`run` drives the existing harness (bench/run.sh, bench/measure.py) with
bench/zhttpd-vs-nginx.scenarios: one identical rendered nginx.conf for both
servers, one worker each pinned to CPU 0, oha pinned to CPU 1, ABBA order.
`report` writes docs/benchmarks/: results.json, results.csv, results.md,
one chart per size class (PNG + SVG), env.txt, nginx.conf and raw/.
Everything runs inside the Lima VM; nothing is installed on the host.
"""
import csv
import hashlib
import json
import os
import platform
import shutil
import statistics
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BENCH = ROOT / 'bench'
DOCS = ROOT / 'docs' / 'benchmarks'
SCENARIOS = BENCH / 'zhttpd-vs-nginx.scenarios'
TOOLS = Path(os.environ.get('TOOLS', Path.home() / 'zhttpd-bench-tools'))
NGINX_VERSION = os.environ.get('NGINX_VERSION', '1.30.8')  # nginx.org stable, 2026-12-02
ZIG_VERSION = '0.17.1'
OHA_VERSION = '1.16.0'
SERVERS = ('zhttpd', 'nginx')
SIZES = {'1k': '1 KiB', '100k': '100 KiB', '1m': '1 MiB', '10m': '10 MiB'}
COLORS = {'zhttpd': '#f7a41d', 'nginx': '#009639'}


def sh(*cmd, cwd=None, env=None):
    print('+', ' '.join(map(str, cmd)), flush=True)
    subprocess.run([str(c) for c in cmd], cwd=cwd, env=env, check=True)


def sha256(path):
    with open(path, 'rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def fetch(url, dest):
    if not dest.exists():
        sh('curl', '-fL', '-o', f'{dest}.part', url)
        os.replace(f'{dest}.part', dest)
    return dest


def paths():
    return {
        'zig': TOOLS / f'zig-aarch64-linux-{ZIG_VERSION}' / 'zig',
        'openssl': TOOLS / 'openssl-install',
        'http_deps': TOOLS / 'http-install',
        'zhttpd': ROOT / 'zig-out-linux' / 'bin' / 'zhttpd',
        'nginx': TOOLS / f'nginx-{NGINX_VERSION}-install' / 'sbin' / 'nginx',
        'oha': TOOLS / 'oha',
    }


def setup():
    if platform.system() != 'Linux':
        sys.exit('setup must run inside the Linux VM')
    TOOLS.mkdir(parents=True, exist_ok=True)
    p = paths()
    jobs = str(os.cpu_count() or 2)
    sh('sudo', 'apt-get', 'install', '-y', '--no-install-recommends', 'build-essential', 'cmake',
       'curl', 'xz-utils', 'perl', 'python3-matplotlib', 'libpcre2-dev', 'zlib1g-dev')
    if not p['zig'].exists():
        tar = fetch(f'https://ziglang.org/download/{ZIG_VERSION}/zig-aarch64-linux-{ZIG_VERSION}.tar.xz',
                    TOOLS / f'zig-{ZIG_VERSION}.tar.xz')
        sh('tar', '-xJf', tar, '-C', TOOLS)
    # Pinned, checksum-verified sources and the repository's OpenSSL patches (as mise does).
    sh('bash', ROOT / 'scripts' / 'fetch-deps.sh')
    if not (p['openssl'] / 'lib' / 'libssl.a').exists():
        src = TOOLS / 'openssl-3.5.9'
        shutil.rmtree(src, ignore_errors=True)
        sh('tar', '-xzf', ROOT / 'deps' / 'openssl-3.5.9.tar.gz', '-C', TOOLS)
        for patch in sorted((ROOT / 'deps' / 'patches').glob('openssl-*.patch')):
            sh('patch', '-N', '-p1', '-i', patch, cwd=src)
        # enable-ktls: zhttpd seals TLS records itself through OpenSSL's kTLS
        # hand-off (src/server/tls_tx.c); nginx links the same build.
        sh('perl', './Configure', 'no-shared', 'no-tests', 'no-docs', 'enable-ktls',
           f'--prefix={p["openssl"]}', '--libdir=lib', '-ffunction-sections', '-fdata-sections', cwd=src)
        sh('make', f'-j{jobs}', cwd=src)
        sh('make', 'install_sw', cwd=src)
    if not (p['http_deps'] / 'lib' / 'libnghttp2.a').exists():
        src, build = ROOT / 'deps' / 'nghttp2-1.71.0', TOOLS / 'nghttp2-build'
        sh('cmake', '-S', src, '-B', build, '-DCMAKE_BUILD_TYPE=Release',
           f'-DCMAKE_INSTALL_PREFIX={p["http_deps"]}', '-DCMAKE_C_FLAGS=-ffunction-sections -fdata-sections',
           '-DCMAKE_INSTALL_LIBDIR=lib', '-DENABLE_LIB_ONLY=ON', '-DENABLE_APP=OFF', '-DENABLE_EXAMPLES=OFF',
           '-DENABLE_SHARED_LIB=OFF', '-DENABLE_STATIC_LIB=ON', '-DBUILD_SHARED_LIBS=OFF',
           '-DBUILD_STATIC_LIBS=ON', '-DBUILD_TESTING=OFF')
        sh('cmake', '--build', build, '--parallel', jobs)
        sh('cmake', '--install', build)
    # zhttpd: the `mise run build` configuration (ReleaseFast, TLS, HTTP/2, HTTP/3).
    env = dict(os.environ, ZIG_GLOBAL_CACHE_DIR=str(TOOLS / 'zig-global-cache'),
               ZIG_LOCAL_CACHE_DIR=str(TOOLS / 'zig-local-cache'))
    sh(p['zig'], 'build', '-Doptimize=ReleaseFast', '-Dtls=true', '-Dhttp=true',
       f'-Dopenssl={p["openssl"]}', f'-Dhttp-deps={p["http_deps"]}', '-p', ROOT / 'zig-out-linux',
       cwd=ROOT, env=env)
    # nginx: latest stable from nginx.org, linked with the same OpenSSL build.
    if not p['nginx'].exists():
        tar = fetch(f'https://nginx.org/download/nginx-{NGINX_VERSION}.tar.gz',
                    TOOLS / f'nginx-{NGINX_VERSION}.tar.gz')
        print(f'nginx-{NGINX_VERSION}.tar.gz sha256 {sha256(tar)}')
        sh('tar', '-xzf', tar, '-C', TOOLS)
        src = TOOLS / f'nginx-{NGINX_VERSION}'
        sh('./configure', f'--prefix={p["nginx"].parent.parent}',
           f'--with-cc-opt=-O2 -I{p["openssl"]}/include', f'--with-ld-opt=-L{p["openssl"]}/lib',
           '--with-http_ssl_module', '--with-http_v2_module', '--with-http_v3_module', '--with-threads',
           cwd=src)
        sh('make', f'-j{jobs}', cwd=src)
        sh('make', 'install', cwd=src)
    if not p['oha'].exists():
        fetch(f'https://github.com/hatoo/oha/releases/download/v{OHA_VERSION}/oha-linux-arm64', p['oha'])
        p['oha'].chmod(0o755)
    for tool in ('zhttpd', 'nginx'):
        sh(p[tool], '-V')
    sh(p['oha'], '--version')


def run():
    p = paths()
    before = set((BENCH / 'results').glob('*')) if (BENCH / 'results').exists() else set()
    env = dict(os.environ, SERVERS=' '.join(SERVERS), SCENARIOS_FILE=str(SCENARIOS),
               ZHTTPD=str(p['zhttpd']), NGINX=str(p['nginx']), OHA=str(p['oha']),
               OPENSSL_BIN=str(p['openssl'] / 'bin' / 'openssl'),  # bench certs (scripts/gen-certs.sh)
               WORKERS=os.environ.get('WORKERS', '1'), SERVER_CPUS=os.environ.get('SERVER_CPUS', '0'),
               LOAD_CPUS=os.environ.get('LOAD_CPUS', '1'), DURATION=os.environ.get('DURATION', '15'),
               WARMUP=os.environ.get('WARMUP', '3'), REPS=os.environ.get('REPS', '3'))
    sh('bash', BENCH / 'run.sh', env=env)
    new = sorted(set((BENCH / 'results').glob('*')) - before)
    if not new:
        sys.exit('bench/run.sh produced no result directory')
    # Which nginx.conf directives zhttpd accepts but ignores (identical file for both servers).
    check = subprocess.run([p['zhttpd'], '-t', '-p', BENCH / 'run' / 'zhttpd', '-c', new[-1] / 'nginx.conf'],
                           capture_output=True, text=True)
    (new[-1] / 'zhttpd-t.txt').write_text(check.stdout + check.stderr)
    report(new[-1])


def last_json(text):
    for line in reversed(text.splitlines()):
        line = line.strip()
        if line.startswith('{'):
            return json.loads(line)
    return {}


def report(out):
    out = Path(out)
    rows = []
    for r in csv.DictReader(open(out / 'runs.csv')):
        d = json.load(open(out / r['file']))
        err = out / (r['file'] + '.err')
        m = last_json(err.read_text()) if err.exists() else {}
        mem = m.get('server_memory') or {}
        lat = d.get('latencyPercentiles') or {}
        codes = d.get('statusCodeDistribution') or {}
        errs = d.get('errorDistribution') or {}
        total = sum(codes.values()) + sum(errs.values())
        good = sum(v for k, v in codes.items() if k.startswith('2'))
        name = r['scenario']
        size, mode = name.split('-')[1], name.split('-')[2]
        rows.append({
            'rep': int(r['rep']), 'server': r['server'], 'scenario': name, 'size': size,
            'keepalive': mode == 'ka', 'requests': total, 'non_2xx_or_errors': total - good,
            'rps': d['summary']['requestsPerSec'] * good / max(1, total),
            'p50_ms': lat.get('p50', 0) * 1000, 'p95_ms': lat.get('p95', 0) * 1000,
            'p99_ms': lat.get('p99', 0) * 1000,
            'peak_rss_mib': mem.get('peak_rss_kib', 0) / 1024, 'mean_rss_mib': mem.get('mean_rss_kib', 0) / 1024,
            'peak_pss_mib': mem.get('peak_pss_kib', 0) / 1024, 'mean_pss_mib': mem.get('mean_pss_kib', 0) / 1024,
            'server_cpu_cores': m.get('server_cpu_cores'), 'client_cpu_cores': m.get('client_cpu_cores'),
            'file': r['file'],
        })
    metrics = ('rps', 'p50_ms', 'p95_ms', 'p99_ms', 'peak_rss_mib', 'mean_rss_mib', 'peak_pss_mib',
               'mean_pss_mib', 'server_cpu_cores', 'client_cpu_cores')
    summary = []
    for name in dict.fromkeys(r['scenario'] for r in rows):
        for server in SERVERS:
            rs = [r for r in rows if r['scenario'] == name and r['server'] == server]
            if not rs:
                continue
            s = {'scenario': name, 'server': server, 'size': rs[0]['size'], 'keepalive': rs[0]['keepalive'],
                 'reps': len(rs), 'non_2xx_or_errors': sum(r['non_2xx_or_errors'] for r in rs),
                 'rps_min': min(r['rps'] for r in rs), 'rps_max': max(r['rps'] for r in rs)}
            for k in metrics:
                vals = [r[k] for r in rs if r[k] is not None]
                s[k] = statistics.median(vals) if vals else None
            # peak over all repetitions is the honest peak
            s['peak_rss_mib'] = max(r['peak_rss_mib'] for r in rs)
            s['peak_pss_mib'] = max(r['peak_pss_mib'] for r in rs)
            # oha shares a 2 vCPU guest: requests per server CPU-second shows efficiency
            # even when the single-core client caps absolute requests/s.
            s['rps_per_server_core'] = (s['rps'] / s['server_cpu_cores']) if s['server_cpu_cores'] else None
            summary.append(s)

    DOCS.mkdir(parents=True, exist_ok=True)
    raw = DOCS / 'raw'
    shutil.rmtree(raw, ignore_errors=True)
    raw.mkdir()
    for f in out.iterdir():
        if f.is_file():
            shutil.copy2(f, raw / f.name)
    shutil.copy2(out / 'nginx.conf', DOCS / 'nginx.conf')
    shutil.copy2(out / 'env.txt', DOCS / 'env.txt')
    json.dump({'result_dir': out.name, 'summary': summary, 'runs': rows},
              open(DOCS / 'results.json', 'w'), indent=1)
    with open(DOCS / 'results.csv', 'w', newline='') as f:
        w = csv.DictWriter(f, fieldnames=list(summary[0]))
        w.writeheader()
        w.writerows(summary)
    write_table(summary)
    charts(summary)


def get(summary, size, ka, server):
    return next((s for s in summary if s['size'] == size and s['keepalive'] == ka and s['server'] == server), None)


def write_table(summary):
    lines = ['| size | metric | zhttpd | nginx | zhttpd / nginx |', '|---|---|---:|---:|---:|']
    spec = [(True, 'rps', 'requests/s (keep-alive)', '{:,.0f}'),
            (True, 'p50_ms', 'p50 ms (keep-alive)', '{:.2f}'), (True, 'p95_ms', 'p95 ms (keep-alive)', '{:.2f}'),
            (True, 'p99_ms', 'p99 ms (keep-alive)', '{:.2f}'),
            (True, 'rps_per_server_core', 'requests per server CPU-second (keep-alive)', '{:,.0f}'),
            (True, 'server_cpu_cores', 'server CPU cores used (keep-alive)', '{:.2f}'),
            (True, 'client_cpu_cores', 'oha CPU cores used (keep-alive)', '{:.2f}'),
            (False, 'rps', 'new connections/s (keep-alive off)', '{:,.0f}'),
            (False, 'rps_per_server_core', 'connections per server CPU-second (keep-alive off)', '{:,.0f}'),
            (False, 'p99_ms', 'p99 ms (keep-alive off)', '{:.2f}'),
            (True, 'peak_rss_mib', 'peak RSS MiB (keep-alive)', '{:.1f}'),
            (True, 'mean_rss_mib', 'average RSS MiB (keep-alive)', '{:.1f}'),
            (False, 'peak_rss_mib', 'peak RSS MiB (keep-alive off)', '{:.1f}'),
            (False, 'mean_rss_mib', 'average RSS MiB (keep-alive off)', '{:.1f}')]
    for size, label in SIZES.items():
        for ka, key, text, fmt in spec:
            z, n = get(summary, size, ka, 'zhttpd'), get(summary, size, ka, 'nginx')
            if not z or not n:
                continue
            if z[key] is None or n[key] is None:
                continue
            ratio = f'{z[key] / n[key]:.2f}x' if n[key] else '-'
            lines.append(f'| {label} | {text} | {fmt.format(z[key])} | {fmt.format(n[key])} | {ratio} |')
    (DOCS / 'results.md').write_text('\n'.join(lines) + '\n')
    print('\n'.join(lines))


def charts(summary):
    import matplotlib
    matplotlib.use('Agg')
    import matplotlib.pyplot as plt
    plt.rcParams.update({'svg.hashsalt': 'zhttpd', 'font.size': 9})
    for size, label in SIZES.items():
        fig, ax = plt.subplots(2, 2, figsize=(10, 7))
        fig.suptitle(f'zhttpd vs nginx {NGINX_VERSION}: {label} static file, HTTP/1.1, 64 connections '
                     '(Lima VM, 2 vCPU / 4 GiB)')

        def bars(a, groups, key_of, title, unit, fmt):
            width = 0.38
            for i, server in enumerate(SERVERS):
                vals = []
                for g in groups:
                    s = get(summary, size, g[1], server)
                    vals.append(s[g[2]] if s else 0)
                xs = [j + (i - 0.5) * width for j in range(len(groups))]
                b = a.bar(xs, vals, width, label=server, color=COLORS[server])
                a.bar_label(b, labels=[fmt.format(v) for v in vals], fontsize=7, padding=2)
            a.set_xticks(range(len(groups)), [g[0] for g in groups])
            a.set_title(title)
            a.set_ylabel(unit)
            a.margins(y=0.18)
            a.legend(fontsize=8)

        bars(ax[0][0], [('keep-alive', True, 'rps')], None, 'Throughput (higher is better)',
             'requests/s', '{:,.0f}')
        bars(ax[0][1], [('p50', True, 'p50_ms'), ('p95', True, 'p95_ms'), ('p99', True, 'p99_ms')], None,
             'Latency, keep-alive (lower is better)', 'ms', '{:.2f}')
        bars(ax[1][0], [('keep-alive off', False, 'rps')], None,
             'New connections/s, 1 request each (higher is better)', 'connections/s', '{:,.0f}')
        bars(ax[1][1], [('peak, keep-alive', True, 'peak_rss_mib'), ('avg, keep-alive', True, 'mean_rss_mib'),
                        ('peak, no keep-alive', False, 'peak_rss_mib'), ('avg, no keep-alive', False, 'mean_rss_mib')],
             None, 'Server RSS under load (lower is better)', 'MiB', '{:.1f}')
        fig.tight_layout()
        for ext in ('png', 'svg'):
            fig.savefig(DOCS / f'zhttpd-vs-nginx-{size}.{ext}', dpi=130 if ext == 'png' else None,
                        metadata={'Date': None} if ext == 'svg' else None)
        plt.close(fig)


if __name__ == '__main__':
    cmd = sys.argv[1] if len(sys.argv) > 1 else ''
    if cmd == 'setup':
        setup()
    elif cmd == 'run':
        run()
    elif cmd == 'report' and len(sys.argv) == 3:
        report(sys.argv[2])
    else:
        sys.exit(__doc__)
