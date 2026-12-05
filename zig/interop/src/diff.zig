//! Differential soak: one random operation stream applied to the Zig
//! port and to the C library, every answer compared.
//!
//!   zig build diff -- --seed N --seconds S [--verbose]
//!
//! Each round starts from a random shape (empty, tiny, members near 0,
//! window edges, long runs of 2^11, 2^31 and 2^43 bits, gaps, the top of
//! the universe) for a primary map A and a secondary map B on both
//! sides, then applies a few hundred operations drawn from every
//! operation the Zig port provides (see zapi.zig).  After each mutation
//! the maps are compared exactly, run by run (see harness.zig).  On the
//! first disagreement the program prints the seed, the round and step,
//! the operation with its arguments, and both answers, and exits 1.
//!
//! C's buffer-full condition (ENOSPC) is "grow and retry" (cmap.zig),
//! never a mismatch.  Only the Zig public API and the C public API
//! (sm.h) are used.

const std = @import("std");
const h = @import("harness.zig");
const cmap = @import("cmap.zig");
const refwire = @import("refwire.zig");
const zapi = @import("zapi.zig");
const CMap = h.CMap;
const SparseMap = h.SparseMap;
const Feature = h.Feature;
const c = cmap.c;

/// Every operation the soak can apply.  An operation runs only when the
/// Zig API it needs is present (`enabled`).
const Op = enum {
    add,
    remove,
    add_range,
    remove_range,
    flip_range,
    contains,
    cardinality,
    minimum,
    maximum,
    rank,
    rank_range,
    rank_many,
    select1,
    select0,
    select_many,
    next_member,
    prev_member,
    span,
    iterate,
    reverse_iterate,
    to_array,
    union_with,
    intersect_with,
    difference_with,
    xor_with,
    union_of,
    intersection_of,
    difference_of,
    xor_of,
    fused_cardinality,
    is_subset,
    intersects,
    equals,
    shift,
    split,
    serialize_to_c,
    c_to_zig,
    clear,
    clone,
    add_sorted,

    fn needs(op: Op) []const Feature {
        return switch (op) {
            .add => &.{.add},
            .remove => &.{.remove},
            .add_range => &.{.add_range},
            .remove_range => &.{.remove_range},
            .flip_range => &.{.flip_range},
            .contains => &.{.contains},
            .cardinality => &.{ .cardinality, .is_empty },
            .minimum => &.{.minimum},
            .maximum => &.{.maximum},
            .rank => &.{.rank},
            .rank_range => &.{.rank_range},
            .rank_many => &.{.rank_many},
            .select1, .select0 => &.{.select},
            .select_many => &.{.select_many},
            .next_member => &.{.next_member},
            .prev_member => &.{.prev_member},
            .span => &.{.span},
            .iterate => &.{.iterator},
            .reverse_iterate => &.{.reverse_iterator},
            .to_array => &.{.to_array},
            .union_with => &.{.union_with},
            .intersect_with => &.{.intersect_with},
            .difference_with => &.{.difference_with},
            .xor_with => &.{.symmetric_difference_with},
            .union_of => &.{.union_of},
            .intersection_of => &.{.intersection_of},
            .difference_of => &.{.difference_of},
            .xor_of => &.{.symmetric_difference_of},
            .fused_cardinality => &.{ .union_cardinality, .intersection_cardinality, .difference_cardinality, .xor_cardinality },
            .is_subset => &.{.is_subset},
            .intersects => &.{.intersects},
            .equals => &.{.equals},
            .shift => &.{.shifted},
            .split => &.{.split},
            .serialize_to_c => &.{ .serialize, .serialized_size },
            .c_to_zig => &.{.deserialize},
            .clear => &.{.clear},
            .clone => &.{.clone},
            .add_sorted => &.{ .add_sorted, .from_sorted },
        };
    }

    fn enabled(comptime op: Op) bool {
        inline for (comptime op.needs()) |f| {
            if (comptime !f.enabled()) return false;
        }
        return true;
    }

    /// Relative frequency.  Mutations are common; whole-map walks and
    /// set algebra rarer, since each one costs O(map).
    fn weight(op: Op) u32 {
        return switch (op) {
            .add, .remove => 12,
            .add_range, .remove_range => 6,
            .flip_range => 3,
            .contains, .rank, .select1, .select0, .next_member, .prev_member => 8,
            .rank_range, .span => 4,
            .rank_many, .select_many => 2,
            .cardinality, .minimum, .maximum => 3,
            .iterate, .reverse_iterate, .to_array => 1,
            .union_with, .intersect_with, .difference_with, .xor_with => 2,
            .union_of, .intersection_of, .difference_of, .xor_of => 1,
            .fused_cardinality, .is_subset, .intersects, .equals => 2,
            .shift, .split => 1,
            .serialize_to_c, .c_to_zig => 2,
            .clear, .clone => 1,
            .add_sorted => 2,
        };
    }
};

/// The two maps under test on each side.
const Pair = struct {
    za: SparseMap,
    zb: SparseMap,
    ca: CMap,
    cb: CMap,

    fn init(gpa: std.mem.Allocator) !Pair {
        var ca = try CMap.init();
        errdefer ca.deinit();
        const cb = try CMap.init();
        return .{ .za = SparseMap.init(gpa), .zb = SparseMap.init(gpa), .ca = ca, .cb = cb };
    }

    fn deinit(p: *Pair) void {
        p.za.deinit();
        p.zb.deinit();
        p.ca.deinit();
        p.cb.deinit();
    }
};

/// Per-run state and counters.
const Soak = struct {
    gpa: std.mem.Allocator,
    r: std.Random,
    seed: u64,
    round: u64 = 0,
    step: u64 = 0,
    scratch: h.Scratch = .{},
    counts: [std.meta.fields(Op).len]u64 = @splat(0),
    checks: u64 = 0,
    /// Description of the operation in progress, for the failure report.
    what: [256]u8 = undefined,
    what_len: usize = 0,
    /// Members per map above which whole-map walks are skipped.
    walk_limit: u64 = 1 << 16,
    /// Set with --verbose: report steps slower than 50 ms.
    io: ?std.Io = null,
    /// Set with --trace: print every operation as it starts.
    trace: bool = false,

    fn note(s: *Soak, comptime fmt: []const u8, args: anytype) void {
        const out = std.fmt.bufPrint(&s.what, fmt, args) catch s.what[0..s.what.len];
        s.what_len = out.len;
        if (s.trace) std.debug.print("trace step {d}: {s}\n", .{ s.step, out });
    }

    /// Report a disagreement and stop.
    fn fail(s: *Soak, comptime fmt: []const u8, args: anytype) error{Mismatch} {
        std.debug.print("MISMATCH seed {d} round {d} step {d}: {s}\n  ", .{ s.seed, s.round, s.step, s.what[0..s.what_len] });
        std.debug.print(fmt ++ "\n", args);
        std.debug.print("reproduce: zig build diff -- --seed {d} --seconds <S>\n", .{s.seed});
        return error.Mismatch;
    }

    fn expectEq(s: *Soak, comptime T: type, zig: T, cv: T) !void {
        s.checks += 1;
        if (!std.meta.eql(zig, cv)) return s.fail("zig {any} c {any}", .{ zig, cv });
    }

    /// Exact member comparison of a Zig map against a C map.
    fn same(s: *Soak, label: []const u8, z: *const SparseMap, cm: CMap) !void {
        s.checks += 1;
        const d = h.compare(s.gpa, &s.scratch, z, cm) catch |e| return s.fail("{s}: compare: {s}", .{ label, @errorName(e) });
        if (d) |diff| return s.fail("{s}: {f}", .{ label, diff });
    }
};

/// A random index for queries: a picked value, or one at or next to a
/// member of A (found through C), so queries hit the edges of runs.
fn queryIndex(s: *Soak, p: *const Pair) u64 {
    const x = h.pick(s.r);
    if (s.r.uintLessThan(u8, 3) != 0 or p.ca.isEmpty()) return x;
    const near = p.ca.nextMember(x) orelse p.ca.maximum().?;
    return switch (s.r.uintLessThan(u8, 3)) {
        0 => near,
        1 => near -| 1,
        else => near +| 1,
    };
}

/// A rank (0-based count) for select queries, biased toward valid ones.
fn queryRank(s: *Soak, card: u64, value: bool) u64 {
    if (value) {
        if (card == 0 or s.r.uintLessThan(u8, 8) == 0) return card + s.r.uintLessThan(u64, 3);
        return s.r.uintLessThan(u64, card);
    }
    const zeros = h.max_u64 - card; // non-members in [0, 2^64 - 1)
    return switch (s.r.uintLessThan(u8, 6)) {
        0 => zeros -| s.r.uintLessThan(u64, 3), // near the top, including past the end
        1 => (zeros -| 1) +| s.r.uintLessThan(u64, 3),
        else => h.pick(s.r),
    };
}

/// Fill a map pair with one random shape on both sides.
fn shapeInto(s: *Soak, z: *SparseMap, cm: *CMap) !void {
    z.clear();
    cm.clear();
    if (s.r.uintLessThan(u8, 10) == 0) return manyWindows(s, z, cm);
    const kind = s.r.uintLessThan(u8, 9);
    const n = s.r.uintLessThan(usize, 40);
    for (0..n) |_| {
        const x = switch (kind) {
            0 => continue, // empty
            1 => s.r.uintLessThan(u64, 1024), // small-set mode
            2 => s.r.uintLessThan(u64, 8) * h.window + s.r.uintLessThan(u64, 3) * 2047 / 2,
            3 => h.max_member - s.r.uintLessThan(u64, 4 * h.window),
            else => h.pick(s.r),
        };
        if (x == h.max_u64) continue;
        if (kind >= 5 and s.r.boolean()) {
            const rg = h.pickRange(s.r);
            try z.addRange(rg[0], rg[1]);
            try cm.addRange(rg[0], rg[1]);
        } else {
            _ = try z.add(x);
            _ = try cm.add(x);
        }
    }
}

/// A map of 300 to 3000 occupied windows (one member each, with empty
/// windows between), so the Zig rank directory spans several blocks and
/// point updates change the counts of later blocks.  Built with
/// fromSorted / sm_add_many when the port has them.
fn manyWindows(s: *Soak, z: *SparseMap, cm: *CMap) !void {
    const n = 300 + s.r.uintLessThan(usize, 2700);
    const xs = try s.gpa.alloc(u64, n);
    defer s.gpa.free(xs);
    const base = h.bases[s.r.uintLessThan(usize, 4)];
    var win: u64 = 0;
    for (xs) |*x| {
        win += 1 + s.r.uintLessThan(u64, 3);
        x.* = base + win * h.window + s.r.uintLessThan(u64, h.window);
    }
    if (comptime Feature.from_sorted.enabled()) {
        var m = try SparseMap.fromSorted(s.gpa, xs);
        std.mem.swap(SparseMap, z, &m);
        m.deinit();
    } else for (xs) |x| {
        _ = try z.add(x);
    }
    try cm.addMany(xs);
}

/// One random operation on the pair.
fn stepOnce(s: *Soak, p: *Pair) !void {
    const op = pickOp(s);
    s.counts[@intFromEnum(op)] += 1;
    switch (op) {
        inline else => |o| {
            if (comptime !o.enabled()) unreachable; // pickOp only returns enabled ops
            try @field(ops, @tagName(o))(s, p);
        },
    }
}

/// Total weight of the enabled operations.
const total_weight: u32 = blk: {
    var t: u32 = 0;
    for (std.meta.fields(Op)) |f| {
        const op: Op = @enumFromInt(f.value);
        if (op.enabled()) t += op.weight();
    }
    break :blk t;
};

fn pickOp(s: *Soak) Op {
    var x = s.r.uintLessThan(u32, total_weight);
    inline for (std.meta.fields(Op)) |f| {
        const op: Op = @enumFromInt(f.value);
        if (comptime op.enabled()) {
            if (x < op.weight()) return op;
            x -= op.weight();
        }
    }
    unreachable;
}

/// One handler per Op, named after it.
const ops = struct {
    fn add(s: *Soak, p: *Pair) !void {
        const x = queryIndex(s, p);
        s.note("add({d})", .{x});
        const zr = p.za.add(x);
        const cr = p.ca.add(x);
        if (x == h.max_u64) {
            if (zr) |v| return s.fail("zig accepted 2^64-1: {}", .{v}) else |e| try s.expectEq(bool, e == error.OutOfRange, true);
            if (cr) |v| return s.fail("c accepted 2^64-1: {}", .{v}) else |_| {}
            return;
        }
        try s.expectEq(bool, try zr, try cr);
        try s.same("after add", &p.za, p.ca);
    }

    fn remove(s: *Soak, p: *Pair) !void {
        const x = queryIndex(s, p);
        s.note("remove({d})", .{x});
        try s.expectEq(bool, try p.za.remove(x), try p.ca.remove(x));
        try s.same("after remove", &p.za, p.ca);
    }

    fn rangeArgs(s: *Soak, p: *const Pair) [2]u64 {
        var rg = h.pickRange(s.r);
        if (s.r.uintLessThan(u8, 3) == 0) {
            // Start at or next to a member, to cut runs.
            const lo = queryIndex(s, p);
            rg = .{ lo, @min(lo +| h.pickLen(s.r), h.max_u64) };
        }
        return rg;
    }

    fn add_range(s: *Soak, p: *Pair) !void {
        const rg = rangeArgs(s, p);
        s.note("addRange({d}, {d})", .{ rg[0], rg[1] });
        try p.za.addRange(rg[0], rg[1]);
        try p.ca.addRange(rg[0], rg[1]);
        try s.same("after addRange", &p.za, p.ca);
    }

    fn remove_range(s: *Soak, p: *Pair) !void {
        const rg = rangeArgs(s, p);
        s.note("removeRange({d}, {d})", .{ rg[0], rg[1] });
        try p.za.removeRange(rg[0], rg[1]);
        try p.ca.removeRange(rg[0], rg[1]);
        try s.same("after removeRange", &p.za, p.ca);
    }

    fn flip_range(s: *Soak, p: *Pair) !void {
        const rg = rangeArgs(s, p);
        s.note("flipRange({d}, {d})", .{ rg[0], rg[1] });
        try p.za.flipRange(rg[0], rg[1]);
        try p.ca.flipRange(rg[0], rg[1]);
        try s.same("after flipRange", &p.za, p.ca);
    }

    fn contains(s: *Soak, p: *Pair) !void {
        const x = queryIndex(s, p);
        s.note("contains({d})", .{x});
        try s.expectEq(bool, p.za.contains(x), p.ca.contains(x));
    }

    fn cardinality(s: *Soak, p: *Pair) !void {
        s.note("cardinality/isEmpty", .{});
        try s.expectEq(u64, p.za.cardinality(), p.ca.cardinality());
        try s.expectEq(bool, p.za.isEmpty(), p.ca.isEmpty());
    }

    fn minimum(s: *Soak, p: *Pair) !void {
        s.note("minimum", .{});
        try s.expectEq(?u64, p.za.minimum(), p.ca.minimum());
    }

    fn maximum(s: *Soak, p: *Pair) !void {
        s.note("maximum", .{});
        try s.expectEq(?u64, p.za.maximum(), p.ca.maximum());
    }

    fn rank(s: *Soak, p: *Pair) !void {
        const x = if (s.r.uintLessThan(u8, 10) == 0) h.max_u64 else queryIndex(s, p);
        s.note("rank({d})", .{x});
        // rank(2^64 - 1) is every member; C's inclusive [0, 2^64 - 2].
        const want = if (x == h.max_u64) p.ca.cardinality() else p.ca.rank(x);
        try s.expectEq(u64, p.za.rank(x), want);
    }

    fn rank_range(s: *Soak, p: *Pair) !void {
        var lo = queryIndex(s, p);
        var hi = if (s.r.uintLessThan(u8, 10) == 0) h.max_u64 else lo +| h.pickLen(s.r);
        if (s.r.uintLessThan(u8, 10) == 0) lo = 0;
        if (s.r.uintLessThan(u8, 16) == 0) std.mem.swap(u64, &lo, &hi);
        const value = s.r.boolean();
        s.note("rankRange({d}, {d}, {})", .{ lo, hi, value });
        try s.expectEq(u64, p.za.rankRange(lo, hi, value), p.ca.rankRange(lo, hi, value));
    }

    fn rank_many(s: *Soak, p: *Pair) !void {
        var xs: [16]u64 = undefined;
        for (&xs) |*x| x.* = queryIndex(s, p);
        std.mem.sort(u64, &xs, {}, std.sort.asc(u64));
        s.note("rankMany(16 sorted queries from {d})", .{xs[0]});
        var zo: [16]u64 = undefined;
        var co: [16]usize = undefined;
        p.za.rankMany(&xs, &zo);
        c.sm_rank_many(p.ca.p, &xs, &co, xs.len);
        for (zo, co, xs) |a, b, x| {
            s.note("rankMany: query {d}", .{x});
            try s.expectEq(u64, a, b);
        }
    }

    fn select1(s: *Soak, p: *Pair) !void {
        const n = queryRank(s, p.ca.cardinality(), true);
        s.note("select({d}, true)", .{n});
        try s.expectEq(?u64, p.za.select(n, true), p.ca.select(n, true));
    }

    fn select0(s: *Soak, p: *Pair) !void {
        const n = queryRank(s, p.ca.cardinality(), false);
        s.note("select({d}, false)", .{n});
        try s.expectEq(?u64, p.za.select(n, false), p.ca.select(n, false));
    }

    fn select_many(s: *Soak, p: *Pair) !void {
        var ks: [16]u64 = undefined;
        const card = p.ca.cardinality();
        for (&ks) |*k| k.* = queryRank(s, card, true);
        std.mem.sort(u64, &ks, {}, std.sort.asc(u64));
        s.note("selectMany(16 sorted ranks from {d})", .{ks[0]});
        var zo: [16]?u64 = undefined;
        var co: [16]u64 = undefined;
        p.za.selectMany(&ks, &zo);
        c.sm_select_many(p.ca.p, &ks, &co, ks.len);
        for (zo, co, ks) |a, b, k| {
            s.note("selectMany: rank {d}", .{k});
            try s.expectEq(?u64, a, if (b == cmap.idx_max) null else b);
        }
    }

    fn next_member(s: *Soak, p: *Pair) !void {
        const x = if (s.r.uintLessThan(u8, 16) == 0) h.max_u64 else queryIndex(s, p);
        s.note("nextMember({d})", .{x});
        // C has no inclusive form for 2^64 - 1; nothing is >= it.
        const want = if (x == h.max_u64) null else p.ca.nextMember(x);
        try s.expectEq(?u64, p.za.nextMember(x), want);
    }

    fn prev_member(s: *Soak, p: *Pair) !void {
        const x = if (s.r.uintLessThan(u8, 16) == 0) h.max_u64 else queryIndex(s, p);
        s.note("prevMember({d})", .{x});
        try s.expectEq(?u64, p.za.prevMember(x), p.ca.prevMember(x));
    }

    fn span(s: *Soak, p: *Pair) !void {
        const start = queryIndex(s, p);
        const value = s.r.boolean();
        const len: u64 = switch (s.r.uintLessThan(u8, 5)) {
            0 => 1 + s.r.uintLessThan(u64, 4),
            1 => 1 + s.r.uintLessThan(u64, 200),
            2 => 2048 + s.r.uintLessThan(u64, 2),
            3 => 1 + s.r.uintLessThan(u64, 5000),
            else => 64,
        };
        s.note("span({d}, {d}, {})", .{ start, len, value });
        // C walks select by select; keep the cost bounded on huge maps.
        if (!value and p.ca.cardinality() > 1 << 20) return;
        try s.expectEq(?u64, try h.zSpan(&p.za, start, len, value), p.ca.span(start, @intCast(len), value));
    }

    fn iterate(s: *Soak, p: *Pair) !void {
        s.note("iterator() walk vs sm_next_member", .{});
        s.checks += 1;
        if (!h.sameMemberWalk(&p.za, p.ca, s.walk_limit)) return s.fail("iterator walk differs", .{});
    }

    fn reverse_iterate(s: *Soak, p: *Pair) !void {
        s.note("reverseIterator() walk vs sm_prev_member", .{});
        if (p.za.cardinality() > s.walk_limit) return;
        var it = p.za.reverseIterator();
        var prev: u64 = cmap.idx_max;
        while (true) {
            const want = c.sm_prev_member(p.ca.p, prev, null);
            const got = it.next();
            if (want == cmap.idx_max) return s.expectEq(?u64, got, null);
            try s.expectEq(?u64, got, want);
            prev = want;
        }
    }

    fn to_array(s: *Soak, p: *Pair) !void {
        s.note("toArray vs sm_to_array", .{});
        const card = p.ca.cardinality();
        if (card > s.walk_limit) return;
        const za = try p.za.toArray(s.gpa);
        defer s.gpa.free(za);
        const ca = try s.gpa.alloc(u64, @intCast(card));
        defer s.gpa.free(ca);
        var n: usize = ca.len;
        c.sm_to_array(p.ca.p, ca.ptr, &n);
        s.checks += 1;
        if (!std.mem.eql(u64, za, ca[0..n])) return s.fail("arrays differ (zig {d} c {d})", .{ za.len, n });
    }

    fn inPlace(s: *Soak, p: *Pair, comptime name: []const u8, op: cmap.SetOp) !void {
        const self_op = s.r.uintLessThan(u8, 8) == 0;
        s.note("{s}({s})", .{ name, if (self_op) "self" else "B" });
        if (self_op) {
            var cself = try p.ca.clone();
            defer cself.deinit();
            try @field(SparseMap, name)(&p.za, &p.za);
            try p.ca.opInPlace(op, cself);
        } else {
            try @field(SparseMap, name)(&p.za, &p.zb);
            try p.ca.opInPlace(op, p.cb);
        }
        try s.same("after in-place set op", &p.za, p.ca);
        try s.same("B unchanged", &p.zb, p.cb);
    }

    fn union_with(s: *Soak, p: *Pair) !void {
        try inPlace(s, p, "unionWith", .@"union");
    }
    fn intersect_with(s: *Soak, p: *Pair) !void {
        try inPlace(s, p, "intersectWith", .intersection);
    }
    fn difference_with(s: *Soak, p: *Pair) !void {
        try inPlace(s, p, "differenceWith", .difference);
    }
    fn xor_with(s: *Soak, p: *Pair) !void {
        try inPlace(s, p, "symmetricDifferenceWith", .xor);
    }

    fn allocating(s: *Soak, p: *Pair, comptime name: []const u8, op: cmap.SetOp) !void {
        const swap = s.r.boolean();
        s.note("{s}({s})", .{ name, if (swap) "B, A" else "A, B" });
        const za, const zb = if (swap) .{ &p.zb, &p.za } else .{ &p.za, &p.zb };
        const ca, const cb = if (swap) .{ p.cb, p.ca } else .{ p.ca, p.cb };
        var zr = try @field(SparseMap, name)(s.gpa, za, zb);
        defer zr.deinit();
        var cr = try ca.opNew(op, cb);
        defer cr.deinit();
        try s.same("allocating set op result", &zr, cr);
    }

    fn union_of(s: *Soak, p: *Pair) !void {
        try allocating(s, p, "unionOf", .@"union");
    }
    fn intersection_of(s: *Soak, p: *Pair) !void {
        try allocating(s, p, "intersectionOf", .intersection);
    }
    fn difference_of(s: *Soak, p: *Pair) !void {
        try allocating(s, p, "differenceOf", .difference);
    }
    fn xor_of(s: *Soak, p: *Pair) !void {
        try allocating(s, p, "symmetricDifferenceOf", .xor);
    }

    fn fused_cardinality(s: *Soak, p: *Pair) !void {
        const swap = s.r.boolean();
        const za, const zb = if (swap) .{ &p.zb, &p.za } else .{ &p.za, &p.zb };
        const ca, const cb = if (swap) .{ p.cb, p.ca } else .{ p.ca, p.cb };
        s.note("unionCardinality", .{});
        try s.expectEq(u64, SparseMap.unionCardinality(za, zb), ca.opCardinality(.@"union", cb));
        s.note("intersectionCardinality", .{});
        try s.expectEq(u64, SparseMap.intersectionCardinality(za, zb), ca.opCardinality(.intersection, cb));
        s.note("differenceCardinality", .{});
        try s.expectEq(u64, SparseMap.differenceCardinality(za, zb), ca.opCardinality(.difference, cb));
        s.note("xorCardinality", .{});
        try s.expectEq(u64, SparseMap.xorCardinality(za, zb), ca.opCardinality(.xor, cb));
    }

    fn is_subset(s: *Soak, p: *Pair) !void {
        // B is often a subset of A after intersections; check both ways.
        s.note("isSubset(A, B) and isSubset(B, A)", .{});
        try s.expectEq(bool, SparseMap.isSubset(&p.za, &p.zb), p.ca.isSubset(p.cb));
        try s.expectEq(bool, SparseMap.isSubset(&p.zb, &p.za), p.cb.isSubset(p.ca));
    }

    fn intersects(s: *Soak, p: *Pair) !void {
        s.note("intersects(A, B)", .{});
        try s.expectEq(bool, SparseMap.intersects(&p.za, &p.zb), p.ca.overlaps(p.cb));
    }

    fn equals(s: *Soak, p: *Pair) !void {
        s.note("equals(A, B)", .{});
        try s.expectEq(bool, SparseMap.equals(&p.za, &p.zb), p.ca.equals(p.cb));
        try s.expectEq(bool, SparseMap.equals(&p.za, &p.za), true);
    }

    fn shift(s: *Soak, p: *Pair) !void {
        const mag: i64 = switch (s.r.uintLessThan(u8, 5)) {
            0 => s.r.intRangeAtMost(i64, 1, 64),
            1 => s.r.intRangeAtMost(i64, 1, 3 * 2048),
            2 => 2048,
            3 => @intCast(s.r.uintLessThan(u64, 1 << 44)),
            else => @intCast(s.r.uintLessThan(u64, 1 << 62)),
        };
        const off = if (s.r.boolean()) mag else -mag;
        s.note("shifted({d})", .{off});
        const zr = h.zShifted(s.gpa, &p.za, off);
        const cr = p.ca.shifted(off);
        if (cr) |cm| {
            var cv = cm;
            defer cv.deinit();
            var zv = zr catch |e| return s.fail("zig shifted failed with {s}, c succeeded", .{@errorName(e)});
            defer zv.deinit();
            try s.same("shift result", &zv, cv);
        } else |ce| {
            if (zr) |zv| {
                var zz = zv;
                zz.deinit();
                return s.fail("c sm_offset failed ({s}), zig shifted succeeded", .{@errorName(ce)});
            } else |ze| try s.expectEq(bool, ze == error.OutOfRange, ce == error.OutOfRange);
        }
    }

    fn split(s: *Soak, p: *Pair) !void {
        const at = queryIndex(s, p);
        s.note("split({d})", .{at});
        // Split copies, so A and B stay as they were for later steps.
        var zl = try p.za.clone(s.gpa);
        defer zl.deinit();
        var cl = try p.ca.clone();
        defer cl.deinit();
        var zr = try h.zSplit(s.gpa, &zl, at);
        defer zr.deinit();
        var cr = try CMap.init();
        defer cr.deinit();
        const cut = cl.split(at, &cr) catch |e| switch (e) {
            error.SplitEnospc => return s.fail("c sm_split reported ENOSPC with room for the whole map", .{}),
            else => return e,
        };
        // For a median split C returns the cut point (when it splits).
        if (at == h.max_u64 and p.ca.cardinality() >= 2) {
            try s.expectEq(?u64, p.za.select(p.za.cardinality() / 2, true), cut);
        }
        try s.same("split low half", &zl, cl);
        try s.same("split high half", &zr, cr);
    }

    fn serialize_to_c(s: *Soak, p: *Pair) !void {
        const big = s.r.boolean();
        s.note("Zig serialize -> C sm_deserialize (big-endian {})", .{big});
        const bytes = try h.zSerialize(s.gpa, &p.za);
        defer s.gpa.free(bytes);
        // The two writers need not agree byte for byte (the Zig map is
        // canonical, the C map may hold reduced-capacity or adjacent
        // chunks); each must read the other.  See ARCHITECTURE.md.
        if (big) refwire.swapEndian(bytes);
        var cm = CMap.deserialize(bytes) orelse return s.fail("sm_deserialize rejects the Zig stream", .{});
        defer cm.deinit();
        try s.same("C decode of the Zig stream", &p.za, cm);
    }

    fn c_to_zig(s: *Soak, p: *Pair) !void {
        const big = s.r.boolean();
        s.note("C sm_serialize -> Zig deserialize (big-endian {})", .{big});
        const bytes = try p.ca.serialize(s.gpa);
        defer s.gpa.free(bytes);
        if (big) refwire.swapEndian(bytes);
        var z = h.zDeserialize(s.gpa, bytes) catch |e| return s.fail("Zig rejects the C stream: {s}", .{@errorName(e)});
        defer z.deinit();
        try s.same("Zig decode of the C stream", &z, p.ca);
    }

    /// addSorted on A (and fromSorted for a fresh map) against C
    /// sm_add_many_grow, with an ascending batch that may repeat values,
    /// hit window edges and include 2^64 - 1 (rejected whole by both).
    fn add_sorted(s: *Soak, p: *Pair) !void {
        var xs: [48]u64 = undefined;
        const n = s.r.uintLessThan(usize, xs.len + 1);
        for (xs[0..n]) |*x| x.* = queryIndex(s, p);
        if (n > 0 and s.r.uintLessThan(u8, 16) == 0) xs[s.r.uintLessThan(usize, n)] = h.max_u64;
        if (n > 1 and s.r.boolean()) xs[1] = xs[0];
        std.mem.sort(u64, xs[0..n], {}, std.sort.asc(u64));
        const batch = xs[0..n];
        const has_max = n > 0 and batch[n - 1] == h.max_u64;
        s.note("addSorted({d} values from {d}, max included {})", .{ n, if (n > 0) batch[0] else 0, has_max });

        // fromSorted builds the same set C builds from an empty map.
        var cf = try CMap.init();
        defer cf.deinit();
        const cf_r = cf.addMany(batch);
        if (SparseMap.fromSorted(s.gpa, batch)) |zf| {
            var zfm = zf;
            defer zfm.deinit();
            _ = cf_r catch |e| return s.fail("fromSorted succeeded, sm_add_many failed: {s}", .{@errorName(e)});
            try s.same("fromSorted vs sm_add_many", &zfm, cf);
        } else |e| {
            if (e == error.OutOfMemory) return e;
            try s.expectEq(bool, e == error.OutOfRange and has_max, true);
            if (cf_r) |_| return s.fail("fromSorted failed ({s}), sm_add_many succeeded", .{@errorName(e)}) else |_| {}
        }

        // addSorted into A: both succeed, or both reject the batch and
        // leave A as it was.
        const zr = p.za.addSorted(batch);
        const cr = p.ca.addMany(batch);
        if (zr) |_| {
            _ = cr catch |e| return s.fail("addSorted succeeded, sm_add_many failed: {s}", .{@errorName(e)});
        } else |e| {
            if (e == error.OutOfMemory) return e;
            try s.expectEq(bool, e == error.OutOfRange and has_max, true);
            if (cr) |_| return s.fail("addSorted failed ({s}), sm_add_many succeeded", .{@errorName(e)}) else |_| {}
        }
        try s.same("after addSorted", &p.za, p.ca);
    }

    fn clear(s: *Soak, p: *Pair) !void {
        s.note("clear B", .{});
        p.zb.clear();
        p.cb.clear();
        try s.same("cleared B", &p.zb, p.cb);
    }

    fn clone(s: *Soak, p: *Pair) !void {
        s.note("B := clone(A)", .{});
        const z = try p.za.clone(s.gpa);
        const cm = try p.ca.clone();
        p.zb.deinit();
        p.zb = z;
        p.cb.deinit();
        p.cb = cm;
        try s.same("clone", &p.zb, p.cb);
    }
};

const Options = struct {
    seed: u64,
    seconds: u64 = 10,
    verbose: bool = false,
    trace: bool = false,
};

fn parseArgs(args: []const [:0]const u8, default_seed: u64) !Options {
    var o: Options = .{ .seed = default_seed };
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--verbose")) {
            o.verbose = true;
            continue;
        }
        if (std.mem.eql(u8, a, "--trace")) {
            o.trace = true;
            continue;
        }
        if (i + 1 >= args.len) return error.MissingValue;
        if (std.mem.eql(u8, a, "--seed")) {
            o.seed = try std.fmt.parseInt(u64, args[i + 1], 0);
        } else if (std.mem.eql(u8, a, "--seconds")) {
            o.seconds = try std.fmt.parseInt(u64, args[i + 1], 0);
        } else return error.UnknownArgument;
        i += 1;
    }
    return o;
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const now = std.Io.Clock.real.now(io);
    const opts = parseArgs(args, @truncate(@as(u96, @bitCast(now.nanoseconds)))) catch |e| {
        std.debug.print("usage: sparsemap-diff [--seed N] [--seconds S] [--verbose] [--trace] ({s})\n", .{@errorName(e)});
        return 2;
    };

    var out_buf: [4096]u8 = undefined;
    var fw: std.Io.File.Writer = .init(.stdout(), io, &out_buf);
    const out = &fw.interface;
    try out.print("sparsemap-diff seed {d} seconds {d}\n", .{ opts.seed, opts.seconds });
    try zapi.report(out);
    try out.flush();

    var prng = std.Random.DefaultPrng.init(opts.seed);
    var s: Soak = .{ .gpa = gpa, .r = prng.random(), .seed = opts.seed, .io = if (opts.verbose) io else null, .trace = opts.trace };
    defer s.scratch.deinit(gpa);
    const t0 = std.Io.Clock.awake.now(io);
    const budget_ns: i96 = @as(i96, opts.seconds) * std.time.ns_per_s;
    var mismatch = false;
    while (t0.untilNow(io, .awake).nanoseconds < budget_ns) {
        s.round += 1;
        runRound(&s) catch |e| switch (e) {
            error.Mismatch => {
                mismatch = true;
                break;
            },
            else => return e,
        };
        if (opts.verbose and s.round % 100 == 0) {
            try out.print("round {d} checks {d}\n", .{ s.round, s.checks });
            try out.flush();
        }
    }

    const secs = @as(f64, @floatFromInt(t0.untilNow(io, .awake).nanoseconds)) / std.time.ns_per_s;
    try out.print("{s}: seed {d} rounds {d} steps {d} checks {d} in {d:.1}s\n", .{
        if (mismatch) "FAIL" else "ok", opts.seed, s.round, s.step, s.checks, secs,
    });
    try out.writeAll("operations exercised:");
    inline for (std.meta.fields(Op), 0..) |f, i| {
        if (comptime @as(Op, @enumFromInt(f.value)).enabled()) try out.print(" {s}={d}", .{ f.name, s.counts[i] });
    }
    try out.writeAll("\n");
    try out.flush();
    return if (mismatch) 1 else 0;
}

/// One round: fresh shapes for A and B, then a burst of operations.
fn runRound(s: *Soak) !void {
    var p = try Pair.init(s.gpa);
    defer p.deinit();
    s.note("initial shape of A", .{});
    try shapeInto(s, &p.za, &p.ca);
    try s.same("initial A", &p.za, p.ca);
    s.note("initial shape of B", .{});
    try shapeInto(s, &p.zb, &p.cb);
    try s.same("initial B", &p.zb, p.cb);
    const steps = 50 + s.r.uintLessThan(u32, 250);
    for (0..steps) |_| {
        s.step += 1;
        // Mostly drive A; sometimes mutate B so set ops see variety.
        if (s.r.uintLessThan(u8, 5) == 0) {
            std.mem.swap(SparseMap, &p.za, &p.zb);
            std.mem.swap(CMap, &p.ca, &p.cb);
        }
        const t = if (s.io) |io| std.Io.Clock.awake.now(io) else std.Io.Timestamp.zero;
        try stepOnce(s, &p);
        if (s.io) |io| {
            const ms = @divTrunc(t.untilNow(io, .awake).nanoseconds, std.time.ns_per_ms);
            if (ms > 50) std.debug.print("slow step {d} ({d} ms): {s}\n", .{ s.step, ms, s.what[0..s.what_len] });
        }
    }
}
