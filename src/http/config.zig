//! Runtime settings consumed by HTTP. Configuration adapters construct this
//! model; the server has no dependency on a configuration language or parser.
const std = @import("std");
const Regex = @import("../regex.zig").Regex;
const Expr = @import("expression").Expr;
const Addr = @import("addr.zig").Addr;
const Cidr = @import("addr.zig").Cidr;

pub const Mime = std.StringHashMapUnmanaged([]const u8);

pub const ErrorPage = struct { codes: []const u16, override: ?u16, use_page_status: bool, uri: Expr };
pub const AddHeader = struct { name: []const u8, value: Expr, always: bool };
pub const HeaderSet = struct { name: []const u8, value: Expr, if_not_empty: bool = false };
pub const AccessRule = struct { allow: bool, all: bool, cidr: Cidr = undefined };
pub const LogFormat = @import("logging").Format;
pub const AccessLog = @import("logging").AccessLog;
pub const Expires = union(enum) { epoch, max, offset: i64, modified: i64 };

const Link = @import("../server/upstream.zig").Link;

/// One server of an upstream: its settings, then the state each worker keeps for itself.
pub const Peer = struct {
    addr: Addr = .{},
    /// Path of a Unix socket, used instead of `addr`.
    path: ?[:0]const u8 = null,
    weight: u32 = 1,
    /// Failed attempts within `fail_timeout_ms` that take the server out for that long; 0 never does.
    max_fails: u32 = 1,
    fail_timeout_ms: u32 = 10_000,
    /// Requests in progress per worker; 0 is unlimited.
    max_conns: u32 = 0,
    backup: bool = false,
    down: bool = false,

    current_weight: i64 = 0,
    effective_weight: u32 = 1,
    fails: u32 = 0,
    failed_ms: i64 = 0,
    checked_ms: i64 = 0,
    active: u32 = 0,
};

pub const Upstream = struct {
    name: []const u8,
    peers: []Peer,
    /// Idle connections each worker keeps open; 0 closes every connection after its request.
    keepalive: u32 = 32,
    keepalive_requests: u32 = 1000,
    keepalive_timeout_ms: u32 = 60_000,
    /// Age after which a connection is not used again.
    keepalive_time_ms: u32 = 3_600_000,

    // Kept by each worker for itself.
    idle: ?*Link = null,
    idle_count: u32 = 0,
    /// The worker sweeps this upstream's idle connections.
    pooled: bool = false,
};

/// How connections to an `https://` upstream are set up; shared by the routes with equal settings.
pub const UpstreamTls = struct {
    verify: bool = true,
    /// Send the server name (SNI).
    server_name: bool = true,
    /// Trusted certificates; null is the system's.
    ca_file: ?[]const u8 = null,
    /// Made by each worker.
    ctx: ?*@import("../server/tls.zig").SSL_CTX = null,
};

pub const unix_path_max = @import("../server/net.zig").unix_path_max;

/// The set of `cfg` that equals `settings`, added if it is new.
pub fn shareUpstreamTls(cfg: *Config, a: std.mem.Allocator, settings: UpstreamTls) error{OutOfMemory}!*UpstreamTls {
    for (cfg.upstream_tls) |t| {
        const same_ca = if (t.ca_file) |x| if (settings.ca_file) |y| std.mem.eql(u8, x, y) else false else settings.ca_file == null;
        if (same_ca and t.verify == settings.verify and t.server_name == settings.server_name) return t;
    }
    const all = try a.alloc(*UpstreamTls, cfg.upstream_tls.len + 1);
    @memcpy(all[0..cfg.upstream_tls.len], cfg.upstream_tls);
    const added = try a.create(UpstreamTls);
    added.* = settings;
    all[cfg.upstream_tls.len] = added;
    cfg.upstream_tls = all;
    return added;
}

/// Which failures of an attempt move the request to another server (`proxy_next_upstream`).
pub const NextUpstream = struct { @"error": bool = true, timeout: bool = true, non_idempotent: bool = false };

pub const Proxy = struct {
    upstream: *Upstream,
    /// URI part of proxy_pass (`http://b/api/` -> "/api/"), null if none was given.
    uri: ?Expr,
    /// $proxy_host: "host:port" (port omitted when 80) or upstream name.
    host: []const u8,
    port: u16,
    /// `proxy_pass http://$var...`: host[:port] evaluated per request; it must name an
    /// `upstream` block or be a literal IP[:port] (zhttpd has no runtime DNS resolver).
    dyn_host: ?Expr = null,
    /// Set for `https://`.
    tls: ?*UpstreamTls = null,
};

pub const CondKind = enum { truthy, eq, ne, re, file_f, file_d, file_e, file_x };
pub const Cond = struct {
    kind: CondKind,
    neg: bool = false,
    a: Expr,
    b: Expr = .{ .parts = &.{}, .raw = "" },
    re: ?*Regex = null,
};

pub const RewriteFlag = enum { none, last, brk, redirect, permanent };

pub const Stmt = union(enum) {
    ret: struct { code: u16, text: ?Expr },
    rewrite: struct { re: *Regex, repl: Expr, flag: RewriteFlag },
    set: struct { name: []const u8, value: Expr },
    brk,
    if_: struct { cond: Cond, body: []Stmt, conf: ?*LocConf },
};

pub const IfModifiedSince = enum { off, exact, before };
pub const ServerTokens = enum { on, off, build };

/// `auth_basic` and `auth_basic_user_file`; both must be set to protect anything.
pub const BasicAuth = struct {
    /// Null when unset or `off`.
    realm: ?Expr = null,
    user_file: ?Expr = null,
};

pub const LimitExcept = struct {
    methods: []const []const u8,
    access: []AccessRule,
    /// What the block changes of the location's `auth_basic`.
    auth: BasicAuth = .{},
    auth_set: bool = false,
};

pub const Satisfy = enum { all, any };

/// `limit_req_zone`: one limiter shared by every worker and location that names it.
pub const LimitZone = struct {
    name: []const u8,
    /// A request whose key is empty is not limited.
    key: Expr,
    slots: usize,
    /// Microseconds one request takes from the rate.
    interval_us: u64,
    /// Mapped before the workers start; without it every request is refused.
    limiter: @import("limiter.zig").Limiter = .{},
};

pub const LimitReq = struct { zone: *LimitZone, burst: u32 };

pub const Cors = struct { origins: []const []const u8 = &.{}, methods: []const []const u8 = &.{ "GET", "HEAD", "POST", "PUT", "DELETE", "PATCH", "OPTIONS" }, headers: []const []const u8 = &.{ "Content-Type", "Authorization" }, credentials: bool = false, max_age: u32 = 600 };

pub const LocConf = struct {
    application: ?@import("application.zig").Application = null,
    methods: []const []const u8 = &.{},
    cors: Cors = .{},
    jwt: ?@import("auth.zig").Policy = null,
    rate_limit: u32 = 0, // requests per second per peer IP per worker
    rate_burst: u32 = 1,
    gzip: bool = false,
    /// Null is the native set of text types; `*` in the list is any type.
    gzip_types: ?[]const []const u8 = null,
    gzip_min_length: u64 = 256,
    limit_reqs: []LimitReq = &.{},
    limit_req_status: u16 = 503,
    limit_req_dry_run: bool = false,
    basic_auth: BasicAuth = .{},
    satisfy: Satisfy = .all,
    json_errors: bool = false,
    health: bool = false,
    idempotency: bool = false,
    root: Expr,
    alias: ?Expr = null,
    // Apache's Alias maps only whole path segments: `Alias /data` covers /data/x
    // but not /data-backup, which keeps the location's other rules and its root.
    alias_segments: bool = false,
    index: []Expr,
    try_files: ?[]Expr = null,
    error_pages: []ErrorPage = &.{},
    add_headers: []AddHeader = &.{},
    access: []AccessRule = &.{},
    access_logs: ?[]AccessLog, // null = off
    error_log: ?ErrorLog = null,
    client_max_body_size: u64 = 1024 * 1024,
    proxy: ?Proxy = null,
    gateway: enum { http, fastcgi, wsgi } = .http,
    fastcgi_params: []HeaderSet = &.{},
    fastcgi_index: []const u8 = "",
    websocket: ?@import("websocket").Callbacks = null,
    proxy_set_headers: []HeaderSet = &.{},
    proxy_hide_headers: []const []const u8 = &.{},
    proxy_http_11: bool = true, // nginx >= 1.29 default
    proxy_pass_request_headers: bool = true,
    proxy_intercept_errors: bool = false,
    proxy_connect_timeout_ms: u32 = 60_000,
    proxy_next_upstream: NextUpstream = .{},
    proxy_tls: UpstreamTls = .{},
    /// Name that the upstream's certificate must have; null is the host of `proxy_pass`.
    proxy_tls_name: ?Expr = null,
    /// Ask the FastCGI server to keep the connection. It may bind one of its processes to it.
    fastcgi_keep_conn: bool = false,
    proxy_read_timeout_ms: u32 = 60_000,
    proxy_send_timeout_ms: u32 = 60_000,
    unsupported_handler: ?[]const u8 = null, // fastcgi_pass etc: answer 502
    default_type: []const u8 = "text/plain",
    types: *const Mime,
    charset: ?[]const u8 = null,
    internal: bool = false,
    absolute_redirect: bool = true,
    server_name_in_redirect: bool = false,
    port_in_redirect: bool = true,
    keepalive_timeout_ms: u32 = 75_000,
    keepalive_requests: u32 = 1000,
    client_body_timeout_ms: u32 = 60_000,
    send_timeout_ms: u32 = 60_000,
    sendfile: bool = false,
    sendfile_max_chunk: u64 = 2 * 1024 * 1024,
    tcp_nodelay: bool = true,
    server_tokens: ServerTokens = .on,
    autoindex: bool = false,
    expires: ?Expires = null,
    etag: bool = true,
    if_modified_since: IfModifiedSince = .exact,
    log_not_found: bool = true,
    open_file_cache: OpenFileCache = .{},
    chunked_transfer_encoding: bool = true,
    limit_except: ?LimitExcept = null,
};

/// open_file_cache* settings; max == 0 means off.
pub const OpenFileCache = struct {
    max: u32 = 0,
    inactive_ms: u32 = 60_000,
    valid_ms: u32 = 60_000,
    min_uses: u32 = 1,
    errors: bool = false,
};

pub const LocKind = enum { exact, prefix, prefix_noregex, regex, regex_icase, named };

pub const Location = struct {
    kind: LocKind,
    name: []const u8, // pattern / prefix / @name
    re: ?*Regex = null,
    conf: *LocConf,
    stmts: []Stmt = &.{},
    children: []*Location = &.{},
    file: []const u8,
    line: u32,
};

pub const ServerName = union(enum) {
    exact: []const u8, // lowercase; "" and "_" kept verbatim
    lead: []const u8, // "*.example.com" -> ".example.com"
    lead_dot: []const u8, // ".example.com" -> "example.com" (matches it and all subdomains)
    trail: []const u8, // "www.example.*" -> "www.example."
    re: *Regex,
};

pub const SessionCache = enum { none, off, builtin };

pub const Tls = struct {
    acme_certificates: []const usize = &.{},
    certificate: ?[]const u8 = null,
    certificate_key: ?[]const u8 = null,
    password_file: ?[]const u8 = null,
    protocols: []const []const u8 = &.{ "TLSv1.2", "TLSv1.3" },
    ciphers: ?[]const u8 = null,
    conf_commands: []const [2][]const u8 = &.{},
    prefer_server_ciphers: bool = false,
    session_cache: SessionCache = .none,
    session_cache_size: u32 = 0,
    session_timeout_s: u32 = 300,
    session_tickets: bool = true,
    ecdh_curve: ?[]const u8 = null,
    reject_handshake: bool = false,
};

pub const Server = struct {
    index: usize,
    names: []ServerName,
    primary_name: []const u8,
    conf: *LocConf,
    stmts: []Stmt = &.{},
    locations: []*Location = &.{},
    named: []*Location = &.{},
    tls: Tls = .{},
    http2: bool = false,
    http3: bool = true,
    /// Prove a new HTTP/3 client's address with a Retry before any state is kept.
    quic_retry: bool = false,
    client_header_timeout_ms: u32 = 60_000,
    merge_slashes: bool = true,
    file: []const u8,
    line: u32,
};

pub const ListenOpts = struct { default_server: bool = false, ssl: bool = false, http2: bool = false, quic: bool = false, reuseport: bool = false, backlog: i32 = 511, ipv6only: bool = true };

/// One socket the workers listen on.
pub const Listen = struct {
    addr: Addr,
    opts: ListenOpts,
    /// Servers reachable through this socket with the address they asked for
    /// (a wildcard socket also serves servers listening on a concrete IP of the same port).
    entries: []Entry,
    pub const Entry = struct {
        addr: Addr,
        server: *Server,
        default: bool,
        /// The entry's address has no `ssl` although the socket has, because a
        /// wildcard socket took over a concrete `listen ... ssl` of its port.
        plain: bool = false,
    };

    /// Like nginx, a local address with a `listen` of its own is served only by
    /// its servers; the wildcard's servers get the remaining addresses.
    pub fn ownsAddress(l: *const Listen, local: Addr) bool {
        if (!l.addr.isWildcard()) return true;
        for (l.entries) |e| if (!e.addr.isWildcard() and e.addr.sameHost(local)) return true;
        return false;
    }

    /// Whether the servers of this socket differ by local address, so a
    /// connection has to know its own before one can be picked.
    pub fn selectsByAddress(l: *const Listen) bool {
        if (!l.addr.isWildcard()) return false;
        for (l.entries) |e| if (!e.addr.isWildcard()) return true;
        return false;
    }

    /// `owned` is `ownsAddress(local)`, computed once per lookup.
    pub fn applies(e: Entry, local: Addr, owned: bool) bool {
        return if (e.addr.isWildcard()) !owned else e.addr.sameHost(local);
    }

    /// Connections take the `ssl` of their local address, not the socket's.
    pub fn sslFor(l: *const Listen, local: Addr) bool {
        if (!l.opts.ssl) return false;
        const owned = l.ownsAddress(local);
        for (l.entries) |e| if (applies(e, local, owned)) return !e.plain;
        return true;
    }

    pub fn defaultFor(l: *const Listen, local: Addr) *Server {
        const owned = l.ownsAddress(local);
        var first: ?*Server = null;
        for (l.entries) |e| {
            if (!applies(e, local, owned)) continue;
            if (e.default) return e.server;
            if (first == null) first = e.server;
        }
        return first orelse l.entries[0].server;
    }
};

pub const MapRegex = struct { re: *Regex, value: Expr };

pub const Map = struct {
    source: Expr,
    target: []const u8, // variable name without '$'
    default: Expr,
    hostnames: bool = false,
    exact: std.StringHashMapUnmanaged(Expr) = .empty,
    regexes: []const MapRegex = &.{},
};

pub const ErrorLog = @import("logging").ErrorLog; // 0 emerg .. 7 debug

pub const Config = struct {
    arena: std.heap.ArenaAllocator,
    /// Optional arena backing source strings; no parser/AST types enter HTTP.
    source_arena: ?std.heap.ArenaAllocator = null,
    source_files: []const []const u8 = &.{},
    retained_arenas: []std.heap.ArenaAllocator = &.{},
    prefix: []const u8,
    conf_file: []const u8,
    worker_processes: u32 = 1,
    worker_connections: u32 = 512,
    worker_rlimit_nofile: ?u64 = null,
    multi_accept: bool = false,
    event_method: ?[]const u8 = null,
    pid_path: ?[]const u8 = null,
    error_log: ErrorLog = .{ .path = "logs/error.log" },
    has_http: bool = false,
    logging_enabled: bool = true,
    auto_reload: bool = true,
    load_balancer: @import("load_balancer").Settings = .{},
    acme: []const @import("acme").Settings = &.{},
    servers: []*Server = &.{},
    listens: []Listen = &.{},
    upstreams: []*Upstream = &.{},
    upstream_tls: []*UpstreamTls = &.{},
    maps: []Map = &.{},
    log_formats: []*LogFormat = &.{},
    limit_zones: []*LimitZone = &.{},
    /// Account the workers switch to; null keeps the master's.
    user: ?@import("../os.zig").Identity = null,
    /// largest open_file_cache max= anywhere in the config (per-worker cache size)
    open_file_cache_max: u32 = 0,
    ignored_count: usize = 0,
    unknown_count: usize = 0,

    pub fn deinit(c: *Config) void {
        for (c.limit_zones) |zone| zone.limiter.deinit();
        for (c.retained_arenas) |*a| a.deinit();
        if (c.source_arena) |*a| a.deinit();
        c.arena.deinit();
    }

    /// Every log file the workers write to, without duplicates or the standard streams.
    pub fn logPaths(c: *const Config, a: std.mem.Allocator) ![]const []const u8 {
        var paths: std.StringArrayHashMapUnmanaged(void) = .empty;
        defer paths.deinit(a);
        try putLog(&paths, a, c.error_log.path);
        for (c.servers) |srv| {
            try collectLogs(&paths, a, srv.conf);
            try collectStmtLogs(&paths, a, srv.stmts);
            for ([_][]*Location{ srv.locations, srv.named }) |locs| try collectLocationLogs(&paths, a, locs);
        }
        return a.dupe([]const u8, paths.keys());
    }

    const LogSet = std.StringArrayHashMapUnmanaged(void);

    fn putLog(set: *LogSet, a: std.mem.Allocator, path: []const u8) !void {
        for ([_][]const u8{ "stderr", "/dev/stderr", "/dev/stdout" }) |stream| if (std.mem.eql(u8, path, stream)) return;
        try set.put(a, path, {});
    }

    fn collectLogs(set: *LogSet, a: std.mem.Allocator, lc: *const LocConf) !void {
        if (lc.access_logs) |logs| for (logs) |log| try putLog(set, a, log.path);
        if (lc.error_log) |log| try putLog(set, a, log.path);
    }

    fn collectStmtLogs(set: *LogSet, a: std.mem.Allocator, stmts: []const Stmt) error{OutOfMemory}!void {
        for (stmts) |st| if (st == .if_) {
            if (st.if_.conf) |lc| try collectLogs(set, a, lc);
            try collectStmtLogs(set, a, st.if_.body);
        };
    }

    fn collectLocationLogs(set: *LogSet, a: std.mem.Allocator, locs: []const *Location) error{OutOfMemory}!void {
        for (locs) |loc| {
            try collectLogs(set, a, loc.conf);
            try collectStmtLogs(set, a, loc.stmts);
            try collectLocationLogs(set, a, loc.children);
        }
    }

    pub fn findMap(c: *const Config, name: []const u8) ?*const Map {
        for (c.maps) |*m| if (std.mem.eql(u8, m.target, name)) return m;
        return null;
    }
};
