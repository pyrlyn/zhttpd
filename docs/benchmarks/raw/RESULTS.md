# zhttpd benchmark results

Raw data: `bench/results/20261202-162221/` (oha JSON per run, runs.csv, load.log, nginx.conf).

```
date: Wed Dec  2 16:22:21 UTC 2026
host: Linux lima-zjit-bench 7.0.0-28-generic #28-Ubuntu SMP PREEMPT_DYNAMIC Sun Jun 21 00:50:10 UTC 2026 aarch64 GNU/Linux
cpus: 2
memory_total_kib: 3990516
oha: oha 1.16.0
zhttpd: zhttpd version: zhttpd/0.1.0 built with Zig 0.17.1, event backend epoll, TLS OpenSSL, HTTP/2+HTTP/3 enabled 
zhttpd_binary: /home/listepo.guest/zhttpd-bench/repo/zig-out-linux/bin/zhttpd
nginx: nginx version: nginx/1.30.8 built by gcc 15.2.0 (Ubuntu 15.2.0-16ubuntu1)  built with OpenSSL 3.5.9 29 Sep 2026 TLS SNI support enabled configure arguments: --prefix=/home/listepo.guest/zhttpd-bench-tools/nginx-1.30.8-install --with-cc-opt='-O2 -I/home/listepo.guest/zhttpd-bench-tools/openssl-install/include' --with-ld-opt=-L/home/listepo.guest/zhttpd-bench-tools/openssl-install/lib --with-http_ssl_module --with-http_v2_module --with-http_v3_module --with-threads 
zhttpd_sha256: a196c4079fbe5a9304192b1531bc8b98ee06f1d33d58b2691864612fb83d442a
nginx_sha256: 77c30d6b840c2e4abf772baaa9ab8ce3328d84ccedddba1f5055676a1d83b2ce
oha_sha256: 99a790eb8c3e0feaca974bd6b32f0f8d4426a0c5b289f39e833e5b2c7529cd39
leader: dusty-tuned (5646c1d2a4f4656073430ce55ed39a5c9c2e6749)
duration=15s warmup=3s keepalive-off=12000 requests reps=3 servers=[zhttpd nginx]
workers=1 server_cpus=0 load_cpus=1 scenario_filter=all
http_version=1.1 streams_per_connection=16
```

RPS = median over repetitions of successful (2xx) requests per second; [min-max] across repetitions.
Latency = median of per-run percentiles (ms). `load` = median 1-min load average around the runs
(load average is contextual, not CPU utilization). Per-run `.err` sidecars record CPU usage.
`vs nginx` compares median RPS; use `check-target.py` to enforce throughput, p99 and errors.

## HTTP (plain)

### http-1k-ka-c64: 1 KiB static file, keep-alive, 64 connections

| server | RPS (median) | [min-max] | p50 ms | p90 ms | p99 ms | vs nginx | non-2xx/errors | load |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| zhttpd | 204,791 | 193,417-214,222 | 0.28 | 0.39 | 0.70 | 1.27x | 0/0 | 0.6 |
| nginx | 161,751 | 147,551-200,666 | 0.31 | 0.57 | 1.55 | 1.00x | 0/0 | 0.6 |

### http-1k-noka-c64: 1 KiB static file, new connection per request, 64 connections

| server | RPS (median) | [min-max] | p50 ms | p90 ms | p99 ms | vs nginx | non-2xx/errors | load |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| zhttpd | 47,994 | 47,827-55,377 | 1.27 | 1.49 | 1.97 | 1.05x | 0/0 | 0.4 |
| nginx | 45,765 | 44,970-46,511 | 1.31 | 1.62 | 2.13 | 1.00x | 0/0 | 0.4 |

### http-100k-ka-c64: 100 KiB static file, keep-alive, 64 connections

| server | RPS (median) | [min-max] | p50 ms | p90 ms | p99 ms | vs nginx | non-2xx/errors | load |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| zhttpd | 43,163 | 34,773-53,611 | 1.06 | 2.44 | 4.54 | 0.71x | 0/0 | 0.6 |
| nginx | 61,131 | 48,898-70,825 | 0.76 | 1.49 | 2.24 | 1.00x | 0/0 | 0.5 |

### http-100k-noka-c64: 100 KiB static file, new connection per request, 64 connections

| server | RPS (median) | [min-max] | p50 ms | p90 ms | p99 ms | vs nginx | non-2xx/errors | load |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| zhttpd | 28,888 | 19,015-30,975 | 2.14 | 2.60 | 3.25 | 0.94x | 0/0 | 0.4 |
| nginx | 30,614 | 28,342-32,751 | 1.95 | 2.48 | 3.35 | 1.00x | 0/0 | 0.3 |

### http-10m-ka-c64: 10 MiB static file, keep-alive, 64 connections

| server | RPS (median) | [min-max] | p50 ms | p90 ms | p99 ms | vs nginx | non-2xx/errors | load |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| zhttpd | 358 | 349-468 | 176.21 | 186.76 | 263.44 | 0.98x | 0/0 | 0.5 |
| nginx | 364 | 360-368 | 165.63 | 231.27 | 256.35 | 1.00x | 0/0 | 0.5 |

### http-10m-noka-c64: 10 MiB static file, new connection per request, 64 connections

| server | RPS (median) | [min-max] | p50 ms | p90 ms | p99 ms | vs nginx | non-2xx/errors | load |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| zhttpd | 402 | 285-446 | 161.93 | 191.76 | 198.12 | 1.11x | 0/0 | 0.3 |
| nginx | 360 | 305-403 | 184.14 | 208.86 | 209.92 | 1.00x | 0/0 | 0.4 |

## Summary (median RPS)

| scenario | zhttpd | nginx |
|---|---:|---:|
| http-1k-ka-c64 | 204,791 | 161,751 |
| http-1k-noka-c64 | 47,994 | 45,765 |
| http-100k-ka-c64 | 43,163 | 61,131 |
| http-100k-noka-c64 | 28,888 | 30,614 |
| http-10m-ka-c64 | 358 | 364 |
| http-10m-noka-c64 | 402 | 360 |

## Notes and competitor differences

## How to run

See `bench/PLAN.md`. The exact nginx.conf for a published run is stored in that
run’s result directory and at `bench/nginx.conf` (rendered from `bench/nginx.conf.in`).

## dusty-tuned (HttpArena HTTP/1.1 leader)

Source: HttpArena `frameworks/dusty-tuned` at commit
`5646c1d2a4f4656073430ce55ed39a5c9c2e6749`, upstream [dusty](https://github.com/lalinsky/dusty)
on the zio runtime, built `zig build --release=fast`. “tuned” means json.zig and
no request or keep-alive timeouts.

It is **not** an nginx-compatible server. The bench runs it with an equivalent
setup, not `nginx.conf`.

| Topic | zhttpd / nginx | dusty-tuned in this bench |
|---|---|---|
| Config | shared `bench/nginx.conf` | no config file; routes hard-coded |
| Bind | from `listen` (48080 / 48443) | `PORT` / `TLS_PORT` env (our patch) |
| Static files | `root bench/www` + `try_files` | `STATIC_DIR` mounted at `/static` (our patch); also advertises precompressed `.br`/`.gzip` variants |
| TLS certs | `ssl_certificate` / `ssl_certificate_key` | `TLS_CERT` / `TLS_KEY` (already in upstream) |
| TLS settings | `ssl_protocols TLSv1.3`, session cache + tickets from the same directives | dusty’s own TLS stack, ALPN `http/1.1` only; no nginx `ssl_session_cache` |
| HTTP/2 and HTTP/3 | default HTTP/1.1 suite: `http2 off`; dedicated suites enable HTTP/2 or QUIC on both servers | HTTP/1.1 only; excluded from the HTTP/2 and HTTP/3 suites |
| Processes | `worker_processes auto` (16 on this Mac), `reuseport` | one process, zio executors `.auto` |
| Timeouts | `keepalive_timeout 65` | none (the “tuned” variant) |
| Dynamic `/baseline11` | nginx `return 200 "3"` (zhttpd implements `return`) | dusty handler (same body) |

Build wrapper: `bench/competitors/build-dusty.sh`. The patch is
`bench/competitors/dusty-tuned.patch` and only adds the three environment
overrides; defaults stay 8080/8081 and `/data/static`.

### Known pitfalls

- macOS has ~16k ephemeral ports and a 30 s TIME_WAIT. A keep-alive-off run
  that is time-bounded will burn the pool and fail with
  `Can't assign requested address (os error 49)`. The harness therefore uses a
  fixed request count and waits for TIME_WAIT to drain.
- The first published `--quick` run (20261110-100440) still hit this on dusty
  HTTPS (and partly on HTTP noka) because dusty ran last, after earlier noka
  samples. Later runs wait harder between samples.
- dusty logged `error.SocketUnconnected` on some connections during that run.
- Run `20261110-100920` is invalid (leftover zhttpd held the ports). Ignore it.

## io_uring

Not used. nginx 1.30.6 has no io_uring support; zhttpd has no io_uring backend.
Linux comparisons use epoll + `reuseport`.

## Apache

Deferred (“Apache later”). No Apache binary or scenario is wired up.

