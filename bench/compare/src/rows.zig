//! The operation rows and the measurement loop.
//!
//! For one dataset: every implementation builds its maps (one per set)
//! with heap accounting on, serializes them, then each row runs in two
//! phases.  Phase 1 runs the row's verification call through every
//! implementation that offers the row and requires the checksums to agree.
//! Phase 2 times each implementation in turn (in reverse order with
//! `--reverse`, for ABBA rounds): if the verification call alone already
//! took the budget, that call is the measurement; otherwise timed calls run
//! until the budget is spent.

const std = @import("std");
const data = @import("data.zig");
const impls = @import("impls.zig");
const mem = @import("mem.zig");

pub const Options = struct {
    budget_ns: u64 = 300 * std.time.ns_per_ms,
    op_filter: ?[]const u8 = null,
    impl_filter: ?[]const u8 = null,
    /// Time the implementations in reverse order (ABBA rounds).
    reverse: bool = false,
};

pub const Ctx = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    ds: *const data.Dataset,
    opts: Options,
    out: *std.Io.Writer,
};

/// Every row, in output order.  What one "op" is, for ns_per_op:
pub const Op = enum {
    /// Build every set from its sorted members (sm_add_many_grow or
    /// sm_add_range, fromSortedList, add_many, ...): ns per member.
    build_sorted,
    /// Build from a shuffled sample of the primary set (up to `random_sample`
    /// members), one insert at a time: ns per insert.
    build_random,
    /// Point queries on the primary set (the largest), ns per query.  rank(x) counts members < x;
    /// select(k) is the k-th member, 0-based, k = query mod cardinality;
    /// next(x) is the smallest member >= x.
    contains_rand,
    /// contains on members only (the k-th member, k = query mod card).
    contains_hit,
    contains_asc,
    rank,
    select,
    next,
    /// sm_locator_build + free over the primary set (the +loc variants only): ns per
    /// build.
    locator_build,
    /// Visit every member of every set: ns per member.  C uses sm_scan,
    /// zroar and CRoaring their iterators.
    iterate,
    /// Cardinality of every set: ns per set.  Note that C sparsemap and
    /// the Zig port cache the count, so repeated calls are O(1) there,
    /// while zroar sums its container headers (O(keys)) and CRoaring walks
    /// its containers.
    cardinality,
    /// Pairwise over successive sets (i, i + 1): ns per pair.  The *_card
    /// rows count without building a result.
    union_card,
    inter_card,
    diff_card,
    union_,
    inter,
    diff,
    /// Remove `remove_count` members (and misses) from a fresh copy of the
    /// primary set; the copy is made and freed outside the timing.  ns per remove.
    remove,
    /// Serialize every set into a preallocated buffer: ns per set.
    serialize,
    /// Open one serialized set the way a store does per query (validate,
    /// copy or attach) and answer one contains: ns per open, cycling over
    /// the sets.
    open_contains,
    /// Not timed: the ns_per_op column holds bytes per member.  In-memory
    /// bytes (malloc_usable_size of every live block) and serialized bytes,
    /// summed over the sets.
    size_memory,
    size_serialized,

    fn label(op: Op) []const u8 {
        return switch (op) {
            .union_ => "union",
            .inter => "intersection",
            .diff => "difference",
            .inter_card => "intersection_card",
            .diff_card => "difference_card",
            else => @tagName(op),
        };
    }
};

/// Point-query calls run this many queries each.
const batch: usize = 256;
/// The verification call of a point-query row runs this many queries.
const verify_queries: usize = 1024;
/// build_random's sample size.
const random_sample: usize = 1 << 16;
/// remove's batch.
const remove_count: usize = 4096;
/// iterate is skipped above this many members in total (2^33 visits of a
/// run cost minutes and measure nothing the 10^8-universe sets do not).
const iterate_cap: u64 = 1 << 28;

/// Every implementation's name, indexable at run time.
const impl_names = blk: {
    var names: [impls.types.len][]const u8 = undefined;
    for (impls.types, 0..) |T, i| names[i] = T.name;
    break :blk names;
};

const Sample = struct { ops: u64, sink: u64, excluded_ns: u64 = 0 };

/// Inputs every implementation shares.
const Shared = struct {
    ds: *const data.Dataset,
    /// The set the single-map rows use: the largest one (for realdata,
    /// whose files range from a handful of members to hundreds of
    /// thousands).
    primary: usize,
    sorted_q: []u64,
    /// hits[i] is the member of the primary set at rank queries[i] mod card.
    hits: []u64,
    random_order: []u64,
    remove_vals: []u64,
    total_card: u64,
};

/// One implementation's maps for the dataset.
fn State(comptime T: type) type {
    return struct {
        maps: []T,
        bufs: [][]align(8) u8,
        mem_bytes: i64,
        ser_bytes: usize,
        /// Carried across calls of contains_asc, like a scan's cursor.
        asc: if (@hasDecl(T, "AscState") and T.AscState != void) T.AscState else void,
    };
}

const States = blk: {
    var ts: [impls.types.len]type = undefined;
    for (impls.types, 0..) |T, i| ts[i] = State(T);
    break :blk std.meta.Tuple(&ts);
};

/// Whether implementation T runs `op` (otherwise it prints n/a).
fn supports(comptime T: type, comptime op: Op) bool {
    const f = impls.flag;
    if (T.locator) return switch (op) {
        .contains_rand, .contains_hit, .contains_asc, .rank, .select, .next, .locator_build, .size_memory => true,
        else => false,
    };
    return switch (op) {
        .locator_build => false,
        .rank => T.has_rank,
        .select => T.has_select,
        .next => f(T, "has_next"),
        .iterate => f(T, "has_iter"),
        .union_card, .inter_card, .diff_card => f(T, "has_fused"),
        .union_, .inter, .diff => f(T, "has_setops"),
        .remove => f(T, "has_clone"),
        .serialize, .open_contains, .size_serialized => f(T, "has_serialize"),
        else => true,
    };
}

pub fn runDataset(ctx: Ctx) !void {
    const ds = ctx.ds;
    const gpa = ctx.gpa;
    var sh = try makeShared(gpa, ds);
    defer {
        gpa.free(sh.sorted_q);
        gpa.free(sh.hits);
        gpa.free(sh.random_order);
        gpa.free(sh.remove_vals);
    }
    var states: States = undefined;
    var built: usize = 0;
    defer inline for (impls.types, 0..) |T, i| {
        if (i < built) freeState(T, gpa, &states[i]);
    };
    inline for (impls.types, 0..) |T, i| {
        states[i] = try buildState(T, gpa, &sh, wanted(ctx.opts.impl_filter, T.name));
        built += 1;
    }
    try checkMaps(&sh, &states);

    inline for (comptime std.enums.values(Op)) |op| {
        if (wanted(ctx.opts.op_filter, op.label())) try runRow(ctx, op, &sh, &states);
    }
}

fn makeShared(gpa: std.mem.Allocator, ds: *const data.Dataset) !Shared {
    var primary: usize = 0;
    for (ds.sets, 0..) |s, i| {
        if (s.cardinality() > ds.sets[primary].cardinality()) primary = i;
    }
    const set0 = ds.sets[primary];
    const card0 = set0.cardinality();
    if (card0 == 0) return error.EmptyDataset;
    const sorted_q = try gpa.dupe(u64, ds.queries);
    errdefer gpa.free(sorted_q);
    std.mem.sort(u64, sorted_q, {}, std.sort.asc(u64));
    const hits = try gpa.alloc(u64, ds.queries.len);
    errdefer gpa.free(hits);
    for (hits, ds.queries) |*h, q| h.* = set0.member(q % card0);

    // A random sample of set 0's members, shuffled (fixed seed).
    var prng = std.Random.DefaultPrng.init(0x5EED_00FF);
    const rnd = prng.random();
    const n_rand: usize = @intCast(@min(card0, random_sample));
    const order = try gpa.alloc(u64, n_rand);
    errdefer gpa.free(order);
    if (n_rand == card0) {
        for (order, 0..) |*v, i| v.* = set0.member(i);
    } else {
        for (order) |*v| v.* = set0.member(rnd.uintLessThan(u64, card0));
    }
    rnd.shuffle(u64, order);

    // Members of set 0 picked by the query stream, every 4th replaced by
    // the raw query (mostly a miss).
    const n_rm: usize = @intCast(@min(remove_count, card0));
    const rm = try gpa.alloc(u64, n_rm);
    for (rm, 0..) |*v, i| {
        const q = ds.queries[i % ds.queries.len];
        v.* = if (i % 4 == 3) q else set0.member(q % card0);
    }
    var total: u64 = 0;
    for (ds.sets) |s| total += s.cardinality();
    return .{ .ds = ds, .primary = primary, .sorted_q = sorted_q, .hits = hits, .random_order = order, .remove_vals = rm, .total_card = total };
}

/// Builds T's map for every set with heap accounting on, then its
/// serialized buffers.  An implementation filtered out by --impl gets an
/// empty state.
fn buildState(comptime T: type, gpa: std.mem.Allocator, sh: *const Shared, want: bool) !State(T) {
    var st: State(T) = .{ .maps = &.{}, .bufs = &.{}, .mem_bytes = 0, .ser_bytes = 0, .asc = undefined };
    if (@hasDecl(T, "AscState") and T.AscState != void) st.asc = .{};
    if (!want) return st;
    const sets = sh.ds.sets;
    st.maps = try gpa.alloc(T, sets.len);
    var done: usize = 0;
    errdefer {
        for (st.maps[0..done]) |*m| m.deinit();
        gpa.free(st.maps);
    }
    mem.counting = true;
    const before = mem.live;
    for (sets, 0..) |s, i| {
        st.maps[i] = T.build(s) catch |err| {
            mem.counting = false;
            return err;
        };
        done += 1;
    }
    st.mem_bytes = mem.live - before;
    mem.counting = false;

    if (comptime supports(T, .serialize)) {
        st.bufs = try gpa.alloc([]align(8) u8, sets.len);
        for (st.maps, 0..) |*m, i| {
            const n = m.serializedSize();
            st.bufs[i] = try gpa.alignedAlloc(u8, .@"8", n);
            if (m.serializeInto(st.bufs[i]) != n) return error.SerializeFailed;
            st.ser_bytes += n;
        }
    }
    return st;
}

fn freeState(comptime T: type, gpa: std.mem.Allocator, st: *State(T)) void {
    for (st.maps) |*m| m.deinit();
    gpa.free(st.maps);
    for (st.bufs) |b| gpa.free(b);
    gpa.free(st.bufs);
}

/// Every built map must hold its set's cardinality before anything runs.
fn checkMaps(sh: *const Shared, states: *States) !void {
    inline for (impls.types, 0..) |T, i| {
        for (states[i].maps, sh.ds.sets, 0..) |*m, s, k| {
            if (m.cardinality() != s.cardinality()) {
                std.debug.print("{s}: set {d} cardinality {d}, want {d}\n", .{
                    T.name, k, m.cardinality(), s.cardinality(),
                });
                return error.CardinalityMismatch;
            }
        }
    }
}

fn mix(sum: u64, i: u64, answer: u64) u64 {
    return sum +% (answer +% 1) *% (i *% 0x9E37_79B9_7F4A_7C15 | 1);
}

/// One call of `op` for T.  `phase` null is the verification call; else
/// the timed call number.
fn call(comptime T: type, comptime op: Op, st: *State(T), sh: *const Shared, io: std.Io, phase: ?u64) Sample {
    const ds = sh.ds;
    const m0 = &st.maps[sh.primary];
    switch (op) {
        .contains_rand, .contains_hit, .contains_asc, .rank, .select, .next => {
            const qs = if (op == .contains_asc) sh.sorted_q else ds.queries;
            const n: usize = if (phase == null) @min(verify_queries, qs.len) else batch;
            const start: u64 = if (phase) |k| verify_queries + k * batch else 0;
            const card = m0.cardinality();
            var sum: u64 = 0;
            for (0..n) |j| {
                const qi = (start + j) % qs.len;
                const q = qs[qi];
                const a: u64 = switch (op) {
                    .contains_rand => @intFromBool(m0.contains(q)),
                    .contains_hit => @intFromBool(m0.contains(sh.hits[qi])),
                    .contains_asc => if (@hasDecl(T, "AscState") and T.AscState != void)
                        @intFromBool(m0.containsAsc(&st.asc, q))
                    else
                        @intFromBool(m0.contains(q)),
                    .rank => m0.rank(q),
                    .select => m0.select(q % card),
                    .next => m0.next(q) orelse std.math.maxInt(u64),
                    else => unreachable,
                };
                sum = mix(sum, qi, a);
            }
            return .{ .ops = n, .sink = sum };
        },
        .locator_build => return .{ .ops = 1, .sink = m0.locatorBuildFree() },
        .iterate => {
            var sum: u64 = 0;
            for (st.maps) |*m| sum +%= m.iterSum();
            return .{ .ops = sh.total_card, .sink = sum };
        },
        .cardinality => {
            var sum: u64 = 0;
            for (st.maps) |*m| sum +%= m.cardinality();
            return .{ .ops = st.maps.len, .sink = sum };
        },
        .union_card, .inter_card, .diff_card, .union_, .inter, .diff => {
            var sum: u64 = 0;
            for (st.maps[0 .. st.maps.len - 1], st.maps[1..], 0..) |*a, *b, k| {
                const r = switch (op) {
                    .union_card => T.unionCard(a, b),
                    .inter_card => T.interCard(a, b),
                    .diff_card => T.diffCard(a, b),
                    .union_ => T.unionOf(a, b),
                    .inter => T.interOf(a, b),
                    .diff => T.diffOf(a, b),
                    else => unreachable,
                };
                sum = mix(sum, k, r);
            }
            return .{ .ops = st.maps.len - 1, .sink = sum };
        },
        .build_sorted, .build_random => return buildCall(T, op, sh),
        .remove => return removeCall(T, st, sh, io),
        .serialize => {
            var sum: u64 = 0;
            for (st.maps, st.bufs) |*m, b| sum +%= m.serializeInto(b);
            // The verification checksum is the round-trip cardinality,
            // which every implementation must agree on (sizes differ).
            if (phase == null) {
                sum = 0;
                for (st.bufs) |b| sum +%= T.openCard(b);
            }
            return .{ .ops = st.maps.len, .sink = sum };
        },
        .open_contains => {
            const n: usize = if (phase == null) @max(st.bufs.len, 1024) else batch;
            const start: u64 = if (phase) |k| k * batch else 0;
            var sum: u64 = 0;
            for (0..n) |j| {
                const k = start + j;
                const b = st.bufs[@intCast(k % st.bufs.len)];
                sum = mix(sum, k, T.openCount(b, ds.queries[@intCast(k % ds.queries.len)]));
            }
            return .{ .ops = n, .sink = sum };
        },
        .size_memory, .size_serialized => unreachable,
    }
}

fn buildCall(comptime T: type, comptime op: Op, sh: *const Shared) Sample {
    var sum: u64 = 0;
    var ops: u64 = 0;
    if (op == .build_sorted) {
        for (sh.ds.sets) |s| {
            var m = T.build(s) catch @panic("build failed");
            sum +%= m.cardinality();
            ops += s.cardinality();
            m.deinit();
        }
    } else {
        var m = T.buildRandomOrder(sh.ds.sets[sh.primary], sh.random_order) catch @panic("build failed");
        sum = m.cardinality();
        ops = sh.random_order.len;
        m.deinit();
    }
    return .{ .ops = ops, .sink = sum };
}

/// The copy and its release are kept out of the timing.
fn removeCall(comptime T: type, st: *State(T), sh: *const Shared, io: std.Io) Sample {
    const t0 = now(io);
    var m = st.maps[sh.primary].clone() catch @panic("clone failed");
    const copy_ns = since(io, t0);
    var removed: u64 = 0;
    for (sh.remove_vals) |x| removed += @intFromBool(m.remove(x));
    const sum = removed *% 1_000_003 +% m.cardinality();
    const t2 = now(io);
    m.deinit();
    return .{ .ops = sh.remove_vals.len, .sink = sum, .excluded_ns = copy_ns + since(io, t2) };
}

/// True when `filter` is unset or one of its comma-separated substrings
/// occurs in `name`.
fn wanted(filter: ?[]const u8, name: []const u8) bool {
    const f = filter orelse return true;
    var it = std.mem.splitScalar(u8, f, ',');
    while (it.next()) |part| {
        if (part.len > 0 and std.mem.indexOf(u8, name, part) != null) return true;
    }
    return false;
}

test wanted {
    try std.testing.expect(wanted(null, "zroar"));
    try std.testing.expect(wanted("zig-sm,c-O3native", "c-O3native+loc"));
    try std.testing.expect(wanted("zig-sm,c-O3native", "zig-sm"));
    try std.testing.expect(!wanted("zig-sm,c-O3native", "c-O2portable"));
    try std.testing.expect(!wanted("zig-sm,c-O3native", "zroar"));
}

fn now(io: std.Io) std.Io.Clock.Timestamp {
    return std.Io.Clock.Timestamp.now(io, .awake);
}

fn since(io: std.Io, t: std.Io.Clock.Timestamp) u64 {
    return @intCast(t.untilNow(io).raw.toNanoseconds());
}

const Verified = struct { checksum: u64, ns: u64, ops: u64 };

fn runRow(ctx: Ctx, comptime op: Op, sh: *const Shared, states: *States) !void {
    if (op == .size_memory or op == .size_serialized) return sizeRow(ctx, op, sh, states);
    if (op == .iterate and sh.total_card > iterate_cap) {
        try ctx.out.print("# skip {s} {s}: {d} members (cap {d})\n", .{ ctx.ds.name, op.label(), sh.total_card, iterate_cap });
        return;
    }
    if ((op == .union_card or op == .inter_card or op == .diff_card or op == .union_ or
        op == .inter or op == .diff) and ctx.ds.sets.len < 2) return;

    // Phase 1: every implementation's checksum must agree.
    var ver: [impls.types.len]?Verified = @splat(null);
    var first: ?usize = null;
    inline for (impls.types, 0..) |T, i| {
        if (comptime supports(T, op)) {
            if (states[i].maps.len > 0) {
                const t = now(ctx.io);
                const s = call(T, op, &states[i], sh, ctx.io, null);
                const ns = since(ctx.io, t) -| s.excluded_ns;
                ver[i] = .{ .checksum = s.sink, .ns = ns, .ops = s.ops };
                if (first) |f| {
                    if (ver[f].?.checksum != s.sink) {
                        std.debug.print(
                            "CHECKSUM DISAGREEMENT: dataset {s} op {s}: {s} = {d}, {s} = {d}\n",
                            .{ ctx.ds.name, op.label(), impl_names[f], ver[f].?.checksum, T.name, s.sink },
                        );
                        std.process.exit(1);
                    }
                } else first = i;
            }
        }
    }

    // Phase 2: time each, forward or reversed.
    if (ctx.opts.reverse) {
        inline for (0..impls.types.len) |k| try timeOne(ctx, op, sh, states, impls.types.len - 1 - k, &ver);
    } else {
        inline for (0..impls.types.len) |k| try timeOne(ctx, op, sh, states, k, &ver);
    }
    try ctx.out.flush();
}

fn timeOne(
    ctx: Ctx,
    comptime op: Op,
    sh: *const Shared,
    states: *States,
    comptime i: usize,
    ver: *const [impls.types.len]?Verified,
) !void {
    const T = impls.types[i];
    const st = &states[i];
    if (st.maps.len == 0) return;
    const bytes: usize = if (op == .serialize or op == .open_contains)
        st.ser_bytes
    else
        @intCast(st.mem_bytes);
    if (!comptime supports(T, op)) {
        try ctx.out.print("{s}\t{s}\t{s}\tn/a\t{d}\t-\n", .{ ctx.ds.name, op.label(), T.name, bytes });
        return;
    }
    const v = ver[i].?;
    var total_ns: u64 = 0;
    var ops: u64 = 0;
    if (v.ns >= ctx.opts.budget_ns) {
        total_ns = v.ns;
        ops = v.ops;
    } else {
        var sink: u64 = 0;
        var k: u64 = 0;
        const wall = now(ctx.io);
        while (total_ns < ctx.opts.budget_ns and since(ctx.io, wall) < 4 * ctx.opts.budget_ns) : (k += 1) {
            const t = now(ctx.io);
            const s = call(T, op, st, sh, ctx.io, k);
            total_ns += since(ctx.io, t) -| s.excluded_ns;
            ops += s.ops;
            sink +%= s.sink;
        }
        std.mem.doNotOptimizeAway(sink);
    }
    const ns = @as(f64, @floatFromInt(total_ns)) / @as(f64, @floatFromInt(@max(ops, 1)));
    try ctx.out.print("{s}\t{s}\t{s}\t{f}\t{d}\t{d}\n", .{ ctx.ds.name, op.label(), T.name, round4(ns), bytes, v.checksum });
}

fn sizeRow(ctx: Ctx, comptime op: Op, sh: *const Shared, states: *States) !void {
    inline for (impls.types, 0..) |T, i| {
        const st = &states[i];
        if (st.maps.len > 0) {
            if (comptime supports(T, op)) {
                const b: f64 = if (op == .size_memory)
                    @floatFromInt(st.mem_bytes)
                else
                    @floatFromInt(st.ser_bytes);
                const per = b / @as(f64, @floatFromInt(sh.total_card));
                try ctx.out.print("{s}\t{s}\t{s}\t{f}\t{d:.0}\t{d}\n", .{ ctx.ds.name, op.label(), T.name, round4(per), b, sh.total_card });
            } else {
                try ctx.out.print("{s}\t{s}\t{s}\tn/a\t-\t-\n", .{ ctx.ds.name, op.label(), T.name });
            }
        }
    }
    try ctx.out.flush();
}

/// Prints `x` with 4 significant digits: fixed point from 0.001 up,
/// scientific below, so tiny per-member values (a 2^31-bit run costs C
/// sparsemap a few bytes in total) keep their digits.
const Sig4 = struct {
    x: f64,
    pub fn format(self: Sig4, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const x = self.x;
        if (x == 0) return w.writeAll("0");
        if (@abs(x) < 0.001) return w.print("{e:.3}", .{x});
        const digits: i32 = @intFromFloat(@floor(std.math.log10(@abs(x))));
        const decimals: usize = @intCast(@max(0, 3 - digits));
        return w.printFloat(x, .{ .mode = .decimal, .precision = decimals });
    }
};

fn round4(x: f64) Sig4 {
    return .{ .x = x };
}

test round4 {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("1235", try std.fmt.bufPrint(&buf, "{f}", .{round4(1234.56)}));
    try std.testing.expectEqualStrings("77.35", try std.fmt.bufPrint(&buf, "{f}", .{round4(77.35000000000001)}));
    try std.testing.expectEqualStrings("3.353e-8", try std.fmt.bufPrint(&buf, "{f}", .{round4(3.3527e-8)}));
}

test mix {
    try std.testing.expect(mix(mix(0, 0, 1), 1, 0) != mix(mix(0, 0, 0), 1, 1));
}
