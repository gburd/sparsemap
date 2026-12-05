//! Heap accounting: every implementation allocates through malloc, and
//! while `counting` is on, every allocation and free is tallied by its
//! malloc_usable_size.  The driver turns counting on, builds an
//! implementation's maps, reads `live`, frees them and turns it off: the
//! difference is that implementation's in-memory footprint, measured the
//! same way for C, CRoaring and the Zig libraries (malloc's rounding
//! included, its per-block header not).
//!
//! The C libraries are hooked with sm_set_allocator and
//! roaring_init_memory_hook; the Zig libraries are given `allocator()`.

const std = @import("std");

/// Whether allocations are being tallied.  Only the driver's memory phase
/// sets it, and it frees everything it allocated before clearing it, so
/// no block allocated while counting is freed while not (or the reverse).
pub var counting: bool = false;
/// Bytes allocated minus bytes freed while `counting` was on.
pub var live: i64 = 0;

extern "c" fn malloc_usable_size(ptr: ?*const anyopaque) usize;

fn usable(p: ?*anyopaque) i64 {
    return @intCast(malloc_usable_size(p));
}

pub fn cMalloc(n: usize) callconv(.c) ?*anyopaque {
    const p = std.c.malloc(n);
    if (counting and p != null) live += usable(p);
    return p;
}

pub fn cCalloc(n: usize, size: usize) callconv(.c) ?*anyopaque {
    const p = std.c.calloc(n, size);
    if (counting and p != null) live += usable(p);
    return p;
}

pub fn cRealloc(old: ?*anyopaque, n: usize) callconv(.c) ?*anyopaque {
    const before: i64 = if (counting and old != null) usable(old) else 0;
    const p = std.c.realloc(old, n);
    if (counting and p != null) live += usable(p) - before;
    return p;
}

pub fn cFree(p: ?*anyopaque) callconv(.c) void {
    if (counting and p != null) live -= usable(p);
    std.c.free(p);
}

pub fn cAlignedMalloc(alignment: usize, size: usize) callconv(.c) ?*anyopaque {
    var p: ?*anyopaque = null;
    if (std.c.posix_memalign(&p, @max(alignment, @sizeOf(usize)), size) != 0) return null;
    if (counting) live += usable(p);
    return p;
}

/// std.heap.c_allocator with the same tally.
pub fn allocator() std.mem.Allocator {
    return .{ .ptr = undefined, .vtable = &vtable };
}

const vtable: std.mem.Allocator.VTable = .{
    .alloc = alloc,
    .resize = resize,
    .remap = remap,
    .free = free,
};

const base = std.heap.c_allocator;

fn alloc(_: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
    const p = base.rawAlloc(len, a, ra) orelse return null;
    if (counting) live += usable(p);
    return p;
}

fn resize(_: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
    // c_allocator resizes only within the block's usable size, so the
    // tally does not change.
    return base.rawResize(m, a, n, ra);
}

fn remap(_: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
    const before: i64 = if (counting) usable(m.ptr) else 0;
    const p = base.rawRemap(m, a, n, ra) orelse return null;
    if (counting) live += usable(p) - before;
    return p;
}

fn free(_: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
    if (counting) live -= usable(m.ptr);
    base.rawFree(m, a, ra);
}

test "allocator tallies live bytes" {
    counting = true;
    defer counting = false;
    const start = live;
    const a = allocator();
    const buf = try a.alloc(u8, 100);
    try std.testing.expect(live - start >= 100);
    a.free(buf);
    try std.testing.expectEqual(start, live);
}
