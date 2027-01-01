---
title: Architecture
tags:
  - zhttpd
  - architecture
---

# Architecture

zhttpd is one executable that runs as a master process and a set of worker processes. Every
configuration format is lowered to one runtime model, and every protocol is fed into one request
engine. This note describes those two funnels and the processes around them. Per-module details
are in [[Modules]]; the file-level source map is in [[development#Source map]].

## Processes

```mermaid
flowchart TD
    cli["zhttpd CLI (src/main.zig)"] --> load["app_config.load: TOML or adapter"]
    load --> model["http.config.Config"]
    model --> master["master process"]
    master -->|fork per worker| w1["worker: event loop"]
    master -->|fork per worker| w2["worker: event loop"]
    master -->|fork + exec| lego["lego ACME client"]
    master -. watches files .-> load
    w1 -->|TCP FastCGI| wsgi["WSGI gateway (Python)"]
    w1 -->|HTTP| up["upstream servers"]
    w1 -. metric files .-> lb["shared metrics directory"]
    raft["zhttpd-raft (Go, optional)"] <-.-> lb
```

- **Master** ([`src/main.zig`](../src/main.zig)). Parses the command line, loads the
  configuration, validates certificates in a TLS build, opens the listening sockets, writes the
  PID file and forks the workers. It then loops: it reaps and restarts workers, reacts to signals,
  runs the configuration watcher, and starts ACME issuance or renewal as a child process. It
  serves no requests.
- **Workers** ([`src/server/worker.zig`](../src/server/worker.zig)). Each worker runs one
  event loop with a pool of connections, timers and log files. Workers inherit the
  listening sockets. On Linux a `reuseport` listener gets one socket per worker; otherwise the
  socket is shared. A QUIC listener that is not per-worker is served by worker 0 only, because
  each QUIC socket has exactly one engine. Connection IDs name the engine that issued them, and
  an engine passes a datagram that belongs to another one to that engine's inbox
  ([`modules/quic/src/steering.zig`](../modules/quic/src/steering.zig)).
- **Child and companion processes.** The ACME client (lego) is executed by the master. The WSGI
  gateway ([`modules/wsgi/server.py`](../modules/wsgi/server.py)) and the Raft companion
  ([`modules/raft`](../modules/raft/README.md)) are separate programs that are started on their
  own; zhttpd talks to them over FastCGI and through files in a directory.

Signals follow nginx: `SIGHUP` reloads, `SIGUSR1` reopens logs, `SIGQUIT` shuts down gracefully,
`SIGTERM` and `SIGINT` stop. `zhttpd -s SIGNAL` sends them through the PID file; see
[[getting-started#Process lifecycle]].

## Configuration funnel

```mermaid
flowchart LR
    toml["config.toml"] --> app["app_config.zig"]
    nginx["nginx.conf"] --> na["nginx adapter"]
    apache["Apache config"] --> aa["apache.zig"]
    ols["OpenLiteSpeed config"] --> la["litespeed.zig"]
    caddy["Caddyfile"] --> ca["caddy.zig"]
    app --> na & aa & la & ca
    app --> cfg["http.config.Config"]
    na --> cfg
    aa --> cfg
    la --> cfg
    ca --> cfg
    cfg --> srv["HTTP runtime"]
```

[`src/app_config.zig`](../src/app_config.zig) is the entry point. A `.toml` file must name a
compatibility mode: `self` builds the model from the native `[http]` tables, and the other modes
load the referenced file through an adapter. A file that is not TOML goes straight to an adapter
(nginx by default, or the one named by `--compatibility`). The Apache, OpenLiteSpeed and Caddy
adapters share the builder in [`src/settings.zig`](../src/settings.zig); the nginx adapter has its
own parser, directive table and inheritance rules under [`src/nginx`](../src/nginx).

The HTTP runtime consumes only [`src/http/config.zig`](../src/http/config.zig). It does not
import any adapter, so the dependency direction is always adapter to `http`. Loaders also record
every file and glob they read in `config_watch.Sources`, including missing ones, which is what
the watcher later observes.

## Request path

A connection ([`src/server/conn.zig`](../src/server/conn.zig)) is an explicit state machine
driven by readiness events: `handshake`, `read_head`, `read_body`, `sending`, `proxy`,
`lingering`, plus `multiplexed` and `websocket` for connections handed to those transports.
Sockets are registered once, edge-triggered, so handlers read and write until `EAGAIN`
([`src/server/loop.zig`](../src/server/loop.zig)). Request buffers are borrowed from a bounded
per-worker pool only while a request is active.

Once a request head is parsed ([`src/http/request.zig`](../src/http/request.zig)), the handler
([`src/server/handler.zig`](../src/server/handler.zig)) runs the phases in nginx order:

1. Server-level rewrites.
2. Virtual server and location selection ([`src/server/router.zig`](../src/server/router.zig)).
3. Location rewrites, looping on `rewrite ... last`.
4. Access checks: `allow`/`deny`, `limit_except`, `internal`.
5. `try_files`.
6. Content: a native application handler, a FastCGI or WSGI gateway, an HTTP upstream
   ([`src/server/proxy.zig`](../src/server/proxy.zig)) or static files through the per-worker open
   file cache ([`src/server/filecache.zig`](../src/server/filecache.zig)).
7. `error_page` mappings, then the built-in error page ([[error-pages]]).

## Protocol bridges

HTTP/2 and HTTP/3 do not have their own request engine. Each stream is presented to a normal
`Conn` without a socket, so routing, access checks, proxying, limits and logging are shared with
HTTP/1.x.

```mermaid
flowchart LR
    tcp["TCP"] --> tls["tls.zig (OpenSSL or AWS-LC)"]
    tcp --> conn
    tls -->|ALPN http/1.1| conn["Conn + handler"]
    tls -->|ALPN h2| h2["multiplex.c (nghttp2)"]
    udp["UDP"] --> zquic["modules/quic (zquic)"]
    zquic --> h3["h3.zig + h3_head.zig"]
    h2 -->|one Conn per stream| conn
    h3 -->|one Conn per stream| conn
```

- **HTTP/2**: [`src/server/multiplex.c`](../src/server/multiplex.c) uses nghttp2 for framing,
  HPACK and flow control and passes each request through bounded memory buffers
  ([`src/server/multiplex.zig`](../src/server/multiplex.zig)). Output records are sealed in
  userspace by [`src/server/tls_tx.c`](../src/server/tls_tx.c).
- **HTTP/3**: [`src/server/h3.zig`](../src/server/h3.zig) presents each request stream as an
  HTTP/1.1 byte stream and converts the engine's HTTP/1.x response head back into QPACK fields
  ([`src/server/h3_head.zig`](../src/server/h3_head.zig)). QUIC itself is the in-tree zquic
  package, whose TLS 1.3 handshake runs through OpenSSL's QUIC TLS callbacks.
- **WebSocket**: an HTTP/1.1 Upgrade, or an extended CONNECT stream of HTTP/2 or HTTP/3 that
  the transports present as one, hands the connection to
  [`src/server/websocket.zig`](../src/server/websocket.zig), which drives the framing module in
  [`src/websocket.zig`](../src/websocket.zig).

Listener rules, ALPN and current protocol limits are in [[http2-http3]].

## Reload

A reload, whether requested by `SIGHUP` or by the configuration watcher
([`src/config_watch.zig`](../src/config_watch.zig)), loads and validates a candidate
configuration in the master. If it fails, the running generation stays. If it succeeds, the
master opens the sockets the new configuration needs, forks a new generation of workers and
sends `SIGQUIT` to the previous one, which finishes its connections and exits. QUIC sockets keep
their number across generations: the newest worker of a socket reads it and passes on what belongs
to older ones, and if it exits first the next older one reads it again. The watcher is
content-based, so a save that keeps size and modification time is still noticed. Details and
limits: [[configuration#Automatic reload]].

## Certificates

Automatic certificates ([`src/acme.zig`](../src/acme.zig)) are obtained by running the lego
client as a child of the master, for HTTP-01 and DNS-01. Account keys and renewal policy stay
with lego. Only one ACME child runs at a time; the master publishes its result and refreshes the
workers after the child exits. Optional encryption of the issued private keys is staged in
[`src/server/acme_encrypted.zig`](../src/server/acme_encrypted.zig). See
[[configuration#Automatic Let's Encrypt]].

## Load balancing and Raft

The load balancer ([`src/load_balancer.zig`](../src/load_balancer.zig)) is a redirect policy, not
a proxy: an overloaded instance answers with a 307 to a less loaded one. Each worker publishes
its metrics as files in a directory and reads the other nodes' records from it. All of that file
I/O runs on a background thread ([`src/load_balancer/backend.c`](../src/load_balancer/backend.c)),
never on the event loop. See [[load-balancing]].

Without a shared filesystem, the optional `zhttpd-raft` process replicates configuration
documents, membership and metric batches through HashiCorp Raft and exports the committed state
into the directories zhttpd already reads. See [[raft#Data path]].

## Design decisions stated in the code

- **libc directly, not `std.Io`**, so the server's own event loop owns every blocking decision
  ([`src/os.zig`](../src/os.zig)).
- **Zero-copy request parsing**: every slice of a parsed request points into the receive buffer
  ([`src/http/request.zig`](../src/http/request.zig)).
- **Own regex engine** with an explicit backtracking stack and a step budget, so a pathological
  pattern fails instead of hanging ([`src/regex.zig`](../src/regex.zig)).
- **Variables resolved at configuration time**, so evaluating a complex value in the request path
  does no lookup by name for built-in variables ([`src/expression.zig`](../src/expression.zig)).
- **Linux page layout**: hot functions and constants are placed side by side by a generated
  linker script to keep fewer pages resident ([[development#Linux page layout]]).
