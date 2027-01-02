---
title: Remaining work
tags:
  - zhttpd
  - guide
---

# Remaining work

As of 2026-12-31, zhttpd serves HTTP/1.1, HTTP/2 and HTTP/3, reads five configuration formats and
passes its CI on `main`. It has no tagged release yet. This note lists the open work; [[Overview]]
describes what works today.

P1 blocks the next release or normal use, P2 is planned scope, P3 is later polish.

## P1: before the next release

- [ ] **Publish the first release and its container image.** Users can install a tested version
  without building it themselves. Done when a tag and release notes exist for 0.1.0 or the chosen
  version; a workflow builds the container image from the tag and publishes it; the published image,
  or a second one, supports TLS, HTTP/2 and HTTP/3; the deployment guide starts from the published
  image. Source: [[deployment|Deployment]].

## P2: planned

- [ ] **Repair the Renovate configuration.** Dependency updates arrive again. Done when Renovate
  accepts `renovate.json` and closes #49; the Perl rule still points at the relocatable builds.
  Source: [#49](https://github.com/pyrlyn/zhttpd/issues/49).
- [ ] **Apply the nginx access and rate directives.** A configuration taken from nginx keeps its
  protection. Done when `auth_basic`, `auth_request` and client certificate checks are enforced, or
  a configuration that uses them is refused by default; `limit_req` and `gzip` use the native rate
  limit and compression; `user` drops privileges, or is refused by default; tests cover each
  directive, and the compatibility note is updated. Source:
  [[nginx-configuration|nginx configuration]], section Compatibility.
- [ ] **Pool upstream connections and honour upstream settings.** Proxying needs fewer connections
  and follows the configured balance. Done when connections to HTTP upstreams are reused, with a
  limit per upstream; weight, backup and failure parameters are applied; `https://` upstreams work
  with certificate checks; FastCGI works over Unix sockets and reuses connections. Source:
  [[nginx-configuration|nginx configuration]], [[configuration|native configuration]].
- [ ] **Close the HTTP/2 and HTTP/3 protocol gaps.** The modern protocols offer what the docs list
  as not implemented yet. Done when each gap is implemented with tests or listed as not planned:
  h2c, WebSocket over extended CONNECT, request trailers for handlers, QUIC Retry, connection
  migration between workers; HTTP/2 and HTTP/3 connections finish their requests during a reload;
  the protocol note lists what is left. Source: [[http2-http3|HTTP/2 and HTTP/3]],
  [zquic limits](../modules/quic/README.md#limits).
- [ ] **Describe several servers and addresses in native TOML.** The native format can express what
  the adapters already can. Done when one file can define several virtual servers and listen
  addresses; server name and certificate are selected per server; HTTP/3 can be advertised with an
  Alt-Svc setting; the configuration note and tests cover it. Source:
  [[configuration|native configuration]].

## P3: later

- [ ] **Decide what to do with the unmet benchmark targets.** Each target is either kept with a next
  step or closed. Done when the 80% memory target has a decision (it fails in all 13 scenarios); the
  50% throughput target for short HTTP/3 and large HTTP/2 responses has a decision; older reports
  point to the newest result. Depends on: owner decision. Source:
  [[MEMORY-80-ASSESSMENT|80% memory reduction target]],
  [[MUX-MEMORY-OPTIMIZATION|multiplexed response report]].
- [ ] **Share idempotency records between workers.** A repeated request is recognised on every
  worker and after a restart. Done when the scope is decided: shared, persistent or per worker only;
  the feature audit row is updated. Source: [[http-feature-audit|feature audit]].

## In progress

- No open pull requests.
