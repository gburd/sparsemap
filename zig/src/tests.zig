//! Tests for the sparsemap module: reference-model property tests against
//! a sorted-array oracle, edge cases, and allocation-failure checks.

const std = @import("std");
const sm = @import("sparsemap.zig");
const SparseMap = sm.SparseMap;
const testing = std.testing;
const max_u64 = std.math.maxInt(u64);

/// A simple sorted-array model of the set.
const Oracle = struct {
    items: std.ArrayList(u64) = .empty,

    fn deinit(o: *Oracle) void {
        o.items.deinit(testing.allocator);
    }

    fn find(o: *const Oracle, x: u64) struct { found: bool, pos: usize } {
        const pos = std.sort.lowerBound(u64, o.items.items, x, orderU64);
        return .{ .found = pos < o.items.items.len and o.items.items[pos] == x, .pos = pos };
    }

    fn add(o: *Oracle, x: u64) !bool {
        const f = o.find(x);
        if (f.found) return false;
        try o.items.insert(testing.allocator, f.pos, x);
        return true;
    }

    fn remove(o: *Oracle, x: u64) bool {
        const f = o.find(x);
        if (!f.found) return false;
        _ = o.items.orderedRemove(f.pos);
        return true;
    }

    fn contains(o: *const Oracle, x: u64) bool {
        return o.find(x).found;
    }
};

fn orderU64(a: u64, b: u64) std.math.Order {
    return std.math.order(a, b);
}

/// Interesting regions of the universe for random values.
const bases = [_]u64{
    0,
    2048 * 7,
    1 << 31,
    1 << 43,
    max_u64 - 4 * 2048,
};

/// A random value near one of the interesting bases, biased to window
/// edges.
fn pick(r: std.Random) u64 {
    const base = bases[r.uintLessThan(usize, bases.len)];
    const off = switch (r.uintLessThan(u8, 4)) {
        0 => r.uintLessThan(u64, 64),
        1 => r.uintLessThan(u64, 4) * 2048 + 2047 * r.uintLessThan(u64, 2),
        else => r.uintLessThan(u64, 4 * 2048),
    };
    return @min(base + off, max_u64);
}

/// Check every query the map answers against the oracle.
fn checkAgainst(m: *const SparseMap, o: *const Oracle, r: std.Random) !void {
    try testing.expect(m.validate());
    try testing.expectEqual(@as(u64, o.items.items.len), m.cardinality());
    try testing.expectEqual(o.items.items.len == 0, m.isEmpty());
    for (o.items.items) |x| try testing.expect(m.contains(x));
    for (0..64) |_| {
        const x = pick(r);
        try testing.expectEqual(o.contains(x), m.contains(x));
    }
}

test "point ops match the oracle" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const r = prng.random();
    for (0..40) |_| {
        var m = SparseMap.init(testing.allocator);
        defer m.deinit();
        var o: Oracle = .{};
        defer o.deinit();
        for (0..400) |_| {
            const x = pick(r);
            if (r.uintLessThan(u8, 3) == 0) {
                try testing.expectEqual(o.remove(x), try m.remove(x));
            } else if (x == max_u64) {
                try testing.expectError(error.OutOfRange, m.add(x));
            } else {
                try testing.expectEqual(try o.add(x), try m.add(x));
            }
        }
        try checkAgainst(&m, &o, r);
    }
}

test "dense window filling turns into runs and back" {
    var m = SparseMap.init(testing.allocator);
    defer m.deinit();
    var x: u64 = 0;
    while (x < 3 * 2048 + 5) : (x += 1) try testing.expect(try m.add(x));
    try testing.expect(m.validate());
    try testing.expectEqual(@as(usize, 1), m.entries.len);
    try testing.expectEqual(@as(u64, 3 * 2048 + 5), m.cardinality());
    try testing.expect(try m.remove(2048 + 100));
    try testing.expect(m.validate());
    try testing.expect(!m.contains(2048 + 100));
    try testing.expect(m.contains(2048 + 99) and m.contains(2048 + 101));
    try testing.expect(try m.add(2048 + 100));
    try testing.expect(m.validate());
    try testing.expectEqual(@as(usize, 1), m.entries.len);
}

test "maxInt(u64) is never a member" {
    var m = SparseMap.init(testing.allocator);
    defer m.deinit();
    try testing.expectError(error.OutOfRange, m.add(max_u64));
    try testing.expect(!m.contains(max_u64));
    try testing.expect(try m.add(max_u64 - 1));
    try testing.expect(m.contains(max_u64 - 1));
    try testing.expect(!m.contains(max_u64));
    try testing.expect(!try m.remove(max_u64));
    try testing.expect(m.validate());
}

fn pointOpsAlloc(gpa: std.mem.Allocator) !void {
    var m = SparseMap.init(gpa);
    defer m.deinit();
    var x: u64 = 0;
    while (x < 2048 + 10) : (x += 3) _ = try m.add(x);
    x = 0;
    while (x < 4100) : (x += 1) _ = try m.add(x);
    _ = try m.remove(2049);
    _ = try m.add(1 << 40);
    if (!m.validate()) return error.TestUnexpectedResult;
}

test "point ops survive every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, pointOpsAlloc, .{});
}
