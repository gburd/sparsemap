//! Tests for the sparsemap module: reference-model property tests against
//! a sorted-array oracle, edge cases, and allocation-failure checks.

const std = @import("std");
const sm = @import("sparsemap.zig");
const SparseMap = sm.SparseMap;
const testing = std.testing;
const max_u64 = std.math.maxInt(u64);

/// The reference model: a sorted list of disjoint, non-adjacent half-open
/// intervals.  Slow but obviously correct, and it holds runs of 2^43 bits
/// as easily as single members.
const Oracle = struct {
    iv: std.ArrayList([2]u64) = .empty,

    fn deinit(o: *Oracle) void {
        o.iv.deinit(testing.allocator);
    }

    fn contains(o: *const Oracle, x: u64) bool {
        for (o.iv.items) |v| {
            if (x < v[0]) return false;
            if (x < v[1]) return true;
        }
        return false;
    }

    fn cardinality(o: *const Oracle) u64 {
        var n: u64 = 0;
        for (o.iv.items) |v| n += v[1] - v[0];
        return n;
    }

    /// Replace the set by `set op [lo, hi)`, lo < hi.
    fn apply(o: *Oracle, lo: u64, hi: u64, op: sm.Op) !void {
        var cuts: std.ArrayList(u64) = .empty;
        defer cuts.deinit(testing.allocator);
        try cuts.appendSlice(testing.allocator, &.{ 0, lo, hi, max_u64 });
        for (o.iv.items) |v| try cuts.appendSlice(testing.allocator, &v);
        std.mem.sort(u64, cuts.items, {}, std.sort.asc(u64));
        var out: std.ArrayList([2]u64) = .empty;
        errdefer out.deinit(testing.allocator);
        var i: usize = 0;
        while (i + 1 < cuts.items.len) : (i += 1) {
            const p = cuts.items[i];
            const q = cuts.items[i + 1];
            if (p == q) continue;
            const a = o.contains(p);
            const b = p >= lo and p < hi;
            const in = switch (op) {
                .@"and" => a and b,
                .@"or" => a or b,
                .andnot => a and !b,
                .xor => a != b,
            };
            if (!in) continue;
            if (out.items.len > 0 and out.items[out.items.len - 1][1] == p) {
                out.items[out.items.len - 1][1] = q;
            } else try out.append(testing.allocator, .{ p, q });
        }
        o.iv.deinit(testing.allocator);
        o.iv = out;
    }

    fn add(o: *Oracle, x: u64) !bool {
        if (o.contains(x)) return false;
        try o.apply(x, x + 1, .@"or");
        return true;
    }

    fn remove(o: *Oracle, x: u64) !bool {
        if (!o.contains(x)) return false;
        try o.apply(x, x + 1, .andnot);
        return true;
    }
};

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
    try testing.expectEqual(o.cardinality(), m.cardinality());
    try testing.expectEqual(o.iv.items.len == 0, m.isEmpty());
    for (o.iv.items) |v| {
        for ([_]u64{ v[0], v[1] - 1, v[0] + (v[1] - v[0]) / 2 }) |x| try testing.expect(m.contains(x));
        if (v[0] > 0) try testing.expect(!m.contains(v[0] - 1));
        try testing.expect(!m.contains(v[1]));
    }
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
                try testing.expectEqual(try o.remove(x), try m.remove(x));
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

/// A random half-open range [lo, hi) of a random shape: tiny, window-sized,
/// 2^31-bit, or 2^43-bit, near an interesting base.
fn pickRange(r: std.Random) [2]u64 {
    const lo = pick(r);
    const len: u64 = switch (r.uintLessThan(u8, 6)) {
        0 => 1 + r.uintLessThan(u64, 70),
        1 => 2048 * (1 + r.uintLessThan(u64, 3)),
        2 => 1 + r.uintLessThan(u64, 3 * 2048),
        3 => (1 << 31) + r.uintLessThan(u64, 4096),
        4 => (1 << 43) + r.uintLessThan(u64, 2) * 2048,
        else => r.uintLessThan(u64, 8),
    };
    return .{ lo, lo +| len };
}

/// Apply one random mutation to both the map and the oracle.
fn randomOp(m: *SparseMap, o: *Oracle, r: std.Random) !void {
    switch (r.uintLessThan(u8, 6)) {
        0, 1 => {
            const x = pick(r);
            if (x == max_u64) {
                try testing.expectError(error.OutOfRange, m.add(x));
            } else try testing.expectEqual(try o.add(x), try m.add(x));
        },
        2 => {
            const x = pick(r);
            try testing.expectEqual(try o.remove(x), try m.remove(x));
        },
        3 => {
            const g = pickRange(r);
            try m.addRange(g[0], g[1]);
            if (g[0] < g[1]) try o.apply(g[0], g[1], .@"or");
        },
        4 => {
            const g = pickRange(r);
            try m.removeRange(g[0], g[1]);
            if (g[0] < g[1]) try o.apply(g[0], g[1], .andnot);
        },
        else => {
            const g = pickRange(r);
            try m.flipRange(g[0], g[1]);
            if (g[0] < g[1]) try o.apply(g[0], g[1], .xor);
        },
    }
}

test "ranges and point ops match the oracle" {
    var prng = std.Random.DefaultPrng.init(0x7a11);
    const r = prng.random();
    for (0..60) |_| {
        var m = SparseMap.init(testing.allocator);
        defer m.deinit();
        var o: Oracle = .{};
        defer o.deinit();
        for (0..120) |_| {
            try randomOp(&m, &o, r);
            try testing.expect(m.validate());
        }
        try checkAgainst(&m, &o, r);
    }
}

test "huge runs keep exact u64 lengths" {
    var m = SparseMap.init(testing.allocator);
    defer m.deinit();
    try m.addRange(0, 1 << 43);
    try m.addRange(1 << 43, 1 << 44);
    try testing.expect(m.validate());
    try testing.expectEqual(@as(u64, 1 << 44), m.cardinality());
    try testing.expectEqual(@as(usize, 1), m.entries.len);
    try testing.expect(m.contains((1 << 44) - 1) and !m.contains(1 << 44));
    try m.addRange(0, max_u64);
    try testing.expectEqual(max_u64, m.cardinality());
    try testing.expect(m.contains(max_u64 - 1) and !m.contains(max_u64));
    try testing.expect(m.validate());
    try testing.expect(try m.remove(12345));
    try testing.expectEqual(max_u64 - 1, m.cardinality());
    try m.removeRange(0, max_u64);
    try testing.expect(m.isEmpty() and m.validate());
}

fn rangeOpsAlloc(gpa: std.mem.Allocator) !void {
    var m = SparseMap.init(gpa);
    defer m.deinit();
    try m.addRange(100, 9000);
    try m.flipRange(50, 3000);
    try m.removeRange(4000, 4100);
    try m.addRange(1 << 40, (1 << 40) + 5000);
    try m.removeRange(0, 1 << 41);
    if (!m.validate() or !m.isEmpty()) return error.TestUnexpectedResult;
}

test "range ops survive every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, rangeOpsAlloc, .{});
}

/// Build a random map and its oracle.
fn randomMap(m: *SparseMap, o: *Oracle, r: std.Random, ops: usize) !void {
    for (0..ops) |_| try randomOp(m, o, r);
}

test "set ops and fused cardinalities match the oracle" {
    var prng = std.Random.DefaultPrng.init(0x5e7);
    const r = prng.random();
    const ops = [_]sm.Op{ .@"and", .@"or", .andnot, .xor };
    for (0..40) |_| {
        var a = SparseMap.init(testing.allocator);
        defer a.deinit();
        var b = SparseMap.init(testing.allocator);
        defer b.deinit();
        var oa: Oracle = .{};
        defer oa.deinit();
        var ob: Oracle = .{};
        defer ob.deinit();
        try randomMap(&a, &oa, r, r.uintLessThan(usize, 40));
        try randomMap(&b, &ob, r, r.uintLessThan(usize, 40));
        for (ops) |op| {
            // The oracle result: oa op ob, one interval of ob at a time is
            // not enough for AND, so rebuild it from the cut points.
            var want: Oracle = .{};
            defer want.deinit();
            try oracleCombine(&want, &oa, &ob, op);
            var got = try SparseMap.combine(testing.allocator, &a, &b, op);
            defer got.deinit();
            try checkAgainst(&got, &want, r);
            const card = want.cardinality();
            switch (op) {
                .@"and" => try testing.expectEqual(card, SparseMap.intersectionCardinality(&a, &b)),
                .@"or" => try testing.expectEqual(card, SparseMap.unionCardinality(&a, &b)),
                .andnot => try testing.expectEqual(card, SparseMap.differenceCardinality(&a, &b)),
                .xor => try testing.expectEqual(card, SparseMap.xorCardinality(&a, &b)),
            }
            var inplace = try a.clone(testing.allocator);
            defer inplace.deinit();
            switch (op) {
                .@"and" => try inplace.intersectWith(&b),
                .@"or" => try inplace.unionWith(&b),
                .andnot => try inplace.differenceWith(&b),
                .xor => try inplace.symmetricDifferenceWith(&b),
            }
            try testing.expect(inplace.equals(&got));
        }
        const inter = SparseMap.intersectionCardinality(&a, &b);
        try testing.expectEqual(inter != 0, SparseMap.intersects(&a, &b));
        try testing.expectEqual(inter == a.cardinality(), SparseMap.isSubset(&a, &b));
        try testing.expect(SparseMap.isSubset(&a, &a));
        try testing.expect(a.equals(&a));
        try testing.expectEqual(oracleEq(&oa, &ob), a.equals(&b));
    }
}

test "in-place set ops with self as the other operand" {
    var m = SparseMap.init(testing.allocator);
    defer m.deinit();
    try m.addRange(10, 5000);
    _ = try m.add(1 << 50);
    try m.unionWith(&m);
    try testing.expectEqual(@as(u64, 4991), m.cardinality());
    try m.intersectWith(&m);
    try testing.expectEqual(@as(u64, 4991), m.cardinality());
    try m.symmetricDifferenceWith(&m);
    try testing.expect(m.isEmpty() and m.validate());
}

fn oracleEq(a: *const Oracle, b: *const Oracle) bool {
    if (a.iv.items.len != b.iv.items.len) return false;
    for (a.iv.items, b.iv.items) |x, y| if (x[0] != y[0] or x[1] != y[1]) return false;
    return true;
}

/// want = a op b, computed interval by interval through Oracle.apply.
fn oracleCombine(want: *Oracle, a: *const Oracle, b: *const Oracle, op: sm.Op) !void {
    for (a.iv.items) |v| try want.apply(v[0], v[1], .@"or");
    switch (op) {
        .@"or", .andnot, .xor => for (b.iv.items) |v| try want.apply(v[0], v[1], op),
        .@"and" => {
            var nb: Oracle = .{};
            defer nb.deinit();
            // a AND b = a ANDNOT (complement of b).
            try nb.apply(0, max_u64, .@"or");
            for (b.iv.items) |v| try nb.apply(v[0], v[1], .andnot);
            for (nb.iv.items) |v| try want.apply(v[0], v[1], .andnot);
        },
    }
}

fn setOpsAlloc(gpa: std.mem.Allocator) !void {
    var a = SparseMap.init(gpa);
    defer a.deinit();
    var b = SparseMap.init(gpa);
    defer b.deinit();
    try a.addRange(0, 10000);
    _ = try a.add(1 << 44);
    try b.addRange(5000, 1 << 33);
    _ = try b.add(7);
    _ = try b.remove(6000);
    for ([_]sm.Op{ .@"and", .@"or", .andnot, .xor }) |op| {
        var r = try SparseMap.combine(gpa, &a, &b, op);
        r.deinit();
    }
    var c = try a.clone(gpa);
    defer c.deinit();
    try c.unionWith(&b);
    try c.intersectWith(&a);
    try c.symmetricDifferenceWith(&b);
    try c.differenceWith(&a);
    if (!c.validate()) return error.TestUnexpectedResult;
}

test "set ops survive every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, setOpsAlloc, .{});
}
