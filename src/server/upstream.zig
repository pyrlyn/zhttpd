//! Connections to upstream servers: which server gets a request, reuse of idle
//! connections, and plain or TLS transport. `proxy.zig` speaks HTTP and FastCGI over them.
const std = @import("std");
const c = std.c;
const config = @import("../http/config.zig");
const net = @import("net.zig");
const tls = @import("tls.zig");
const conn_mod = @import("conn.zig");
const Conn = conn_mod.Conn;
const Worker = @import("worker.zig").Worker;
const Upstream = config.Upstream;
const Peer = config.Peer;

/// What a connection was opened for. An idle one serves only the same again.
pub const Purpose = struct {
    fastcgi: bool = false,
    tls: ?*const config.UpstreamTls = null,
    /// Name the certificate was checked for.
    tls_name: []const u8 = "",

    fn eql(a: Purpose, b: Purpose) bool {
        return a.fastcgi == b.fastcgi and a.tls == b.tls and std.mem.eql(u8, a.tls_name, b.tls_name);
    }
};

/// One connection. The event loop knows it by `tag` for its whole life; its memory is
/// kept until the end of the event batch, which may still name it.
pub const Link = struct {
    tag: conn_mod.Tag align(8) = .{ .kind = .upstream },
    /// The request that uses it; null while idle or closed.
    owner: ?*Conn,
    fd: c_int,
    ssl: ?*tls.SSL = null,
    upstream: *Upstream,
    peer: *Peer,
    purpose: Purpose,
    /// Owns `purpose.tls_name`.
    name: ?[:0]u8 = null,
    requests: u32 = 1,
    created_ms: i64,
    idle_until_ms: i64 = 0,
    next: ?*Link = null,

    pub fn reused(l: *const Link) bool {
        return l.requests > 1;
    }

    pub fn read(l: *Link, buf: []u8) net.Io {
        if (tls.enabled) if (l.ssl) |ssl| return fromTls(tls.read(ssl, buf));
        return net.read(l.fd, buf);
    }

    pub fn write(l: *Link, buf: []const u8) net.Io {
        if (tls.enabled) if (l.ssl) |ssl| return fromTls(tls.write(ssl, buf));
        return net.write(l.fd, buf);
    }

    /// `first` is not empty.
    pub fn write2(l: *Link, first: []const u8, second: []const u8) net.Io {
        if (l.ssl != null or second.len == 0) return l.write(first);
        return net.writev(l.fd, &.{ .{ .base = first.ptr, .len = first.len }, .{ .base = second.ptr, .len = second.len } });
    }

    /// False once the server has closed an idle connection or sent something unasked.
    fn alive(l: *Link) bool {
        var byte: [1]u8 = undefined;
        // A TLS server may send session tickets at any time; the read takes them in.
        return l.read(&byte) == .again;
    }
};

fn fromTls(r: tls.IoResult) net.Io {
    return switch (r) {
        .ok => |n| .{ .ok = n },
        .want_read, .want_write => .again,
        .eof => .eof,
        .err => .{ .err = @backingInt(c.E.PROTO) },
    };
}

/// A worker's upstream connections that no request uses.
pub const Pool = struct {
    /// Upstreams that have had an idle connection.
    upstreams: std.ArrayList(*Upstream) = .empty,
    /// Closed connections, freed after the event batch.
    closed: ?*Link = null,

    pub fn deinit(p: *Pool, w: *Worker) void {
        p.closeIdle(w);
        for (p.upstreams.items) |u| u.pooled = false;
        p.upstreams.clearAndFree(w.gpa);
        p.bury(w.gpa);
    }

    pub fn closeIdle(p: *Pool, w: *Worker) void {
        for (p.upstreams.items) |u| while (u.idle) |link| unlink(w, link);
    }

    pub fn bury(p: *Pool, gpa: std.mem.Allocator) void {
        while (p.closed) |link| {
            p.closed = link.next;
            if (link.name) |name| gpa.free(name);
            gpa.destroy(link);
        }
    }

    /// Closes connections that were idle for too long.
    pub fn sweep(p: *Pool, w: *Worker) void {
        for (p.upstreams.items) |u| {
            var it = u.idle;
            while (it) |link| {
                it = link.next;
                if (link.idle_until_ms <= w.now_ms) unlink(w, link);
            }
        }
    }
};

/// Takes the newest idle connection to `peer`, or opens one. `fresh` never takes an idle one.
pub fn open(cn: *Conn, u: *Upstream, peer: *Peer, purpose: Purpose, fresh: bool, err_out: *c_int) ?*Link {
    const w = cn.w;
    const link = (if (fresh) null else takeIdle(w, u, peer, purpose)) orelse connect(w, u, peer, purpose, err_out) orelse return null;
    link.owner = cn;
    peer.active += 1;
    return link;
}

fn takeIdle(w: *Worker, u: *Upstream, peer: *Peer, purpose: Purpose) ?*Link {
    var it = u.idle;
    while (it) |link| {
        it = link.next;
        if (link.peer != peer or !link.purpose.eql(purpose)) continue;
        if (!link.alive()) {
            unlink(w, link);
            continue;
        }
        remove(link);
        link.requests += 1;
        return link;
    }
    return null;
}

fn connect(w: *Worker, u: *Upstream, peer: *Peer, purpose: Purpose, err_out: *c_int) ?*Link {
    const fd = (if (peer.path) |path| net.connectUnix(path, err_out) else net.connectStart(peer.addr, err_out)) orelse return null;
    err_out.* = @backingInt(c.E.NOMEM);
    const link = w.gpa.create(Link) catch {
        net.close(fd);
        return null;
    };
    link.* = .{ .owner = null, .fd = fd, .upstream = u, .peer = peer, .purpose = purpose, .created_ms = w.now_ms };
    if (tls.enabled) if (purpose.tls) |settings| {
        link.name = w.gpa.dupeSentinel(u8, purpose.tls_name, 0) catch null;
        if (link.name) |name| {
            link.purpose.tls_name = name;
            link.ssl = tls.newUpstreamConn(settings, fd, name);
        }
        if (link.ssl == null) {
            retire(w, link);
            return null;
        }
    };
    w.loop.add(fd, @intFromPtr(&link.tag)) catch {
        retire(w, link);
        return null;
    };
    return link;
}

/// Ends a request's use of its connection, which stays open only if `reusable`.
pub fn release(w: *Worker, link: *Link, reusable: bool) void {
    link.owner = null;
    link.peer.active -= 1;
    const u = link.upstream;
    if (!reusable or u.keepalive == 0 or w.stopping or link.requests >= u.keepalive_requests or w.now_ms - link.created_ms >= u.keepalive_time_ms or !register(w, u)) return retire(w, link);
    link.idle_until_ms = w.now_ms + u.keepalive_timeout_ms;
    link.next = u.idle;
    u.idle = link;
    u.idle_count += 1;
    if (u.idle_count > u.keepalive) {
        var oldest = link;
        while (oldest.next) |next| oldest = next;
        unlink(w, oldest);
    }
}

fn register(w: *Worker, u: *Upstream) bool {
    if (u.pooled) return true;
    w.upstreams.upstreams.append(w.gpa, u) catch return false;
    u.pooled = true;
    return true;
}

/// An event on a connection without a request: the server closed it, or sent a TLS message.
pub fn onIdleEvent(w: *Worker, link: *Link) void {
    if (link.fd >= 0 and !link.alive()) unlink(w, link);
}

fn remove(link: *Link) void {
    const u = link.upstream;
    var at = &u.idle;
    while (at.*) |item| : (at = &item.next) if (item == link) {
        at.* = link.next;
        u.idle_count -= 1;
        break;
    };
    link.next = null;
}

fn unlink(w: *Worker, link: *Link) void {
    remove(link);
    retire(w, link);
}

fn retire(w: *Worker, link: *Link) void {
    if (tls.enabled) if (link.ssl) |ssl| tls.free(ssl);
    link.ssl = null;
    w.loop.remove(link.fd);
    net.close(link.fd);
    link.fd = -1;
    link.next = w.upstreams.closed;
    w.upstreams.closed = link;
}

// ------------------------------------------------------------------ choice of a server

/// The next server by smooth weighted round robin. Servers in `tried`, marked `down`, over
/// `max_conns` or failed lately are passed over; backups serve when no other is left.
pub fn pick(u: *Upstream, tried: *std.DynamicBitSetUnmanaged, now_ms: i64) ?*Peer {
    const index = pickFrom(u, tried, now_ms, false) orelse pickFrom(u, tried, now_ms, true) orelse return null;
    tried.set(index);
    return &u.peers[index];
}

fn pickFrom(u: *Upstream, tried: *const std.DynamicBitSetUnmanaged, now_ms: i64, backup: bool) ?usize {
    var total: i64 = 0;
    var best: ?usize = null;
    for (u.peers, 0..) |*peer, i| {
        if (peer.backup != backup or peer.down or tried.isSet(i)) continue;
        if (peer.max_conns > 0 and peer.active >= peer.max_conns) continue;
        // Taking out the only server would refuse requests that it may serve.
        if (u.peers.len > 1 and peer.max_fails > 0 and peer.fails >= peer.max_fails and now_ms - peer.checked_ms <= peer.fail_timeout_ms) continue;
        peer.current_weight += peer.effective_weight;
        total += peer.effective_weight;
        // A server that failed gets its share back step by step.
        if (peer.effective_weight < peer.weight) peer.effective_weight += 1;
        if (best == null or peer.current_weight > u.peers[best.?].current_weight) best = i;
    }
    const chosen = &u.peers[best orelse return null];
    chosen.current_weight -= total;
    if (now_ms - chosen.checked_ms > chosen.fail_timeout_ms) chosen.checked_ms = now_ms;
    return best;
}

pub fn failed(peer: *Peer, now_ms: i64) void {
    peer.fails +|= 1;
    peer.failed_ms = now_ms;
    peer.checked_ms = now_ms;
    if (peer.max_fails > 0) peer.effective_weight -|= peer.weight / peer.max_fails;
}

/// The first success after `fail_timeout` clears the failures.
pub fn succeeded(peer: *Peer) void {
    if (peer.failed_ms < peer.checked_ms) peer.fails = 0;
}

/// Text form of a server's address for logs and `$upstream_addr`.
pub fn formatPeer(peer: *const Peer, buf: []u8) []const u8 {
    if (peer.path) |path| return std.fmt.bufPrint(buf, "unix:{s}", .{path}) catch "unix:";
    var ip: [48]u8 = undefined;
    const text = peer.addr.formatIp(&ip);
    return (if (peer.addr.family == .v6) std.fmt.bufPrint(buf, "[{s}]:{d}", .{ text, peer.addr.port }) else std.fmt.bufPrint(buf, "{s}:{d}", .{ text, peer.addr.port })) catch "";
}

fn testTried(a: std.mem.Allocator, n: usize) !std.DynamicBitSetUnmanaged {
    return .initEmpty(a, n);
}

test "weights give every server its share without bursts" {
    const t = std.testing;
    var peers = [_]Peer{ .{ .weight = 5, .effective_weight = 5 }, .{}, .{} };
    var u: Upstream = .{ .name = "u", .peers = &peers };
    var order: [7]usize = undefined;
    for (&order) |*slot| {
        var tried = try testTried(t.allocator, peers.len);
        defer tried.deinit(t.allocator);
        slot.* = pick(&u, &tried, 0).? - &peers[0];
    }
    try t.expectEqualSlices(usize, &.{ 0, 0, 1, 0, 2, 0, 0 }, &order);
}

test "failed, down and busy servers are passed over, backups come last" {
    const t = std.testing;
    var peers = [_]Peer{ .{ .fail_timeout_ms = 1000, .max_fails = 2 }, .{ .down = true }, .{ .max_conns = 1 }, .{ .backup = true } };
    var u: Upstream = .{ .name = "u", .peers = &peers };
    const Case = struct {
        fn run(up: *Upstream, now: i64, want: []const usize) !void {
            var tried = try testTried(t.allocator, up.peers.len);
            defer tried.deinit(t.allocator);
            for (want) |i| try t.expectEqual(&up.peers[i], pick(up, &tried, now).?);
            try t.expect(pick(up, &tried, now) == null);
        }
    };
    try Case.run(&u, 0, &.{ 0, 2, 3 });
    peers[2].active = 1;
    try Case.run(&u, 0, &.{ 0, 3 });
    failed(&peers[0], 100);
    try Case.run(&u, 100, &.{ 0, 3 });
    failed(&peers[0], 100);
    try Case.run(&u, 1100, &.{3});
    // After the timeout one request tries it again; its success clears the failures.
    try Case.run(&u, 1101, &.{ 0, 3 });
    succeeded(&peers[0]);
    try t.expectEqual(@as(u32, 0), peers[0].fails);
}

test "a single server is never taken out" {
    const t = std.testing;
    var peers = [_]Peer{.{}};
    var u: Upstream = .{ .name = "u", .peers = &peers };
    for (0..3) |_| {
        var tried = try testTried(t.allocator, 1);
        defer tried.deinit(t.allocator);
        failed(pick(&u, &tried, 0).?, 0);
        try t.expect(pick(&u, &tried, 0) == null);
    }
}

test "addresses of servers" {
    const t = std.testing;
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("127.0.0.1:80", formatPeer(&.{ .addr = @import("../http/addr.zig").parseHostPort("127.0.0.1", 80).?.addr }, &buf));
    try t.expectEqualStrings("[::1]:81", formatPeer(&.{ .addr = @import("../http/addr.zig").parseHostPort("[::1]:81", 80).?.addr }, &buf));
    try t.expectEqualStrings("unix:/run/app.sock", formatPeer(&.{ .path = "/run/app.sock" }, &buf));
}
