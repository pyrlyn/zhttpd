//! `htpasswd` files and `Authorization: Basic` credentials.
//! Hashes: bcrypt (`$2a$`, `$2b$`, `$2y$`), `$apr1$`, `$1$`, `$5$`, `$6$`, `{SHA}`, `{SSHA}`
//! and `{PLAIN}`. Everything runs without libc's crypt(), so each platform accepts the same.
const std = @import("std");
const Md5 = std.crypto.hash.Md5;
const Sha1 = std.crypto.hash.Sha1;
const sha2 = std.crypto.hash.sha2;

pub const Credentials = struct { user: []const u8, password: []const u8 };

/// Parses the value of an `Authorization` header. The password may contain `:`.
pub fn credentials(a: std.mem.Allocator, header: []const u8) error{OutOfMemory}!?Credentials {
    const scheme = "Basic ";
    if (header.len < scheme.len or !std.ascii.eqlIgnoreCase(header[0..scheme.len], scheme)) return null;
    const text = std.mem.trimEnd(u8, std.mem.trim(u8, header[scheme.len..], " "), "=");
    const decoder = std.base64.standard_no_pad.Decoder;
    const out = try a.alloc(u8, decoder.calcSizeForSlice(text) catch return null);
    decoder.decode(out, text) catch return null;
    const colon = std.mem.indexOfScalar(u8, out, ':') orelse return null;
    if (colon == 0) return null;
    // RFC 7617 forbids control characters; `$remote_user` also goes into headers and logs.
    for (out) |ch| if (std.ascii.isControl(ch)) return null;
    return .{ .user = out[0..colon], .password = out[colon + 1 ..] };
}

/// The hash stored for `user` in the text of a password file, null when it is not listed.
pub fn lookup(text: []const u8, user: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or line[0] == '#') continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (!std.mem.eql(u8, line[0..colon], user)) continue;
        const rest = line[colon + 1 ..];
        // Anything after another colon is a comment.
        return rest[0 .. std.mem.indexOfScalar(u8, rest, ':') orelse rest.len];
    }
    return null;
}

pub const VerifyError = error{ OutOfMemory, UnsupportedHash };

pub fn verify(a: std.mem.Allocator, password: []const u8, hash: []const u8) VerifyError!bool {
    if (std.mem.startsWith(u8, hash, "{PLAIN}")) return equal(password, hash[7..]);
    if (std.mem.startsWith(u8, hash, "{SHA}")) return verifySha1(password, hash[5..], false);
    if (std.mem.startsWith(u8, hash, "{SSHA}")) return verifySha1(password, hash[6..], true);
    if (std.mem.startsWith(u8, hash, "$2")) {
        if (hash.len <= 4 or std.mem.indexOfScalar(u8, "aby", hash[2]) == null) return error.UnsupportedHash;
        // `a`, `b` and `y` name the same algorithm; the library compares with `b`.
        const same = try a.dupe(u8, hash);
        defer a.free(same);
        same[2] = 'b';
        // Long passwords are cut at 72 bytes, as crypt() does.
        std.crypto.pwhash.bcrypt.strVerify(same, password, .{ .silently_truncate_password = true }) catch |err| return switch (err) {
            error.PasswordVerificationFailed => false,
            else => error.UnsupportedHash,
        };
        return true;
    }
    var buf: [128]u8 = undefined;
    if (std.mem.startsWith(u8, hash, "$apr1$")) return equal(try md5Crypt(&buf, password, hash, "$apr1$"), hash);
    if (std.mem.startsWith(u8, hash, "$1$")) return equal(try md5Crypt(&buf, password, hash, "$1$"), hash);
    if (std.mem.startsWith(u8, hash, "$5$")) return equal(try shaCrypt(sha2.Sha256, a, &buf, password, hash), hash);
    if (std.mem.startsWith(u8, hash, "$6$")) return equal(try shaCrypt(sha2.Sha512, a, &buf, password, hash), hash);
    return error.UnsupportedHash;
}

/// Takes the same time wherever the first difference is.
fn equal(x: []const u8, y: []const u8) bool {
    if (x.len != y.len) return false;
    var diff: u8 = 0;
    for (x, y) |p, q| diff |= p ^ q;
    return diff == 0;
}

fn verifySha1(password: []const u8, encoded: []const u8, salted: bool) VerifyError!bool {
    const max_salt = 64;
    const decoder = std.base64.standard_no_pad.Decoder;
    const text = std.mem.trimEnd(u8, encoded, "=");
    var buf: [Sha1.digest_length + max_salt]u8 = undefined;
    const size = decoder.calcSizeForSlice(text) catch return error.UnsupportedHash;
    if (size < Sha1.digest_length or size > buf.len or (!salted and size != Sha1.digest_length)) return error.UnsupportedHash;
    decoder.decode(buf[0..size], text) catch return error.UnsupportedHash;
    var h: Sha1 = .init(.{});
    h.update(password);
    h.update(buf[Sha1.digest_length..size]);
    var digest: [Sha1.digest_length]u8 = undefined;
    h.final(&digest);
    return equal(&digest, buf[0..Sha1.digest_length]);
}

/// crypt()'s base64: its own alphabet, least significant bits first.
fn encode64(w: *std.Io.Writer, value: u32, digits: u32) std.Io.Writer.Error!void {
    const alphabet = "./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
    var v = value;
    for (0..digits) |_| {
        try w.writeByte(alphabet[v & 0x3f]);
        v >>= 6;
    }
}

fn triple(d: []const u8, hi: usize, mid: usize, lo: usize) u32 {
    return @as(u32, d[hi]) << 16 | @as(u32, d[mid]) << 8 | d[lo];
}

/// Feeds `len` bytes of `block` repeated.
fn updateCycled(h: anytype, block: []const u8, len: usize) void {
    var left = len;
    while (left > 0) {
        const n = @min(left, block.len);
        h.update(block[0..n]);
        left -= n;
    }
}

/// `$1$` and Apache's `$apr1$`: the same 1000 rounds with a different prefix.
fn md5Crypt(buf: []u8, password: []const u8, hash: []const u8, comptime magic: []const u8) VerifyError![]const u8 {
    const max_salt = 8;
    const rounds = 1000;
    const rest = hash[magic.len..];
    const end = std.mem.indexOfScalar(u8, rest, '$') orelse return error.UnsupportedHash;
    const salt = rest[0..@min(end, max_salt)];

    var d: [Md5.digest_length]u8 = undefined;
    var alternate: Md5 = .init(.{});
    for ([_][]const u8{ password, salt, password }) |part| alternate.update(part);
    alternate.final(&d);

    var h: Md5 = .init(.{});
    for ([_][]const u8{ password, magic, salt }) |part| h.update(part);
    updateCycled(&h, &d, password.len);
    var n = password.len;
    while (n > 0) : (n >>= 1) h.update(if (n & 1 != 0) "\x00" else password[0..1]);
    h.final(&d);

    for (0..rounds) |i| {
        var r: Md5 = .init(.{});
        r.update(if (i & 1 != 0) password else &d);
        if (i % 3 != 0) r.update(salt);
        if (i % 7 != 0) r.update(password);
        r.update(if (i & 1 != 0) &d else password);
        r.final(&d);
    }

    var w: std.Io.Writer = .fixed(buf);
    writeMd5(&w, magic, salt, &d) catch return error.UnsupportedHash;
    return w.buffered();
}

fn writeMd5(w: *std.Io.Writer, magic: []const u8, salt: []const u8, d: []const u8) !void {
    try w.print("{s}{s}$", .{ magic, salt });
    for ([_][3]u8{ .{ 0, 6, 12 }, .{ 1, 7, 13 }, .{ 2, 8, 14 }, .{ 3, 9, 15 }, .{ 4, 10, 5 } }) |t| try encode64(w, triple(d, t[0], t[1], t[2]), 4);
    try encode64(w, d[11], 2);
}

/// Ulrich Drepper's SHA-crypt with the optional `rounds=N$` field.
fn shaCrypt(comptime H: type, a: std.mem.Allocator, buf: []u8, password: []const u8, hash: []const u8) VerifyError![]const u8 {
    const max_salt = 16;
    const default_rounds = 5000;
    const min_rounds = 1000;
    const max_rounds = 999_999_999;
    const rounds_field = "rounds=";
    var rest = hash[3..];
    var rounds: ?u32 = null;
    if (std.mem.startsWith(u8, rest, rounds_field)) {
        const end = std.mem.indexOfScalar(u8, rest, '$') orelse return error.UnsupportedHash;
        const wanted = std.fmt.parseInt(u32, rest[rounds_field.len..end], 10) catch return error.UnsupportedHash;
        rounds = std.math.clamp(wanted, min_rounds, max_rounds);
        rest = rest[end + 1 ..];
    }
    const end = std.mem.indexOfScalar(u8, rest, '$') orelse return error.UnsupportedHash;
    const salt = rest[0..@min(end, max_salt)];

    var d: [H.digest_length]u8 = undefined;
    var alternate: H = .init(.{});
    for ([_][]const u8{ password, salt, password }) |part| alternate.update(part);
    alternate.final(&d);

    var h: H = .init(.{});
    h.update(password);
    h.update(salt);
    updateCycled(&h, &d, password.len);
    var n = password.len;
    while (n > 0) : (n >>= 1) h.update(if (n & 1 != 0) &d else password);
    h.final(&d);

    // The password and the salt, each replaced by as many bytes of its own digest.
    var t: [H.digest_length]u8 = undefined;
    var hp: H = .init(.{});
    for (0..password.len) |_| hp.update(password);
    hp.final(&t);
    const p = try a.alloc(u8, password.len);
    defer a.free(p);
    for (p, 0..) |*byte, i| byte.* = t[i % t.len];
    var hs: H = .init(.{});
    for (0..16 + @as(usize, d[0])) |_| hs.update(salt);
    hs.final(&t);
    const s = t[0..salt.len];

    for (0..rounds orelse default_rounds) |i| {
        var r: H = .init(.{});
        r.update(if (i & 1 != 0) p else &d);
        if (i % 3 != 0) r.update(s);
        if (i % 7 != 0) r.update(p);
        r.update(if (i & 1 != 0) &d else p);
        r.final(&d);
    }

    var w: std.Io.Writer = .fixed(buf);
    writeSha(H, &w, rounds, salt, &d) catch return error.UnsupportedHash;
    return w.buffered();
}

fn writeSha(comptime H: type, w: *std.Io.Writer, rounds: ?u32, salt: []const u8, d: []const u8) !void {
    const long = H.digest_length == 64;
    try w.writeAll(if (long) "$6$" else "$5$");
    if (rounds) |r| try w.print("rounds={d}$", .{r});
    try w.print("{s}$", .{salt});
    // Three columns of the digest, rotated by one column each time.
    const groups: usize = d.len / 3;
    var column: [3]usize = .{ 0, groups, 2 * groups };
    for (0..groups) |i| {
        try encode64(w, triple(d, column[0] + i, column[1] + i, column[2] + i), 4);
        const x, const y, const z = column;
        column = if (long) .{ y, z, x } else .{ z, x, y };
    }
    if (long) try encode64(w, d[63], 2) else try encode64(w, @as(u32, d[31]) << 8 | d[30], 3);
}

test "every documented hash accepts its password and nothing else" {
    const t = std.testing;
    const phrase = "correct horse: battery";
    const cases = [_]struct { password: []const u8, hash: []const u8 }{
        .{ .password = phrase, .hash = "$apr1$saltsalt$voRShzMAFKf107t9MT50w1" },
        .{ .password = phrase, .hash = "$1$saltsalt$.xGNKpP1brxZfI8/heO911" },
        .{ .password = phrase, .hash = "$5$saltsalt$WaJsz.UY7pZAVJlMKfqmvLfW4Md5kbsWaqtas9XN0XA" },
        .{ .password = phrase, .hash = "$6$saltsalt$jXNO.57NkqO01aQm.6sHTsPYy0cNQ.B.1eQbXlRsRhuKEOGkyTZweQY4DtmismkxtK3iFdd2FrUiJpmdmxFUi0" },
        .{ .password = "", .hash = "$apr1$xx$aGHxR9NsG1buO7l/rFJjm1" },
        .{ .password = &@as([150]u8, @splat('x')), .hash = "$6$0123456789abcdef$cDRlQU0CtkI3l.ftvv4TqLHSHrXdKnj.e3uiX9Ks4B/qjMHS8ZDcqQj6e4WqW9h/RBw9gSQ/S4PWEvq5XrXY21" },
        .{ .password = "secret", .hash = "$5$rounds=1234$saltstring$ZOULjQTUHEKr0TZy95SRZhJXrYe.bGKvS3zomKKsX./" },
        .{ .password = "secret", .hash = "$2y$05$abcdefghijklmnopqrstuuOQiyCxlgf/oeuTqixKmWdcYUh4Hjl0a" },
        .{ .password = "secret", .hash = "{SHA}5en6G6MezRroT3XKqkdPOmY/BfQ=" },
        .{ .password = "secret", .hash = "{SSHA}gVK8WC9YyFT1gMsQHTGCgT3sSv5zYWx0" },
        .{ .password = "secret", .hash = "{PLAIN}secret" },
    };
    for (cases) |case| {
        try t.expect(try verify(t.allocator, case.password, case.hash));
        try t.expect(!try verify(t.allocator, "wrong", case.hash));
        try t.expect(!try verify(t.allocator, "secret\x00", case.hash));
    }
    // An unknown or damaged hash is an error, never a match.
    for ([_][]const u8{ "", "secret", "rqXexS6ZhobKA", "$6$nosaltend", "$7$x$y", "{SHA}!!", "{SHA}AAAA", "$2y$05$short" }) |hash|
        try t.expectError(error.UnsupportedHash, verify(t.allocator, "secret", hash));
}

test "credentials and password file lines" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = (try credentials(a, "basic  YWxpY2U6YTpi")).?; // alice:a:b
    try t.expectEqualStrings("alice", got.user);
    try t.expectEqualStrings("a:b", got.password);
    // Wrong scheme, no colon, empty user, bad base64, NUL byte, line feed.
    for ([_][]const u8{ "", "Basic", "Bearer YTpi", "Basic YWJj", "Basic OmI=", "Basic *", "Basic YQA6Yg==", "Basic YQo6Yg==" }) |header|
        try t.expect(try credentials(a, header) == null);

    const file = "# users\r\nalice:{PLAIN}one:comment\r\n\nbob:two\nnocolon\n#eve:three\n";
    try t.expectEqualStrings("{PLAIN}one", lookup(file, "alice").?);
    try t.expectEqualStrings("two", lookup(file, "bob").?);
    for ([_][]const u8{ "ali", "#eve", "nocolon", "" }) |user| try t.expect(lookup(file, user) == null);
}
