//! Echoes request trailers over every protocol version, for
//! `protocol_gaps_e2e.py`. Usage: trailers-app ADDRESS CERTIFICATE KEY
const std = @import("std");
const http = @import("http");
const settings = @import("settings");
const sdk = @import("http_sdk");

extern "c" fn signal(c_int, ?*const anyopaque) ?*const anyopaque;
fn stop(_: c_int) callconv(.c) void {
    sdk.stop();
}
fn trailers(ctx: *sdk.Context) !void {
    try ctx.sendJson(200, .{ .body = ctx.body, .checksum = ctx.trailer("X-Checksum"), .count = ctx.trailers.len });
}
pub fn main(init: std.process.Init) !void {
    _ = signal(2, @ptrCast(&stop));
    _ = signal(15, @ptrCast(&stop));
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const a = std.heap.c_allocator;
    var diag: http.diag.Diag = .{ .gpa = a };
    defer diag.deinit();
    var b = try settings.Builder.init(a, "trailers-app", ".", &diag);
    defer settings.destroy(a, b.cfg);
    const node: settings.Node = .{ .name = "http", .args = &.{}, .file = "app", .line = 0 };
    const srv = try b.server(node, null);
    srv.tls.certificate = args[2];
    srv.tls.certificate_key = args[3];
    srv.http2 = true;
    const loc = try b.locationMethods(srv, node, "/trailers", .exact, &.{"POST"});
    loc.conf.application = .{ .handler = trailers };
    const address = try b.address(node, args[1], 8443);
    try b.listen(srv, address, true, false);
    try b.listen(srv, address, false, true);
    try sdk.serveConfig(b.cfg);
}
