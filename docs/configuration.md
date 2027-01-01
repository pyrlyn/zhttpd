---
title: zhttpd configuration
tags:
  - zhttpd
  - reference
---

# zhttpd configuration

[Documentation index](../README.md#documentation)

By default the server reads `config.toml`. Paths in it are resolved relative to
that file's directory; `server.prefix` changes the path root for resources and
logs. `server.config` is always resolved from the TOML directory. Check without
starting:

```sh
mise run build
mise exec -- zig-out/bin/zhttpd -t -c config.toml
mise exec -- zig-out/bin/zhttpd -c config.toml
```

## Compatibility and modules

```toml
[modules]
http = true
self = true
nginx = true
apache = true
litespeed = true
caddy = true
websocket = true
fastcgi = true
wsgi = true
logging = true
acme = true
load_balancer = true

[server]
compatibility = "nginx"
config = "nginx.conf"
prefix = "."
pid = "server.pid"
auto_reload = true # default
```

`server.compatibility` is **required**: `self`, `nginx`, `apache`, `litespeed`
or `caddy`. An unknown value, a missing choice, and a disabled selected
adapter are errors. External formats require `server.config`; for `self` it is
forbidden. `http` tables are allowed only with `self`.

Every listed module is on by default. The switches control configuration and
execution; they do not strip code from the binary. Turning `http` off forbids
starting the HTTP server. WSGI also requires `fastcgi`. A reference to a
disabled handler is an error, including after an nginx import. Turning
`logging` off disables request and worker error logs; startup and master-process
diagnostics still go to stderr. An explicit `[logging]` table with
`modules.logging=false` is an error.

For older workflows, `-c nginx.conf` still selects nginx without TOML.
`--compatibility apache|litespeed|caddy -c FILE` selects another direct format;
module switches are available through TOML. `compatibility = "self"` requires
a `.toml` file.

## Automatic reload

By default the master watches `config.toml`, the selected `server.config`, and
the loader's configuration dependencies:

| Mode | Watched dependencies |
| --- | --- |
| `self` | Native settings in TOML |
| nginx | The main config and recursive `include`, including glob patterns |
| Apache | The main config, `Include` and `IncludeOptional`, including glob patterns |
| OpenLiteSpeed | `httpd_config.conf` and virtual-host files from `configFile` |
| Caddy | The Caddyfile and recursive `import`, including glob patterns |

Starting directly with `--compatibility ... -c FILE` also enables watching.
The same include/glob forms as the corresponding adapter are supported; for
OpenLiteSpeed its native format is watched.

Content is checked at most once every 250 ms. After a change is detected, the
master waits 500 ms without further changes, then performs the ordinary safe
reload. A save is usually applied in about a second; issuing new ACME
certificates can take longer. The master PID stays the same; workers are
replaced gracefully. The content check notices changes that keep the same size
and mtime, an atomic file replacement, and a symlink retarget. Saving identical
content or `touch` does not trigger a reload.

Adding or removing files that match an include/import glob also triggers a
reload, even if the pattern initially matched no files. On error the working
configuration is kept. The watcher retains the dependencies of the last
attempt, including missing files: creating them or fixing the configuration
file automatically starts the next attempt. The same error is not retried in a
loop when nothing changed. After a successful apply, dependencies removed from
the configuration are no longer watched.

Certificates, private keys, TLS password files and `dns_env_file` are also
watched in every mode, including direct native configs. Static resources and
logs are not watched. TLS and credential rotation rules are described below.

To disable watching, set `[server] auto_reload = false`. That value is applied
together with the new configuration. While watching is off, turning it back on
requires `-s reload` or SIGHUP. A manual reload is always available and does
not wait for the watcher delay. The delay coalesces close saves, but does not
make several files one transaction: for a consistent bulk edit you can
temporarily disable watching and apply the finished set with a manual reload.

### Certificates, keys and DNS credentials

Watching covers manual TLS pairs from native configs / `[http.tls]`, the files
of every `[[acme.certificates]]` certificate (including extra SNI pairs), TLS
password files, and each record's DNS provider env file. The same
`server.auto_reload`, content check and post-save delay are used. Creation and
restoration, atomic file replacement, a symlink and a change of its target are
supported. Rewriting the same bytes does not trigger another reload.

When the certificate and key are saved separately, the new configuration is
enabled only after a successful TLS load and a check that the private key
matches the certificate. A damaged PEM, a mismatched pair, or a missing manual
file leaves the current workers and their TLS contexts in service. Encrypted
PEM keys are supported with a password file; a wrong password or a missing
password source rejects the new configuration without an interactive prompt.
Fixing the file automatically retries the check. For a missing managed ACME
pair the server may issue a certificate in the background, as on an ordinary
reload. A successful switch updates new connections, including SNI, HTTP/2 and
HTTP/3, without changing the master PID.

A change to `dns_env_file` queues a check of **the corresponding certificate**
immediately after a successful reload; the `check_interval_seconds` wait does
not have to elapse again. Other records keep their schedules. Issuance and
renewal still follow `renew_before_days`: a credential change does not force
reissuance of a certificate that is not yet due. If several records share the
file, all of those records are checked. Values are read by lego in a child
process; the master's environment is not changed. The watcher does not log the
contents of keys or env files.

A missing or empty env file rejects the new configuration and keeps HTTPS. Unsuitable credentials may be rejected by lego itself or the DNS API; current
certificates are kept. Fixing only the env file starts a new attempt
automatically, including for a file that was missing when the certificate was
added. If the external cause of a failure is fixed without changing files, an
immediate recheck can be requested by changing the corresponding env file's
content (for example, a comment). An ordinary reload without a credential
change keeps the next-check schedule of an already working certificate.

A pair that the current lego job is writing is temporarily excluded from file
checks. After the child process exits, the final state is considered and the
result goes through the ordinary TLS check. That prevents a reload from
intermediate writes and renewal loops. If credentials change during a job, the
new check waits for the single ACME slot to become free; completion of the old
job does not move it onto the old schedule. A configuration that uses a pair
being written also waits for the process to finish. After a record is removed,
its separate files are no longer watched if nothing else uses them.

### Encrypted private PEM keys

The shared `[tls]` table is available with `self`, `nginx`, `apache`,
`litespeed` and `caddy`:

```toml
[server]
compatibility = "nginx" # also apache, litespeed or caddy
config = "nginx.conf"  # native file of the selected adapter

[tls]
password_file = "secrets/tls-passwords.txt"
```

The certificate and encrypted key are set with the ordinary directives of the
selected server. For `self`, the paths and password can be set in the native
format:

```toml
[server]
compatibility = "self"

[http]
listen = "127.0.0.1:8443"
response = "ok\n"
http2 = true

[http.tls]
certificate = "certs/fullchain.pem"
key = "certs/private-encrypted.pem"
password_file = "secrets/tls-passwords.txt"
```

`http.tls.password_file` takes priority over the shared `tls.password_file`.
Both TOML paths are resolved from `server.prefix`, or from the TOML directory
if there is no prefix. An empty path is forbidden. In nginx,
`ssl_password_file FILE;` is supported in `http` and `server`: a server
inherits the `http` value, and its own directive replaces it. The native
directive takes priority over the shared TOML value and also works with a
direct `-c nginx.conf`. Its relative path is resolved from the main nginx
config directory, like `ssl_certificate_key`. Apache, OpenLiteSpeed and Caddy
get the password through the shared `[tls]` in TOML; commands such as Apache
`SSLPassPhraseDialog` are not executed to obtain a password.

The file contains one password per line. LF, CRLF and a last line without a
newline are accepted. Empty lines are skipped; spaces, quotes and `#` are part
of the password, not comment or env-file syntax. Passwords are tried in order
for each key: one file may hold different passwords for SNI certificates.
Encrypted PKCS#8 and traditional PEM keys readable by OpenSSL are supported.
Unencrypted keys continue to work without this setting.

Limits: a regular file up to 64 KiB, up to 64 non-empty lines, up to 1023
bytes per password; a NUL byte is forbidden. FIFOs and devices are rejected
without waiting for input. Restrict access to the file to the server account
(for example mode `0600`). Password values are not included in `-T` or
diagnostics; the temporary password buffer is cleared after the key is loaded,
and the TLS context does not keep a reference to it.

The password file is watched automatically together with the key, including
through a symlink. A wrong password, deletion, or an empty or damaged file
keeps the previous TLS contexts; fixing only the password file starts a new
attempt. For rotation you can first write the old and new passwords into the
file, then replace the encrypted key and certificate, and after a successful
reload remove the old password. The same rule applies to separate saves: the
new configuration is applied as a whole only after every TLS pair has been
checked. The master PID does not change; new connections use the new
contexts. `server.auto_reload = false` also disables password watching.

#### Separate password files for SNI certificates

For manual keys, add records to the TOML wrapper of any compatibility mode:

```toml
[[tls.certificates]]
key = "certs/example.key"
password_file = "secrets/example.pass"

[[tls.certificates]]
key = "certs/api.key"
password_file = "secrets/api.pass"
```

These records assign passwords to already configured manual keys; certificates
and virtual hosts are still set by the native config or `[http.tls]`. Both
paths are resolved from `server.prefix`, or from the TOML directory if there
is no prefix. After `.`/`..` normalisation, the `key` path must match the key
path obtained from the adapter. Symlinks are not followed when matching: give
the path used in the configuration. If several virtual hosts use one key, the
setting applies to all of them. A repeated record for the same key, an unknown
key, or empty or missing fields are configuration errors. A per-key record
takes priority over `http.tls.password_file`, nginx `ssl_password_file` and
the shared `tls.password_file`.

For Let's Encrypt certificates the password is set on the record itself:

```toml
[[acme.certificates]]
name = "main"
domain = "example.com"
email = "admin@example.com"
accept_terms = true
password_file = "secrets/example.pass"

[[acme.certificates]]
name = "api"
domain = "api.example.com"
email = "admin@example.com"
accept_terms = true
password_file = "secrets/api.pass"
```

`acme.certificates.password_file` applies only to that record's key and takes
priority over virtual-host settings and the shared `[tls]`. It is also
available on a single `[acme]` table. For managed keys use this setting, not
`[[tls.certificates]]`. If there is no per-record setting, the previous
virtual-host or shared password file is used. Neighbouring SNI records never
borrow one another's passwords.

Every password file in use is watched automatically. A content change, a path
change in TOML, and a rearrangement of records are applied through a safe
reload. A failure of any pair keeps the entire working configuration. A new
missing file continues to be watched after a rejected reload: creating it
retries the check. After a setting is successfully removed or replaced, the
old file is no longer watched if nothing else uses it. Removing a per-record
setting falls back to the shared password; that password must also fit the
key.

Without `encrypt_key`, the password file is used only by the TLS loader and
does not change DNS/ACME check schedules. Automatic encryption is enabled
separately, as described below.

#### Automatic encryption of Let's Encrypt keys

Turn on `encrypt_key = true` for the records that need it. Each such record
requires its own explicitly set `password_file`; the shared `[tls]` does not
replace this required setting. The settings work in `self`, nginx, Apache,
OpenLiteSpeed and Caddy, with HTTP-01 and DNS-01:

```toml
[[acme.certificates]]
name = "main"
domain = "example.com"
email = "admin@example.com"
accept_terms = true
encrypt_key = true
password_file = "secrets/example.pass"

[[acme.certificates]]
name = "api"
domain = "api.example.com"
email = "admin@example.com"
accept_terms = true
encrypt_key = true
password_file = "secrets/api.pass"
```

The same field is available on a single `[acme]` table. `encrypt_key` defaults
to `false`, so existing settings for loading already-encrypted keys keep their
behaviour. Password files are created by the administrator; the server does
not generate or overwrite them. Encryption uses the **first non-empty line**.
The remaining lines are used to read the previous key during rotation.
Passwords are not passed in command arguments, the environment, or lego logs.

Lego issues and renews in a separate temporary directory with mode `0700`.
The unencrypted key and lego's working data stay there for the duration of
the job; the live pair is left unchanged. After a successful client exit the
server checks the certificate chain and that the key matches, then writes
encrypted PKCS#8: PBES2, AES-256-CBC, PBKDF2-HMAC-SHA256, 200,000 iterations
and a random 16-byte salt. The key is written with mode `0600` and the
generation directory with `0700`.

Published pairs live at `STORAGE/encrypted/NAME/current/NAME.crt` and `.key`.
`NAME` is computed from the certificate names by the ordinary ACME rules.
`current` is a link to a fully written generation. After the files are written
and synced, the link is replaced atomically; only then are new TLS contexts
created and workers replaced gracefully. The master PID stays the same. A lego
failure, an unsuitable pair, an encryption or write error, a timeout, or a
password change during the job does not publish a new pair and keeps working
HTTPS. A cancelled reload also does not publish the result of its job.

On a normal exit, an error, a timeout, or a master stop, the temporary
directory is removed. On a timeout the entire job process group is stopped.
After a crash, leftovers are removed when the next job for that certificate
starts and the lock is free; a directory of a running client is not removed.
File deletion is not a guaranteed physical wipe of data on disk. ACME account
keys stay under lego's control in `STORAGE/accounts`; `encrypt_key` applies to
certificate keys.

When `encrypt_key = true` is turned on, an existing pair at
`STORAGE/certificates/NAME.crt` and `.key` is migrated automatically into the
encrypted store with that record's own `password_file`. This is a local
operation: lego and the CA are not called, the certificate is kept
byte-for-byte, and the private key stays the same. Migration works at start
and reload in every mode: `self`, nginx, Apache, LiteSpeed and Caddy,
including SAN, wildcard and separate SNI certificates. A running job from the
old configuration finishes before migration starts. If there is no old cache,
ordinary issuance runs. An incomplete pair, a symlink instead of a file, or a
damaged key is an error, not a reason to reissue the certificate.

Old files are removed only after the whole configuration has been applied:
TLS checks, listener setup and start of the new workers. A password error, a
busy port, or an error from another certificate keeps the old cache and the
working HTTPS. Until cleanup succeeds you can return to the previous
configuration with `encrypt_key = false`. After cleanup, use the encrypted
store and the password file; there is no automatic reverse export of an
unencrypted key.

Cleanup covers only the file snapshot of the selected `NAME` with extensions
`.crt`, `.key`, `.json`, `.issuer.crt`, `.pem` and `.pfx`. Files of other
certificates, accounts and lego archives are kept. Before deletion the server
rechecks the encrypted pair, the contents and the identity of the source
files. A file that changed or was replaced defers cleanup of that record;
other records may finish migration independently. Cleanup is also deferred if
an active manual TLS host still refers to the old certificate or key,
including through a file alias. Deferred cleanup is written to the log.

The `NAME.migration.json` manifest in the encrypted generation lets cleanup
continue after an error or a restart. On deletion the files are first moved
into a private `STORAGE/encrypted/NAME/cleanup` directory, rechecked and then
removed. Files left after an interruption are processed at the next successful
activation. A file that changed is moved back to its previous location if that
is free; otherwise it is kept in `cleanup` for recovery. With `auto_reload`
on, fixing the old files or removing a manual reference from the configuration
starts a retry. With it off, a SIGHUP reload is required. Deletion means
unlinking the files, with no guarantee of a physical wipe on an SSD or of
removing backups.

An already existing encrypted store takes priority: it is not overwritten by
the old cache. Without a migration manifest, old files are not removed
automatically. The first scheduled check of a migrated certificate is deferred
by `check_interval`, then renewal works as usual.

To change a password, first write the new password as the first line and the
old one as the second. With `encrypt_key = true`, a change to the watched file
or its path starts a local re-encryption of only the corresponding SNI key.
Lego and the CA are not called, even if the certificate already falls in the
renewal window. The certificate is kept byte-for-byte, the key material stays
the same, and only the encryption password changes. The mechanism is the same
for `self`, nginx, Apache, LiteSpeed and Caddy. The server does not generate
passwords on a timer and does not overwrite the password file.

After every pair has been checked, an encrypted generation is published and a
safe reload runs. The message `re-encrypted ACME key ... locally; certificate unchanged`
confirms re-encryption, and `reload complete` confirms that the configuration
was applied. Keep both lines until reload succeeds: publishing the pair can
precede a listener-setup error, while the working TLS contexts continue to
serve connections. After a successful reload the old line can be removed.
Removing spare passwords by itself does not re-encrypt the key again and does
not start an ACME check.

If the old password is removed before re-encryption, the server cannot read
the previous key: reload is rejected until the password is restored. An empty,
missing, or mid-job changed file is also not applied. A running ACME job
finishes before the local rotation. With `auto_reload = false`, changes are
applied through SIGHUP; a server start also checks whether re-encryption is
needed. `-t` only checks the configuration and does not change keys.

A password change keeps the scheduled ACME check times of every record,
including the one being rotated. Scheduled renewal works independently; a
change to `renew_before_days` or `check_interval_seconds` explicitly queues a
check of the corresponding record. A check with no changes does not rewrite
the key and does not cause a reload loop.

After a configuration is activated successfully, the server removes old
encrypted generations of each SNI certificate from `STORAGE/encrypted/NAME`.
This applies to both password rotation and renewal. `current` is kept; its
name, the pair contents and the password file are checked against the snapshot
taken when the new TLS contexts were prepared. After a failed reload, old
generations remain, including after several successive rotation attempts.
Preparing the next ACME job no longer deletes published generations.

Cleanup runs under a write lock after the new workers have started. The old
generation directory gets a `retirement.json` journal with the identities and
SHA-256 of its files, then is renamed from `gen-XXXXXX` to
`.retired-gen-XXXXXX`. Directory entries and the journal are synced to disk
before the files are deleted. After an interruption, the next successful
reload or start continues cleanup: already deleted files are skipped, and
files moved to `.unlink-N` are rechecked. The journal is deleted last. Old
generations created by a previous version are also processed if they have a
standard name and a known set of files.

Symlinks in place of directories or files are not followed. Unknown files, a
damaged journal, or a change to a file recorded in the journal defer deletion
of that generation and emit a warning; other generations and SNI records may
be cleaned independently. If an active manual TLS host still uses the old
certificate or key, including through a link, the generation is kept. Files
actually loaded at activation are also counted: retargeting a link and then
failing reload does not allow deletion of a generation still in use. Running
old workers use already loaded TLS contexts and finish connections
gracefully. Deletion is done with unlink and does not guarantee a physical
wipe on an SSD or cleanup of backups.

Deferred cleanup is retried automatically by the master process, separately
for each SNI record. Delays between attempts are 1, 2, 4, 8, 16 and then a
maximum of 30 seconds. Fixing the journal file, restoring the original file,
clearing an access error, or releasing a lock does not require SIGHUP or a
change to `config.toml`. A failing record does not block cleanup of the
others. After success, polling of that record stops; the next activation
checks old generations again. After a restart, retries are restored from the
cleanup directories and journals.

Retries also work with `server.auto_reload = false`. They do not contact the
CA, do not change certificates, passwords or workers, and do not start a
reload. They use only the successfully activated configuration and its key
snapshot. During preparation of a new configuration, cleanup is paused; a
record with a running ACME client is skipped. If a generation is still used
by a manual TLS host, a configuration that no longer refers to it must be
activated: the timer does not apply configuration changes on its own. During
retries under one active configuration, the same error is not logged again
until it changes; completion of deferred cleanup is noted with
`encrypted generation cleanup ... completed after retry`.

`-t` checks the password file even before the first issuance, does not contact
the CA, and does not migrate or delete files. Adding a new record through
reload first checks the password, then migrates the old pair or issues and
encrypts a certificate; the working configuration is applied after every pair
is ready. `server.auto_reload = false` disables file watching, but not
scheduled renewal and publication of encrypted keys.

## Native HTTP format

```toml
[server]
compatibility = "self"

[http]
listen = "127.0.0.1:8080"
response = "zhttpd\n"
http2 = false
http3 = false
max_body_size = 1_048_576
keepalive_timeout_ms = 75_000

[[http.routes]]
path = "/health"
match = "exact"
response = "ok\n"
status = 200

[[http.routes]]
path = "/assets/"
root = "public"

[[http.routes]]
path = "/api/"
proxy = "http://127.0.0.1:9001/"

[[http.routes]]
path = "/socket"
match = "exact"
websocket = true
```

| Field | Value and behaviour |
| --- | --- |
| `http.listen` | Required IP/localhost/wildcard and port, or an array of them; IPv6 as `[::1]:8080` |
| `http.server_names` | Names this server answers for; see [[#Several servers and addresses]] |
| `http.root` | Static-file root; URI `/assets/a.css` looks up `ROOT/assets/a.css` |
| `http.response` | Fallback 200 response text; incompatible with `http.root` and a prefix route `/` |
| `http.index` | Index file name; default `index.html` |
| `http.http2` | HTTP/2 over TLS and ALPN, or without TLS by prior knowledge; default false |
| `http.http3` | Extra QUIC/UDP listener on the same addresses and ports; default false |
| `http.quic_retry` | Validates the address of new HTTP/3 clients; requires `http3`; default false |
| `http.alt_svc` | `true` tells clients about HTTP/3, a string sets the header value; default false |
| `http.max_body_size` | Maximum request body size in bytes; default 1048576; 0 removes the limit |
| `http.keepalive_timeout_ms` | Keep-alive and idle WebSocket timeout; default 75000 |
| `routes.path` | Required path, starting with `/` |
| `routes.match` | `prefix` by default or `exact`; exact wins, then the longest prefix |
| `routes.status` | 200–599, only with `response`; default 200 |
| `routes.proxy` | `http://` or `https://` URL, or `host:port`; the certificate of an `https://` upstream is always checked |
| `routes.proxy_ca` | File of the certificates trusted for this `https://` upstream; default the system's |
| `routes.upstream_keepalive` | Idle connections that each worker keeps to this upstream; default 32 for `proxy` and 0 for `fastcgi` |

Each route has **exactly one** action: `response`, `root`, `proxy`,
`websocket=true`, `fastcgi` or `wsgi`. Unknown fields and repeated routes of
the same kind are errors. Without `root`/`response` and a fallback prefix `/`,
the response is 404.

### Several servers and addresses

`[http]` describes one server. Each `[[http.servers]]` adds another one, with its
own addresses, names, content, `[http.servers.tls]` and `[[http.servers.routes]]`:

```toml
[http]
listen = ["0.0.0.0:443", "[::]:443"]
server_names = ["example.com", "www.example.com"]
root = "public"
http2 = true
http3 = true
alt_svc = true

[http.tls]
certificate = "certs/example.pem"
key = "certs/example.key"

[[http.servers]]
listen = ["0.0.0.0:443", "[::]:443"]
server_names = ["*.example.org"]

[http.servers.tls]
certificate = "certs/org.pem"
key = "certs/org.key"

[[http.servers.routes]]
path = "/"
proxy = "http://127.0.0.1:9001/"

[[http.servers]]
listen = ["0.0.0.0:80", "[::]:80"]

[[http.servers.routes]]
path = "/"
status = 301
response = "https://example.com/"
```

- **Tables.** `[http.servers.tls]` and `[[http.servers.routes]]` belong to the
  `[[http.servers]]` above them.
- **Common settings.** A server takes what it does not set itself from `[http]`:
  `index`, `http2`, `http3`, `quic_retry`, `alt_svc`, `max_body_size`, the timeouts and the
  [[http-application#Native TOML settings|policies]], including JWT and CORS.
  Addresses, names, content, `health_path` and certificates are never inherited. A
  server without a certificate ignores inherited `http2`, `http3`, `quic_retry` and `alt_svc`.
- **`[http]` without `listen`** is no server and holds only these common settings.
- **Names.** `server_names` takes host names and `*.example.com`, which stands for all
  subdomains but not for `example.com`. An exact name wins, then the longest
  wildcard. TLS clients get the certificate of the server they name in SNI.
- **Default.** Requests for any other name go to the server without `server_names`
  on that address, or else to the first one in the file. An address can have only
  one server without names, and a name only one server.
- **Addresses.** Servers may share an address if all of them have TLS there or none
  has. A port is used either on all addresses (`0.0.0.0`) or on single ones, not both.
  IPv4 and IPv6 are separate.

A reload adds, changes and removes servers and addresses like every other setting.

### TLS, HTTP/2 and HTTP/3

```toml
[http]
listen = "0.0.0.0:8443"
response = "secure\n"
http2 = true
http3 = true

[http.tls]
certificate = "certs/fullchain.pem"
key = "certs/key.pem"
```

Both TLS paths are required together. HTTP/2 and HTTP/3 require a
`mise run build` binary, and HTTP/3 requires TLS. A server without a certificate that
sets `http2 = true` itself serves clients that start with HTTP/2 directly (prior
knowledge). `quic_retry = true` validates the address of new HTTP/3 clients. See
[[http2-http3]] for both, WebSocket over HTTP/2 and HTTP/3, and what is left out.

Browsers find HTTP/3 through the `Alt-Svc` header. `alt_svc = true` adds
`Alt-Svc: h3=":PORT"; ma=86400` to every response, with the port the client
reached. When clients see another port than the server, for example behind a port
mapping, write the value yourself: `alt_svc = 'h3=":443"; ma=86400'`. Without
`alt_svc` an HTTP/3 client has to know the address.

### FastCGI and WSGI

```toml
[[http.routes]]
path = "/php/"
fastcgi = "127.0.0.1:9000"

[[http.routes]]
path = "/app/"
wsgi = "127.0.0.1:9002"
```

`fastcgi` and `wsgi` take `host:port` or `unix:PATH`; a relative path is resolved
like the other paths of the file.

FastCGI v1, Responder role: the request body is buffered within `max_body_size`, and the response is
streamed. PARAMS, STDIN, STDOUT, STDERR (drained, not turned into the
response), END_REQUEST, CGI `Status`, Content-Type and Content-Length are
supported. A connection or protocol error yields 502, a timeout 504; after the
response has started the connection is closed. Multiplexing is not implemented.

By default each request has its own connection. `upstream_keepalive` (in nginx
files `fastcgi_keep_conn on`) reuses FastCGI connections one request after another.
PHP-FPM and similar managers bind a process to every open connection, idle ones
too, so keep the number of processes above `upstream_keepalive` times the number of
workers. The bundled WSGI gateway always gets a connection per request.

`SCRIPT_FILENAME` is built from `http.root` and the normalised URI. A Proxy
header is not turned into HTTP_PROXY. For WSGI, SCRIPT_NAME is empty and
PATH_INFO contains the full request path, including `/app/`: the prefix is not
stripped.

The Python gateway runs as a separate process and uses the standard
`wsgiref.handlers.BaseCGIHandler` for PEP 3333. To run the example:

```sh
mise run wsgi -- --port 9002 --app-dir examples/wsgi --app app:application
```

The gateway process is started by the operator or a process manager. The
gateway serves up to 32 requests at once, allows a body of up to 16 MiB and
parameters of up to 128 KiB, and supports `start_response`, `write`,
iterators, `close` and exception handling. It is intended for a trusted local
FastCGI connection.

## Logging

```toml
[logging]
access = "logs/access.log" # also stdout, stderr, off
format = "json"            # combined, common, json
error = "stderr"
level = "warn"             # emerg, alert, crit, error/err, warn, notice, info, debug
```

Log directories must already exist. Files are opened with O_APPEND; a USR1
signal reopens worker logs after an external rotation. `logging.access`
replaces access logs in every imported location. `logging.error` and
`logging.level` set the shared log and its threshold; separate adapter
server/location error logs take priority. `server.error_log` is supported as
an earlier form of the shared path; `[logging].error` is stronger.

JSON is a stable zhttpd schema: `time`, `remote_addr`, `method`, `uri`,
`protocol`, `status` (number), `bytes` (number), `duration` (seconds). Errors
use zhttpd's shared text format. Details of imported logs are in
[[compatibility]].

## Automatic Let's Encrypt

```toml
[server]
compatibility = "self"

[http]
listen = "0.0.0.0:443"
response = "secure\n"
http2 = true
http3 = true

[acme]
domain = "example.com"
email = "admin@example.com"
accept_terms = true
storage = ".acme"
# Issuance can first be checked through staging:
# directory = "https://acme-staging-v02.api.letsencrypt.org/directory"
# client = "lego"
# http_port = 80
# renew_before_days = 30
# check_interval_seconds = 43200
```

lego 5.6.0 from mise is used. A first start without a certificate issues one
before HTTPS is opened. The master then checks for renewal every 12 hours and
reloads the workers when the certificate changes. After a renewal error the
current TLS configuration keeps working, and the next attempt is no later than
an hour. In `self`, `[http]` uses ACME certificates by itself, unless
`[http.tls]` says `acme = false`. A server from `[[http.servers]]` asks for them
with `acme = true` in its `[http.servers.tls]`, so one file can also hold servers
with their own certificates or without TLS.
`operation_timeout_seconds` limits an ACME job (default 600 seconds).
`-t` does not issue certificates; if they already exist, it checks that they
load. Before the first issuance, the check skips only loading the managed
certificate; TLS options and manual certificates of other virtual hosts are
always checked.

HTTP-01 and DNS-01 work in every mode: `self`, `nginx`, `apache`,
`litespeed`, `caddy`. `domain = "example.com"` is the kept short form for one
name. For several names, set a single-line array
`domains = ["example.com", "www.example.com", "other.net"]`; `domain` and
`domains` cannot be set together. Every name in `[acme]` goes into **one SAN
certificate**. For separate certificates use `[[acme.certificates]]`,
described below. An empty list, case-insensitive duplicates and invalid DNS
names are rejected. IDN names are given in ASCII/Punycode; a trailing dot is
not allowed.

The default is `challenge = "http-01"`. Each name must resolve to the server,
and inbound TCP 80 must be reachable by lego. That port is reserved: zhttpd
cannot listen on it at the same time. `http_port` changes lego's local port;
with a non-standard port the operator forwards public TCP 80 to it. Binding
privileges for ports are configured by the operator. An HTTPS directory is
required.

`[acme]` is incompatible with manual `[http.tls]` paths. The certificate and
key are stored in `STORAGE/certificates/NAME.crt` and `.key`; the account is
in the same storage. For one name, NAME equals the domain (`*` is replaced
with `_`); for several names it is `san-` plus the SHA-256 of the sorted
normalised names, each with a trailing `\n`. Reordering names keeps the cache;
changing the set creates a separate certificate so a start does not reuse old
SANs. Old files are not deleted automatically. Changing the name set and
adding or removing certificates is applied with `SIGHUP` or `-s reload`
without restarting the master. Missing certificates are issued in the
background before the configuration is switched; details are below. Start the
server with `mise exec -- …` or give the full path of `acme.client`. A real
issuance requires an explicit `accept_terms=true`.

### Wildcard certificates and DNS-01

```toml
[acme]
domains = ["example.com", "*.example.com", "api.other.net"]
email = "admin@example.com"
accept_terms = true
challenge = "dns-01"
dns_provider = "cloudflare"
storage = ".acme"
# directory = "https://acme-staging-v02.api.letsencrypt.org/directory"
# dns_resolvers = ["1.1.1.1:53", "8.8.8.8:53"]
# operation_timeout_seconds = 600
```

A wildcard requires DNS-01. `*.example.com` covers `www.example.com`, but not
`example.com` and not `a.b.example.com`; add the apex as a separate entry if
it is also needed. DNS-01 does not open or reserve an HTTP port: `http_port`
is unused in this mode. lego creates `_acme-challenge` TXT records, waits for
DNS propagation, then deletes the records. Challenge behaviour is described in
[the Let's Encrypt documentation](https://letsencrypt.org/docs/challenge-types/#dns-01-challenge).

`dns_provider` is the automatic-provider code from the installed lego;
interactive `manual` is forbidden. One provider serves the whole SAN set: its
credentials must allow changes in every required DNS zone. The provider list
and required variables:

```sh
mise exec -- lego dnshelp
mise exec -- lego dnshelp --code cloudflare
```

Secrets are passed in the zhttpd process environment inherited by lego, or
through a certificate's `dns_env_file`. Only the file path is written in TOML,
and only the path is passed in the command arguments. For Cloudflare, for
example, set `CF_DNS_API_TOKEN_FILE=/absolute/private/cloudflare-token`; the
file contents are a token with Zone:Read and DNS:Edit for the required zones.
`CF_DNS_API_TOKEN` is also supported. See
[Cloudflare in lego](https://go-acme.github.io/lego/dns/cloudflare/) and
[other providers](https://go-acme.github.io/lego/dns/).

`dns_resolvers` is an optional single-line array of recursive DNS addresses
(for example `host:port` or `[IPv6]:port`); by default lego uses the system
resolvers. Propagation timeout and polling intervals are set by the chosen
provider's variables. `operation_timeout_seconds` must account for every name
and the DNS wait. The extra `dns_propagation_wait_seconds` setting defaults to
0: lego checks propagation. A positive value **replaces lego's checks with a
fixed wait**; the CA still checks the TXT record. Use this only when you
intentionally disable the preliminary DNS checks, for example on a local test
stand. The value must be less than `operation_timeout_seconds`. DNS settings
are rejected with `http-01`. `-t` checks syntax but does not contact the
provider API or check its credentials; provider errors show up at issuance.

### Separate certificates and SNI

`[[acme.certificates]]` works in `self`, nginx, Apache, OpenLiteSpeed and
Caddy. Each record describes an independent certificate: its own SAN set, DNS
provider, credentials, ACME directory, storage and renewal schedule. For
example:

```toml
[server]
compatibility = "nginx"
config = "nginx.conf"

[[acme.certificates]]
name = "main"
domains = ["example.com", "*.example.com"]
email = "admin@example.com"
accept_terms = true
challenge = "dns-01"
dns_provider = "cloudflare"
dns_env_file = "secrets/cloudflare.env"
storage = ".acme"

[[acme.certificates]]
name = "other"
domains = ["other.net"]
email = "admin@example.com"
accept_terms = true
challenge = "dns-01"
dns_provider = "route53"
dns_env_file = "secrets/route53.env"
storage = ".acme"
```

Each record requires a unique `name` (ASCII letters, digits, `_`, `-`),
`domain` or `domains`, a contact email and `accept_terms=true`. The remaining
fields have the same defaults as `[acme]`. Settings are not inherited between
records. The older `[acme]` table is still supported; its settings cannot be
mixed with `[[acme.certificates]]`. The module is still disabled with
`modules.acme=false`.

SNI selects a certificate among those assigned to the virtual host: an exact
SAN name takes priority over a wildcard regardless of record order. You can
therefore add a separate certificate for `api.example.com` and leave
`*.example.com` for the remaining subdomains. The same SAN name in two
certificates is forbidden; `*.example.com` and `api.example.com` are different
names and are allowed. The one-label wildcard rule still applies.

Names of one virtual host can be served by different certificates: for
example, nginx `server_name example.com *.example.com other.net;`. HTTP routes
stay shared; the certificate is chosen during the TLS handshake. Separate
virtual hosts on one socket are also supported. Every alias of a managed host
must be covered by the union of its certificates. Manual certificates of
unrelated virtual hosts are kept. In `self`, every record is assigned to a
server without `server_names`; a server with names gets the records that match
them. Without SNI, or for an unknown name, the first
certificate assigned to the virtual host is used as the default; changing the
order can change this fallback. SNI selection applies to TLS for HTTP/1.1,
HTTP/2 and HTTP/3.

`dns_env_file` is an optional path to a dotenv file, relative to the
configuration root, like `storage`. It is also supported on the older `[acme]`
with DNS-01. The file must be reachable, non-empty and no larger than 1 MiB.
`-t` checks that the file is reachable without contacting the DNS API; lego
parses it when the job starts. A missing file is an error; there is no
fallback to the shared environment. In lego 5.6.0, dotenv values override
same-named environment variables only in the child process; the remaining
variables are inherited. That allows both different providers and different
accounts of one provider. Each job rereads its own file. The format is
described in [the lego documentation](https://go-acme.github.io/lego/dns/#dotenv-file).

Example `cloudflare.env`:

```dotenv
CF_DNS_API_TOKEN=YOUR_CLOUDFLARE_TOKEN
```

Example `route53.env`:

```dotenv
AWS_ACCESS_KEY_ID=YOUR_ACCESS_KEY_ID
AWS_SECRET_ACCESS_KEY=YOUR_SECRET_ACCESS_KEY
AWS_REGION=us-east-1
```

Permissions and alternative authorization methods are described for
[Cloudflare](https://go-acme.github.io/lego/dns/cloudflare/) and
[Route 53](https://go-acme.github.io/lego/dns/route53/).
Keep real env files out of git, with access only for the server user. Each SAN
set needs access to all of its DNS zones through the chosen provider. HTTP-01
and DNS-01 can be mixed across records; DNS fields are allowed only on
DNS-01.

On first start, missing certificates are issued sequentially before HTTPS is
opened. A failure of the initial issuance aborts the start. After that, each
certificate has its own check schedule, retry and `operation_timeout_seconds`.
Only one lego job runs at a time: that lets a shared HTTP-01 port and storage
be used without conflicts. After a failed job finishes or times out, the queue
continues; working TLS certificates are kept and other certificates are
renewed. Updating a certificate reloads the workers while keeping the
schedules of the other jobs. Reordering records on SIGHUP does not change
which running job a record belongs to. Adding SANs and new certificates is
supported through reload, including initial issuance of missing files.

`name` is used in diagnostics, and certificate paths are still determined by
the SAN set and `storage`; renaming a record does not cause reissuance.
Complete configs for all five modes:
[examples/acme/sni](../examples/acme/sni/README.md).

### Adding and removing certificates with reload

This works the same in `self`, `nginx`, `apache`, `litespeed` and `caddy`, for
a single `[acme]` table and a `[[acme.certificates]]` list, and for HTTP-01
and DNS-01.

With `server.auto_reload` on, saving these files automatically starts the
process below; there is no need to send a signal by hand.

1. Update the certificate records in `config.toml`. In a compatibility mode,
   also change the names/virtual hosts in the server's native config. Every
   HTTPS host must remain covered by a certificate or have manual TLS paths.
2. If automatic watching is off, check the configuration and send reload:

   ```sh
   mise exec -- zig-out/bin/zhttpd -c /path/to/config.toml -t
   mise exec -- zig-out/bin/zhttpd -c /path/to/config.toml -s reload
   ```

   A configured `[server] pid` is required; alternatively,
   `kill -HUP <master-pid>`. The `-t` check does not issue certificates and
   allows new managed files to be missing.
3. Watch the master log: `issuing reload ACME certificate` means issuance,
   `reload complete` means the new configuration is in service. The
   `-s reload` command only sends the signal; a successful exit does not mean
   issuance has finished.

The master keeps the current configuration and serves requests while lego
issues the missing certificates sequentially, with each record's DNS provider
and env file. New workers start after **every** certificate is ready and
TLS/listening sockets have been checked; previous workers finish gracefully.
New connections use the updated SNI and routes. Already open connections may
finish with the previous certificate.

On a configuration error, an issuance error, or `operation_timeout_seconds`,
the working configuration is kept in full, including records proposed for
removal. Fix the cause and repeat the reload. Automatic renewal of working
certificates continues; it does not apply rejected changes from disk. A later
reload replaces the pending configuration. An already started stale job may
finish issuance and DNS cleanup, but will not enable its configuration. The
next issuance waits for the single ACME slot to become free.

Removing a record takes it out of SNI and the renewal queue after a successful
reload. Files, ACME accounts and issued certificates are not deleted or
revoked; adding the record again may use the cache. Changing SANs creates a
new cache key, so issuance may be required, including when some names are
removed. The HTTP-01 port must be free in both the new and the still-working
configuration: reload cannot take a port that previous workers are still
serving.

### ACME with another server's configuration

The same `[acme]` section works with every adapter:

```toml
[server]
compatibility = "nginx" # apache, litespeed or caddy
config = "nginx.conf"  # path to the native config of the selected format

[acme]
domain = "example.com"
email = "admin@example.com"
accept_terms = true
storage = ".acme"
```

In the native config, set **HTTPS** and the names from `acme.domains` (or
`acme.domain`):

| Mode | Virtual-host selection |
| --- | --- |
| nginx | `listen 443 ssl;` and `server_name example.com;` |
| Apache | `Listen 443`, `<VirtualHost *:443>`, `SSLEngine on`, `ServerName example.com` |
| OpenLiteSpeed | a `listener` with `secure 1` and `map site example.com` |
| Caddy | site `https://example.com` (or `example.com`) |

Manual certificate paths can be omitted. After import, ACME assigns its
certificate/key to matching HTTPS hosts; if those hosts already have manual
paths, `[acme]` takes priority. Configs on disk are not rewritten. Other hosts
keep their TLS settings and certificates, including hosts on the same socket.
Matching is case-insensitive. An exact host can also be covered by a wildcard
certificate. A wildcard host `*.example.com` requires the same wildcard in the
SAN. For nginx use `server_name example.com *.example.com;`, for Apache
`ServerName example.com` and `ServerAlias *.example.com`, for OpenLiteSpeed
`map site example.com,*.example.com`, and for Caddy
`https://example.com, https://*.example.com { … }`.

Every name of the selected virtual host must be covered by the SANs of the
assigned certificates: partially covered aliases are an error. Regex, a
trailing wildcard (`www.*`) and the nginx shorthand `.example.com` are not
used to assign an ACME certificate; give exact names and `*.example.com`
explicitly. Names from native configs are not added to the SAN automatically.
In `self`, a server without `server_names` gets the whole set. `[acme]`
sets one certificate for several virtual hosts; `[[acme.certificates]]` sets
separate certificates selected through SNI.

A missing matching HTTPS host, `ssl_reject_handshake on` on the selected host,
or a conflict with the HTTP-01 port is a configuration error. Plain HTTP
listeners are not turned into HTTPS automatically. In Caddy, `[acme]` also
applies to imported Caddyfile files. Without `[acme]`, HTTPS still requires
manual certificates. A direct `-c nginx.conf` start does not enable ACME: use
the TOML wrapper for automatic issuance.

Complete examples: [examples/acme](../examples/acme/README.md).

## Syntax

A strict application subset of TOML is supported: the listed tables,
`[[http.routes]]`, `[[acme.certificates]]`, `[[tls.certificates]]`,
single-line strings in single or double quotes, escapes and Unicode in basic
strings, booleans, non-negative decimal integers with `_`, single-line string
arrays for `domains` and `dns_resolvers` in ACME settings, and comments.
Arbitrary or multiline arrays, inline tables, dates, floats, multiline
strings and quoted keys are not supported. Unknown or repeated tables and
keys are rejected. The TOML size is limited to 1 MiB.

## Load-aware balancing

The optional `[load_balancer]` table enables the independent module that
exchanges worker metrics through a shared directory, selects a less loaded
instance, and issues one-hop HTTP 307 redirects. It is available in every
TOML compatibility mode. The full schema, a two-node example and the limits
are in [[load-balancing|load-aware balancing]].

To synchronize through Raft, set `publish_backend` (the local inbox)
separately from `backend` (the committed view). The [[raft|Raft module]]
replicates metrics, configuration documents and cluster membership.

## Native HTTP application policies

See [[http-application|Native HTTP applications and server policies]] for method routes,
JWT, CORS, rate limiting, gzip, JSON errors, health checks and the embeddable Zig API.
