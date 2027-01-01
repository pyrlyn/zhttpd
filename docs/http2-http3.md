---
title: HTTP/2 and HTTP/3
tags:
  - zhttpd
  - guide
---

# HTTP/2 and HTTP/3

[Documentation index](../README.md#documentation)

```nginx
http {
    http2 on;
    server {
        listen 8443 ssl;        # HTTP/1.1 and HTTP/2 over TCP, selected by ALPN
        listen 8443 quic;       # HTTP/3 over UDP on the same port
        server_name localhost;
        ssl_certificate cert.pem;
        ssl_certificate_key key.pem;
        add_header Alt-Svc 'h3=":8443"; ma=86400' always;
        location / { return 200 "$server_protocol\n"; }
    }
}
```

`http2` defaults to `off`; `http3` defaults to `on` for QUIC listeners.
Both inherit from `http` into `server`. Legacy `listen ... ssl http2` is also
accepted. QUIC requires
TLS 1.3. Use `Alt-Svc` as above to advertise HTTP/3 to browsers; UDP must be
reachable. The native format has `alt_svc = true` for this, see
[[configuration#TLS, HTTP/2 and HTTP/3]]. Protocol settings fail configuration validation when the binary
was built without their dependencies.

The default `zig build` remains an HTTP/1.x build without external libraries.
For a manual modern-protocol build:

```bash
mise exec -- zig build -Dtls=true -Dhttp=true \
  -Dopenssl="$PWD/deps/openssl-install" -Dhttp-deps="$PWD/deps/http-install"
```

The transport feeds existing handlers through bounded memory buffers, without
internal sockets. HTTP/2 uses 64 KiB request input and 32 KiB response output per
stream, with up to 32 concurrent request streams per connection. HTTP/3 request
bodies are read straight from QUIC stream buffers; response bodies and file
ranges (via `pread`) are written straight into them, bounded by a 64 KiB send
buffer per stream and up to 128 concurrent request streams per connection.
Stream handlers count toward `worker_connections`. Ready codec work continues
without a polling delay; the event wait ends at the next QUIC timer. HTTP/2 frames
are batched into TLS records. Large HTTP/2 responses also batch encrypted
records in a 96 KiB buffer, flushed each bounded turn and released once idle.
Each event-loop thread caches at most 32 reusable stream buffers (under 4 MiB
total), with an additional 1 MiB output-byte budget so enlarged buffers reduce
the number retained. It releases the cache when its last modern-protocol session
closes.
Request handlers use a separate pool of at most 32 storage blocks per worker;
idle HTTP/1.x keep-alive connections return their request storage to that pool.
The worker also retains at most 64 closed connection records.

On Linux, zquic receives UDP datagrams in `recvmmsg` batches, keeping each
packet's destination address (`IP_PKTINFO`), and sends coalesced packets with
UDP GSO via `sendmmsg`, falling back to one datagram per send when the path does
not support GSO. Other platforms use `recvmsg`/`sendmsg`. Packet protection,
loss recovery (RFC 9002, NewReno), flow control and path validation run in Zig;
OpenSSL only performs the TLS 1.3 handshake. Streams are released once the
application is done and the peer has acknowledged all outgoing data.

On Linux, `listen ... quic reuseport` creates one UDP socket per worker; the
kernel distributes connections by their UDP address/port tuple. Without this
option, or on other platforms, each QUIC listener belongs to the first worker.
Each connection stays with the worker that accepted it.

## HTTP/2 without TLS

With `http2 on` a listener without `ssl` also accepts HTTP/2 from clients that
know in advance that it is there (*prior knowledge*, RFC 9113 §3.3), for example a
proxy in front of zhttpd or `curl --http2-prior-knowledge`. The server recognizes
the fixed bytes such a client sends first, so HTTP/1.x stays available on the same
port. `$scheme` is `http` on these connections. Browsers use HTTP/2 only over TLS.

## WebSocket

A location that serves WebSocket over HTTP/1.1 also serves it over HTTP/2
(RFC 8441) and HTTP/3 (RFC 9220): the server announces extended CONNECT in its
settings, the client opens a stream with `:protocol: websocket`, and other
requests go on beside it on the same connection. Every other location answers such
a request with 501, and a different `:protocol` resets its stream. `proxy_pass`
tunnels WebSocket in no protocol version.

## Request trailers

Fields a client sends after the body reach native handlers as `Context.trailers`,
with every protocol version; see [[http-application#API|the application API]].
`proxy_pass`, FastCGI and WSGI do not pass them on. Trailers of an HTTP/2 or HTTP/3
request that also declares a `Content-Length` are checked and dropped.

## QUIC address validation

A new client may be anyone who writes a false source address. Until a client has
proved its address the server sends it at most three times what it received
(RFC 9000 §8.1). `quic_retry on` also makes the server answer the first packet with a
Retry: the client has to return its token before the server keeps any state for
it, at the price of one more round trip. All HTTP/3 servers on one address share
its socket, so Retry is on there as soon as one of them asks for it. The native
format has `quic_retry` in `[http]`.

## Connections that change their address

A client that moves to another network, or whose NAT picks another port, keeps its
connection. The new address may lead the kernel to the socket of another worker.
Connection IDs therefore name the worker that issued them, encrypted with a key
the master creates at its start, and a worker that receives a datagram for another
one passes it on through a local socket. nginx uses `quic_bpf` for this; here
nothing has to be set.

This works for up to 256 QUIC sockets, counting those that older workers still use
after a reload. A socket beyond that serves its clients, but cannot follow them to
another worker.

## Reload and graceful stop

A reload or `SIGQUIT` lets open requests finish:

- An HTTP/2 connection gets a GOAWAY. Requests that were already on their way are
  still answered, and the connection closes after the last one. An idle connection
  closes within a second.
- An HTTP/3 connection gets a GOAWAY too and closes after its last request. New
  clients reach the new workers at once. The sockets are the same before and after
  the reload, so datagrams of old connections arrive at the new workers, which pass
  them on.
- An open WebSocket keeps its old worker until it closes, as with HTTP/1.1.

An address that a reload removes stays in use until the old workers have finished
their HTTP/3 connections on it. A reload that adds it again before that fails, and
the running configuration stays.

## Not planned

- `Upgrade: h2c`: RFC 9113 removed this way to start HTTP/2.
- Server push: browsers no longer support it.
- 0-RTT, HTTP/3 datagrams and extended CONNECT for anything but WebSocket.
