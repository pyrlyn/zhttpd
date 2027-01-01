> [!WARNING]
> **In development.** This project has no stable release yet.

<h1><picture><source media="(prefers-color-scheme: dark)" srcset="assets/logo-dark.svg"><img src="assets/logo.svg" width="32" height="32" align="absmiddle" alt=""></picture> zhttpd</h1>

A Zig HTTP/1.0, HTTP/1.1, HTTP/2 and HTTP/3 server with native TOML settings and nginx, Apache, OpenLiteSpeed and Caddy adapters.
TLS uses OpenSSL 3.5+. HTTP/2 uses nghttp2; QUIC v1 and HTTP/3/QPACK come from the
in-tree Zig package [`modules/quic`](modules/quic/README.md) (zquic), whose TLS 1.3
handshake runs through OpenSSL's QUIC TLS callbacks.
Event backends: kqueue (macOS) and epoll (Linux).
The HTTP/1.1-only build also supports the optional AWS-LC TLS backend.

## Benchmarks

zhttpd vs **nginx 1.30.8** (latest stable on nginx.org), HTTP/1.1 plain, static files of
1 KiB, 100 KiB, 1 MiB and 10 MiB, 64 connections. **Both servers loaded the identical
[`docs/benchmarks/nginx.conf`](docs/benchmarks/nginx.conf)** (zhttpd through its nginx
compatibility, `zhttpd -c nginx.conf`; nginx with the same file unchanged). zhttpd accepts
every directive in it and ignores two (`accept_mutex`, `tcp_nopush`;
[`zhttpd -t` output](docs/benchmarks/raw/zhttpd-t.txt)).

![1 KiB](docs/benchmarks/zhttpd-vs-nginx-1k.svg)
![100 KiB](docs/benchmarks/zhttpd-vs-nginx-100k.svg)
![1 MiB](docs/benchmarks/zhttpd-vs-nginx-1m.svg)
![10 MiB](docs/benchmarks/zhttpd-vs-nginx-10m.svg)

| size | server | requests/s (keep-alive) | p50 / p95 / p99 ms | new connections/s | peak / avg RSS MiB |
|---|---|---:|---:|---:|---:|
| 1 KiB | zhttpd | **331,925** | **0.18 / 0.25 / 0.29** | **114,320** | **8.3 / 5.0** |
| 1 KiB | nginx | 197,259 | 0.32 / 0.37 / 0.42 | 91,131 | 21.2 / 18.6 |
| 100 KiB | zhttpd | **145,720** | 0.42 / 0.59 / 0.69 | **83,992** | **8.3 / 5.1** |
| 100 KiB | nginx | 114,849 | **0.39 / 0.52 / 0.67** | 78,187 | 21.2 / 18.6 |
| 1 MiB | zhttpd | **26,999** | **2.36 / 3.01 / 3.30** | **28,006** | **8.3 / 5.1** |
| 1 MiB | nginx | 25,774 | 2.47 / 3.14 / 3.43 | 27,140 | 21.2 / 18.6 |
| 10 MiB | zhttpd | 3,282 | **19.0 / 22.3 / 23.3** | **4,508** | **9.5 / 6.3** |
| 10 MiB | nginx | **3,475** | 19.7 / 28.3 / 30.7 | 4,471 | 21.2 / 20.7 |

Medians of 3 repetitions (ABBA order). RSS is the whole server process tree (2 processes
for each server: master + 1 worker) sampled every 50 ms; peak is the maximum over all
repetitions. "New connections/s" is the keep-alive-off run (one request per connection).
Full table (PSS, CPU, per-CPU efficiency): [docs/benchmarks/results.md](docs/benchmarks/results.md).

**Conclusions**

- **1 KiB:** zhttpd is faster: 1.68x requests/s (331.9k vs 197.3k), p99 0.29 vs 0.42 ms,
  1.25x new connections/s (114.3k vs 91.1k).
- **100 KiB:** zhttpd is faster: 1.27x requests/s (145.7k vs 114.8k) at the same p99
  (0.69 vs 0.67 ms), 1.07x new connections/s (84.0k vs 78.2k).
- **1 MiB:** zhttpd is slightly ahead: 1.05x requests/s (27.0k vs 25.8k, about 26 GiB/s),
  1.03x new connections/s (28.0k vs 27.1k).
- **10 MiB:** a tie within noise: 0.94x requests/s (3,282 vs 3,475, about 32 GiB/s; nginx
  repetitions span 2,977 to 3,503), p99 23.3 vs 30.7 ms, 1.01x new connections/s.
- **Memory:** zhttpd uses 2.2–2.6x less peak RSS and 3.3–3.7x less average RSS in every
  size class (5–6 MiB vs 19–21 MiB).
- **Caveat:** from 100 KiB up both servers spend nearly all of their CPU inside the kernel
  (`sendfile`, TCP, the loopback device), which is the same code for both, so the gap
  narrows as files grow. The server's single CPU is the limit in every keep-alive run
  (0.96–1.00 cores); oha runs on the other seven CPUs
  ([raw runs](docs/benchmarks/raw/)).

**Test environment**

```text
VM        Lima "zhttpd-bench", vz, aarch64, 8 vCPU, 8 GiB RAM, 20 GiB disk, no swap
Host      Apple M3 Max (macOS); guest CPU reported as Apple, 8 cores
OS        Ubuntu 26.04 LTS, Linux 7.0.0-28-generic (aarch64)
zhttpd    Zig 0.17.1, -Doptimize=ReleaseFast -Dtls=true -Dhttp=true,
          OpenSSL 3.5.9 (repository patches, enable-ktls) + nghttp2 1.71.0, epoll
nginx     1.30.8 from nginx.org source, gcc 15.2.0 -O2, OpenSSL 3.5.9 (same build),
          --with-http_ssl_module --with-http_v2_module --with-http_v3_module --with-threads
Config    docs/benchmarks/nginx.conf for both: worker_processes 1, epoll, reuseport,
          sendfile, tcp_nodelay, open_file_cache, access_log off
CPUs      server pinned to CPU 0 (taskset), oha pinned to CPUs 1-7
Load      oha 1.16.0, -c 64, keep-alive: 3 s warm-up + 15 s; keep-alive off:
          --disable-keepalive, 20000 / 10000 / 4000 / 1000 requests
          (1 KiB / 100 KiB / 1 MiB / 10 MiB)
```

Details: [docs/benchmarks/vm.txt](docs/benchmarks/vm.txt), [env.txt](docs/benchmarks/env.txt).
Reproduce inside an 8 vCPU / 8 GiB Linux VM:
`python3 bench/zhttpd_vs_nginx.py setup && LOAD_CPUS=1-7 python3 bench/zhttpd_vs_nginx.py run`
(see [docs/benchmarks/README.md](docs/benchmarks/README.md)).

Earlier harness runs and methodology: [bench/PLAN.md](bench/PLAN.md),
[bench/RESULTS.md](bench/RESULTS.md), [bench/lima/README.md](bench/lima/README.md),
[TLS](bench/TLS-OPTIMIZATION.md), [HTTP/2 and HTTP/3](bench/H2-H3-OPTIMIZATION.md),
[memory](bench/MEMORY-OPTIMIZATION.md), [80% memory target](bench/MEMORY-80-ASSESSMENT.md),
[HTTP/3 large responses](bench/H3-LARGE-OPTIMIZATION.md),
[bounded buffering](bench/H3-THROUGHPUT-OPTIMIZATION.md),
[multiplexed memory](bench/MUX-MEMORY-OPTIMIZATION.md).

### Native macOS run

A second run directly on an Apple M3 Max (macOS 27.0.1, no VM), 4 workers for each server,
one shared config, logs off, nginx 1.30.6, medians of 5 repetitions after a warm-up. Client
and servers share the loopback interface, which caps both: requests/s zhttpd / nginx are
**1.36x** for 1 KiB keep-alive (102,158 vs 75,356), 1.05x at 100 KiB, 1.21x at 1 MiB,
0.96x at 10 MiB, 0.99-1.01x with a new connection per request, 1.00x for a tiny dynamic
response; p99 at 1 KiB 1.00 vs 1.35 ms; peak RSS 13-18 MiB vs 45-46 MiB; startup 5.9 vs
7.3 ms. Charts, method and the mapping of metrics: [docs/benchmarks/macos](docs/benchmarks/macos/README.md).
An oha 1.17.0 cross-check on AC power (same method; the oha binary is x86_64 under
Rosetta) was slower than the Go generator on both servers, so the Go figures stay
primary. Details: [docs/benchmarks/macos/oha-cross-check.md](docs/benchmarks/macos/oha-cross-check.md).

![macOS overview](docs/benchmarks/macos/zhttpd-vs-nginx-macos-overview.svg)

## Build

All tool versions and dependency preparation are managed by **mise**. C libraries
are built from checksum-verified sources by mise tasks; Python E2E dependencies
are hash-locked. A platform SDK/system headers and basic shell utilities are
required on macOS/Linux.

```bash
mise trust
mise install
mise run build                # ReleaseFast + OpenSSL + HTTP/2 + HTTP/3
mise exec -- zig-out/bin/zhttpd -c config.toml
```

`mise run build:minimal` builds HTTP/1.x without TLS libraries. `mise run deps`
prepares all dependencies. Reference nginx is optional: `mise run deps:nginx`.
Further test and bench entry points (`test`, `test:e2e`, `test:protocols`,
`test:quic`, `test:lb`, `test:error-pages`, `smoke`, `bench`, `deps:aws-lc`)
are listed in [Tests](docs/testing.md) and [Development](docs/development.md).

## Quick start

Run from the repository root with Zig 0.17.1 installed:

```bash
zig build -Doptimize=ReleaseFast
mkdir -p .run/local/html .run/local/logs
printf '<h1>Hello from zhttpd</h1>\n' > .run/local/html/index.html
zig-out/bin/zhttpd -t -p "$PWD/.run/local/" -c "$PWD/docs/examples/nginx.conf"
zig-out/bin/zhttpd -p "$PWD/.run/local/" -c "$PWD/docs/examples/nginx.conf"
```

Open [localhost:8080](http://localhost:8080/). Request `/missing` to see the
branded 404 page or `/health` for a plain-text health check. The process stays
in the foreground; press Ctrl+C to stop it. This build uses plain HTTP.

## Configuration compatibility

zhttpd builds one HTTP model from several input formats. The adapters do not
run nginx, Apache, OpenLiteSpeed or Caddy, and they do not load those servers'
plugins. Coverage is not complete for every upstream directive. Details:
[adapter compatibility](docs/compatibility.md).

| Format | How to select it | Scope and limits |
| --- | --- | --- |
| Native TOML | `config.toml` with `[server] compatibility = "self"` | First-class settings for modules, servers, routes, TLS, ACME, logging and the load balancer. `[http]` tables are allowed only in this mode. See [native configuration](docs/configuration.md). |
| nginx | `compatibility = "nginx"` and `server.config`, or a direct `-c file.conf` | nginx-style blocks, includes, variables, static files, proxy, rewrite, TLS, HTTP/2 and QUIC listeners, and FastCGI. Unknown or ignored directives warn by default; `--strict` turns them into errors. `auth_request` and `ssl_verify_client` are errors, because the server would be open without them. Dynamic modules, `stream`/`mail` and several features are not implemented. |
| Apache | `compatibility = "apache"` with a TOML wrapper, or `--compatibility apache -c FILE` | ServerRoot, Listen, VirtualHost, limited Directory/Location, SSL, Include, one HTTP `ProxyPass`, Alias, and common log formats. Unsupported directives are rejected. `.htaccess`, RewriteRule and arbitrary Apache modules are not executed. |
| OpenLiteSpeed | `compatibility = "litespeed"` | Native `httpd_config.conf` plus vhost files: listeners, maps, docRoot, static contexts and vhssl. `$SERVER_ROOT` and `$VH_ROOT` work. Enterprise configs in Apache syntax need the Apache mode. Built-in log rotation is not emulated. |
| Caddy | `compatibility = "caddy"` | Caddyfile site blocks, root, file_server, respond, redir, one `reverse_proxy`, literal headers, handle and import. TLS needs an explicit cert/key or ACME in the TOML wrapper. Caddy JSON, the Caddy API, placeholders, arbitrary matchers/plugins and Caddy's own automatic HTTPS are not supported. |

## Configuration

The default configuration is `config.toml`, with mandatory
`[server] compatibility = "self" | "nginx" | "apache" | "litespeed" | "caddy"`.
Legacy `-c nginx.conf` remains supported. Details:

- [Native TOML configuration](docs/configuration.md)
- [HTTP/2 and HTTP/3](docs/http2-http3.md)
- [Tests](docs/testing.md)
- [nginx configuration](docs/nginx-configuration.md)
- [HTTP application API](docs/http-application.md)
- [Load-aware balancing](docs/load-balancing.md) and [Raft cluster](docs/raft.md)

## Documentation

The documentation is an Obsidian vault; its map of content is [docs/Home.md](docs/Home.md).

| Guide | Contents |
| --- | --- |
| [Getting started](docs/getting-started.md) | Builds, CLI, reload and shutdown |
| [Raft cluster](docs/raft.md) | Durable consensus, configuration sync, membership and replicated metrics |
| [Load-aware balancing](docs/load-balancing.md) | Shared metrics, thresholds, 307 redirects and loop prevention |
| [Native configuration](docs/configuration.md) | TOML, modules, routing, logging and ACME |
| [nginx configuration](docs/nginx-configuration.md) | Legacy paths, static files, proxying and TLS |
| [Adapter compatibility](docs/compatibility.md) | nginx, Apache, OpenLiteSpeed and Caddy coverage |
| [HTTP error pages](docs/error-pages.md) | Branded defaults and custom responses |
| [Deployment](docs/deployment.md) | Docker and image publishing |
| [Development](docs/development.md) | Source map, unit and wire tests |
| [WebSocket SDK](docs/websocket-sdk.md) | Zig, C and C++ applications |
| [HTTP/2 and HTTP/3](docs/http2-http3.md) | Listeners, ALPN, QUIC and Alt-Svc |
| [Tests](docs/testing.md) | Unit, wire and Python e2e tests |

## License

Apache License 2.0 — see [LICENSE](LICENSE).
