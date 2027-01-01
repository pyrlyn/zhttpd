//! Native TOML application settings and explicit compatibility dispatch.
const std = @import("std");
const http = @import("http");
const nginx = @import("nginx");
const apache = @import("apache");
const litespeed = @import("litespeed");
const caddy = @import("caddy");
const support = @import("settings");
const Error = support.Error || error{BadVariable};
const C = http.config;
pub const Compatibility = enum { self, nginx, apache, litespeed, caddy };
pub const Options = struct { prefix: []const u8, conf_prefix: []const u8, strict: bool = false, quiet_ignored: bool = false, compatibility: Compatibility = .nginx, acme_domains: []const []const u8 = &.{}, sources: ?*http.config_watch.Sources = null };
const Modules = struct { http: bool = true, self: bool = true, nginx: bool = true, apache: bool = true, litespeed: bool = true, caddy: bool = true, websocket: bool = true, logging: bool = true, fastcgi: bool = true, wsgi: bool = true, acme: bool = true, load_balancer: bool = true };
const Policies = struct {
    gzip: ?bool = null,
    json_errors: ?bool = null,
    cors_origins: ?[]const []const u8 = null,
    cors_methods: ?[]const []const u8 = null,
    cors_headers: ?[]const []const u8 = null,
    cors_credentials: ?bool = null,
    rate_limit: ?u32 = null,
    rate_burst: ?u32 = null,
    jwt_secret_file: ?[]const u8 = null,
    jwt_issuer: ?[]const u8 = null,
    jwt_audience: ?[]const u8 = null,
    jwt_scope: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
};
const Route = struct { path: ?[]const u8 = null, match: enum { prefix, exact } = .prefix, methods: []const []const u8 = &.{}, policies: Policies = .{}, response: ?[]const u8 = null, root: ?[]const u8 = null, proxy: ?[]const u8 = null, proxy_ca: ?[]const u8 = null, upstream_keepalive: ?u32 = null, websocket: bool = false, fastcgi: ?[]const u8 = null, wsgi: ?[]const u8 = null, status: u16 = 200 };
const AltSvc = union(enum) { on: bool, value: []const u8 };
/// `[http]` or one `[[http.servers]]`. Null means unset: a server then takes the
/// value of `[http]`, and that one the default.
const Native = struct {
    line: u32 = 0,
    listen: []const []const u8 = &.{},
    names: []const []const u8 = &.{},
    root: ?[]const u8 = null,
    response: ?[]const u8 = null,
    health_path: ?[]const u8 = null,
    certificate: ?[]const u8 = null,
    key: ?[]const u8 = null,
    password_file: ?[]const u8 = null,
    acme: ?bool = null,
    routes: std.ArrayList(Route) = .empty,
    shared: Shared = .{},
};
const Shared = struct {
    policies: Policies = .{},
    index: ?[]const u8 = null,
    http2: ?bool = null,
    http3: ?bool = null,
    quic_retry: ?bool = null,
    alt_svc: ?AltSvc = null,
    max_body_size: ?u32 = null,
    keepalive_timeout_ms: ?u32 = null,
    header_timeout_ms: ?u32 = null,
    body_timeout_ms: ?u32 = null,
    send_timeout_ms: ?u32 = null,
};
/// Fills the unset fields of `own` from `base`.
fn inherit(comptime T: type, own: T, base: T) T {
    var out = own;
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        if (@FieldType(T, name) == Policies) {
            @field(out, name) = inherit(Policies, @field(own, name), @field(base, name));
        } else if (@field(own, name) == null) @field(out, name) = @field(base, name);
    }
    return out;
}
const Logging = struct { access: ?[]const u8 = null, format: []const u8 = "combined", error_path: ?[]const u8 = null, level: ?u8 = null };
const KeyPassword = struct { key: []const u8 = "", password_file: []const u8 = "" };
const Settings = struct {
    load_balancer: http.load_balancer.Settings = .{},
    acme: http.acme.Settings = .{},
    certificates: std.ArrayList(http.acme.Settings) = .empty,
    has_acme: bool = false,
    logging: Logging = .{},
    tls_password_file: ?[]const u8 = null,
    key_passwords: std.ArrayList(KeyPassword) = .empty,
    has_logging: bool = false,
    modules: Modules = .{},
    compatibility: ?Compatibility = null,
    config: ?[]const u8 = null,
    prefix: ?[]const u8 = null,
    pid: ?[]const u8 = null,
    auto_reload: bool = true,
    error_log: ?[]const u8 = null,
    native: Native = .{},
    servers: std.ArrayList(*Native) = .empty,
    has_http: bool = false,

    /// 0 is `[http]`, the others follow in the file's order.
    fn at(s: *Settings, i: usize) *Native {
        return if (i == 0) &s.native else s.servers.items[i - 1];
    }
};
const Value = union(enum) { strings: []const []const u8, string: []const u8, boolean: bool, number: u32 };
const Toml = struct {
    a: std.mem.Allocator,
    file: []const u8,
    diag: *http.diag.Diag,
    line: u32 = 0,
    fn fail(p: *Toml, comptime message: []const u8, args: anytype) Error {
        p.diag.add(.emerg, p.file, p.line, message, args);
        return error.ConfigFailed;
    }
    fn string(p: *Toml, v: Value) Error![]const u8 {
        return if (v == .string) v.string else p.fail("expected a TOML string", .{});
    }
    fn strings(p: *Toml, v: Value) Error![]const []const u8 {
        return if (v == .strings) v.strings else p.fail("expected a TOML string array", .{});
    }
    fn boolean(p: *Toml, v: Value) Error!bool {
        return if (v == .boolean) v.boolean else p.fail("expected a TOML boolean", .{});
    }
    fn number(p: *Toml, v: Value) Error!u32 {
        return if (v == .number) v.number else p.fail("expected a nonnegative integer", .{});
    }
    fn policy(p: *Toml, out: *Policies, key: []const u8, v: Value) Error!bool {
        inline for (@typeInfo(Policies).@"struct".field_names) |name| {
            if (std.mem.eql(u8, key, name)) {
                const T = @typeInfo(@FieldType(Policies, name)).optional.child;
                @field(out, name) = if (T == bool) try p.boolean(v) else if (T == u32) try p.number(v) else if (T == []const u8) try p.string(v) else try p.strings(v);
                return true;
            }
        }
        return false;
    }
    fn value(p: *Toml, input: []const u8) Error!Value {
        const text = std.mem.trim(u8, input, " \t\r");
        if (text.len == 0) return p.fail("missing TOML value", .{});
        if (text[0] == '[') {
            var items: std.ArrayList([]const u8) = .empty;
            var i: usize = 1;
            while (true) {
                while (i < text.len and (text[i] == ' ' or text[i] == '\t')) : (i += 1) {}
                if (i >= text.len) return p.fail("unterminated TOML string array (use one line)", .{});
                if (text[i] == ']') {
                    const rest = std.mem.trimStart(u8, text[i + 1 ..], " \t\r");
                    if (rest.len > 0 and rest[0] != '#') return p.fail("unexpected data after array", .{});
                    return .{ .strings = try items.toOwnedSlice(p.a) };
                }
                if (text[i] != '"' and text[i] != 39) return p.fail("expected a string array element", .{});
                const start = i;
                const quote = text[i];
                i += 1;
                while (i < text.len and text[i] != quote) : (i += 1) {
                    if (quote == '"' and text[i] == 92) i += 1;
                }
                if (i >= text.len) return p.fail("unterminated array string", .{});
                i += 1;
                try items.append(p.a, try p.string(try p.value(text[start..i])));
                while (i < text.len and (text[i] == ' ' or text[i] == '\t')) : (i += 1) {}
                if (i < text.len and text[i] == ',') i += 1 else if (i >= text.len or text[i] != ']') return p.fail("expected comma or closing bracket", .{});
            }
        }
        if (text[0] == '"' or text[0] == '\'') {
            var out: std.ArrayList(u8) = .empty;
            var i: usize = 1;
            while (i < text.len) : (i += 1) {
                if (text[i] == text[0]) {
                    const rest = std.mem.trimStart(u8, text[i + 1 ..], " \t\r");
                    if (rest.len > 0 and rest[0] != '#') return p.fail("unexpected data after string", .{});
                    return .{ .string = try out.toOwnedSlice(p.a) };
                }
                if (text[i] < 0x20 and text[i] != '\t') return p.fail("control character in TOML string", .{});
                if (text[0] == '"' and text[i] == '\\') {
                    i += 1;
                    if (i >= text.len) return p.fail("unterminated escape", .{});
                    const ch: u8 = switch (text[i]) {
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        'b' => 8,
                        'f' => 12,
                        '"' => '"',
                        '\\' => '\\',
                        'u', 'U' => blk: {
                            const count: usize = if (text[i] == 'u') 4 else 8;
                            if (text.len - i - 1 < count) return p.fail("short Unicode escape", .{});
                            const cp = std.fmt.parseInt(u21, text[i + 1 .. i + 1 + count], 16) catch return p.fail("invalid Unicode escape", .{});
                            var buf: [4]u8 = undefined;
                            const n = std.unicode.utf8Encode(cp, &buf) catch return p.fail("invalid Unicode code point", .{});
                            try out.appendSlice(p.a, buf[0..n]);
                            i += count;
                            break :blk 0;
                        },
                        else => return p.fail("invalid TOML escape", .{}),
                    };
                    if (ch != 0) try out.append(p.a, ch);
                } else try out.append(p.a, text[i]);
            }
            return p.fail("unterminated TOML string", .{});
        }
        const end = std.mem.indexOfScalar(u8, text, '#') orelse text.len;
        const raw = std.mem.trim(u8, text[0..end], " \t\r");
        if (std.mem.eql(u8, raw, "true")) return .{ .boolean = true };
        if (std.mem.eql(u8, raw, "false")) return .{ .boolean = false };
        var digits: std.ArrayList(u8) = .empty;
        for (raw, 0..) |ch, i| {
            if (ch == '_') {
                if (i == 0 or i + 1 == raw.len or !std.ascii.isDigit(raw[i - 1]) or !std.ascii.isDigit(raw[i + 1])) return p.fail("invalid numeric separator", .{});
            } else if (std.ascii.isDigit(ch) or (ch == '+' and i == 0)) try digits.append(p.a, ch) else return p.fail("unsupported TOML value; expected string, boolean or decimal integer", .{});
        }
        const number_text = if (digits.items.len > 0 and digits.items[0] == '+') digits.items[1..] else digits.items;
        if (number_text.len > 1 and number_text[0] == '0') return p.fail("leading zeros are not permitted", .{});
        return .{ .number = std.fmt.parseInt(u32, number_text, 10) catch return p.fail("invalid integer", .{}) };
    }
    fn parse(p: *Toml, text: []const u8) Error!Settings {
        var result: Settings = .{};
        var section: []const u8 = "";
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var tables: std.StringHashMapUnmanaged(void) = .empty;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            p.line += 1;
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            if (line[0] == '[') {
                const end = std.mem.indexOfScalar(u8, line, '#') orelse line.len;
                const table = std.mem.trimEnd(u8, line[0..end], " \t\r");
                if (std.mem.eql(u8, table, "[[http.routes]]")) {
                    try result.native.routes.append(p.a, .{});
                    section = "http.routes";
                    result.has_http = true;
                    continue;
                }
                if (std.mem.eql(u8, table, "[[http.servers]]")) {
                    const server = try p.a.create(Native);
                    server.* = .{ .line = p.line };
                    try result.servers.append(p.a, server);
                    section = "http.servers";
                    result.has_http = true;
                    continue;
                }
                if (std.mem.eql(u8, table, "[[http.servers.routes]]")) {
                    const server = result.servers.getLastOrNull() orelse return p.fail("[[http.servers.routes]] requires [[http.servers]] before it", .{});
                    try server.routes.append(p.a, .{});
                    section = "http.servers.routes";
                    continue;
                }
                if (std.mem.eql(u8, table, "[[tls.certificates]]")) {
                    try result.key_passwords.append(p.a, .{});
                    section = "tls.certificates";
                    continue;
                }
                if (std.mem.eql(u8, table, "[[acme.certificates]]")) {
                    try result.certificates.append(p.a, .{});
                    section = "acme.certificates";
                    continue;
                }
                if (!std.mem.endsWith(u8, table, "]")) return p.fail("invalid table", .{});
                section = std.mem.trim(u8, table[1 .. table.len - 1], " \t");
                if (std.mem.eql(u8, section, "http.servers.tls")) {
                    if (result.servers.items.len == 0) return p.fail("[http.servers.tls] requires [[http.servers]] before it", .{});
                } else if (!std.mem.eql(u8, section, "modules") and !std.mem.eql(u8, section, "server") and !std.mem.eql(u8, section, "http") and !std.mem.eql(u8, section, "http.tls") and !std.mem.eql(u8, section, "tls") and !std.mem.eql(u8, section, "logging") and !std.mem.eql(u8, section, "acme") and !std.mem.eql(u8, section, "load_balancer")) return p.fail("unknown table {s}", .{section});
                // This table belongs to the server above it, so each one may have it.
                const table_id = if (std.mem.eql(u8, section, "http.servers.tls")) try std.fmt.allocPrint(p.a, "{s}.{d}", .{ section, result.servers.items.len }) else section;
                const entry = try tables.getOrPut(p.a, table_id);
                if (entry.found_existing) return p.fail("duplicate table {s}", .{section});
                continue;
            }
            const sep = std.mem.indexOfScalar(u8, line, '=') orelse return p.fail("expected key = value", .{});
            const key = std.mem.trim(u8, line[0..sep], " \t");
            const server: ?*Native = if (std.mem.startsWith(u8, section, "http.servers")) result.servers.items[result.servers.items.len - 1] else if (std.mem.startsWith(u8, section, "http")) &result.native else null;
            const id = if (server != null and server != &result.native)
                try std.fmt.allocPrint(p.a, "{s}.{d}.{d}.{s}", .{ section, result.servers.items.len, server.?.routes.items.len, key })
            else
                try std.fmt.allocPrint(p.a, "{s}.{d}.{s}", .{ section, if (std.mem.eql(u8, section, "http.routes")) result.native.routes.items.len else if (std.mem.eql(u8, section, "acme.certificates")) result.certificates.items.len else if (std.mem.eql(u8, section, "tls.certificates")) result.key_passwords.items.len else 0, key });
            const entry = try seen.getOrPut(p.a, id);
            if (entry.found_existing) return p.fail("duplicate key {s}", .{key});
            const v = try p.value(line[sep + 1 ..]);
            if (std.mem.eql(u8, section, "modules")) {
                var found = false;
                inline for (.{ "http", "self", "nginx", "apache", "litespeed", "caddy", "websocket", "logging", "fastcgi", "wsgi", "acme", "load_balancer" }) |field| if (std.mem.eql(u8, key, field)) {
                    @field(result.modules, field) = try p.boolean(v);
                    found = true;
                };
                if (!found) return p.fail("unknown module {s}", .{key});
            } else if (std.mem.eql(u8, section, "acme") or std.mem.eql(u8, section, "acme.certificates")) {
                const legacy = std.mem.eql(u8, section, "acme");
                if (legacy) result.has_acme = true;
                const ac = if (legacy) &result.acme else &result.certificates.items[result.certificates.items.len - 1];
                if (std.mem.eql(u8, key, "encrypt_key")) ac.encrypt_key = try p.boolean(v) else if (std.mem.eql(u8, key, "password_file")) {
                    ac.password_file = try p.string(v);
                    if (ac.password_file.?.len == 0) return p.fail("ACME password_file must not be empty", .{});
                } else if (std.mem.eql(u8, key, "name")) ac.name = try p.string(v) else if (std.mem.eql(u8, key, "dns_env_file")) ac.dns_env_file = try p.string(v) else if (std.mem.eql(u8, key, "domains")) ac.domains = try p.strings(v) else if (std.mem.eql(u8, key, "challenge")) ac.challenge = std.meta.stringToEnum(http.acme.Challenge, try p.string(v)) orelse return p.fail("ACME challenge must be http-01 or dns-01", .{}) else if (std.mem.eql(u8, key, "dns_provider")) ac.dns_provider = try p.string(v) else if (std.mem.eql(u8, key, "dns_resolvers")) ac.dns_resolvers = try p.strings(v) else if (std.mem.eql(u8, key, "dns_propagation_wait_seconds")) ac.dns_propagation_wait_seconds = try p.number(v) else if (std.mem.eql(u8, key, "operation_timeout_seconds")) ac.operation_timeout_seconds = try p.number(v) else if (std.mem.eql(u8, key, "domain")) ac.domain = try p.string(v) else if (std.mem.eql(u8, key, "email")) ac.email = try p.string(v) else if (std.mem.eql(u8, key, "directory")) ac.directory = try p.string(v) else if (std.mem.eql(u8, key, "storage")) ac.storage = try p.string(v) else if (std.mem.eql(u8, key, "client")) ac.client = try p.string(v) else if (std.mem.eql(u8, key, "accept_terms")) ac.accept_terms = try p.boolean(v) else if (std.mem.eql(u8, key, "check_interval_seconds")) ac.check_interval_seconds = try p.number(v) else if (std.mem.eql(u8, key, "http_port") or std.mem.eql(u8, key, "renew_before_days")) {
                    const value_ = try p.number(v);
                    if (value_ == 0 or value_ > 65535) return p.fail("invalid ACME port/days", .{});
                    if (std.mem.eql(u8, key, "http_port")) ac.http_port = @intCast(value_) else ac.renew_before_days = @intCast(value_);
                } else return p.fail("unknown ACME setting {s}", .{key});
            } else if (std.mem.eql(u8, section, "tls.certificates")) {
                const entry_ = &result.key_passwords.items[result.key_passwords.items.len - 1];
                if (std.mem.eql(u8, key, "key")) entry_.key = try p.string(v) else if (std.mem.eql(u8, key, "password_file")) entry_.password_file = try p.string(v) else return p.fail("unknown TLS certificate setting {s}", .{key});
            } else if (std.mem.eql(u8, section, "tls")) {
                if (!std.mem.eql(u8, key, "password_file")) return p.fail("unknown common TLS setting {s}", .{key});
                result.tls_password_file = try p.string(v);
                if (result.tls_password_file.?.len == 0) return p.fail("tls.password_file must not be empty", .{});
            } else if (std.mem.eql(u8, section, "load_balancer")) {
                var found = false;
                inline for (.{ "node_id", "backend", "publish_backend" }) |field| if (std.mem.eql(u8, key, field)) {
                    @field(result.load_balancer, field) = try p.string(v);
                    found = true;
                };
                inline for (.{ "node_ids", "node_urls" }) |field| if (std.mem.eql(u8, key, field)) {
                    @field(result.load_balancer, field) = try p.strings(v);
                    found = true;
                };
                inline for (.{ "interval_ms", "ttl_ms", "threshold_percent", "min_improvement_percent", "max_connections", "memory_limit_mb", "cpu_capacity" }) |field| if (std.mem.eql(u8, key, field)) {
                    @field(result.load_balancer, field) = try p.number(v);
                    found = true;
                };
                if (std.mem.eql(u8, key, "enabled")) {
                    result.load_balancer.enabled = try p.boolean(v);
                    found = true;
                }
                if (!found) return p.fail("unknown load_balancer setting {s}", .{key});
            } else if (std.mem.eql(u8, section, "logging")) {
                result.has_logging = true;
                if (std.mem.eql(u8, key, "access")) result.logging.access = try p.string(v) else if (std.mem.eql(u8, key, "format")) {
                    const f = try p.string(v);
                    if (!std.mem.eql(u8, f, "combined") and !std.mem.eql(u8, f, "common") and !std.mem.eql(u8, f, "json")) return p.fail("logging.format must be combined, common or json", .{});
                    result.logging.format = f;
                } else if (std.mem.eql(u8, key, "error")) result.logging.error_path = try p.string(v) else if (std.mem.eql(u8, key, "level")) result.logging.level = http.logging.level(try p.string(v)) orelse return p.fail("unknown logging level", .{}) else return p.fail("unknown logging setting {s}", .{key});
            } else if (std.mem.eql(u8, section, "server")) {
                if (std.mem.eql(u8, key, "auto_reload")) result.auto_reload = try p.boolean(v) else if (std.mem.eql(u8, key, "compatibility")) result.compatibility = std.meta.stringToEnum(Compatibility, try p.string(v)) orelse return p.fail("compatibility must be self, nginx, apache, litespeed or caddy", .{}) else if (std.mem.eql(u8, key, "config")) result.config = try p.string(v) else if (std.mem.eql(u8, key, "prefix")) result.prefix = try p.string(v) else if (std.mem.eql(u8, key, "pid")) result.pid = try p.string(v) else if (std.mem.eql(u8, key, "error_log")) result.error_log = try p.string(v) else return p.fail("unknown server setting {s}", .{key});
            } else if (server) |n| {
                result.has_http = true;
                if (std.mem.endsWith(u8, section, ".tls")) try p.tlsKey(n, key, v) else if (std.mem.endsWith(u8, section, ".routes")) try p.routeKey(&n.routes.items[n.routes.items.len - 1], key, v) else try p.serverKey(n, key, v);
            } else return p.fail("key must be inside a known table", .{});
        }
        if (result.load_balancer.enabled and !result.modules.load_balancer) return p.fail("load_balancer module is disabled", .{});
        result.load_balancer.validate() catch return p.fail("invalid load_balancer settings (membership, origins, capacities or timing)", .{});
        const mode = result.compatibility orelse return p.fail("server.compatibility is required", .{});
        if (!result.modules.http) return p.fail("http module is disabled", .{});
        const active = switch (mode) {
            .self => result.modules.self,
            .nginx => result.modules.nginx,
            .apache => result.modules.apache,
            .litespeed => result.modules.litespeed,
            .caddy => result.modules.caddy,
        };
        if (!active) return p.fail("selected compatibility module {s} is disabled", .{@tagName(mode)});
        if (mode != .self and result.config == null) return p.fail("server.config is required for external compatibility", .{});
        if (mode != .self and result.has_http) return p.fail("[http] settings are only valid with compatibility = self", .{});
        if (mode == .self and result.config != null) return p.fail("server.config is not used with compatibility = self", .{});
        for (0..result.servers.items.len + 1) |i| for (result.at(i).routes.items) |r| {
            if (r.fastcgi != null and !result.modules.fastcgi) return p.fail("fastcgi module is disabled", .{});
            if (r.wsgi != null and (!result.modules.wsgi or !result.modules.fastcgi)) return p.fail("wsgi requires enabled wsgi and fastcgi modules", .{});
            if (r.websocket and !result.modules.websocket) return p.fail("websocket module is disabled", .{});
        };
        if (!result.modules.logging and result.has_logging) return p.fail("logging module is disabled", .{});
        if (result.has_acme and result.certificates.items.len > 0) return p.fail("use either [acme] or [[acme.certificates]], not both", .{});
        for (result.key_passwords.items) |entry_| {
            if (entry_.key.len == 0 or entry_.password_file.len == 0) return p.fail("tls.certificates requires nonempty key and password_file", .{});
        }
        const legacy = result.has_acme;
        if (legacy) try result.certificates.append(p.a, result.acme);
        if (result.certificates.items.len > 0) {
            if (!result.modules.acme) return p.fail("acme module is disabled", .{});
            for (result.certificates.items, 0..) |*ac, i| {
                const prefix = if (legacy) "acme.0." else try std.fmt.allocPrint(p.a, "acme.certificates.{d}.", .{i + 1});
                if (!legacy and ac.name.len == 0) return p.fail("each ACME certificate requires a name", .{});
                for (ac.name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return p.fail("invalid ACME certificate name", .{});
                if (ac.encrypt_key and ac.password_file == null) return p.fail("encrypt_key requires this ACME certificate's password_file", .{});
                try p.normalizeAcme(ac, seen, prefix);
                if (ac.name.len == 0) ac.name = ac.domain;
                for (result.certificates.items[0..i]) |other| {
                    if (std.mem.eql(u8, ac.name, other.name)) return p.fail("duplicate ACME certificate name {s}", .{ac.name});
                    for (ac.domains) |domain| for (other.domains) |other_domain| {
                        if (std.mem.eql(u8, domain, other_domain)) return p.fail("domain {s} belongs to multiple ACME certificates", .{domain});
                    };
                }
            }
            result.has_acme = true;
            result.acme = result.certificates.items[0];
        }
        if (mode == .self) for (0..result.servers.items.len + 1) |i| {
            const n = result.at(i);
            n.acme = try p.managed(n, result.has_acme, i == 0);
        };
        return result;
    }
    fn serverKey(p: *Toml, n: *Native, key: []const u8, v: Value) Error!void {
        const eql = std.mem.eql;
        if (eql(u8, key, "listen")) {
            n.listen = if (v == .strings) v.strings else try p.a.dupe([]const u8, &.{try p.string(v)});
            if (n.listen.len == 0) return p.fail("listen requires at least one address", .{});
        } else if (eql(u8, key, "server_names")) {
            n.names = try p.strings(v);
            for (n.names, 0..) |name, i| {
                if (!validServerName(name)) return p.fail("invalid server name \"{s}\": use a host name, or *.example.com for its subdomains", .{name});
                for (n.names[0..i]) |other| if (std.ascii.eqlIgnoreCase(name, other)) return p.fail("duplicate server name {s}", .{name});
            }
        } else if (eql(u8, key, "root")) {
            n.root = try p.string(v);
        } else if (eql(u8, key, "response")) {
            n.response = try p.string(v);
        } else if (eql(u8, key, "health_path")) {
            n.health_path = try p.string(v);
        } else if (eql(u8, key, "index")) {
            n.shared.index = try p.string(v);
        } else if (eql(u8, key, "alt_svc")) {
            if (v == .boolean) {
                n.shared.alt_svc = .{ .on = v.boolean };
                return;
            }
            if (v != .string or v.string.len == 0) return p.fail("alt_svc must be true, false or a header value", .{});
            for (v.string) |ch| if (ch < 0x20 or ch >= 0x7f) return p.fail("invalid character in alt_svc", .{});
            n.shared.alt_svc = .{ .value = v.string };
        } else {
            inline for (.{ "http2", "http3", "quic_retry" }) |field| if (eql(u8, key, field)) {
                @field(n.shared, field) = try p.boolean(v);
                return;
            };
            inline for (.{ "max_body_size", "keepalive_timeout_ms", "header_timeout_ms", "body_timeout_ms", "send_timeout_ms" }) |field| if (eql(u8, key, field)) {
                @field(n.shared, field) = try p.number(v);
                return;
            };
            if (!try p.policy(&n.shared.policies, key, v)) return p.fail("unknown HTTP setting {s}", .{key});
        }
    }
    fn tlsKey(p: *Toml, n: *Native, key: []const u8, v: Value) Error!void {
        if (std.mem.eql(u8, key, "certificate")) {
            n.certificate = try p.string(v);
        } else if (std.mem.eql(u8, key, "key")) {
            n.key = try p.string(v);
        } else if (std.mem.eql(u8, key, "acme")) {
            n.acme = try p.boolean(v);
        } else if (std.mem.eql(u8, key, "password_file")) {
            n.password_file = try p.string(v);
            if (n.password_file.?.len == 0) return p.fail("TLS password_file must not be empty", .{});
        } else return p.fail("unknown TLS setting {s}", .{key});
    }
    fn routeKey(p: *Toml, r: *Route, key: []const u8, v: Value) Error!void {
        if (std.mem.eql(u8, key, "path")) r.path = try p.string(v) else if (std.mem.eql(u8, key, "match")) r.match = std.meta.stringToEnum(@TypeOf(r.match), try p.string(v)) orelse return p.fail("route match must be prefix or exact", .{}) else if (std.mem.eql(u8, key, "response")) r.response = try p.string(v) else if (std.mem.eql(u8, key, "root")) r.root = try p.string(v) else if (std.mem.eql(u8, key, "proxy")) r.proxy = try p.string(v) else if (std.mem.eql(u8, key, "proxy_ca")) r.proxy_ca = try p.string(v) else if (std.mem.eql(u8, key, "upstream_keepalive")) r.upstream_keepalive = try p.number(v) else if (std.mem.eql(u8, key, "fastcgi")) r.fastcgi = try p.string(v) else if (std.mem.eql(u8, key, "wsgi")) r.wsgi = try p.string(v) else if (std.mem.eql(u8, key, "websocket")) r.websocket = try p.boolean(v) else if (std.mem.eql(u8, key, "status")) {
            const code = try p.number(v);
            if (code < 200 or code > 599) return p.fail("route status must be 200..599", .{});
            r.status = @intCast(code);
        } else if (std.mem.eql(u8, key, "methods")) r.methods = try p.strings(v) else if (try p.policy(&r.policies, key, v)) {} else return p.fail("unknown route setting {s}", .{key});
    }
    /// Whether the server's certificates come from [acme]. `[http]` alone means
    /// so without saying it; a file may also hold plain and manual servers.
    fn managed(p: *Toml, n: *const Native, has_acme: bool, first: bool) Error!bool {
        const wanted = n.acme orelse (has_acme and first);
        if (wanted and !has_acme) return p.fail("tls.acme requires [acme] or [[acme.certificates]]", .{});
        if (wanted and (n.certificate != null or n.key != null)) return p.fail("ACME manages TLS certificate paths; remove certificate and key or set acme = false", .{});
        return wanted;
    }
    fn hasKey(p: *Toml, seen: std.StringHashMapUnmanaged(void), prefix: []const u8, key: []const u8) Error!bool {
        return seen.contains(try std.mem.concat(p.a, u8, &.{ prefix, key }));
    }
    fn normalizeAcme(p: *Toml, ac: *http.acme.Settings, seen: std.StringHashMapUnmanaged(void), prefix: []const u8) Error!void {
        if (!ac.accept_terms) return p.fail("acme.accept_terms must explicitly be true", .{});
        const has_domain = try p.hasKey(seen, prefix, "domain");
        const has_domains = try p.hasKey(seen, prefix, "domains");
        if (has_domain and has_domains) return p.fail("ACME domain and domains are mutually exclusive", .{});
        if (has_domain) ac.domains = try p.a.dupe([]const u8, &.{ac.domain});
        if (ac.domains.len == 0 or std.mem.indexOfScalar(u8, ac.email, '@') == null) return p.fail("ACME requires nonempty domains and contact email", .{});
        const normalized = try p.a.alloc([]const u8, ac.domains.len);
        for (ac.domains, 0..) |domain, i| {
            const wildcard = std.mem.startsWith(u8, domain, "*.");
            if (!http.acme.validDomain(if (wildcard) domain[2..] else domain)) return p.fail("invalid ACME DNS domain {s}", .{domain});
            if (wildcard and ac.challenge != .@"dns-01") return p.fail("wildcard certificates require dns-01", .{});
            normalized[i] = try std.ascii.allocLowerString(p.a, domain);
            for (normalized[0..i]) |previous| if (std.mem.eql(u8, previous, normalized[i])) return p.fail("duplicate ACME domain {s}", .{domain});
        }
        ac.domains = normalized;
        ac.domain = normalized[0];
        // Give each SAN set its own cache. A changed set cannot reuse a certificate
        // with stale names while waiting for its first background renewal.
        if (normalized.len == 1) {
            ac.cert_name = if (std.mem.startsWith(u8, ac.domain, "*.")) try std.fmt.allocPrint(p.a, "_{s}", .{ac.domain[1..]}) else ac.domain;
        } else {
            const sorted = try p.a.dupe([]const u8, normalized);
            std.mem.sort([]const u8, sorted, {}, struct {
                fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
                    return std.mem.lessThan(u8, lhs, rhs);
                }
            }.less);
            var hash = std.crypto.hash.sha2.Sha256.init(.{});
            for (sorted) |domain| {
                hash.update(domain);
                hash.update("\n");
            }
            var digest: [32]u8 = undefined;
            hash.final(&digest);
            ac.cert_name = try std.fmt.allocPrint(p.a, "san-{s}", .{std.fmt.bytesToHex(digest, .lower)});
        }
        if (ac.challenge == .@"dns-01") {
            if (ac.dns_provider.len == 0 or std.mem.eql(u8, ac.dns_provider, "manual")) return p.fail("dns-01 requires an automatic dns_provider", .{});
            for (ac.dns_provider) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return p.fail("invalid DNS provider code", .{});
            for (ac.dns_resolvers) |resolver| {
                if (resolver.len == 0) return p.fail("empty DNS resolver", .{});
                for (resolver) |ch| if (ch <= 32 or ch == 127) return p.fail("invalid DNS resolver", .{});
            }
        } else if (try p.hasKey(seen, prefix, "dns_provider") or try p.hasKey(seen, prefix, "dns_resolvers") or try p.hasKey(seen, prefix, "dns_propagation_wait_seconds")) return p.fail("DNS settings require dns-01", .{});
        if (ac.dns_env_file) |path| {
            if (path.len == 0) return p.fail("dns_env_file must not be empty", .{});
            if (ac.challenge != .@"dns-01") return p.fail("DNS settings require dns-01", .{});
        }
        if (ac.operation_timeout_seconds == 0) return p.fail("ACME operation timeout must be positive", .{});
        if (ac.dns_propagation_wait_seconds >= ac.operation_timeout_seconds) return p.fail("DNS propagation wait must be shorter than operation timeout", .{});
        if (ac.check_interval_seconds == 0) return p.fail("ACME interval must be positive", .{});
        if (!std.mem.startsWith(u8, ac.directory, "https://")) return p.fail("ACME directory requires HTTPS", .{});
    }
};

fn validServerName(name: []const u8) bool {
    const host = if (std.mem.startsWith(u8, name, "*.")) name[2..] else name;
    if (host.len == 0 or host.len > 253 or host[0] == '.' or host[host.len - 1] == '.' or std.mem.indexOf(u8, host, "..") != null) return false;
    for (host) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '.' and ch != '_') return false;
    return true;
}

fn native(gpa: std.mem.Allocator, file: []const u8, root: []const u8, settings: *const Settings, diag: *http.diag.Diag) Error!*C.Config {
    var b = try support.Builder.init(gpa, file, root, diag);
    errdefer support.destroy(gpa, b.cfg);
    const first = &settings.native;
    // Without an address, [http] only holds what its servers have in common.
    if (first.listen.len > 0 or settings.servers.items.len == 0) {
        try nativeServer(&b, root, first, first.shared);
    } else if (first.names.len > 0 or first.root != null or first.response != null or first.health_path != null or first.routes.items.len > 0 or first.password_file != null or
        (first.acme != true and (first.certificate != null or first.key != null)))
    {
        return b.fail(.{ .name = "http", .args = &.{}, .file = file, .line = 0 }, "http.listen is required for the names, content or certificate of [http]", .{});
    }
    for (settings.servers.items) |n| try nativeServer(&b, root, n, inherit(Shared, n.shared, first.shared));
    try nativeListens(&b);
    b.cfg.source_files = try support.append(b.a, []const u8, b.cfg.source_files, file);
    return b.cfg;
}

/// Checks that every server can be reached, and picks the default of each
/// address: the server without names, else the first one in the file.
fn nativeListens(b: *support.Builder) Error!void {
    for (b.cfg.listens, 0..) |*l, li| {
        for (b.cfg.listens[0..li]) |other| {
            if (other.opts.quic != l.opts.quic or other.addr.port != l.addr.port or other.addr.family != l.addr.family) continue;
            if (!other.addr.isWildcard() and !l.addr.isWildcard()) continue;
            const s = l.entries[0].server;
            return b.fail(.{ .name = "listen", .args = &.{}, .file = s.file, .line = s.line }, "port {d} is used by all addresses and by a single one; give all servers the same address", .{l.addr.port});
        }
        var default: usize = 0;
        for (l.entries, 0..) |e, i| {
            const node: support.Node = .{ .name = "listen", .args = &.{}, .file = e.server.file, .line = e.server.line };
            for (l.entries[0..i]) |other| {
                if (other.server == e.server) return b.fail(node, "a server lists the same address twice", .{});
                if (other.server.names.len == 0 and e.server.names.len == 0) return b.fail(node, "two servers on one address need server_names", .{});
                for (e.server.names) |name| for (other.server.names) |taken| {
                    if (std.meta.activeTag(name) == std.meta.activeTag(taken) and std.mem.eql(u8, nameText(name), nameText(taken))) return b.fail(node, "server name {s} is used twice on one address", .{nameText(name)});
                };
            }
            if (e.server.names.len == 0) default = i;
        }
        for (l.entries, 0..) |*e, i| e.default = i == default;
    }
}

fn nameText(name: C.ServerName) []const u8 {
    return switch (name) {
        .exact, .lead => |text| text,
        else => "",
    };
}

fn nativeServer(b: *support.Builder, root: []const u8, n: *const Native, shared: Shared) Error!void {
    const origin: support.Node = .{ .name = "http", .args = &.{}, .file = b.cfg.conf_file, .line = n.line };
    const s = try b.server(origin, null);
    for (n.names) |name| try b.name(s, name);
    if (n.listen.len == 0) return b.fail(origin, "http.listen is required", .{});
    if (n.root != null and n.response != null) return b.fail(origin, "http.root and http.response are mutually exclusive", .{});
    if (n.root) |path| s.conf.root = try b.literal(try b.fullPath(root, path));
    try b.indexes(s.conf, &.{shared.index orelse "index.html"});
    s.conf.client_max_body_size = shared.max_body_size orelse 1024 * 1024;
    s.conf.keepalive_timeout_ms = shared.keepalive_timeout_ms orelse 75_000;
    s.client_header_timeout_ms = shared.header_timeout_ms orelse 60_000;
    s.conf.client_body_timeout_ms = shared.body_timeout_ms orelse 60_000;
    s.conf.send_timeout_ms = shared.send_timeout_ms orelse 60_000;
    try applyPolicies(b, origin, s.conf, shared.policies, root);
    if ((n.certificate != null) != (n.key != null)) return b.fail(origin, "TLS certificate and key must be specified together", .{});
    const secure = n.certificate != null;
    // A plain server does not follow the protocols that [http] sets for all. It
    // may ask for HTTP/2 itself, which clients then start directly.
    if (!secure) {
        if (n.shared.http3 == true) return b.fail(origin, "HTTP/3 requires a TLS certificate", .{});
        if (n.shared.alt_svc) |a| if (a != .on or a.on) return b.fail(origin, "alt_svc requires a TLS certificate", .{});
    }
    s.http2 = if (secure) shared.http2 == true else n.shared.http2 == true;
    const http3 = secure and shared.http3 == true;
    if (n.shared.quic_retry == true and !http3) return b.fail(origin, "quic_retry requires http3", .{});
    s.quic_retry = http3 and shared.quic_retry == true;
    // ACME paths are complete, and `applyAcme` finds its servers by them.
    if (n.certificate) |cert| s.tls.certificate = if (n.acme == true) cert else try b.fullPath(root, cert);
    if (n.key) |key| s.tls.certificate_key = try b.fullPath(root, key);
    if (n.password_file) |path| s.tls.password_file = try b.fullPath(root, path);
    for (n.listen) |text| {
        const addr = try b.address(origin, text, 80);
        try b.listen(s, addr, secure, false);
        if (http3) try b.listen(s, addr, true, true);
    }
    if (secure) if (shared.alt_svc) |a| if (a != .on or a.on) {
        if (a == .on and !http3) return b.fail(origin, "alt_svc = true requires http3 = true", .{});
        // HTTP/3 has the port of the address the client reached.
        const value: http.expr.Expr = if (a == .value) try b.literal(a.value) else .{ .raw = "h3=\":$server_port\"; ma=86400", .parts = try b.a.dupe(http.expr.Part, &.{ .{ .lit = "h3=\":" }, .{ .v = .server_port }, .{ .lit = "\"; ma=86400" } }) };
        s.conf.add_headers = try support.append(b.a, C.AddHeader, s.conf.add_headers, .{ .name = "Alt-Svc", .value = value, .always = true });
    };
    var fallback = false;
    for (n.routes.items) |r| {
        const route_path = r.path orelse return b.fail(origin, "each route requires path", .{});
        const count: u8 = @as(u8, @intFromBool(r.response != null)) + @as(u8, @intFromBool(r.root != null)) + @as(u8, @intFromBool(r.proxy != null)) + @as(u8, @intFromBool(r.websocket)) + @as(u8, @intFromBool(r.fastcgi != null)) + @as(u8, @intFromBool(r.wsgi != null));
        if (count != 1) return b.fail(origin, "route requires exactly one of response, root, proxy, websocket, fastcgi, wsgi", .{});
        if (r.status != 200 and r.response == null) return b.fail(origin, "route status only applies to response", .{});
        const loc = try b.locationMethods(s, origin, route_path, if (r.match == .exact) .exact else .prefix, r.methods);
        try applyPolicies(b, origin, loc.conf, r.policies, root);
        fallback = fallback or (r.match == .prefix and std.mem.eql(u8, route_path, "/"));
        if (r.response) |text| loc.stmts = try b.a.dupe(C.Stmt, &.{.{ .ret = .{ .code = r.status, .text = try b.literal(text) } }});
        if (r.root) |path| loc.conf.root = try b.literal(try b.fullPath(root, path));
        if (r.proxy_ca) |ca| {
            if (r.proxy == null or !std.mem.startsWith(u8, r.proxy.?, "https://")) return b.fail(origin, "proxy_ca only applies to an https proxy", .{});
            loc.conf.proxy_tls.ca_file = try b.fullPath(root, ca);
        }
        if (r.upstream_keepalive != null and r.proxy == null and r.fastcgi == null) return b.fail(origin, "upstream_keepalive only applies to proxy and fastcgi", .{});
        if (r.proxy) |url| try b.proxy(loc.conf, origin, url);
        if (r.websocket) loc.conf.websocket = .{};
        if (r.fastcgi orelse r.wsgi) |target| {
            if (std.mem.cutPrefix(u8, target, "unix:")) |path| try b.proxyUnix(loc.conf, origin, if (path.len > 0) try b.fullPath(root, path) else "") else {
                if (std.mem.indexOfScalar(u8, target, '/') != null) return b.fail(origin, "gateway requires host:port or unix:PATH", .{});
                try b.proxy(loc.conf, origin, target);
            }
            loc.conf.gateway = if (r.wsgi != null) .wsgi else .fastcgi;
            // An application may bind a process to each connection, so this is asked for.
            loc.conf.fastcgi_keep_conn = (r.upstream_keepalive orelse 0) > 0;
        }
        if (r.upstream_keepalive) |count_idle| loc.conf.proxy.?.upstream.keepalive = count_idle;
    }
    if (n.root == null and !fallback) {
        const loc = try b.location(s, origin, "/");
        loc.stmts = try b.a.dupe(C.Stmt, &.{.{ .ret = .{ .code = if (n.response != null) 200 else 404, .text = if (n.response) |text| try b.literal(text) else null } }});
    } else if (fallback and n.response != null) return b.fail(origin, "http.response conflicts with a / prefix route", .{});
    if (n.health_path) |path| {
        const loc = try b.locationMethods(s, origin, path, .exact, &.{"GET"});
        loc.conf.health = true;
        loc.conf.jwt = null;
        loc.conf.rate_limit = 0;
    }
}

fn applyPolicies(b: *support.Builder, node: support.Node, lc: *C.LocConf, p: Policies, root: []const u8) Error!void {
    if (p.gzip) |v| lc.gzip = v;
    if (p.json_errors) |v| lc.json_errors = v;
    if (p.content_type) |v| {
        for (v) |ch| if (ch < 0x20 or ch == 0x7f) return b.fail(node, "invalid content_type", .{});
        lc.default_type = v;
    }
    if (p.cors_origins) |v| lc.cors.origins = v;
    if (p.cors_methods) |v| lc.cors.methods = v;
    if (p.cors_headers) |v| lc.cors.headers = v;
    if (p.cors_credentials) |v| lc.cors.credentials = v;
    if (p.rate_limit) |v| lc.rate_limit = v;
    if (p.rate_burst) |v| lc.rate_burst = v;
    if (p.jwt_secret_file) |file| {
        const path = try b.fullPath(root, file);
        var passwords: http.server.password_file.PasswordFile = .{};
        defer passwords.deinit();
        passwords.read(b.a, path) catch return b.fail(node, "cannot read JWT secret file", .{});
        if (passwords.count != 1 or passwords.lines[0].len < 32) return b.fail(node, "JWT secret requires one line of at least 32 bytes", .{});
        lc.jwt = .{ .secret = try b.a.dupe(u8, passwords.lines[0]), .issuer = p.jwt_issuer orelse return b.fail(node, "JWT issuer is required", .{}), .audience = p.jwt_audience orelse return b.fail(node, "JWT audience is required", .{}), .scope = p.jwt_scope orelse "" };
        b.cfg.source_files = try support.append(b.a, []const u8, b.cfg.source_files, path);
    } else if (lc.jwt) |*jwt| {
        if (p.jwt_issuer) |v| jwt.issuer = v;
        if (p.jwt_audience) |v| jwt.audience = v;
        if (p.jwt_scope) |v| jwt.scope = v;
    } else if (p.jwt_issuer != null or p.jwt_audience != null or p.jwt_scope != null) return b.fail(node, "JWT policy requires jwt_secret_file", .{});
    http.server.policy.validate(lc) catch |err| return b.fail(node, "invalid HTTP policy: {s}", .{@errorName(err)});
}

pub fn load(gpa: std.mem.Allocator, file: []const u8, opts: Options, diag: *http.diag.Diag) Error!*C.Config {
    const cfg = try loadConfig(gpa, file, opts, diag);
    errdefer support.destroy(gpa, cfg);
    if (opts.sources) |sources| {
        for (cfg.source_files) |path| try sources.observe(path, .file);
        for (cfg.upstream_tls) |t| if (t.ca_file) |path| try sources.observe(path, .tls);
        for (cfg.servers) |srv| {
            if (srv.tls.certificate) |path| try sources.observe(path, .tls);
            if (srv.tls.certificate_key) |path| try sources.observe(path, .tls);
            if (srv.tls.acme_certificates.len == 0) {
                if (srv.tls.password_file) |path| try sources.observe(path, .password);
            } else for (srv.tls.acme_certificates) |index| {
                if (cfg.acme[index].password_file orelse srv.tls.password_file) |path| try sources.observe(path, .password);
            }
        }
        for (cfg.acme) |ac| {
            try sources.observe(ac.certificate, .tls);
            try sources.observe(ac.key, .tls);
            if (ac.encrypt_key and (!http.acme.ready(ac) or http.acme.migrationPending(gpa, ac))) {
                for (http.acme.cache_suffixes) |suffix| {
                    const path = try http.acme.legacyPath(gpa, ac, suffix);
                    defer gpa.free(path);
                    try sources.observe(path, .legacy_tls);
                }
            }
        }
    }
    return cfg;
}

fn loadConfig(gpa: std.mem.Allocator, file: []const u8, opts: Options, diag: *http.diag.Diag) Error!*C.Config {
    if (opts.sources) |sources| try sources.observe(file, .file);
    if (!std.mem.endsWith(u8, file, ".toml")) return adapter(gpa, file, opts.prefix, opts, opts.compatibility, diag);
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var errno: c_int = 0;
    const text = http.os.readFileAlloc(a, file, &errno) catch {
        diag.add(.emerg, file, 0, "cannot read TOML ({d})", .{errno});
        return error.ConfigFailed;
    };
    if (text.len > 1024 * 1024) return error.ConfigFailed;
    var parser: Toml = .{ .a = a, .file = file, .diag = diag };
    var settings = try parser.parse(text);
    const dir = std.fs.path.dirname(file) orelse opts.prefix;
    const root = if (settings.prefix) |p| try std.fs.path.resolve(a, &.{ dir, p }) else dir;
    var acme_domains: std.ArrayList([]const u8) = .empty;
    for (settings.certificates.items) |*ac| {
        ac.storage = try std.fs.path.resolve(a, &.{ root, ac.storage });
        if (ac.password_file) |path| ac.password_file = try std.fs.path.resolve(a, &.{ root, path });
        if (ac.dns_env_file) |path| {
            ac.dns_env_file = try std.fs.path.resolve(a, &.{ root, path });
            if (opts.sources) |sources| try sources.observe(ac.dns_env_file.?, .credentials);
            if (http.acme.fingerprint(ac.dns_env_file.?) == null) return parser.fail("cannot read nonempty dns_env_file for ACME certificate {s}", .{ac.name});
        }
        if (std.mem.indexOfScalar(u8, ac.client, '/')) |_| ac.client = try std.fs.path.resolve(a, &.{ root, ac.client });
        const certificate_dir = if (ac.encrypt_key)
            try std.fmt.allocPrint(a, "{s}/encrypted/{s}/current", .{ ac.storage, ac.cert_name })
        else
            try std.fmt.allocPrint(a, "{s}/certificates", .{ac.storage});
        ac.certificate = try std.fmt.allocPrint(a, "{s}/{s}.crt", .{ certificate_dir, ac.cert_name });
        ac.key = try std.fmt.allocPrint(a, "{s}/{s}.key", .{ certificate_dir, ac.cert_name });
        try acme_domains.appendSlice(a, ac.domains);
    }
    if (settings.has_acme) for (0..settings.servers.items.len + 1) |i| {
        const n = settings.at(i);
        if (n.acme != true) continue;
        n.certificate = settings.certificates.items[0].certificate;
        n.key = settings.certificates.items[0].key;
    };
    const cfg = if (settings.compatibility.? == .self) try native(gpa, file, root, &settings, diag) else blk: {
        const source = try std.fs.path.resolve(a, &.{ dir, settings.config.? });
        var adapter_opts = opts;
        adapter_opts.acme_domains = acme_domains.items;
        break :blk try adapter(gpa, source, root, adapter_opts, settings.compatibility.?, diag);
    };
    errdefer support.destroy(gpa, cfg);
    const own = cfg.arena.allocator();
    if (settings.has_acme) {
        for (settings.certificates.items) |ac| for (cfg.listens) |listener| {
            if (ac.challenge == .@"http-01" and !listener.opts.quic and listener.addr.port == ac.http_port) return parser.fail("HTTP-01 challenge port must be reserved for the ACME client", .{});
        };
        try applyAcme(&parser, cfg, settings.certificates.items, settings.compatibility.?);
    }
    if (settings.tls_password_file) |path| {
        const password_file = try std.fs.path.resolve(own, &.{ root, path });
        for (cfg.servers) |srv| if (srv.tls.password_file == null) {
            srv.tls.password_file = password_file;
        };
    }
    // Manual key mappings are adapter-independent. Match normalized paths, not
    // certificate order or host spelling; one shared key has one password source.
    for (settings.key_passwords.items, 0..) |*entry_, i| {
        entry_.key = try std.fs.path.resolve(a, &.{ root, entry_.key });
        entry_.password_file = try std.fs.path.resolve(a, &.{ root, entry_.password_file });
        for (settings.key_passwords.items[0..i]) |previous| {
            if (std.mem.eql(u8, previous.key, entry_.key)) return parser.fail("duplicate TLS password mapping for key {s}", .{entry_.key});
        }
        var matched = false;
        for (cfg.servers) |srv| {
            if (srv.tls.acme_certificates.len != 0) continue;
            if (srv.tls.certificate_key) |key| {
                const normalized = try std.fs.path.resolve(a, &.{key});
                if (std.mem.eql(u8, normalized, entry_.key)) {
                    srv.tls.password_file = entry_.password_file;
                    matched = true;
                }
            }
        }
        if (!matched) return parser.fail("TLS password mapping requires a matching manual key: {s}", .{entry_.key});
    }
    if (settings.pid) |p| cfg.pid_path = try std.fs.path.resolve(own, &.{ root, p });
    if (settings.error_log) |p| cfg.error_log.path = if (std.mem.eql(u8, p, "stderr")) p else try std.fs.path.resolve(own, &.{ root, p });
    for (cfg.servers) |srv| {
        try validateModuleHandlers(&parser, settings.modules, srv.conf);
        try validateModuleLocations(&parser, settings.modules, srv.locations);
        try validateModuleLocations(&parser, settings.modules, srv.named);
    }
    cfg.auto_reload = settings.auto_reload;
    cfg.logging_enabled = settings.modules.logging;
    cfg.load_balancer = settings.load_balancer;
    cfg.load_balancer.validateWorkers(cfg.worker_processes) catch return parser.fail("load_balancer supports at most 256 workers", .{});
    if (cfg.load_balancer.enabled) {
        cfg.load_balancer.backend = try std.fs.path.resolve(own, &.{ root, cfg.load_balancer.backend });
        if (cfg.load_balancer.publish_backend) |path| cfg.load_balancer.publish_backend = try std.fs.path.resolve(own, &.{ root, path });
    }
    var log_builder: support.Builder = .{ .cfg = cfg, .a = own, .diag = diag };
    const origin: support.Node = .{ .name = "logging", .args = &.{}, .file = file, .line = 0 };
    if (settings.logging.error_path) |p| cfg.error_log.path = try log_builder.logPath(origin, p);
    if (settings.logging.level) |level| cfg.error_log.level = level;
    if (settings.logging.access) |p| {
        const f = settings.logging.format;
        const is_json = std.mem.eql(u8, f, "json");
        const text_ = if (is_json) http.logging.json else if (std.mem.eql(u8, f, "common")) http.logging.common else http.logging.combined;
        const format = try log_builder.logFormat(origin, f, text_, if (is_json) .json else .default);
        const logs_: ?[]C.AccessLog = if (std.mem.eql(u8, p, "off")) null else try own.dupe(C.AccessLog, &.{.{ .path = try log_builder.logPath(origin, p), .format = format }});
        for (cfg.servers) |srv| {
            srv.conf.access_logs = logs_;
            overrideLogs(srv.locations, logs_);
            overrideLogs(srv.named, logs_);
        }
    }
    // Adapters may keep source paths and literals from the TOML arena.
    cfg.retained_arenas = try own.dupe(std.heap.ArenaAllocator, &.{arena});
    return cfg;
}
// Adapter-independent certificate ownership. Never turn a plaintext listener
// into TLS or assign a domain certificate to unrelated virtual hosts.
fn acmeHost(p: *Toml, name: C.ServerName) Error!?[]const u8 {
    return switch (name) {
        .exact => |value| value,
        .lead => |value| try std.fmt.allocPrint(p.a, "*{s}", .{value}),
        else => null,
    };
}
fn applyAcme(p: *Toml, cfg: *C.Config, certificates: []const http.acme.Settings, mode: Compatibility) Error!void {
    const matched = try p.a.alloc(bool, certificates.len);
    @memset(matched, false);
    for (cfg.listens) |listener| {
        if (!listener.opts.ssl) continue;
        for (listener.entries) |entry| {
            const srv = entry.server;
            if (entry.plain or srv.tls.acme_certificates.len > 0) continue;
            // The native format says itself which servers ACME manages.
            if (mode == .self and !std.mem.eql(u8, srv.tls.certificate orelse "", certificates[0].certificate)) continue;
            const any_name = mode == .self and srv.names.len == 0;
            var selected: std.ArrayList(usize) = .empty;
            for (certificates, 0..) |ac, index| {
                var intersects = any_name;
                for (srv.names) |name| {
                    const host = (try acmeHost(p, name)) orelse continue;
                    intersects = intersects or http.acme.covers(ac.domains, host);
                    // An exact certificate may override part of a wildcard virtual host.
                    for (ac.domains) |domain| intersects = intersects or http.acme.covers(&.{host}, domain);
                }
                if (intersects) try selected.append(p.a, index);
            }
            if (selected.items.len == 0) continue;
            for (srv.names) |name| {
                const host = (try acmeHost(p, name)) orelse return p.fail("ACME certificate must cover every name of a managed HTTPS virtual host", .{});
                var covered = false;
                for (selected.items) |index| covered = covered or http.acme.covers(certificates[index].domains, host);
                if (!covered) return p.fail("ACME certificate must cover every name of a managed HTTPS virtual host", .{});
            }
            if (srv.tls.reject_handshake) return p.fail("ACME host rejects TLS handshakes", .{});
            // The first configured certificate is the no-SNI/default fallback.
            srv.tls.certificate = certificates[selected.items[0]].certificate;
            srv.tls.certificate_key = certificates[selected.items[0]].key;
            srv.tls.acme_certificates = try selected.toOwnedSlice(p.a);
            for (srv.tls.acme_certificates) |index| matched[index] = true;
        }
    }
    for (matched, certificates) |used, ac| if (!used) return p.fail("ACME domain {s} requires a matching HTTPS virtual host", .{ac.domain});
    cfg.acme = certificates;
}
fn validateModuleHandlers(p: *Toml, modules: Modules, lc: *C.LocConf) Error!void {
    if (lc.gateway != .http and !modules.fastcgi) return p.fail("fastcgi module is disabled", .{});
    if (lc.gateway == .wsgi and !modules.wsgi) return p.fail("wsgi module is disabled", .{});
    if (lc.websocket != null and !modules.websocket) return p.fail("websocket module is disabled", .{});
}
fn validateModuleLocations(p: *Toml, modules: Modules, locations: []*C.Location) Error!void {
    for (locations) |loc| {
        try validateModuleHandlers(p, modules, loc.conf);
        try validateModuleLocations(p, modules, loc.children);
    }
}
fn overrideLogs(locations: []*C.Location, logs: ?[]C.AccessLog) void {
    for (locations) |loc| {
        loc.conf.access_logs = logs;
        overrideLogs(loc.children, logs);
    }
}
fn adapter(gpa: std.mem.Allocator, file: []const u8, root: []const u8, opts: Options, mode: Compatibility, diag: *http.diag.Diag) Error!*C.Config {
    return switch (mode) {
        .self => {
            diag.add(.emerg, file, 0, "self compatibility requires a .toml configuration", .{});
            return error.ConfigFailed;
        },
        .nginx => blk: {
            const prefix = try std.fmt.allocPrint(gpa, "{s}/", .{std.fs.path.dirname(file) orelse root});
            defer gpa.free(prefix);
            break :blk nginx.load(gpa, file, .{ .prefix = root, .conf_prefix = prefix, .strict = opts.strict, .quiet_ignored = opts.quiet_ignored, .sources = opts.sources }, diag);
        },
        .apache => apache.load(gpa, file, .{ .server_root = root, .sources = opts.sources }, diag),
        .litespeed => litespeed.loadObserved(gpa, file, root, opts.sources, diag),
        .caddy => caddy.loadObserved(gpa, file, root, opts.acme_domains, opts.sources, diag),
    };
}

test "TOML requires known, enabled compatibility and rejects typos" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var d: http.diag.Diag = .{ .gpa = t.allocator };
    defer d.deinit();
    var p: Toml = .{ .a = arena.allocator(), .file = "config.toml", .diag = &d };
    try t.expectError(error.ConfigFailed, p.parse("[http]\nlisten = '8080'\n"));
    try t.expectError(error.ConfigFailed, p.parse("[server]\ncompatibility = 'unknown'\n"));
    try t.expectError(error.ConfigFailed, p.parse("[modules]\napache = false\n[server]\ncompatibility = 'apache'\nconfig = 'httpd.conf'\n"));
    try t.expectError(error.ConfigFailed, p.parse("[server]\ncompatibility = 'self'\n[http]\nlistne = '8080'\n"));
    const valid = try p.parse("[server]\ncompatibility = 'self'\n[http]\nlisten = '8080'\nresponse = \"hello # world\" # comment\n[[http.routes]]\npath = '/health'\nresponse = 'ok'\n");
    try t.expectEqualStrings("hello # world", valid.native.response.?);
    try t.expectEqual(@as(usize, 1), valid.native.routes.items.len);
}

test "ACME cache identity follows normalized SAN set and preserves legacy paths" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var d: http.diag.Diag = .{ .gpa = t.allocator };
    defer d.deinit();
    var p: Toml = .{ .a = arena.allocator(), .file = "config.toml", .diag = &d };
    const base = "[server]\ncompatibility='self'\n[http]\nlisten='8443'\n[acme]\nemail='admin@example.com'\naccept_terms=true\n";
    const legacy = try p.parse(base ++ "domain='Example.COM'\n");
    const single = try p.parse(base ++ "domains=['example.com',] # one-line array\n");
    try t.expectEqualStrings("example.com", legacy.acme.cert_name);
    try t.expectEqualStrings(legacy.acme.cert_name, single.acme.cert_name);
    const first = try p.parse(base ++ "domains=['example.com', 'www.example.com']\n");
    const reordered = try p.parse(base ++ "domains=['WWW.EXAMPLE.COM', 'example.com']\n");
    try t.expectEqualStrings(first.acme.cert_name, reordered.acme.cert_name);
    const changed = try p.parse(base ++ "domains=['example.com', 'new.example.com']\n");
    try t.expect(!std.mem.eql(u8, first.acme.cert_name, changed.acme.cert_name));
    const wildcard = try p.parse(base ++ "domains=['*.Example.com']\nchallenge='dns-01'\ndns_provider='cloudflare'\n");
    try t.expectEqualStrings("_.example.com", wildcard.acme.cert_name);
    try t.expectEqualStrings("*.example.com", wildcard.acme.domains[0]);
}

test "separate certificate records have independent settings and key namespaces" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var d: http.diag.Diag = .{ .gpa = t.allocator };
    defer d.deinit();
    var p: Toml = .{ .a = arena.allocator(), .file = "config.toml", .diag = &d };
    const prefix = "[server]\ncompatibility='self'\n[http]\nlisten='8443'\n";
    const first = "[[acme.certificates]]\nname='wild'\ndomains=['*.example.com']\nemail='a@example.com'\naccept_terms=true\nchallenge='dns-01'\ndns_provider='cloudflare'\ndns_env_file='a.env'\ncheck_interval_seconds=123\n";
    const second = "[[acme.certificates]]\nname='api'\ndomain='api.example.com'\nemail='b@example.com'\naccept_terms=true\nchallenge='dns-01'\ndns_provider='route53'\ndns_env_file='b.env'\ncheck_interval_seconds=456\n";
    const result = try p.parse(prefix ++ first ++ second);
    try t.expectEqual(@as(usize, 2), result.certificates.items.len);
    try t.expectEqualStrings("cloudflare", result.certificates.items[0].dns_provider);
    try t.expectEqualStrings("b.env", result.certificates.items[1].dns_env_file.?);
    try t.expectEqual(@as(u32, 456), result.certificates.items[1].check_interval_seconds);
    try t.expectError(error.ConfigFailed, p.parse(prefix ++ first ++ "dns_provider='route53'\n"));
    try t.expectError(error.ConfigFailed, p.parse(prefix ++ first ++ first));
    try t.expectError(error.ConfigFailed, p.parse(prefix ++ "[acme]\ndomain='example.com'\n" ++ second));
}

test "load balancer TOML validation and module gate" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var d: http.diag.Diag = .{ .gpa = t.allocator };
    defer d.deinit();
    var p: Toml = .{ .a = arena.allocator(), .file = "config.toml", .diag = &d };
    const base = "[server]\ncompatibility='self'\n[http]\nlisten='8080'\n";
    const lb = "[load_balancer]\nenabled=true\nbackend='/shared/metrics'\nnode_id='a'\nnode_ids=['a','b']\nnode_urls=['http://a:8080','https://b']\nmax_connections=100\nmemory_limit_mb=1024\n";
    const parsed = try p.parse(base ++ lb);
    try t.expect(parsed.load_balancer.enabled);
    try t.expectEqual(@as(u32, 100), parsed.load_balancer.max_connections);
    try t.expectError(error.ConfigFailed, p.parse("[modules]\nload_balancer=false\n" ++ base ++ lb));
    try t.expectError(error.ConfigFailed, p.parse(base ++ lb ++ "ttl_ms=100\n"));
    try t.expectError(error.ConfigFailed, p.parse(base ++ lb ++ "threshold_percent=101\n"));
    try t.expectError(error.ConfigFailed, p.parse(base ++ "[load_balancer]\nenabled=true\n"));
    try t.expectError(error.ConfigFailed, p.parse(base ++ lb ++ "unknown=1\n"));
}

test "TOML upstream settings" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var d: http.diag.Diag = .{ .gpa = t.allocator };
    defer d.deinit();
    var p: Toml = .{ .a = arena.allocator(), .file = "config.toml", .diag = &d };
    const base = "[server]\ncompatibility='self'\n[http]\nlisten='8080'\n[[http.routes]]\npath='/'\n";
    const cases = [_]struct { route: []const u8, keepalive: ?u32, keep_conn: bool = false, path: ?[]const u8 = null, wrong: ?[]const u8 = null }{
        .{ .route = "proxy='http://127.0.0.1:1'", .keepalive = 32 },
        .{ .route = "proxy='127.0.0.1:1'\nupstream_keepalive=0", .keepalive = 0 },
        .{ .route = "fastcgi='127.0.0.1:1'", .keepalive = 32 },
        .{ .route = "fastcgi='unix:run/app.sock'\nupstream_keepalive=5", .keepalive = 5, .keep_conn = true, .path = "/srv/run/app.sock" },
        .{ .route = "wsgi='unix:/run/app.sock'", .keepalive = 32, .path = "/run/app.sock" },
        .{ .route = "fastcgi='/run/app.sock'", .keepalive = null, .wrong = "gateway requires host:port or unix:PATH" },
        .{ .route = "fastcgi='unix:'", .keepalive = null, .wrong = "invalid Unix socket path" },
        .{ .route = "wsgi='127.0.0.1:1'\nupstream_keepalive=1", .keepalive = null, .wrong = "upstream_keepalive only applies to proxy and fastcgi" },
        .{ .route = "proxy='http://127.0.0.1:1'\nproxy_ca='ca.pem'", .keepalive = null, .wrong = "proxy_ca only applies to an https proxy" },
        .{ .route = "proxy='ftp://127.0.0.1:1'", .keepalive = null, .wrong = "only http and https upstreams are supported" },
    };
    for (cases) |case| {
        const parsed = try p.parse(try std.mem.concat(arena.allocator(), u8, &.{ base, case.route, "\n" }));
        const result = native(t.allocator, "config.toml", "/srv", &parsed, &d);
        errdefer for (d.messages.items) |m| std.debug.print("got: {s}\n", .{m.text});
        if (case.wrong) |message| {
            try t.expectError(error.ConfigFailed, result);
            try t.expect(d.has(message));
            continue;
        }
        const cfg = try result;
        defer support.destroy(t.allocator, cfg);
        const lc = cfg.servers[0].locations[0].conf;
        try t.expectEqual(case.keepalive.?, lc.proxy.?.upstream.keepalive);
        try t.expectEqual(case.keep_conn, lc.fastcgi_keep_conn);
        try t.expectEqualDeep(case.path, if (lc.proxy.?.upstream.peers[0].path) |path| @as([]const u8, path) else null);
    }
}

fn testNative(a: std.mem.Allocator, text: []const u8) !*C.Config {
    var d: http.diag.Diag = .{ .gpa = a };
    defer d.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const full = try std.mem.concat(arena.allocator(), u8, &.{ "[server]\ncompatibility='self'\n", text });
    var p: Toml = .{ .a = arena.allocator(), .file = "config.toml", .diag = &d };
    const settings = try p.parse(full);
    const cfg = try native(a, "config.toml", "/srv", &settings, &d);
    // Names and paths still point into the parsed text.
    cfg.retained_arenas = try cfg.arena.allocator().dupe(std.heap.ArenaAllocator, &.{arena});
    return cfg;
}

test "native servers share addresses, inherit from [http] and keep their own certificate" {
    const t = std.testing;
    const cfg = try testNative(t.allocator,
        \\[http]
        \\listen = ["127.0.0.1:8443", "[::1]:8443"]
        \\server_names = ["one.example"]
        \\http2 = true
        \\http3 = true
        \\alt_svc = true
        \\max_body_size = 10
        \\gzip = true
        \\response = "one"
        \\[http.tls]
        \\certificate = "one.pem"
        \\key = "one.key"
        \\[[http.servers]]
        \\listen = "127.0.0.1:8443"
        \\response = "two"
        \\http3 = false
        \\alt_svc = false
        \\max_body_size = 20
        \\[http.servers.tls]
        \\certificate = "two.pem"
        \\key = "two.key"
        \\[[http.servers.routes]]
        \\path = "/a"
        \\response = "a"
        \\[[http.servers.routes]]
        \\path = "/b"
        \\response = "b"
        \\[[http.servers]]
        \\listen = "127.0.0.1:8080"
        \\server_names = ["one.example", "*.Two.example"]
        \\[[http.servers.routes]]
        \\path = "/a"
        \\response = "plain"
        \\
    );
    defer support.destroy(t.allocator, cfg);
    try t.expectEqual(@as(usize, 3), cfg.servers.len);
    try t.expectEqual(@as(usize, 5), cfg.listens.len); // two TCP, two QUIC, one plain
    const one, const two, const plain = .{ cfg.servers[0], cfg.servers[1], cfg.servers[2] };
    try t.expectEqualStrings("/srv/one.pem", one.tls.certificate.?);
    try t.expectEqualStrings("/srv/two.key", two.tls.certificate_key.?);
    try t.expect(plain.tls.certificate == null);
    try t.expect(one.http2 and two.http2 and !plain.http2);
    try t.expect(one.conf.gzip and two.conf.gzip and plain.conf.gzip);
    try t.expectEqual(@as(u64, 10), plain.conf.client_max_body_size);
    try t.expectEqual(@as(u64, 20), two.conf.client_max_body_size);
    try t.expectEqual(@as(usize, 1), one.conf.add_headers.len);
    try t.expectEqual(@as(usize, 1), one.locations[0].conf.add_headers.len);
    try t.expectEqual(@as(usize, 0), two.conf.add_headers.len + plain.conf.add_headers.len);
    try t.expectEqualStrings(".two.example", plain.names[1].lead);
    var quic: usize = 0;
    for (cfg.listens) |*l| {
        if (l.opts.quic) {
            quic += 1;
            try t.expectEqual(@as(usize, 1), l.entries.len);
        }
        if (l.opts.quic or l.entries.len != 2) continue;
        // The server without names answers for every other name.
        try t.expect(l.defaultFor(l.addr) == two);
    }
    try t.expectEqual(@as(usize, 2), quic);
}

test "native servers may leave [http] to common settings" {
    const t = std.testing;
    const cfg = try testNative(t.allocator, "[[http.servers]]\nlisten='8080'\nserver_names=['a']\n[[http.servers]]\nlisten='8080'\nserver_names=['b']\n[http]\nmax_body_size=7\n");
    defer support.destroy(t.allocator, cfg);
    try t.expectEqual(@as(usize, 2), cfg.servers.len);
    try t.expectEqual(@as(u64, 7), cfg.servers[1].conf.client_max_body_size);
    // The first server is the default when all have names.
    try t.expect(cfg.listens[0].defaultFor(cfg.listens[0].addr) == cfg.servers[0]);
}

test "a plain native server serves HTTP/2 only if it asks for it" {
    const t = std.testing;
    const cfg = try testNative(t.allocator,
        \\[http]
        \\http2 = true
        \\http3 = true
        \\quic_retry = true
        \\[[http.servers]]
        \\listen = "8443"
        \\[http.servers.tls]
        \\certificate = "a.pem"
        \\key = "a.key"
        \\[[http.servers]]
        \\listen = "8080"
        \\[[http.servers]]
        \\listen = "8081"
        \\http2 = true
        \\
    );
    defer support.destroy(t.allocator, cfg);
    const secure, const inherited, const own = .{ cfg.servers[0], cfg.servers[1], cfg.servers[2] };
    try t.expect(secure.http2 and secure.quic_retry);
    try t.expect(!inherited.http2 and !inherited.quic_retry);
    try t.expect(own.http2 and !own.quic_retry);
}

test "native servers refuse what could not work" {
    const t = std.testing;
    const two = "[http]\nlisten='8080'\nserver_names=['a']\n[[http.servers]]\n";
    const tls = "[http.tls]\ncertificate='c'\nkey='k'\n";
    for ([_][]const u8{
        "[http]\nmax_body_size=1\n", // no address at all
        "[http]\nresponse='x'\n[[http.servers]]\nlisten='8080'\n",
        two ++ "server_names=['b']\n", // no address
        two ++ "listen=[]\n",
        two ++ "listen='8080'\nserver_names=['A']\n",
        two ++ "listen=['8080', '8080']\nserver_names=['b']\n",
        two ++ "listen='127.0.0.1:8080'\nserver_names=['b']\n", // overlaps the wildcard
        two ++ "listen='8080'\nserver_names=['b']\n[http.servers.tls]\ncertificate='c'\nkey='k'\n", // plain and TLS
        two ++ "listen='8081'\nserver_names=['https://b']\n",
        two ++ "listen='8081'\nserver_names=['b.*']\n",
        two ++ "listen='8081'\nserver_names=['b', 'B']\n",
        two ++ "listen='8081'\nserver_names='b'\n",
        two ++ "listen='8081'\nhttp3=true\n",
        two ++ "listen='8081'\nquic_retry=true\n",
        "[http]\nlisten='8080'\nquic_retry=true\n" ++ tls, // no HTTP/3 to protect
        two ++ "listen='8081'\nlisten='8082'\n",
        two ++ "listen='8081'\n[http.servers.tls]\nacme=true\n",
        two ++ "listen='8081'\n[http.servers.tls]\ncertificate='c'\n",
        two ++ "listen='8081'\n[http.servers.tls]\nkey='k'\n[http.servers.tls]\ncertificate='c'\n",
        "[http]\nlisten='8080'\n[[http.servers]]\nlisten='8080'\n", // both without names
        "[http]\nlisten='8080'\n[[http.servers.routes]]\npath='/'\n",
        "[http]\nlisten='8080'\n[http.servers.tls]\nkey='k'\n",
        "[http]\nlisten='8080'\nalt_svc=true\n",
        "[http]\nlisten='8080'\nalt_svc=true\n" ++ tls, // nothing to advertise
        "[http]\nlisten='8080'\nalt_svc='h3\\n'\n",
        "[http]\nlisten='8080'\nalt_svc=\"h3\\n\"\n" ++ tls,
        "[http]\nlisten='8080'\nalt_svc=1\n" ++ tls,
    }) |text| {
        if (testNative(t.allocator, text)) |cfg| {
            support.destroy(t.allocator, cfg);
            std.debug.print("accepted:\n{s}\n", .{text});
            return error.TestUnexpectedResult;
        } else |e| try t.expectEqual(error.ConfigFailed, e);
    }
}
