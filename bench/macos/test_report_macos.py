"""Tests for bench/macos/report_macos.py (unittest, standard library only).

    PYTHONPATH=<pyrlyn-charts>/src python3 -m unittest discover -s bench/macos -p 'test_*.py'

The chart test is skipped when pyrlyn-charts is not importable.
"""
import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import report_macos  # noqa: E402

SCENARIOS = [
    ('1k-ka-c64', '/static/1k.bin', True, 64, 'size', '1k'),
    ('dyn-ka-c64', '/baseline11', True, 64, 'dynamic', 'dyn'),
]
SERVERS = ('zhttpd', 'nginx')
HAVE_CHARTS = importlib.util.find_spec('pyrlyn_charts') is not None


def run(scenario, server, rep, rps, p99, cpu=1.0, rss_kib=2048, errors=0):
    return {'scenario': scenario, 'server': server, 'rep': rep, 'requests_per_s': rps, 'mib_per_s': 1.0,
            'latency_ms': {'p50': p99 / 2, 'p95': p99 * 0.9, 'p99': p99}, 'server_cpu_cores': cpu,
            'peak_rss_kib': rss_kib, 'mean_rss_kib': rss_kib / 2, 'non_2xx': 0, 'errors': errors}


def sample_runs():
    runs = []
    for rep, (z, n) in enumerate(((100.0, 50.0), (120.0, 60.0), (110.0, 40.0)), 1):
        for name in ('1k-ka-c64', 'dyn-ka-c64'):
            runs.append(run(name, 'zhttpd', rep, z, 1.0, rss_kib=1024 * rep))
            runs.append(run(name, 'nginx', rep, n, 2.0, cpu=0.5, errors=1))
    return runs


ENV = {'machine': 'Test CPU', 'cpus': 8, 'memory_gib': 16, 'os': 'macOS 0 (arm64)', 'workers': 4, 'reps': 3,
       'nginx_version': '1.2.3', 'binary_bytes': {'zhttpd': 2 * 1024 * 1024, 'nginx': 4 * 1024 * 1024}}
STARTUP = [{'server': s, 'rep': r, 'startup_ms': ms, 'idle_rss_kib': 4096}
           for r in (1, 2, 3) for s, ms in (('zhttpd', 5.0 + r), ('nginx', 10.0 + r))]


class SummaryTest(unittest.TestCase):
    def setUp(self):
        self.summary = report_macos.summarize(sample_runs(), SCENARIOS, SERVERS)

    def row(self, scenario, server, group=None):
        return next(r for r in self.summary if r['scenario'] == scenario and r['server'] == server
                    and (group is None or r['group'] == group))

    def test_median_min_max_and_spread(self):
        z = self.row('1k-ka-c64', 'zhttpd', 'size')
        self.assertEqual((z['rps'], z['rps_min'], z['rps_max'], z['reps']), (110.0, 100.0, 120.0, 3))
        self.assertAlmostEqual(z['rps_spread_pct'], 20 / 110 * 100)

    def test_peak_rss_is_the_maximum_over_repetitions(self):
        self.assertEqual(self.row('1k-ka-c64', 'zhttpd', 'size')['peak_rss_mib'], 3.0)

    def test_cpu_efficiency_and_errors(self):
        n = self.row('dyn-ka-c64', 'nginx')
        self.assertEqual(n['rps_per_server_core'], 100.0)
        self.assertEqual(n['non_2xx_or_errors'], 3)

    def test_c64_row_doubles_as_sweep_point(self):
        sweep = self.row('1k-ka-c64', 'zhttpd', 'sweep')
        self.assertEqual(sweep['size'], '1k@c64')

    def test_table_has_ratios_and_process_rows(self):
        startup = report_macos.summarize_startup(STARTUP, ENV, SERVERS)
        table = report_macos.write_table(self.summary, startup)
        self.assertIn('| 1k-ka-c64 | requests/s (median) | 110 | 50 | 2.20x |', table)
        self.assertIn('| process | binary size MiB | 2.00 | 4.00 | 0.50x |', table)
        self.assertIn('| process | startup to first 200, ms (median) | 7.0 | 12.0 | 0.58x |', table)
        self.assertEqual(table.count('| 1k-ka-c64 | requests/s (median)'), 1)


@unittest.skipUnless(HAVE_CHARTS, 'pyrlyn-charts is not installed')
class ChartTest(unittest.TestCase):
    def test_svg_only_in_the_shared_style(self):
        summary = report_macos.summarize(sample_runs(), SCENARIOS, SERVERS)
        startup = report_macos.summarize_startup(STARTUP, ENV, SERVERS)
        with tempfile.TemporaryDirectory() as tmp:
            written = report_macos.charts(summary, startup, ENV, Path(tmp))
            self.assertEqual(sorted(p.suffix for p in Path(tmp).iterdir()), ['.svg'] * len(written))
            for path in written:
                svg = path.read_text()
                self.assertTrue(svg.startswith('<svg'))
                self.assertNotIn('<style', svg)
                self.assertNotIn('prefers-color-scheme', svg)
                self.assertIn('#3b7df0', svg.lower())
            again = report_macos.charts(summary, startup, ENV, Path(tmp))
            self.assertEqual([p.read_text() for p in again], [p.read_text() for p in written])


if __name__ == '__main__':
    unittest.main()


class OhaParseTest(unittest.TestCase):
    def test_parse_oha_counts_2xx_and_converts_latency(self):
        import run_macos
        raw = json.dumps({
            'summary': {'successRate': 1.0, 'total': 10.0, 'slowest': 0.02, 'fastest': 0.0001,
                        'average': 0.001, 'requestsPerSec': 1000.0, 'totalData': 1024000, 'sizePerSec': 102400.0},
            'latencyPercentiles': {'p50': 0.001, 'p95': 0.002, 'p99': 0.003},
            'statusCodeDistribution': {'200': 10000},
            'errorDistribution': {},
        })
        r = run_macos.parse_oha(raw, '/static/1k.bin', True, 64)
        self.assertEqual(r['requests_per_s'], 1000.0)
        self.assertEqual(r['requests'], 10000)
        self.assertEqual(r['errors'], 0)
        self.assertAlmostEqual(r['p99'] if 'p99' in r else r['latency_ms']['p99'], 3.0)


class CompareTest(unittest.TestCase):
    def test_compare_lists_both_clients(self):
        go = {'environment': 'go-env', 'summary': [
            {'scenario': '1k-ka-c64', 'server': 'zhttpd', 'group': 'size', 'size': '1k',
             'rps': 100, 'p99_ms': 1.0, 'keepalive': True},
            {'scenario': '1k-ka-c64', 'server': 'nginx', 'group': 'size', 'size': '1k',
             'rps': 50, 'p99_ms': 2.0, 'keepalive': True},
        ]}
        oha = {'environment': 'oha-env', 'summary': [
            {'scenario': '1k-ka-c64', 'server': 'zhttpd', 'group': 'size', 'size': '1k',
             'rps': 80, 'p99_ms': 1.5, 'keepalive': True},
            {'scenario': '1k-ka-c64', 'server': 'nginx', 'group': 'size', 'size': '1k',
             'rps': 50, 'p99_ms': 2.0, 'keepalive': True},
        ]}
        with tempfile.TemporaryDirectory() as tmp:
            g, o = Path(tmp) / 'go', Path(tmp) / 'oha'
            g.mkdir(); o.mkdir()
            (g / 'results.json').write_text(json.dumps(go))
            (o / 'results.json').write_text(json.dumps(oha))
            table = report_macos.compare_clients(g, o)
        self.assertIn('go-env', table)
        self.assertIn('| 1k-ka-c64 | zhttpd | 100 | 80 | 0.80x |', table)
        self.assertIn('2.00x', table)  # go zhttpd/nginx
        self.assertIn('1.60x', table)  # oha zhttpd/nginx
