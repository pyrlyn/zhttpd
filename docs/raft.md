---
title: "Raft: configuration, membership and metrics"
tags:
  - zhttpd
  - reference
---

# Raft: configuration, membership and metrics

[Documentation index](../README.md#documentation)

`zhttpd-raft` is a separate module/process for each zhttpd instance. It uses
[HashiCorp Raft](https://github.com/hashicorp/raft) for leader election,
RequestVote/AppendEntries, majority, membership changes and snapshot transfer.
The durable log and term/vote are stored in
[raft-boltdb/v2](https://github.com/hashicorp/raft-boltdb/tree/master/v2)
with fsync enabled. Versions and checksums are pinned in
`modules/raft/go.mod` and `go.sum`. The module supports Linux and macOS.

Raft replicates three kinds of data:

- Complete zhttpd configuration documents addressed to a specific node ID.
  Each node stores the documents of the whole cluster, but exports only its
  own.
- The set of voting members through the standard Raft AddVoter/RemoveServer
  operations. Contact API addresses of new members are also written to the
  log.
- Worker metric batches from each instance. The measurement time is kept; it
  is not replaced with delivery time or snapshot-restore time.

## Data path

```text
zhttpd workers → local inbox → zhttpd-raft → leader → majority of disks
                                                          ↓ commit
zhttpd workers ← local view ← log apply on every member
                                      ↓
                        own server.toml → auto reload
```

There is no consensus wait on the HTTP request path. Only local snapshots of
committed metrics are used, with the existing TTL and 307 loop protection. If
a majority is unavailable, new configurations and metrics are not committed.
Old metrics expire, and the HTTP server continues to handle requests locally.
Raft does not replicate HTTP request bodies, site files, upstream application
state or user sessions.

## Build and local run

Zig from `mise.toml` and Go 1.27.1 are required. Ordinary `zig build` stays
independent of Go; the companion is built explicitly:

```bash
zig build
zig build raft
python3 examples/raft/make-local.py
```

The last command creates three configurations under `.run/raft-demo`, a random
token, and prints six start commands: three agents and three HTTP servers. Run
them in separate terminals or under a process supervisor. For a restart, reuse
the same files and `data` directories; the generator deliberately does not
overwrite existing state. Example HTTP ports: 9501–9503, API: 9401–9403,
Raft: 9301–9303.

Check the first agent:

```bash
curl -H "Authorization: Bearer $(cat .run/raft-demo/token)" \
  -H 'X-Zhttpd-Cluster: local-demo' http://127.0.0.1:9401/v1/status
```

The `leader` field reports the current leader's API address. Mutation and
consistent-read requests should be sent to it; a follower returns 409 with the
leader address and does not follow automatic HTTP redirect chains.

## Agent configuration

Example for the first node (the others need similar local files):

```json
{
  "id": "node-a",
  "cluster_id": "production-web",
  "raft_address": "10.10.0.1:9301",
  "api_address": "10.10.0.1:9401",
  "data_dir": "/var/lib/zhttpd/raft",
  "metrics_inbox": "/var/run/zhttpd/inbox",
  "metrics_view": "/var/run/zhttpd/view",
  "config_output": "/etc/zhttpd/server.toml",
  "token_file": "/etc/zhttpd/raft-token",
  "peers": [
    {"id":"node-a","raft_address":"10.10.0.1:9301","api_address":"10.10.0.1:9401"},
    {"id":"node-b","raft_address":"10.10.0.2:9301","api_address":"10.10.0.2:9401"},
    {"id":"node-c","raft_address":"10.10.0.3:9301","api_address":"10.10.0.3:9401"}
  ],
  "bootstrap": true,
  "interval_ms": 1000,
  "metrics_ttl_ms": 5000,
  "tls": {
    "ca": "/etc/zhttpd/cluster-ca.crt",
    "certificate": "/etc/zhttpd/node-a.crt",
    "key": "/etc/zhttpd/node-a.key"
  }
}
```

Certificates must be issued by a trusted cluster CA, have SANs for the
connection addresses, and allow serverAuth/clientAuth. Raft RPC and the API
use TLS 1.3 with client-certificate verification. The API also requires the
shared secret from `token_file` (32–256 characters) and `X-Zhttpd-Cluster`.
This is a trusted administrative plane: holders of the client certificate and
secret can change configuration and membership. Document files, the log and
snapshots may contain configuration secrets; restrict directory access to the
same service UID.

For local development only, `"insecure_loopback": true` is allowed without
`tls`. Every address must then be a literal loopback IP; wildcards, hostnames
and external IPs are rejected. The API secret is still required in this mode.
The Raft greeting includes the cluster ID, so nodes from different clusters do
not mix RPC.

Relative paths are resolved from the JSON directory. `data_dir`,
`metrics_inbox` and `metrics_view` must be separate local directories; a
shared filesystem between machines is no longer required. Directories are
created with mode 0700. The parent of `config_output` must exist; an empty or
missing `config_output` disables local document export, but not replication
of the documents.

zhttpd TOML needs separate directories for reading and publishing:

```toml
[load_balancer]
enabled = true
node_id = "node-a"
backend = "/var/run/zhttpd/view"
publish_backend = "/var/run/zhttpd/inbox"
# node_ids, node_urls and limits — same as in the load-balancing guide
```

Without `publish_backend` the previous shared-directory mode is kept. In Raft
mode `backend` matches `metrics_view` and `publish_backend` matches
`metrics_inbox`; only the companion should write to `view`. Keep zhttpd
`ttl_ms` aligned with the agent's `metrics_ttl_ms`; node clocks should be
synchronized. Agent period: 100–60000 ms; TTL: 3000–300000 ms and at least
three periods.

## Bootstrap, restart and membership changes

For a new cluster, give every initial node the same list of three or five
voters, distinct IDs/addresses, and `bootstrap=true`. Bootstrap runs only when
no log or snapshots already exist. A later start restores the previous Raft
configuration; it does not recreate it from `peers`. The directory is bound to
a cluster ID/node ID pair; a foreign directory is rejected.

For a new member, set `bootstrap=false`, unique IDs and addresses, an empty
new `data_dir`, and contacts for the existing cluster in `peers`. Start it,
then send this to the leader:

```text
POST /v1/members
{"id":"node-d","raft_address":"10.10.0.4:9301","api_address":"10.10.0.4:9401"}
```

The API adds a voting member through `AddVoter`. Do not treat the response as
a guarantee that the log has been fully caught up: a new voter can immediately
increase the required quorum. Change membership one node at a time and wait
for it to catch up before the next operation. The current API returns
confirmation of the Raft configuration change; check the applied index/status
for full catch-up. The new voter receives the log or a snapshot and previously
written documents/metrics. To remove a member, send
`DELETE /v1/members/node-d`. Removing the current leader through this API is
forbidden: stop it, wait for a new leader, and remove the old one through the
new leader. After removal, stop the companion on the removed member.

The `peers` list is initial contacts/bootstrap, not a way to change live
membership. Replacing the address of a live ID is rejected; remove the member
and use a new ID. Do not delete the log to "repair" a live member. Changing
voters requires a working majority; there is no automatic force-recovery after
majority loss. The maximum is 32 members.

Raft voters and HTTP destination addresses are separate settings. After adding
a voter, publish the required `server.toml` documents with updated `node_ids`
and `node_urls` so it also takes part in HTTP balancing. That lets you attach
and synchronize a node before sending it client traffic.

## Document and metrics API

Every call requires Authorization and the cluster header; with TLS it also
requires a client certificate. The content type is JSON.

| Method and path | Result |
| --- | --- |
| `GET /v1/status` | Local diagnostics: role, leader, applied index, last known membership and export error; not a linearizable cluster snapshot |
| `GET /v1/state` | Consistent FSM read on the leader after VerifyLeader + Barrier |
| `PUT /v1/config` | CAS update of one node's complete document |
| `POST /v1/metrics` | Commit a measurement batch for one member; usually invoked by the companion |
| `POST /v1/members` | Add a voter through Raft |
| `DELETE /v1/members/{id}` | Remove a voter through Raft |
| `POST /v1/snapshot` | Force a snapshot; snapshots are usually taken automatically |

Example body for `PUT /v1/config`:

```json
{
  "node": "node-b",
  "expected_revision": 0,
  "toml": "[server]\ncompatibility='self'\n[http]\nlisten='127.0.0.1:9502'\nresponse='updated'\n"
}
```

The first write uses revision 0; a successful response returns 1. The next
request must send 1 and receives 2. A wrong revision returns 409 and does not
change the document. The maximum size of one document is 64 KiB. Keep
load-balancer settings and the correct local paths/addresses for that node in
the working document. The API stores the full text and does not merge TOML
tables.

A 200 response means a majority has committed the log, not that the HTTP
configuration applied successfully. The FSM exports the file atomically, after
which the existing zhttpd watcher reloads it. An invalid configuration is
still stored in Raft, but the HTTP server keeps the previous working
configuration and writes diagnostics; fix the document with the next revision.
Run `zhttpd -t` on the target node first. `export_error` reports file errors,
not zhttpd parser errors. External include files, certificates and their
contents are not distributed separately.

An error or timeout after a write has been sent can mean the outcome is
unknown: check state at the current leader, then retry with the same
`expected_revision`. A disconnected node cannot commit a write with a
minority. Document changes for different nodes are separate transactions;
there is no promise that every HTTP worker switches at the same instant.

## Durability and load

Metrics are sent as one batch per instance per interval, only when the data
changed. They go through the same durable log as configuration, which
increases network and disk load compared with the previous shared directory.
Start with a 1-second period and pick a TTL that has headroom for elections,
fsync and delay. A batch may contain up to 256 worker records; the inbox
allows up to 4096 entries. Old files of dead workers are skipped by TTL and
may be removed when finished processes are cleaned up.

Snapshots are checked every 20–40 seconds after 256 new log entries; three
snapshots and 64 trailing log entries are retained. On restore, the original
metric time is not changed. An export cursor prevents an older snapshot from
rolling back a document that has already been exported. Export runs only from
applied committed entries; the Raft WAL is never used directly as a source of
HTTP metrics.

## Verification

```bash
go -C modules/raft test -race ./...
zig build test-raft-e2e
zig build test test-load-balancer-e2e
```

The E2E suite starts three real Raft processes and three HTTP servers, then
checks balancing from committed metrics, CAS and auto reload, snapshots,
SIGKILL of the leader, new writes with a remaining majority, rejection of
writes in a minority, metric expiry without a quorum, recovery, adding and
removing a fourth member, and a full restart from disk. Unit tests also cover
mTLS, refusal without a client certificate, cluster-ID isolation, metric
validation and the export rollback ban.
