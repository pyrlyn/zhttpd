//! Datagram steering between the endpoints that serve one address. The kernel
//! picks a socket by the UDP 4-tuple, which changes when a client migrates and
//! when sockets change hands on a reload. The connection ID does not: it names
//! the endpoint that issued it, so an endpoint can pass a foreign datagram on.
//!
//! An ID is 5 random bytes, the owner and 2 zero check bytes; owner and check
//! are masked with a keyed hash of the random part. Without the key an observer
//! cannot link two IDs of a connection or read the owner (RFC 9000 §5.1).
const std = @import("std");
const builtin = @import("builtin");
const conn_mod = @import("conn.zig");
const Addr = conn_mod.Addr;
const cid_len = conn_mod.cid_len;

/// Endpoints that can own connection IDs at the same time.
pub const max_owners = 256;
const random_len = 5;
comptime {
    std.debug.assert(cid_len == random_len + 3);
}

/// Secrets shared by every endpoint of a server, so that each of them reads
/// the others' connection IDs and Retry tokens and answers their resets.
pub const Keys = struct {
    cid: [16]u8,
    token: [16]u8,
    reset: [32]u8,

    pub fn random() Keys {
        const tls = @import("tls.zig");
        var k: Keys = undefined;
        tls.random(&k.cid);
        tls.random(&k.token);
        tls.random(&k.reset);
        return k;
    }

    fn mask(k: *const Keys, rnd: *const [random_len]u8) [3]u8 {
        const h = std.hash.SipHash64(2, 4).toInt(rnd, &k.cid);
        return .{ @truncate(h), @truncate(h >> 8), @truncate(h >> 16) };
    }

    /// Writes owner and check behind the random bytes already in `id`.
    pub fn tag(k: *const Keys, id: *[cid_len]u8, owner: u8) void {
        const m = k.mask(id[0..random_len]);
        id[random_len..][0..3].* = .{ owner ^ m[0], m[1], m[2] };
    }

    /// The endpoint that issued `id`; null for IDs a client chose.
    pub fn ownerOf(k: *const Keys, id: []const u8) ?u8 {
        if (id.len != cid_len) return null;
        const m = k.mask(id[0..random_len]);
        if (id[random_len + 1] != m[1] or id[random_len + 2] != m[2]) return null;
        return id[random_len] ^ m[0];
    }
};

/// Passes a datagram to the endpoint `owner`.
pub const Forward = struct {
    ctx: ?*anyopaque = null,
    send: *const fn (?*anyopaque, owner: u8, data: []const u8, peer: *const Addr, local: *const Addr) Result = none,

    /// `gone`: that endpoint has ended, and its connections with it.
    /// `unknown`: this one cannot tell; the owner may be newer than itself.
    pub const Result = enum { passed, gone, unknown };

    fn none(_: ?*anyopaque, _: u8, _: []const u8, _: *const Addr, _: *const Addr) Result {
        return .unknown;
    }
};

// ---------------------------------------------------------------- inboxes

extern "c" fn socketpair(domain: c_int, ty: c_int, protocol: c_int, fds: *[2]c_int) c_int;
extern "c" fn send(fd: c_int, buf: [*]const u8, len: usize, flags: c_int) isize;
extern "c" fn recv(fd: c_int, buf: [*]u8, len: usize, flags: c_int) isize;
extern "c" fn setsockopt(fd: c_int, level: c_int, name: c_int, val: ?*const anyopaque, len: u32) c_int;
extern "c" fn close(fd: c_int) c_int;
extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;

const is_linux = builtin.os.tag == .linux;
const AF_UNIX: c_int = 1;
const SOCK_DGRAM: c_int = 2;
const SOL_SOCKET: c_int = if (is_linux) 1 else 0xffff;
const SO_SNDBUF: c_int = if (is_linux) 7 else 0x1001;
const SO_RCVBUF: c_int = if (is_linux) 8 else 0x1002;
const MSG_DONTWAIT: c_int = if (is_linux) 0x40 else 0x80;
const EAGAIN: c_int = if (is_linux) 11 else 35;
const ENOBUFS: c_int = if (is_linux) 105 else 55;
const EINTR: c_int = 4;
const F_SETFD: c_int = 2;
const FD_CLOEXEC: c_int = 1;

const addr_len = 23;
pub const head_len = 2 * addr_len;
/// Largest datagram an endpoint receives (`udp.zig` reads up to 2048 bytes).
const max_payload = 2048;

fn putAddr(out: *[addr_len]u8, a: *const Addr) void {
    out[0..16].* = a.ip;
    std.mem.writeInt(u16, out[16..18], a.port, .big);
    std.mem.writeInt(u32, out[18..22], a.scope, .big);
    out[22] = @intFromBool(a.v6);
}

fn getAddr(b: *const [addr_len]u8) Addr {
    return .{
        .ip = b[0..16].*,
        .port = std.mem.readInt(u16, b[16..18], .big),
        .scope = std.mem.readInt(u32, b[18..22], .big),
        .v6 = b[22] != 0,
    };
}

pub const Inbox = struct { read: c_int = -1, write: c_int = -1 };

/// The inboxes of all endpoints. One process opens them and forks the others:
/// each child keeps its own read ends (`keep`) and every write end.
pub const Mesh = struct {
    inboxes: [max_owners]Inbox = @splat(.{}),
    /// Numbers go round, so that a process forked earlier does not take a
    /// new endpoint for the one that had its number before.
    next: u8 = 0,

    /// Opens a free inbox and returns its owner number; null when all are in
    /// use or the system has no descriptors left.
    pub fn open(m: *Mesh) ?u8 {
        for (0..max_owners) |i| {
            const owner = m.next +% @as(u8, @intCast(i));
            const b = &m.inboxes[owner];
            if (b.write >= 0 or b.read >= 0) continue;
            var fds: [2]c_int = undefined;
            if (socketpair(AF_UNIX, SOCK_DGRAM, 0, &fds) != 0) return null;
            // A connected pair is limited by buffer space, not by the short
            // queue of a bound socket. The system may grant less.
            const size: c_int = 1 << 20;
            for (fds) |fd| {
                _ = fcntl(fd, F_SETFD, FD_CLOEXEC);
                _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, @sizeOf(c_int));
                _ = setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, @sizeOf(c_int));
            }
            b.* = .{ .read = fds[0], .write = fds[1] };
            m.next = owner +% 1;
            return owner;
        }
        return null;
    }

    /// Closes the inbox of an endpoint that is gone. Its number is free again.
    pub fn release(m: *Mesh, owner: u8) void {
        const b = &m.inboxes[owner];
        if (b.read >= 0) _ = close(b.read);
        if (b.write >= 0) _ = close(b.write);
        b.* = .{};
    }

    /// In a forked child: keep the read ends of `own` only. A read end left
    /// open elsewhere would hide that its endpoint is gone.
    pub fn keep(m: *Mesh, own: []const u8) void {
        for (&m.inboxes, 0..) |*b, i| {
            if (b.read < 0 or std.mem.indexOfScalar(u8, own, @intCast(i)) != null) continue;
            _ = close(b.read);
            b.read = -1;
        }
    }

    pub fn forward(m: *Mesh) Forward {
        return .{ .ctx = m, .send = sendCb };
    }

    fn sendCb(ctx: ?*anyopaque, owner: u8, data: []const u8, peer: *const Addr, local: *const Addr) Forward.Result {
        const m: *Mesh = @ptrCast(@alignCast(ctx.?));
        const fd = m.inboxes[owner].write;
        if (fd < 0 or data.len > max_payload) return .unknown;
        var buf: [head_len + max_payload]u8 = undefined;
        putAddr(buf[0..addr_len], peer);
        putAddr(buf[addr_len..][0..addr_len], local);
        @memcpy(buf[head_len..][0..data.len], data);
        while (send(fd, &buf, head_len + data.len, MSG_DONTWAIT) < 0) {
            const e = std.c._errno().*;
            if (e == EINTR) continue;
            // A full inbox drops the datagram like a full UDP socket would.
            return if (e == EAGAIN or e == ENOBUFS) .passed else .gone;
        }
        return .passed;
    }
};

pub const Forwarded = struct { data: []u8, peer: Addr, local: Addr };

/// Next datagram of an inbox, without blocking.
pub fn take(fd: c_int, buf: *[head_len + max_payload]u8) ?Forwarded {
    while (true) {
        const r = recv(fd, buf, buf.len, MSG_DONTWAIT);
        if (r < 0 and std.c._errno().* == EINTR) continue;
        if (r < head_len) return null;
        return .{
            .data = buf[head_len..@intCast(r)],
            .peer = getAddr(buf[0..addr_len]),
            .local = getAddr(buf[addr_len..][0..addr_len]),
        };
    }
}

pub const Buffer = [head_len + max_payload]u8;

test "connection IDs name their owner only with the key" {
    const k: Keys = .{ .cid = @splat(7), .token = @splat(0), .reset = @splat(0) };
    const other: Keys = .{ .cid = @splat(8), .token = @splat(0), .reset = @splat(0) };
    var foreign: usize = 0;
    var tails: std.AutoHashMapUnmanaged([3]u8, void) = .empty;
    defer tails.deinit(std.testing.allocator);
    for (0..1000) |i| {
        var id: [cid_len]u8 = undefined;
        std.mem.writeInt(u40, id[0..5], @intCast(i), .big);
        k.tag(&id, 200);
        try std.testing.expectEqual(@as(?u8, 200), k.ownerOf(&id));
        if (other.ownerOf(&id) != null) foreign += 1;
        try tails.put(std.testing.allocator, id[5..8].*, {});
        // One changed bit no longer passes the check (or hardly ever).
        id[6] ^= 1;
        try std.testing.expectEqual(@as(?u8, null), k.ownerOf(&id));
    }
    try std.testing.expect(foreign < 5);
    // The same owner looks different in every ID.
    try std.testing.expect(tails.count() > 990);
    try std.testing.expectEqual(@as(?u8, null), k.ownerOf("short"));
}

test "an inbox carries datagrams with both addresses until its reader is gone" {
    var m: Mesh = .{};
    const a = m.open().?;
    const b = m.open().?;
    defer m.release(a);
    try std.testing.expect(a != b);
    const peer: Addr = .{ .ip = @splat(3), .port = 4433, .scope = 9, .v6 = true };
    const local: Addr = .{ .port = 443 };
    const f = m.forward();
    try std.testing.expectEqual(.passed, f.send(f.ctx, b, "datagram", &peer, &local));
    var buf: Buffer = undefined;
    try std.testing.expect(take(m.inboxes[a].read, &buf) == null);
    const got = take(m.inboxes[b].read, &buf).?;
    try std.testing.expectEqualStrings("datagram", got.data);
    try std.testing.expect(got.peer.eql(&peer) and got.peer.scope == 9 and got.local.eql(&local));
    try std.testing.expect(take(m.inboxes[b].read, &buf) == null);
    // A full inbox drops, a closed one is reported.
    const big: [1400]u8 = @splat(0);
    for (0..4096) |_| try std.testing.expectEqual(.passed, f.send(f.ctx, b, &big, &peer, &local));
    _ = close(m.inboxes[b].read);
    m.inboxes[b].read = -1;
    try std.testing.expectEqual(.gone, f.send(f.ctx, b, "late", &peer, &local));
    m.release(b);
    try std.testing.expectEqual(.unknown, f.send(f.ctx, b, "late", &peer, &local));
    // Its number comes back last, and never while it is in use.
    for (0..max_owners - 1) |i| {
        const o = m.open().?;
        try std.testing.expect(o != a);
        try std.testing.expectEqual(i == max_owners - 2, o == b);
        m.release(o);
    }
}
