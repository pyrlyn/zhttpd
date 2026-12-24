---
title: Load-aware balancing
tags:
  - zhttpd
  - reference
---

# Load-aware balancing

[Documentation index](../README.md#documentation)

The `load_balancer` module is off by default. It can be imported independently
from Zig and is wired into the HTTP runtime through `http.load_balancer` /
`zhttpd.load_balancer`. Selection policy and URLs live in
`src/load_balancer.zig`; the POSIX metrics collector and shared-file backend
live in `src/load_balancer/backend.c`.

For exchange without a shared filesystem, the [[raft|Raft companion]] is
available: it agrees on configuration, membership and metrics through a
majority. In that mode `publish_backend` points at the local inbox and
`backend` points at the directory of committed data.

## Configuring two instances

Create a metrics directory that every instance can reach under one service UID.
On a single host a local directory is enough; across hosts you need a shared
volume with atomic `rename` inside the directory and reasonably synchronized
clocks. The path may differ per host as long as it names the same directory.
The directory must be dedicated to this cluster and writable only by trusted
instances. Files are created with mode `0600`.

Example for the first instance:

```toml
[server]
compatibility = "self"

[http]
listen = "127.0.0.1:8081"
response = "hello from node-a"

[load_balancer]
enabled = true
node_id = "node-a"
backend = "/srv/zhttpd/cluster-metrics"
node_ids = ["node-a", "node-b"]
node_urls = ["http://127.0.0.1:8081", "http://127.0.0.1:8082"]
max_connections = 400
memory_limit_mb = 512
cpu_capacity = 2
threshold_percent = 80
min_improvement_percent = 10
interval_ms = 1000
ttl_ms = 5000
```

On the second instance change `node_id` to `node-b`, `http.listen` to
`127.0.0.1:8082` and the response text. In a real cluster `node_urls` must be
direct HTTP(S) addresses that clients can reach, with the same application,
routes and access policy. Do not point them at a shared front-end balancer.
Every node must have the same ID → URL mapping; a node's own limits may
differ. The settings apply to every virtual host on the instance. Applications
with several independent virtual hosts need separate instance groups with the
right public addresses.

The `[load_balancer]` table also works in the TOML wrapper over nginx, Apache,
OpenLiteSpeed and Caddy. A relative `backend` is resolved from the server
prefix (by default the TOML directory). `modules.load_balancer = false`
forbids enabling the module. Omitting `[load_balancer]` leaves the previous
behavior.

| Setting | Meaning |
| --- | --- |
| `node_id` | Unique ID of the live instance, 1–63 ASCII letters, digits, `_` or `-` |
| `node_ids`, `node_urls` | 2 to 32 corresponding entries; URLs must be origin only, with no path, query, fragment or userinfo |
| `max_connections` | Required non-zero load limit for the whole instance; it does not change `worker_connections` |
| `memory_limit_mb` | Required non-zero budget for the workers' combined RSS, in MiB |
| `cpu_capacity` | CPU cores allocated to the instance, default 1; apply container quotas yourself |
| `threshold_percent` | 1–100, default 80; redirect only when this is exceeded |
| `min_improvement_percent` | 1–100 percentage points, default 10; minimum load difference |
| `interval_ms` | Collection and exchange period: 100–60000 ms, default 1000 |
| `ttl_ms` | 3000–300000 ms, at least three intervals; default 5000 |

## Metrics and node selection

Each worker publishes a separate heartbeat through a temporary file and an
atomic `rename`. A collector in a background thread reads records from all
configured instances and sums their workers. The HTTP event loop only updates
an atomic counter and reads an in-memory snapshot, with no disk or network
waits. If the snapshot is being updated at that moment, the request is handled
locally.

Metrics:

- Active `Worker.nconns` slots: TCP connections, including keep-alive, and
  HTTP/2 and HTTP/3 stream handlers (no internal sockets). This is the same
  resource count that limits `worker_connections`; it is not a count of
  physical QUIC connections.
- Worker CPU: the increase in user+system CPU seconds over the interval,
  divided by real elapsed time. One fully busy core is 1.0. The master process
  and other host applications are not included.
- Current worker RSS: `/proc/self/statm` on Linux, `task_info` on macOS.
  Pages shared among workers may be counted more than once. If RSS is
  unavailable, the node is not treated as a zero-load candidate.

Combined load:

```text
max(sum of connections / max_connections,
    sum of CPU / cpu_capacity,
    sum of RSS / memory_limit_mb)
```

When the threshold is exceeded, the node with the lowest load is chosen if it
is strictly below the threshold and the difference is large enough. Each node
is scored against its own limits. The current node, and HTTP URLs when the
request is HTTPS, are excluded.

Expired, corrupted and incomplete snapshots are unused. Fresh records must be
present for at least the expected number of workers. After a stop, a lost
backend, or a hung backend, previously received snapshots expire on the
monotonic clock even if the collector has not returned yet. The background
collector also checks the event-loop heartbeat so a hung worker cannot publish
a healthy state forever. If the backend is unavailable or no suitable node
exists, the request is handled locally. This is load balancing, not a hard
request limiter and not an active application probe over HTTP.

Up to 256 workers per instance are supported. On reload, old workers stay in
the sum while they still serve connections; when limits change, mixed records
temporarily exclude the node. Graceful shutdown removes the worker's own file.
After `SIGKILL` the files remain but expire by TTL. The directory is limited
to 4096 entries per scan: exceeding that disables node selection until it is
cleaned up. Remove leftovers of finished processes when maintaining the
cluster; do not delete records of live workers. A hung shared filesystem does
not block HTTP, but it can delay the collector's graceful shutdown until the
file operation returns.

## HTTP 307 and loop protection

The server answers with `307 Temporary Redirect`, `Location` and
`Cache-Control: no-store` before the application handler runs. The HTTP/1
connection is closed, so a large body and `Expect: 100-continue` do not have
to be fully read on the overloaded node first. A client that follows the 307
repeats the original method and body. Only the redirect mode is implemented;
there is no internal proxying between nodes.

`__zhttpd_lb=1` is appended to the original raw URL. For example:

```text
POST /upload?name=a%2Fb
307 Location: https://node-b.example/upload?name=a%2Fb&__zhttpd_lb=1
```

The receiving node recognizes the marker, strips the added suffix from the
target/query and handles the request locally **without balancing again**, even
if it is already overloaded itself. Method, body, percent-encoding and the
order of the original parameters are preserved. Protection does not depend on
the client forwarding an arbitrary response header. Exactly one hop is allowed
for balancing; ordinary application redirects keep their own semantics.

The name `__zhttpd_lb` is reserved. Any value of it forbids balancing; unknown
values are not treated as an address or an access grant. This is not an
authentication token. A client can also request local handling itself, just as
when no healthy neighbor exists. Origin-form URLs with a fragment and
absolute-form request targets stay local.

Clients and intermediate proxies must preserve the service parameter.
Applications that sign URLs, or external redirects that copy only part of the
query, need to account for this mechanism. When the hop is to another origin,
the client may not carry cookies or Authorization; configure a shared
application session model. 307 guarantees that the method and body are
preserved by the protocol, not that credentials are transferred automatically
between hosts. Do not use the shared file backend as a public source of
arbitrary redirect URLs: addresses come only from configuration.

## Verification

```bash
zig build test-load-balancer
zig build test-load-balancer-e2e
zig build test
```

The E2E suite needs Python's standard library and `curl`. It starts two real
instances and checks summing of two workers, POST/PUT/PATCH/DELETE and a
binary body, `Expect: 100-continue`, load changing between hops, TTL of a
stopped worker, overload of every node, loss and return of the backend, reload
and file cleanup.
