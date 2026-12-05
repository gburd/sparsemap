//! Differential test: zroar against a sorted-array oracle.
//!
//! Random operation streams run into a zroar `Bitmap` and into a sorted
//! `std.ArrayList(u64)` that holds the set the bitmap is supposed to hold.
//! Every point operation's answer is compared as it happens; at checkpoints
//! the whole bitmap is compared (cardinality, isEmpty, minimum, maximum,
//! toArray, the iterator, and contains on every member and its neighbours)
//! and its layout is checked against the invariants DESIGN.md calls
//! load-bearing.  Between checkpoints the bitmap goes through the other
//! entry points: toBufferCopy + fromBuffer (.borrow and .own), fromBufferCopy
//! of an unaligned copy, clone, compact, cleanup, and the set operations
//! (And, Or, fastOr, the three in-place forms and the three fused
//! cardinalities) against a second random bitmap, after which the stream
//! continues on one of the results.  `compact` is also checked for the
//! canonical form DESIGN.md promises (equal sets, identical bytes).
//!
//! A second phase injects allocation failures (std.testing.FailingAllocator)
//! into `set`, then lifts them and keeps using the bitmap: after an
//! error.OutOfMemory the bitmap must still satisfy its invariants and hold
//! the oracle's set, give or take the value whose insert failed.  A third
//! phase fails each allocation of And, Or, fastOr, orInPlace, compact,
//! clone, fromSortedList and toArray in turn, checking the operands and
//! (through the DebugAllocator) that nothing leaks.
//!
//! Value streams mix: scattered (any u64), clustered (a random base plus a
//! small offset), dense (enough values under one high48 key to force bitmap
//! containers), and edge values (0, 65535, 65536, 2^48, 2^64 - 1, ...).
//!
//!     zroar-difftest [--seed N] [--seconds S] [--checks N] [--phase ops|oom|allocops|all]
//!
//! Prints a progress line per round and a final `checks` total.  The first
//! disagreement prints the seed, round and operation and exits 1.

const std = @import("std");
const zroar = @import("zroar");

const Bitmap = zroar.Bitmap;
const Oracle = std.ArrayList(u64);

var checks: u64 = 0;
var round_seed: u64 = 0;
var round_no: u64 = 0;
var op_no: u64 = 0;
/// Equal sets whose compacted buffers differed (see expectCanonical).
var noncanonical: u64 = 0;
/// OutOfMemory returns that left the bitmap with a full keys node or a full
/// array container (see knownOomDamage).
var oom_damaged: u64 = 0;

/// The known allocation-failure bug (REVIEW.md, repros oom_node_full and
/// oom_array_full): `set` and `orInPlace` insert first and grow after, so
/// an OutOfMemory from the growth leaves the keys node or an array
/// container full.  The next insert then trips an assertion or corrupts
/// memory, so a damaged bitmap is counted and no longer used.
fn knownOomDamage(bm: *const Bitmap) bool {
    const ks = bm.keys();
    if (ks.isFull()) return true;
    for (0..ks.numKeys()) |i| {
        const c = bm.getContainer(ks.val(i));
        if (c[1] == 0 and 4 + @as(usize, cardOf(c)) >= c[0]) return true;
    }
    return false;
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("DIFFTEST FAILED (seed 0x{x} round {d} op {d}): " ++ fmt ++ "\n", .{ round_seed, round_no, op_no } ++ args);
    std.process.exit(1);
}

fn expectEq(comptime what: []const u8, want: anytype, got: @TypeOf(want)) void {
    checks += 1;
    if (!std.meta.eql(want, got)) fail(what ++ ": want {any}, got {any}", .{ want, got });
}

// ---------------------------------------------------------------------------
// The oracle
// ---------------------------------------------------------------------------

fn oracleIndex(o: *const Oracle, x: u64) usize {
    return std.sort.lowerBound(u64, o.items, x, orderU64);
}

fn orderU64(a: u64, b: u64) std.math.Order {
    return std.math.order(a, b);
}

fn oracleContains(o: *const Oracle, x: u64) bool {
    const i = oracleIndex(o, x);
    return i < o.items.len and o.items[i] == x;
}

/// Inserts x; true when it was not present.
fn oracleAdd(gpa: std.mem.Allocator, o: *Oracle, x: u64) !bool {
    const i = oracleIndex(o, x);
    if (i < o.items.len and o.items[i] == x) return false;
    try o.insert(gpa, i, x);
    return true;
}

fn oracleRemove(o: *Oracle, x: u64) bool {
    const i = oracleIndex(o, x);
    if (i >= o.items.len or o.items[i] != x) return false;
    _ = o.orderedRemove(i);
    return true;
}

const SetOp = enum { and_, or_, andnot };

/// The sorted result of `a op b`.
fn oracleSetOp(gpa: std.mem.Allocator, a: []const u64, b: []const u64, op: SetOp) !Oracle {
    var out: Oracle = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len or j < b.len) {
        if (j >= b.len or (i < a.len and a[i] < b[j])) {
            if (op != .and_) try out.append(gpa, a[i]);
            i += 1;
        } else if (i >= a.len or b[j] < a[i]) {
            if (op == .or_) try out.append(gpa, b[j]);
            j += 1;
        } else {
            if (op != .andnot) try out.append(gpa, a[i]);
            i += 1;
            j += 1;
        }
    }
    return out;
}

// ---------------------------------------------------------------------------
// Values
// ---------------------------------------------------------------------------

const edge_values = [_]u64{
    0,                     1,                     2,                     63,
    64,                    65535,                 65536,                 65537,
    131071,                131072,                (1 << 32) - 1,         1 << 32,
    (1 << 48) - 1,         1 << 48,               (1 << 48) + 1,         0xFFFF_FFFF_FFFE_FFFF,
    0xFFFF_FFFF_FFFF_0000, 0xFFFF_FFFF_FFFF_0001, 0xFFFF_FFFF_FFFF_F7FF, 0xFFFF_FFFF_FFFF_FFFD,
    0xFFFF_FFFF_FFFF_FFFE, 0xFFFF_FFFF_FFFF_FFFF,
};

const Profile = enum { scattered, clustered, dense, edge, mixed };

const Gen = struct {
    rnd: std.Random,
    profile: Profile,
    /// Bases the clustered and dense profiles draw near; fixed per round so
    /// values collide often enough for removes and repeats to matter.
    bases: [4]u64,

    fn init(rnd: std.Random, profile: Profile) Gen {
        var g: Gen = .{ .rnd = rnd, .profile = profile, .bases = undefined };
        for (&g.bases, 0..) |*b, i| b.* = switch (i) {
            0 => 0,
            1 => 0xFFFF_FFFF_FFFF_FFFF - (1 << 20),
            else => rnd.int(u64) & ~@as(u64, 0xFFFF),
        };
        return g;
    }

    fn next(g: *Gen) u64 {
        const p: Profile = if (g.profile == .mixed)
            g.rnd.enumValue(Profile)
        else
            g.profile;
        return switch (p) {
            .scattered => g.rnd.int(u64),
            .clustered => g.bases[g.rnd.uintLessThan(usize, 4)] +% g.rnd.uintLessThan(u64, 1 << 20),
            .dense => g.bases[g.rnd.uintLessThan(usize, 2)] +% g.rnd.uintLessThan(u64, 1 << 17),
            .edge, .mixed => edge_values[g.rnd.uintLessThan(usize, edge_values.len)] +%
                (g.rnd.uintLessThan(u64, 3) -% 1),
        };
    }
};

// ---------------------------------------------------------------------------
// Layout invariants, through the public keys()/getContainer() views
// ---------------------------------------------------------------------------

const Span = struct { off: usize, len: usize };

fn spanLess(_: void, a: Span, b: Span) bool {
    return a.off < b.off;
}

fn cardOf(c: []const u16) u32 {
    return @as(u32, c[2]) | (@as(u32, c[3]) << 16);
}

/// The invariants DESIGN.md states: key 0 present, keys ascending and
/// masked, offsets 4-aligned beyond the node and inside the in-use region,
/// containers 4-aligned in size and pairwise disjoint, array payloads
/// strictly ascending with the free slot, bitmap cardinalities equal to
/// their popcount, and the total equal to getCardinality().
fn checkInvariants(gpa: std.mem.Allocator, bm: *const Bitmap) !void {
    const ks = bm.keys();
    const n = ks.numKeys();
    expectEq("key 0 present", true, n >= 1 and ks.key(0) == 0);
    expectEq("node size aligned", @as(usize, 0), ks.size() % 4);
    // DESIGN.md: the node grows as soon as it fills, so it is never
    // observed full; Keys.set relies on that.
    if (ks.isFull()) fail("keys node full: {d} keys, room for {d}", .{ n, ks.maxKeys() });
    const spans = try gpa.alloc(Span, n);
    defer gpa.free(spans);
    var total: u64 = 0;
    for (0..n) |i| {
        const k = ks.key(i);
        if (i > 0 and k <= ks.key(i - 1)) fail("keys not ascending at {d}", .{i});
        if (k & zroar.key_mask != k) fail("key {x} not masked", .{k});
        const off = ks.val(i);
        if (off % 4 != 0 or off < ks.size() or off + 4 > bm.data.len)
            fail("key {d} offset {d} bad (node {d}, len {d})", .{ i, off, ks.size(), bm.data.len });
        const sz = bm.data[off];
        if (sz % 4 != 0 or off + sz > bm.data.len) fail("container {d} size {d} bad", .{ i, sz });
        const c = bm.getContainer(off);
        const card = cardOf(c);
        switch (c[1]) {
            0 => {
                if (4 + @as(usize, card) >= sz) fail("array container {d} full or overfull: card {d} size {d}", .{ i, card, sz });
                const vals = c[4..][0..card];
                var j: usize = 1;
                while (j < vals.len) : (j += 1) {
                    if (vals[j] <= vals[j - 1]) fail("array container {d} unsorted at {d}", .{ i, j });
                }
            },
            1 => {
                if (sz != 4100) fail("bitmap container {d} size {d}", .{ i, sz });
                const words: [*]const u64 = @ptrCast(@alignCast(c[4..].ptr));
                var pop: u32 = 0;
                for (words[0..1024]) |w| pop += @popCount(w);
                if (pop != card) fail("bitmap container {d}: card {d} popcount {d}", .{ i, card, pop });
            },
            else => fail("container {d} type {d}", .{ i, c[1] }),
        }
        total += card;
        spans[i] = .{ .off = off, .len = sz };
    }
    std.mem.sort(Span, spans, {}, spanLess);
    var si: usize = 1;
    while (si < n) : (si += 1) {
        const i = si;
        if (spans[i - 1].off + spans[i - 1].len > spans[i].off)
            fail("containers overlap at offsets {d} and {d}", .{ spans[i - 1].off, spans[i].off });
    }
    expectEq("cardinality vs headers", total, bm.getCardinality());
}

/// Compares everything observable about `bm` with the oracle.
fn compareAll(gpa: std.mem.Allocator, bm: *const Bitmap, o: *const Oracle) !void {
    try checkInvariants(gpa, bm);
    const items = o.items;
    expectEq("getCardinality", @as(u64, items.len), bm.getCardinality());
    expectEq("isEmpty", items.len == 0, bm.isEmpty());
    expectEq("minimum", if (items.len == 0) null else @as(?u64, items[0]), bm.minimum());
    expectEq("maximum", if (items.len == 0) null else @as(?u64, items[items.len - 1]), bm.maximum());

    const arr = try bm.toArray(gpa);
    defer gpa.free(arr);
    checks += arr.len;
    if (!std.mem.eql(u64, items, arr)) fail("toArray differs (len {d} vs {d})", .{ items.len, arr.len });

    var it = bm.iterator();
    for (items, 0..) |want, i| {
        const got = it.next() orelse fail("iterator ended at {d} of {d}", .{ i, items.len });
        if (got != want) fail("iterator[{d}]: want {d} got {d}", .{ i, want, got });
    }
    if (it.next()) |extra| fail("iterator yields extra value {d}", .{extra});
    checks += items.len + 1;

    for (items) |x| {
        if (!bm.contains(x)) fail("contains({d}) false for a member", .{x});
        const lo = x -% 1;
        const hi = x +% 1;
        if (bm.contains(lo) != oracleContains(o, lo)) fail("contains({d}) wrong", .{lo});
        if (bm.contains(hi) != oracleContains(o, hi)) fail("contains({d}) wrong", .{hi});
    }
    checks += 3 * items.len;
}

// ---------------------------------------------------------------------------
// Phase 1: operation streams
// ---------------------------------------------------------------------------

const Subject = struct {
    bm: Bitmap,
    o: Oracle,

    fn deinit(s: *Subject, gpa: std.mem.Allocator) void {
        s.bm.deinit();
        s.o.deinit(gpa);
    }
};

fn randomSubject(gpa: std.mem.Allocator, rnd: std.Random, profile: Profile, n: usize) !Subject {
    var s: Subject = .{ .bm = try Bitmap.init(gpa), .o = .empty };
    errdefer s.deinit(gpa);
    var g = Gen.init(rnd, profile);
    // Half the time build through fromSortedList, which takes another path.
    if (rnd.boolean()) {
        for (0..n) |_| _ = try oracleAdd(gpa, &s.o, g.next());
        s.bm.deinit();
        s.bm = try Bitmap.fromSortedList(gpa, s.o.items);
    } else {
        for (0..n) |_| {
            const x = g.next();
            expectEq("set (build)", try oracleAdd(gpa, &s.o, x), try s.bm.set(x));
        }
    }
    return s;
}

/// Replaces `s.bm` with a reopened copy of itself, by one of the buffer
/// entry points, and checks the copy against the oracle.
fn roundTrip(gpa: std.mem.Allocator, rnd: std.Random, s: *Subject, keep: *?[]align(8) u8) !void {
    const buf = try s.bm.toBufferCopy(gpa);
    switch (rnd.uintLessThan(u8, 4)) {
        0 => {
            // Borrowed: the copy must outlive the bitmap, so park it.
            var reopened = try Bitmap.fromBuffer(gpa, buf, .borrow);
            try compareAll(gpa, &reopened, &s.o);
            // Remove/cleanup need an owned buffer; set copies it itself.
            if (rnd.boolean()) try reopened.ensureOwned();
            s.bm.deinit();
            s.bm = reopened;
            if (keep.*) |old| gpa.free(old);
            keep.* = buf;
            if (!s.bm.owned) {
                // The first set must copy out and leave `buf` untouched.
                const before = try gpa.dupe(u8, buf);
                defer gpa.free(before);
                const x = rnd.int(u64);
                expectEq("set (borrowed)", try oracleAdd(gpa, &s.o, x), try s.bm.set(x));
                expectEq("borrowed buffer untouched", true, std.mem.eql(u8, before, buf));
            }
        },
        1 => {
            s.bm.deinit();
            s.bm = try Bitmap.fromBuffer(gpa, buf, .own);
        },
        2 => {
            // Unaligned input goes through fromBufferCopy.
            defer gpa.free(buf);
            const shifted = try gpa.alloc(u8, buf.len + 1);
            defer gpa.free(shifted);
            @memcpy(shifted[1..], buf);
            s.bm.deinit();
            s.bm = try Bitmap.fromBufferCopy(gpa, shifted[1..]);
        },
        else => {
            defer gpa.free(buf);
            const c = try s.bm.clone();
            s.bm.deinit();
            s.bm = c;
        },
    }
    try compareAll(gpa, &s.bm, &s.o);
}

/// Runs every set operation of `s` against a fresh random bitmap and checks
/// each result; then `s` continues as one of them.
fn setOps(gpa: std.mem.Allocator, rnd: std.Random, s: *Subject, profile: Profile) !void {
    var other = try randomSubject(gpa, rnd, profile, rnd.uintLessThan(usize, 4000));
    defer other.deinit(gpa);
    try compareAll(gpa, &other.bm, &other.o);

    var want_and = try oracleSetOp(gpa, s.o.items, other.o.items, .and_);
    defer want_and.deinit(gpa);
    var want_or = try oracleSetOp(gpa, s.o.items, other.o.items, .or_);
    defer want_or.deinit(gpa);
    var want_andnot = try oracleSetOp(gpa, s.o.items, other.o.items, .andnot);
    defer want_andnot.deinit(gpa);

    expectEq("andCardinality", @as(u64, want_and.items.len), Bitmap.andCardinality(&s.bm, &other.bm));
    expectEq("orCardinality", @as(u64, want_or.items.len), Bitmap.orCardinality(&s.bm, &other.bm));
    expectEq("andNotCardinality", @as(u64, want_andnot.items.len), Bitmap.andNotCardinality(&s.bm, &other.bm));

    var r_and = try Bitmap.And(gpa, &s.bm, &other.bm);
    defer r_and.deinit();
    try compareAll(gpa, &r_and, &want_and);
    var r_or = try Bitmap.Or(gpa, &s.bm, &other.bm);
    defer r_or.deinit();
    try compareAll(gpa, &r_or, &want_or);
    var r_fast = try Bitmap.fastOr(gpa, &.{ &s.bm, &other.bm });
    defer r_fast.deinit();
    try compareAll(gpa, &r_fast, &want_or);

    var ip_and = try s.bm.clone();
    defer ip_and.deinit();
    ip_and.andInPlace(&other.bm);
    try compareAll(gpa, &ip_and, &want_and);
    var ip_or = try s.bm.clone();
    defer ip_or.deinit();
    try ip_or.orInPlace(&other.bm);
    try compareAll(gpa, &ip_or, &want_or);
    var ip_andnot = try s.bm.clone();
    defer ip_andnot.deinit();
    ip_andnot.andNotInPlace(&other.bm);
    try compareAll(gpa, &ip_andnot, &want_andnot);

    // DESIGN.md: compact is the canonicalizer, so equal sets compact to
    // identical bytes whatever built them.
    try expectCanonical(&.{ &r_or, &r_fast, &ip_or });
    try expectCanonical(&.{ &r_and, &ip_and });

    // Continue on one of the results, so later mutations exercise bitmaps
    // that the set operations laid out.
    const pick = rnd.uintLessThan(u8, 7);
    const src: *Bitmap = switch (pick) {
        0 => &r_and,
        1 => &r_or,
        2 => &r_fast,
        3 => &ip_and,
        4 => &ip_or,
        5 => &ip_andnot,
        else => return,
    };
    const want: *Oracle = switch (pick) {
        0, 3 => &want_and,
        1, 2, 4 => &want_or,
        else => &want_andnot,
    };
    s.bm.deinit();
    s.bm = src.*;
    src.* = try Bitmap.init(gpa);
    s.o.clearRetainingCapacity();
    try s.o.appendSlice(gpa, want.items);
}

/// Compacts copies of `bms` (which must hold equal sets) and requires
/// byte-identical buffers.
fn expectCanonical(bms: []const *Bitmap) !void {
    var first = try bms[0].clone();
    defer first.deinit();
    try first.compact();
    for (bms[1..]) |bm| {
        var c = try bm.clone();
        defer c.deinit();
        try c.compact();
        checks += 1;
        // A known finding (REVIEW.md, repro compact_not_canonical): equal
        // sets can compact to different layouts.  Counted, not fatal, so
        // the soak keeps looking for other bugs; the contents were already
        // checked against the oracle.
        if (!std.mem.eql(u8, first.toBuffer(), c.toBuffer())) noncanonical += 1;
    }
}

fn opsRound(gpa: std.mem.Allocator, rnd: std.Random) !void {
    const profile = rnd.enumValue(Profile);
    const nops = 1000 + rnd.uintLessThan(usize, 20000);
    var s = try randomSubject(gpa, rnd, profile, rnd.uintLessThan(usize, 3000));
    defer s.deinit(gpa);
    var keep: ?[]align(8) u8 = null;
    defer if (keep) |k| gpa.free(k);
    var g = Gen.init(rnd, profile);

    op_no = 0;
    while (op_no < nops) : (op_no += 1) {
        const r = rnd.uintLessThan(u32, 1000);
        if (r < 450) {
            const x = g.next();
            expectEq("set", try oracleAdd(gpa, &s.o, x), try s.bm.set(x));
        } else if (r < 650) {
            const x = if (s.o.items.len > 0 and rnd.boolean())
                s.o.items[rnd.uintLessThan(usize, s.o.items.len)]
            else
                g.next();
            if (!s.bm.owned) try s.bm.ensureOwned();
            expectEq("remove", oracleRemove(&s.o, x), s.bm.remove(x));
        } else if (r < 990) {
            const x = g.next();
            expectEq("contains", oracleContains(&s.o, x), s.bm.contains(x));
        } else if (r < 993) {
            try compareAll(gpa, &s.bm, &s.o);
        } else if (r < 995) {
            try roundTrip(gpa, rnd, &s, &keep);
        } else if (r < 997) {
            try s.bm.compact();
            try compareAll(gpa, &s.bm, &s.o);
        } else if (r < 998) {
            if (!s.bm.owned) try s.bm.ensureOwned();
            s.bm.cleanup();
            try compareAll(gpa, &s.bm, &s.o);
        } else {
            try setOps(gpa, rnd, &s, profile);
        }
    }
    try compareAll(gpa, &s.bm, &s.o);
}

// ---------------------------------------------------------------------------
// Phase 2: allocation failure in set, then recovery
// ---------------------------------------------------------------------------

/// Builds a bitmap through a FailingAllocator that fails allocation number
/// `fail_at` and every remap (so growth must allocate); when `set` reports
/// OutOfMemory, lifts the failure and keeps inserting.  The bitmap must
/// stay valid and agree with the oracle throughout.
fn oomRound(gpa: std.mem.Allocator, rnd: std.Random, fail_at: usize) !bool {
    var fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_at, .resize_fail_index = 0 });
    const a = fa.allocator();
    var bm = Bitmap.init(a) catch return false;
    defer bm.deinit();
    var o: Oracle = .empty;
    defer o.deinit(gpa);
    var g = Gen.init(rnd, rnd.enumValue(Profile));

    var failed = false;
    op_no = 0;
    while (op_no < 6000) : (op_no += 1) {
        const x = g.next();
        if (bm.set(x)) |added| {
            expectEq("set (oom phase)", try oracleAdd(gpa, &o, x), added);
        } else |err| {
            expectEq("set error", error.OutOfMemory, err);
            failed = true;
            if (knownOomDamage(&bm)) {
                oom_damaged += 1;
                return true;
            }
            // The failed value may or may not have landed; adopt whatever
            // the bitmap says so the comparison stays exact afterwards.
            if (bm.contains(x)) _ = try oracleAdd(gpa, &o, x);
            fa.fail_index = std.math.maxInt(usize);
            try compareAll(gpa, &bm, &o);
        }
    }
    try compareAll(gpa, &bm, &o);
    return failed;
}

// ---------------------------------------------------------------------------
// Phase 3: allocation failure in the other allocating operations
// ---------------------------------------------------------------------------

const AllocOp = enum { and_, or_, fast_or, or_in_place, compact, clone, from_sorted, to_array };

/// Runs `op` once through a FailingAllocator that fails allocation number
/// `fail_at`.  Returns false once `fail_at` is past the operation's last
/// allocation (the run succeeded).  On failure the inputs must still hold
/// their sets (orInPlace may leave `a` holding any superset of a that is a
/// subset of a | b, and valid), and the DebugAllocator must see no leak.
fn allocOpOnce(gpa: std.mem.Allocator, a_s: *Subject, b_s: *Subject, op: AllocOp, fail_at: usize) !bool {
    var fa = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_at });
    const fal = fa.allocator();
    // Operands live in the failing allocator too, so growth inside the
    // operation draws from it.
    var a = try Bitmap.fromBufferCopy(gpa, a_s.bm.toBuffer());
    a.allocator = fal;
    defer a.deinit();
    const b = &b_s.bm;
    var want_or = try oracleSetOp(gpa, a_s.o.items, b_s.o.items, .or_);
    defer want_or.deinit(gpa);
    var want_and = try oracleSetOp(gpa, a_s.o.items, b_s.o.items, .and_);
    defer want_and.deinit(gpa);
    const result: anyerror!void = switch (op) {
        .and_ => blk: {
            var r = Bitmap.And(fal, &a, b) catch |e| break :blk e;
            defer r.deinit();
            try compareAll(gpa, &r, &want_and);
        },
        .or_ => blk: {
            var r = Bitmap.Or(fal, &a, b) catch |e| break :blk e;
            defer r.deinit();
            try compareAll(gpa, &r, &want_or);
        },
        .fast_or => blk: {
            var r = Bitmap.fastOr(fal, &.{ &a, b }) catch |e| break :blk e;
            defer r.deinit();
            try compareAll(gpa, &r, &want_or);
        },
        .or_in_place => blk: {
            a.orInPlace(b) catch |e| break :blk e;
            try compareAll(gpa, &a, &want_or);
        },
        .compact => blk: {
            a.compact() catch |e| break :blk e;
        },
        .clone => blk: {
            var r = a.clone() catch |e| break :blk e;
            defer r.deinit();
            try compareAll(gpa, &r, &a_s.o);
        },
        .from_sorted => blk: {
            var r = Bitmap.fromSortedList(fal, a_s.o.items) catch |e| break :blk e;
            defer r.deinit();
            try compareAll(gpa, &r, &a_s.o);
        },
        .to_array => blk: {
            const arr = a.toArray(fal) catch |e| break :blk e;
            fal.free(arr);
        },
    };
    if (result) |_| {
        try compareAll(gpa, &a, if (op == .or_in_place) &want_or else &a_s.o);
        return false;
    } else |err| {
        if (err != error.OutOfMemory) fail("alloc-op {s}: error {s}", .{ @tagName(op), @errorName(err) });
        checks += 1;
        if (knownOomDamage(&a)) {
            oom_damaged += 1;
            damaged_by_op[@intFromEnum(op)] += 1;
            return true;
        }
        try checkInvariants(gpa, &a);
        if (op == .or_in_place) {
            // Partial union: a must be a superset of a and a subset of a | b.
            for (a_s.o.items) |x| if (!a.contains(x)) fail("orInPlace OOM lost member {d}", .{x});
            const arr = try a.toArray(gpa);
            defer gpa.free(arr);
            for (arr) |x| if (!oracleContains(&want_or, x)) fail("orInPlace OOM invented {d}", .{x});
            checks += arr.len + a_s.o.items.len;
        } else {
            try compareAll(gpa, &a, &a_s.o);
        }
        return true;
    }
}

/// oom-damaged, split by the operation that returned the error.
var damaged_by_op = [_]u64{0} ** std.enums.values(AllocOp).len;

fn allocOpsRound(gpa: std.mem.Allocator, rnd: std.Random) !void {
    const profile = rnd.enumValue(Profile);
    var a_s = try randomSubject(gpa, rnd, profile, rnd.uintLessThan(usize, 3000));
    defer a_s.deinit(gpa);
    var b_s = try randomSubject(gpa, rnd, profile, rnd.uintLessThan(usize, 3000));
    defer b_s.deinit(gpa);
    for (std.enums.values(AllocOp)) |op| {
        var fail_at: usize = 0;
        op_no = @intFromEnum(op);
        while (try allocOpOnce(gpa, &a_s, &b_s, op, fail_at)) fail_at += 1;
    }
}

// ---------------------------------------------------------------------------
// Driver
// ---------------------------------------------------------------------------

const Phase = enum { ops, oom, allocops, all };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var seed: u64 = 1;
    var seconds: u64 = 10;
    var max_checks: u64 = std.math.maxInt(u64);
    var phase: Phase = .all;
    var i: usize = 1;
    while (i + 1 < args.len) : (i += 2) {
        const k = args[i];
        const v = args[i + 1];
        if (std.mem.eql(u8, k, "--seed")) {
            seed = try std.fmt.parseInt(u64, v, 0);
        } else if (std.mem.eql(u8, k, "--seconds")) {
            seconds = try std.fmt.parseInt(u64, v, 10);
        } else if (std.mem.eql(u8, k, "--checks")) {
            max_checks = try std.fmt.parseInt(u64, v, 10);
        } else if (std.mem.eql(u8, k, "--phase")) {
            phase = std.meta.stringToEnum(Phase, v) orelse return error.BadPhase;
        } else return error.BadArgument;
    }

    var debug_alloc: std.heap.DebugAllocator(.{}) = .init;
    const gpa = debug_alloc.allocator();
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    var oom_failures: u64 = 0;
    var last_print: u64 = 0;
    while (true) : (round_no += 1) {
        round_seed = seed +% round_no *% 0x9E37_79B9_7F4A_7C15;
        var prng = std.Random.DefaultPrng.init(round_seed);
        const rnd = prng.random();
        const kind: Phase = switch (phase) {
            .all => switch (round_no % 4) {
                0, 1 => .ops,
                2 => .allocops,
                else => .oom,
            },
            else => phase,
        };
        if (kind == .allocops) {
            try allocOpsRound(gpa, rnd);
        } else if (kind == .oom) {
            if (try oomRound(gpa, rnd, 1 + rnd.uintLessThan(usize, 40))) oom_failures += 1;
        } else {
            try opsRound(gpa, rnd);
        }
        const elapsed: u64 = @intCast(start.untilNow(io).raw.toSeconds());
        if (elapsed >= last_print + 30) {
            last_print = elapsed;
            std.debug.print("seed 0x{x} rounds {d} checks {d} oom-recoveries {d} oom-damaged {d} noncanonical-compacts {d} elapsed {d}s\n", .{ seed, round_no + 1, checks, oom_failures, oom_damaged, noncanonical, elapsed });
        }
        if (elapsed >= seconds or checks >= max_checks) break;
    }
    if (debug_alloc.deinit() == .leak) fail("allocator reports a leak", .{});
    for (std.enums.values(AllocOp), damaged_by_op) |op, n| {
        if (n > 0) std.debug.print("oom-damaged after {s}: {d}\n", .{ @tagName(op), n });
    }
    std.debug.print("DONE seed 0x{x} rounds {d} checks {d} oom-recoveries {d} oom-damaged {d} noncanonical-compacts {d} failures 0\n", .{ seed, round_no + 1, checks, oom_failures, oom_damaged, noncanonical });
}
