# zhttpd vs nginx, native macOS run (HTTP/1.1 over loopback)

Run on 2026-12-03 directly on an Apple M3 Max laptop (16 CPUs: 12 performance + 4
efficiency, 64 GiB, macOS 27.0.1, on battery power), no VM. zhttpd at commit `637fda3`
(ReleaseFast, `mise run build`) and nginx 1.30.6 (`mise run deps:nginx`, the pinned
source in `deps/`, same OpenSSL 3.5.9 static build). The Linux VM run with nginx 1.30.8 is
[one level up](../README.md); the numbers of the two runs are not comparable with each other.

![1 KiB](zhttpd-vs-nginx-macos-1k.svg)
![100 KiB](zhttpd-vs-nginx-macos-100k.svg)
![1 MiB](zhttpd-vs-nginx-macos-1m.svg)
![10 MiB](zhttpd-vs-nginx-macos-10m.svg)
![Concurrency sweep, dynamic response, startup, memory, binary size](zhttpd-vs-nginx-macos-overview.svg)

## Results

Medians of 5 repetitions; the range is min-max over the repetitions. 64 connections unless
noted. Ratio is zhttpd / nginx (above 1 is better for requests/s, below 1 for latency and memory).

| scenario | zhttpd req/s (range) | nginx req/s (range) | ratio | p99 ms zhttpd / nginx | peak RSS MiB zhttpd / nginx |
|---|---:|---:|---:|---:|---:|
| 1 KiB, keep-alive | 102,158 (96,080-103,075) | 75,356 (73,875-78,303) | **1.36x** | 1.00 / 1.35 | 13.2 / 44.9 |
| 100 KiB, keep-alive | 38,226 (35,324-42,501) | 36,498 (35,672-41,800) | 1.05x | 2.67 / 2.62 | 13.3 / 44.9 |
| 1 MiB, keep-alive | 7,261 (5,845-7,561) | 6,015 (5,706-6,247) | 1.21x | 13.4 / 15.5 | 16.1 / 45.5 |
| 10 MiB, keep-alive | 518 (465-545) | 542 (512-625) | 0.96x | 622 / 600 | 16.6 / 45.6 |
| 1 KiB, new connection per request | 15,211 (14,916-15,266) | 15,103 (14,996-15,180) | 1.01x | 4.89 / 4.99 | 16.6 / 45.7 |
| 100 KiB, new connection per request | 11,267 (11,031-11,301) | 11,277 (11,186-11,305) | 1.00x | 7.85 / 7.85 | 16.6 / 45.7 |
| 1 MiB, new connection per request | 3,817 (3,800-3,831) | 3,839 (3,813-3,850) | 0.99x | 22.0 / 21.8 | 16.9 / 45.8 |
| 10 MiB, new connection per request | 602 (596-606) | 602 (599-606) | 1.00x | 122 / 121 | 17.6 / 46.2 |
| tiny dynamic response (`return 200 "3"`) | 102,165 | 102,320 | 1.00x | 0.94 / 0.91 | 17.2 / 46.2 |
| 1 KiB, keep-alive, 1 connection | 21,948 | 20,733 | 1.06x | 0.059 / 0.062 | 17.2 / 46.2 |
| 1 KiB, keep-alive, 16 connections | 93,334 | 76,392 | 1.22x | 0.27 / 0.32 | 17.2 / 46.2 |
| 1 KiB, keep-alive, 256 connections | 100,888 | 75,966 | 1.33x | 4.57 / 5.36 | 17.3 / 46.3 |

| process | zhttpd | nginx | ratio |
|---|---:|---:|---:|
| startup, spawn to first 200 (median of 10) | 5.9 ms | 7.3 ms | 0.80x |
| idle RSS, master + 4 workers | 11.3 MiB | 42.6 MiB | 0.27x |
| binary size (static OpenSSL in both) | 6.36 MiB | 6.68 MiB | 0.95x |

Full table with p50/p95, server CPU cores, requests per server CPU-second and error counts:
[`results.md`](results.md). Failed requests: 15 (zhttpd) and 8 (nginx) of about 0.76 million in the
1 KiB keep-alive-off runs, 0 and 3 of about 0.56 million at 100 KiB, none anywhere else.

**Reading the numbers.** Client and servers share one machine and the loopback interface,
and on macOS the loopback TCP path in the kernel is the ceiling: the load generator spends
most of its time in the kernel and both servers stay under 2 of their 4 worker cores.
zhttpd is ahead where per-request work in user space matters (small files with keep-alive,
1.22-1.36x across 16-256 connections) and needs 3-4x less memory. Where the kernel does
the work (new connection per request, the 10 MiB file, the tiny dynamic answer) both
servers are within their spread of each other.

## oha cross-check

After `mise use -g aqua:hatoo/oha`, the six headline scenarios were re-run with
**oha 1.17.0** on AC power (the published run above was on battery, so the Go
generator was also re-run on AC). oha was slower than the Go generator on both
servers (about 0.73–0.89x requests/s); the Go generator stays primary. zhttpd /
nginx on 1 KiB keep-alive was 1.14x with oha versus 1.39x with Go on the same
AC run (published battery: 1.36x). The other scenarios stay near 1x.

The oha binary mise installed is x86_64 and runs under Rosetta. Keep-alive-off
with oha cannot use a 10 s window on macOS (TIME_WAIT). Full table, caveats and
raw data: [oha-cross-check.md](oha-cross-check.md). Wrapper:
`python3 bench/macos/run_macos.py run --client oha`.

## What is measured (mapping from the rtok benchmark metrics)

The rtok compare scripts measure tool output (tokens, JSON, outlines, repo maps, graph
queries). zhttpd serves HTTP, so the same questions are asked of HTTP:

| rtok metric | here |
|---|---|
| output size / tokens per task | requests/s and MiB/s per payload class (1 KiB, 100 KiB, 1 MiB, 10 MiB static files) |
| JSON / structured answer | tiny dynamic response from the shared config (`location = /baseline11 { return 200 "3"; }`); zhttpd has no JSON API of its own |
| per-query latency | p50 / p95 / p99 (and p90, p99.9, mean, max in `raw/`) of every request in the window |
| scaling with input size | concurrency sweep 1 / 16 / 64 / 256 connections and the four payload classes |
| cost (time, memory) | server CPU cores, requests per server CPU-second, peak and mean RSS of master + workers, idle RSS, startup time, binary size |

## Method

- **Same machine, same config.** Both servers load the same rendered
  [`nginx.conf`](nginx.conf) (from `bench/macos/nginx.conf.in`): 4 worker processes,
  `127.0.0.1:48080`, the same document root with the same deterministic payloads,
  `sendfile`, `open_file_cache`, `access_log off` and `error_log /dev/null crit` for both.
  zhttpd accepts every directive and ignores two (`accept_mutex`, `tcp_nopush`;
  [`raw/zhttpd-t.txt`](raw/zhttpd-t.txt)).
- **No `reuseport`.** On macOS `SO_REUSEPORT` does not balance connections between
  sockets, so nginx with `reuseport` served everything from one worker (checked: 4 workers,
  one busy). With one shared listening socket all workers of both servers accept.
- **Load generator.** [`bench/macos/loadgen`](../../../bench/macos/loadgen/main.go): closed loop,
  Go standard library only, built from `mise.toml`'s Go. Each connection sends one GET,
  reads the full response and sends the next. oha and wrk are not installed on the host,
  and ApacheBench (`/usr/sbin/ab`) is single-threaded and would cap both servers at the
  same rate. `GOMAXPROCS=4` gave the highest requests/s for both servers (8 and 12 were
  lower, since the client is bound by kernel time).
- **Warm-up and window.** Each scenario warms up for 3 s on the same connections, then
  measures a 10 s window; only requests completed inside the window count.
- **Repetitions.** 5 repetitions in ABBA order (zhttpd first in odd ones, nginx first in
  even ones). Each repetition starts each server once and runs all 12 scenarios on it.
- **Keep-alive off.** One TCP connection per request (`Connection: close`); latency
  includes `connect()`. The client closes with `SO_LINGER 0`, so the run does not fill the
  macOS ephemeral port range with `TIME_WAIT` sockets.
- **CPU and memory.** `ps` samples master + workers every 100 ms during the window: RSS
  (peak is the maximum over all repetitions, mean is the median of the per-run means) and
  CPU time (server CPU cores = CPU seconds / window). RSS counts shared pages in every
  process, for both servers alike.
- **Startup.** Spawn to the first `200` on `GET /static/1k.bin`, polled every 1 ms,
  10 times per server in alternating order; idle RSS is read right after.
- No CPU pinning (macOS has none) and no other benchmark ran at the same time.

## Files

| file | content |
|---|---|
| `nginx.conf` | the rendered config loaded by both servers |
| `zhttpd-vs-nginx-macos-{1k,100k,1m,10m}.svg` | one chart per payload class (same layout as the Linux run) |
| `zhttpd-vs-nginx-macos-overview.svg` | concurrency sweep, dynamic response, CPU efficiency, startup, idle memory, binary size |
| `results.md` | full table |
| `results.csv`, `results.json` | per-scenario medians (`summary`), process metrics (`startup`), every run (`runs`, `startup_runs`) |
| `env.json` | machine, OS, power source, versions, `nginx -V`, binary sizes, harness parameters |
| `raw/` | one JSON per run and server, `startup.json`, `env.json`, `zhttpd-t.txt` |

## Reproduce (macOS, no VM, nothing installed on the host)

```bash
mise run build           # zig-out/bin/zhttpd
mise run deps:nginx      # tools/nginx/sbin/nginx from the pinned source in deps/
python3 bench/macos/run_macos.py run          # about 30 min; writes docs/benchmarks/macos/
python3 bench/macos/run_macos.py run --quick  # smoke: 1 repetition, 3 s windows
python3 bench/macos/run_macos.py run --client oha   # needs `mise use -g aqua:hatoo/oha`
python3 bench/macos/run_macos.py report bench/results/macos-<stamp>   # re-render only
python3 bench/macos/run_macos.py compare docs/benchmarks/macos/loadgen-ac docs/benchmarks/macos/oha
```

`WORKERS`, `LOADGEN_PROCS`, `DURATION`, `WARMUP`, `REPS`, `STARTUP_REPS` and `PORT` override
the defaults. Charts need pyrlyn-charts (`python3 -m pip install -r
docs/benchmarks/charts/requirements.txt`, standard library only); `python3
bench/macos/report_macos.py` redraws the SVGs from the committed `results.json`, and
`python3 -m unittest discover -s bench/macos -p 'test_*.py'` tests the summary and chart code.
Charts are SVG only.
