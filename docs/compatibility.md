---
title: Configuration adapters
tags:
  - zhttpd
  - reference
---

# Configuration adapters

[Documentation index](../README.md#documentation)

The adapters read native settings and build the shared HTTP model. They do not
run nginx, Apache, OpenLiteSpeed or Caddy, and they do not load those servers'
plugins. There is no claim of complete directive-for-directive compatibility.
Apache, OpenLiteSpeed and Caddy reject unsupported directives. nginx keeps its
historical warning mode; `--strict` turns unknown or ignored nginx directives
into errors.

The unit tests in `src/apache.zig`, `src/caddy.zig` and `src/litespeed.zig`
(`mise run test`) load one supported configuration per adapter and check that
an unsupported directive fails the load with a diagnostic naming the
directive, file and line (fixtures in `tests/fixtures/adapters`). There is no
switch: rejection is always on for these three adapters. `tests/config_e2e.py`
still covers serving through each adapter end to end.

## nginx

Supported coverage includes the existing routing, static files, proxy, access
rules, `auth_basic`, `limit_req`, `gzip`, `user`, rewrite, include, HTTP/2, QUIC
listeners and TLS. The full table is `zhttpd --directives`.
`auth_request` and `ssl_verify_client` are errors even without `--strict`, because the
server would be open without them. Limits of each:
[[nginx-configuration#Access control]] and the sections after it.
Upstreams: weights, backups, failure limits, connection reuse, `https://` with
certificate checks and Unix sockets, described in
[[nginx-configuration#HTTP reverse proxy]].
`fastcgi_pass` with `HOST:PORT`, `unix:PATH` or an upstream name,
`fastcgi_param NAME VALUE [if_not_empty]`, `fastcgi_index`, `fastcgi_read_timeout`,
`fastcgi_keep_conn` and `fastcgi_intercept_errors` go through the shared FastCGI
module. `fastcgi_split_path_info` leaves the location with a safe 502 response and
a warning.

Logging: `log_format`, `access_log`, `error_log`; http/server/location
inheritance; multiple access files, error levels, `escape=default|json|none`,
and USR1. Conditional, buffered, compressed and syslog access logs are
rejected.

```nginx
error_log stderr warn;
events {}
http {
    log_format api escape=json '{"uri":"$request_uri","status":$status}';
    server {
        listen 8080;
        access_log /dev/stdout api;
        location / { return 200 "nginx adapter\n"; }
    }
}
```

## Apache HTTP Server

Supported coverage includes ServerRoot, Listen, VirtualHost, ServerName/Alias,
DocumentRoot, DirectoryIndex, limited Directory/Location, Require all/ip,
Options Indexes and FollowSymLinks, AllowOverride None, body and keep-alive
limits, SSL and Protocols, Include/IncludeOptional, ProxyPass with a single
HTTP upstream, and Alias.
`Directory` accepts `/` or DocumentRoot. `.htaccess`, authorization modules,
RewriteRule and other arbitrary Apache modules are not executed.

Logging: `LogFormat FORMAT NICKNAME`, `CustomLog FILE FORMAT|NICKNAME`,
`TransferLog FILE`, `ErrorLog FILE`, `LogLevel LEVEL`. The common and combined
formats are available without a declaration. Supported custom-format fields:
`%a`, `%h`, `%l`, `%u`, `%t`, `%r`, `%s`, `%>s`, `%b`, `%B`, `%m`, `%U`, `%H`,
`%v`, `%V`, `%p`, `%{Header}i`, `%{Header}o`, `%%`.
Conditional fields/logs, pipes, syslog and unknown fields are rejected. `%h`
does not perform a DNS lookup; `%l` and `%u` are `-` (authentication is not
implemented). Values are escaped with zhttpd's shared safe text format; this is
not a byte-for-byte copy of Apache output. `%b` and `%B` print a numeric size,
including 0.

```apache
Listen 127.0.0.1:8080
DocumentRoot "site"
LogFormat "%h %>s %r" requests
CustomLog /dev/stdout requests
ErrorLog /dev/stderr
LogLevel warn
<Directory "site">
    Require all granted
</Directory>
```

## OpenLiteSpeed

The native `httpd_config.conf` is accepted: virtualhost/vhRoot/configFile,
listener/address/secure/map and separate vhost files. Those files support
docRoot, vhDomain/vhAliases, indexFiles/autoIndex, static contexts, vhssl and
TLS 1.2/1.3. `$SERVER_ROOT` and `$VH_ROOT` work. Enterprise configs written in
Apache syntax must be imported with `compatibility = "apache"`.

`accesslog PATH { useServer 0; logFormat … }` and
`errorlog PATH { useServer 0; logLevel … }` are supported at the server and
vhost levels. In a real file the fields are separated by newlines, not `;`.
`useServer 1` keeps the inherited settings. logFormat fields match the Apache
set above. Built-in rotation, compressArchive, keepDays, rollingSize and
extended logHeaders are not emulated and cause an error.

## Caddy

A Caddyfile is accepted: site blocks, `http://` / `https://`, root, file_server
(browse/index), respond, redir, a single reverse_proxy (http or https), literal header, handle
with an exact path or a trailing `*`, and file imports. TLS requires an explicit
cert/key pair or an HTTPS site that matches `[acme].domains` (or `domain`) in
the TOML wrapper.
Caddy JSON, the Caddy API, placeholders, arbitrary matchers/plugins and Caddy's
own automatic HTTPS are not supported. zhttpd's shared ACME module works in
every mode through `[acme]` in TOML, including a Caddyfile and its imports.

Logging: site `log` with `output stdout|stderr|file PATH` and `format json`.
Entries use the **zhttpd JSON schema** described in
[[configuration#Logging|configuration.md]], not Caddy's full structure.
Rotation parameters, filters, log_append, console formats and network writers
are rejected.

```caddyfile
http://localhost:8080 {
    root * site
    file_server
    log {
        output stdout
        format json
    }
}
```

Upstream format references:
[Apache logs](https://httpd.apache.org/docs/2.4/mod/mod_log_config.html),
[OpenLiteSpeed logs](https://docs.openlitespeed.org/config/logs/),
[Caddy log](https://caddyserver.com/docs/caddyfile/directives/log).

## Shared automatic ACME

For any adapter, `[acme]` or `[[acme.certificates]]` in `config.toml` enables
issuance and renewal through Let's Encrypt/lego. HTTP-01 supports several
domains; DNS-01 also supports wildcards. Set an HTTPS listener and the managed
domain names in the native format; manual certificate/key paths can be omitted.
A shared SAN certificate or separate SNI certificates are assigned to matching
hosts. One virtual host can use several certificates; an exact name takes
priority over a wildcard. Each record has its own DNS provider, `dns_env_file`
and renewal schedule. Every alias must be covered by one of the assigned
certificates. Other virtual hosts keep their own certificates. Examples and
priority rules are in [[configuration#Automatic Let's Encrypt|ACME configuration]].

### ACME and reload

In every compatibility mode, changes to Let's Encrypt domains, SANs and
separate certificates are applied with `SIGHUP` / `-s reload` without restarting
the master. Update the TOML and the native virtual hosts together. Until new
certificates have been issued, the previous configuration stays in service; a
failure keeps it in full. Removed records leave SNI and renewal, but their
files remain in the cache. Application order, repeated reloads and HTTP-01
limits are in [[configuration#Adding and removing certificates with reload|the configuration guide]].

### Automatic application of changes

`server.auto_reload` is on by default: changes to the TOML, the main native
config, nginx/Apache includes, OpenLiteSpeed configFile and Caddy imports
trigger a safe reload. Adding or removing glob matches is also watched. Starting
directly from a native file is supported. A failure keeps the working
configuration; fixing the configuration file starts the next attempt.
See [[configuration#Automatic reload|watch settings]].

Manual TLS certificates/keys, password files, every ACME SNI pair and
`dns_env_file` belong to the same watch list. A new pair is validated before
workers are switched; a failure keeps the working HTTPS. A change to a DNS env
file starts a check of only the related certificates and leaves the schedules
of the other records alone.
See [[configuration#Certificates, keys and DNS credentials|TLS and credential rotation]].

### Passwords for encrypted PEM keys

The shared `[tls] password_file` in `config.toml` is supported in all five
modes. In `self` it can be overridden with `[http.tls] password_file`; in nginx,
with `ssl_password_file` in `http`/`server`, including a direct native file.
Apache, OpenLiteSpeed and Caddy use the TOML wrapper. The file may contain
several passwords for different SNI keys, one per line. Changing it triggers a
safe reload; a wrong password keeps working HTTPS.
See [[configuration#Encrypted private PEM keys|format, priority and rotation]].

Per-key files for manual SNI keys are set with `[[tls.certificates]]`
(`key`, `password_file`); for Let's Encrypt, with `password_file` inside
`[[acme.certificates]]`. Both forms work in all five modes and take priority
over the shared password. Reordering records does not change the binding; a
failure of any pair keeps the working configuration. The files in use are
watched automatically.

`encrypt_key = true` and a dedicated `password_file` in `[acme]` /
`[[acme.certificates]]` turn on automatic key encryption at issuance and
renewal in every mode. Lego runs in a temporary directory, then the verified
pair is published atomically; a failure keeps the previous files and TLS.
Changing a per-record password file re-encrypts that key locally, without
calling lego or issuing a new certificate, then performs a safe reload. The
new password is written as the first line and the old one is kept as the
second until reload succeeds. After a successful reload, old encrypted
generations are removed from the journal; an interrupted cleanup continues at
the next successful activation. Deferred operations are retried automatically
with a delay of up to 30 seconds without a manual reload, including when
`auto_reload = false`. A failure of one record does not block the others. The
current generation and generations with active manual TLS references are kept.
The mechanism is the same in all five modes and is independent for each SNI
record. An existing unencrypted cache is migrated locally without lego or
reissuance. Source files of the selected record are removed after the
configuration is activated successfully; reload errors, files that changed,
and active manual TLS references defer cleanup. Migration and recovery of an
interrupted cleanup are the same in all five modes.
See [[configuration#Automatic encryption of Let's Encrypt keys|encryption settings]].
