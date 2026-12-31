//! Reverse proxy: HTTP/1.0 or 1.1 and FastCGI to the upstream, response streamed back with
//! nginx-like header handling. `upstream.zig` chooses the server and keeps its connections.
//!
//! Buffers: the upstream request head is built in the per-request arena; upstream
//! response bytes are read straight into the connection's write buffer and forwarded
//! from there (re-chunked for HTTP/1.1 clients when the length is unknown).
const std = @import("std");
const config = @import("../http/config.zig");
const net = @import("net.zig");
const tls = @import("tls.zig");
const upstream = @import("upstream.zig");
const vars = @import("vars.zig");
const handler = @import("handler.zig");
const request = @import("../http/request.zig");
const conn_mod = @import("conn.zig");
const Conn = conn_mod.Conn;
const fastcgi = @import("fastcgi.zig");

pub const Phase = enum { idle, connecting, handshaking, sending, reading_head, streaming };
const Framing = enum { none, length, chunked, close };

pub const Upstream = struct {
    fcgi: bool = false,
    request_owned: ?[]u8 = null,
    fcgi_decoder: @import("fastcgi").Decoder = .{},
    fcgi_buffer: [8192]u8 = undefined,
    fcgi_pos: usize = 0,
    fcgi_len: usize = 0,
    link: ?*upstream.Link = null,
    /// Kept after its connection closed, for the log lines that follow.
    peer: ?*config.Peer = null,
    phase: Phase = .idle,
    writable: bool = false,
    tried: std.DynamicBitSetUnmanaged = .{},
    /// Take no idle connection: one was found closed.
    fresh: bool = false,
    purpose: upstream.Purpose = .{},
    req_head: []const u8 = "",
    head_off: usize = 0,
    body_off: usize = 0,
    rlen: usize = 0,
    framing: Framing = .none,
    remaining: u64 = 0,
    decoder: request.ChunkedDecoder = .{},
    rechunk: bool = false,
    eof: bool = false,
    finished: bool = false,
    head_sent: bool = false,
    /// The request allows the connection to serve another one afterwards.
    keep: bool = false,
    /// Nothing in the response so far forbids that either.
    reusable: bool = false,
    size_line: [20]u8 = undefined,
    ups: ?*config.Upstream = null,
    dyn: config.Upstream = .{ .name = "", .peers = &.{}, .keepalive = 0 },
    dyn_peer: [1]config.Peer = undefined,
    addr_text: [net.unix_path_max + 8]u8 = undefined,
};

pub fn release(conn: *Conn) void {
    if (conn.data == null) return;
    disconnect(conn, false);
    if (conn.up.request_owned) |bytes| {
        conn.w.gpa.free(bytes);
        conn.up.request_owned = null;
    }
}
fn disconnect(conn: *Conn, reusable: bool) void {
    const up = conn.up;
    if (up.link) |link| upstream.release(conn.w, link, reusable);
    up.link = null;
    up.phase = .idle;
}

/// The whole response has been read: the next request may use the connection, unless
/// something is left on it that belongs to no response.
fn complete(conn: *Conn) void {
    const up = conn.up;
    if (up.peer) |peer| upstream.succeeded(peer);
    disconnect(conn, up.keep and if (up.fcgi) up.fcgi_decoder.done and up.fcgi_pos == up.fcgi_len else up.reusable);
}

/// Called once the request body (if any) is in memory.
pub fn start(conn: *Conn) void {
    const lc = conn.ctx.conf;
    const p = lc.proxy.?;
    conn.state = .proxy;
    conn.up.* = .{};
    conn.up.ups = p.upstream;
    if (p.dyn_host) |dh| {
        if (!resolveDynamic(conn, dh)) return;
    }
    const up = conn.up;
    up.fcgi = lc.gateway != .http;
    const pooled = up.ups.?.keepalive > 0;
    up.keep = pooled and if (up.fcgi) lc.gateway == .fastcgi and lc.fastcgi_keep_conn else keepsHttp(conn, lc);
    up.purpose = .{ .fastcgi = up.fcgi, .tls = p.tls };
    if (p.tls != null) up.purpose.tls_name = tlsName(conn, p) catch return refuse(conn, 500);
    up.tried = std.DynamicBitSetUnmanaged.initEmpty(conn.arena(), up.ups.?.peers.len) catch return refuse(conn, 500);
    up.req_head = (if (conn.up.fcgi) fastcgi.request(conn) else buildRequest(conn, p)) catch return refuse(conn, 500);
    up.request_owned = @constCast(up.req_head);
    connectNext(conn);
}

fn refuse(conn: *Conn, status: u16) void {
    handler.finalize(conn, status);
    conn.bodyDone();
}

/// Whether the request asks the server for a connection that outlives it.
fn keepsHttp(conn: *Conn, lc: *const config.LocConf) bool {
    if (!lc.proxy_http_11) return false;
    for (lc.proxy_set_headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "connection")) {
        const value = vars.eval(conn.arena(), conn.ctx, h.value) catch return false;
        if (value.len > 0 and !std.ascii.eqlIgnoreCase(value, "keep-alive")) return false;
    };
    return true;
}

/// `proxy_ssl_name`, or the host of `proxy_pass` without port and brackets.
fn tlsName(conn: *Conn, p: config.Proxy) ![]const u8 {
    if (conn.ctx.conf.proxy_tls_name) |name| return vars.eval(conn.arena(), conn.ctx, name);
    const host = if (conn.ctx.proxy_host.len > 0) conn.ctx.proxy_host else p.host;
    if (host.len > 0 and host[0] == '[') return host[1 .. std.mem.indexOfScalar(u8, host, ']') orelse host.len];
    return host[0 .. std.mem.lastIndexOfScalar(u8, host, ':') orelse host.len];
}

/// `proxy_pass http://$var`: the value must name an upstream block or be IP[:port].
fn resolveDynamic(conn: *Conn, dh: @import("expression").Expr) bool {
    const hostport = vars.eval(conn.arena(), conn.ctx, dh) catch "";
    for (conn.w.cfg.upstreams) |u| if (std.mem.eql(u8, u.name, hostport)) {
        conn.up.ups = u;
        conn.ctx.proxy_host = hostport;
        return true;
    };
    const addr_mod = @import("../http/addr.zig");
    const default_port = conn.ctx.conf.proxy.?.port;
    if (addr_mod.parseHostPort(hostport, default_port)) |hp| {
        const literal = std.mem.eql(u8, hp.host, "localhost") or addr_mod.parseIp4(hp.host) != null or (hp.host.len > 0 and hp.host[0] == '[');
        if (literal) {
            conn.up.dyn_peer[0] = .{ .addr = hp.addr };
            conn.up.dyn = .{ .name = hostport, .peers = &conn.up.dyn_peer, .keepalive = 0 };
            conn.up.ups = &conn.up.dyn;
            conn.ctx.proxy_host = if (hp.addr.port == default_port) hp.host else hostport;
            return true;
        }
    }
    conn.w.errlog(.err, "no resolver defined to resolve {s}", .{hostport});
    handler.finalize(conn, 502);
    conn.bodyDone();
    return false;
}

fn connectNext(conn: *Conn) void {
    const up = conn.up;
    while (upstream.pick(up.ups.?, &up.tried, conn.w.now_ms)) |peer| {
        up.peer = peer;
        conn.ctx.upstream_addr = upstream.formatPeer(peer, &up.addr_text);
        var e: c_int = 0;
        const link = upstream.open(conn, up.ups.?, peer, up.purpose, up.fresh, &e) orelse {
            logUpstreamError(conn, "connect() failed", e);
            upstream.failed(peer, conn.w.now_ms);
            continue;
        };
        up.link = link;
        up.writable = false;
        up.head_off = 0;
        up.body_off = 0;
        up.rlen = 0;
        if (up.fcgi) {
            up.fcgi_decoder = .{};
            up.fcgi_pos = 0;
            up.fcgi_len = 0;
        }
        if (link.reused()) {
            up.phase = .sending;
            conn.deadline = conn.w.now_ms + conn.ctx.conf.proxy_send_timeout_ms;
        } else {
            up.phase = .connecting;
            conn.deadline = conn.w.now_ms + conn.ctx.conf.proxy_connect_timeout_ms;
        }
        return;
    }
    if (up.peer == null) conn.w.errlog(.err, "no live upstreams while connecting to upstream", .{});
    fail(conn, 502);
}

const Failure = enum { @"error", timeout };

/// An attempt failed before any part of its response: tries another server where
/// `proxy_next_upstream` lets it, else answers 502 or 504.
fn attemptFailed(conn: *Conn, how: Failure) void {
    const up = conn.up;
    const allowed = conn.ctx.conf.proxy_next_upstream;
    const link = up.link.?;
    // An idle connection may close just as it is used. That says nothing about the server,
    // so it is tried again.
    const stale = how == .@"error" and link.reused();
    if (stale) {
        up.fresh = true;
        up.tried.unset(link.peer - link.upstream.peers.ptr);
    } else upstream.failed(link.peer, conn.w.now_ms);
    disconnect(conn, false);
    const repeatable = up.head_off == 0 or allowed.non_idempotent or idempotent(conn);
    const next = repeatable and (stale or switch (how) {
        .@"error" => allowed.@"error",
        .timeout => allowed.timeout,
    });
    if (next and (stale or untried(up))) return connectNext(conn);
    fail(conn, if (how == .timeout) 504 else 502);
}

fn untried(up: *const Upstream) bool {
    return up.tried.count() < up.tried.capacity();
}

/// Repeating the request has the same effect as sending it once (RFC 9110, 9.2.2).
fn idempotent(conn: *const Conn) bool {
    return switch (conn.req.method) {
        .GET, .HEAD, .PUT, .DELETE, .OPTIONS => true,
        else => false,
    };
}

fn logUpstreamError(conn: *Conn, what: []const u8, e: c_int) void {
    conn.w.errlog(.err, "{s} ({d}: {s}) while connecting to upstream", .{ what, e, @import("../os.zig").strerror(e) });
}

fn fail(conn: *Conn, status: u16) void {
    release(conn);
    if (conn.up.head_sent) {
        // response already started: we can only cut the connection
        conn.keep_alive = false;
        conn.finishRequest();
        return;
    }
    conn.ctx.upstream_status = if (status == 504) 504 else 502;
    handler.finalize(conn, status);
    conn.bodyDone();
}

pub fn onUpstreamEvent(conn: *Conn, writable: bool) void {
    if (writable) conn.up.writable = true;
    conn.drive();
}

pub fn onTimeout(conn: *Conn) void {
    const up = conn.up;
    conn.w.errlog(.err, "upstream timed out (60: Operation timed out) while {s}", .{switch (up.phase) {
        .connecting => "connecting to upstream",
        .handshaking => "SSL handshaking to upstream",
        .sending => "sending request to upstream",
        else => "reading response header from upstream",
    }});
    if (up.phase == .streaming and up.head_sent) {
        release(conn);
        conn.keep_alive = false;
        conn.finishRequest();
        return;
    }
    if (up.link != null) attemptFailed(conn, .timeout) else fail(conn, 504);
    conn.drive();
}

/// Advance the proxy. Returns true when the connection changed state (caller loops).
pub fn drive(conn: *Conn) bool {
    const up = conn.up;
    const lc = conn.ctx.conf;
    while (true) switch (up.phase) {
        .idle => return false,
        .connecting => {
            const link = up.link.?;
            if (!up.writable) return false;
            const e = net.soError(link.fd);
            if (e != 0) {
                logUpstreamError(conn, "connect() failed", e);
                attemptFailed(conn, .@"error");
                // an error_page may have started another location's upstream
                if (conn.state != .proxy or conn.ctx.conf != lc) return true;
                continue;
            }
            if (!net.connected(link.fd)) {
                up.writable = false;
                return false;
            }
            up.phase = if (link.ssl != null) .handshaking else .sending;
            if (link.ssl == null) conn.deadline = conn.w.now_ms + lc.proxy_send_timeout_ms;
        },
        .handshaking => if (!tls.enabled) unreachable else switch (tls.upstreamHandshake(up.link.?.ssl.?)) {
            .ok => {
                up.phase = .sending;
                conn.deadline = conn.w.now_ms + lc.proxy_send_timeout_ms;
            },
            .want_read, .want_write => return false,
            .eof, .err => {
                var buf: [256]u8 = undefined;
                conn.w.errlog(.err, "SSL handshake with \"{s}\" failed ({s}) while SSL handshaking to upstream", .{ up.purpose.tls_name, tls.handshakeError(up.link.?.ssl.?, &buf) });
                attemptFailed(conn, .@"error");
                if (conn.state != .proxy or conn.ctx.conf != lc) return true;
            },
        },
        .sending => {
            const link = up.link.?;
            const body = if (up.fcgi) "" else conn.body.items;
            while (up.head_off < up.req_head.len or up.body_off < body.len) {
                const r = if (up.head_off < up.req_head.len) link.write2(up.req_head[up.head_off..], body) else link.write(body[up.body_off..]);
                switch (r) {
                    .ok => |n0| {
                        var n = n0;
                        const h = @min(n, up.req_head.len - up.head_off);
                        up.head_off += h;
                        n -= h;
                        up.body_off += n;
                    },
                    .again => return false,
                    .eof, .err => {
                        logUpstreamError(conn, "writev() failed", net.errno());
                        attemptFailed(conn, .@"error");
                        if (conn.state != .proxy or conn.ctx.conf != lc) return true;
                        break;
                    },
                }
            } else {
                up.phase = .reading_head;
                conn.deadline = conn.w.now_ms + lc.proxy_read_timeout_ms;
            }
        },
        .reading_head => {
            switch (readUpstream(conn, conn.wbuf[up.rlen..])) {
                .ok => |n| up.rlen += n,
                .again => return false,
                .eof, .err => {
                    conn.w.errlog(.err, "upstream prematurely closed connection while reading response header from upstream", .{});
                    // Part of a response shows that the request was handled.
                    if (up.rlen == 0) attemptFailed(conn, .@"error") else fail(conn, 502);
                    if (conn.state != .proxy or conn.ctx.conf != lc) return true;
                    continue;
                },
            }
            while (true) switch (parseResponseHead(conn)) {
                .interim => {},
                .incomplete => {
                    if (up.rlen == conn.wbuf.len) {
                        conn.w.errlog(.err, "upstream sent too big header while reading response header from upstream", .{});
                        fail(conn, 502);
                        return true;
                    }
                    break;
                },
                .bad => {
                    conn.w.errlog(.err, "upstream sent invalid header while reading response header from upstream", .{});
                    fail(conn, 502);
                    return true;
                },
                .intercepted => return true,
                .ok => {
                    up.phase = .streaming;
                    up.head_sent = true;
                    break;
                },
            };
        },
        .streaming => {
            switch (conn.flush()) {
                .done => {},
                .again => return false,
                .err => {
                    release(conn);
                    conn.keep_alive = false;
                    conn.finishRequest();
                    return false;
                },
            }
            if (up.finished) {
                complete(conn);
                release(conn);
                conn.response_complete = true;
                conn.finishRequest();
                return conn.state != .closed;
            }
            if (up.eof) {
                if (up.framing == .close or (up.fcgi and up.fcgi_decoder.done and up.framing == .length and up.remaining == 0)) {
                    finishStream(conn);
                    continue;
                }
                // truncated upstream response
                conn.w.errlog(.err, "upstream prematurely closed connection while reading upstream", .{});
                release(conn);
                conn.keep_alive = false;
                conn.finishRequest();
                return false;
            }
            const room = conn.wbuf.len - 2;
            switch (readUpstream(conn, conn.wbuf[0..room])) {
                .ok => |n| {
                    conn.deadline = conn.w.now_ms + lc.proxy_read_timeout_ms;
                    forward(conn, conn.wbuf[0..n]);
                },
                .again => return false,
                .eof => up.eof = true,
                .err => {
                    fail(conn, 502);
                    return true;
                },
            }
        },
    };
}

fn readUpstream(conn: *Conn, buf: []u8) net.Io {
    return if (conn.up.fcgi) fastcgi.read(conn, buf) else conn.up.link.?.read(buf);
}

/// Queue `data` (in wbuf) for the client according to the framing.
fn forward(conn: *Conn, data_in: []u8) void {
    const up = conn.up;
    var data = data_in;
    switch (up.framing) {
        .none => {
            up.finished = true;
            conn.setOutput(&.{});
            return;
        },
        .length => {
            if (data.len > up.remaining) {
                data = data[0..@intCast(up.remaining)];
                up.reusable = false;
            }
            up.remaining -= data.len;
            if (up.remaining == 0 and !up.fcgi) up.finished = true;
        },
        .chunked => {
            const r = up.decoder.feed(data) catch {
                up.eof = true;
                up.framing = .length; // forces "truncated" handling
                up.remaining = 1;
                conn.setOutput(&.{});
                return;
            };
            if (r.consumed < data.len) up.reusable = false;
            data = data[0..r.produced];
            if (up.decoder.isDone()) up.finished = true;
        },
        .close => {},
    }
    conn.ctx.body_bytes_sent += data.len;
    if (up.rechunk) {
        if (data.len == 0) {
            conn.setOutput(if (up.finished) &.{"0\r\n\r\n"} else &.{});
            return;
        }
        const line = std.fmt.bufPrint(&up.size_line, "{x}\r\n", .{data.len}) catch unreachable;
        conn.setOutput(&.{ line, data, if (up.finished) "\r\n0\r\n\r\n" else "\r\n" });
    } else conn.setOutput(&.{data});
}

fn finishStream(conn: *Conn) void {
    const up = conn.up;
    up.finished = true;
    if (up.rechunk) conn.setOutput(&.{"0\r\n\r\n"}) else conn.setOutput(&.{});
}

const HeadResult = enum { incomplete, bad, ok, intercepted, interim };

fn parseResponseHead(conn: *Conn) HeadResult {
    const up = conn.up;
    const buf = conn.wbuf[0..up.rlen];
    // whichever blank line comes first: a CRLF pair later in the body is not the end
    const crlf = if (std.mem.indexOf(u8, buf, "\r\n\r\n")) |i| i + 4 else buf.len + 1;
    const lf = if (std.mem.indexOf(u8, buf, "\n\n")) |i| i + 2 else buf.len + 1;
    const end = @min(crlf, lf);
    if (end > buf.len) return .incomplete;
    const head = buf[0..end];
    var lines = std.mem.splitScalar(u8, head, '\n');
    const sl = std.mem.trimEnd(u8, lines.next() orelse return .bad, "\r");
    var status: u16 = 200;
    if (up.fcgi) {
        lines = std.mem.splitScalar(u8, head, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (std.ascii.startsWithIgnoreCase(line, "Status:")) {
                const value = std.mem.trim(u8, line[7..], " \t");
                if (value.len < 3 or (value.len > 3 and value[3] != ' ')) return .bad;
                status = request.parseDecimal(u16, value[0..3]) orelse return .bad;
                if (status < 200 or status > 599) return .bad;
            }
        }
        lines = std.mem.splitScalar(u8, head, '\n');
    } else {
        if (!std.mem.startsWith(u8, sl, "HTTP/1.") or sl.len < 12 or !std.ascii.isDigit(sl[7]) or sl[8] != ' ' or (sl.len > 12 and sl[12] != ' ')) return .bad;
        status = request.parseDecimal(u16, sl[9..12]) orelse return .bad;
        if (status < 100 or status > 599) return .bad;
        // "100 Continue" and the like precede the response; the client did not ask for them.
        if (status < 200 and status != 101) {
            std.mem.copyForwards(u8, conn.wbuf[0 .. up.rlen - end], conn.wbuf[end..up.rlen]);
            up.rlen -= end;
            return .interim;
        }
    }
    up.reusable = !up.fcgi and sl[7] == '1' and status != 101;
    conn.ctx.upstream_status = status;

    const lc = conn.ctx.conf;
    if (lc.proxy_intercept_errors and status >= 300) {
        for (lc.error_pages) |ep| if (std.mem.indexOfScalar(u16, ep.codes, status) != null) {
            release(conn);
            handler.finalize(conn, status);
            conn.bodyDone();
            return .intercepted;
        };
    }

    const a = conn.arena();
    // Sized once: a list that grows asks for more than it needs, and the arena is small.
    // Each line may gain a space and a CR.
    var hdrs: std.ArrayList(u8) = std.ArrayList(u8).initCapacity(a, end + 2 * std.mem.count(u8, head, "\n")) catch return .bad;
    var length: ?u64 = null;
    var chunked = false;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return .bad;
        const name = line[0..colon];
        if (!request.isHeaderName(name)) return .bad;
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (request.hasNulOrCr(value)) return .bad;
        if (up.fcgi and std.ascii.eqlIgnoreCase(name, "status")) continue;
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            const n = request.parseDecimal(u64, value) orelse return .bad;
            if (length) |old| if (old != n) return .bad;
            length = n;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (std.ascii.findIgnoreCase(value, "chunked") != null) chunked = true;
            if (!std.ascii.eqlIgnoreCase(value, "chunked")) up.reusable = false;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(name, "connection") and !std.ascii.eqlIgnoreCase(value, "keep-alive")) up.reusable = false;
        if (hidden(name, lc)) continue;
        hdrs.print(a, "{s}: {s}\r\n", .{ name, value }) catch return .bad;
    }
    const no_body = conn.req.method == .HEAD or status == 204 or status == 304 or (status >= 100 and status < 200);
    const up_ = up;
    up_.decoder = .{};
    if (no_body) {
        up_.framing = .none;
    } else if (chunked) {
        up_.framing = .chunked;
    } else if (length) |l| {
        up_.framing = .length;
        up_.remaining = l;
    } else up_.framing = .close;
    // Two lengths may be read differently by the server and by us.
    if (up_.framing == .close or (chunked and length != null)) up.reusable = false;

    const known_len = up_.framing == .length;
    if (!known_len and !no_body) {
        if (conn.req.version == .http11 and lc.chunked_transfer_encoding) up_.rechunk = true else conn.close_after = true;
    }
    // client head, built in the arena (wbuf still holds upstream bytes)
    conn.keep_alive = handler.decideKeepAlive(conn);
    var hw = std.Io.Writer.Allocating.initCapacity(a, hdrs.items.len + 512) catch return .bad;
    handler.writeHeadTo(conn, &hw.writer, status, .{
        .length = if (known_len) length else if (no_body) length else null,
        .chunked = up_.rechunk,
        .upstream = hdrs.items,
    }) catch return .bad;
    const client_head = hw.written();
    conn.ctx.status = status;
    conn.ctx.sent_headers = client_head;
    if (conn.req.method == .HEAD) up_.framing = .none;

    // body bytes that arrived with the head
    const leftover = conn.wbuf[end..up.rlen];
    if (up_.framing == .none) {
        up_.finished = true;
        if (leftover.len > 0) up.reusable = false;
        conn.setOutput(&.{client_head});
        return .ok;
    }
    if (leftover.len == 0) {
        // "Content-Length: 0": nothing more will come, do not wait for the upstream to close
        if (up_.framing == .length and up_.remaining == 0 and !up.fcgi) up_.finished = true;
        conn.setOutput(&.{client_head});
        return .ok;
    }
    forward(conn, leftover);
    // prepend the head to whatever forward() queued
    var segs: [4][]const u8 = undefined;
    segs[0] = client_head;
    var n: usize = 1;
    for (conn.segs[0..conn.nsegs]) |s| {
        if (n < 4) {
            segs[n] = s;
            n += 1;
        }
    }
    conn.setOutput(segs[0..n]);
    return .ok;
}

fn hidden(name: []const u8, lc: *const config.LocConf) bool {
    const always = [_][]const u8{ "connection", "keep-alive", "server", "date", "x-accel-redirect", "x-accel-expires", "x-accel-limit-rate", "x-accel-buffering", "x-accel-charset", "proxy-connection", "upgrade", "te", "trailer" };
    for (always) |h| if (std.ascii.eqlIgnoreCase(name, h)) return true;
    for (lc.proxy_hide_headers) |h| if (std.ascii.eqlIgnoreCase(name, h)) return true;
    return false;
}

/// Request line + headers for the upstream, owned by the caller. It is kept
/// off the request arena, which must still hold the response head for the client.
fn buildRequest(conn: *Conn, p: config.Proxy) ![]const u8 {
    const ctx = conn.ctx;
    const lc = ctx.conf;
    const a = conn.arena();
    const gpa = conn.w.gpa;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const method = if (ctx.method_override_get) "GET" else conn.req.method_raw;
    // URI
    var uri_changed = !std.mem.eql(u8, ctx.uri, conn.req.path) or ctx.internal;
    var path: []const u8 = undefined;
    if (p.uri) |pu| {
        const base = try vars.eval(a, ctx, pu);
        const loc = ctx.loc;
        if (loc != null and (loc.?.kind == .prefix or loc.?.kind == .prefix_noregex or loc.?.kind == .exact) and pu.isLiteral()) {
            const plen = @min(loc.?.name.len, ctx.uri.len);
            path = try escapedConcat(a, base, ctx.uri[plen..]);
        } else path = base;
        uri_changed = true;
    } else if (!uri_changed) {
        path = conn.req.target;
        if (std.mem.indexOfScalar(u8, path, '?')) |q| path = path[0..q];
        if (std.mem.startsWith(u8, path, "http://") or std.mem.startsWith(u8, path, "https://")) path = try escapedConcat(a, "", ctx.uri);
    } else path = try escapedConcat(a, "", ctx.uri);
    // `proxy_pass` variables and rewritten args can hold decoded request bytes
    try out.print(gpa, "{s} {s}{s}{s} HTTP/{s}\r\n", .{ method, try handler.escapeCtl(a, path), if (ctx.args.len > 0) "?" else "", try handler.escapeCtl(a, ctx.args), if (lc.proxy_http_11) "1.1" else "1.0" });

    // proxy_set_header (defaults: Host $proxy_host, Connection close)
    var set_host = false;
    var set_conn = false;
    for (lc.proxy_set_headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "host")) set_host = true;
        if (std.ascii.eqlIgnoreCase(h.name, "connection")) set_conn = true;
    }
    // nginx 1.30 defaults: Host $proxy_host; no Connection, unless the connection ends here.
    if (!conn.up.keep and !set_conn and lc.proxy_http_11) try out.appendSlice(gpa, "Connection: close\r\n");
    if (!set_host) try out.print(gpa, "Host: {s}\r\n", .{if (ctx.proxy_host.len > 0) ctx.proxy_host else p.host});
    for (lc.proxy_set_headers) |h| {
        const v = try vars.eval(a, ctx, h.value);
        if (v.len == 0 or std.mem.indexOfAny(u8, v, "\r\n") != null) continue;
        try out.print(gpa, "{s}: {s}\r\n", .{ h.name, v });
    }
    if (conn.body_mode != .none or conn.req.content_length != null) {
        try out.print(gpa, "Content-Length: {d}\r\n", .{conn.body.items.len});
    }
    if (lc.proxy_pass_request_headers) {
        for (conn.req.headers[0..conn.req.nheaders]) |h| {
            if (skipRequestHeader(h.name)) continue;
            var overridden = false;
            for (lc.proxy_set_headers) |s| {
                if (std.ascii.eqlIgnoreCase(s.name, h.name)) overridden = true;
            }
            if (overridden) continue;
            try out.print(gpa, "{s}: {s}\r\n", .{ h.name, h.value });
        }
    }
    try out.appendSlice(gpa, "\r\n");
    return out.toOwnedSlice(gpa);
}

fn skipRequestHeader(name: []const u8) bool {
    const skip = [_][]const u8{ "host", "connection", "keep-alive", "proxy-connection", "te", "upgrade", "transfer-encoding", "content-length", "expect" };
    for (skip) |s| if (std.ascii.eqlIgnoreCase(name, s)) return true;
    return false;
}

/// `prefix` followed by a decoded path, escaped for a request line or a Location.
pub fn escapedConcat(a: std.mem.Allocator, prefix: []const u8, decoded: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, prefix);
    for (decoded) |ch| {
        if (ch <= 0x20 or ch >= 0x7f or ch == '%' or ch == '?' or ch == '#' or ch == '"') {
            try out.print(a, "%{X:0>2}", .{ch});
        } else try out.append(a, ch);
    }
    return out.items;
}

test "parseResponseHead rejects bad responses and tells which leave the connection usable" {
    const t = std.testing;
    const Worker = @import("worker.zig").Worker;
    var w: Worker = undefined;
    w.gpa = t.allocator;
    w.request_pool = null;
    w.request_pool_count = 0;
    w.wall_sec = 1794295800;
    w.date_sec = -1;
    w.stopping = false;
    w.tokens_on = "zhttpd/test";
    var lc: config.LocConf = .{ .root = .{ .parts = &.{}, .raw = "" }, .index = &.{}, .access_logs = &.{}, .types = &std.StringHashMapUnmanaged([]const u8).empty };
    var srv: config.Server = .{ .index = 0, .names = &.{}, .primary_name = "", .conf = &lc, .file = "", .line = 0 };
    var cfg: config.Config = .{ .arena = undefined, .prefix = "", .conf_file = "" };
    var cn: Conn = .{ .w = &w };
    const data = try t.allocator.create(conn_mod.RequestData);
    defer t.allocator.destroy(data);
    data.init();
    cn.data = data;
    cn.req = &data.req;
    cn.ctx = &data.ctx;
    cn.up = &data.up;
    cn.rbuf = &data.rbuf;
    cn.wbuf = &data.wbuf;
    cn.path_buf = &data.path_buf;
    cn.arena_mem = &data.arena_mem;

    const run = struct {
        fn f(conn: *Conn, s: *config.Server, c_cfg: *const config.Config, fcgi: bool, raw: []const u8) HeadResult {
            conn.req.reset();
            conn.req.method = .GET;
            conn.req.version = .http11;
            conn.fba = .init(conn.arena_mem);
            conn.ctx.* = .{ .srv = s, .conf = s.conf, .cfg = c_cfg, .req = conn.req };
            conn.up.* = .{ .fcgi = fcgi, .rlen = raw.len };
            @memcpy(conn.wbuf[0..raw.len], raw);
            return parseResponseHead(conn);
        }
    }.f;

    const bad_http = [_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length: 10\r\n\r\nhello",
        "HTTP/1.1 200 OK\r\nX-Test: a\rX-Evil: 1\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\nX-Test: a\x00b\r\nContent-Length: 0\r\n\r\n",
        "HTTP/1.1 200 OK\r\n: val\r\n\r\n",
        "HTTP/1.1 200 OK\r\nBad Name: val\r\n\r\n",
        "HTTP/1.1 +20 OK\r\n\r\n",
        "HTTP/1.1 2_0 OK\r\n\r\n",
        "HTTP/1.1 999 OK\r\n\r\n",
        "HTTP/1.x 200 OK\r\n\r\n",
        "HTTP/1.10200 OK\r\n\r\n",
    };
    for (bad_http) |raw| try t.expectEqual(HeadResult.bad, run(&cn, &srv, &cfg, false, raw));
    try t.expectEqual(HeadResult.bad, run(&cn, &srv, &cfg, true, "Status: 2_0 OK\r\n\r\n"));
    try t.expectEqual(HeadResult.ok, run(&cn, &srv, &cfg, false, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\nhello"));

    // Interim responses are taken out, and what follows them is kept.
    try t.expectEqual(HeadResult.interim, run(&cn, &srv, &cfg, false, "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"));
    try t.expectEqual(HeadResult.ok, parseResponseHead(&cn));

    // Only a response with a certain end leaves the connection usable.
    const kept = [_]struct { bool, []const u8 }{
        .{ true, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello" },
        .{ true, "HTTP/1.1 200 OK\r\nConnection: Keep-Alive\r\nContent-Length: 0\r\n\r\n" },
        .{ true, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n" },
        .{ true, "HTTP/1.1 304 Not Modified\r\nContent-Length: 5\r\n\r\n" },
        .{ false, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello!" },
        .{ false, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\nx" },
        .{ false, "HTTP/1.1 204 No Content\r\n\r\nx" },
        .{ false, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\nx" },
        .{ false, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n0\r\n\r\n" },
        .{ false, "HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n" },
        .{ false, "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 0\r\n\r\n" },
        .{ false, "HTTP/1.1 101 Switching Protocols\r\n\r\n" },
        .{ false, "HTTP/1.0 200 OK\r\nContent-Length: 0\r\n\r\n" },
        .{ false, "HTTP/1.1 200 OK\r\n\r\nhello" },
    };
    for (kept) |case| {
        try t.expectEqual(HeadResult.ok, run(&cn, &srv, &cfg, false, case[1]));
        try t.expectEqual(case[0], cn.up.reusable);
    }
}
