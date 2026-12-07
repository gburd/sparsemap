//! Tests that pin bugs in the C library itself (wpx/BUGS.md C1 and C2).
//!
//! The C library is the reference for the Zig port, so a C bug changes
//! what the harness can trust.  Each test here states the C contract and
//! fails while the bug is present.  `zig build c-bugs` runs them; they
//! are not part of `zig build test`, which stays green on a correct Zig
//! port.  When a test here starts passing, the C bug is fixed and the
//! matching workaround in the harness can go.

const std = @import("std");
const testing = std.testing;
const cmap = @import("cmap.zig");
const c = cmap.c;

const enospc: c_int = @intFromEnum(std.posix.E.NOSPC);

fn errno() c_int {
    return std.c._errno().*;
}

/// One sm_split with `spare` bytes of room in the source buffer, into an
/// empty destination of `dest_cap` bytes.  Checks the sm.h contract:
/// either the split happens completely, or SM_IDX_MAX with ENOSPC and
/// neither map changed.
fn expectSplitAtomic(lo: u64, hi: u64, at: u64, spare: usize, dest_cap: usize) !void {
    const m0 = c.sm_create(1 << 20) orelse return error.OutOfMemory;
    var m = m0;
    defer c.sm_free(m);
    try testing.expect(c.sm_add_range(m, lo, hi));
    m = c.sm_set_data_size(m, null, c.sm_get_size(m) + spare) orelse return error.OutOfMemory;
    const o = c.sm_create(dest_cap) orelse return error.OutOfMemory;
    defer c.sm_free(o);
    const card = c.sm_cardinality(m);
    const cut = if (at == cmap.idx_max) lo + (hi - lo) / 2 else at;
    std.c._errno().* = 0;
    const r = c.sm_split(m, at, o);
    const e = errno();
    const lc = c.sm_cardinality(m);
    const hc = c.sm_cardinality(o);
    if (r == cmap.idx_max) {
        // A failure must leave both maps as they were.
        testing.expectEqual(enospc, e) catch |x| return x;
        if (lc != card or hc != 0) {
            std.debug.print("split [{d}, {d}) at {d}, spare {d}, dest {d}: reported ENOSPC but moved {d} members\n", .{ lo, hi, at, spare, dest_cap, hc });
            return error.TestUnexpectedResult;
        }
        return;
    }
    // A success must move exactly the members >= the cut, and leave errno
    // alone.
    if (e == enospc or lc != cut - lo or hc != hi - cut) {
        std.debug.print("split [{d}, {d}) at {d}, spare {d}, dest {d}: returned {d} errno {d}, kept {d} (want {d}), moved {d} (want {d})\n", .{ lo, hi, at, spare, dest_cap, r, e, lc, cut - lo, hc, hi - cut });
        return error.TestUnexpectedResult;
    }
}

test "C2: sm_split inside a run either splits or fails cleanly (short source)" {
    var k: usize = 0;
    while (k <= 128) : (k += 8) {
        try expectSplitAtomic(0, 10000, 4097, k, 1 << 16);
    }
}

test "C2: sm_split inside a run either splits or fails cleanly (short destination)" {
    const lo: u64 = (1 << 32) + 6145;
    try expectSplitAtomic(lo, lo + (1 << 43), cmap.idx_max, 1 << 20, 1024);
}

test "C1: sm_rank agrees with sm_contains on every stream sm_deserialize accepts" {
    // One sparse chunk at 0: slot 0 flag 01 (NONE), slot 1 flag 11 (ONES).
    var buf: [40]u8 = undefined;
    @memcpy(buf[0..8], &[_]u8{ 0x73, 0x6d, 0x31, 0x30, 2, 1, 0, 0 });
    std.mem.writeInt(u64, buf[8..16], 0, .little);
    std.mem.writeInt(u64, buf[16..24], 1, .little);
    std.mem.writeInt(u64, buf[24..32], 0, .little);
    std.mem.writeInt(u64, buf[32..40], 0b1101, .little);
    const m = c.sm_deserialize(&buf, buf.len) orelse return; // rejecting it is also a fix
    defer c.sm_free(m);
    var members: u64 = 0;
    for (0..128) |x| members += @intFromBool(c.sm_contains(m, x, null));
    try testing.expectEqual(@as(u64, 64), members);
    // Members per sm_contains are 64..127, so [64, 127] holds all 64.
    try testing.expectEqual(@as(usize, 64), cmap.CMap.rankRange(.{ .p = m }, 64, 127, true));
}
