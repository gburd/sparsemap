//! Quick start: build a map, query it, combine it with another.
//! Built and run by `zig build test` in zig/interop/.

const std = @import("std");
const sparsemap = @import("sparsemap");

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(gpa_state.deinit() == .ok);
    const gpa = gpa_state.allocator();

    // A map owns its memory; release it with deinit.
    var pages = sparsemap.SparseMap.init(gpa);
    defer pages.deinit();

    // Single members, then a half-open range that becomes one run.
    _ = try pages.add(3);
    _ = try pages.add(70_000);
    try pages.addRange(1 << 40, (1 << 40) + 1_000_000);

    std.debug.assert(pages.contains(3));
    std.debug.assert(!pages.contains(4));
    std.debug.assert(pages.cardinality() == 1_000_002);

    // 2^64 - 1 is never a member, so adding it is an error.
    if (pages.add(std.math.maxInt(u64))) |_| unreachable else |err| {
        std.debug.assert(err == error.OutOfRange);
    }

    // Rank and select are inverse: the n-th member and how many lie below.
    const first_in_run = pages.select(2, true).?;
    std.debug.assert(first_in_run == 1 << 40);
    std.debug.assert(pages.rank(first_in_run) == 2);

    // Set algebra: an allocating form and an in-place form.
    var other = sparsemap.SparseMap.init(gpa);
    defer other.deinit();
    try other.addRange(0, 100);
    var both = try sparsemap.SparseMap.intersectionOf(gpa, &pages, &other);
    defer both.deinit();
    std.debug.assert(both.cardinality() == 1); // just 3
    try pages.unionWith(&other);
    std.debug.assert(pages.cardinality() == 1_000_002 + 99);

    // Iterate in order.
    var it = both.iterator();
    while (it.next()) |x| std.debug.print("member {d}\n", .{x});
}
