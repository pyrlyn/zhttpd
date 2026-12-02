# ACME in every compatibility mode

Pick `self.toml`, `nginx.toml`, `apache.toml`, `litespeed.toml` or
`caddy.toml`. Replace `example.com` and the email in the chosen TOML and the
matching native config with your domain and contact. For OpenLiteSpeed the
domain is set in the map line of `httpd_config.conf`.

The examples use Let's Encrypt **staging** and `accept_terms=false`, so a
launch without setup does not issue certificates. After configuration, set
`accept_terms=true` explicitly; for a trusted public certificate, remove the
staging `directory`. The domain must resolve to this server; TCP 80 is needed
for HTTP-01 and TCP 443 for HTTPS. Port 80 is reserved for lego.

```sh
mise run build
mise exec -- zig-out/bin/zhttpd -t -c examples/acme/nginx.toml
mise exec -- zig-out/bin/zhttpd -c examples/acme/nginx.toml
```

All examples listen on the same port: run one at a time. Certificates for each
example are stored in a separate `.acme-MODE` directory. Neighbouring virtual
hosts may use their own manual certificates; ACME manages the matching hosts.

## Several domains and wildcards via DNS-01

`dns01/` has separate `self.toml`, `nginx.toml`, `apache.toml`,
`litespeed.toml` and `caddy.toml` files with a `domains` array and matching
native configs. Each issues one certificate for `example.com`, `*.example.com`
and `other.net`. Replace every name, email and `dns_provider` with your
values, and set `accept_terms=true`. Staging is left enabled.

For Cloudflare, pass `CF_DNS_API_TOKEN_FILE` in the environment — an absolute
path to a token file with DNS:Edit and Zone:Read for both zones. Variable
names for other providers are shown by
`mise exec -- lego dnshelp --code PROVIDER`.
Do not write secrets into the repository TOML.

```sh
mise exec -- zig-out/bin/zhttpd -t -c examples/acme/dns01/nginx.toml
mise exec -- zig-out/bin/zhttpd -c examples/acme/dns01/nginx.toml
```

DNS-01 does not need inbound TCP 80. A wildcard covers one label:
`www.example.com`, but not the apex and not `a.b.example.com`. The apex is
included in the examples separately. Fields and virtual-host selection rules
are in [the configuration guide](../../docs/configuration.md#wildcard-certificates-and-dns-01).

## Separate certificates with different DNS providers

[sni/](sni/README.md) has five complete `[[acme.certificates]]` examples:
Cloudflare for the first SAN set, Route 53 for the second, separate env files,
a shared listener and certificate selection through SNI. The older examples
above still use a single SAN certificate.
