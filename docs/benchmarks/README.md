# zhttpd vs nginx benchmark (HTTP/1.1, 1 KiB / 100 KiB / 1 MiB / 10 MiB)

Run on 2026-12-02 in the Lima VM `zhttpd-bench` (8 vCPU, 8 GiB, Ubuntu 26.04, Linux 7.0).
Summary, charts and conclusions: [README "Benchmarks"](../../README.md#benchmarks).

## Files

| file | content |
|---|---|
| `nginx.conf` | the rendered config; **the same file** was loaded by zhttpd (`-c`) and nginx (`-c`) |
| `zhttpd-vs-nginx-{1k,100k,1m,10m}.{png,svg}` | charts per size class, drawn by `charts/zhttpd_charts.py` (see below) |
| `charts/` | `zhttpd_charts.py` (reads `results.json`, draws with the shared [pyrlyn-charts](https://github.com/pyrlyn/benchcharts) library) and its `requirements.txt` |
| `results.md` | full table: RPS, p50/p95/p99, connections/s, peak/avg RSS, CPU, per-CPU efficiency |
| `results.csv`, `results.json` | per-scenario medians (`summary`) and every run (`runs`) |
| `env.txt` | binaries, versions, sha256, harness parameters (written by `bench/run.sh`) |
| `vm.txt` | guest kernel, OS, CPU, memory, sysctls and the Lima instance config |
| `raw/` | the `bench/run.sh` result directory: oha JSON per run, `.err` sidecars with server CPU and RSS/PSS samples, `runs.csv`, `load.log`, server stdout, `zhttpd -t` output |

`env.txt` prints the harness default `keepalive-off=12000` and the `leaders.toml` entry; the
keep-alive-off request counts actually used are the 6th field of
[`bench/zhttpd-vs-nginx.scenarios`](../../bench/zhttpd-vs-nginx.scenarios) (20000 / 10000 /
4000 / 1000), and only zhttpd and nginx were run.

## Method

- Harness: `bench/run.sh` with `SCENARIOS_FILE=bench/zhttpd-vs-nginx.scenarios`,
  `SERVERS="zhttpd nginx"`, `WORKERS=1`, `SERVER_CPUS=0`, `LOAD_CPUS=1-7`, `DURATION=15`,
  `WARMUP=3`, `REPS=3` (ABBA order). `bench/measure.py` samples the server process tree
  every 50 ms (RSS and PSS from `/proc/<pid>/smaps_rollup`; peak and mean).
- Keep-alive scenarios give requests/s and latency; keep-alive-off scenarios (one request
  per new connection) give connections/s.
- Values are medians over the 3 repetitions; peak RSS is the maximum over them.
- oha has seven CPUs and the server one, so the server's CPU is the limit in every
  keep-alive run (0.96-1.00 cores used). `requests per server CPU-second` divides
  requests/s by the server's CPU use.
- From 100 KiB up both servers spend their CPU in the kernel (`sendfile`, TCP and the
  loopback device), which is the same code for both; the 10 MiB results differ by less
  than the spread between repetitions.

## Reproduce (inside a Linux aarch64 VM, 8 vCPU / 8 GiB)

```bash
python3 bench/zhttpd_vs_nginx.py setup   # apt build deps, Zig 0.17.1, OpenSSL 3.5.9 (enable-ktls), nghttp2,
                                         # zhttpd ReleaseFast, nginx 1.30.8 from nginx.org, oha 1.16.0
LOAD_CPUS=1-7 python3 bench/zhttpd_vs_nginx.py run   # bench/run.sh, then writes docs/benchmarks/
python3 bench/zhttpd_vs_nginx.py report bench/results/<stamp>   # re-render only
```

Tools are installed under `~/zhttpd-bench-tools` in the guest (`TOOLS=<dir>` overrides it;
this run used `~/zhttpd-bench-tools-ktls`). Without `LOAD_CPUS` oha is pinned to CPU 1 alone. `run.sh` also refreshes
`bench/RESULTS.md`; that file was left unchanged in this commit.

## Regenerate the charts

```bash
python3 -m pip install -r docs/benchmarks/charts/requirements.txt   # pyrlyn-charts, standard library only
python3 docs/benchmarks/charts/zhttpd_charts.py   # results.json -> zhttpd-vs-nginx-{1k,100k,1m,10m}.{svg,png}
```

CI regenerates the SVGs and fails if they differ from the committed ones. The SVGs are always written; the PNGs need Chrome or Chromium,
`rsvg-convert`, `resvg` or `cairosvg` and are skipped with a warning if none is installed (`report`
above calls the same script). Accent blue is zhttpd, gray is nginx; the colours read on both the GitHub
light and dark themes.
