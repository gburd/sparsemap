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

    fn rank(o: *const Oracle, x: u64) u64 {
        var n: u64 = 0;
        for (o.iv.items) |v| {
            if (x <= v[0]) break;
            n += @min(x, v[1]) - v[0];
        }
        return n;
    }

    fn select1(o: *const Oracle, n: u64) ?u64 {
        var left = n;
        for (o.iv.items) |v| {
            if (left < v[1] - v[0]) return v[0] + left;
            left -= v[1] - v[0];
        }
        return null;
    }

    fn select0(o: *const Oracle, n: u64) ?u64 {
        var left = n;
        var gap_lo: u64 = 0;
        for (o.iv.items) |v| {
            if (left < v[0] - gap_lo) return gap_lo + left;
            left -= v[0] - gap_lo;
            gap_lo = v[1];
        }
        // The last gap is [gap_lo, 2^64 - 1).
        if (left < max_u64 - gap_lo) return gap_lo + left;
        return null;
    }

    fn next(o: *const Oracle, x: u64) ?u64 {
        for (o.iv.items) |v| if (v[1] > x) return @max(x, v[0]);
        return null;
    }

    fn prev(o: *const Oracle, x: u64) ?u64 {
        var i = o.iv.items.len;
        while (i > 0) {
            i -= 1;
            const v = o.iv.items[i];
            if (v[0] <= x) return @min(x, v[1] - 1);
        }
        return null;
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
    try checkQueries(m, o, r);
}

/// Check rank, select, next/prev, min/max and both iterators.
fn checkQueries(m: *const SparseMap, o: *const Oracle, r: std.Random) !void {
    const n = o.iv.items.len;
    try testing.expectEqual(if (n == 0) null else o.iv.items[0][0], m.minimum());
    try testing.expectEqual(if (n == 0) null else o.iv.items[n - 1][1] - 1, m.maximum());
    var probes: [72]u64 = undefined;
    for (probes[0..64]) |*x| x.* = pick(r);
    probes[64] = 0;
    probes[65] = max_u64;
    probes[66] = max_u64 - 1;
    for (probes[67..]) |*x| x.* = if (n == 0) 0 else o.iv.items[r.uintLessThan(usize, n)][r.uintLessThan(usize, 2)];
    for (probes) |x| {
        try testing.expectEqual(o.rank(x), m.rank(x));
        try testing.expectEqual(o.next(x), m.nextMember(x));
        try testing.expectEqual(o.prev(x), m.prevMember(x));
        const y = x +| r.uintLessThan(u64, 5000);
        const set = o.rank(y) - o.rank(x) + @intFromBool(o.contains(y));
        try testing.expectEqual(set, m.rankRange(x, y, true));
        try testing.expectEqual((y - x + 1) - set, m.rankRange(x, y, false));
    }
    const card = o.cardinality();
    var ks: [70]u64 = undefined;
    for (ks[0..64]) |*k| k.* = if (card == 0) r.int(u64) else r.uintLessThan(u64, card);
    ks[64] = 0;
    ks[65] = card;
    ks[66] = card -| 1;
    ks[67] = max_u64;
    ks[68] = max_u64 - 1 - card;
    ks[69] = max_u64 - 2 - card;
    for (ks) |k| {
        try testing.expectEqual(o.select1(k), m.select(k, true));
        try testing.expectEqual(o.select0(k), m.select(k, false));
    }
    // The first and last few thousand members through both iterators.
    var it = m.iterator();
    var x: ?u64 = o.next(0);
    for (0..3000) |_| {
        try testing.expectEqual(x, it.next());
        x = if (x) |v| (if (v == max_u64 - 1) null else o.next(v + 1)) else null;
    }
    var rit = m.reverseIterator();
    x = o.prev(max_u64);
    for (0..3000) |_| {
        try testing.expectEqual(x, rit.next());
        x = if (x) |v| (if (v == 0) null else o.prev(v - 1)) else null;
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

test "iterators and toArray visit every member once" {
    var prng = std.Random.DefaultPrng.init(0x17e7);
    const r = prng.random();
    for (0..30) |_| {
        var m = SparseMap.init(testing.allocator);
        defer m.deinit();
        var o: Oracle = .{};
        defer o.deinit();
        for (0..60) |_| {
            switch (r.uintLessThan(u8, 3)) {
                0 => {
                    const lo = pick(r);
                    const hi = lo +| r.uintLessThan(u64, 5000);
                    try m.addRange(lo, hi);
                    if (lo < hi) try o.apply(lo, hi, .@"or");
                },
                else => {
                    const x = @min(pick(r), max_u64 - 1);
                    try testing.expectEqual(try o.add(x), try m.add(x));
                },
            }
        }
        const all = try m.toArray(testing.allocator);
        defer testing.allocator.free(all);
        try testing.expectEqual(m.cardinality(), all.len);
        var it = m.iterator();
        for (all, 0..) |v, i| {
            try testing.expectEqual(v, it.next().?);
            if (i > 0) try testing.expect(all[i - 1] < v);
            try testing.expectEqual(@as(u64, i), m.rank(v));
            try testing.expectEqual(v, m.select(i, true).?);
        }
        try testing.expectEqual(@as(?u64, null), it.next());
        var rit = m.reverseIterator();
        var i = all.len;
        while (i > 0) {
            i -= 1;
            try testing.expectEqual(all[i], rit.next().?);
        }
        try testing.expectEqual(@as(?u64, null), rit.next());
        var ranks: [16]u64 = undefined;
        var got: [16]u64 = undefined;
        var sel: [16]?u64 = undefined;
        for (&ranks) |*q| q.* = pick(r);
        m.rankMany(&ranks, &got);
        for (ranks, got) |q, g| try testing.expectEqual(o.rank(q), g);
        for (&ranks) |*q| q.* = r.uintLessThan(u64, m.cardinality() + 2);
        m.selectMany(&ranks, &sel);
        for (ranks, sel) |q, g| try testing.expectEqual(o.select1(q), g);
    }
}

test "select0 on the empty map and around the top of the universe" {
    var m = SparseMap.init(testing.allocator);
    defer m.deinit();
    try testing.expectEqual(@as(?u64, 0), m.select(0, false));
    try testing.expectEqual(@as(?u64, max_u64 - 1), m.select(max_u64 - 1, false));
    try testing.expectEqual(@as(?u64, null), m.select(max_u64, false));
    try testing.expectEqual(@as(?u64, null), m.select(0, true));
    try testing.expectEqual(@as(?u64, null), m.minimum());
    try testing.expectEqual(@as(u64, 0), m.rank(max_u64));
    _ = try m.add(max_u64 - 1);
    _ = try m.add(0);
    try testing.expectEqual(@as(?u64, 1), m.select(0, false));
    try testing.expectEqual(@as(?u64, max_u64 - 2), m.select(max_u64 - 3, false));
    try testing.expectEqual(@as(?u64, null), m.select(max_u64 - 2, false));
    try testing.expectEqual(@as(?u64, max_u64 - 1), m.maximum());
    try testing.expectEqual(@as(u64, 2), m.rankRange(0, max_u64, true));
    try testing.expectEqual(max_u64 - 2, m.rankRange(0, max_u64, false));
    try testing.expectEqual(@as(?u64, max_u64 - 1), m.prevMember(max_u64));
    try testing.expectEqual(@as(?u64, null), m.nextMember(max_u64));
}

// ---- Serialization: round trips, hostile buffers, the other byte order.

const window = sm.window_bits;
const rle_tag: u64 = 0x4000_0000_0000_0000;

fn header(list: *std.ArrayList(u8), count: u64) !void {
    try list.appendSlice(testing.allocator, &.{ 0x73, 0x6d, 0x31, 0x30, 2, 1, 0, 0 });
    try putWord(list, 0);
    try putWord(list, count);
}

fn putWord(list: *std.ArrayList(u8), w: u64) !void {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, w, .little);
    try list.appendSlice(testing.allocator, &b);
}

fn chunk(list: *std.ArrayList(u8), start: u64, desc: u64) !void {
    try putWord(list, start);
    try putWord(list, desc);
}

fn rleDesc(cap: u64, len: u64) u64 {
    return rle_tag | (cap & 0x7FFF_FFFF) << 31 | (len & 0x7FFF_FFFF);
}

const sparse_all_ones: u64 = max_u64;

fn decode(bytes: []const u8) sm.DecodeError!SparseMap {
    return SparseMap.deserialize(testing.allocator, bytes);
}

/// Decode `bytes`; it must be rejected with `want`.
fn expectReject(bytes: []const u8, want: sm.DecodeError) !void {
    try testing.expectError(want, decode(bytes));
}

/// Rewrite a little-endian stream as a big-endian writer emits it.
fn toBigEndian(le: []const u8) ![]u8 {
    const be = try testing.allocator.dupe(u8, le);
    std.mem.reverse(u8, be[0..4]);
    be[5] &= ~@as(u8, 1);
    var i: usize = 8;
    while (i + 8 <= be.len) : (i += 8) std.mem.reverse(u8, be[i..][0..8]);
    return be;
}

fn roundTrip(m: *const SparseMap) !void {
    const bytes = try m.serialize(testing.allocator);
    defer testing.allocator.free(bytes);
    try testing.expectEqual(m.serializedSize(), bytes.len);
    var back = try decode(bytes);
    defer back.deinit();
    try testing.expect(back.validate());
    try testing.expect(back.equals(m));
    const be = try toBigEndian(bytes);
    defer testing.allocator.free(be);
    var back_be = try decode(be);
    defer back_be.deinit();
    try testing.expect(back_be.equals(m));
}

test "serialize round trips random maps in both byte orders" {
    var prng = std.Random.DefaultPrng.init(0x5e71a1);
    const r = prng.random();
    for (0..60) |_| {
        var m = SparseMap.init(testing.allocator);
        defer m.deinit();
        var o: Oracle = .{};
        defer o.deinit();
        try randomMap(&m, &o, r, r.uintLessThan(usize, 60));
        try roundTrip(&m);
    }
}

test "serialize splits long runs at 0x7FFFF800 bits like C 5.9" {
    var m = SparseMap.init(testing.allocator);
    defer m.deinit();
    try m.addRange(0, 1 << 43);
    const bytes = try m.serialize(testing.allocator);
    defer testing.allocator.free(bytes);
    // 4097 RLE chunks: 4096 of 0x7FFFF800 bits and one of 2^43 - 4096 * that.
    try testing.expectEqual(@as(usize, 16 + 8 + 4097 * 16), bytes.len);
    try testing.expectEqual(@as(u64, 4097), std.mem.readInt(u64, bytes[16..24], .little));
    try testing.expectEqual(rleDesc(0x7FFF_F800, 0x7FFF_F800), std.mem.readInt(u64, bytes[32..40], .little));
    try roundTrip(&m);
    // A run reaching the top of the universe: [2^64 - 2^33, 2^64 - 1).
    var top = SparseMap.init(testing.allocator);
    defer top.deinit();
    try top.addRange(max_u64 - (1 << 33), max_u64);
    try roundTrip(&top);
}

test "serialize writes the documented little-endian bytes" {
    // {42} plus [4096, 8192), as the Rust crate writes it.
    var m = SparseMap.init(testing.allocator);
    defer m.deinit();
    _ = try m.add(42);
    try m.addRange(4096, 8192);
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(testing.allocator);
    try header(&want, 2);
    std.mem.writeInt(u64, want.items[8..16], 4097, .little);
    try chunk(&want, 0, 0b10);
    try putWord(&want, 1 << 42);
    try chunk(&want, 4096, rleDesc(4096, 4096));
    const got = try m.serialize(testing.allocator);
    defer testing.allocator.free(got);
    try testing.expectEqualSlices(u8, want.items, got);
}

test "deserialize rejects hostile buffers" {
    const top = max_u64 - (window - 1);
    // Each case: (start, desc) of one chunk, or a pair, and the expected error.
    const Case = struct { chunks: []const [2]u64, extra: []const u64 = &.{} };
    const cases = [_]Case{
        .{ .chunks = &.{.{ 0, rleDesc(window, window * 2) }} }, // length > capacity
        .{ .chunks = &.{.{ 100, rleDesc(window, window) }} }, // unaligned start
        .{ .chunks = &.{.{ top, rleDesc(window * 2, window * 2) }} }, // past 2^64
        .{ .chunks = &.{ .{ 0, rleDesc(window * 2, window * 2) }, .{ window, sparse_all_ones } } }, // overlap
        .{ .chunks = &.{ .{ window, sparse_all_ones }, .{ 0, sparse_all_ones } } }, // descending
        .{ .chunks = &.{ .{ window, sparse_all_ones }, .{ window, sparse_all_ones } } }, // duplicate
        .{ .chunks = &.{.{ 0, rleDesc(0, 5) }} }, // zero capacity
        .{ .chunks = &.{.{ top, sparse_all_ones }} }, // bit maxInt(u64), sparse ones
        .{ .chunks = &.{.{ top, 0b10 << 62 }}, .extra = &.{1 << 63} }, // bit maxInt(u64), mixed
        .{ .chunks = &.{.{ top, rleDesc(window, window) }} }, // bit maxInt(u64), run
        .{ .chunks = &.{.{ top - 3 * window, rleDesc(4 * window, 4 * window) }} }, // run to 2^64
        .{ .chunks = &.{.{ 0, 0b11 << 62 | 0b01 }} }, // data slot above reduced capacity
    };
    for (cases) |c| {
        var b: std.ArrayList(u8) = .empty;
        defer b.deinit(testing.allocator);
        try header(&b, c.chunks.len);
        for (c.chunks) |ch| try chunk(&b, ch[0], ch[1]);
        for (c.extra) |w| try putWord(&b, w);
        try expectReject(b.items, error.Corrupt);
        const be = try toBigEndian(b.items);
        defer testing.allocator.free(be);
        try expectReject(be, error.Corrupt);
    }
}

test "deserialize rejects bad headers, truncation and trailing bytes" {
    var m = SparseMap.init(testing.allocator);
    defer m.deinit();
    _ = try m.add(5);
    try m.addRange(5000, 9000);
    _ = try m.add(1 << 40);
    const good = try m.serialize(testing.allocator);
    defer testing.allocator.free(good);
    try expectReject(good[0..23], error.TooShort);
    for (24..good.len) |n| try expectReject(good[0..n], error.Corrupt);
    var buf = try testing.allocator.alloc(u8, good.len + 8);
    defer testing.allocator.free(buf);
    @memcpy(buf[0..good.len], good);
    @memset(buf[good.len..], 0);
    try expectReject(buf, error.Corrupt);
    try expectReject(buf[0 .. good.len + 3], error.Corrupt);
    @memcpy(buf[0..good.len], good);
    buf[4] = 1;
    try expectReject(buf[0..good.len], error.UnsupportedVersion);
    buf[4] = 2;
    buf[0] ^= 1;
    try expectReject(buf[0..good.len], error.BadMagic);
    buf[0] ^= 1;
    // A big-endian body with the little-endian magic, or the flag left set.
    const be = try toBigEndian(good);
    defer testing.allocator.free(be);
    var wrong = try testing.allocator.dupe(u8, be);
    defer testing.allocator.free(wrong);
    @memcpy(wrong[0..4], good[0..4]);
    try expectReject(wrong, error.BadMagic);
    @memcpy(wrong, be);
    wrong[5] |= 1;
    try expectReject(wrong, error.BadMagic);
    // An unswapped chunk count reads as 2^56 + ... chunks and runs off the end.
    @memcpy(wrong, be);
    std.mem.reverse(u8, wrong[16..24]);
    try expectReject(wrong, error.Corrupt);
}

test "deserialize accepts the top window short of maxInt(u64) and drops empty chunks" {
    const top = max_u64 - (window - 1);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(testing.allocator);
    try header(&b, 4);
    try chunk(&b, 17, 0); // empty sparse chunk, dropped before validation
    try chunk(&b, 0, rleDesc(window, 0)); // empty run, dropped
    try chunk(&b, window, 0b11);
    try chunk(&b, top, rleDesc(window, window - 1));
    var m = try decode(b.items);
    defer m.deinit();
    try testing.expect(m.validate());
    try testing.expectEqual(@as(u64, 64 + window - 1), m.cardinality());
    try testing.expectEqual(@as(?u64, max_u64 - 1), m.maximum());
    try testing.expectEqual(@as(?u64, window), m.minimum());
    try roundTrip(&m);
}

test "deserialize reads the C small-set body" {
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(testing.allocator);
    try header(&b, (1 << 63) | 2);
    try putWord(&b, 1 | 1 << 5 | 1 << 63);
    try putWord(&b, 1 << 6);
    var m = try decode(b.items);
    defer m.deinit();
    const all = try m.toArray(testing.allocator);
    defer testing.allocator.free(all);
    try testing.expectEqualSlices(u64, &.{ 0, 5, 63, 70 }, all);
    try roundTrip(&m);
    const be = try toBigEndian(b.items);
    defer testing.allocator.free(be);
    var mbe = try decode(be);
    defer mbe.deinit();
    try testing.expect(mbe.equals(&m));

    // Empty small body, then the malformed ones.
    b.clearRetainingCapacity();
    try header(&b, 1 << 63);
    var e = try decode(b.items);
    e.deinit();
    // 64 words, past one window: bit 0 of each word is a member.
    b.clearRetainingCapacity();
    try header(&b, (1 << 63) | 64);
    for (0..64) |_| try putWord(&b, 1);
    var w = try decode(b.items);
    try testing.expectEqual(@as(u64, 64), w.cardinality());
    try testing.expect(w.contains(63 * 64));
    try testing.expect(w.contains(32 * 64));
    try testing.expect(!w.contains(32 * 64 + 1));
    w.deinit();
    b.clearRetainingCapacity();
    try header(&b, (1 << 63) | 65);
    for (0..65) |_| try putWord(&b, 1);
    try expectReject(b.items, error.Corrupt);
    b.clearRetainingCapacity();
    try header(&b, (1 << 63) | 4);
    try putWord(&b, 1);
    try putWord(&b, 2);
    try expectReject(b.items, error.Corrupt);
    b.clearRetainingCapacity();
    try header(&b, (1 << 63) | 2);
    try putWord(&b, 1);
    try putWord(&b, 0);
    try expectReject(b.items, error.Corrupt);
}

test "deserialize never crashes and always yields a valid map" {
    var prng = std.Random.DefaultPrng.init(0xf022);
    const r = prng.random();
    var m = SparseMap.init(testing.allocator);
    defer m.deinit();
    var o: Oracle = .{};
    defer o.deinit();
    try randomMap(&m, &o, r, 40);
    const good = try m.serialize(testing.allocator);
    defer testing.allocator.free(good);
    const buf = try testing.allocator.alloc(u8, good.len);
    defer testing.allocator.free(buf);
    for (0..3000) |_| {
        @memcpy(buf, good);
        for (0..1 + r.uintLessThan(usize, 4)) |_| {
            const at = r.uintLessThan(usize, buf.len);
            buf[at] = switch (r.uintLessThan(u8, 3)) {
                0 => r.int(u8),
                1 => buf[at] ^ (@as(u8, 1) << r.int(u3)),
                else => 0xff,
            };
        }
        const n = if (r.boolean()) buf.len else r.uintLessThan(usize, buf.len + 1);
        if (decode(buf[0..n])) |got| {
            var g = got;
            defer g.deinit();
            try testing.expect(g.validate());
            try testing.expect(!g.contains(max_u64));
            try roundTrip(&g);
        } else |_| {}
    }
}

fn serializeAlloc(gpa: std.mem.Allocator) !void {
    var m = SparseMap.init(gpa);
    defer m.deinit();
    try m.addRange(0, 1 << 33);
    _ = try m.add(1 << 40);
    _ = try m.add((1 << 40) + 3);
    const bytes = try m.serialize(gpa);
    defer gpa.free(bytes);
    var back = try SparseMap.deserialize(gpa, bytes);
    defer back.deinit();
    if (!back.equals(&m)) return error.TestUnexpectedResult;
}

test "serialize and deserialize survive every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, serializeAlloc, .{});
}

// ---- span, shifted and split.

/// The oracle's span: the first p >= start whose next `len` positions all
/// have membership `value`.  An unset run past the last member reaches
/// 2^64 (it may end on maxInt(u64)) but never starts on maxInt(u64).
fn oracleSpan(o: *const Oracle, start: u64, len: u64, value: bool) ?u64 {
    const top: u128 = 1 << 64;
    var runs: std.ArrayList([2]u128) = .empty;
    defer runs.deinit(testing.allocator);
    if (value) {
        for (o.iv.items) |v| runs.append(testing.allocator, .{ v[0], v[1] }) catch unreachable;
    } else {
        var lo: u128 = 0;
        for (o.iv.items) |v| {
            runs.append(testing.allocator, .{ lo, v[0] }) catch unreachable;
            lo = v[1];
        }
        runs.append(testing.allocator, .{ lo, top }) catch unreachable;
    }
    for (runs.items) |g| {
        const p = @max(g[0], start);
        if (p >= g[1] or p > sm.max_member) continue;
        if (g[1] - p >= len) return @intCast(p);
    }
    return null;
}

/// The oracle shifted by `offset`, or null when C sm_offset fails ERANGE.
fn oracleShift(o: *const Oracle, offset: i64) !?Oracle {
    var out: Oracle = .{};
    errdefer out.deinit();
    const n = o.iv.items.len;
    if (n == 0) return out;
    if (offset > 0 and @as(i128, o.iv.items[n - 1][1] - 1) + offset >= max_u64) return null;
    for (o.iv.items) |v| {
        const hi = @as(i128, v[1]) + offset;
        if (hi <= 0) continue;
        const lo = @max(@as(i128, v[0]) + offset, 0);
        try out.apply(@intCast(lo), @intCast(hi), .@"or");
    }
    return out;
}

/// A span length: zero, tiny, a window and a bit, 2^31 + a bit, or huge.
fn pickSpanLen(r: std.Random) u64 {
    return switch (r.uintLessThan(u8, 8)) {
        0 => 0,
        1 => 1,
        2 => 1 + r.uintLessThan(u64, 100),
        3 => 2047 + r.uintLessThan(u64, 3),
        4 => 1 + r.uintLessThan(u64, 3 * 2048),
        5 => (1 << 31) + r.uintLessThan(u64, 3) - 1,
        6 => (1 << 43) + r.uintLessThan(u64, 3) - 1,
        else => max_u64 - r.uintLessThan(u64, 3 * 2048),
    };
}

test "span matches the oracle" {
    var prng = std.Random.DefaultPrng.init(0x5ba7);
    const r = prng.random();
    for (0..60) |_| {
        var m = SparseMap.init(testing.allocator);
        defer m.deinit();
        var o: Oracle = .{};
        defer o.deinit();
        try randomMap(&m, &o, r, r.uintLessThan(usize, 50));
        for (0..200) |_| {
            const start = if (r.uintLessThan(u8, 8) == 0) max_u64 - r.uintLessThan(u64, 3) else pick(r);
            const len = pickSpanLen(r);
            const value = r.boolean();
            try testing.expectEqual(oracleSpan(&o, start, len, value), m.span(start, len, value));
        }
    }
}

test "span at the edges of the universe" {
    var m = SparseMap.init(testing.allocator);
    defer m.deinit();
    try testing.expectEqual(@as(?u64, 0), m.span(0, max_u64, false));
    // [1, 2^64) holds maxInt(u64) positions, the last being maxInt(u64).
    try testing.expectEqual(@as(?u64, 1), m.span(1, max_u64, false));
    try testing.expectEqual(@as(?u64, null), m.span(2, max_u64, false));
    try testing.expectEqual(@as(?u64, max_u64 - 1), m.span(max_u64 - 1, 2, false));
    try testing.expectEqual(@as(?u64, null), m.span(max_u64, 1, false));
    try testing.expectEqual(@as(?u64, null), m.span(0, 0, true));
    try m.addRange(0, max_u64);
    try testing.expectEqual(@as(?u64, 0), m.span(0, max_u64, true));
    try testing.expectEqual(@as(?u64, null), m.span(0, 1, false));
    try testing.expectEqual(@as(?u64, 5), m.span(5, max_u64 - 5, true));
    try testing.expectEqual(@as(?u64, null), m.span(5, max_u64 - 4, true));
    _ = try m.remove(1 << 40);
    try testing.expectEqual(@as(?u64, 1 << 40), m.span(0, 1, false));
    try testing.expectEqual(@as(?u64, (1 << 40) + 1), m.span(1 << 40, 1 << 41, true));
}

test "shifted matches the oracle and C sm_offset's range rule" {
    var prng = std.Random.DefaultPrng.init(0x5f17);
    const r = prng.random();
    for (0..80) |_| {
        var m = SparseMap.init(testing.allocator);
        defer m.deinit();
        var o: Oracle = .{};
        defer o.deinit();
        try randomMap(&m, &o, r, r.uintLessThan(usize, 40));
        const mag: i64 = switch (r.uintLessThan(u8, 7)) {
            0 => r.intRangeAtMost(i64, 1, 64),
            1 => r.intRangeAtMost(i64, 1, 3 * 2048),
            2 => 2048 * r.intRangeAtMost(i64, 1, 4),
            3 => @intCast(r.uintLessThan(u64, 1 << 44)),
            4 => (1 << 43) + r.intRangeAtMost(i64, -1, 1),
            5 => std.math.maxInt(i64),
            else => @intCast(r.uintLessThan(u64, 1 << 63)),
        };
        const offset = if (r.boolean()) mag else if (mag == std.math.maxInt(i64)) std.math.minInt(i64) else -mag;
        const want = try oracleShift(&o, offset);
        if (want) |w| {
            var wv = w;
            defer wv.deinit();
            var got = try m.shifted(testing.allocator, offset);
            defer got.deinit();
            try checkAgainst(&got, &wv, r);
        } else {
            try testing.expectError(error.OutOfRange, m.shifted(testing.allocator, offset));
        }
        try checkAgainst(&m, &o, r);
    }
}

test "shifted moves a run to the top and refuses one more" {
    var m = SparseMap.init(testing.allocator);
    defer m.deinit();
    const base: u64 = 1 << 63;
    try m.addRange(base, base + (1 << 43));
    _ = try m.add(base + (1 << 43) + 7);
    const off: i64 = @intCast(max_u64 - 1 - (base + (1 << 43) + 7));
    var top = try m.shifted(testing.allocator, off);
    defer top.deinit();
    try testing.expect(top.validate());
    try testing.expectEqual(m.cardinality(), top.cardinality());
    try testing.expectEqual(@as(?u64, max_u64 - 1), top.maximum());
    try testing.expectError(error.OutOfRange, m.shifted(testing.allocator, off + 1));
    var back = try top.shifted(testing.allocator, -off);
    defer back.deinit();
    try testing.expect(back.equals(&m));
    var gone = try m.shifted(testing.allocator, std.math.minInt(i64));
    defer gone.deinit();
    try testing.expectEqual(@as(u64, 1 + (1 << 43)), gone.cardinality());
    var gone2 = try gone.shifted(testing.allocator, -(1 << 44));
    defer gone2.deinit();
    try testing.expect(gone2.isEmpty());
    var empty = SparseMap.init(testing.allocator);
    defer empty.deinit();
    var e2 = try empty.shifted(testing.allocator, std.math.maxInt(i64));
    defer e2.deinit();
    try testing.expect(e2.isEmpty());
}

test "split matches the oracle, including the median split" {
    var prng = std.Random.DefaultPrng.init(0x5b11);
    const r = prng.random();
    for (0..80) |_| {
        var m = SparseMap.init(testing.allocator);
        defer m.deinit();
        var o: Oracle = .{};
        defer o.deinit();
        try randomMap(&m, &o, r, r.uintLessThan(usize, 40));
        const card = o.cardinality();
        var at = if (r.uintLessThan(u8, 4) == 0) max_u64 else pick(r);
        if (at != max_u64 and card > 0 and r.boolean()) {
            at = o.select1(r.uintLessThan(u64, card)).? +% (r.uintLessThan(u64, 3) -% 1);
        }
        var want_lo: Oracle = .{};
        defer want_lo.deinit();
        var want_hi: Oracle = .{};
        defer want_hi.deinit();
        var cut = at;
        if (at == max_u64) cut = if (card < 2) max_u64 else o.select1(card / 2).?;
        for (o.iv.items) |v| {
            if (v[0] < cut) try want_lo.apply(v[0], @min(v[1], cut), .@"or");
            if (v[1] > cut) try want_hi.apply(@max(v[0], cut), v[1], .@"or");
        }
        var hi = try m.split(at);
        defer hi.deinit();
        try checkAgainst(&m, &want_lo, r);
        try checkAgainst(&hi, &want_hi, r);
    }
}

// ---- fromSorted and addSorted.

/// The oracle for an ascending list, built in one pass.
fn oracleFromSorted(xs: []const u64) !Oracle {
    var o: Oracle = .{};
    errdefer o.deinit();
    for (xs) |x| {
        const n = o.iv.items.len;
        if (n > 0 and o.iv.items[n - 1][1] >= x) {
            o.iv.items[n - 1][1] = @max(o.iv.items[n - 1][1], x + 1);
        } else try o.iv.append(testing.allocator, .{ x, x + 1 });
    }
    return o;
}

test "fromSorted and addSorted match add, and reject bad input" {
    var prng = std.Random.DefaultPrng.init(0xf5);
    const r = prng.random();
    for (0..40) |_| {
        var xs: std.ArrayList(u64) = .empty;
        defer xs.deinit(testing.allocator);
        for (0..r.uintLessThan(usize, 600)) |_| {
            var x = pick(r);
            if (x == max_u64) x -= 1;
            try xs.append(testing.allocator, x);
            // Dense stretches, so whole windows and runs appear.
            if (r.uintLessThan(u8, 40) == 0) {
                for (0..r.uintLessThan(u64, 4500)) |k| try xs.append(testing.allocator, @min(x +| k, max_u64 - 1));
            }
        }
        std.mem.sort(u64, xs.items, {}, std.sort.asc(u64));
        var want = SparseMap.init(testing.allocator);
        defer want.deinit();
        for (xs.items) |x| _ = try want.add(x);
        var o = try oracleFromSorted(xs.items);
        defer o.deinit();
        var got = try SparseMap.fromSorted(testing.allocator, xs.items);
        defer got.deinit();
        try checkAgainst(&got, &o, r);
        try testing.expect(got.equals(&want));
        // addSorted onto a non-empty map.
        var base = SparseMap.init(testing.allocator);
        defer base.deinit();
        var ob: Oracle = .{};
        defer ob.deinit();
        try randomMap(&base, &ob, r, 10);
        try base.addSorted(xs.items);
        var both: Oracle = .{};
        defer both.deinit();
        try oracleCombine(&both, &ob, &o, .@"or");
        try checkAgainst(&base, &both, r);
    }
    var m = SparseMap.init(testing.allocator);
    defer m.deinit();
    _ = try m.add(9);
    try testing.expectError(error.Unsorted, SparseMap.fromSorted(testing.allocator, &.{ 1, 5, 4 }));
    try testing.expectError(error.Unsorted, m.addSorted(&.{ 3000, 2999 }));
    try testing.expectError(error.OutOfRange, m.addSorted(&.{ 1, max_u64 }));
    try testing.expectEqual(@as(u64, 1), m.cardinality());
    try m.addSorted(&.{ max_u64 - 1, max_u64 - 1 });
    try testing.expectEqual(@as(?u64, max_u64 - 1), m.maximum());
    var e = try SparseMap.fromSorted(testing.allocator, &.{});
    defer e.deinit();
    try testing.expect(e.isEmpty() and e.validate());
}

// ---- Allocation failure: every allocating op, map unchanged on OOM.

/// Run `f(m, args...)`; when it fails, `m` must still validate and equal
/// its contents from before the call.  The snapshot comes from the
/// non-failing testing allocator so it does not shift the failure index.
fn guarded(m: *SparseMap, comptime f: anytype, args: anytype) !void {
    var before = try m.clone(testing.allocator);
    defer before.deinit();
    _ = @call(.auto, f, .{m} ++ args) catch |e| {
        if (!m.validate() or !m.equals(&before)) return error.ChangedOnFailure;
        return e;
    };
}

/// Like `guarded` for an op that returns a new map, which is freed.
fn guardedNew(m: *SparseMap, comptime f: anytype, args: anytype) !void {
    var before = try m.clone(testing.allocator);
    defer before.deinit();
    var out = @call(.auto, f, .{m} ++ args) catch |e| {
        if (!m.validate() or !m.equals(&before)) return error.ChangedOnFailure;
        return e;
    };
    out.deinit();
}

fn everyOpAlloc(gpa: std.mem.Allocator) !void {
    var m = SparseMap.init(gpa);
    defer m.deinit();
    var x: u64 = 0;
    while (x < 2048 + 10) : (x += 3) try guarded(&m, SparseMap.add, .{x});
    try guarded(&m, SparseMap.addRange, .{ 100, 9000 });
    try guarded(&m, SparseMap.add, .{1 << 40});
    try guarded(&m, SparseMap.remove, .{4000});
    try guarded(&m, SparseMap.flipRange, .{ 50, 3000 });
    try guarded(&m, SparseMap.removeRange, .{ 5000, 5100 });
    try guarded(&m, SparseMap.addRange, .{ 1 << 41, (1 << 41) + (1 << 20) + 5 });
    try guarded(&m, SparseMap.addSorted, .{&[_]u64{ 7, 8, 20000, 1 << 50 }});
    var o = try SparseMap.fromSorted(gpa, &.{ 1, 2, 3, 6000, 1 << 40, (1 << 40) + 64 });
    defer o.deinit();
    try guarded(&m, SparseMap.unionWith, .{&o});
    try guarded(&m, SparseMap.symmetricDifferenceWith, .{&o});
    try guarded(&m, SparseMap.differenceWith, .{&o});
    try guarded(&o, SparseMap.intersectWith, .{&m});
    for ([_]sm.Op{ .@"and", .@"or", .andnot, .xor }) |op| {
        var c = try SparseMap.combine(gpa, &m, &o, op);
        c.deinit();
    }
    try guardedNew(&m, SparseMap.clone, .{gpa});
    try guardedNew(&m, SparseMap.shifted, .{ gpa, 77 });
    try guardedNew(&m, SparseMap.shifted, .{ gpa, -3000 });
    const all = try m.toArray(gpa);
    gpa.free(all);
    const bytes = try m.serialize(gpa);
    defer gpa.free(bytes);
    var back = try SparseMap.deserialize(gpa, bytes);
    defer back.deinit();
    try guardedNew(&m, SparseMap.split, .{(1 << 41) + 5});
    try guardedNew(&m, SparseMap.split, .{max_u64});
    try guarded(&m, SparseMap.remove, .{(1 << 41) + 9});
    if (!m.validate() or !back.validate()) return error.TestUnexpectedResult;
}

test "every allocating op leaves the map unchanged on OutOfMemory" {
    try testing.checkAllAllocationFailures(testing.allocator, everyOpAlloc, .{});
}

test "point ops over many windows keep the rank directory and the pool exact" {
    // About 1200 bitmap entries (several 256-entry directory blocks), then
    // point ops that grow, shrink, empty and fill windows, which moves
    // words to the end of the pool and forces compactions.
    var prng = std.Random.DefaultPrng.init(0xd1c7);
    const r = prng.random();
    var m = SparseMap.init(testing.allocator);
    defer m.deinit();
    var xs: std.ArrayList(u64) = .empty;
    defer xs.deinit(testing.allocator);
    for (0..1200) |k| try xs.append(testing.allocator, k * 2048 * 3 + r.uintLessThan(u64, 2048));
    try m.addSorted(xs.items);
    var o = try oracleFromSorted(xs.items);
    defer o.deinit();
    for (0..6000) |step| {
        const win = r.uintLessThan(u64, 1200 * 3);
        const x = win * 2048 + switch (r.uintLessThan(u8, 3)) {
            0 => r.uintLessThan(u64, 64),
            1 => r.uintLessThan(u64, 2048),
            else => 64 * r.uintLessThan(u64, 32),
        };
        if (r.uintLessThan(u8, 3) == 0) {
            try testing.expectEqual(try o.remove(x), try m.remove(x));
        } else try testing.expectEqual(try o.add(x), try m.add(x));
        if (step % 500 == 0) try checkAgainst(&m, &o, r);
    }
    try checkAgainst(&m, &o, r);
    var c = try m.clone(testing.allocator);
    defer c.deinit();
    try testing.expect(c.validate() and c.equals(&m));
}
