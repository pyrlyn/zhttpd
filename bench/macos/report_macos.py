"""Summaries, tables and charts for the native macOS zhttpd vs nginx run (standard library only).

report(run_dir, scenarios, servers) reads the per-run JSON files written by run_macos.py and writes
docs/benchmarks/macos/: results.json, results.csv, results.md, env.json, nginx.conf, raw/ and the
SVG charts (no PNG). Charts are drawn with pyrlyn-charts (docs/benchmarks/charts/requirements.txt).
"""
import csv
import json
import shutil
import statistics
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
DOCS = ROOT / 'docs' / 'benchmarks' / 'macos'
CHARTS = ROOT / 'docs' / 'benchmarks' / 'charts'
KIB = 1024
MIB = KIB * KIB
PERCENT = 100
SIZES = {'1k': '1 KiB', '100k': '100 KiB', '1m': '1 MiB', '10m': '10 MiB'}
SWEEP = ('1k@c1', '1k@c16', '1k@c64', '1k@c256')
OURS_NAME, BASE_NAME = 'zhttpd', 'nginx'


def median_or_none(values):
    values = [v for v in values if v is not None]
    return statistics.median(values) if values else None


def summarize(runs, scenarios, servers):
    """One row per scenario and server: medians over repetitions, min/max and spread of requests/s."""
    summary = []
    for name, path, ka, conns, group, size in scenarios:
        for server in servers:
            rs = [r for r in runs if r['scenario'] == name and r['server'] == server]
            if not rs:
                continue
            rps = [r['requests_per_s'] for r in rs]
            med = statistics.median(rps)
            row = {
                'scenario': name, 'server': server, 'group': group, 'size': size, 'path': path,
                'keepalive': ka, 'connections': conns, 'reps': len(rs),
                'rps': med, 'rps_min': min(rps), 'rps_max': max(rps),
                'rps_spread_pct': (max(rps) - min(rps)) / med * PERCENT if med else None,
                'mib_per_s': median_or_none(r['mib_per_s'] for r in rs),
                'p50_ms': median_or_none(r['latency_ms'].get('p50') for r in rs),
                'p95_ms': median_or_none(r['latency_ms'].get('p95') for r in rs),
                'p99_ms': median_or_none(r['latency_ms'].get('p99') for r in rs),
                'server_cpu_cores': median_or_none(r['server_cpu_cores'] for r in rs),
                'peak_rss_mib': max((r['peak_rss_kib'] or 0) for r in rs) / KIB,
                'mean_rss_mib': median_or_none(r['mean_rss_kib'] for r in rs) / KIB
                if any(r['mean_rss_kib'] for r in rs) else None,
                'non_2xx_or_errors': sum(r['non_2xx'] + r['errors'] for r in rs),
            }
            row['rps_per_server_core'] = row['rps'] / row['server_cpu_cores'] if row['server_cpu_cores'] else None
            summary.append(row)
    # the 64-connection 1 KiB keep-alive run is also the c64 point of the concurrency sweep
    for row in [r for r in summary if r['scenario'] == '1k-ka-c64']:
        summary.append(dict(row, group='sweep', size='1k@c64'))
    return summary


def summarize_startup(startup, env, servers):
    rows = []
    for server in servers:
        rs = [r for r in startup if r['server'] == server]
        ms = [r['startup_ms'] for r in rs]
        rows.append({'server': server, 'reps': len(rs), 'startup_ms': statistics.median(ms),
                     'startup_ms_min': min(ms), 'startup_ms_max': max(ms),
                     'idle_rss_mib': statistics.median(r['idle_rss_kib'] for r in rs) / KIB,
                     'binary_mib': env['binary_bytes'][server] / MIB})
    return rows


def pick(summary, size, ka, server):
    return next((s for s in summary if s['size'] == size and s['keepalive'] == ka and s['server'] == server), None)


def ratio(a, b):
    return f'{a / b:.2f}x' if a is not None and b else '-'


def write_table(summary, startup):
    lines = ['| scenario | metric | zhttpd | nginx | zhttpd / nginx |', '|---|---|---:|---:|---:|']
    spec = [('rps', 'requests/s (median)', '{:,.0f}'), ('rps_spread_pct', 'requests/s spread, max-min (%)', '{:.1f}'),
            ('p50_ms', 'p50 ms', '{:.3f}'), ('p95_ms', 'p95 ms', '{:.3f}'), ('p99_ms', 'p99 ms', '{:.3f}'),
            ('server_cpu_cores', 'server CPU cores', '{:.2f}'),
            ('rps_per_server_core', 'requests per server CPU-second', '{:,.0f}'),
            ('peak_rss_mib', 'peak RSS MiB', '{:.1f}'), ('non_2xx_or_errors', 'non-2xx or errors', '{:,}')]
    for s in summary:
        if s['server'] != OURS_NAME or (s['group'] == 'sweep' and s['size'] == '1k@c64'):
            continue
        n = next((x for x in summary if x['scenario'] == s['scenario'] and x['server'] == BASE_NAME), None)
        if n is None:
            continue
        for key, text, fmt in spec:
            if s[key] is None or n[key] is None:
                continue
            r = ratio(s[key], n[key]) if key not in ('rps_spread_pct', 'non_2xx_or_errors') else ''
            lines.append(f"| {s['scenario']} | {text} | {fmt.format(s[key])} | {fmt.format(n[key])} | {r} |")
    z, n = (next(r for r in startup if r['server'] == x) for x in (OURS_NAME, BASE_NAME))
    for key, text, fmt in (('startup_ms', 'startup to first 200, ms (median)', '{:.1f}'),
                           ('idle_rss_mib', 'idle RSS MiB, all processes', '{:.1f}'),
                           ('binary_mib', 'binary size MiB', '{:.2f}')):
        lines.append(f'| process | {text} | {fmt.format(z[key])} | {fmt.format(n[key])} | {ratio(z[key], n[key])} |')
    return '\n'.join(lines) + '\n'


def environment_line(env):
    return (f"{env['machine']}, {env['cpus']} CPUs, {env['memory_gib']:.0f} GiB, {env['os']}, native, "
            f"{env['workers']} workers each")


def overview_chart(summary, startup, env, nginx_name):
    from pyrlyn_charts import BASE, OURS, Bar, Chart, Group, Panel, fmt_value, time_unit

    def pair(size, ka, key, rng=False, scale=1.0):
        out = []
        for role, server, name in ((OURS, OURS_NAME, OURS_NAME), (BASE, BASE_NAME, nginx_name)):
            row = pick(summary, size, ka, server)
            if row is None or row.get(key) is None:
                out.append(Bar(None, role, name=name))
                continue
            lo, hi = (row[key + '_min'] * scale, row[key + '_max'] * scale) if rng else (None, None)
            out.append(Bar(row[key] * scale, role, name=name, lo=lo, hi=hi))
        return out

    def proc_pair(key):
        rows = {r['server']: r for r in startup}
        return [Bar(rows[OURS_NAME][key], OURS), Bar(rows[BASE_NAME][key], BASE)]

    reps = env['reps']
    chart = Chart(f'zhttpd vs {nginx_name}: concurrency, dynamic response and process cost',
                  f'HTTP/1.1 over loopback, one shared nginx.conf. {environment_line(env)}. Median of {reps} runs.',
                  kicker='zhttpd \u00b7 benchmarks \u00b7 macOS',
                  legend=[(OURS_NAME, OURS), (nginx_name, BASE)],
                  footnote=[f'Badge: zhttpd relative to {nginx_name} (\u00d7). Thin line under a bar: min to max '
                            f'of the {reps} repetitions.'],
                  aria=f'zhttpd vs {nginx_name} on macOS: concurrency sweep, dynamic response, CPU efficiency, '
                       'startup, idle memory, binary size')
    chart.add(Panel('Concurrency sweep', '1 KiB file, keep-alive \u00b7 higher is better',
                    [Group(s.split('@')[1], [Bar(b.value, b.role, lo=b.lo, hi=b.hi) for b in pair(s, True, 'rps', True)])
                     for s in SWEEP], unit='requests per second', bar_h=12, fmt=lambda v: fmt_value(v, 0)))
    chart.add(Panel('Tiny dynamic response', '`return 200 "3"`, keep-alive, 64 connections \u00b7 higher is better',
                    [Group(None, pair('dyn', True, 'rps', True))], unit='requests per second', bar_h=22,
                    fmt=lambda v: fmt_value(v, 0)))
    lat = [pick(summary, 'dyn', True, s) for s in (OURS_NAME, BASE_NAME)]
    unit, k = time_unit([r[f'{p}_ms'] for r in lat if r for p in ('p50', 'p95', 'p99')])
    chart.add(Panel('Dynamic response latency', 'keep-alive, 64 connections \u00b7 lower is better',
                    [Group(p, [Bar(b.value, b.role) for b in pair('dyn', True, f'{p}_ms', scale=k)])
                     for p in ('p50', 'p95', 'p99')],
                    unit='milliseconds' if unit == 'ms' else 'microseconds', bar_h=12))
    chart.add(Panel('Requests per server CPU-second', 'Keep-alive, 64 connections \u00b7 higher is better',
                    [Group(label, [Bar(b.value, b.role) for b in pair(size, True, 'rps_per_server_core')])
                     for size, label in SIZES.items()], unit='requests per CPU-second', bar_h=12,
                    fmt=lambda v: fmt_value(v, 0)))
    chart.add(Panel('Startup', 'Spawn to first 200 response \u00b7 lower is better',
                    [Group(None, proc_pair('startup_ms'))], unit='milliseconds', bar_h=22))
    chart.add(Panel('Idle memory (RSS)', 'Master and workers after startup \u00b7 lower is better',
                    [Group(None, proc_pair('idle_rss_mib'))], unit='MiB', bar_h=22, fmt=lambda v: fmt_value(v, 1)))
    chart.add(Panel('Binary size', 'Static OpenSSL in both \u00b7 lower is better',
                    [Group(None, proc_pair('binary_mib'))], unit='MiB', bar_h=22, fmt=lambda v: fmt_value(v, 2)))
    return chart


def charts(summary, startup, env, out_dir=DOCS):
    """Write the SVG charts (SVG only) and return their paths."""
    sys.path.insert(0, str(CHARTS))
    import zhttpd_charts
    nginx_name = f"nginx {env['nginx_version']}"
    written = []
    sub = (f'HTTP/1.1, 64 connections, one shared nginx.conf. {environment_line(env)}. '
           f"Median of {env['reps']} runs.")
    for size, label in SIZES.items():
        if not any(r['size'] == size for r in summary):
            continue
        chart = zhttpd_charts.build(summary, size, label, nginx=env['nginx_version'], subtitle=sub,
                                    kicker='zhttpd \u00b7 benchmarks \u00b7 macOS')
        path = out_dir / f'zhttpd-vs-nginx-macos-{size}.svg'
        chart.save(str(path))
        written.append(path)
    path = out_dir / 'zhttpd-vs-nginx-macos-overview.svg'
    overview_chart(summary, startup, env, nginx_name).save(str(path))
    written.append(path)
    return written


def load_runs(run_dir):
    runs = []
    for f in sorted(run_dir.glob('*.r*.json')):
        runs.append(json.loads(f.read_text()))
    return runs


def report(run_dir, scenarios, servers, out_dir=DOCS):
    run_dir = Path(run_dir)
    env = json.loads((run_dir / 'env.json').read_text())
    runs = load_runs(run_dir)
    startup_runs = json.loads((run_dir / 'startup.json').read_text())
    summary = summarize(runs, scenarios, servers)
    startup = summarize_startup(startup_runs, env, servers)
    out_dir.mkdir(parents=True, exist_ok=True)
    raw = out_dir / 'raw'
    shutil.rmtree(raw, ignore_errors=True)
    raw.mkdir()
    for f in run_dir.iterdir():
        if f.is_file() and f.suffix in ('.json', '.txt', '.conf'):
            shutil.copy2(f, raw / f.name)
    shutil.copy2(run_dir / 'nginx.conf', out_dir / 'nginx.conf')
    (out_dir / 'env.json').write_text(json.dumps(env, indent=1) + '\n')
    (out_dir / 'results.json').write_text(json.dumps(
        {'result_dir': run_dir.name, 'environment': environment_line(env), 'nginx_version': env['nginx_version'],
         'summary': summary, 'startup': startup, 'runs': runs, 'startup_runs': startup_runs}, indent=1) + '\n')
    with open(out_dir / 'results.csv', 'w', newline='') as f:
        w = csv.DictWriter(f, fieldnames=list(summary[0]))
        w.writeheader()
        w.writerows(summary)
    table = write_table(summary, startup)
    (out_dir / 'results.md').write_text(table)
    print(table)
    for p in charts(summary, startup, env, out_dir):
        print('wrote', p.relative_to(ROOT) if p.is_relative_to(ROOT) else p)




def compare_clients(go_path, oha_path, servers=None):
    """Side-by-side table of two result sets (docs dir or results.json parent)."""
    servers = servers or (OURS_NAME, BASE_NAME)

    def load(path):
        path = Path(path)
        data = path if path.name == 'results.json' else path / 'results.json'
        return json.loads(data.read_text())

    go, oha = load(go_path), load(oha_path)
    go_env, oha_env = go.get('environment') or '', oha.get('environment') or ''
    lines = [
        '| scenario | server | Go req/s | oha req/s | oha / Go | Go p99 ms | oha p99 ms | Go ratio vs nginx | oha ratio vs nginx |',
        '|---|---|---:|---:|---:|---:|---:|---:|---:|',
    ]
    seen = []
    for row in go['summary']:
        key = (row['scenario'], row['server'])
        if key in seen or row['group'] == 'sweep' and row['size'] == '1k@c64':
            continue
        seen.append(key)
        other = next((r for r in oha['summary'] if r['scenario'] == row['scenario'] and r['server'] == row['server']), None)
        if other is None:
            continue
        def vs_nginx(summary, scenario, value_key):
            z = next((r for r in summary if r['scenario'] == scenario and r['server'] == OURS_NAME), None)
            n = next((r for r in summary if r['scenario'] == scenario and r['server'] == BASE_NAME), None)
            if not z or not n or not n.get(value_key):
                return '-'
            return f"{z[value_key] / n[value_key]:.2f}x"
        go_ratio = vs_nginx(go['summary'], row['scenario'], 'rps') if row['server'] == OURS_NAME else ''
        oha_ratio = vs_nginx(oha['summary'], row['scenario'], 'rps') if row['server'] == OURS_NAME else ''
        rel = ratio(other['rps'], row['rps'])
        lines.append(
            f"| {row['scenario']} | {row['server']} | {row['rps']:,.0f} | {other['rps']:,.0f} | {rel} | "
            f"{row['p99_ms']:.3f} | {other['p99_ms']:.3f} | {go_ratio} | {oha_ratio} |")
    head = (f"Go load generator: {go_env}\noha: {oha_env}\n\n")
    return head + '\n'.join(lines) + '\n'


def redraw(out_dir=DOCS):
    """Redraw the SVG charts from the committed results.json and env.json (no benchmark run)."""
    data = json.loads((out_dir / 'results.json').read_text())
    env = json.loads((out_dir / 'env.json').read_text())
    for p in charts(data['summary'], data['startup'], env, out_dir):
        print('wrote', p.relative_to(ROOT) if p.is_relative_to(ROOT) else p)


if __name__ == '__main__':
    redraw()
