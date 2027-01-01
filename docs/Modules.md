---
title: Modules
tags:
  - zhttpd
  - module
---

# Modules

[`build.zig`](../build.zig) defines the Zig modules below; each can be imported on its own. Two
more packages live under `modules/` and are built separately or on request. How the parts work
together is in [[Architecture]]; a per-file table is in [[development#Source map]].

## Executable and facade

### `zhttpd` executable

- Purpose: command line, configuration loading, master process, signals, worker lifecycle, ACME
  scheduling and the configuration watcher loop.
- Entry point: [`src/main.zig`](../src/main.zig).
- Depends on: the `zhttpd` library module.
- Options are listed in [[getting-started#Command-line reference]].

### `zhttpd` library module

- Purpose: a facade that re-exports `http`, `nginx`, `apache`, `litespeed`, `caddy`, `settings`
  and `app_config`, with older names (`conf`, `server`, `os`, `regex`) kept as aliases.
- Entry points: [`src/root.zig`](../src/root.zig), [`src/app_config.zig`](../src/app_config.zig)
  (native TOML settings and dispatch to the adapters).
- `zig build test` runs this module's tests, including the real-world configuration fixtures in
  [`src/realworld_test.zig`](../src/realworld_test.zig).

## HTTP runtime

### `http`

- Purpose: the server itself. Request and response codecs, the runtime configuration model, the
  event loop, connections, routing, request phases, static files, proxying, TLS and the optional
  HTTP/2 and HTTP/3 transports.
- Entry point: [`src/http.zig`](../src/http.zig); model in
  [`src/http/config.zig`](../src/http/config.zig); server code under
  [`src/server`](../src/server).
- Depends on: `websocket`, `expression`, `logging`, `fastcgi`, `acme`, `load_balancer`, `zquic`
  and libc. With `-Dtls=true` it links OpenSSL (or AWS-LC with `-Dtls-backend=aws_lc`); with
  `-Dhttp=true` it also compiles `multiplex.c` and `tls_tx.c` and links nghttp2.
- It imports no configuration adapter.

### `expression`

- Purpose: compiled nginx "complex values": strings with `$var`, `${var}` and `$1` to `$9`.
- Entry point: [`src/expression.zig`](../src/expression.zig). No dependencies.

### `logging`

- Purpose: log formats and escaping shared by every adapter, including the JSON schema.
- Entry point: [`src/logging.zig`](../src/logging.zig). Depends on `expression`.
- Settings: [[configuration#Logging]].

### `fastcgi` and `wsgi`

- Purpose: `fastcgi` is a FastCGI v1 responder codec, one request at a time per transport connection.
  `wsgi` is a marker module: WSGI applications run in the Python gateway and are reached over
  FastCGI.
- Entry points: [`src/fastcgi.zig`](../src/fastcgi.zig), [`src/wsgi.zig`](../src/wsgi.zig); the
  server side is [`src/server/fastcgi.zig`](../src/server/fastcgi.zig).

### `acme`

- Purpose: automatic HTTP-01 and DNS-01 certificate lifecycle by running the lego client.
- Entry point: [`src/acme.zig`](../src/acme.zig). Depends on libc.
- Settings: [[configuration#Automatic Let's Encrypt]].

### `load_balancer`

- Purpose: load-aware redirect policy and the shared-directory metrics backend.
- Entry points: [`src/load_balancer.zig`](../src/load_balancer.zig),
  [`src/load_balancer/backend.c`](../src/load_balancer/backend.c). Depends on libc.
- Reference: [[load-balancing]]. Tests: `zig build test-load-balancer test-load-balancer-e2e`.

## Configuration adapters

### `nginx`

- Purpose: nginx.conf lexer and parser, directive table, validation, inheritance and lowering
  into the runtime model.
- Entry points: [`src/nginx.zig`](../src/nginx.zig) (`load`, `loadString`, `destroy`),
  [`src/nginx/parser.zig`](../src/nginx/parser.zig),
  [`src/nginx/config.zig`](../src/nginx/config.zig),
  [`src/nginx/directives.zig`](../src/nginx/directives.zig) (the source of
  `zhttpd --directives`).
- Depends on: `http`. Reference: [[nginx-configuration]].

### `settings`

- Purpose: a format-neutral configuration reader and runtime model builder shared by the three
  adapters below.
- Entry point: [`src/settings.zig`](../src/settings.zig). Depends on `http`.

### `apache`, `litespeed`, `caddy`

- Purpose: adapters for Apache HTTP Server configuration, native OpenLiteSpeed
  `httpd_config.conf` and Caddyfile. Each lowers the directives it supports to the runtime model
  and rejects the rest.
- Entry points: [`src/apache.zig`](../src/apache.zig), [`src/litespeed.zig`](../src/litespeed.zig),
  [`src/caddy.zig`](../src/caddy.zig). Depend on `http` and `settings`.
- Coverage: [[compatibility]].

## SDK modules

### `http_sdk`

- Purpose: an embeddable native HTTP application on the server's event loop, with synchronous
  Zig handlers.
- Entry point: [`src/http_sdk.zig`](../src/http_sdk.zig); example
  [`examples/http/app.zig`](../examples/http/app.zig), built by `zig build http-example`.
- Depends on: `http` and `settings`. Reference: [[http-application]].

### `websocket`, `websocket_sdk` and the C library

- Purpose: `websocket` is RFC 6455 server framing with a callback API and no HTTP or
  configuration dependency. `websocket_sdk` is an embeddable single-event-loop WebSocket server.
  The static library `zhttpd_websocket` exposes it to C and C++.
- Entry points: [`src/websocket.zig`](../src/websocket.zig),
  [`src/websocket_sdk.zig`](../src/websocket_sdk.zig),
  [`src/websocket_c.zig`](../src/websocket_c.zig); headers in [`include`](../include); examples in
  [`examples/websocket`](../examples/websocket), built by `zig build examples`.
- Reference: [[websocket-sdk]].

## In-tree packages and companions

### `modules/quic` (zquic)

- Purpose: QUIC v1 server transport with a small HTTP/3 and QPACK layer, in Zig. It does not
  import zhttpd code and has its own `build.zig`.
- Entry point: `modules/quic/src/root.zig`; zhttpd uses it through
  [`src/server/h3.zig`](../src/server/h3.zig).
- Depends on: OpenSSL 3.5+ for the TLS 1.3 handshake.
- File layout, API and limits: [zquic README](../modules/quic/README.md). Tests:
  `zig build test-quic` from the root with the TLS and HTTP options.

### `modules/raft` (zhttpd-raft)

- Purpose: optional consensus companion in Go, built on HashiCorp Raft, that replicates
  configuration documents, membership and worker metrics.
- Entry point: [`modules/raft/main.go`](../modules/raft/main.go). Built by `zig build raft`
  ([`scripts/build-raft.sh`](../scripts/build-raft.sh)).
- The normal server build does not need Go. Reference: [[raft]] and the
  [zhttpd-raft README](../modules/raft/README.md).

### `modules/wsgi`

- Purpose: a PEP 3333 gateway in Python that serves a WSGI application over FastCGI.
- Entry point: [`modules/wsgi/server.py`](../modules/wsgi/server.py), run by `mise run wsgi`;
  sample application in [`examples/wsgi/app.py`](../examples/wsgi/app.py).

## Supporting directories

| Path | Contents |
| --- | --- |
| [`scripts`](../scripts) | Fetching and building pinned dependencies, the full build, certificates, the smoke check |
| [`deps`](../deps) | Source checksums and the OpenSSL patches |
| [`tests`](../tests) | Python wire tests, C codec and TLS checks, configuration fixtures ([[testing]]) |
| [`examples`](../examples) | Example configurations for every format, ACME setups and SDK applications |
| [`bench`](../bench) | Benchmark harness and optimization reports ([[Home#Benchmarks]]) |
| [`deploy`](../deploy) | Configuration and page used by the container image ([[deployment]]) |
