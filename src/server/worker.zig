//! A worker process: one event loop, a pool of connections, timers, logs.
const std = @import("std");
const filecache = @import("filecache.zig");
const c = std.c;
const config = @import("../http/config.zig");
const loop_mod = @import("loop.zig");
const net = @import("net.zig");
const tls = @import("tls.zig");
const multiplex = @import("multiplex.zig");
const vars = @import("vars.zig");
const conn_mod = @import("conn.zig");
const Conn = conn_mod.Conn;
const RequestData = conn_mod.RequestData;
const request_pool_limit = 32;
const conn_pool_limit = 512;
const Tag = conn_mod.Tag;
const proxy = @import("proxy.zig");
const upstream = @import("upstream.zig");
const response = @import("../http/response.zig");

pub const Listener = struct {
    tag: Tag align(8) = .{ .kind = .listener },
    fd: c_int,
    listen: *const config.Listen,
    sni: ?*tls.SniTable = null,
    quic: ?*anyopaque = null,
    /// Place among the QUIC endpoints of all workers; null when alone.
    seat: ?multiplex.Seat = null,
    inbox_tag: Tag align(8) = .{ .kind = .inbox },
    /// The event loop watches `fd`.
    watched: bool = false,
    pending: bool = false,
    worker: ?*Worker = null,
    /// Accepted sockets already carry the configured TCP_NODELAY.
    nodelay_inherited: bool = false,
};

const logging = @import("logging");
pub const LogLevel = logging.Level;

/// Signals set these; the loop checks them after every wakeup.
pub var sig_terminate: bool = false;
pub var sig_quit: bool = false;
pub var sig_reopen: bool = false;

pub const LogFile = struct { path: []const u8, fd: c_int };

pub const Worker = struct {
    gpa: std.mem.Allocator,
    cfg: *config.Config,
    loop: loop_mod.Loop,
    listeners: []Listener,
    logs: std.ArrayList(LogFile) = .empty,
    error_fd: c_int,
    error_level: u8,
    active: ?*Conn = null,
    nconns: u32 = 0,
    max_conns: u32,
    balancer: @import("load_balancer").Runtime = .{},
    pool: ?*Conn = null,
    pool_count: usize = 0,
    request_pool: ?*RequestData = null,
    request_pool_count: usize = 0,
    graveyard: ?*Conn = null,
    posted_head: ?*Conn = null,
    posted_tail: ?*Conn = null,
    now_ms: i64 = 0,
    wall_sec: i64 = 0,
    wall_usec: i64 = 0,
    gmtoff: i64 = 0,
    date_sec: i64 = -1,
    date_buf: [29]u8 = undefined,
    modified_sec: ?i64 = null,
    modified_buf: [29]u8 = undefined,
    etag_sec: ?i64 = null,
    etag_size: u64 = 0,
    etag_len: usize = 0,
    etag_buf: [48]u8 = undefined,
    next_id: u64 = 1,
    stopping: bool = false,
    page_buf: [response.page_buffer_size]u8 = undefined,
    log_buf: [65536]u8 = undefined,
    /// Scratch for one access-log variable at a time. The request arena may
    /// be nearly full by now, and a client must not be able to blank a field.
    log_var_buf: [32 * 1024]u8 = undefined,
    accept_paused_until: i64 = 0,
    /// connection being processed, for the `client: ..., request: ...` suffix of error logs
    current: ?*Conn = null,
    files: filecache.Cache = .{},
    rates: @import("policy.zig").Rates = .{},
    upstreams: upstream.Pool = .{},
    replays: @import("application.zig").ReplayCache = .{},
    // One spare large-response buffer per worker, never one per idle connection.
    file_buffer_cache: ?[]u8 = null,
    tokens_on: []const u8 = "zhttpd/" ++ vars.version,

    /// Initializes `w` in place: the struct holds large buffers that must not
    /// be copied through the stack.
    pub fn init(w: *Worker, gpa: std.mem.Allocator, cfg: *config.Config, listeners: []Listener, error_fd: c_int, worker_index: u32) !void {
        _ = worker_index;
        w.* = .{
            .gpa = gpa,
            .cfg = cfg,
            .loop = try loop_mod.Loop.init(),
            .listeners = listeners,
            .error_fd = error_fd,
            .error_level = cfg.error_log.level,
            .max_conns = cfg.worker_connections,
        };
        errdefer w.loop.deinit();
        w.files = try filecache.Cache.init(gpa, cfg.open_file_cache_max);
        errdefer w.files.deinit(gpa);
        for (cfg.upstream_tls) |t| {
            var diag: @import("../http/diag.zig").Diag = .{ .gpa = gpa };
            defer diag.deinit();
            t.ctx = try tls.makeUpstreamContext(gpa, t, &diag);
        }
        // The master maps the zones before it forks; an embedded worker has its own.
        for (cfg.limit_zones) |zone| if (zone.limiter.slots.len == 0) {
            zone.limiter = try .init(zone.slots, true);
        };
        w.balancer = try @import("load_balancer").Runtime.init(gpa, cfg.load_balancer, cfg.worker_processes);
        w.updateTime();
        w.gmtoff = localOffset(w.wall_sec);
    }

    /// Release an embedded worker after run() returns.
    pub fn deinit(w: *Worker) void {
        w.balancer.deinit();
        w.replays.deinit();
        w.rates.deinit();
        while (w.active) |cn| cn.close();
        w.bury();
        w.upstreams.deinit(w);
        for (w.cfg.upstream_tls) |t| if (tls.enabled) if (t.ctx) |ctx| {
            tls.freeContext(ctx);
            t.ctx = null;
        };
        while (w.pool) |cn| {
            w.pool = cn.next;
            w.gpa.destroy(cn);
        }
        while (w.request_pool) |data| {
            w.request_pool = data.next;
            std.heap.page_allocator.destroy(data);
        }
        for (w.logs.items) |l| if (l.fd > 2) net.close(l.fd);
        w.logs.deinit(w.gpa);
        w.files.deinit(w.gpa);
        w.loop.deinit();
    }

    pub fn tokens(w: *Worker, t: config.ServerTokens) []const u8 {
        return switch (t) {
            .on, .build => w.tokens_on,
            .off => "zhttpd",
        };
    }

    pub fn date(w: *Worker) []const u8 {
        if (w.date_sec != w.wall_sec) {
            _ = response.httpDate(&w.date_buf, w.wall_sec);
            w.date_sec = w.wall_sec;
        }
        return &w.date_buf;
    }

    pub fn acquireFileBuffer(w: *Worker, size: usize) ![]u8 {
        if (w.file_buffer_cache) |buf| if (buf.len >= size) {
            w.file_buffer_cache = null;
            return buf;
        };
        return w.gpa.alloc(u8, size);
    }

    pub fn releaseFileBuffer(w: *Worker, buf: []u8) void {
        if (w.file_buffer_cache) |cached| {
            if (cached.len >= buf.len) {
                w.gpa.free(buf);
                return;
            }
            w.gpa.free(cached);
        }
        w.file_buffer_cache = buf;
    }

    pub fn clearFileBufferCache(w: *Worker) void {
        if (w.file_buffer_cache) |buf| w.gpa.free(buf);
        w.file_buffer_cache = null;
    }

    fn updateTime(w: *Worker) void {
        w.now_ms = loop_mod.nowMs();
        const t = loop_mod.wallNow();
        w.wall_sec = t.sec;
        w.wall_usec = t.usec;
    }

    /// Cache formatting only, keyed by the actual file metadata. File contents
    /// and metadata still follow open_file_cache's usual validation rules.
    pub fn lastModified(w: *Worker, sec: i64) []const u8 {
        if (w.modified_sec == null or w.modified_sec.? != sec) {
            _ = response.httpDate(&w.modified_buf, sec);
            w.modified_sec = sec;
        }
        return &w.modified_buf;
    }

    /// ETags depend only on the same metadata used by the uncached formatter.
    /// Cache the formatting, not the file contents or their validation.
    pub fn fileEtag(w: *Worker, sec: i64, size: u64) []const u8 {
        if (w.etag_sec == null or w.etag_sec.? != sec or w.etag_size != size) {
            const tag = std.fmt.bufPrint(&w.etag_buf, "\"{x}-{x}\"", .{ sec, size }) catch unreachable;
            w.etag_len = tag.len;
            w.etag_sec = sec;
            w.etag_size = size;
        }
        return w.etag_buf[0..w.etag_len];
    }

    pub fn run(w: *Worker) void {
        defer w.balancer.deinit();
        for (w.listeners) |*l| {
            if (l.listen.opts.quic and !multiplex.startH3(l, w)) {
                w.errlog(.emerg, "cannot initialize HTTP/3 listener", .{});
                return;
            }
            // One setsockopt() here instead of one per accepted connection.
            if (!l.listen.opts.quic) l.nodelay_inherited = net.inheritNoDelay(l.fd, l.listen.entries[0].server.conf.tcp_nodelay);
            w.loop.addListen(l.fd, @intFromPtr(&l.tag)) catch {
                w.errlog(.emerg, "cannot watch listen socket", .{});
                return;
            };
            l.watched = true;
            if (l.quic != null) if (l.seat) |seat| w.loop.addListen(seat.inbox(), @intFromPtr(&l.inbox_tag)) catch {
                w.errlog(.emerg, "cannot watch HTTP/3 inbox", .{});
                return;
            };
        }
        var events: [512]loop_mod.Event = undefined;
        var last_sweep: i64 = w.now_ms;
        while (true) {
            if (sig_terminate) break;
            if (sig_reopen) {
                sig_reopen = false;
                w.reopenLogs();
            }
            if (sig_quit) {
                sig_quit = false;
                if (w.stopping) w.assignQuicSockets() else w.beginStop();
            }
            if (w.stopping and w.nconns == 0) {
                const busy = for (w.listeners) |*l| {
                    if (multiplex.busyH3(l)) break true;
                } else false;
                if (!busy) break;
            }
            var modern = false;
            var pending = w.posted_head != null;
            // QUIC listeners wait for their exact transport timers instead.
            for (w.listeners) |l| pending = pending or l.pending;
            var cn_it = w.active;
            while (cn_it) |cn| : (cn_it = cn.next) modern = modern or cn.multiplex != null;
            var wait_ms: i32 = if (pending) 0 else if (modern) 5 else 1000;
            if (!pending) for (w.listeners) |*l| {
                if (l.quic != null) wait_ms = @min(wait_ms, multiplex.waitH3(l));
            };
            const evs = w.loop.wait(&events, wait_ms);
            w.updateTime();
            w.balancer.update(w.nconns);
            for (evs) |ev| w.dispatch(ev);
            for (w.listeners) |*l| multiplex.serviceH3(l);
            cn_it = w.active;
            while (cn_it) |cn| {
                cn_it = cn.next;
                if (cn.state == .multiplexed and !cn.posted) multiplex.driveH2(cn);
            }
            w.runPosted();
            // Transmit stream output produced by posted continuations.
            for (w.listeners) |*l| multiplex.serviceH3(l);
            w.bury();
            if (w.now_ms - last_sweep >= 500) {
                last_sweep = w.now_ms;
                w.sweepTimeouts();
                w.bury();
                tls.trimBufferPool();
            }
        }
        for (w.listeners) |*l| {
            multiplex.freeH3(l);
            if (w.stopping) closeListener(l);
        }
        // close everything
        while (w.active) |cn| cn.close();
        w.upstreams.deinit(w);
        w.bury();
        w.clearFileBufferCache();
        tls.clearWriteBufferCache();
    }

    fn beginStop(w: *Worker) void {
        w.stopping = true;
        for (w.listeners) |*l| {
            // The HTTP/3 connections of a listener share its socket: it stays
            // open until they are done.
            if (l.quic != null) {
                multiplex.stopH3(l);
                continue;
            }
            w.loop.remove(l.fd);
            closeListener(l);
        }
        w.assignQuicSockets();
        w.upstreams.closeIdle(w);
        // idle keep-alive connections close now
        var it = w.active;
        while (it) |cn| {
            it = cn.next;
            if (cn.state == .multiplexed) multiplex.stopH2(cn);
            if (cn.state == .read_head and cn.rlen == 0 and cn.requests > 0) cn.close();
        }
        w.bury();
    }

    fn closeListener(l: *Listener) void {
        if (l.fd >= 0) net.close(l.fd);
        l.fd = -1;
    }

    /// A stopping worker leaves a QUIC socket to the newer worker that reads
    /// it, or reads it itself when there is none (any more).
    fn assignQuicSockets(w: *Worker) void {
        for (w.listeners) |*l| {
            if (l.quic == null) continue;
            const read = if (l.seat) |seat| !seat.isHanded() else true;
            if (read == l.watched) continue;
            if (read) w.loop.addListen(l.fd, @intFromPtr(&l.tag)) catch continue else w.loop.remove(l.fd);
            l.watched = read;
        }
    }

    pub fn post(w: *Worker, cn: *Conn) void {
        if (cn.posted or cn.state == .closed) return;
        cn.posted = true;
        cn.posted_prev = w.posted_tail;
        cn.posted_next = null;
        if (w.posted_tail) |tail| tail.posted_next = cn else w.posted_head = cn;
        w.posted_tail = cn;
    }

    pub fn unpost(w: *Worker, cn: *Conn) void {
        if (!cn.posted) return;
        if (cn.posted_prev) |prev| prev.posted_next = cn.posted_next else w.posted_head = cn.posted_next;
        if (cn.posted_next) |next| next.posted_prev = cn.posted_prev else w.posted_tail = cn.posted_prev;
        cn.posted = false;
        cn.posted_prev = null;
        cn.posted_next = null;
    }

    fn runPosted(w: *Worker) void {
        const last = w.posted_tail orelse return;
        while (w.posted_head) |cn| {
            w.unpost(cn);
            w.current = cn;
            cn.drive();
            w.current = null;
            // Newly posted continuations wait for the next event-loop turn.
            if (cn == last) break;
        }
    }

    fn dispatch(w: *Worker, ev: loop_mod.Event) void {
        const tag: *align(8) Tag = @ptrFromInt(ev.udata);
        switch (tag.kind) {
            .listener => {
                const l: *Listener = @alignCast(@fieldParentPtr("tag", tag));
                if (l.quic != null) multiplex.driveH3(l) else w.acceptAll(l);
            },
            .inbox => {
                const l: *Listener = @alignCast(@fieldParentPtr("inbox_tag", tag));
                multiplex.driveInbox(l);
            },
            .client => {
                const cn: *Conn = @alignCast(@fieldParentPtr("tag", tag));
                if (cn.state == .closed) return;
                if (cn.stream_protocol != 0 and ev.eof) {
                    cn.close();
                    return;
                }
                // A new socket reports itself writable once, often before its
                // request arrives. Only a TLS read can be waiting to write
                // (KeyUpdate) while a head is being read.
                if (cn.state == .read_head and cn.ssl == null and !ev.readable and !ev.eof) return;
                if (ev.readable or ev.eof) cn.tls_read.ready = true;
                if (ev.eof) cn.tls_read.eof = true;
                w.current = cn;
                defer w.current = null;
                cn.drive();
            },
            .upstream => {
                const link: *upstream.Link = @alignCast(@fieldParentPtr("tag", tag));
                const cn = link.owner orelse return upstream.onIdleEvent(w, link);
                if (cn.state != .proxy) return;
                w.current = cn;
                defer w.current = null;
                proxy.onUpstreamEvent(cn, ev.writable or ev.eof);
            },
        }
    }

    fn acceptAll(w: *Worker, l: *Listener) void {
        if (w.stopping or w.now_ms < w.accept_paused_until) return;
        var budget: u32 = if (w.cfg.multi_accept) 1024 else 64;
        while (budget > 0) : (budget -= 1) {
            switch (net.accept(l.fd)) {
                .ok => |acc| {
                    if (w.nconns >= w.max_conns) {
                        w.errlog(.alert, "{d} worker_connections are not enough", .{w.max_conns});
                        net.close(acc.fd);
                        continue;
                    }
                    const cn = w.acquire() orelse {
                        net.close(acc.fd);
                        return;
                    };
                    cn.init(w, acc.fd, acc.peer, l.listen);
                    cn.id = w.next_id;
                    w.next_id += 1;
                    if (!l.nodelay_inherited and l.listen.entries[0].server.conf.tcp_nodelay) net.setNoDelay(acc.fd);
                    if (tls.enabled) if (l.sni) |sni| if (l.listen.sslFor(cn.local)) {
                        cn.ssl = tls.newConn(sni, acc.fd) orelse {
                            cn.state = .read_head;
                            cn.close();
                            continue;
                        };
                        cn.state = .handshake;
                    };
                    w.loop.add(acc.fd, @intFromPtr(&cn.tag)) catch {
                        cn.close();
                        continue;
                    };
                    // The request is read from its readiness event, like a TLS
                    // handshake: a read here mostly finds the socket still empty
                    // (the client writes after connect() returns), and data that
                    // did arrive is reported by the next wait at no extra cost.
                },
                .again => return,
                .err => |e| {
                    w.errlog(.alert, "accept() failed ({d}: {s})", .{ e, @import("../os.zig").strerror(e) });
                    if (e == @backingInt(c.E.MFILE) or e == @backingInt(c.E.NFILE)) w.accept_paused_until = w.now_ms + 500;
                    return;
                },
            }
        }
    }

    pub fn acquireRequestData(w: *Worker) ?*RequestData {
        if (w.request_pool) |data| {
            w.request_pool = data.next;
            w.request_pool_count -= 1;
            return data;
        }
        return std.heap.page_allocator.create(RequestData) catch null;
    }

    pub fn releaseRequestData(w: *Worker, data: *RequestData) void {
        if (w.request_pool_count >= request_pool_limit) {
            std.heap.page_allocator.destroy(data);
            return;
        }
        data.next = w.request_pool;
        w.request_pool = data;
        w.request_pool_count += 1;
    }

    pub fn acquire(w: *Worker) ?*Conn {
        const cn = if (w.pool) |p| blk: {
            w.pool = p.next;
            w.pool_count -= 1;
            break :blk p;
        } else blk: {
            const p = w.gpa.create(Conn) catch return null;
            p.* = .{};
            break :blk p;
        };
        cn.prev = null;
        cn.next = w.active;
        if (w.active) |a| a.prev = cn;
        w.active = cn;
        w.nconns += 1;
        w.balancer.update(w.nconns);
        return cn;
    }

    /// Unlink a closed connection; it is recycled after the current event batch.
    pub fn release(w: *Worker, cn: *Conn) void {
        if (cn.prev) |p| p.next = cn.next else w.active = cn.next;
        if (cn.next) |n| n.prev = cn.prev;
        w.nconns -= 1;
        w.balancer.update(w.nconns);
        cn.prev = null;
        // Closing a codec also closes its request Conns. Preserve the active
        // traversal's next pointers until the entire event batch is finished.
        cn.grave_next = w.graveyard;
        w.graveyard = cn;
    }

    fn bury(w: *Worker) void {
        w.upstreams.bury(w.gpa);
        while (w.graveyard) |cn| {
            w.graveyard = cn.grave_next;
            cn.grave_next = null;
            if (w.pool_count >= conn_pool_limit) {
                w.gpa.destroy(cn);
            } else {
                cn.next = w.pool;
                w.pool = cn;
                w.pool_count += 1;
            }
        }
    }

    fn sweepTimeouts(w: *Worker) void {
        w.upstreams.sweep(w);
        var it = w.active;
        while (it) |cn| {
            it = cn.next;
            if (cn.deadline != 0 and cn.deadline <= w.now_ms) cn.onTimeout();
        }
    }

    // ------------------------------------------------------------------ logs

    /// Opens every configured log file at once, while the process may still create them.
    pub fn openLogs(w: *Worker) void {
        const paths = w.cfg.logPaths(w.gpa) catch return;
        defer w.gpa.free(paths);
        for (paths) |path| _ = w.logFd(path);
    }

    /// Access log files are opened on first use (O_APPEND, shared safely by workers).
    fn logFd(w: *Worker, path: []const u8) c_int {
        for (w.logs.items) |l| if (std.mem.eql(u8, l.path, path)) return l.fd;
        var fd: c_int = -1;
        if (std.mem.eql(u8, path, "/dev/stdout")) fd = 1 else if ((std.mem.eql(u8, path, "/dev/stderr") or std.mem.eql(u8, path, "stderr"))) fd = 2 else {
            const z = w.gpa.dupeSentinel(u8, path, 0) catch return -1;
            defer w.gpa.free(z);
            fd = c.open(z, .{ .ACCMODE = .WRONLY, .APPEND = true, .CREAT = true, .CLOEXEC = true }, @as(c.mode_t, 0o644));
            if (fd < 0) {
                const message = "zhttpd: cannot open log file\n";
                _ = c.write(2, message.ptr, message.len);
            }
        }
        w.logs.append(w.gpa, .{ .path = path, .fd = fd }) catch {};
        return fd;
    }

    pub fn accessLog(w: *Worker, cn: *Conn) void {
        if (!w.cfg.logging_enabled) return;
        const logs = cn.ctx.conf.access_logs orelse return;
        if (logs.len == 0) return;
        cn.ctx.now_ms = w.now_ms;
        cn.ctx.wall_sec = w.wall_sec;
        cn.ctx.wall_usec = w.wall_usec;
        for (logs) |lg| {
            const fd = w.logFd(lg.path);
            if (fd < 0) continue;
            // The last byte is kept for the newline, however long the line gets.
            var line: std.ArrayList(u8) = .initBuffer(w.log_buf[0 .. w.log_buf.len - 1]);
            var fba: std.heap.FixedBufferAllocator = .init(&w.log_var_buf);
            const a = fba.allocator();
            for (lg.format.expr.parts) |p| switch (p) {
                .lit => |s| logging.appendBounded(&line, s),
                .v => |v| {
                    fba.reset();
                    var tmp: std.ArrayList(u8) = .empty;
                    vars.appendVar(a, cn.ctx, v, &tmp, 0) catch {};
                    if (tmp.items.len == 0) logging.appendBounded(&line, "-") else logging.appendEscaped(&line, tmp.items, lg.format.escape);
                },
            };
            w.log_buf[line.items.len] = '\n';
            _ = c.write(fd, &w.log_buf, line.items.len + 1);
        }
    }

    pub fn errlog(w: *Worker, level: LogLevel, comptime fmt: []const u8, args: anytype) void {
        if (!w.cfg.logging_enabled) return;
        const local_log = if (w.current) |cn| (if (cn.in_request) cn.ctx.conf.error_log else null) else null;
        if (@backingInt(level) > (if (local_log) |l| l.level else w.error_level)) return;
        const local_fd = if (local_log) |l| w.logFd(l.path) else w.error_fd;
        const output_fd = if (local_fd >= 0) local_fd else 2;
        var buf: [2048]u8 = undefined;
        const cv = response.civil(w.wall_sec + w.gmtoff);
        var bw: std.Io.Writer = .fixed(&buf);
        bw.print("{d:0>4}/{d:0>2}/{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} [{s}] {d}#0: ", .{ @as(u64, @intCast(cv.year)), cv.month, cv.day, cv.hour, cv.min, cv.sec, @tagName(level), c.getpid() }) catch {};
        bw.print(fmt, args) catch {};
        if (w.current) |cn| if (cn.in_request) {
            var ab: [48]u8 = undefined;
            bw.print(", client: {s}, server: {s}, request: \"{s}\"", .{ cn.peer.formatIp(&ab), cn.ctx.srv.primary_name, cn.req.line }) catch {};
            if (cn.ctx.upstream_addr.len > 0) bw.print(", upstream: \"http://{s}{s}\"", .{ cn.ctx.upstream_addr, cn.req.path }) catch {};
            if (cn.req.host) |h| bw.print(", host: \"{s}\"", .{h}) catch {};
        };
        bw.writeAll("\n") catch {};
        const out = bw.buffered();
        _ = c.write(output_fd, out.ptr, out.len);
    }

    fn reopenLogs(w: *Worker) void {
        // the error log inherited from the master is rotated like the rest
        w.reopen(w.cfg.error_log.path, w.error_fd);
        for (w.logs.items) |l| w.reopen(l.path, l.fd);
    }

    fn reopen(w: *Worker, path: []const u8, target: c_int) void {
        if (target <= 2) return;
        const z = w.gpa.dupeSentinel(u8, path, 0) catch return;
        defer w.gpa.free(z);
        const fd = c.open(z, .{ .ACCMODE = .WRONLY, .APPEND = true, .CREAT = true, .CLOEXEC = true }, @as(c.mode_t, 0o644));
        if (fd >= 0) {
            _ = c.dup2(fd, target);
            net.close(fd);
        }
    }
};

extern "c" fn tzset() void;

test "file ETag formatting follows both metadata fields and signed timestamps" {
    var w: Worker = undefined;
    w.etag_sec = null;
    var expected: [48]u8 = undefined;
    const cases = [_]struct { sec: i64, size: u64 }{
        .{ .sec = 0, .size = 0 },
        .{ .sec = 123, .size = 456 },
        .{ .sec = 123, .size = 456 },
        .{ .sec = 123, .size = 789 },
        .{ .sec = 124, .size = 789 },
        .{ .sec = -1, .size = 0 },
        .{ .sec = std.math.minInt(i64), .size = std.math.maxInt(u64) },
    };
    for (cases) |item| {
        const tag = try std.fmt.bufPrint(&expected, "\"{x}-{x}\"", .{ item.sec, item.size });
        try std.testing.expectEqualStrings(tag, w.fileEtag(item.sec, item.size));
    }
}

test "posted continuations are unique and can be removed before pool reuse" {
    var w: Worker = undefined;
    w.posted_head = null;
    w.posted_tail = null;
    var conns: [3]Conn = @splat(.{});
    for (&conns) |*cn| w.post(cn);
    w.post(&conns[1]);
    try std.testing.expect(w.posted_head == &conns[0]);
    try std.testing.expect(w.posted_tail == &conns[2]);
    w.unpost(&conns[1]);
    try std.testing.expect(conns[0].posted_next == &conns[2]);
    try std.testing.expect(conns[2].posted_prev == &conns[0]);
    try std.testing.expect(!conns[1].posted);
    w.unpost(&conns[0]);
    w.unpost(&conns[2]);
    w.unpost(&conns[2]);
    try std.testing.expect(w.posted_head == null and w.posted_tail == null);
    conns[1].state = .closed;
    w.post(&conns[1]);
    try std.testing.expect(w.posted_head == null);
    conns[1].state = .read_head;
    w.post(&conns[1]);
    try std.testing.expect(w.posted_head == &conns[1] and w.posted_tail == &conns[1]);
    try std.testing.expect(conns[1].posted_prev == null and conns[1].posted_next == null);
}

extern "c" fn localtime_r(t: *const c.time_t, out: *Tm) ?*Tm;
const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};

pub fn localOffset(now: i64) i64 {
    tzset();
    var tm: Tm = undefined;
    const t: c.time_t = @intCast(now);
    if (localtime_r(&t, &tm) == null) return 0;
    return tm.gmtoff;
}

test "nested codec teardown preserves active traversal until batch recycling" {
    var w: Worker = undefined;
    w.active = null;
    w.pool = null;
    w.pool_count = 0;
    w.graveyard = null;
    w.upstreams = .{};
    w.nconns = 0;
    w.balancer = .{};
    var conns: [4]Conn = @splat(.{});
    for (&conns) |*cn| {
        cn.next = w.pool;
        w.pool = cn;
        w.pool_count += 1;
    }
    const tail = w.acquire().?;
    const child = w.acquire().?;
    const parent = w.acquire().?;
    const head = w.acquire().?;
    const saved_next = parent.next;
    w.release(child);
    w.release(parent);
    try std.testing.expect(w.active == head);
    try std.testing.expect(head.next == tail);
    try std.testing.expect(saved_next == child and child.next == tail);
    try std.testing.expect(w.pool == null and w.nconns == 2);
    w.bury();
    try std.testing.expect(w.graveyard == null);
    const reused = w.acquire().?;
    try std.testing.expect(reused == child);
    try std.testing.expect(reused.grave_next == null);
    try std.testing.expect(reused.next == head and head.prev == reused);
}

test "connection and request pools remain bounded after a concurrency spike" {
    var w: Worker = undefined;
    w.gpa = std.testing.allocator;
    w.pool = null;
    w.pool_count = 0;
    w.active = null;
    w.graveyard = null;
    w.upstreams = .{};
    w.nconns = 0;
    w.balancer = .{};
    w.request_pool = null;
    w.request_pool_count = 0;
    for (0..conn_pool_limit + 8) |_| _ = w.acquire().?;
    while (w.active) |cn| w.release(cn);
    try std.testing.expectEqual(@as(usize, 0), w.pool_count);
    w.bury();
    try std.testing.expectEqual(@as(usize, conn_pool_limit), w.pool_count);
    while (w.pool) |cn| {
        w.pool = cn.next;
        w.gpa.destroy(cn);
    }
    var data: [request_pool_limit + 8]*RequestData = undefined;
    for (&data) |*item| item.* = w.acquireRequestData().?;
    for (data) |item| w.releaseRequestData(item);
    try std.testing.expectEqual(@as(usize, request_pool_limit), w.request_pool_count);
    for (0..request_pool_limit) |_| std.heap.page_allocator.destroy(w.acquireRequestData().?);
    try std.testing.expect(w.request_pool == null);
    try std.testing.expectEqual(@as(usize, 0), w.request_pool_count);
}
