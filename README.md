<h1><img src="src/http/assets/icon.svg" width="32" height="32" alt="" align="absmiddle"> zhttpd</h1>

A Zig HTTP/1.0, HTTP/1.1, HTTP/2 and HTTP/3 server with native TOML settings and nginx, Apache, OpenLiteSpeed and Caddy adapters.
TLS uses OpenSSL 3.5+. HTTP/2 uses nghttp2; QUIC v1 and HTTP/3/QPACK come from the
in-tree Zig package [`modules/quic`](modules/quic/README.md) (zquic), whose TLS 1.3
handshake runs through OpenSSL's QUIC TLS callbacks.
Event backends: kqueue (macOS) and epoll (Linux).
The HTTP/1.1-only build also supports the optional AWS-LC TLS backend.

## Benchmarks

zhttpd vs **nginx 1.30.8** (latest stable on nginx.org), HTTP/1.1 plain, static files of
1 KiB, 100 KiB and 10 MiB, 64 connections. **Both servers loaded the identical
[`docs/benchmarks/nginx.conf`](docs/benchmarks/nginx.conf)** (zhttpd through its nginx
compatibility, `zhttpd -c nginx.conf`; nginx with the same file unchanged). zhttpd accepts
every directive in it and ignores two (`accept_mutex`, `tcp_nopush`;
[`zhttpd -t` output](docs/benchmarks/raw/zhttpd-t.txt)).

![1 KiB](docs/benchmarks/zhttpd-vs-nginx-1k.png)
![100 KiB](docs/benchmarks/zhttpd-vs-nginx-100k.png)
![10 MiB](docs/benchmarks/zhttpd-vs-nginx-10m.png)

| size | server | requests/s (keep-alive) | p50 / p95 / p99 ms | new connections/s | peak / avg RSS MiB |
|---|---|---:|---:|---:|---:|
| 1 KiB | zhttpd | **204,791** | 0.28 / **0.45** / **0.70** | **47,994** | **8.1 / 5.0** |
| 1 KiB | nginx | 161,751 | 0.31 / 0.85 / 1.55 | 45,765 | 21.6 / 18.6 |
| 100 KiB | zhttpd | 43,163 | 1.06 / 2.85 / 4.54 | 28,888 | **8.2 / 5.0** |
| 100 KiB | nginx | **61,131** | **0.76 / 1.78 / 2.24** | **30,614** | 21.6 / 18.6 |
| 10 MiB | zhttpd | 358 | 176 / **214** / 263 | 402 | **9.4 / 6.2** |
| 10 MiB | nginx | 364 | **166** / 243 / **256** | 360 | 21.6 / 21.1 |

Medians of 3 repetitions (ABBA order). RSS is the whole server process tree (2 processes
for each server: master + 1 worker) sampled every 50 ms; peak is the maximum over all
repetitions. "New connections/s" is the keep-alive-off run (one request per connection).
Full table (PSS, CPU, per-CPU efficiency): [docs/benchmarks/results.md](docs/benchmarks/results.md).

**Conclusions**

- **1 KiB:** zhttpd is faster: 1.27x requests/s (204.8k vs 161.8k), p99 0.70 vs 1.55 ms,
  1.05x new connections/s (48.0k vs 45.8k), and 1.67x requests per server CPU-second.
- **100 KiB:** zhttpd loses: 0.71x requests/s (43.2k vs 61.1k), p99 2.0x higher
  (4.54 vs 2.24 ms), 0.94x new connections/s (28.9k vs 30.6k).
- **10 MiB:** a tie within noise: 0.98x requests/s (358 vs 364, about 3.5 GiB/s),
  p99 263 vs 256 ms, 1.11x new connections/s (402 vs 360; repetitions overlap).
  Both servers use only ~0.08 CPU here, so the client is the limit.
- **Memory:** zhttpd uses 2.3–2.7x less peak RSS and 3.4–3.7x less average RSS in every
  size class (5–6 MiB vs 19–21 MiB).
- **Caveat:** on 2 vCPUs oha gets one CPU and saturates it (0.95–1.00 cores) in every
  run, so absolute requests/s are partly client-bound, and repetitions vary by -20% to +24%
  around the median at 100 KiB ([raw runs](docs/benchmarks/raw/)).

**Test environment**

```text
VM        Lima "zjit-bench", vz, aarch64, 2 vCPU, 4 GiB RAM, 12 GiB disk, no swap
Host      Apple M3 Max (macOS); guest CPU reported as Apple, 2 cores
OS        Ubuntu 26.04 LTS, Linux 7.0.0-28-generic (aarch64)
zhttpd    6093cf8, Zig 0.17.1, -Doptimize=ReleaseFast -Dtls=true -Dhttp=true,
          OpenSSL 3.5.9 (repository patches) + nghttp2 1.71.0, epoll
nginx     1.30.8 from nginx.org source, gcc 15.2.0 -O2, OpenSSL 3.5.9 (same build),
          --with-http_ssl_module --with-http_v2_module --with-http_v3_module --with-threads
Config    docs/benchmarks/nginx.conf for both: worker_processes 1, epoll, reuseport,
          sendfile, tcp_nodelay, open_file_cache, access_log off
CPUs      server pinned to CPU 0 (taskset), oha pinned to CPU 1
Load      oha 1.16.0, -c 64, keep-alive: 3 s warm-up + 15 s; keep-alive off:
          --disable-keepalive, 20000 / 10000 / 1000 requests (1 KiB / 100 KiB / 10 MiB)
```

Details: [docs/benchmarks/vm.txt](docs/benchmarks/vm.txt), [env.txt](docs/benchmarks/env.txt).
Reproduce inside a 2 vCPU / 4 GiB Linux VM:
`python3 bench/zhttpd_vs_nginx.py setup && python3 bench/zhttpd_vs_nginx.py run`
(see [docs/benchmarks/README.md](docs/benchmarks/README.md)).

Earlier harness runs and methodology: [bench/PLAN.md](bench/PLAN.md),
[bench/RESULTS.md](bench/RESULTS.md), [bench/lima/README.md](bench/lima/README.md),
[TLS](bench/TLS-OPTIMIZATION.md), [HTTP/2 and HTTP/3](bench/H2-H3-OPTIMIZATION.md),
[memory](bench/MEMORY-OPTIMIZATION.md), [80% memory target](bench/MEMORY-80-ASSESSMENT.md),
[HTTP/3 large responses](bench/H3-LARGE-OPTIMIZATION.md),
[bounded buffering](bench/H3-THROUGHPUT-OPTIMIZATION.md),
[multiplexed memory](bench/MUX-MEMORY-OPTIMIZATION.md).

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
| Native TOML | `config.toml` with `[server] compatibility = "self"` | First-class settings for modules, routes, TLS, ACME, logging and the load balancer. `[http]` tables are allowed only in this mode. See [native configuration](docs/configuration.md). |
| nginx | `compatibility = "nginx"` and `server.config`, or a direct `-c file.conf` | nginx-style blocks, includes, variables, static files, proxy, rewrite, TLS, HTTP/2 and QUIC listeners, and TCP FastCGI. Unknown or ignored directives warn by default; `--strict` turns them into errors. Dynamic modules, `stream`/`mail`, and several features (including `auth_basic` and nginx `gzip`) are not implemented. |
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
