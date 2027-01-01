---
title: nginx configuration
tags:
  - zhttpd
  - reference
---

# nginx configuration

[Documentation index](../README.md#documentation)

zhttpd reads nginx-style blocks, semicolon-terminated directives, variables,
comments, and included files. Start from the complete
[example configuration](examples/nginx.conf).

## Paths and validation

Pass an explicit prefix for predictable behavior:

```bash
zig-out/bin/zhttpd -t --strict -p "$PWD/.run/local/" -c "$PWD/docs/examples/nginx.conf"
```

Relative `root`, log, and PID paths resolve against `-p`. Relative includes
resolve against the configuration directory. A relative `-c` is resolved from
the current working directory, independently of `-p`.

Without `-p`, a configuration in a directory named `conf` uses that directory's
parent as prefix. Otherwise zhttpd uses `/usr/share/nginx/` if it exists, or the
configuration directory. Explicit paths avoid differences between machines.

## Static files and routing

Inside a `server` block:

```nginx
root html;
index index.html;
location / {
    try_files $uri $uri/ =404;
}
location = /health {
    default_type text/plain;
    return 200 "ok\n";
}
location /private/ {
    deny all;
}
```

`root` appends the request URI to the directory. `alias` replaces the matched
location prefix. Exact (`=`), prefix, `^~`, regex (`~`, `~*`), and named (`@name`)
locations are supported. MIME mappings come from `types` or an included
`mime.types`; set `default_type` for unmatched extensions.

`try_files ... =404` gives missing resources a real 404 response. A fallback such
as `try_files $uri $uri/ /index.html` serves the application entry point instead;
use it only when that is the intended routing behavior.

## HTTP reverse proxy

Add the upstream inside `http`, and the location inside the relevant `server`:

```nginx
upstream app {
    server 127.0.0.1:9000;
}
```

```nginx
location /api/ {
    proxy_pass http://app/;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_connect_timeout 5s;
    proxy_read_timeout 30s;
    client_max_body_size 1m;
}
```

For this prefix location, the trailing `/` in `proxy_pass http://app/` replaces
`/api/`: `/api/users` becomes `/users`. With `proxy_pass http://app` the request
URI retains `/api/`. Backend availability is checked when processing a request,
not by `-t`.

Upstream error responses are passed through by default. To use local custom
`error_page` rules for upstream errors, enable `proxy_intercept_errors on` in
the proxy location. See [[error-pages|error handling]].

### Choice of server

```nginx
upstream app {
    server 10.0.0.1:9000 weight=3 max_fails=2 fail_timeout=5s;
    server 10.0.0.2:9000 max_conns=100;
    server unix:/run/app.sock backup;
    keepalive 16;
}
```

Requests go round by weight. A server that failed `max_fails` times (default 1)
within `fail_timeout` (default 10 s) gets no requests for that long; then one
request tries it again. An upstream with a single server is never taken out. A
`backup` server serves only when no other can, and a `down` one never.
`max_conns` limits the requests in progress; when every server is at its limit the
answer is 502.

A failure is a refused or broken connection or a timeout before the response
starts. `proxy_next_upstream` (default `error timeout`) decides whether the request
then goes to another server. `POST` and other requests that are not idempotent are
not sent a second time unless `non_idempotent` is set. Status codes such as
`http_502` are not counted as failures.

### Connection reuse

Connections to HTTP upstreams stay open after a response and serve later requests.
`keepalive` in the `upstream` block limits the idle connections (default 32);
`keepalive 0` closes each after its request. `keepalive_requests`, `keepalive_time`
and `keepalive_timeout` limit the life of one connection. A location without an
`upstream` block has its own connections with the same defaults;
`proxy_set_header Connection close` turns the reuse off there. A connection is
closed instead when the response has no certain end, asks for it, or is followed by
bytes that belong to no response.

An idle connection may be closed by the server just as a request is sent. Then an
idempotent request is repeated on a new connection, and any other is answered with
502. Keep the server's own idle timeout longer than `keepalive_timeout`.

Everything here is counted by each worker for itself: with four workers and
`keepalive 16` an upstream may see 64 idle connections, and `max_conns 100` allows
400 requests. There are no active health checks, and `least_conn`, `ip_hash`,
`hash` and `zone` are ignored. The target of a `proxy_pass` with variables gets a
new connection each time unless it names an `upstream` block.

### HTTPS upstreams

```nginx
location / {
    proxy_pass https://backend.example.com;
    # proxy_ssl_trusted_certificate /etc/ssl/private-ca.pem;
    # proxy_ssl_name backend.example.com;
}
```

A binary with TLS speaks TLS 1.2 or newer to `https://` upstreams; without TLS they
are a configuration error. Unlike in nginx, `proxy_ssl_verify` and
`proxy_ssl_server_name` are on by default: the certificate must be valid and carry
the host of `proxy_pass`, or `proxy_ssl_name` if set. When `proxy_pass` names an
`upstream` block, that name is the host. Trusted certificates are the system's (or
`SSL_CERT_FILE` / `SSL_CERT_DIR`) unless `proxy_ssl_trusted_certificate` names a
file. A failed check is answered with 502 and explained in the error log. Client
certificates (`proxy_ssl_certificate`) are not supported.

### Unix sockets

`server unix:/path;`, `proxy_pass http://unix:/path:/uri;` and
`fastcgi_pass unix:/path;` connect to a Unix socket. The path is absolute.

## TLS

A TLS-enabled binary can use these directives inside `server`:

```nginx
listen 8443 ssl;
server_name example.test;
ssl_certificate /absolute/path/to/fullchain.pem;
ssl_certificate_key /absolute/path/to/privkey.pem;
# For an encrypted PEM key (optional):
# ssl_password_file /absolute/path/to/tls-passwords.txt;
ssl_protocols TLSv1.2 TLSv1.3;
```

The certificate chain and private key must exist and match. Validate with `-t`
before reloading. Separate TLS virtual hosts can select certificates through
SNI. [[getting-started#Build with TLS|Build instructions]] explain the OpenSSL
options.

## Access control

`allow`, `deny`, `limit_except`, `auth_basic` and `satisfy` are checked before
`try_files` and the content handler, as in nginx.

```nginx
location /admin/ {
    auth_basic           "Administrators";
    auth_basic_user_file /etc/zhttpd/users;
}
```

- `auth_basic_user_file` holds `name:hash` lines. The file is read for every request,
  so a change works at once and needs no reload. It must be readable by the workers'
  account and is limited to 8 MiB.
- Accepted hashes are bcrypt, `$apr1$` and `$1$` (MD5), `$5$` and `$6$` (SHA-crypt),
  `{SHA}`, `{SSHA}` and `{PLAIN}`. zhttpd computes them itself, so every platform
  accepts the same ones. Any other hash, including traditional DES crypt, gives 500.
- A missing file gives 403, and so does `auth_basic` without `auth_basic_user_file`.
  An unreadable file gives 500.
- A request that repeats the `Authorization` header is not authenticated.
- A slow hash blocks its worker while it is computed, as in nginx. Choose the bcrypt
  cost or the SHA-crypt rounds with that in mind.
- `$remote_user` is the name the client sent, also when the password was wrong.

## Request rate

```nginx
limit_req_zone $binary_remote_addr zone=login:10m rate=30r/m;

location /login { limit_req zone=login burst=5 nodelay; }
```

A zone is counted in memory that all workers share. The differences from nginx are:

- Requests within `burst` are served at once, as with `nodelay`; none is delayed.
- A zone holds one key per 16 bytes and does not grow. Two keys that fall on the same
  place share it: while one of them is in use, the other is refused. Give a zone room
  for several times as many keys as you expect.
- The counts start empty after a reload.
- A request whose key is empty is not limited, as in nginx. A key with a variable that
  no `map` defines gives a warning.

`limit_req_status` and `limit_req_dry_run` work as in nginx.

## Compression

`gzip on` compresses `text/html` responses of at least 20 bytes. `gzip_types` adds types
and `gzip_min_length` changes the limit. It uses the
[[http-application#Native TOML settings|native compression]]: static files and generated
responses up to 8 MiB, no proxied responses, and no requests with `Authorization` or
`Cookie`. The other `gzip_*` directives are ignored.

## Worker account

`user NAME [GROUP];` applies when the master runs as root. The master keeps its rights
to bind ports, read private keys and reopen logs. Each worker opens its log files and
then changes to the account with its supplementary groups, before it serves anything. A
worker that cannot change exits. An unknown account is a configuration error. Without
root the directive is ignored with a warning.

- Without `user`, the workers of a root master keep running as root. nginx would use
  `nobody`.
- The document root, password files and FastCGI or load-balancer paths must be accessible
  to the account.
- The master creates rotated log files on USR1 and gives them to the account.

## Compatibility

HTTP/1.0 and HTTP/1.1 are always available. HTTP/2 and HTTP/3 require a
TLS/protocol-enabled build; see [[http2-http3|protocol configuration]].
For native TOML and the other adapters, see [[configuration]].

Use `zig-out/bin/zhttpd --directives` for the full table. Configuration support
has four outcomes:

| Category | Behavior |
| --- | --- |
| Supported | Applied, with any limitations noted in the table |
| Refused | An error, because the server would be open without it; `off` is accepted |
| Known but ignored | Warning by default; an error with `--strict`; no implementation of the requested feature |
| Unknown | Warning by default; an error with `--strict` |

Specific limitations matter when reusing an nginx config:

- `auth_request` and `ssl_verify_client` are refused: zhttpd has no subrequests and
  does not check client certificates. See [[#Access control]].
- `geo`, `limit_conn`, `set_real_ip_from` and `valid_referers` are ignored. An access
  rule or rate limit that depends on them does not work as in nginx.
- FastCGI responders are supported over TCP and Unix sockets.
  `fastcgi_split_path_info` is unsupported and produces 502. uWSGI, SCGI, and gRPC
  handlers are not implemented. See [[compatibility|adapter coverage]].
- nginx dynamic modules cannot be loaded. `stream` and `mail` blocks are skipped.
- The request header buffer is fixed at 16 KiB. Request bodies are buffered in
  memory up to `client_max_body_size`; body-buffer and temporary-file tuning
  directives are ignored.
- Upstream names are resolved when the configuration is loaded. The `resolver`
  directive does not configure a dynamic DNS resolver.

A successful configuration parse is not a claim of complete nginx behavior.
