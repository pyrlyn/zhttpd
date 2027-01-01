---
title: Tests
tags:
  - zhttpd
  - guide
---

# Tests

[Documentation index](../README.md#documentation)

```bash
mise run test                 # all independent module + fixture unit tests
mise run test:e2e             # complete wire suite, builds required dependencies
mise run test:protocols       # HTTP/1.1, HTTP/2 and HTTP/3 wire tests
mise run test:quic            # zquic unit tests and HTTP/2 codec tests
mise run test:lb              # load-balancer unit and wire tests
mise run test:error-pages     # branded error-page checks (needs zig-out/bin/zhttpd)
mise run examples             # shared WebSocket examples in Zig, C and C++
mise run smoke                # scripts/smoke.sh (NGINX=none mise run smoke to skip nginx)
mise run bench -- --quick     # short comparison; omit --quick for the full plan
```

`mise run test` is `zig build test`. After a TLS and HTTP/2+HTTP/3 build, that
also runs the zquic unit tests and the HTTP/2 codec test. `mise run test:quic`
and `mise run test:protocols` pass the TLS and HTTP dependency prefixes.
`mise run test:lb` is `zig build test-load-balancer test-load-balancer-e2e`.
Other `zig build` steps, once dependencies are prepared:

```bash
zig build test-http           # HTTP independently of nginx
zig build test-nginx          # nginx configuration adapter
zig build test-features       # native application API and server policies
zig build test-raft           # Raft state machine and exports (needs Go)
zig build test-raft-e2e
```

`mise run test:raft` runs the Go race tests and `test-raft-e2e`. Selecting an
E2E subset and ACME/watcher details are in [[development|Development]].

The E2E suite starts actual binaries and tests HTTP/1.1 fallback, h2 and aioquic
HTTP/3 clients, multiplexing, cancellation, malformed requests, static/HEAD,
large uploads, proxy, upstream choice, reuse and certificate checks, ACLs, limits, vhosts, reload and shutdown.
`tests/protocol_gaps_e2e.py` (`zig build test-protocol-gaps`) covers HTTP/2 without
TLS, WebSocket over HTTP/2 and HTTP/3, request trailers, QUIC Retry, clients that
move to another worker's socket, and requests that finish during a reload. The suite also tests
all config adapters and module gates, several native servers with their own
names, addresses and certificates, log contents/escaping/USR1 reopening,
the nginx access directives (authentication, rate limit over several workers, gzip,
refused directives; the change of account only when the tests run as root),
all three WebSocket SDK examples with the same contract, FastCGI framing and a
real WSGI app. ACME tests run the real pinned lego client against a local HTTPS
CA in every compatibility mode, check multi-domain HTTP-01 and wildcard DNS-01
with a local DNS provider/UDP server, issue and renew SAN certificates, verify
TXT cleanup, failure retention and isolation of unrelated SNI certificates.
Independent certificate tests use different DNS providers/credential files,
check exact/wildcard SNI priority, HTTP/2 and HTTP/3 handshakes, independent
renewal after provider failure, and configuration reordering during renewal.
Reload tests cover adding/removing records and SANs, cached re-addition, atomic
failure, superseded issuance, timeouts, and removal of the final managed certificate
in all five modes with both HTTP-01 and DNS-01, both manually and through file watching.
Watcher tests cover debounced saves, same-size/mtime edits, symlink swaps,
missing/invalid dependency recovery, glob membership changes, direct native configs
and accepted connections awaiting their first request during reload. TLS material
tests rotate certs and keys separately, retain working contexts on invalid files,
and exercise atomic/symlink replacement. Encrypted-key tests cover PKCS#8 and
traditional PEM, multiple passwords, SNI, invalid/missing password recovery,
nonblocking FIFO rejection, and native nginx inheritance. Real-lego DNS env tests cover per-certificate
retry isolation, missing files, credentials changed during issuance and loop prevention.
No public certificate is requested. Fixtures use temporary files/ports and
terminate their own process groups on failure.
