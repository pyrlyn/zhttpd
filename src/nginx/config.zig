//! Semantic configuration built from the nginx.conf AST.
//!
//! Inheritance follows nginx's merge rules: a level starts as a copy of its parent
//! (http -> server -> location -> nested location / if); list directives (`add_header`,
//! `error_page`, `proxy_set_header`, `allow`/`deny`, `index`, `access_log`) are inherited
//! only when the current level defines none of them; `try_files`, `proxy_pass`, `alias`,
//! `internal` and rewrite-module statements are never inherited.
//! Simple directives of a level are applied before its nested blocks are built, so their
//! position in the file relative to `location` blocks does not matter (as in nginx).
const std = @import("std");
const os = @import("http").os;
const Regex = @import("http").regex.Regex;
const parser = @import("parser.zig");
const Directive = parser.Directive;
const Diag = @import("http").diag.Diag;
const dirs = @import("directives.zig");
const Limiter = @import("http").limiter.Limiter;
const expr = @import("expr.zig");
const Expr = expr.Expr;
const addr_mod = @import("http").addr;
const Addr = addr_mod.Addr;
const Cidr = addr_mod.Cidr;

pub const Error = error{ ConfigFailed, OutOfMemory, BadVariable };

pub const Options = struct {
    /// `-p`: prefix for relative paths (root, logs, pid).
    prefix: []const u8,
    /// Directory of the main config file: prefix for `include` and certificates.
    conf_prefix: []const u8,
    /// `--strict`: unknown directives are errors.
    strict: bool = false,
    /// Do not report "accepted but ignored" directives (they are still counted).
    quiet_ignored: bool = false,
    sources: ?*@import("http").config_watch.Sources = null,
};

const runtime = @import("http").config;
pub const Mime = runtime.Mime;
pub const ErrorPage = runtime.ErrorPage;
pub const AddHeader = runtime.AddHeader;
pub const HeaderSet = runtime.HeaderSet;
pub const AccessRule = runtime.AccessRule;
pub const LogFormat = runtime.LogFormat;
pub const AccessLog = runtime.AccessLog;
pub const Expires = runtime.Expires;
pub const Upstream = runtime.Upstream;
pub const Peer = runtime.Peer;
const tls_enabled = @import("http").server.tls.enabled;
pub const Proxy = runtime.Proxy;
pub const CondKind = runtime.CondKind;
pub const Cond = runtime.Cond;
pub const RewriteFlag = runtime.RewriteFlag;
pub const Stmt = runtime.Stmt;
pub const IfModifiedSince = runtime.IfModifiedSince;
pub const ServerTokens = runtime.ServerTokens;
pub const LimitExcept = runtime.LimitExcept;
pub const LimitReq = runtime.LimitReq;
pub const LimitZone = runtime.LimitZone;
pub const LocConf = runtime.LocConf;
pub const OpenFileCache = runtime.OpenFileCache;
pub const LocKind = runtime.LocKind;
pub const Location = runtime.Location;
pub const ServerName = runtime.ServerName;
pub const SessionCache = runtime.SessionCache;
pub const Tls = runtime.Tls;
pub const Server = runtime.Server;
pub const ListenOpts = runtime.ListenOpts;
pub const Listen = runtime.Listen;
pub const MapRegex = runtime.MapRegex;
pub const Map = runtime.Map;
pub const ErrorLog = runtime.ErrorLog;
pub const Config = runtime.Config;

const SetFlags = packed struct {
    index: bool = false,
    error_page: bool = false,
    add_header: bool = false,
    access: bool = false,
    access_log: bool = false,
    proxy_set_header: bool = false,
    fastcgi_param: bool = false,
    proxy_hide: bool = false,
    limit_req: bool = false,
};

// ------------------------------------------------------------------ builder

const PendingListen = struct { addr: Addr, opts: ListenOpts, server: *Server };
const PendingProxy = struct { conf: *LocConf, target: []const u8, d: *const Directive };
const IfConf = struct { parent: *const LocConf, conf: *LocConf };

const Builder = struct {
    a: std.mem.Allocator,
    gpa: std.mem.Allocator,
    diag: *Diag,
    opts: Options,
    cfg: *Config,
    http_tls: Tls = .{},
    http_http2: bool = false,
    http_http3: bool = true,
    http_quic_retry: bool = false,
    http_header_timeout_ms: u32 = 60_000,
    http_merge_slashes: bool = true,
    servers: std.ArrayList(*Server) = .empty,
    upstreams: std.ArrayList(*Upstream) = .empty,
    maps: std.ArrayList(Map) = .empty,
    log_formats: std.ArrayList(*LogFormat) = .empty,
    limit_zones: std.ArrayList(*LimitZone) = .empty,
    pending_listens: std.ArrayList(PendingListen) = .empty,
    pending_proxies: std.ArrayList(PendingProxy) = .empty,
    if_confs: std.ArrayList(IfConf) = .empty,
    warned: std.StringHashMapUnmanaged(void) = .empty,
    failed: bool = false,
    merge_flags: std.AutoHashMapUnmanaged(*LocConf, SetFlags) = .empty,

    fn emerg(b: *Builder, d: *const Directive, comptime fmt: []const u8, args: anytype) void {
        b.diag.add(.emerg, d.file, d.line, fmt, args);
        b.failed = true;
    }
    fn warn(b: *Builder, d: *const Directive, comptime fmt: []const u8, args: anytype) void {
        b.diag.add(.warn, d.file, d.line, fmt, args);
    }

    fn fullPath(b: *Builder, p: []const u8) ![]const u8 {
        return parser.fullName(b.a, b.opts.prefix, p);
    }

    /// Certificates are relative to the conf prefix (like nginx).
    fn fullConfPath(b: *Builder, p: []const u8) ![]const u8 {
        return parser.fullName(b.a, b.opts.conf_prefix, p);
    }

    /// Validate a directive against the table for `ctx`. Returns the spec when the
    /// directive should be processed further, null when it is ignored/unknown/invalid.
    fn check(b: *Builder, d: *const Directive, ctx: dirs.Ctx) ?*const dirs.Spec {
        const spec = dirs.lookup(d.name, ctx) orelse {
            if (b.opts.strict) {
                b.emerg(d, "unknown directive \"{s}\"", .{d.name});
            } else {
                b.cfg.unknown_count += 1;
                b.warn(d, "unknown directive \"{s}\" ignored", .{d.name});
            }
            return null;
        };
        if (!spec.ctx.has(ctx)) {
            b.emerg(d, "\"{s}\" directive is not allowed here", .{d.name});
            return null;
        }
        if (spec.block and d.block == null) {
            b.emerg(d, "directive \"{s}\" has no opening \"{{\"", .{d.name});
            return null;
        }
        if (!spec.block and d.block != null) {
            b.emerg(d, "directive \"{s}\" is not terminated by \";\"", .{d.name});
            return null;
        }
        if (!dirs.argsOk(spec.args, d.args.len)) {
            b.emerg(d, "invalid number of arguments in \"{s}\" directive", .{d.name});
            return null;
        }
        if (spec.args == .flag and !(eq(d.args[0], "on") or eq(d.args[0], "off"))) {
            b.emerg(d, "invalid value \"{s}\" in \"{s}\" directive, it must be \"on\" or \"off\"", .{ d.args[0], d.name });
            return null;
        }
        if (spec.status == .ignored) {
            b.cfg.ignored_count += 1;
            const gop = b.warned.getOrPut(b.a, d.name) catch return null;
            if (!gop.found_existing and !b.opts.quiet_ignored)
                b.warn(d, "\"{s}\" directive is not implemented by zhttpd, ignored{s}{s}", .{ d.name, if (spec.note.len > 0) ": " else "", spec.note });
            return null;
        }
        if (spec.status == .refused) {
            if (!eq(d.args[0], "off")) b.emerg(d, "\"{s}\" is not implemented by zhttpd ({s}); without it the server would be open, so remove the directive or protect the server another way", .{ d.name, spec.note });
            return null;
        }
        return spec;
    }

    fn flag(d: *const Directive) bool {
        return eq(d.args[0], "on");
    }

    fn compileExpr(b: *Builder, d: *const Directive, s: []const u8) Expr {
        return expr.compile(b.a, s) catch {
            b.emerg(d, "invalid variable name in \"{s}\"", .{s});
            return .{ .parts = &.{}, .raw = s };
        };
    }

    fn compileRegex(b: *Builder, d: *const Directive, pat: []const u8, icase: bool) ?*Regex {
        const re = b.a.create(Regex) catch return null;
        re.* = Regex.compile(b.a, pat, icase) catch {
            b.emerg(d, "regular expression \"{s}\" is not supported by the zhttpd regex engine (backreferences, lookbehind and atomic groups are not implemented)", .{pat});
            return null;
        };
        return re;
    }

    // ---- main

    fn buildMain(b: *Builder, root: []Directive) Error!void {
        const ctx: dirs.Ctx = .{ .main = true };
        for (root) |*d| {
            _ = b.check(d, ctx) orelse continue;
            const n = d.name;
            if (eq(n, "worker_processes")) {
                if (eq(d.args[0], "auto")) {
                    b.cfg.worker_processes = os.ncpu();
                } else {
                    b.cfg.worker_processes = std.fmt.parseInt(u32, d.args[0], 10) catch {
                        b.emerg(d, "invalid value \"{s}\" in \"worker_processes\" directive", .{d.args[0]});
                        continue;
                    };
                }
            } else if (eq(n, "worker_rlimit_nofile")) {
                b.cfg.worker_rlimit_nofile = std.fmt.parseInt(u64, d.args[0], 10) catch null;
            } else if (eq(n, "pid")) {
                b.cfg.pid_path = if (eq(d.args[0], "off")) null else try b.fullPath(d.args[0]);
            } else if (eq(n, "error_log")) {
                b.cfg.error_log = try b.parseErrorLog(d);
            } else if (eq(n, "user")) {
                if (!try setUser(b.cfg, d, b.diag)) b.failed = true;
            } else if (eq(n, "events")) {
                try b.buildEvents(d.block.?);
            } else if (eq(n, "http")) {
                if (b.cfg.has_http) {
                    b.emerg(d, "\"http\" directive is duplicate", .{});
                    continue;
                }
                b.cfg.has_http = true;
                try b.buildHttp(d.block.?);
            }
        }
    }

    fn parseErrorLog(b: *Builder, d: *const Directive) !ErrorLog {
        var el: ErrorLog = .{ .path = "stderr" };
        const p = d.args[0];
        if (eq(p, "stderr") or eq(p, "/dev/stderr")) {} else if (std.mem.startsWith(u8, p, "syslog:") or std.mem.startsWith(u8, p, "memory:")) {
            b.emerg(d, "error_log target \"{s}\" is not supported", .{p});
        } else el.path = try b.fullPath(p);
        if (d.args.len > 2) b.emerg(d, "unsupported error_log options", .{});
        if (d.args.len > 1) el.level = @import("http").logging.level(d.args[1]) orelse blk: {
            b.emerg(d, "unknown error_log level", .{});
            break :blk 3;
        };
        return el;
    }

    fn buildEvents(b: *Builder, block: []Directive) Error!void {
        const ctx: dirs.Ctx = .{ .events = true };
        for (block) |*d| {
            _ = b.check(d, ctx) orelse continue;
            if (eq(d.name, "worker_connections")) {
                b.cfg.worker_connections = std.fmt.parseInt(u32, d.args[0], 10) catch {
                    b.emerg(d, "invalid number \"{s}\"", .{d.args[0]});
                    continue;
                };
            } else if (eq(d.name, "multi_accept")) {
                b.cfg.multi_accept = flag(d);
            } else if (eq(d.name, "use")) {
                const want = if (os.is_linux) "epoll" else "kqueue";
                if (!eq(d.args[0], want)) {
                    b.emerg(d, "invalid event type \"{s}\"", .{d.args[0]});
                    continue;
                }
                b.cfg.event_method = d.args[0];
            }
        }
    }

    // ---- http

    fn defaultLocConf(b: *Builder) !*LocConf {
        const types = try b.a.create(Mime);
        types.* = .empty;
        // nginx's built-in types when no `types` block is configured
        try types.put(b.a, "html", "text/html");
        try types.put(b.a, "gif", "image/gif");
        try types.put(b.a, "jpg", "image/jpeg");
        const lc = try b.a.create(LocConf);
        const idx = try b.a.alloc(Expr, 1);
        idx[0] = try expr.compile(b.a, "index.html");
        lc.* = .{
            .root = try expr.compile(b.a, try b.fullPath("html")),
            .index = idx,
            .access_logs = null,
            .types = types,
        };
        return lc;
    }

    /// New level inheriting from `parent`, with non-inherited fields reset.
    fn child(b: *Builder, parent: *const LocConf) !*LocConf {
        const lc = try b.a.create(LocConf);
        lc.* = parent.*;
        lc.try_files = null;
        lc.proxy = null;
        lc.alias = null;
        lc.internal = false;
        lc.unsupported_handler = null;
        lc.limit_except = null;
        return lc;
    }

    fn buildHttp(b: *Builder, block: []Directive) Error!void {
        const ctx: dirs.Ctx = .{ .http = true };
        const lc = try b.defaultLocConf();
        const combined = try b.a.create(LogFormat);
        combined.* = .{ .name = "combined", .expr = try expr.compile(b.a, "$remote_addr - $remote_user [$time_local] \"$request\" $status $body_bytes_sent \"$http_referer\" \"$http_user_agent\"") };
        try b.log_formats.append(b.a, combined);
        // text/html above this length, as in nginx, rather than the native defaults
        lc.gzip_types = &.{html_type};
        lc.gzip_min_length = 20;
        // log_format, upstream and map are global and may be referenced before their position
        for (block) |*d| {
            if (!eq(d.name, "log_format")) continue;
            _ = b.check(d, ctx) orelse continue;
            var s: std.ArrayList(u8) = .empty;
            var start: usize = 1;
            var escape: @import("http").logging.Escape = .default;
            if (d.args.len > 2 and std.mem.startsWith(u8, d.args[1], "escape=")) {
                start = 2;
                escape = std.meta.stringToEnum(@import("http").logging.Escape, d.args[1][7..]) orelse {
                    b.emerg(d, "unknown log escape mode", .{});
                    continue;
                };
            }
            for (d.args[start..]) |part| try s.appendSlice(b.a, part);
            const f = try b.a.create(LogFormat);
            f.* = .{ .name = d.args[0], .expr = b.compileExpr(d, s.items), .escape = escape };
            try b.log_formats.append(b.a, f);
        }
        const logs = try b.a.alloc(AccessLog, 1);
        logs[0] = .{ .path = try b.fullPath("logs/access.log"), .format = combined };
        lc.access_logs = logs;
        for (block) |*d| {
            if (eq(d.name, "upstream")) {
                _ = b.check(d, ctx) orelse continue;
                try b.buildUpstream(d);
            } else if (eq(d.name, "map")) {
                _ = b.check(d, ctx) orelse continue;
                try b.buildMap(d);
            } else if (eq(d.name, "limit_req_zone")) {
                _ = b.check(d, ctx) orelse continue;
                try b.buildLimitZone(d);
            }
        }
        for (block) |*d| if (eq(d.name, "limit_req_zone") and d.args.len > 0) b.warnUnmappedKey(d);
        try b.applySimple(lc, block, ctx, null);
        for (block) |*d| {
            if (!eq(d.name, "server")) continue;
            _ = b.check(d, ctx) orelse continue;
            try b.buildServer(d, lc);
        }
        b.cfg.servers = try b.servers.toOwnedSlice(b.a);
        b.cfg.upstreams = try b.upstreams.toOwnedSlice(b.a);
        b.cfg.maps = try b.maps.toOwnedSlice(b.a);
        b.cfg.log_formats = try b.log_formats.toOwnedSlice(b.a);
        b.cfg.limit_zones = try b.limit_zones.toOwnedSlice(b.a);
        try b.resolveProxies();
        try b.groupListens();
    }

    fn buildUpstream(b: *Builder, d: *const Directive) !void {
        const u = try b.a.create(Upstream);
        u.* = .{ .name = d.args[0], .peers = &.{} };
        var peers: std.ArrayList(Peer) = .empty;
        for (d.block.?) |*sd| {
            _ = b.check(sd, .{ .ups = true }) orelse continue;
            if (std.mem.startsWith(u8, sd.name, "keepalive")) b.upstreamKeepalive(u, sd);
            if (!eq(sd.name, "server")) continue;
            if (sd.args.len < 1) {
                b.emerg(sd, "invalid number of arguments in \"server\" directive", .{});
                continue;
            }
            var peer: Peer = .{};
            for (sd.args[1..]) |p| try b.serverParameter(sd, &peer, p);
            peer.effective_weight = peer.weight;
            try b.addPeers(sd, sd.args[0], 80, peer, &peers);
        }
        if (peers.items.len == 0) b.emerg(d, "no servers are inside upstream", .{});
        u.peers = try peers.toOwnedSlice(b.a);
        try b.upstreams.append(b.a, u);
    }

    fn serverParameter(b: *Builder, d: *const Directive, peer: *Peer, p: []const u8) !void {
        if (eq(p, "backup")) {
            peer.backup = true;
        } else if (eq(p, "down")) {
            peer.down = true;
        } else if (std.mem.startsWith(u8, p, "fail_timeout=")) {
            peer.fail_timeout_ms = parseTimeMs(p["fail_timeout=".len..]) orelse return b.emerg(d, "invalid parameter \"{s}\"", .{p});
        } else if (std.mem.startsWith(u8, p, "weight=")) {
            peer.weight = std.fmt.parseInt(u16, p["weight=".len..], 10) catch 0;
            if (peer.weight == 0) b.emerg(d, "invalid parameter \"{s}\"", .{p});
        } else if (std.mem.startsWith(u8, p, "max_fails=")) {
            peer.max_fails = std.fmt.parseInt(u32, p["max_fails=".len..], 10) catch return b.emerg(d, "invalid parameter \"{s}\"", .{p});
        } else if (std.mem.startsWith(u8, p, "max_conns=")) {
            peer.max_conns = std.fmt.parseInt(u32, p["max_conns=".len..], 10) catch return b.emerg(d, "invalid parameter \"{s}\"", .{p});
        } else {
            const gop = try b.warned.getOrPut(b.a, p);
            if (!gop.found_existing) b.warn(d, "upstream server parameter \"{s}\" ignored", .{p});
        }
    }

    fn upstreamKeepalive(b: *Builder, u: *Upstream, d: *const Directive) void {
        const value = d.args[0];
        if (eq(d.name, "keepalive") or eq(d.name, "keepalive_requests")) {
            const n = std.fmt.parseInt(u32, value, 10) catch return b.emerg(d, "invalid value \"{s}\" in \"{s}\" directive", .{ value, d.name });
            if (eq(d.name, "keepalive")) u.keepalive = n else u.keepalive_requests = n;
        } else {
            const ms = b.timeArg(d) orelse return;
            if (eq(d.name, "keepalive_time")) u.keepalive_time_ms = ms else u.keepalive_timeout_ms = ms;
        }
    }

    /// Appends one server for each address of `target`, all with the settings of `peer`.
    fn addPeers(b: *Builder, d: *const Directive, target: []const u8, default_port: u16, peer: Peer, out: *std.ArrayList(Peer)) !void {
        var each = peer;
        if (std.mem.startsWith(u8, target, "unix:")) {
            const path = target["unix:".len..];
            if (path.len == 0 or path[0] != '/' or path.len > runtime.unix_path_max) return b.emerg(d, "invalid Unix socket path in \"{s}\"", .{target});
            each.path = try b.a.dupeSentinel(u8, path, 0);
            return out.append(b.a, each);
        }
        var addrs: std.ArrayList(Addr) = .empty;
        try b.resolveInto(d, target, default_port, &addrs);
        for (addrs.items) |addr| {
            each.addr = addr;
            try out.append(b.a, each);
        }
    }

    /// Routes with equal settings share one set, and so its certificates and idle connections.
    fn upstreamTls(b: *Builder, settings: runtime.UpstreamTls) !*runtime.UpstreamTls {
        return runtime.shareUpstreamTls(b.cfg, b.a, settings);
    }

    fn resolveInto(b: *Builder, d: *const Directive, hostport: []const u8, default_port: u16, out: *std.ArrayList(Addr)) !void {
        if (addr_mod.parseHostPort(hostport, default_port)) |hp| {
            try out.append(b.a, hp.addr);
            return;
        }
        // hostname: resolved once via getaddrinfo (nginx also resolves at startup)
        var host = hostport;
        var port = default_port;
        if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |c| {
            port = std.fmt.parseInt(u16, hostport[c + 1 ..], 10) catch {
                b.emerg(d, "invalid port in \"{s}\"", .{hostport});
                return;
            };
            host = hostport[0..c];
        }
        if (!os.resolve(b.a, host, port, out)) {
            b.emerg(d, "host not found in \"{s}\"", .{hostport});
        }
    }

    fn buildMap(b: *Builder, d: *const Directive) !void {
        if (d.args[1].len < 2 or d.args[1][0] != '$') {
            b.emerg(d, "invalid variable name \"{s}\"", .{d.args[1]});
            return;
        }
        var m: Map = .{ .source = b.compileExpr(d, d.args[0]), .target = d.args[1][1..], .default = .{ .parts = &.{}, .raw = "" } };
        var res: std.ArrayList(MapRegex) = .empty;
        for (d.block.?) |*e| {
            if (e.block != null) {
                b.emerg(e, "unexpected \"{{\"", .{});
                continue;
            }
            if (eq(e.name, "hostnames") and e.args.len == 0) {
                m.hostnames = true;
                continue;
            }
            if (eq(e.name, "volatile") and e.args.len == 0) continue;
            if (e.args.len != 1) {
                b.emerg(e, "invalid number of the map parameters", .{});
                continue;
            }
            const val = b.compileExpr(e, e.args[0]);
            if (eq(e.name, "default")) {
                m.default = val;
            } else if (e.name.len > 1 and e.name[0] == '~') {
                const icase = e.name.len > 2 and e.name[1] == '*';
                const pat = e.name[if (icase) 2 else 1..];
                const re = b.compileRegex(e, pat, icase) orelse continue;
                try res.append(b.a, .{ .re = re, .value = val });
            } else {
                const key = if (e.name.len > 0 and e.name[0] == '\\') e.name[1..] else e.name;
                const k = if (m.hostnames) try std.ascii.allocLowerString(b.a, key) else key;
                try m.exact.put(b.a, k, val);
            }
        }
        m.regexes = try res.toOwnedSlice(b.a);
        try b.maps.append(b.a, m);
    }

    fn buildLimitZone(b: *Builder, d: *const Directive) !void {
        const zone_prefix = "zone=";
        const rate_prefix = "rate=";
        const spec = d.args[1];
        const rate = d.args[2];
        const colon = std.mem.indexOfScalar(u8, spec, ':');
        if (!std.mem.startsWith(u8, spec, zone_prefix) or colon == null or colon.? == zone_prefix.len) return b.emerg(d, "invalid zone \"{s}\", expected zone=name:size", .{spec});
        const size = parseSize(spec[colon.? + 1 ..]) orelse return b.emerg(d, "invalid zone size \"{s}\"", .{spec});
        const slots = std.math.cast(usize, size / @sizeOf(Limiter.Slot)) orelse 0;
        if (slots == 0) return b.emerg(d, "invalid zone size \"{s}\"", .{spec});
        const window: ?u64 = if (std.mem.endsWith(u8, rate, "r/s")) std.time.us_per_s else if (std.mem.endsWith(u8, rate, "r/m")) std.time.us_per_min else null;
        if (!std.mem.startsWith(u8, rate, rate_prefix) or window == null) return b.emerg(d, "invalid rate \"{s}\"", .{rate});
        const count = std.fmt.parseInt(u32, rate[rate_prefix.len .. rate.len - "r/s".len], 10) catch 0;
        if (count == 0 or count > std.time.us_per_s) return b.emerg(d, "invalid rate \"{s}\"", .{rate});
        const name = spec[zone_prefix.len..colon.?];
        for (b.limit_zones.items) |other| if (eq(other.name, name)) return b.emerg(d, "limit_req_zone \"{s}\" is duplicate", .{name});
        const zone = try b.a.create(LimitZone);
        zone.* = .{ .name = name, .key = b.compileExpr(d, d.args[0]), .slots = slots, .interval_us = window.? / count };
        try b.limit_zones.append(b.a, zone);
    }

    /// An empty key is not limited, so a name nothing defines would switch the limit off.
    fn warnUnmappedKey(b: *Builder, d: *const Directive) void {
        for (b.compileExpr(d, d.args[0]).parts) |part| if (part == .v and part.v == .named) {
            const name = part.v.named;
            for (b.maps.items) |m| {
                if (eq(m.target, name)) break;
            } else b.warn(d, "no \"map\" defines \"${s}\"; requests for which it is empty are not limited", .{name});
        };
    }

    fn limitReq(b: *Builder, d: *const Directive) ?LimitReq {
        var limit: LimitReq = .{ .zone = undefined, .burst = 0 };
        var found = false;
        for (d.args) |arg| {
            if (std.mem.startsWith(u8, arg, "zone=")) {
                for (b.limit_zones.items) |zone| if (eq(zone.name, arg["zone=".len..])) {
                    limit.zone = zone;
                    found = true;
                };
                if (!found) b.emerg(d, "unknown limit_req zone \"{s}\"", .{arg["zone=".len..]});
            } else if (std.mem.startsWith(u8, arg, "burst=")) {
                limit.burst = std.fmt.parseInt(u32, arg["burst=".len..], 10) catch return b.badLimit(d, arg);
            } else if (std.mem.startsWith(u8, arg, "delay=")) {
                _ = std.fmt.parseInt(u32, arg["delay=".len..], 10) catch return b.badLimit(d, arg);
            } else if (!eq(arg, "nodelay")) return b.badLimit(d, arg);
        }
        if (!found) b.emerg(d, "\"limit_req\" directive must have the \"zone\" parameter", .{});
        return if (found) limit else null;
    }

    fn badLimit(b: *Builder, d: *const Directive, arg: []const u8) ?LimitReq {
        b.emerg(d, "invalid parameter \"{s}\"", .{arg});
        return null;
    }

    /// `auth_basic` or `auth_basic_user_file`.
    fn applyAuth(b: *Builder, auth: *runtime.BasicAuth, d: *const Directive) !void {
        const value = d.args[0];
        if (eq(d.name, "auth_basic")) {
            auth.realm = if (eq(value, "off")) null else b.compileExpr(d, value);
        } else auth.user_file = b.compileExpr(d, if (value.len > 0 and value[0] != '$') try b.fullConfPath(value) else value);
    }

    // ---- simple (non-block) directives shared by http/server/location/if

    fn applySimple(b: *Builder, lc: *LocConf, block: []Directive, ctx: dirs.Ctx, srv: ?*Server) Error!void {
        for (block) |*d| {
            const n = d.name;
            if (eq(n, "log_format") or eq(n, "upstream") or eq(n, "map") or eq(n, "limit_req_zone")) continue;
            if (ctx.srv and (eq(n, "listen") or eq(n, "server_name"))) continue;
            if ((ctx.srv or ctx.loc) and eq(n, "location")) continue;
            if (ctx.http and eq(n, "server")) continue;
            if (isRewriteStmt(n)) continue;
            _ = b.check(d, ctx) orelse {
                // content handlers we do not implement: the location answers 502 instead
                // of silently serving files from root (which could leak e.g. PHP sources)
                if (isForeignHandler(n) or eq(n, "fastcgi_split_path_info")) lc.unsupported_handler = n;
                continue;
            };
            try b.applyOne(lc, d, srv);
        }
    }

    fn isForeignHandler(n: []const u8) bool {
        const list = [_][]const u8{ "fastcgi_pass", "uwsgi_pass", "scgi_pass", "grpc_pass", "memcached_pass" };
        for (list) |x| if (eq(n, x)) return true;
        return false;
    }

    fn isRewriteStmt(n: []const u8) bool {
        return eq(n, "return") or eq(n, "rewrite") or eq(n, "set") or eq(n, "break") or eq(n, "if");
    }

    fn applyOne(b: *Builder, lc: *LocConf, d: *const Directive, srv: ?*Server) Error!void {
        const entry = try b.merge_flags.getOrPut(b.a, lc);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        const flags = entry.value_ptr;
        const n = d.name;
        const a0 = if (d.args.len > 0) d.args[0] else "";
        if (eq(n, "root") or eq(n, "alias")) {
            if (eq(n, "root") and lc.alias != null) return b.emerg(d, "\"root\" directive is duplicate, \"alias\" directive was specified earlier", .{});
            const p = if (a0.len > 0 and a0[0] != '/' and a0[0] != '$') try b.fullPath(a0) else a0;
            // nginx drops a trailing slash on root
            const trimmed = if (eq(n, "root") and p.len > 1 and p[p.len - 1] == '/') p[0 .. p.len - 1] else p;
            const e = b.compileExpr(d, trimmed);
            if (eq(n, "root")) lc.root = e else lc.alias = e;
        } else if (eq(n, "index")) {
            const list = try b.a.alloc(Expr, d.args.len);
            for (d.args, 0..) |x, i| list[i] = b.compileExpr(d, x);
            lc.index = list;
            flags.index = true;
        } else if (eq(n, "try_files")) {
            const list = try b.a.alloc(Expr, d.args.len);
            for (d.args, 0..) |x, i| list[i] = b.compileExpr(d, x);
            lc.try_files = list;
        } else if (eq(n, "error_page")) {
            if (!flags.error_page) {
                lc.error_pages = &.{};
                flags.error_page = true;
            }
            var codes: std.ArrayList(u16) = .empty;
            var override: ?u16 = null;
            var use_page = false;
            for (d.args[0 .. d.args.len - 1]) |x| {
                if (x.len > 0 and x[0] == '=') {
                    if (x.len == 1) {
                        use_page = true;
                    } else {
                        override = std.fmt.parseInt(u16, x[1..], 10) catch return b.emerg(d, "invalid value \"{s}\"", .{x});
                    }
                    continue;
                }
                const code = std.fmt.parseInt(u16, x, 10) catch return b.emerg(d, "invalid value \"{s}\"", .{x});
                if (code < 300 or code > 599) return b.emerg(d, "value \"{s}\" must be between 300 and 599", .{x});
                try codes.append(b.a, code);
            }
            lc.error_pages = try append(b.a, ErrorPage, lc.error_pages, .{ .codes = try codes.toOwnedSlice(b.a), .override = override, .use_page_status = use_page, .uri = b.compileExpr(d, d.args[d.args.len - 1]) });
        } else if (eq(n, "add_header")) {
            if (!flags.add_header) {
                lc.add_headers = &.{};
                flags.add_header = true;
            }
            const always = d.args.len == 3 and eq(d.args[2], "always");
            if (d.args.len == 3 and !always) return b.emerg(d, "invalid parameter \"{s}\"", .{d.args[2]});
            lc.add_headers = try append(b.a, AddHeader, lc.add_headers, .{ .name = d.args[0], .value = b.compileExpr(d, d.args[1]), .always = always });
        } else if (eq(n, "allow") or eq(n, "deny")) {
            if (!flags.access) {
                lc.access = &.{};
                flags.access = true;
            }
            lc.access = try append(b.a, AccessRule, lc.access, b.accessRule(d));
        } else if (eq(n, "access_log")) {
            if (eq(a0, "off")) {
                lc.access_logs = null;
                flags.access_log = true;
                return;
            }
            if (!flags.access_log or lc.access_logs == null) {
                lc.access_logs = &.{};
                flags.access_log = true;
            }
            const allowed: usize = if (d.args.len > 1 and std.mem.indexOfScalar(u8, d.args[1], '=') == null) 2 else 1;
            if (d.args.len > allowed) return b.emerg(d, "access_log buffering, compression and conditions are not supported", .{});
            var fmt: *const LogFormat = b.log_formats.items[0];
            if (d.args.len > 1 and std.mem.indexOfScalar(u8, d.args[1], '=') == null) {
                var found = false;
                for (b.log_formats.items) |f| {
                    if (eq(f.name, d.args[1])) {
                        fmt = f;
                        found = true;
                    }
                }
                if (!found) return b.emerg(d, "unknown log format \"{s}\"", .{d.args[1]});
            }
            const path = if (eq(a0, "stderr") or eq(a0, "/dev/stderr") or eq(a0, "/dev/stdout")) a0 else if (std.mem.startsWith(u8, a0, "syslog:")) blk: {
                b.emerg(d, "access_log syslog target is not supported", .{});
                break :blk "stderr";
            } else try b.fullPath(a0);
            lc.access_logs = try append(b.a, AccessLog, lc.access_logs.?, .{ .path = path, .format = fmt });
        } else if (eq(n, "client_max_body_size")) {
            lc.client_max_body_size = parseSize(a0) orelse return b.emerg(d, "\"client_max_body_size\" directive invalid value", .{});
        } else if (eq(n, "fastcgi_pass")) {
            if (std.mem.indexOfAny(u8, a0, "/$") != null and !std.mem.startsWith(u8, a0, "unix:/")) return b.emerg(d, "fastcgi_pass requires host:port or upstream name", .{});
            if (lc.proxy != null or lc.gateway != .http) return b.emerg(d, "duplicate content handler", .{});
            lc.gateway = .fastcgi;
            try b.pending_proxies.append(b.a, .{ .conf = lc, .target = try std.fmt.allocPrint(b.a, "http://{s}", .{a0}), .d = d });
        } else if (eq(n, "fastcgi_param")) {
            if (!flags.fastcgi_param) {
                lc.fastcgi_params = &.{};
                flags.fastcgi_param = true;
            }
            if (d.args.len == 3 and !eq(d.args[2], "if_not_empty")) return b.emerg(d, "unsupported fastcgi_param option", .{});
            lc.fastcgi_params = try append(b.a, HeaderSet, lc.fastcgi_params, .{ .name = a0, .value = b.compileExpr(d, d.args[1]), .if_not_empty = d.args.len == 3 });
        } else if (eq(n, "fastcgi_index")) {
            lc.fastcgi_index = a0;
        } else if (eq(n, "fastcgi_read_timeout")) {
            lc.proxy_read_timeout_ms = b.timeArg(d) orelse return;
        } else if (eq(n, "fastcgi_keep_conn")) {
            lc.fastcgi_keep_conn = flag(d);
        } else if (eq(n, "fastcgi_intercept_errors")) {
            lc.proxy_intercept_errors = flag(d);
        } else if (eq(n, "proxy_pass")) {
            try b.pending_proxies.append(b.a, .{ .conf = lc, .target = a0, .d = d });
        } else if (eq(n, "proxy_set_header")) {
            if (!flags.proxy_set_header) {
                lc.proxy_set_headers = &.{};
                flags.proxy_set_header = true;
            }
            lc.proxy_set_headers = try append(b.a, HeaderSet, lc.proxy_set_headers, .{ .name = d.args[0], .value = b.compileExpr(d, d.args[1]) });
        } else if (eq(n, "proxy_hide_header")) {
            if (!flags.proxy_hide) {
                lc.proxy_hide_headers = &.{};
                flags.proxy_hide = true;
            }
            lc.proxy_hide_headers = try append(b.a, []const u8, lc.proxy_hide_headers, a0);
        } else if (eq(n, "proxy_http_version")) {
            lc.proxy_http_11 = eq(a0, "1.1");
        } else if (eq(n, "proxy_pass_request_headers")) {
            lc.proxy_pass_request_headers = flag(d);
        } else if (eq(n, "proxy_intercept_errors")) {
            lc.proxy_intercept_errors = flag(d);
        } else if (eq(n, "proxy_next_upstream")) {
            lc.proxy_next_upstream = .{ .@"error" = false, .timeout = false };
            for (d.args) |arg| {
                if (eq(arg, "error")) lc.proxy_next_upstream.@"error" = true else if (eq(arg, "timeout")) lc.proxy_next_upstream.timeout = true else if (eq(arg, "non_idempotent")) lc.proxy_next_upstream.non_idempotent = true else if (!eq(arg, "off")) b.warn(d, "\"proxy_next_upstream\" condition \"{s}\" ignored", .{arg});
            }
        } else if (eq(n, "proxy_ssl_server_name")) {
            lc.proxy_tls.server_name = flag(d);
        } else if (eq(n, "proxy_ssl_verify")) {
            lc.proxy_tls.verify = flag(d);
        } else if (eq(n, "proxy_ssl_trusted_certificate")) {
            lc.proxy_tls.ca_file = try b.fullConfPath(a0);
        } else if (eq(n, "proxy_ssl_name")) {
            lc.proxy_tls_name = b.compileExpr(d, a0);
        } else if (eq(n, "proxy_connect_timeout")) {
            lc.proxy_connect_timeout_ms = b.timeArg(d) orelse return;
        } else if (eq(n, "proxy_read_timeout")) {
            lc.proxy_read_timeout_ms = b.timeArg(d) orelse return;
        } else if (eq(n, "proxy_send_timeout")) {
            lc.proxy_send_timeout_ms = b.timeArg(d) orelse return;
        } else if (eq(n, "default_type")) {
            lc.default_type = a0;
        } else if (eq(n, "types")) {
            const m = try b.a.create(Mime);
            m.* = .empty;
            for (d.block.?) |*t| {
                if (t.block != null) continue;
                for (t.args) |ext| try m.put(b.a, try std.ascii.allocLowerString(b.a, ext), t.name);
            }
            lc.types = m;
        } else if (eq(n, "charset")) {
            lc.charset = if (eq(a0, "off")) null else a0;
        } else if (eq(n, "internal")) {
            lc.internal = true;
        } else if (eq(n, "absolute_redirect")) {
            lc.absolute_redirect = flag(d);
        } else if (eq(n, "server_name_in_redirect")) {
            lc.server_name_in_redirect = flag(d);
        } else if (eq(n, "port_in_redirect")) {
            lc.port_in_redirect = flag(d);
        } else if (eq(n, "keepalive_timeout")) {
            lc.keepalive_timeout_ms = b.timeArg(d) orelse return;
        } else if (eq(n, "keepalive_requests")) {
            lc.keepalive_requests = std.fmt.parseInt(u32, a0, 10) catch return b.emerg(d, "invalid number \"{s}\"", .{a0});
        } else if (eq(n, "client_body_timeout")) {
            lc.client_body_timeout_ms = b.timeArg(d) orelse return;
        } else if (eq(n, "client_header_timeout")) {
            const v = b.timeArg(d) orelse return;
            if (srv) |s| s.client_header_timeout_ms = v else b.http_header_timeout_ms = v;
        } else if (eq(n, "merge_slashes")) {
            if (srv) |s| s.merge_slashes = flag(d) else b.http_merge_slashes = flag(d);
        } else if (eq(n, "send_timeout")) {
            lc.send_timeout_ms = b.timeArg(d) orelse return;
        } else if (eq(n, "sendfile")) {
            lc.sendfile = flag(d);
        } else if (eq(n, "sendfile_max_chunk")) {
            lc.sendfile_max_chunk = parseSize(a0) orelse return b.emerg(d, "\"sendfile_max_chunk\" directive invalid value", .{});
        } else if (eq(n, "tcp_nodelay")) {
            lc.tcp_nodelay = flag(d);
        } else if (eq(n, "server_tokens")) {
            lc.server_tokens = if (eq(a0, "off")) .off else if (eq(a0, "build")) .build else .on;
        } else if (eq(n, "autoindex")) {
            lc.autoindex = flag(d);
        } else if (eq(n, "etag")) {
            lc.etag = flag(d);
        } else if (eq(n, "log_not_found")) {
            lc.log_not_found = flag(d);
        } else if (eq(n, "open_file_cache")) {
            if (eq(a0, "off")) {
                lc.open_file_cache.max = 0;
            } else {
                var ofc = lc.open_file_cache;
                ofc.inactive_ms = 60_000;
                ofc.max = 0;
                for (d.args) |arg| {
                    if (std.mem.startsWith(u8, arg, "max=")) {
                        ofc.max = std.fmt.parseInt(u32, arg[4..], 10) catch 0;
                    } else if (std.mem.startsWith(u8, arg, "inactive=")) {
                        ofc.inactive_ms = parseTimeMs(arg[9..]) orelse return b.emerg(d, "invalid \"open_file_cache\" parameter \"{s}\"", .{arg});
                    } else return b.emerg(d, "invalid \"open_file_cache\" parameter \"{s}\"", .{arg});
                }
                if (ofc.max == 0) return b.emerg(d, "\"open_file_cache\" must have the \"max\" parameter", .{});
                lc.open_file_cache = ofc;
                b.cfg.open_file_cache_max = @max(b.cfg.open_file_cache_max, ofc.max);
            }
        } else if (eq(n, "open_file_cache_valid")) {
            lc.open_file_cache.valid_ms = b.timeArg(d) orelse return;
        } else if (eq(n, "open_file_cache_min_uses")) {
            lc.open_file_cache.min_uses = std.fmt.parseInt(u32, a0, 10) catch return b.emerg(d, "invalid number \"{s}\"", .{a0});
        } else if (eq(n, "open_file_cache_errors")) {
            lc.open_file_cache.errors = flag(d);
        } else if (eq(n, "chunked_transfer_encoding")) {
            lc.chunked_transfer_encoding = flag(d);
        } else if (eq(n, "if_modified_since")) {
            lc.if_modified_since = if (eq(a0, "off")) .off else if (eq(a0, "before")) .before else .exact;
        } else if (eq(n, "expires")) {
            lc.expires = b.parseExpires(d);
        } else if (eq(n, "error_log")) {
            lc.error_log = try b.parseErrorLog(d);
        } else if (eq(n, "limit_except")) {
            var rules: std.ArrayList(AccessRule) = .empty;
            var except: LimitExcept = .{ .methods = d.args, .access = &.{} };
            for (d.block.?) |*x| {
                _ = b.check(x, .{ .lmt = true }) orelse continue;
                if (eq(x.name, "allow") or eq(x.name, "deny")) {
                    try rules.append(b.a, b.accessRule(x));
                } else if (std.mem.startsWith(u8, x.name, "auth_basic")) {
                    try b.applyAuth(&except.auth, x);
                    except.auth_set = except.auth_set or eq(x.name, "auth_basic");
                }
            }
            except.access = try rules.toOwnedSlice(b.a);
            lc.limit_except = except;
        } else if (std.mem.startsWith(u8, n, "auth_basic")) {
            try b.applyAuth(&lc.basic_auth, d);
        } else if (eq(n, "satisfy")) {
            lc.satisfy = std.meta.stringToEnum(runtime.Satisfy, a0) orelse return b.emerg(d, "invalid value \"{s}\" in \"satisfy\" directive", .{a0});
        } else if (eq(n, "limit_req")) {
            if (!flags.limit_req) {
                lc.limit_reqs = &.{};
                flags.limit_req = true;
            }
            lc.limit_reqs = try append(b.a, LimitReq, lc.limit_reqs, b.limitReq(d) orelse return);
        } else if (eq(n, "limit_req_status")) {
            const status = std.fmt.parseInt(u16, a0, 10) catch 0;
            if (status < 400 or status > 599) return b.emerg(d, "value \"{s}\" must be between 400 and 599", .{a0});
            lc.limit_req_status = status;
        } else if (eq(n, "limit_req_dry_run")) {
            lc.limit_req_dry_run = flag(d);
        } else if (eq(n, "gzip")) {
            lc.gzip = flag(d);
        } else if (eq(n, "gzip_types")) {
            lc.gzip_types = try append(b.a, []const u8, d.args, html_type);
        } else if (eq(n, "gzip_min_length")) {
            lc.gzip_min_length = parseSize(a0) orelse return b.emerg(d, "\"gzip_min_length\" directive invalid value", .{});
        } else if (eq(n, "http2")) {
            if (srv) |s| s.http2 = flag(d) else b.http_http2 = flag(d);
        } else if (eq(n, "http3")) {
            if (srv) |s| s.http3 = flag(d) else b.http_http3 = flag(d);
        } else if (eq(n, "quic_retry")) {
            if (srv) |s| s.quic_retry = flag(d) else b.http_quic_retry = flag(d);
        } else if (std.mem.startsWith(u8, n, "ssl_")) {
            try b.applySsl(if (srv) |s| &s.tls else &b.http_tls, d);
        }
    }

    fn applySsl(b: *Builder, t: *Tls, d: *const Directive) !void {
        const n = d.name;
        const a0 = d.args[0];
        if (eq(n, "ssl_certificate")) {
            t.certificate = try b.fullConfPath(a0);
        } else if (eq(n, "ssl_certificate_key")) {
            t.certificate_key = try b.fullConfPath(a0);
        } else if (eq(n, "ssl_password_file")) {
            t.password_file = try b.fullConfPath(a0);
        } else if (eq(n, "ssl_protocols")) {
            t.protocols = d.args;
        } else if (eq(n, "ssl_ciphers")) {
            t.ciphers = a0;
        } else if (eq(n, "ssl_conf_command")) {
            t.conf_commands = try append(b.a, [2][]const u8, t.conf_commands, .{ d.args[0], d.args[1] });
        } else if (eq(n, "ssl_prefer_server_ciphers")) {
            t.prefer_server_ciphers = flag(d);
        } else if (eq(n, "ssl_session_cache")) {
            for (d.args) |x| {
                if (eq(x, "off")) {
                    t.session_cache = .off;
                } else if (eq(x, "none")) {
                    t.session_cache = .none;
                } else if (std.mem.startsWith(u8, x, "shared:")) {
                    t.session_cache = .builtin;
                    const last = std.mem.lastIndexOfScalar(u8, x, ':').?;
                    const bytes = parseSize(x[last + 1 ..]) orelse 1024 * 1024;
                    t.session_cache_size = @intCast(@min(bytes / 256, 1 << 30)); // ~4000 sessions per MB, like nginx
                } else if (std.mem.startsWith(u8, x, "builtin")) {
                    t.session_cache = .builtin;
                    t.session_cache_size = 20480;
                    if (std.mem.indexOfScalar(u8, x, ':')) |c| t.session_cache_size = std.fmt.parseInt(u32, x[c + 1 ..], 10) catch 20480;
                }
            }
        } else if (eq(n, "ssl_session_timeout")) {
            t.session_timeout_s = (b.timeArg(d) orelse return) / 1000;
        } else if (eq(n, "ssl_session_tickets")) {
            t.session_tickets = flag(d);
        } else if (eq(n, "ssl_ecdh_curve")) {
            t.ecdh_curve = a0;
        } else if (eq(n, "ssl_reject_handshake")) {
            t.reject_handshake = flag(d);
        }
    }

    fn timeArg(b: *Builder, d: *const Directive) ?u32 {
        return parseTimeMs(d.args[0]) orelse {
            b.emerg(d, "\"{s}\" directive invalid value", .{d.name});
            return null;
        };
    }

    fn parseExpires(b: *Builder, d: *const Directive) ?Expires {
        var i: usize = 0;
        var modified = false;
        if (eq(d.args[0], "modified")) {
            modified = true;
            i = 1;
            if (d.args.len < 2) return null;
        }
        const v = d.args[i];
        if (eq(v, "off")) return null;
        if (eq(v, "epoch")) return .epoch;
        if (eq(v, "max")) return .max;
        if (v.len > 0 and v[0] == '@') {
            b.warn(d, "\"expires @time\" is not supported, ignored", .{});
            return null;
        }
        const neg = v.len > 0 and v[0] == '-';
        const ms = parseTimeMs64(if (neg or (v.len > 0 and v[0] == '+')) v[1..] else v) orelse {
            b.emerg(d, "\"expires\" directive invalid value", .{});
            return null;
        };
        const secs: i64 = @as(i64, @intCast(@min(ms / 1000, std.math.maxInt(i32)))) * @as(i64, if (neg) -1 else 1);
        return if (modified) .{ .modified = secs } else .{ .offset = secs };
    }

    fn accessRule(b: *Builder, d: *const Directive) AccessRule {
        const allow = eq(d.name, "allow");
        if (eq(d.args[0], "all")) return .{ .allow = allow, .all = true };
        if (std.mem.startsWith(u8, d.args[0], "unix:")) return .{ .allow = allow, .all = false, .cidr = .{ .addr = .{}, .bits = 255 } };
        const c = Cidr.parse(d.args[0]) orelse {
            b.emerg(d, "invalid parameter \"{s}\"", .{d.args[0]});
            return .{ .allow = allow, .all = false, .cidr = .{ .addr = .{}, .bits = 255 } };
        };
        return .{ .allow = allow, .all = false, .cidr = c };
    }

    // ---- rewrite module statements

    fn buildStmts(b: *Builder, block: []Directive, ctx: dirs.Ctx, lc: *LocConf, srv: *Server) Error![]Stmt {
        var out: std.ArrayList(Stmt) = .empty;
        for (block) |*d| {
            if (!isRewriteStmt(d.name)) continue;
            _ = b.check(d, ctx) orelse continue;
            const n = d.name;
            if (eq(n, "return")) {
                const code = std.fmt.parseInt(u16, d.args[0], 10) catch {
                    const u = d.args[0];
                    if (d.args.len == 1 and (std.mem.startsWith(u8, u, "http://") or std.mem.startsWith(u8, u, "https://") or std.mem.startsWith(u8, u, "$scheme"))) {
                        try out.append(b.a, .{ .ret = .{ .code = 302, .text = b.compileExpr(d, u) } });
                    } else b.emerg(d, "invalid return code \"{s}\"", .{u});
                    continue;
                };
                if (code > 999) {
                    b.emerg(d, "invalid return code \"{s}\"", .{d.args[0]});
                    continue;
                }
                try out.append(b.a, .{ .ret = .{ .code = code, .text = if (d.args.len > 1) b.compileExpr(d, d.args[1]) else null } });
            } else if (eq(n, "rewrite")) {
                const re = b.compileRegex(d, d.args[0], false) orelse continue;
                var fl: RewriteFlag = .none;
                if (d.args.len == 3) {
                    const f = d.args[2];
                    fl = if (eq(f, "last")) .last else if (eq(f, "break")) .brk else if (eq(f, "redirect")) .redirect else if (eq(f, "permanent")) .permanent else {
                        b.emerg(d, "invalid parameter \"{s}\"", .{f});
                        continue;
                    };
                }
                try out.append(b.a, .{ .rewrite = .{ .re = re, .repl = b.compileExpr(d, d.args[1]), .flag = fl } });
            } else if (eq(n, "set")) {
                if (d.args[0].len < 2 or d.args[0][0] != '$') {
                    b.emerg(d, "invalid variable name \"{s}\"", .{d.args[0]});
                    continue;
                }
                try out.append(b.a, .{ .set = .{ .name = d.args[0][1..], .value = b.compileExpr(d, d.args[1]) } });
            } else if (eq(n, "break")) {
                try out.append(b.a, .brk);
            } else if (eq(n, "if")) {
                const cond = b.parseCond(d) orelse continue;
                const inner_ctx: dirs.Ctx = if (ctx.srv) .{ .sif = true } else .{ .lif = true };
                // non-rewrite directives inside `if` create a nested configuration (like nginx)
                var needs_conf = false;
                for (d.block.?) |*x| {
                    if (!isRewriteStmt(x.name)) needs_conf = true;
                }
                var ifconf: ?*LocConf = null;
                if (needs_conf) {
                    const c = try b.child(lc);
                    c.try_files = lc.try_files;
                    c.alias = lc.alias;
                    // nginx checks these before the rewrite phase runs `if`, so the
                    // `if` configuration must not drop them.
                    c.internal = lc.internal;
                    c.limit_except = lc.limit_except;
                    c.unsupported_handler = lc.unsupported_handler;
                    // proxy_pass/fastcgi_pass resolve after the whole http block.
                    try b.if_confs.append(b.a, .{ .parent = lc, .conf = c });
                    try b.applySimple(c, d.block.?, inner_ctx, srv);
                    ifconf = c;
                }
                const body = try b.buildStmts(d.block.?, inner_ctx, ifconf orelse lc, srv);
                try out.append(b.a, .{ .if_ = .{ .cond = cond, .body = body, .conf = ifconf } });
            }
        }
        return out.toOwnedSlice(b.a);
    }

    fn parseCond(b: *Builder, d: *const Directive) ?Cond {
        // `if ($a = b)` arrives as "($a", "=", "b)"; strip the parentheses.
        const items = b.a.dupe([]const u8, d.args) catch return null;
        if (items.len == 0 or items[0].len == 0 or items[0][0] != '(') {
            b.emerg(d, "invalid condition \"{s}\"", .{if (items.len > 0) items[0] else ""});
            return null;
        }
        items[0] = items[0][1..];
        const last = items.len - 1;
        if (items[last].len == 0 or items[last][items[last].len - 1] != ')') {
            b.emerg(d, "invalid condition \"{s}\"", .{items[last]});
            return null;
        }
        items[last] = items[last][0 .. items[last].len - 1];
        var parts: std.ArrayList([]const u8) = .empty;
        for (items, 0..) |x, i| {
            // keep a quoted empty string (`$x = ""`) as an argument
            if (x.len > 0 or (i < d.quoted.len and d.quoted[i])) parts.append(b.a, x) catch return null;
        }
        const p = parts.items;
        if (p.len == 1) return .{ .kind = .truthy, .a = b.compileExpr(d, p[0]) };
        if (p.len == 2) {
            const op = p[0];
            const neg = op.len > 0 and op[0] == '!';
            const o = if (neg) op[1..] else op;
            const kind: CondKind = if (eq(o, "-f")) .file_f else if (eq(o, "-d")) .file_d else if (eq(o, "-e")) .file_e else if (eq(o, "-x")) .file_x else {
                b.emerg(d, "invalid condition \"{s}\"", .{op});
                return null;
            };
            return .{ .kind = kind, .neg = neg, .a = b.compileExpr(d, p[1]) };
        }
        if (p.len == 3) {
            const op = p[1];
            if (eq(op, "=") or eq(op, "!=")) return .{ .kind = if (eq(op, "=")) .eq else .ne, .a = b.compileExpr(d, p[0]), .b = b.compileExpr(d, p[2]) };
            if (eq(op, "~") or eq(op, "~*") or eq(op, "!~") or eq(op, "!~*")) {
                const icase = std.mem.endsWith(u8, op, "*");
                const re = b.compileRegex(d, p[2], icase) orelse return null;
                return .{ .kind = .re, .neg = op[0] == '!', .a = b.compileExpr(d, p[0]), .re = re };
            }
        }
        b.emerg(d, "invalid condition \"{s}\"", .{d.args[0]});
        return null;
    }

    // ---- server / location

    fn buildServer(b: *Builder, d: *const Directive, http: *const LocConf) Error!void {
        const ctx: dirs.Ctx = .{ .srv = true };
        const srv = try b.a.create(Server);
        srv.* = .{
            .index = b.servers.items.len,
            .names = &.{},
            .primary_name = "",
            .conf = try b.child(http),
            .file = d.file,
            .line = d.line,
            .tls = b.http_tls,
            .http2 = b.http_http2,
            .http3 = b.http_http3,
            .quic_retry = b.http_quic_retry,
            .client_header_timeout_ms = b.http_header_timeout_ms,
            .merge_slashes = b.http_merge_slashes,
        };
        const block = d.block.?;
        var names: std.ArrayList(ServerName) = .empty;
        var had_listen = false;
        for (block) |*x| {
            if (eq(x.name, "listen")) {
                _ = b.check(x, ctx) orelse continue;
                had_listen = true;
                try b.parseListen(x, srv);
            } else if (eq(x.name, "server_name")) {
                _ = b.check(x, ctx) orelse continue;
                for (x.args) |nm| {
                    if (srv.primary_name.len == 0) srv.primary_name = nm;
                    if (nm.len == 0 or eq(nm, "_")) {
                        try names.append(b.a, .{ .exact = nm });
                    } else if (nm[0] == '~') {
                        const re = b.compileRegex(x, nm[1..], true) orelse continue;
                        try names.append(b.a, .{ .re = re });
                    } else if (std.mem.startsWith(u8, nm, "*.")) {
                        try names.append(b.a, .{ .lead = try std.ascii.allocLowerString(b.a, nm[1..]) });
                    } else if (nm[0] == '.') {
                        try names.append(b.a, .{ .lead_dot = try std.ascii.allocLowerString(b.a, nm[1..]) });
                    } else if (std.mem.endsWith(u8, nm, ".*")) {
                        try names.append(b.a, .{ .trail = try std.ascii.allocLowerString(b.a, nm[0 .. nm.len - 1]) });
                    } else if (std.mem.indexOfScalar(u8, nm, '*') != null) {
                        b.emerg(x, "invalid server name or wildcard \"{s}\"", .{nm});
                    } else {
                        try names.append(b.a, .{ .exact = try std.ascii.allocLowerString(b.a, nm) });
                    }
                }
            }
        }
        srv.names = try names.toOwnedSlice(b.a);
        try b.applySimple(srv.conf, block, ctx, srv);
        if (!had_listen) {
            const port: u16 = if (std.c.geteuid() == 0) 80 else 8000;
            try b.pending_listens.append(b.a, .{ .addr = .{ .port = port }, .opts = .{}, .server = srv });
        }
        srv.stmts = try b.buildStmts(block, ctx, srv.conf, srv);
        var locs: std.ArrayList(*Location) = .empty;
        var named: std.ArrayList(*Location) = .empty;
        for (block) |*x| {
            if (!eq(x.name, "location")) continue;
            _ = b.check(x, ctx) orelse continue;
            const loc = (try b.buildLocation(x, srv.conf, srv, null)) orelse continue;
            if (loc.kind == .named) try named.append(b.a, loc) else try locs.append(b.a, loc);
        }
        srv.locations = try locs.toOwnedSlice(b.a);
        srv.named = try named.toOwnedSlice(b.a);
        try b.servers.append(b.a, srv);
    }

    fn parseListen(b: *Builder, d: *const Directive, srv: *Server) !void {
        if (std.mem.startsWith(u8, d.args[0], "unix:")) {
            b.warn(d, "unix domain sockets are not supported, listen ignored", .{});
            return;
        }
        var o: ListenOpts = .{};
        for (d.args[1..]) |p| {
            if (eq(p, "default_server") or eq(p, "default")) {
                o.default_server = true;
            } else if (eq(p, "ssl")) {
                o.ssl = true;
            } else if (eq(p, "http2")) {
                o.http2 = true;
            } else if (eq(p, "quic")) {
                o.quic = true;
                o.ssl = true;
            } else if (eq(p, "reuseport")) {
                o.reuseport = true;
            } else if (std.mem.startsWith(u8, p, "backlog=")) {
                o.backlog = std.fmt.parseInt(i32, p[8..], 10) catch 511;
            } else if (std.mem.startsWith(u8, p, "ipv6only=")) {
                o.ipv6only = eq(p[9..], "on");
            } else if (eq(p, "proxy_protocol") or eq(p, "deferred") or eq(p, "bind") or
                std.mem.startsWith(u8, p, "so_keepalive") or std.mem.startsWith(u8, p, "rcvbuf=") or std.mem.startsWith(u8, p, "sndbuf=") or
                std.mem.startsWith(u8, p, "fastopen=") or std.mem.startsWith(u8, p, "accept_filter=") or std.mem.startsWith(u8, p, "setfib="))
            {
                const gop = try b.warned.getOrPut(b.a, p);
                if (!gop.found_existing) b.warn(d, "listen parameter \"{s}\" is not supported, ignored", .{p});
            } else {
                return b.emerg(d, "invalid parameter \"{s}\"", .{p});
            }
        }
        var tmp: std.ArrayList(Addr) = .empty;
        try b.resolveInto(d, d.args[0], 80, &tmp);
        for (tmp.items) |a| try b.pending_listens.append(b.a, .{ .addr = a, .opts = o, .server = srv });
    }

    fn buildLocation(b: *Builder, d: *const Directive, parent: *const LocConf, srv: *Server, parent_loc: ?*Location) Error!?*Location {
        var kind: LocKind = .prefix;
        var name: []const u8 = d.args[0];
        if (d.args.len == 2) {
            const m = d.args[0];
            kind = if (eq(m, "=")) .exact else if (eq(m, "^~")) .prefix_noregex else if (eq(m, "~")) .regex else if (eq(m, "~*")) .regex_icase else {
                b.emerg(d, "invalid location modifier \"{s}\"", .{m});
                return null;
            };
            name = d.args[1];
        } else if (name.len > 0 and name[0] == '@') {
            kind = .named;
        } else if (name.len > 1 and name[0] == '=') {
            kind = .exact;
            name = name[1..];
        } else if (name.len > 2 and name[0] == '^' and name[1] == '~') {
            kind = .prefix_noregex;
            name = name[2..];
        } else if (name.len > 2 and name[0] == '~' and name[1] == '*') {
            kind = .regex_icase;
            name = name[2..];
        } else if (name.len > 1 and name[0] == '~') {
            kind = .regex;
            name = name[1..];
        }
        if (parent_loc) |pl| {
            if (pl.kind == .exact) {
                b.emerg(d, "location \"{s}\" cannot be inside the exact location \"{s}\"", .{ name, pl.name });
                return null;
            }
            if (kind == .named) {
                b.emerg(d, "named location \"{s}\" can be on the server level only", .{name});
                return null;
            }
            if ((kind == .prefix or kind == .prefix_noregex or kind == .exact) and (pl.kind == .prefix or pl.kind == .prefix_noregex) and !std.mem.startsWith(u8, name, pl.name)) {
                b.emerg(d, "location \"{s}\" is outside location \"{s}\"", .{ name, pl.name });
                return null;
            }
        }
        const loc = try b.a.create(Location);
        loc.* = .{ .kind = kind, .name = name, .conf = try b.child(parent), .file = d.file, .line = d.line };
        if (kind == .regex or kind == .regex_icase) loc.re = b.compileRegex(d, name, kind == .regex_icase) orelse return null;
        const ctx: dirs.Ctx = .{ .loc = true };
        try b.applySimple(loc.conf, d.block.?, ctx, srv);
        loc.stmts = try b.buildStmts(d.block.?, ctx, loc.conf, srv);
        var kids: std.ArrayList(*Location) = .empty;
        for (d.block.?) |*x| {
            if (!eq(x.name, "location")) continue;
            _ = b.check(x, ctx) orelse continue;
            if (try b.buildLocation(x, loc.conf, srv, loc)) |k| try kids.append(b.a, k);
        }
        loc.children = try kids.toOwnedSlice(b.a);
        return loc;
    }

    fn resolveProxies(b: *Builder) !void {
        for (b.pending_proxies.items) |pp| {
            const t = pp.target;
            const secure = std.mem.startsWith(u8, t, "https://");
            if (!secure and !std.mem.startsWith(u8, t, "http://")) {
                b.emerg(pp.d, "invalid URL prefix in \"{s}\"", .{t});
                continue;
            }
            if (secure and !tls_enabled) {
                b.emerg(pp.d, "https upstreams require a build with TLS (-Dtls=true): \"{s}\"", .{t});
                continue;
            }
            const settings = if (secure) try b.upstreamTls(pp.conf.proxy_tls) else null;
            const default_port: u16 = if (secure) 443 else 80;
            const rest = t[if (secure) 8 else 7..];
            const local = std.mem.startsWith(u8, rest, "unix:");
            // `http://unix:/path:/uri`: the socket path ends at the second colon.
            const end = if (local) std.mem.indexOfScalarPos(u8, rest, "unix:".len, ':') else std.mem.indexOfScalar(u8, rest, '/');
            const hostport = rest[0 .. end orelse rest.len];
            const uri_text = if (end) |i| rest[if (local) i + 1 else i..] else "";
            const uri: ?Expr = if (uri_text.len > 0) b.compileExpr(pp.d, uri_text) else null;
            if (std.mem.indexOfScalar(u8, hostport, '$') != null) {
                const empty = try b.a.create(Upstream);
                empty.* = .{ .name = hostport, .peers = &.{}, .keepalive = 0 };
                pp.conf.proxy = .{ .upstream = empty, .uri = uri, .host = hostport, .port = default_port, .dyn_host = b.compileExpr(pp.d, hostport), .tls = settings };
                continue;
            }
            var ups: ?*Upstream = null;
            for (b.cfg.upstreams) |u| {
                if (eq(u.name, hostport)) ups = u;
            }
            var port = default_port;
            if (ups == null) {
                var peers: std.ArrayList(Peer) = .empty;
                try b.addPeers(pp.d, hostport, default_port, .{}, &peers);
                if (peers.items.len == 0) continue;
                if (!local) port = peers.items[0].addr.port;
                const u = try b.a.create(Upstream);
                u.* = .{ .name = hostport, .peers = try peers.toOwnedSlice(b.a) };
                ups = u;
            }
            // As nginx does: a socket path is no host name.
            const host = if (local) "localhost" else std.mem.cutSuffix(u8, hostport, if (secure) ":443" else ":80") orelse hostport;
            pp.conf.proxy = .{ .upstream = ups.?, .uri = uri, .host = host, .port = port, .tls = settings };
        }
        for (b.if_confs.items) |ic| {
            if (ic.conf.proxy == null) ic.conf.proxy = ic.parent.proxy;
        }
    }

    fn groupListens(b: *Builder) !void {
        var socks: std.ArrayList(Listen) = .empty;
        var entries: std.ArrayList(std.ArrayList(Listen.Entry)) = .empty;
        const pend = b.pending_listens.items;
        for (pend) |p| {
            // A wildcard socket for a port takes over concrete-address listens on that port.
            var key = p.addr;
            for (pend) |q| {
                if (q.opts.quic == p.opts.quic and q.addr.family == p.addr.family and q.addr.port == p.addr.port and q.addr.isWildcard()) key.ip = @splat(0);
            }
            var idx: ?usize = null;
            for (socks.items, 0..) |s, i| {
                if (s.opts.quic == p.opts.quic and s.addr.eql(key)) idx = i;
            }
            if (idx == null) {
                try socks.append(b.a, .{ .addr = key, .opts = p.opts, .entries = &.{} });
                try entries.append(b.a, .empty);
                idx = socks.items.len - 1;
            } else {
                const s = &socks.items[idx.?];
                s.opts.ssl = s.opts.ssl or p.opts.ssl;
                s.opts.http2 = s.opts.http2 or p.opts.http2;
                s.opts.reuseport = s.opts.reuseport or p.opts.reuseport;
            }
            const es = &entries.items[idx.?];
            if (p.opts.default_server) {
                for (es.items) |e| {
                    if (e.default and e.addr.eql(p.addr)) {
                        var buf: [64]u8 = undefined;
                        b.diag.add(.emerg, p.server.file, p.server.line, "a duplicate default server for {s}:{d}", .{ p.addr.formatIp(&buf), p.addr.port });
                        b.failed = true;
                    }
                }
            }
            try es.append(b.a, .{ .addr = p.addr, .server = p.server, .default = p.opts.default_server, .plain = !p.opts.ssl });
        }
        for (socks.items, entries.items) |s, *es| {
            // `ssl` belongs to an address: one `listen ... ssl` covers every
            // server on it, and other addresses of the socket stay plain.
            for (es.items) |*e| {
                if (!s.opts.ssl) {
                    e.plain = false;
                    continue;
                }
                for (es.items) |f| {
                    if (f.addr.eql(e.addr) and !f.plain) e.plain = false;
                }
            }
        }
        for (socks.items, 0..) |*s, i| s.entries = try entries.items[i].toOwnedSlice(b.a);
        b.cfg.listens = try socks.toOwnedSlice(b.a);
    }
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn append(a: std.mem.Allocator, comptime T: type, old: []const T, item: T) ![]T {
    const n = try a.alloc(T, old.len + 1);
    @memcpy(n[0..old.len], old);
    n[old.len] = item;
    return n;
}

/// nginx compresses this type whatever `gzip_types` lists.
const html_type = "text/html";

/// Resolves `user name [group];` for a master with superuser rights. False after an error.
pub fn setUser(cfg: *Config, d: *const Directive, diag: *Diag) error{OutOfMemory}!bool {
    if (std.c.geteuid() != 0) {
        diag.add(.warn, d.file, d.line, "the \"user\" directive makes sense only if the master process runs with super-user privileges, ignored", .{});
        return true;
    }
    const group = if (d.args.len > 1) d.args[1] else null;
    cfg.user = os.Identity.find(cfg.arena.allocator(), d.args[0], group) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownUser => {
            diag.add(.emerg, d.file, d.line, "unknown user \"{s}\"", .{d.args[0]});
            return false;
        },
        error.UnknownGroup => {
            diag.add(.emerg, d.file, d.line, "unknown group \"{s}\"", .{group orelse d.args[0]});
            return false;
        },
    };
    return true;
}

/// nginx size: "1024", "10k", "1m", "1g" (case-insensitive).
pub fn parseSize(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    var mul: u64 = 1;
    switch (std.ascii.toLower(s[s.len - 1])) {
        'k' => mul = 1024,
        'm' => mul = 1024 * 1024,
        'g' => mul = 1024 * 1024 * 1024,
        else => {},
    }
    const num = if (mul != 1) s[0 .. s.len - 1] else s;
    const v = std.fmt.parseInt(u64, num, 10) catch return null;
    // a wrapped product would read as 0, which means "unlimited"
    return std.math.mul(u64, v, mul) catch null;
}

/// nginx time: "60", "60s", "500ms", "1h30m", "1d", "1w", "1M", "1y". Returns milliseconds.
pub fn parseTimeMs(s: []const u8) ?u32 {
    const total = parseTimeMs64(s) orelse return null;
    return @intCast(@min(total, std.math.maxInt(u32)));
}

/// Like parseTimeMs without the u32 clamp (for `expires 1y`).
pub fn parseTimeMs64(s: []const u8) ?u64 {
    if (s.len == 0) return null;
    var total: u64 = 0;
    var i: usize = 0;
    while (i < s.len) {
        const st = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (st == i) return null;
        const v = std.fmt.parseInt(u64, s[st..i], 10) catch return null;
        var unit: u64 = 1000;
        if (i < s.len) {
            if (i + 1 < s.len and s[i] == 'm' and s[i + 1] == 's') {
                unit = 1;
                i += 2;
            } else {
                unit = switch (s[i]) {
                    's' => 1000,
                    'm' => 60_000,
                    'h' => 3_600_000,
                    'd' => 86_400_000,
                    'w' => 7 * 86_400_000,
                    'M' => 30 * 86_400_000,
                    'y' => 365 * 86_400_000,
                    else => return null,
                };
                i += 1;
            }
        }
        total +|= v *| unit;
    }
    return total;
}

/// Build the semantic config from a parsed AST. Takes ownership of `ast`.
pub fn build(gpa: std.mem.Allocator, ast: parser.Ast, opts: Options, diag: *Diag) Error!*Config {
    const cfg = try gpa.create(Config);
    cfg.* = .{ .arena = .init(gpa), .source_arena = ast.arena, .source_files = ast.files, .prefix = opts.prefix, .conf_file = "" };
    var b: Builder = .{ .a = cfg.arena.allocator(), .gpa = gpa, .diag = diag, .opts = opts, .cfg = cfg };
    cfg.error_log.path = b.fullPath("logs/error.log") catch {
        cfg.deinit();
        gpa.destroy(cfg);
        return error.OutOfMemory;
    };
    b.buildMain(ast.root) catch |e| {
        cfg.deinit();
        gpa.destroy(cfg);
        return e;
    };
    if (b.failed) {
        cfg.deinit();
        gpa.destroy(cfg);
        return error.ConfigFailed;
    }
    return cfg;
}

pub fn destroy(gpa: std.mem.Allocator, cfg: *Config) void {
    cfg.deinit();
    gpa.destroy(cfg);
}

/// Parse and build from a file, the way `zhttpd -c FILE` does.
pub fn load(gpa: std.mem.Allocator, conf_file: []const u8, opts: Options, diag: *Diag) Error!*Config {
    const ast = parser.parseFile(gpa, conf_file, .{ .conf_prefix = opts.conf_prefix, .sources = opts.sources }, diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseFailed => return error.ConfigFailed,
    };
    // `build` owns the AST from here on and frees it on every error.
    const cfg = try build(gpa, ast, opts, diag);
    cfg.conf_file = conf_file;
    return cfg;
}

/// Same as `load` but from text (tests).
pub fn loadString(gpa: std.mem.Allocator, src: []const u8, opts: Options, diag: *Diag) Error!*Config {
    const ast = parser.parseString(gpa, src, "test.conf", .{ .conf_prefix = opts.conf_prefix, .sources = opts.sources }, diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseFailed => return error.ConfigFailed,
    };
    return build(gpa, ast, opts, diag);
}

test "parse sizes and times" {
    const t = std.testing;
    try t.expectEqual(@as(?u64, 1048576), parseSize("1m"));
    try t.expectEqual(@as(?u64, 10240), parseSize("10K"));
    try t.expectEqual(@as(?u64, null), parseSize("17179869184g"));
    try t.expectEqual(@as(?u32, 65000), parseTimeMs("65"));
    try t.expectEqual(@as(?u32, 5400000), parseTimeMs("1h30m"));
    try t.expectEqual(@as(?u32, 500), parseTimeMs("500ms"));
}

test "build a typical config" {
    const t = std.testing;
    var diag: Diag = .{ .gpa = t.allocator };
    defer diag.deinit();
    const cfg = loadString(t.allocator,
        \\worker_processes auto;
        \\events { worker_connections 1024; }
        \\http {
        \\  default_type application/octet-stream;
        \\  keepalive_timeout 65;
        \\  gzip_comp_level 6;
        \\  map $http_upgrade $connection_upgrade { default upgrade; '' close; }
        \\  upstream app { server 127.0.0.1:9000; keepalive 16; }
        \\  server {
        \\    listen 80 default_server;
        \\    listen [::]:80 default_server;
        \\    server_name _;
        \\    return 444;
        \\  }
        \\  server {
        \\    listen 8080;
        \\    server_name example.com *.example.com www.example.* ~^(?<sub>.+)\.example\.org$;
        \\    root /srv/www;
        \\    add_header X-Frame-Options DENY;
        \\    location / { try_files $uri $uri/ =404; }
        \\    location /api/ { proxy_pass http://app/; proxy_set_header Host $host; }
        \\    location ~* \.(css|js)$ { expires 7d; add_header Cache-Control "public"; }
        \\    location = /404.html { internal; }
        \\    location @fallback { return 302 /; }
        \\    if ($host = old.example.com) { return 301 https://example.com$request_uri; }
        \\    frobnicate on;
        \\  }
        \\}
    , .{ .prefix = "/usr/local/nginx", .conf_prefix = "/usr/local/nginx/conf" }, &diag) catch |e| {
        for (diag.messages.items) |m| std.debug.print("got: {s}\n", .{m.text});
        return e;
    };
    defer destroy(t.allocator, cfg);
    try t.expectEqual(@as(usize, 2), cfg.servers.len);
    try t.expectEqual(@as(usize, 3), cfg.listens.len);
    try t.expectEqual(@as(u32, 65_000), cfg.servers[1].conf.keepalive_timeout_ms);
    try t.expectEqual(@as(usize, 4), cfg.servers[1].locations.len);
    try t.expectEqual(@as(usize, 1), cfg.servers[1].named.len);
    try t.expect(cfg.servers[1].locations[1].conf.proxy != null);
    try t.expectEqualStrings("/srv/www", cfg.servers[1].locations[0].conf.root.literal());
    // add_header in the regex location replaces the server-level list
    try t.expectEqual(@as(usize, 1), cfg.servers[1].locations[2].conf.add_headers.len);
    try t.expectEqual(@as(usize, 1), cfg.servers[1].locations[0].conf.add_headers.len);
    try t.expect(diag.has("unknown directive \"frobnicate\" ignored in test.conf:26"));
    try t.expect(diag.has("\"gzip_comp_level\" directive is not implemented by zhttpd, ignored"));
    try t.expect(cfg.findMap("connection_upgrade") != null);
}

test "config errors are nginx-like" {
    const t = std.testing;
    const cases = [_]struct { src: []const u8, msg: []const u8 }{
        .{ .src = "http { listen 80; }", .msg = "\"listen\" directive is not allowed here in test.conf:1" },
        .{ .src = "http { server { root; } }", .msg = "invalid number of arguments in \"root\" directive in test.conf:1" },
        .{ .src = "http { sendfile maybe; }", .msg = "invalid value \"maybe\" in \"sendfile\" directive, it must be \"on\" or \"off\"" },
        .{ .src = "http { sendfile_max_chunk nope; }", .msg = "\"sendfile_max_chunk\" directive invalid value" },
        .{ .src = "http { server { location { } } }", .msg = "invalid number of arguments in \"location\" directive" },
        .{ .src = "http { server; }", .msg = "directive \"server\" has no opening \"{\"" },
        .{ .src = "events { use select; }", .msg = "invalid event type \"select\"" },
    };
    for (cases) |cs| {
        var diag: Diag = .{ .gpa = t.allocator };
        defer diag.deinit();
        try t.expectError(error.ConfigFailed, loadString(t.allocator, cs.src, .{ .prefix = "/p", .conf_prefix = "/p/conf" }, &diag));
        t.expect(diag.has(cs.msg)) catch |e| {
            for (diag.messages.items) |m| std.debug.print("got: {s}\n", .{m.text});
            return e;
        };
    }
    // strict mode turns unknown directives into errors
    var diag: Diag = .{ .gpa = t.allocator };
    defer diag.deinit();
    try t.expectError(error.ConfigFailed, loadString(t.allocator, "foo bar;", .{ .prefix = "/p", .conf_prefix = "/p", .strict = true }, &diag));
    try t.expect(diag.has("unknown directive \"foo\" in test.conf:1"));
}

test "directives that would leave a server open are refused" {
    const t = std.testing;
    const cases = [_]struct { src: []const u8, msg: ?[]const u8 }{
        .{ .src = "http { server { location / { auth_request /check; } } }", .msg = "\"auth_request\" is not implemented" },
        .{ .src = "http { auth_request off; }", .msg = null },
        .{ .src = "http { server { ssl_verify_client on; } }", .msg = "\"ssl_verify_client\" is not implemented" },
        .{ .src = "http { ssl_verify_client optional; }", .msg = "\"ssl_verify_client\" is not implemented" },
        .{ .src = "http { ssl_verify_client off; }", .msg = null },
    };
    for (cases) |cs| {
        var diag: Diag = .{ .gpa = t.allocator };
        defer diag.deinit();
        const loaded = loadString(t.allocator, cs.src, .{ .prefix = "/p", .conf_prefix = "/p" }, &diag);
        if (cs.msg) |msg| {
            try t.expectError(error.ConfigFailed, loaded);
            try t.expect(diag.has(msg));
        } else destroy(t.allocator, try loaded);
    }
}

test "auth_basic inheritance, limit_except and satisfy" {
    const t = std.testing;
    var diag: Diag = .{ .gpa = t.allocator };
    defer diag.deinit();
    const cfg = try loadString(t.allocator,
        \\http {
        \\  auth_basic "site"; auth_basic_user_file users;
        \\  server {
        \\    location /same { }
        \\    location /own { auth_basic own; satisfy any; }
        \\    location /open { auth_basic off; limit_except GET { auth_basic write; } }
        \\    location /file { limit_except GET { auth_basic_user_file $user_file; } }
        \\  }
        \\}
    , .{ .prefix = "/p", .conf_prefix = "/p/conf" }, &diag);
    defer destroy(t.allocator, cfg);
    const locs = cfg.servers[0].locations;
    for (locs) |loc| {
        const lc = loc.conf;
        try t.expectEqualStrings("/p/conf/users", lc.basic_auth.user_file.?.raw);
        if (eq(loc.name, "/same")) {
            try t.expectEqualStrings("site", lc.basic_auth.realm.?.raw);
            try t.expectEqual(runtime.Satisfy.all, lc.satisfy);
        } else if (eq(loc.name, "/own")) {
            try t.expectEqualStrings("own", lc.basic_auth.realm.?.raw);
            try t.expectEqual(runtime.Satisfy.any, lc.satisfy);
        } else if (eq(loc.name, "/open")) {
            try t.expect(lc.basic_auth.realm == null);
            try t.expect(lc.limit_except.?.auth_set);
            try t.expectEqualStrings("write", lc.limit_except.?.auth.realm.?.raw);
        } else {
            try t.expect(!lc.limit_except.?.auth_set);
            try t.expectEqualStrings("$user_file", lc.limit_except.?.auth.user_file.?.raw);
        }
    }
    try t.expectEqual(@as(usize, 4), locs.len);
}

test "limit_req zones, inheritance and errors" {
    const t = std.testing;
    var diag: Diag = .{ .gpa = t.allocator };
    defer diag.deinit();
    // A zone may be defined after its use.
    const cfg = try loadString(t.allocator,
        \\http {
        \\  limit_req zone=slow;
        \\  server {
        \\    location /same { }
        \\    location /own { limit_req zone=slow burst=5 nodelay; limit_req zone=fast delay=2; limit_req_status 429; limit_req_dry_run on; }
        \\  }
        \\  map $host $key { default x; }
        \\  limit_req_zone $key zone=slow:1m rate=30r/m;
        \\  limit_req_zone $binary_remote_addr$missing zone=fast:64k rate=10r/s;
        \\}
    , .{ .prefix = "/p", .conf_prefix = "/p" }, &diag);
    defer destroy(t.allocator, cfg);
    try t.expect(diag.has("no \"map\" defines \"$missing\""));
    try t.expect(!diag.has("\"$key\""));
    try t.expectEqual(@as(usize, 2), cfg.limit_zones.len);
    const slow = cfg.limit_zones[0];
    try t.expectEqual(@as(u64, 2 * std.time.us_per_s), slow.interval_us);
    try t.expectEqual(@as(usize, 1024 * 1024 / @sizeOf(Limiter.Slot)), slow.slots);
    const locs = cfg.servers[0].locations;
    const own, const same = if (eq(locs[0].name, "/own")) .{ locs[0].conf, locs[1].conf } else .{ locs[1].conf, locs[0].conf };
    try t.expectEqual(@as(usize, 1), same.limit_reqs.len);
    try t.expectEqual(slow, same.limit_reqs[0].zone);
    try t.expectEqual(@as(u16, 503), same.limit_req_status);
    try t.expectEqual(@as(usize, 2), own.limit_reqs.len);
    try t.expectEqual(@as(u32, 5), own.limit_reqs[0].burst);
    try t.expectEqual(@as(u32, 0), own.limit_reqs[1].burst);
    try t.expectEqual(@as(u16, 429), own.limit_req_status);
    try t.expect(own.limit_req_dry_run);

    const cases = [_]struct { src: []const u8, msg: []const u8 }{
        .{ .src = "limit_req_zone $uri zone=a rate=1r/s;", .msg = "invalid zone \"zone=a\"" },
        .{ .src = "limit_req_zone $uri zone=a:1 rate=1r/s;", .msg = "invalid zone size" },
        .{ .src = "limit_req_zone $uri zone=a:1m rate=0r/s;", .msg = "invalid rate" },
        .{ .src = "limit_req_zone $uri zone=a:1m rate=5;", .msg = "invalid rate" },
        .{ .src = "limit_req_zone $uri zone=a:1m rate=1r/s; limit_req_zone $uri zone=a:1m rate=1r/s;", .msg = "\"a\" is duplicate" },
        .{ .src = "limit_req zone=a;", .msg = "unknown limit_req zone \"a\"" },
        .{ .src = "limit_req_zone $uri zone=a:1m rate=1r/s; limit_req burst=1;", .msg = "must have the \"zone\" parameter" },
        .{ .src = "limit_req_zone $uri zone=a:1m rate=1r/s; limit_req zone=a burst=x;", .msg = "invalid parameter \"burst=x\"" },
        .{ .src = "limit_req_status 200;", .msg = "must be between 400 and 599" },
        .{ .src = "satisfy some;", .msg = "invalid value \"some\"" },
    };
    for (cases) |cs| {
        var failed: Diag = .{ .gpa = t.allocator };
        defer failed.deinit();
        const src = try std.fmt.allocPrint(t.allocator, "http {{ {s} }}", .{cs.src});
        defer t.allocator.free(src);
        try t.expectError(error.ConfigFailed, loadString(t.allocator, src, .{ .prefix = "/p", .conf_prefix = "/p" }, &failed));
        t.expect(failed.has(cs.msg)) catch |e| {
            for (failed.messages.items) |m| std.debug.print("got: {s}\n", .{m.text});
            return e;
        };
    }
}

test "gzip starts from nginx defaults" {
    const t = std.testing;
    var diag: Diag = .{ .gpa = t.allocator };
    defer diag.deinit();
    const cfg = try loadString(t.allocator, "http { gzip on; server { } server { gzip off; gzip_types text/css; gzip_min_length 1k; } }", .{ .prefix = "/p", .conf_prefix = "/p" }, &diag);
    defer destroy(t.allocator, cfg);
    const on, const off = .{ cfg.servers[0].conf, cfg.servers[1].conf };
    try t.expect(on.gzip and !off.gzip);
    try t.expectEqual(@as(u64, 20), on.gzip_min_length);
    try t.expectEqual(@as(u64, 1024), off.gzip_min_length);
    try t.expectEqual(@as(usize, 1), on.gzip_types.?.len);
    try t.expectEqualStrings("text/css", off.gzip_types.?[0]);
    try t.expectEqualStrings(html_type, off.gzip_types.?[1]);
}

test "user is resolved by a superuser and ignored otherwise" {
    const t = std.testing;
    var diag: Diag = .{ .gpa = t.allocator };
    defer diag.deinit();
    const opts: Options = .{ .prefix = "/p", .conf_prefix = "/p" };
    const src = "user no-such-user-here; http { }";
    if (std.c.geteuid() == 0) {
        try t.expectError(error.ConfigFailed, loadString(t.allocator, src, opts, &diag));
        try t.expect(diag.has("unknown user \"no-such-user-here\""));
    } else {
        const cfg = try loadString(t.allocator, src, opts, &diag);
        defer destroy(t.allocator, cfg);
        try t.expect(cfg.user == null);
        try t.expect(diag.has("super-user privileges, ignored"));
    }
}

test "log paths are collected from every level once" {
    const t = std.testing;
    var diag: Diag = .{ .gpa = t.allocator };
    defer diag.deinit();
    const cfg = try loadString(t.allocator,
        \\error_log /l/main;
        \\http { access_log /l/http; server { access_log /l/server;
        \\  location /a { access_log /l/a; location /a/b { error_log /l/b; } if ($arg_x) { access_log /l/if; } }
        \\  location @n { access_log /l/named; }
        \\  location /s { access_log /dev/stdout; error_log stderr; } } }
    , .{ .prefix = "/p", .conf_prefix = "/p" }, &diag);
    defer destroy(t.allocator, cfg);
    const paths = try cfg.logPaths(t.allocator);
    defer t.allocator.free(paths);
    for ([_][]const u8{ "/l/main", "/l/server", "/l/a", "/l/b", "/l/if", "/l/named" }) |want| {
        var seen: usize = 0;
        for (paths) |path| seen += @intFromBool(eq(path, want));
        try t.expectEqual(@as(usize, 1), seen);
    }
    try t.expectEqual(@as(usize, 6), paths.len);
}

test "a wildcard socket keeps each address's ssl and servers" {
    const t = std.testing;
    var diag: Diag = .{ .gpa = t.allocator };
    defer diag.deinit();
    const cfg = try loadString(t.allocator,
        \\events {}
        \\http {
        \\  server { listen 8080; server_name plain; }
        \\  server { listen 127.0.0.1:8080 ssl; server_name secure; }
        \\  server { listen 127.0.0.1:8080; server_name secure-too; }
        \\}
    , .{ .prefix = "/tmp/", .conf_prefix = "/tmp/" }, &diag);
    defer destroy(t.allocator, cfg);
    try t.expectEqual(@as(usize, 1), cfg.listens.len);
    const l = &cfg.listens[0];
    const loopback = addr_mod.parseHostPort("127.0.0.1:8080", 0).?.addr;
    const other = addr_mod.parseHostPort("10.0.0.1:8080", 0).?.addr;
    try t.expect(l.sslFor(loopback));
    try t.expect(!l.sslFor(other));
    try t.expectEqual(cfg.servers[1], l.defaultFor(loopback));
    try t.expectEqual(cfg.servers[0], l.defaultFor(other));
    // One `listen ... ssl` covers every server on that address.
    for (l.entries) |e| try t.expectEqual(e.addr.isWildcard(), e.plain);
}

test "HTTP protocol inheritance and TCP/QUIC socket separation" {
    const t = std.testing;
    var diag: Diag = .{ .gpa = t.allocator };
    defer diag.deinit();
    const cfg = try loadString(t.allocator,
        \\events {}
        \\http {
        \\  http2 on;
        \\  quic_retry on;
        \\  server {
        \\    listen 127.0.0.1:8443 ssl default_server;
        \\    listen 127.0.0.1:8443 quic default_server;
        \\    server_name first;
        \\  }
        \\  server {
        \\    listen 127.0.0.1:8443 ssl;
        \\    listen 127.0.0.1:8443 quic;
        \\    http2 off;
        \\    http3 off;
        \\    quic_retry off;
        \\    server_name second;
        \\  }
        \\}
    , .{ .prefix = "/tmp/", .conf_prefix = "/tmp/" }, &diag);
    defer destroy(t.allocator, cfg);
    try t.expectEqual(@as(usize, 2), cfg.listens.len);
    try t.expect(!cfg.listens[0].opts.quic);
    try t.expect(cfg.listens[1].opts.quic);
    try t.expect(cfg.listens[1].opts.ssl);
    for (cfg.listens) |l| try t.expectEqual(@as(usize, 2), l.entries.len);
    try t.expect(cfg.servers[0].http2);
    try t.expect(cfg.servers[0].http3);
    try t.expect(!cfg.servers[1].http2);
    try t.expect(!cfg.servers[1].http3);
    try t.expect(cfg.servers[0].quic_retry and !cfg.servers[1].quic_retry);
    try t.expectEqual(@as(usize, 0), cfg.ignored_count);
}

test "sendfile_max_chunk defaults, inheritance and disabling" {
    const t = std.testing;
    var diag: Diag = .{ .gpa = t.allocator };
    defer diag.deinit();
    const cfg = try loadString(t.allocator,
        \\http {
        \\  server { listen 8080; }
        \\  server {
        \\    listen 8081;
        \\    sendfile_max_chunk 3m;
        \\    location /inherit { }
        \\    location /off { sendfile_max_chunk 0; }
        \\    location /small { sendfile_max_chunk 64k; }
        \\  }
        \\}
    , .{ .prefix = "/p", .conf_prefix = "/p", .strict = true }, &diag);
    defer destroy(t.allocator, cfg);
    try t.expectEqual(@as(u64, 2 * 1024 * 1024), cfg.servers[0].conf.sendfile_max_chunk);
    try t.expectEqual(@as(u64, 3 * 1024 * 1024), cfg.servers[1].locations[0].conf.sendfile_max_chunk);
    try t.expectEqual(@as(u64, 0), cfg.servers[1].locations[1].conf.sendfile_max_chunk);
    try t.expectEqual(@as(u64, 64 * 1024), cfg.servers[1].locations[2].conf.sendfile_max_chunk);
}

test "upstream servers, idle connections and Unix sockets" {
    const t = std.testing;
    var diag: Diag = .{ .gpa = t.allocator };
    defer diag.deinit();
    const cfg = try loadString(t.allocator,
        \\http {
        \\  upstream app {
        \\    server 127.0.0.1:9000 weight=3 max_conns=7;
        \\    server unix:/run/app.sock max_fails=0 fail_timeout=1m backup slow_start=5s;
        \\    server 127.0.0.1:9001 down;
        \\    keepalive 4;
        \\    keepalive_requests 10;
        \\    keepalive_time 5m;
        \\    keepalive_timeout 2s;
        \\  }
        \\  proxy_next_upstream error non_idempotent;
        \\  server {
        \\    listen 8080;
        \\    location /app { proxy_pass http://app; }
        \\    location /off { proxy_next_upstream off; proxy_pass http://unix:/run/web.sock:/base/; }
        \\    location /php { fastcgi_pass unix:/run/php.sock; fastcgi_keep_conn on; }
        \\  }
        \\}
    , .{ .prefix = "/p", .conf_prefix = "/p" }, &diag);
    defer destroy(t.allocator, cfg);
    const u = cfg.upstreams[0];
    try t.expectEqual(@as(usize, 3), u.peers.len);
    try t.expectEqual(@as(u32, 3), u.peers[0].weight);
    try t.expectEqual(@as(u32, 3), u.peers[0].effective_weight);
    try t.expectEqual(@as(u32, 7), u.peers[0].max_conns);
    try t.expectEqual(@as(u32, 1), u.peers[0].max_fails);
    try t.expectEqualStrings("/run/app.sock", u.peers[1].path.?);
    try t.expect(u.peers[1].backup and u.peers[1].max_fails == 0 and u.peers[1].fail_timeout_ms == 60_000);
    try t.expect(u.peers[2].down and !u.peers[0].down);
    try t.expect(diag.has("upstream server parameter \"slow_start=5s\" ignored"));
    try t.expectEqual([4]u32{ 4, 10, 300_000, 2_000 }, [4]u32{ u.keepalive, u.keepalive_requests, u.keepalive_time_ms, u.keepalive_timeout_ms });

    const locations = cfg.servers[0].locations;
    const app, const off, const php = .{ locations[0].conf, locations[1].conf, locations[2].conf };
    try t.expectEqual(u, app.proxy.?.upstream);
    try t.expectEqual(runtime.NextUpstream{ .timeout = false, .non_idempotent = true }, app.proxy_next_upstream);
    try t.expectEqual(runtime.NextUpstream{ .@"error" = false, .timeout = false }, off.proxy_next_upstream);
    try t.expectEqualStrings("/run/web.sock", off.proxy.?.upstream.peers[0].path.?);
    try t.expectEqualStrings("/base/", off.proxy.?.uri.?.literal());
    try t.expectEqualStrings("localhost", off.proxy.?.host);
    try t.expectEqual(@as(u32, 32), off.proxy.?.upstream.keepalive);
    try t.expectEqualStrings("/run/php.sock", php.proxy.?.upstream.peers[0].path.?);
    try t.expect(php.fastcgi_keep_conn and !app.fastcgi_keep_conn);
}

test "bad upstream settings are errors" {
    const t = std.testing;
    const servers = [_]struct { args: []const u8, msg: []const u8 }{
        .{ .args = "server 127.0.0.1:1 weight=0", .msg = "invalid parameter \"weight=0\"" },
        .{ .args = "server 127.0.0.1:1 max_fails=x", .msg = "invalid parameter \"max_fails=x\"" },
        .{ .args = "server 127.0.0.1:1 max_conns=-1", .msg = "invalid parameter \"max_conns=-1\"" },
        .{ .args = "server 127.0.0.1:1 fail_timeout=soon", .msg = "invalid parameter \"fail_timeout=soon\"" },
        .{ .args = "server unix:relative.sock", .msg = "invalid Unix socket path in \"unix:relative.sock\"" },
        .{ .args = "server unix:/" ++ @as([200]u8, @splat('x')), .msg = "invalid Unix socket path" },
        .{ .args = "server 127.0.0.1:1; keepalive many", .msg = "invalid value \"many\" in \"keepalive\" directive" },
        .{ .args = "server 127.0.0.1:1; keepalive_requests -1", .msg = "invalid value \"-1\" in \"keepalive_requests\" directive" },
    };
    inline for (servers) |cs| {
        var diag: Diag = .{ .gpa = t.allocator };
        defer diag.deinit();
        try t.expectError(error.ConfigFailed, loadString(t.allocator, "http { upstream u { " ++ cs.args ++ "; } }", .{ .prefix = "/p", .conf_prefix = "/p" }, &diag));
        t.expect(diag.has(cs.msg)) catch |e| {
            for (diag.messages.items) |m| std.debug.print("got: {s}\n", .{m.text});
            return e;
        };
    }
}

test "https upstreams share equal TLS settings" {
    const t = std.testing;
    var diag: Diag = .{ .gpa = t.allocator };
    defer diag.deinit();
    const result = loadString(t.allocator,
        \\http {
        \\  proxy_ssl_trusted_certificate ca.pem;
        \\  server {
        \\    listen 8080;
        \\    location /a { proxy_pass https://127.0.0.1; }
        \\    location /b { proxy_pass https://127.0.0.1:444/x; proxy_ssl_name backend.test; }
        \\    location /c { proxy_pass https://127.0.0.1:443; proxy_ssl_verify off; proxy_ssl_server_name off; }
        \\    location /d { proxy_pass http://127.0.0.1; }
        \\  }
        \\}
    , .{ .prefix = "/p", .conf_prefix = "/p/conf" }, &diag);
    if (!tls_enabled) {
        try t.expectError(error.ConfigFailed, result);
        return t.expect(diag.has("https upstreams require a build with TLS"));
    }
    const cfg = try result;
    defer destroy(t.allocator, cfg);
    const l = cfg.servers[0].locations;
    const a, const b, const c, const d = .{ l[0].conf.proxy.?, l[1].conf.proxy.?, l[2].conf.proxy.?, l[3].conf.proxy.? };
    try t.expectEqual(@as(usize, 2), cfg.upstream_tls.len);
    try t.expectEqual(a.tls, b.tls);
    try t.expectEqualStrings("/p/conf/ca.pem", a.tls.?.ca_file.?);
    try t.expect(a.tls.?.verify and a.tls.?.server_name and !c.tls.?.verify and !c.tls.?.server_name and d.tls == null);
    try t.expectEqual([2]u16{ 443, 444 }, [2]u16{ a.upstream.peers[0].addr.port, b.upstream.peers[0].addr.port });
    try t.expectEqualStrings("127.0.0.1", c.host);
    try t.expectEqualStrings("backend.test", l[1].conf.proxy_tls_name.?.literal());
}
