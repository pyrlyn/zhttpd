//! Request policies shared by static, configured responses and native applications.
const std = @import("std");
const Conn = @import("conn.zig").Conn;
const handler = @import("handler.zig");
const auth = @import("../http/auth.zig");
const config = @import("../http/config.zig");
const vars = @import("vars.zig");
const basic_auth = @import("basic_auth.zig");
const Limiter = @import("../http/limiter.zig").Limiter;
pub fn methodAllowed(methods: []const []const u8, method: []const u8) bool {
    if (methods.len == 0) return true;
    for (methods) |m| if (std.mem.eql(u8, m, method) or (std.mem.eql(u8, method, "HEAD") and std.mem.eql(u8, m, "GET"))) return true;
    return false;
}
fn contains(values: []const []const u8, value: []const u8, insensitive: bool) bool {
    for (values) |v| if (if (insensitive) std.ascii.eqlIgnoreCase(v, value) else std.mem.eql(u8, v, value)) return true;
    return false;
}
fn origin(cn: *Conn) ?[]const u8 {
    const raw = cn.req.header("origin") orelse return null;
    const cors = cn.ctx.conf.cors;
    if (contains(cors.origins, raw, false)) return raw;
    if (!cors.credentials and contains(cors.origins, "*", false)) return "*";
    return null;
}
pub fn headers(cn: *Conn, w: *std.Io.Writer) !void {
    const cors = cn.ctx.conf.cors;
    if (cors.origins.len == 0) return;
    try w.writeAll("Vary: Origin\r\n");
    if (origin(cn)) |o| {
        try w.print("Access-Control-Allow-Origin: {s}\r\n", .{o});
        if (cors.credentials) try w.writeAll("Access-Control-Allow-Credentials: true\r\n");
        if (cn.req.method == .OPTIONS and cn.req.header("access-control-request-method") != null) {
            try w.writeAll("Vary: Access-Control-Request-Method, Access-Control-Request-Headers\r\nAccess-Control-Allow-Methods: ");
            for (cors.methods, 0..) |m, i| {
                if (i > 0) try w.writeAll(", ");
                try w.writeAll(m);
            }
            try w.writeAll("\r\nAccess-Control-Allow-Headers: ");
            for (cors.headers, 0..) |h, i| {
                if (i > 0) try w.writeAll(", ");
                try w.writeAll(h);
            }
            try w.print("\r\nAccess-Control-Max-Age: {d}\r\n", .{cors.max_age});
        }
    }
}
pub fn check(cn: *Conn) bool {
    const lc = cn.ctx.conf;
    if (lc.rate_limit > 0 and cn.rate_conf != lc) {
        var peer: [64]u8 = undefined;
        const key = std.hash.Wyhash.hash(@intFromPtr(lc), cn.peer.formatIp(&peer));
        if (!cn.w.rates.allow(key, cn.w.now_ms, lc.rate_limit, lc.rate_burst)) {
            handler.finalizeExtra(cn, 429, "Retry-After: 1\r\n");
            return false;
        }
        cn.rate_conf = lc;
    }
    if (lc.cors.origins.len > 0 and cn.req.header("origin") != null) {
        if (origin(cn) == null) {
            handler.finalize(cn, 403);
            return false;
        }
        if (cn.req.method == .OPTIONS) if (cn.req.header("access-control-request-method")) |method| {
            if (!contains(lc.cors.methods, method, false) or !methodAllowed(lc.methods, method)) {
                handler.finalize(cn, 403);
                return false;
            }
            var requested = std.mem.splitScalar(u8, cn.req.header("access-control-request-headers") orelse "", ',');
            while (requested.next()) |raw| {
                const h = std.mem.trim(u8, raw, " \t");
                if (h.len != 0 and !contains(lc.cors.headers, h, true)) {
                    handler.finalize(cn, 403);
                    return false;
                }
            }
            handler.writeSimple(cn, 204, null, "", "");
            return false;
        };
    }
    if (!methodAllowed(lc.methods, cn.req.method_raw)) {
        var out: std.Io.Writer.Allocating = .init(cn.arena());
        out.writer.writeAll("Allow: ") catch {};
        var methods: std.ArrayList([]const u8) = .empty;
        for (cn.ctx.srv.locations) |loc| {
            const current = cn.ctx.loc orelse continue;
            if (loc.kind != current.kind or !std.mem.eql(u8, loc.name, current.name)) continue;
            for (loc.conf.methods) |m| if (!contains(methods.items, m, false)) {
                methods.append(cn.arena(), m) catch {};
            };
        }
        if (methods.items.len == 0) methods.appendSlice(cn.arena(), lc.methods) catch {};
        if (contains(methods.items, "GET", false) and !contains(methods.items, "HEAD", false)) methods.append(cn.arena(), "HEAD") catch {};
        for (methods.items, 0..) |m, i| {
            if (i > 0) out.writer.writeAll(", ") catch {};
            out.writer.writeAll(m) catch {};
        }
        out.writer.writeAll("\r\n") catch {};
        handler.finalizeExtra(cn, 405, out.written());
        return false;
    }
    if (lc.jwt) |jwt| {
        var authorization_count: usize = 0;
        for (cn.req.headers[0..cn.req.nheaders]) |h| if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
            authorization_count += 1;
        };
        if (authorization_count != 1) {
            handler.finalizeExtra(cn, 401, "WWW-Authenticate: Bearer\r\n");
            return false;
        }
        const value = cn.req.header("authorization") orelse "";
        if (value.len < 7 or !std.ascii.eqlIgnoreCase(value[0..7], "Bearer ")) {
            handler.finalizeExtra(cn, 401, "WWW-Authenticate: Bearer\r\n");
            return false;
        }
        cn.identity = auth.verify(cn.appAllocator(), value[7..], jwt, cn.w.wall_sec) catch |err| {
            handler.finalizeExtra(cn, if (err == error.Forbidden) 403 else if (err == error.OutOfMemory or err == error.InvalidAuthPolicy) 500 else 401, "WWW-Authenticate: Bearer\r\n");
            return false;
        };
    }
    if (lc.health) {
        handler.writeSimple(cn, 200, "application/json", "{\"status\":\"ok\"}\n", "Cache-Control: no-store\r\n");
        return false;
    }
    return true;
}
/// Per-worker state of the native `rate_limit`. Colliding active peers are rejected, never evicted.
pub const Rates = struct {
    const slots = 4096;
    /// Mapped by the first limited request: most workers never limit.
    limiter: Limiter = .{},
    pub fn deinit(r: *Rates) void {
        r.limiter.deinit();
    }
    pub fn allow(r: *Rates, key: u64, now_ms: i64, rate: u32, burst: u32) bool {
        // Without a table nothing can be counted, so nothing is allowed.
        if (r.limiter.slots.len == 0) r.limiter = Limiter.init(slots, false) catch return false;
        return r.limiter.allow(key, microseconds(now_ms), std.time.us_per_s / @as(u64, rate), burst);
    }
};
fn microseconds(ms: i64) u64 {
    return @as(u64, @intCast(@max(0, ms))) * std.time.us_per_ms;
}
/// nginx's pre-access phase: `limit_req`, once per request.
pub fn limited(cn: *Conn) bool {
    const lc = cn.ctx.conf;
    if (lc.limit_reqs.len == 0 or cn.ctx.limited) return false;
    cn.ctx.limited = true;
    for (lc.limit_reqs) |limit| {
        const zone = limit.zone;
        const key = vars.eval(cn.arena(), cn.ctx, zone.key) catch {
            handler.finalize(cn, 500);
            return true;
        };
        if (key.len == 0) continue;
        // nginx lets `burst` requests exceed the rate, on top of the one the rate allows.
        if (zone.limiter.allow(zone.limiter.hash(key), microseconds(cn.w.now_ms), zone.interval_us, limit.burst +| 1)) continue;
        cn.w.errlog(.err, "limiting requests{s} by zone \"{s}\"", .{ if (lc.limit_req_dry_run) ", dry run," else "", zone.name });
        if (lc.limit_req_dry_run) continue;
        handler.finalize(cn, lc.limit_req_status);
        return true;
    }
    return false;
}
const Rule = enum { allowed, denied, none };
fn matchRules(cn: *Conn, rules: []const config.AccessRule) Rule {
    for (rules) |r| if (r.all or r.cidr.contains(cn.peer)) return if (r.allow) .allowed else .denied;
    return .none;
}
/// nginx's access phase: `allow`/`deny`, `limit_except`, `auth_basic` and `satisfy`.
/// Returns the status that ends the request, null when it may go on.
pub fn denied(cn: *Conn) ?u16 {
    const lc = cn.ctx.conf;
    var rule = matchRules(cn, lc.access);
    var auth_conf = lc.basic_auth;
    if (lc.limit_except) |le| if (!methodAllowed(le.methods, cn.req.method_raw)) {
        const inner = matchRules(cn, le.access);
        if (inner == .denied or rule == .none) rule = inner;
        if (le.auth_set) auth_conf.realm = le.auth.realm;
        if (le.auth.user_file) |file| auth_conf.user_file = file;
    };
    if (rule == .allowed and lc.satisfy == .any) return null;
    if (rule == .denied and lc.satisfy == .all) return forbidden(cn);
    const realm = vars.eval(cn.arena(), cn.ctx, auth_conf.realm orelse return if (rule == .denied) forbidden(cn) else null) catch return 500;
    if (std.mem.eql(u8, realm, "off")) return if (rule == .denied) forbidden(cn) else null;
    return basic_auth.check(cn, realm, auth_conf.user_file);
}
fn forbidden(cn: *Conn) u16 {
    cn.w.errlog(.err, "access forbidden by rule", .{});
    return 403;
}
test "rate refill, burst and collisions cannot bypass quota" {
    var rates: Rates = .{};
    defer rates.deinit();
    try std.testing.expect(rates.allow(1, 1000, 2, 2));
    try std.testing.expect(!rates.allow(4097, 1000, 1000000, 1));
    try std.testing.expect(rates.allow(1, 1000, 2, 2));
    try std.testing.expect(!rates.allow(1, 1000, 2, 2));
    try std.testing.expect(!rates.allow(4097, 1000, 2, 2));
    try std.testing.expect(rates.allow(1, 1500, 2, 2));
}

pub fn validate(lc: *const config.LocConf) !void {
    if (lc.idempotency and lc.application == null) return error.IdempotencyRequiresNativeHandler;
    if (lc.rate_burst == 0 or lc.rate_burst > 1000000 or lc.rate_limit > 1000000) return error.InvalidRateLimit;
    if (lc.jwt) |jwt| if (jwt.secret.len < 32 or jwt.issuer.len == 0 or jwt.audience.len == 0) return error.InvalidAuthPolicy;
    for (lc.cors.origins) |value| {
        if (value.len == 0) return error.InvalidCors;
        if (lc.cors.credentials and std.mem.eql(u8, value, "*")) return error.InvalidCors;
        for (value) |ch| if (ch < 0x21 or ch > 0x7e) return error.InvalidCors;
    }
    for ([_][]const []const u8{ lc.cors.methods, lc.cors.headers }) |values| for (values) |value| {
        if (value.len == 0) return error.InvalidCors;
        for (value) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return error.InvalidCors;
    };
}
pub fn validateLocations(locs: []const *config.Location) !void {
    for (locs) |loc| {
        try validate(loc.conf);
        try validateLocations(loc.children);
    }
}
