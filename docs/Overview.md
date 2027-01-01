---
title: Overview
tags:
  - zhttpd
  - overview
---

# Overview

zhttpd is a web server written in Zig. It serves HTTP/1.0 and HTTP/1.1, and, in a build with TLS
and the HTTP codecs, HTTP/2, and HTTP/3 over QUIC. It runs on macOS (kqueue) and Linux
(epoll) as a foreground master process with worker processes. The package version in
[`build.zig.zon`](../build.zig.zon) is 0.1.0.

## Who it is for

- Operators who want to run an existing nginx, Apache, OpenLiteSpeed or Caddy configuration, or a
  native TOML one, on a single small server binary. See [[compatibility]] for what each adapter
  covers.
- Developers who embed the server: synchronous Zig HTTP handlers through the `http_sdk` module
  ([[http-application]]) and WebSocket servers in Zig, C or C++ ([[websocket-sdk]]).

## What works today

| Area | State |
| --- | --- |
| Static files, `try_files`, rewrites, access rules, ranges, conditional requests | Implemented; see [[nginx-configuration]] |
| HTTP reverse proxy | Implemented, with weighted upstreams, connection reuse, HTTPS and Unix sockets; see [[nginx-configuration#HTTP reverse proxy]] |
| FastCGI and WSGI gateways | Implemented; WSGI runs in a separate Python process reached over FastCGI |
| TLS | OpenSSL 3.5+ by default; AWS-LC is an optional backend for HTTP/1.x builds |
| HTTP/2 | Through nghttp2, over TLS or by prior knowledge without it; no `Upgrade: h2c` ([[http2-http3]]) |
| HTTP/3 | Through the in-tree zquic package; server role only ([[http2-http3]]) |
| Configuration formats | Native TOML, nginx, Apache, OpenLiteSpeed, Caddy ([[configuration]], [[compatibility]]) |
| Reload | Signal-driven and automatic on configuration file changes ([[configuration#Automatic reload]]) |
| Certificates | Automatic HTTP-01 and DNS-01 issuance and renewal by running the lego client ([[configuration#Automatic Let's Encrypt]]) |
| Load-aware balancing | Optional module, off by default ([[load-balancing]]) |
| Raft cluster | Optional separate Go process `zhttpd-raft` ([[raft]]) |
| Container image | Plain HTTP build without TLS ([[deployment]]) |

The adapters do not run the original servers and do not load their plugins. Coverage of each
format is partial; unsupported directives are either reported or rejected, as described in
[[compatibility]]. `zhttpd --directives` prints the nginx directive table of the binary at hand.

## Build variants

The default `zig build` produces an HTTP/1.x binary with no TLS library. TLS, HTTP/2 and HTTP/3
are build options, and the full build is `mise run build`. See [[getting-started]] and
[[development#Build and unit tests]].

## Dependencies

- Zig 0.17.1, pinned in [`mise.toml`](../mise.toml) and [`build.zig.zon`](../build.zig.zon). The
  Zig package has no external Zig dependencies.
- OpenSSL 3.5.9, built from checksum-verified sources with the patches in
  [`deps/patches`](../deps/patches), and nghttp2 for HTTP/2. Both are needed only for the TLS and
  HTTP/2+HTTP/3 builds.
- The lego ACME client, pinned in `mise.toml`, for automatic certificates.
- Go, for the optional Raft companion only. Python, for the wire tests and the WSGI gateway.

## Relation to other Pyrlyn projects

- The benchmark charts under [`docs/benchmarks`](benchmarks/README.md) are drawn with
  `pyrlyn-charts` from [pyrlyn/benchcharts](https://github.com/pyrlyn/benchcharts), pinned in
  [`docs/benchmarks/charts/requirements.txt`](benchmarks/charts/requirements.txt).
- [`renovate.json`](../renovate.json) extends the shared configuration in `pyrlyn/.github`.

The server itself does not depend on another Pyrlyn repository.
