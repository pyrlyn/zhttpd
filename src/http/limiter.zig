//! Bounded request limiter: every key may send `burst` requests at once and one more per
//! `interval`. A slot holds the time at which its key has used up nothing (GCRA), so
//! refilling needs no timer. Slots are updated with atomic operations only, and the table
//! may be shared between processes. Keys that fall on one slot are refused while the slot
//! is in use; its count is never dropped.
const std = @import("std");
const c = std.c;
const os = @import("../os.zig");

pub const Limiter = struct {
    pub const Slot = extern struct { key: u64 = 0, idle_at_us: u64 = 0 };

    slots: []Slot = &.{},
    /// Hides which keys share a slot from clients that choose their key.
    seed: u64 = 0,

    /// Maps `count` empty slots. `shared` ones are the same memory after a fork.
    pub fn init(count: usize, shared: bool) error{OutOfMemory}!Limiter {
        const flags: c.MAP = .{ .TYPE = if (shared) .SHARED else .PRIVATE, .ANONYMOUS = true };
        const memory = c.mmap(null, count * @sizeOf(Slot), .{ .READ = true, .WRITE = true }, flags, -1, 0);
        if (memory == c.MAP_FAILED) return error.OutOfMemory;
        const slots: [*]Slot = @ptrCast(@alignCast(memory));
        return .{ .slots = slots[0..count], .seed = os.randomSeed() };
    }

    pub fn deinit(l: *Limiter) void {
        if (l.slots.len > 0) _ = c.munmap(@ptrCast(@alignCast(l.slots.ptr)), l.slots.len * @sizeOf(Slot));
        l.slots = &.{};
    }

    pub fn hash(l: *const Limiter, key: []const u8) u64 {
        return std.hash.Wyhash.hash(l.seed, key);
    }

    /// Counts one request of `key`, unless it is over the limit.
    pub fn allow(l: *Limiter, key: u64, now_us: u64, interval_us: u64, burst: u32) bool {
        if (l.slots.len == 0) return false;
        const slot = &l.slots[@intCast(key % l.slots.len)];
        const owner = @atomicLoad(u64, &slot.key, .acquire);
        if (owner != key) {
            if (@atomicLoad(u64, &slot.idle_at_us, .acquire) > now_us) return false;
            if (@cmpxchgStrong(u64, &slot.key, owner, key, .acq_rel, .acquire)) |other| if (other != key) return false;
        }
        const allowance = interval_us *| (@max(1, burst) - 1);
        var idle_at = @atomicLoad(u64, &slot.idle_at_us, .acquire);
        while (true) {
            const from = @max(idle_at, now_us);
            if (from - now_us > allowance) return false;
            idle_at = @cmpxchgWeak(u64, &slot.idle_at_us, idle_at, from +| interval_us, .acq_rel, .acquire) orelse return true;
        }
    }
};

test "a rate below one request a second refills over time" {
    const t = std.testing;
    var l: Limiter = try .init(64, false);
    defer l.deinit();
    const every_12s = 12 * std.time.us_per_s;
    const start: u64 = 1000 * std.time.us_per_s;
    const key = l.hash("client");
    for (0..3) |_| try t.expect(l.allow(key, start, every_12s, 3));
    try t.expect(!l.allow(key, start, every_12s, 3));
    try t.expect(!l.allow(key, start + every_12s - 1, every_12s, 3));
    try t.expect(l.allow(key, start + every_12s, every_12s, 3));
    try t.expect(!l.allow(key, start + every_12s, every_12s, 3));
    // Refused requests are not counted, and a long pause restores the whole burst.
    for (0..3) |_| try t.expect(l.allow(key, start + 10 * every_12s, every_12s, 3));
    try t.expect(!l.allow(key, start + 10 * every_12s, every_12s, 3));
}

test "a shared table counts requests of every process" {
    const t = std.testing;
    var l: Limiter = try .init(64, true);
    defer l.deinit();
    const second = std.time.us_per_s;
    const pid = c.fork();
    if (pid == 0) {
        for (0..2) |_| if (!l.allow(7, second, second, 3)) c._exit(1);
        c._exit(0);
    }
    var status: c_int = 0;
    try t.expectEqual(pid, c.waitpid(pid, &status, 0));
    try t.expectEqual(@as(c_int, 0), status);
    try t.expect(l.allow(7, second, second, 3));
    try t.expect(!l.allow(7, second, second, 3));
}

test "without a table nothing is allowed" {
    var l: Limiter = .{};
    try std.testing.expect(!l.allow(1, 1, 1, 1));
}
