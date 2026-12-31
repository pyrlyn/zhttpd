---
title: zhttpd documentation
tags:
  - zhttpd
  - moc
aliases:
  - Home
---

# zhttpd documentation

Map of the documentation vault. The repository root is the vault; notes live in `docs/`, and the
benchmark reports stay next to the harness in `bench/`.

## Start here

- [[Overview]]: what zhttpd is, what works today and what it depends on.
- [[getting-started|Getting started]]: builds, the command line, reload and shutdown.
- [[remaining-work|Remaining work]]: open tasks by priority.
- [Root README](../README.md): benchmark summary, quick start and the format comparison table.

## How it is built

- [[Architecture]]: processes, the request path, protocol bridges and reload.
- [[Modules]]: every Zig build module, the in-tree packages and the companion processes.
- [[development|Development]]: source map, build variants, CI, wire checks and the Linux page
  layout.
- [[testing|Tests]]: the `mise` tasks and `zig build` test steps.

## Configuration

- [[configuration|Native TOML configuration]]: modules, routing, logging, ACME, encrypted keys
  and automatic reload.
- [[nginx-configuration|nginx configuration]]: paths, static files, proxying and TLS.
- [[compatibility|Configuration adapters]]: nginx, Apache, OpenLiteSpeed and Caddy coverage.
- [[http2-http3|HTTP/2 and HTTP/3]]: listeners, ALPN, QUIC and Alt-Svc.
- [[error-pages|HTTP error pages]]: built-in pages and custom responses.

## Applications and clustering

- [[http-application|Native HTTP applications and server policies]]: the `http_sdk` module.
- [[websocket-sdk|WebSocket server SDK]]: Zig, C and C++ applications.
- [[load-balancing|Load-aware balancing]]: shared metrics, thresholds and 307 redirects.
- [[raft|Raft]]: the optional `zhttpd-raft` companion.
- [[http-feature-audit|HTTP server feature audit]]: a dated audit of built-in HTTP features.

## Operations

- [[deployment|Deployment]]: the container image and running it.

## Benchmarks

Published runs (plain Markdown and generated tables, next to their raw data):

- [Linux VM run](benchmarks/README.md) and its [result table](benchmarks/results.md).
- [Native macOS run](benchmarks/macos/README.md) and its [result table](benchmarks/macos/results.md).
- [[oha-cross-check|oha cross-check (macOS, AC power)]].

Harness and methodology (plain Markdown):

- [Benchmark plan](../bench/PLAN.md), [recorded results](../bench/RESULTS.md) and
  [notes on competitors](../bench/NOTES.md).
- [Linux bench VM](../bench/lima/README.md).

Optimization reports:

- [[PROGRESS|Bench progress]]: the first HTTP/1.1 comparison campaign.
- [[TLS-OPTIMIZATION|HTTPS/TLS optimization]].
- [[H2-H3-OPTIMIZATION|HTTP/2 and HTTP/3 optimization]].
- [[H2-TLS-TX|HTTP/2 userspace TLS record sealing]].
- [[ZQUIC-H3|HTTP/3 on the zquic transport]].
- [[COMBINED-H2-H3|Combined HTTP/2 + HTTP/3 target check]].
- [[H3-LARGE-OPTIMIZATION|HTTP/3 and large-response optimization]].
- [[H3-THROUGHPUT-OPTIMIZATION|HTTP/3 and large-response throughput follow-up]].
- [[MEMORY-OPTIMIZATION|Memory comparison with nginx]].
- [[MEMORY-80-ASSESSMENT|80% memory reduction target]].
- [[MUX-MEMORY-OPTIMIZATION|Multiplexed response memory and throughput]].

## Package and example READMEs

- [zquic](../modules/quic/README.md): the QUIC v1, HTTP/3 and QPACK package.
- [zhttpd-raft](../modules/raft/README.md): the Raft companion.
- [ACME examples](../examples/acme/README.md) and
  [per-certificate SNI example](../examples/acme/sni/README.md).
- [Adapter test fixtures](../tests/fixtures/adapters/README.md).
