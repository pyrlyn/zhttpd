# zhttpd benchmark results

Raw data: `bench/results/20261202-214031/` (oha JSON per run, runs.csv, load.log, nginx.conf).

```
date: Wed Dec  2 21:40:31 UTC 2026
host: Linux lima-zhttpd-bench 7.0.0-28-generic #28-Ubuntu SMP PREEMPT_DYNAMIC Sun Jun 21 00:50:10 UTC 2026 aarch64 GNU/Linux
cpus: 8
memory_total_kib: 8103560
oha: oha 1.16.0
zhttpd: zhttpd version: zhttpd/0.1.0 built with Zig 0.17.1, event backend epoll, TLS OpenSSL, HTTP/2+HTTP/3 enabled 
zhttpd_binary: /home/listepo.guest/zhttpd-bench/repo/zig-out-linux/bin/zhttpd
nginx: nginx version: nginx/1.30.8 built by gcc 15.2.0 (Ubuntu 15.2.0-16ubuntu1)  built with OpenSSL 3.5.9 29 Sep 2026 TLS SNI support enabled configure arguments: --prefix=/home/listepo.guest/zhttpd-bench-tools-ktls/nginx-1.30.8-install --with-cc-opt='-O2 -I/home/listepo.guest/zhttpd-bench-tools-ktls/openssl-install/include' --with-ld-opt=-L/home/listepo.guest/zhttpd-bench-tools-ktls/openssl-install/lib --with-http_ssl_module --with-http_v2_module --with-http_v3_module --with-threads 
zhttpd_sha256: 31a49b1c6e9df4212bb517a552b65f7e5ddfc97afca2ca5c47bc88f725995e7b
nginx_sha256: 321e859b4294a4beb1846c846ec02100b1d0f1d0918bf7a1e7c893cf3e948981
oha_sha256: 99a790eb8c3e0feaca974bd6b32f0f8d4426a0c5b289f39e833e5b2c7529cd39
leader: dusty-tuned ()
duration=15s warmup=3s keepalive-off=12000 requests reps=3 servers=[zhttpd nginx]
workers=1 server_cpus=0 load_cpus=1-7 scenario_filter=all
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
| zhttpd | 331,925 | 286,847-338,453 | 0.18 | 0.22 | 0.29 | 1.68x | 0/0 | 2.0 |
| nginx | 197,259 | 197,200-200,228 | 0.32 | 0.35 | 0.42 | 1.00x | 0/0 | 1.5 |

### http-1k-noka-c64: 1 KiB static file, new connection per request, 64 connections

| server | RPS (median) | [min-max] | p50 ms | p90 ms | p99 ms | vs nginx | non-2xx/errors | load |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| zhttpd | 114,320 | 103,869-123,279 | 0.51 | 0.67 | 0.85 | 1.25x | 0/0 | 1.3 |
| nginx | 91,131 | 82,846-97,898 | 0.66 | 0.79 | 1.03 | 1.00x | 0/0 | 0.9 |

### http-100k-ka-c64: 100 KiB static file, keep-alive, 64 connections

| server | RPS (median) | [min-max] | p50 ms | p90 ms | p99 ms | vs nginx | non-2xx/errors | load |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| zhttpd | 145,720 | 123,221-145,778 | 0.42 | 0.50 | 0.69 | 1.27x | 0/0 | 1.9 |
| nginx | 114,849 | 87,829-116,146 | 0.39 | 0.46 | 0.67 | 1.00x | 0/0 | 1.5 |

### http-100k-noka-c64: 100 KiB static file, new connection per request, 64 connections

| server | RPS (median) | [min-max] | p50 ms | p90 ms | p99 ms | vs nginx | non-2xx/errors | load |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| zhttpd | 83,992 | 70,479-84,268 | 0.74 | 0.80 | 0.87 | 1.07x | 0/0 | 1.1 |
| nginx | 78,187 | 56,772-85,823 | 0.76 | 0.85 | 0.95 | 1.00x | 0/0 | 1.0 |

### http-1m-ka-c64: 1m, keep-alive, 64 connections

| server | RPS (median) | [min-max] | p50 ms | p90 ms | p99 ms | vs nginx | non-2xx/errors | load |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| zhttpd | 26,999 | 24,069-27,486 | 2.36 | 2.86 | 3.30 | 1.05x | 0/0 | 2.1 |
| nginx | 25,774 | 22,696-25,799 | 2.47 | 2.99 | 3.43 | 1.00x | 0/0 | 1.8 |

### http-1m-noka-c64: 1m, new connection per request, 64 connections

| server | RPS (median) | [min-max] | p50 ms | p90 ms | p99 ms | vs nginx | non-2xx/errors | load |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| zhttpd | 28,006 | 23,785-28,554 | 2.02 | 3.03 | 3.25 | 1.03x | 0/0 | 1.6 |
| nginx | 27,140 | 25,222-29,885 | 2.13 | 3.01 | 3.12 | 1.00x | 0/0 | 1.4 |

### http-10m-ka-c64: 10 MiB static file, keep-alive, 64 connections

| server | RPS (median) | [min-max] | p50 ms | p90 ms | p99 ms | vs nginx | non-2xx/errors | load |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| zhttpd | 3,282 | 3,236-3,296 | 19.00 | 21.86 | 23.32 | 0.94x | 0/0 | 1.9 |
| nginx | 3,475 | 2,977-3,503 | 19.71 | 26.11 | 30.73 | 1.00x | 0/0 | 1.9 |

### http-10m-noka-c64: 10 MiB static file, new connection per request, 64 connections

| server | RPS (median) | [min-max] | p50 ms | p90 ms | p99 ms | vs nginx | non-2xx/errors | load |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| zhttpd | 4,508 | 4,223-4,921 | 12.82 | 16.02 | 21.76 | 1.01x | 0/0 | 1.2 |
| nginx | 4,471 | 4,289-4,885 | 13.77 | 15.40 | 18.14 | 1.00x | 0/0 | 1.0 |

## Summary (median RPS)

| scenario | zhttpd | nginx |
|---|---:|---:|
| http-1k-ka-c64 | 331,925 | 197,259 |
| http-1k-noka-c64 | 114,320 | 91,131 |
| http-100k-ka-c64 | 145,720 | 114,849 |
| http-100k-noka-c64 | 83,992 | 78,187 |
| http-1m-ka-c64 | 26,999 | 25,774 |
| http-1m-noka-c64 | 28,006 | 27,140 |
| http-10m-ka-c64 | 3,282 | 3,475 |
| http-10m-noka-c64 | 4,508 | 4,471 |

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

