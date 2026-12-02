# Separate certificates through SNI

The five TOML examples use one listener and two certificates:
`main` for `example.com` and `*.example.com` through Cloudflare, and
`other` for `other.net` through Route 53. The native configs show several
names of one virtual host with different certificates.

Replace the domains, emails and DNS providers. Copy `cloudflare.env.example`
to `cloudflare.env` and `route53.env.example` to `route53.env`, then fill in
your credentials. Those `.env` files are gitignored. Restrict read access to
the server account. If both domains use one provider, set its code on both
records and use separate env files when the accounts differ.

The examples include staging and `accept_terms=false` on each record. After
setup, change both values to `true`; for production, remove the staging
directory from both records.

```sh
mise run build
mise exec -- zig-out/bin/zhttpd -t -c examples/acme/sni/nginx.toml
mise exec -- zig-out/bin/zhttpd -c examples/acme/sni/nginx.toml
```

For another mode, pick the matching TOML. All examples listen on 443; run one
at a time. DNS-01 does not need inbound TCP 80. Certificate updates run
independently and sequentially; a failed renewal of one certificate keeps the
working TLS and does not disable the others.

[Settings, SNI priority and reload rules](../../../docs/configuration.md#separate-certificates-and-sni).
