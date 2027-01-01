//! `auth_basic`: HTTP Basic authentication against a password file.
const std = @import("std");
const c = std.c;
const os = @import("../os.zig");
const Expr = @import("expression").Expr;
const htpasswd = @import("../http/htpasswd.zig");
const vars = @import("vars.zig");
const Conn = @import("conn.zig").Conn;

const max_file_bytes = 8 * 1024 * 1024;

/// The status that refuses the request, null when its credentials are right. The file is
/// read for every request, as nginx does, so a changed password works at once. Whatever
/// cannot be checked is refused.
pub fn check(cn: *Conn, realm: []const u8, user_file: ?Expr) ?u16 {
    const a = cn.appAllocator();
    const file = user_file orelse {
        cn.w.errlog(.err, "\"auth_basic\" has no \"auth_basic_user_file\"", .{});
        return 403;
    };
    const given = (htpasswd.credentials(a, singleHeader(cn, "authorization") orelse "") catch return 500) orelse {
        cn.w.errlog(.info, "no user/password was provided for basic authentication", .{});
        return challenge(cn, realm);
    };
    const path = vars.eval(a, cn.ctx, file) catch return 500;
    const text = readFile(a, path) catch |err| {
        cn.w.errlog(.crit, "password file \"{s}\" cannot be read: {s}", .{ path, @errorName(err) });
        return if (err == error.FileNotFound) 403 else 500;
    };
    const hash = htpasswd.lookup(text, given.user) orelse {
        cn.w.errlog(.err, "user \"{s}\" was not found in \"{s}\"", .{ given.user, path });
        return challenge(cn, realm);
    };
    const matches = htpasswd.verify(a, given.password, hash) catch |err| {
        cn.w.errlog(.crit, "password of user \"{s}\" in \"{s}\" cannot be checked: {s}", .{ given.user, path, @errorName(err) });
        return 500;
    };
    if (matches) return null;
    cn.w.errlog(.err, "user \"{s}\": password mismatch", .{given.user});
    return challenge(cn, realm);
}

fn challenge(cn: *Conn, realm: []const u8) u16 {
    cn.ctx.basic_realm = realm;
    return 401;
}

pub fn writeChallenge(w: *std.Io.Writer, realm: []const u8) !void {
    try w.writeAll("WWW-Authenticate: Basic realm=\"");
    for (realm) |ch| switch (ch) {
        '"', '\\' => try w.print("\\{c}", .{ch}),
        0...0x1f, 0x7f => {}, // a control byte could end the header line
        else => try w.writeByte(ch),
    };
    try w.writeAll("\"\r\n");
}

/// A repeated header is ambiguous: another server on the way may read the other one.
fn singleHeader(cn: *Conn, name: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (cn.req.headers[0..cn.req.nheaders]) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) {
        if (found != null) return null;
        found = h.value;
    };
    return found;
}

fn readFile(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    const name = try a.dupeSentinel(u8, path, 0);
    // Not blocking, so a FIFO put in place of the file cannot stop the worker.
    const fd = c.open(name, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true });
    if (fd < 0) return switch (os.errnoNow()) {
        .NOENT => error.FileNotFound,
        .ACCES => error.AccessDenied,
        else => error.OpenFailed,
    };
    defer _ = c.close(fd);
    const meta = os.fstat(fd) orelse return error.ReadFailed;
    if (meta.kind != .file) return error.NotRegularFile;
    if (meta.size > max_file_bytes) return error.FileTooBig;
    const text = try a.alloc(u8, @intCast(meta.size));
    var used: usize = 0;
    while (used < text.len) {
        const n = c.read(fd, text[used..].ptr, text.len - used);
        if (n < 0) {
            if (os.errnoNow() == .INTR) continue;
            return error.ReadFailed;
        }
        if (n == 0) break;
        used += @intCast(n);
    }
    return text[0..used];
}

test "the realm cannot leave its quotes or its line" {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeChallenge(&w, "a \"b\"\r\nX: \\y");
    try std.testing.expectEqualStrings("WWW-Authenticate: Basic realm=\"a \\\"b\\\"X: \\\\y\"\r\n", w.buffered());
}
