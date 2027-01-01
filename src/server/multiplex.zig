//! Optional HTTP/2 + HTTP/3 transport. Bounded codec buffers feed a normal Conn,
//! retaining routing, access checks and proxy logic without internal sockets.
const std = @import("std");
const config = @import("../http/config.zig");
const tls = @import("tls.zig");
const net = @import("net.zig");
const Addr = @import("../http/addr.zig").Addr;
const Conn = @import("conn.zig").Conn;
const Worker = @import("worker.zig").Worker;
const Listener = @import("worker.zig").Listener;
const h3 = @import("h3.zig");
pub const enabled = @import("build_options").http;
const Open = *const fn (?*anyopaque, *anyopaque, *const net.SockAddr, *const net.SockAddr, c_int, OpenFlags) callconv(.c) ?*anyopaque;
const Drive = *const fn (*anyopaque) callconv(.c) void;
/// What a request must know about its stream; same bits in multiplex.c.
pub const OpenFlags = packed struct(c_int) { plain: bool = false, connect: bool = false, _: u30 = 0 };
extern "c" fn zhttp_h2_new(?*tls.SSL, c_int, *anyopaque, Open, Drive, Drive, *const net.SockAddr, *const net.SockAddr) ?*anyopaque;
extern "c" fn zhttp_h2_drive(*anyopaque) c_int;
extern "c" fn zhttp_h2_feed(*anyopaque, [*]const u8, usize) c_int;
extern "c" fn zhttp_h2_shutdown(*anyopaque) void;
extern "c" fn zhttp_h2_free(*anyopaque) void;
extern "c" fn zhttp_h2_streams(*anyopaque) c_uint;
extern "c" fn zhttp_stream_read(*anyopaque, [*]u8, usize) isize;
extern "c" fn zhttp_stream_write(*anyopaque, [*]const u8, usize) isize;
extern "c" fn zhttp_stream_accept(*anyopaque) void;
extern "c" fn zhttp_stream_finish(*anyopaque, c_int) void;
extern "c" fn zhttp_stream_file(*anyopaque, c_int, u64, u64) isize;

pub fn validate(cfg: *const config.Config) !void {
    for (cfg.listens) |l| {
        var h2 = l.opts.http2;
        for (l.entries) |e| h2 = h2 or e.server.http2;
        if ((h2 or l.opts.quic) and !enabled) return error.HttpNotBuilt;
        if (l.opts.quic and l.opts.http2) return error.IncompatibleProtocols;
        if (l.opts.quic) for (l.entries) |e| {
            if (!e.server.http3) return error.Http3Disabled;
            var tls13 = false;
            for (e.server.tls.protocols) |p| tls13 = tls13 or std.mem.eql(u8, p, "TLSv1.3");
            if (!tls13) return error.Http3RequiresTls13;
        };
    }
}

fn openStream(w: *Worker, listen: *const config.Listen, stream: *anyopaque, peer: *const net.SockAddr, local: *const net.SockAddr, protocol: c_int, flags: OpenFlags) ?*anyopaque {
    return openStreamAddr(w, listen, stream, net.fromSockAddr(peer), net.fromSockAddr(local), @intCast(protocol), flags);
}
pub fn openStreamAddr(w: *Worker, listen: *const config.Listen, stream: *anyopaque, peer: Addr, local: Addr, protocol: u8, flags: OpenFlags) ?*anyopaque {
    // A stopping worker still takes the streams of its open sessions; the
    // GOAWAY of each session ends them.
    if (w.nconns >= w.max_conns) return null;
    const cn = w.acquire() orelse return null;
    cn.init(w, -1, peer, listen);
    cn.transport_stream = stream;
    cn.local = local;
    cn.stream_protocol = protocol;
    cn.stream_flags = flags;
    cn.id = w.next_id;
    w.next_id += 1;
    return cn;
}
fn openH2(user: ?*anyopaque, stream: *anyopaque, peer: *const net.SockAddr, local: *const net.SockAddr, protocol: c_int, flags: OpenFlags) callconv(.c) ?*anyopaque {
    const cn: *Conn = @ptrCast(@alignCast(user.?));
    return openStream(cn.w, cn.listen, stream, peer, local, protocol, flags);
}
fn driveRequest(ptr: *anyopaque) callconv(.c) void {
    driveRequestConn(@ptrCast(@alignCast(ptr)));
}
pub fn driveRequestConn(cn: *Conn) void {
    const previous = cn.w.current;
    cn.w.current = cn;
    defer cn.w.current = previous;
    cn.drive();
}
fn closeRequest(ptr: *anyopaque) callconv(.c) void {
    const cn: *Conn = @ptrCast(@alignCast(ptr));
    cn.close();
}
pub fn readStream(stream: *anyopaque, protocol: u8, buf: []u8) net.Io {
    if (!enabled) unreachable;
    if (protocol == 3) return h3.read(@ptrCast(@alignCast(stream)), buf);
    const n = zhttp_stream_read(stream, buf.ptr, buf.len);
    return if (n > 0) .{ .ok = @intCast(n) } else if (n == 0) .eof else if (n == -1) .again else .{ .err = 0 };
}
pub fn writeStream(stream: *anyopaque, protocol: u8, buf: []const u8) net.Io {
    if (!enabled) unreachable;
    if (protocol == 3) return h3.write(@ptrCast(@alignCast(stream)), buf);
    const n = zhttp_stream_write(stream, buf.ptr, buf.len);
    return if (n >= 0) .{ .ok = @intCast(n) } else if (n == -1) .again else .{ .err = 0 };
}
/// A handler takes over an extended CONNECT stream (its 2xx response opens it).
pub fn acceptStream(stream: *anyopaque, protocol: u8) void {
    if (!enabled) unreachable;
    if (protocol == 3) return h3.accept(@ptrCast(@alignCast(stream)));
    zhttp_stream_accept(stream);
}
pub fn finishStream(stream: *anyopaque, protocol: u8, complete: bool) void {
    if (!enabled) unreachable;
    if (protocol == 3) return h3.finishStream(@ptrCast(@alignCast(stream)), complete);
    zhttp_stream_finish(stream, @intFromBool(complete));
}
pub fn sendFile(stream: *anyopaque, protocol: u8, fd: c_int, offset: u64, remaining: u64) net.Io {
    if (!enabled) unreachable;
    if (protocol == 3) return h3.sendFile(@ptrCast(@alignCast(stream)), fd, offset, remaining);
    const n = zhttp_stream_file(stream, fd, offset, remaining);
    return if (n > 0) .{ .ok = @intCast(n) } else if (n == -1) .again else .{ .err = 0 };
}
/// Starts HTTP/2 on a connection: after ALPN chose it, or in cleartext when
/// the client opened with the connection preface. `received` holds the bytes
/// already read from the socket.
pub fn startH2(cn: *Conn, received: []const u8) bool {
    if (!enabled) return false;
    var peer: net.SockAddr = undefined;
    var local: net.SockAddr = undefined;
    _ = net.toSockAddr(cn.peer, &peer);
    _ = net.toSockAddr(cn.localAddr(), &local);
    const session = zhttp_h2_new(cn.ssl, cn.fd, cn, openH2, driveRequest, closeRequest, &peer, &local) orelse return false;
    cn.multiplex = session;
    if (received.len > 0 and zhttp_h2_feed(session, received.ptr, received.len) != 0) return false;
    if (cn.w.stopping) stopH2(cn);
    return true;
}
/// The first bytes of an HTTP/2 connection (RFC 9113 §3.4).
const preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
pub const Preface = enum { no, partial, complete };
/// Whether a cleartext client starts HTTP/2 with prior knowledge.
pub fn detectPreface(cn: *Conn, received: []const u8) Preface {
    if (!enabled or cn.ssl != null or cn.stream_protocol != 0 or cn.requests != 0) return .no;
    const n = @min(received.len, preface.len);
    if (!std.mem.eql(u8, received[0..n], preface[0..n])) return .no;
    if (!cn.listen.opts.http2 and !cn.defaultServer().http2) return .no;
    return if (n == preface.len) .complete else .partial;
}
/// How long a client may take to answer the first GOAWAY.
const goaway_grace_ms = 1000;
/// Graceful stop: the session takes no new streams once the client knows, and
/// closes when its last stream has ended.
pub fn stopH2(cn: *Conn) void {
    if (!enabled) return;
    zhttp_h2_shutdown(cn.multiplex.?);
    cn.goaway_at = cn.w.now_ms + goaway_grace_ms;
}
pub fn driveH2(cn: *Conn) void {
    if (!enabled) unreachable;
    if (cn.goaway_at != 0 and cn.w.now_ms >= cn.goaway_at) zhttp_h2_shutdown(cn.multiplex.?);
    const result = zhttp_h2_drive(cn.multiplex.?);
    if (result == 0) return cn.close();
    if (zhttp_h2_streams(cn.multiplex.?) != 0) {
        // keepalive_timeout is for an idle connection (nginx); a slow upstream
        // sends no frames, and each stream keeps its own request deadlines.
        cn.deadline = 0;
    } else if (result == 2 or cn.deadline == 0) {
        cn.deadline = cn.w.now_ms + cn.defaultServer().conf.keepalive_timeout_ms;
    }
    if (result == 2) cn.w.post(cn);
}
pub fn freeH2(cn: *Conn) void {
    if (enabled) if (cn.multiplex) |p| zhttp_h2_free(p);
    cn.multiplex = null;
}
fn h3Server(l: *const Listener) ?*h3.Server {
    return @ptrCast(@alignCast(l.quic orelse return null));
}
pub fn startH3(l: *Listener, w: *Worker) bool {
    if (!enabled) return false;
    l.worker = w;
    l.quic = h3.start(l, w) orelse return false;
    return true;
}
/// Listener readable: receive datagrams, run timers, transmit.
pub fn driveH3(l: *Listener) void {
    if (enabled) if (h3Server(l)) |s| {
        l.pending = h3.drive(s);
    };
}
/// Timers and output for responses produced outside listener events.
pub fn serviceH3(l: *Listener) void {
    if (enabled) if (h3Server(l)) |s| h3.service(s);
}
pub fn waitH3(l: *const Listener) i32 {
    if (enabled) if (h3Server(l)) |s| return h3.waitMs(s);
    return 1000;
}
/// Inbox readable: datagrams of this listener's connections that reached
/// another worker.
pub fn driveInbox(l: *Listener) void {
    if (enabled) if (h3Server(l)) |s| h3.driveInbox(s);
}
pub fn stopH3(l: *Listener) void {
    if (enabled) if (h3Server(l)) |s| h3.stop(s);
}
pub fn busyH3(l: *const Listener) bool {
    if (enabled) if (h3Server(l)) |s| return h3.busy(s);
    return false;
}
/// Shared by the workers of a master; `Seat` places one listener in it.
pub const Group = if (enabled) h3.Group else void;
pub const Seat = if (enabled) h3.Seat else struct {
    pub fn inbox(_: Seat) c_int {
        return -1;
    }
    pub fn isHanded(_: Seat) bool {
        return false;
    }
};
pub fn freeH3(l: *Listener) void {
    if (enabled) if (h3Server(l)) |s| h3.free(s);
    l.quic = null;
    l.pending = false;
}
