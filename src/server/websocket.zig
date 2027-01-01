//! WebSocket handshake of HTTP/1.1 (Upgrade) and of HTTP/2 and HTTP/3 streams
//! (extended CONNECT, RFC 8441 and RFC 9220) for the reusable module.
const std = @import("std");
const ws = @import("websocket");
const Conn = @import("conn.zig").Conn;
const handler = @import("handler.zig");
const multiplex = @import("multiplex.zig");

fn token(value: []const u8, wanted: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, value, ", \t");
    while (it.next()) |v| if (std.ascii.eqlIgnoreCase(v, wanted)) return true;
    return false;
}
pub fn upgrade(c: *Conn, callbacks: ws.Callbacks) void {
    const r = c.req;
    const stream = c.stream_flags.connect;
    if (c.stream_protocol != 0 and !stream) return handler.finalize(c, 400);
    if (r.method != .GET or (r.version != .http11 and !stream) or r.chunked or (r.content_length orelse 0) != 0 or
        !token(r.header("connection") orelse "", "upgrade") or !std.ascii.eqlIgnoreCase(r.header("upgrade") orelse "", "websocket")) return handler.finalize(c, 400);
    if (!std.mem.eql(u8, r.header("sec-websocket-version") orelse "", "13")) return handler.finalize(c, 400);
    // A stream needs no key: CONNECT itself proves that the client means it.
    var accept: [28]u8 = undefined;
    if (!stream) ws.acceptKey(r.header("sec-websocket-key") orelse "", &accept) catch return handler.finalize(c, 400);
    const session = c.w.gpa.create(ws.Session) catch return handler.finalize(c, 500);
    session.* = .{ .a = c.w.gpa, .callbacks = callbacks };
    const reply = if (stream) c.w.gpa.dupe(u8, "HTTP/1.1 200 OK\r\n\r\n") catch {
        c.w.gpa.destroy(session);
        return handler.finalize(c, 500);
    } else std.fmt.allocPrint(c.w.gpa, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{accept}) catch {
        c.w.gpa.destroy(session);
        return handler.finalize(c, 500);
    };
    defer c.w.gpa.free(reply);
    session.output.appendSlice(c.w.gpa, reply) catch {
        session.deinit();
        c.w.gpa.destroy(session);
        return handler.finalize(c, 500);
    };
    c.websocket = session;
    c.state = .websocket;
    c.ctx.status = if (stream) 200 else 101;
    if (stream) multiplex.acceptStream(c.transport_stream.?, c.stream_protocol);
    c.keep_alive = false;
    c.deadline = c.w.now_ms + c.ctx.conf.keepalive_timeout_ms;
    feed(c, c.rbuf[r.head_len..c.rlen]);
}
fn feed(c: *Conn, bytes: []const u8) void {
    c.websocket.?.feed(bytes) catch |err| c.websocket.?.close(switch (err) {
        error.InvalidUtf8 => 1007,
        error.MessageTooLarge => 1009,
        else => 1002,
    });
}
pub fn drive(c: *Conn) void {
    const s = c.websocket.?;
    while (true) {
        while (s.sent < s.output.items.len) switch (c.sendRaw(s.output.items[s.sent..])) {
            .ok => |n| {
                s.sent += n;
                c.ctx.bytes_sent += n;
            },
            .again => return,
            else => {
                c.finishRequest();
                return;
            },
        };
        s.output.clearRetainingCapacity();
        s.sent = 0;
        if (s.closing) {
            c.response_complete = true; // ends a stream without a reset
            c.finishRequest();
            return;
        }
        // past the request head: the access log still reads it at close
        const room = c.rbuf[c.req.head_len..];
        switch (c.recv(room)) {
            .ok => |n| {
                c.deadline = c.w.now_ms + c.ctx.conf.keepalive_timeout_ms;
                feed(c, room[0..n]);
            },
            .again => return,
            .eof => {
                c.response_complete = true;
                c.finishRequest();
                return;
            },
            .err => {
                c.finishRequest();
                return;
            },
        }
    }
}
