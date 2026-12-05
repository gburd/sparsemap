//! Minimal repros for the findings in REVIEW.md.  Each case is a few lines
//! against zroar's public API; run one with
//!
//!     zroar-repro <case>
//!
//! and compare its output with what REVIEW.md says.  Cases that end in a
//! safety-checked panic in ReleaseSafe are built ReleaseFast as well, to
//! show what a production build does with the same input.

const std = @import("std");
const zroar = @import("zroar");

const Bitmap = zroar.Bitmap;

const Case = enum {
    /// set() fails with OutOfMemory while growing the keys node: the key is
    /// already inserted, so the node is left full, which the next insert of
    /// a new key relies on never happening.
    oom_node_full,
    /// set() fails with OutOfMemory while growing a full array container:
    /// the value is already in the container, which is left with no free
    /// slot, so the next insert into it writes past its end.
    oom_array_full,
    /// A buffer whose keys node claims more keys than the buffer holds is
    /// accepted by fromBuffer; the first read walks off the end.
    hostile_num_keys,
    /// A buffer with a zero-size container makes cleanup loop forever.
    hostile_zero_size,
    /// A truncated buffer (shorter than min_buffer_bytes) opens as an empty
    /// bitmap with no error.
    truncated_is_empty,
    /// A buffer cut to half its length (keys node intact, containers cut
    /// off) is accepted; reads run past its end.
    truncated_half,
    /// `remove` on a bitmap opened with `.borrow` asserts ownership but
    /// does not copy out, so in ReleaseFast it writes into the caller's
    /// buffer.
    borrow_remove_writes,
    /// Two bitmaps holding the same set compact to different bytes.
    compact_not_canonical,
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) {
        std.debug.print("usage: zroar-repro <case>; cases:", .{});
        for (std.enums.values(Case)) |c| std.debug.print(" {s}", .{@tagName(c)});
        std.debug.print("\n", .{});
        return error.BadArguments;
    }
    const case = std.meta.stringToEnum(Case, args[1]) orelse return error.BadArguments;
    const gpa = std.heap.c_allocator;
    switch (case) {
        .oom_node_full => try oomNodeFull(gpa),
        .oom_array_full => try oomArrayFull(gpa),
        .hostile_num_keys => try hostileNumKeys(gpa),
        .hostile_zero_size => try hostileZeroSize(gpa),
        .truncated_is_empty => try truncatedIsEmpty(gpa),
        .truncated_half => try truncatedHalf(gpa),
        .borrow_remove_writes => try borrowRemoveWrites(gpa),
        .compact_not_canonical => try compactNotCanonical(gpa),
    }
}

/// Fails every allocation once `armed`, and every remap (so growth must
/// allocate, which is the path a realloc failure takes).
const Flaky = struct {
    armed: bool = false,
    fails: usize = 0,

    fn allocator(self: *Flaky) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Flaky = @ptrCast(@alignCast(ctx));
        if (self.armed) {
            self.fails += 1;
            return null;
        }
        return std.heap.c_allocator.rawAlloc(len, a, ra);
    }

    fn free(_: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        std.heap.c_allocator.rawFree(m, a, ra);
    }
};

/// A fresh bitmap holds key 0 and has room for two keys; inserting a value
/// under a second high48 key fills the node, and `setKey` then grows it,
/// which needs a bigger buffer.  The key is written into the node before
/// the growth is attempted, so when the allocation fails the node stays
/// full.  Every later insert of a new key relies on the node never being
/// full on entry.
fn oomNodeFull(gpa: std.mem.Allocator) !void {
    _ = gpa;
    var flaky: Flaky = .{};
    var bm = try Bitmap.init(flaky.allocator());
    defer bm.deinit();
    _ = try bm.set(5);
    // Room for the new container, so only the node growth can fail.
    try bm.ensureOwned();
    var k: u64 = 1;
    while (true) : (k += 1) {
        const x = k << 16;
        flaky.armed = !bm.keys().isFull() and bm.keys().numKeys() + 1 == bm.keys().maxKeys() and
            bm.cap - bm.data.len >= 8;
        const r = bm.set(x);
        const was_armed = flaky.armed;
        flaky.armed = false;
        if (r) |_| {
            continue;
        } else |err| {
            if (!was_armed) return err;
            std.debug.print(
                "set(0x{x}) -> {s}; contains(0x{x}) = {}; keys node full: numKeys {d}, maxKeys {d}\n",
                .{ x, @errorName(err), x, bm.contains(x), bm.keys().numKeys(), bm.keys().maxKeys() },
            );
            break;
        }
    }
    std.debug.print("allocator healthy again; set(0x{x}) (a new key) ...\n", .{(k + 1) << 16});
    _ = try bm.set((k + 1) << 16);
    std.debug.print("returned; contains(5) = {} (want true), cardinality = {d} (want {d})\n", .{
        bm.contains(5), bm.getCardinality(), k + 2,
    });
}

/// Key 0's container starts at 8 u16s, room for 4 values with the free
/// slot.  The fourth value fills it, and `set` then grows it, which needs a
/// bigger buffer.  The value is already in the container, so when the
/// allocation fails the container is left full; the next insert into it
/// writes one u16 past the end of the container (here, of the buffer).
fn oomArrayFull(gpa: std.mem.Allocator) !void {
    _ = gpa;
    var flaky: Flaky = .{};
    var bm = try Bitmap.init(flaky.allocator());
    defer bm.deinit();
    for ([_]u64{ 0, 1, 2 }) |v| _ = try bm.set(v);
    flaky.armed = true;
    const r = bm.set(3);
    flaky.armed = false;
    std.debug.print("set(3) -> {any}; contains(3) = {}; buffer {d} of {d} u16s used\n", .{
        r, bm.contains(3), bm.data.len, bm.cap,
    });
    std.debug.print("allocator healthy again; set(4) ...\n", .{});
    _ = try bm.set(4);
    std.debug.print("returned; cardinality = {d} (want 5)\n", .{bm.getCardinality()});
}

/// A valid one-value buffer with the keys node's key count raised to 1000:
/// fromBuffer accepts it (only the version is checked) and the first read
/// walks past the end of the node and the buffer.
fn hostileNumKeys(gpa: std.mem.Allocator) !void {
    var bm = try Bitmap.init(gpa);
    defer bm.deinit();
    _ = try bm.set(7);
    const buf = try bm.toBufferCopy(gpa);
    defer gpa.free(buf);
    std.mem.writeInt(u64, buf[8..16], 1000, .little);
    const h = try Bitmap.fromBuffer(gpa, buf, .borrow);
    std.debug.print("fromBuffer accepted a {d}-byte buffer claiming 1000 keys; getCardinality() ...\n", .{buf.len});
    std.debug.print("getCardinality() = {d}\n", .{h.getCardinality()});
}

/// A valid buffer whose second container's size header is set to 0:
/// fromBuffer accepts it, and `cleanup` never advances past it.
fn hostileZeroSize(gpa: std.mem.Allocator) !void {
    var bm = try Bitmap.init(gpa);
    defer bm.deinit();
    _ = try bm.set(7);
    _ = try bm.set(1 << 16);
    try bm.compact();
    // Handed to the corrupted bitmap with .own, which frees it.
    const buf = try bm.toBufferCopy(gpa);
    const probe = try Bitmap.fromBuffer(gpa, buf, .borrow);
    const off = probe.keys().val(1);
    const words: []align(8) u16 = @as([*]align(8) u16, @ptrCast(buf.ptr))[0 .. buf.len / 2];
    words[off] = 0;
    var h = try Bitmap.fromBuffer(gpa, buf, .own);
    defer h.deinit();
    std.debug.print("fromBuffer accepted it; cleanup() ...\n", .{});
    h.cleanup();
    std.debug.print("cleanup returned\n", .{});
}

/// A buffer cut short (here: the first 40 bytes of a valid 1000-value
/// buffer) opens without an error as an empty bitmap.
fn truncatedIsEmpty(gpa: std.mem.Allocator) !void {
    var bm = try Bitmap.init(gpa);
    defer bm.deinit();
    for (0..1000) |i| _ = try bm.set(i * 3);
    try bm.compact();
    const buf = try bm.toBufferCopy(gpa);
    defer gpa.free(buf);
    for ([_]usize{ 0, 2, 40, 47 }) |n| {
        var h = try Bitmap.fromBuffer(gpa, buf[0..n], .borrow);
        defer h.deinit();
        std.debug.print("fromBuffer(first {d} of {d} bytes) -> ok, cardinality {d}\n", .{ n, buf.len, h.getCardinality() });
    }
}

/// A 1000-value buffer cut to half its length: fromBuffer accepts it (it is
/// longer than min_buffer_bytes and carries the version) and reads go past
/// the end of the slice.
fn truncatedHalf(gpa: std.mem.Allocator) !void {
    var bm = try Bitmap.init(gpa);
    defer bm.deinit();
    for (0..1000) |i| _ = try bm.set(i << 16);
    try bm.compact();
    const buf = try bm.toBufferCopy(gpa);
    defer gpa.free(buf);
    const half = buf[0 .. buf.len / 2 / 8 * 8];
    const h = try Bitmap.fromBuffer(gpa, half, .borrow);
    std.debug.print("fromBuffer(first {d} of {d} bytes) -> ok; getCardinality() ...\n", .{ half.len, buf.len });
    std.debug.print("getCardinality() = {d} (the full buffer holds 1000)\n", .{h.getCardinality()});
}

/// Opens a buffer with `.borrow`, removes a member without calling
/// `ensureOwned` first, and compares the caller's buffer with a copy taken
/// before.
fn borrowRemoveWrites(gpa: std.mem.Allocator) !void {
    var bm = try Bitmap.init(gpa);
    defer bm.deinit();
    for ([_]u64{ 1, 2, 3 }) |v| _ = try bm.set(v);
    try bm.compact();
    const buf = try bm.toBufferCopy(gpa);
    defer gpa.free(buf);
    const before = try gpa.dupe(u8, buf);
    defer gpa.free(before);
    var h = try Bitmap.fromBuffer(gpa, buf, .borrow);
    std.debug.print("borrowed; remove(2) ...\n", .{});
    const removed = h.remove(2);
    std.debug.print("remove(2) = {}; caller's buffer unchanged: {}\n", .{ removed, std.mem.eql(u8, before, buf) });
}

/// The set {1<<16, 2<<16, 3<<16} built in ascending order and in the order
/// 3<<16, 1<<16, 2<<16.  New containers are appended, so the second bitmap
/// holds key 3<<16's container before key 1<<16's.  No container moved, so
/// there are no dead slots, every container is already at its compact size
/// (8 u16s) and the keys node (48 u16s, room for 5 keys) is exactly the node
/// `compact` would size for 4 keys.  After `clone` (capacity == length)
/// `compact` sees nothing to reclaim, only zeroes the slack and keeps the
/// layout, so the offsets in the keys node differ.  DESIGN.md: "equal sets
/// compact to identical bytes".
fn compactNotCanonical(gpa: std.mem.Allocator) !void {
    const orders = [_][]const u64{
        &.{ 1 << 16, 2 << 16, 3 << 16 },
        &.{ 3 << 16, 1 << 16, 2 << 16 },
    };
    var keep: [2]Bitmap = undefined;
    for (orders, 0..) |order, i| {
        var bm = try Bitmap.init(gpa);
        defer bm.deinit();
        for (order) |v| _ = try bm.set(v);
        keep[i] = try bm.clone();
        try keep[i].compact();
    }
    defer for (&keep) |*k| k.deinit();
    const x = keep[0].toBuffer();
    const y = keep[1].toBuffer();
    std.debug.print("compacted sizes {d} and {d}; offset of key 1<<16: {d} and {d}; identical bytes: {}\n", .{
        x.len, y.len, keep[0].keys().val(1), keep[1].keys().val(1), std.mem.eql(u8, x, y),
    });
}
