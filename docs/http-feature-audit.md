---
title: HTTP server feature audit
tags:
  - zhttpd
  - research
---

# HTTP server feature audit

[Documentation index](../README.md#documentation)

This records an audit run on 12 November 2026. The starting checkout was
`8be061ba3a891c09eeaeb6d71768385668517d03`. The implementation landed on
branch `codex/server-features`, created from the then-updated `origin/main`
(`fb3f377cb2a557254f2e3bd84c2efe72a90e9bc9`). Before publication, changes from
`origin/main` (`44b0fef`) were integrated, including the request memory pool
and HTTP/3 fixes. Statuses refer to the server/API itself; simply forwarding
a request to an application is not counted as a built-in parser, auth or
middleware. Line numbers in the results table were current at the time and may
have shifted since.

## Results per item

| Capability | Before the audit | After the changes | Implementation and limits |
| --- | --- | --- | --- |
| URL routing | implemented | implemented | [src/server/router.zig:22](../src/server/router.zig#L22). Exact/prefix/regex, nested locations and vhosts; nginx compatibility kept. |
| Routing by HTTP method | partial | implemented | [src/server/router.zig:28](../src/server/router.zig#L28). Separate routes for one URL, method-overlap checks and Allow on 405. |
| Request headers | implemented | implemented | [src/http/request.zig:51](../src/http/request.zig#L51). Case-insensitive lookup, framing-header checks and a count limit. |
| Response headers | implemented | implemented | [src/server/handler.zig:674](../src/server/handler.zig#L674). Existing writer; the new Context.addHeader checks values and protects framing. |
| GET, HEAD, POST, PUT, DELETE, PATCH, OPTIONS | partial | implemented | [src/http_sdk.zig:7](../src/http_sdk.zig#L7). Native callbacks and proxy, automatic HEAD for GET, CORS preflight and OPTIONS *. Static files remain GET/HEAD; CONNECT tunnelling and TRACE reflection are not implemented. |
| Statuses 200, 404, 500 and others | implemented | implemented | [src/http/response.zig:6](../src/http/response.zig#L6). Real responses, HEAD, 204/304 were checked; 400/401/403/405/409/413/415/429/503 in the new E2E. |
| JSON request body | missing | implemented | [src/http/body.zig:35](../src/http/body.zig#L35). Content-Type check, parse to std.json.Value, invalid JSON → 400. |
| multipart/form-data | missing | implemented | [src/http/body.zig:86](../src/http/body.zig#L86). Boundaries, quoted parameters, repeated fields, filename, content type and binary values; bounded memory and field count. |
| application/x-www-form-urlencoded | missing | implemented | [src/http/body.zig:24](../src/http/body.zig#L24). `%XX` and `+` decoding; repeated keys are kept. |
| Query parameters | partial | implemented | [src/http/application.zig:19](../src/http/application.zig#L19). New decoding API; existing nginx `$args`/`$arg_*` keep their behaviour. |
| Middleware chain | partial | implemented | [src/http/application.zig:66](../src/http/application.zig#L66). Before/after order, short-circuit, error on a repeated next; existing server phases kept. |
| Authentication | missing | implemented | [src/http/auth.zig:16](../src/http/auth.zig#L16). JWT HS256 with required exp/iss/aud/sub, nbf, MAC and secret-file rotation. No session store or Basic Auth was added; JWT was chosen. |
| Authorization | partial | implemented | [src/http/auth.zig:52](../src/http/auth.zig#L52). All listed scopes required, 403 when they are missing; existing IP ACLs kept. |
| CORS | partial | implemented | [src/server/policy.zig:23](../src/server/policy.zig#L23). Origin allowlist, preflight methods/headers, credentials, Vary; a wildcard with credentials is rejected. |
| Rate limiting | missing | implemented | [src/server/policy.zig:125](../src/server/policy.zig#L125). Token bucket per peer IP and location per worker, bounded state, 429 + Retry-After. There is no cluster-wide quota. |
| Cookie: read, set, delete | partial | implemented | [src/http/application.zig:32](../src/http/application.zig#L32). Separate Set-Cookie, Cookie reading, Max-Age=0 deletion with the same path/domain. |
| Cookie: Secure/HttpOnly/SameSite | partial | implemented | [src/http/cookie.zig:2](../src/http/cookie.zig#L2). Safe defaults, Strict/Lax/None, `__Host-`/`__Secure-` and CRLF checks. |
| Request logging | implemented | implemented | [src/server/worker.zig:472](../src/server/worker.zig#L472). Existing formats, escaping, scoped error logs, USR1 reopening; logging E2E passed. |
| Unified error format | implemented | implemented | [src/server/handler.zig:566](../src/server/handler.zig#L566). The shared HTML renderer/error_page was kept; JSON was added for local errors and native exceptions. Upstream responses keep their own format. |
| HTTPS | implemented | implemented | [src/server/tls.zig:248](../src/server/tls.zig#L248). Existing TLS/SNI; SDK serveConfig uses the same runtime. TLS 1.2/1.3 and the new policies over HTTPS were checked. |
| gzip compression | missing | implemented | [src/server/compression.zig:20](../src/server/compression.zig#L20). Local static and memory responses from 256 bytes to 8 MiB, q=0, HEAD, Vary and weak ETag. Upstream streams are not recompressed. |
| Caching | implemented | implemented | [src/server/handler.zig:487](../src/server/handler.zig#L487). ETag/If-None-Match, Last-Modified, 304, Expires/Cache-Control and the open-file cache. A proxy response cache is not implemented. |
| Health endpoint | implemented | implemented | [src/app_config.zig:452](../src/app_config.zig#L452). The original config.toml already had /health. health_path was added: GET/HEAD JSON, no-store, without JWT/rate limits. It checks process liveness. |
| Connection and read timeouts | implemented | implemented | [src/server/conn.zig:769](../src/server/conn.zig#L769). Header/body/send/keepalive/upstream-connect/read/send; native TOML header/body/send settings were added. A slow-header timeout was checked. |
| Request-body size limit | partial | implemented | [src/server/conn.zig:645](../src/server/conn.zig#L645). The bypass for discarded chunked bodies was fixed: the counter now runs independently of body_store. 413 was checked for both framing variants. |
| Static files | implemented | implemented | [src/server/handler.zig:339](../src/server/handler.zig#L339). Root/alias/index/try_files, MIME, HEAD, ranges, autoindex, sendfile/open-file cache; existing tests kept. |
| Redirects | implemented | implemented | [src/server/handler.zig:606](../src/server/handler.zig#L606). 301/302/303/307/308, Location and rewrite; the new Context.redirect. Existing redirect E2E was checked. |
| Operation idempotency | missing | partial | [src/server/application.zig:7](../src/server/application.zig#L7). Idempotency-Key was added for native handlers: replay, 409 on conflict, a bounded cache of 128 responses / 5 minutes / 64 KiB, 503 when full. There is no atomicity with an external database, no persistence across restart, and no shared deduplication between workers. |

## Key evidence of the original gaps

The line numbers below refer to the starting commit `8be061b`, before the
fixes:

- `src/nginx/directives.zig:194`: auth_basic marked ignored; :196 — auth_request; :269 — gzip; :308 — limit_req_zone.
- `src/http/request.zig:17`: the Request model has head/framing/args, without a JSON or multipart decoder; :11 lists methods but does not implement application operations.
- `src/server/handler.zig:244`: fixed access/content phases; :267 stores the body for proxy; :332 limits static files to GET/HEAD.
- `src/server/vars.zig:224`: query lookup without percent/plus decoding; :233 — cookie read only.
- `src/server/conn.zig:526`: storeBody returns before the limit check when body_store=false.
- `config.toml:27`: existing health route; no separate dependency-check function.

## Checks

- Starting version: `zig build test` — 57/57.
- After integrating then-current main: `zig build test` — 74/76, two TLS tests skipped in a build without TLS; the same suite with TLS/HTTP build flags — 76/76.
- `zig build test-features` — 193 HTTP assertions, including malformed input, expiration/issuer/audience/algorithm rejection, scope denial, CORS, gzip cache validators, the chunked body cap and JWT secret rotation.
- `HTTP_FEATURES_TLS=1 ... zig build test-features -Dtls=true ...` — the same 193 checks; configured routes were requested over HTTPS.
- `tests/error-pages.py`, `config_e2e.py`, `logging_e2e.py`, `gateway_e2e.py` — PASS.
- `tests/request-storage.py` — PASS: memory pool, partial/pipelined headers, limits, drain and backpressure.
- `tests/tls-io.py` — PASS for TLS 1.2, TLS 1.3 and KeyUpdate.
- `tests/protocols.py` after integrating `44b0fef` — PASS: HTTP/1.1, HTTP/2, HTTP/3, multiplexing, uploads, proxy, limits, loss/reordering/duplicates, reload and shutdown. A H3 timeout previously reproduced on the starting base `fb3f377` no longer reproduced after the fixes from then-current main.

The local TLS run used OpenSSL 3.6.4 from `/opt/homebrew/opt/openssl@3`; nghttp2/nghttp3 were built from the repository-pinned sources with SHA256 verification.

## Interface and limits

See [[http-application|Native HTTP applications and server policies]] for
TOML settings, wiring Zig callbacks, lifecycle, buffer sizes and the exact
replay semantics. The new policies are opt-in; the old nginx directives
auth_basic/auth_request/limit_req/gzip remain unsupported. Idempotency of a
business transaction after a crash requires storing the key in the same
transaction as the application change.
