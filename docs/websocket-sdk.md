---
title: WebSocket server SDK
tags:
  - zhttpd
  - reference
---

# WebSocket server SDK

[Documentation index](../README.md#documentation)

```sh
mise run examples
mise exec -- zig-out/bin/ws-echo-zig 127.0.0.1:8080
# Alternatives with the same behaviour:
mise exec -- zig-out/bin/ws-echo-c 127.0.0.1:8080
mise exec -- zig-out/bin/ws-echo-cpp 127.0.0.1:8080
```

`mise run build:minimal` installs `libzhttpd_websocket.a` and the headers
`zhttpd_websocket.h` and `zhttpd_websocket.hpp` into `zig-out/lib` and
`zig-out/include`. The example build uses Zig's C/C++ toolchain. Example of
external linking:

```sh
mise exec -- zig cc -I zig-out/include examples/websocket/echo.c \
  zig-out/lib/libzhttpd_websocket.a -o ws-echo
```

If the SDK was built with TLS/HTTP/2/HTTP/3, an external C/C++ link must also
pull in `libssl`, `libcrypto` and `libnghttp2` from the same build. The
examples in `build.zig` do this automatically.

For Zig, import the exported `websocket_sdk` build module. The API is
`serve("127.0.0.1:8080", .{ .context = context, .on_message = callback })`,
`Peer.send(data, binary)`, `Peer.close(code)` and `stop()`.
Source examples are in `examples/websocket`.

The C ABI uses an opaque `zws_peer`, callbacks/context, and the functions
`zws_server_run`, `zws_send`, `zws_close` and `zws_stop`. C++ adds `Peer`,
`std::string_view` and `std::function`. An exception from a C++ callback
closes the connection with code 1011. The run return code is 0 after a stop
and -1 on a start error; send returns 0 if the data was queued and -1 on
error or overflow.

One active server per process; the `serve` call blocks. The callback runs on
the event-loop thread. The peer and the incoming data are valid only until the
callback returns; `send` copies the data. Do not keep the peer for
asynchronous use. `stop` is called from the callback or a signal handler;
arbitrary calls from other threads are not supported. The library does not
install signal handlers for the application; the examples do that explicitly.
The SDK listener uses ordinary HTTP/1.1; TLS is available through the HTTP
runtime with its own configuration.

RFC 6455: handshake v13, masked client frames, text/binary, fragmentation,
ping/pong, close, and checks of UTF-8, control frames and lengths. The
maximum message is 64 KiB and the output queue is 128 KiB. There is no
permessage-deflate or subprotocol negotiation. The HTTP runtime also accepts
the same handlers over HTTP/2 and HTTP/3 (extended CONNECT, see
[[http2-http3#WebSocket]]); `tests/protocol_gaps_e2e.py` checks that.
Native `websocket=true` selects the echo handler; application logic is
attached through SDK callbacks.

`tests/websocket_e2e.py` runs one shared set of checks against the native
server and all three built examples: a handshake with a pipelined first
frame, Unicode, 64 KiB binary, empty/fragmented messages, ping during
fragmentation, close, invalid mask/UTF-8/continuation, and concurrent
clients. It is part of `mise run test:e2e`.
