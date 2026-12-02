#!/usr/bin/env python3
"""Regenerate the zhttpd vs nginx charts with the pyrlyn-charts library.

    python3 docs/benchmarks/charts/zhttpd_charts.py [--no-png]

Reads  docs/benchmarks/results.json  (the `summary` list: one median row per size / keep-alive / server)
and writes docs/benchmarks/zhttpd-vs-nginx-{1k,100k,1m,10m}.svg and .png. The look comes from the
shared pyrlyn-charts library (https://github.com/pyrlyn/benchcharts, Python standard library only);
install it with `python3 -m pip install -r docs/benchmarks/charts/requirements.txt`. PNG export needs
Chrome/Chromium, rsvg-convert, resvg or cairosvg; without one only the SVG is written.
"""
import json
import os
import sys

try:
    from pyrlyn_charts import BASE, OURS, Bar, Chart, Group, Header, Panel, fmt_value, save_png, time_unit
except ImportError:  # pragma: no cover
    sys.exit("pyrlyn-charts is not installed: python3 -m pip install -r docs/benchmarks/charts/requirements.txt")

HERE = os.path.dirname(os.path.abspath(__file__))
BENCH = os.environ.get("BENCH_DIR") or os.path.dirname(HERE)  # docs/benchmarks
SIZES = {"1k": "1 KiB", "100k": "100 KiB", "1m": "1 MiB", "10m": "10 MiB"}
NGINX = os.environ.get("NGINX_VERSION", "1.30.8")


def pick(summary, size, ka, server):
    return next((s for s in summary if s["size"] == size and s["keepalive"] == ka and s["server"] == server), None)


def build(summary, size, label):
    z = lambda ka: pick(summary, size, ka, "zhttpd")
    n = lambda ka: pick(summary, size, ka, "nginx")
    nginx_name = f"nginx {NGINX}"
    reps = (z(True) or z(False))["reps"]

    def pair(key, ka, scale=1.0, rng=False):
        out = []
        for role, row, name in ((OURS, z(ka), "zhttpd"), (BASE, n(ka), nginx_name)):
            if row is None or row.get(key) is None:
                out.append(Bar(None, role, name=name))
                continue
            lo = row.get(key + "_min") if rng else None
            hi = row.get(key + "_max") if rng else None
            out.append(Bar(row[key] * scale, role, name=name,
                           lo=None if lo is None else lo * scale, hi=None if hi is None else hi * scale))
        return out

    def series(key, ka, scale=1.0):  # two bars, names come from the legend
        return [Bar(b.value, b.role) for b in pair(key, ka, scale)]

    chart = Chart(
        f"zhttpd vs nginx {NGINX}: {label} static file",
        f"HTTP/1.1, 64 connections, one shared nginx.conf. Lima VM, 8 vCPU / 8 GiB. Median of {reps} runs.",
        kicker="zhttpd \u00b7 benchmarks",
        legend=[("zhttpd", OURS), (nginx_name, BASE)],
        footnote=[f"Badge: zhttpd relative to {nginx_name} (\u00d7). Thin line under a bar: min to max of the "
                  f"{reps} repetitions."],
        aria=f"zhttpd vs nginx {NGINX}, {label} static file: throughput, latency, new connections per second, memory")

    chart.add(Panel("Throughput", "Keep-alive \u00b7 higher is better",
                    [Group(None, pair("rps", True, rng=True))],
                    unit="requests per second", bar_h=22, fmt=lambda v: fmt_value(v, 0)))

    lat = [(p, z(True), n(True)) for p in ("p50", "p95", "p99")]
    unit, k = time_unit([r[f"{p}_ms"] for p, zr, nr in lat for r in (zr, nr) if r])
    chart.add(Panel("Latency", "Keep-alive \u00b7 lower is better",
                    [Group(p, series(f"{p}_ms", True, k)) for p, _, _ in lat],
                    unit="milliseconds" if unit == "ms" else "microseconds", bar_h=13))

    chart.add(Panel("New connections per second", "Keep-alive off, 1 request per connection \u00b7 higher is better",
                    [Group(None, pair("rps", False, rng=True))],
                    unit="connections per second", bar_h=22, fmt=lambda v: fmt_value(v, 0)))

    mem = []
    for ka, head in ((True, "keep-alive"), (False, "keep-alive off")):
        mem += [Header(head), Group("peak", series("peak_rss_mib", ka)), Group("mean", series("mean_rss_mib", ka))]
    chart.add(Panel("Server memory (RSS)", "Whole process tree under load \u00b7 lower is better", mem,
                    unit="MiB", bar_h=12, group_gap=7, fmt=lambda v: fmt_value(v, 1)))
    return chart


def main(argv):
    summary = json.load(open(os.path.join(BENCH, "results.json")))["summary"]
    for size, label in SIZES.items():
        chart = build(summary, size, label)
        svg = os.path.join(BENCH, f"zhttpd-vs-nginx-{size}.svg")
        chart.save(svg)
        if "--no-png" not in argv:
            save_png(svg, os.path.join(BENCH, f"zhttpd-vs-nginx-{size}.png"))
        print("wrote", os.path.relpath(svg))


if __name__ == "__main__":
    main(sys.argv[1:])
