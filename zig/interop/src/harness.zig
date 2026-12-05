//! Shared pieces of the C<->Zig interop tests and the differential soak:
//! the interesting regions of the universe, value pickers biased to
//! window edges, exact member comparison of a Zig map against a C map
//! (run by run, so a 2^43-bit run costs O(log) queries, not 2^43), and
//! adapters for the Zig API calls whose exact signature WP-Z is still
//! settling.

const std = @import("std");
const sparsemap = @import("sparsemap");
const cmap = @import("cmap.zig");
const refwire = @import("refwire.zig");
const zapi = @import("zapi.zig");

pub const SparseMap = sparsemap.SparseMap;
pub const CMap = cmap.CMap;
pub const Run = refwire.Run;
pub const Feature = zapi.Feature;

pub const max_u64: u64 = std.math.maxInt(u64);
/// The largest member, 2^64 - 2.
pub const max_member: u64 = max_u64 - 1;
pub const window: u64 = 2048;

/// Region bases a value picker centres on: zero, window multiples, the
/// 2^31 and 2^32 boundaries, 2^43 (the u64-run fix), 2^63, and the top
/// windows of the universe.
pub const bases = [_]u64{
    0,
    window * 7,
    (1 << 31) - window,
    1 << 32,
    1 << 43,
    1 << 63,
    max_u64 - (1 << 44),
    max_u64 - 4 * window,
};

/// A value near a random base, biased to window edges; can be
/// maxInt(u64).
pub fn pick(r: std.Random) u64 {
    const base = bases[r.uintLessThan(usize, bases.len)];
    const off: u64 = switch (r.uintLessThan(u8, 6)) {
        0 => r.uintLessThan(u64, 64),
        1 => r.uintLessThan(u64, 5) * window + 2047 * r.uintLessThan(u64, 2),
        2 => r.uintLessThan(u64, 5) * window + r.uintLessThan(u64, 3),
        3 => r.uintLessThan(u64, 1 << 20),
        else => r.uintLessThan(u64, 5 * window),
    };
    return base +| off;
}

/// A range length: short, window-sized, 5000, multi-window, 2^31 + 77,
/// or (rarely) 2^43 and a bit more, whole runs of 2^32 windows.  The C
/// library stores a 2^43-bit run as 4097 RLE chunks, and every C range
/// operation on such a map rewrites all of them (about 30 ms locally),
/// so the huge lengths are kept rare to leave the soak time for variety.
pub fn pickLen(r: std.Random) u64 {
    return switch (r.uintLessThan(u8, 64)) {
        0 => 1 << 43,
        1 => (1 << 43) + 1 + r.uintLessThan(u64, window),
        2...5 => (1 << 31) + 77,
        6...9 => 5000,
        10...13 => 4 * window,
        14...19 => 2047 + r.uintLessThan(u64, 3),
        20...27 => r.uintLessThan(u64, 20 * window),
        28...39 => r.uintLessThan(u64, 3 * window),
        else => 1 + r.uintLessThan(u64, 64),
    };
}

/// A half-open range [lo, hi) with hi <= maxInt(u64), possibly empty.
pub fn pickRange(r: std.Random) [2]u64 {
    const lo = pick(r);
    const hi = @min(lo +| pickLen(r), max_u64);
    if (r.uintLessThan(u8, 16) == 0) return .{ hi, lo }; // lo >= hi: a no-op
    return .{ lo, hi };
}

/// The members of a Zig map as maximal runs, found through the public
/// query API only: select(r) gives a run's start, and a binary search
/// over select finds its end, because select(r + k) == lo + k exactly
/// when [lo, lo + k] are all members.
pub fn zigRuns(gpa: std.mem.Allocator, m: *const SparseMap, out: *std.ArrayList(Run)) !void {
    out.clearRetainingCapacity();
    const card = m.cardinality();
    var r: u64 = 0;
    while (r < card) {
        const lo = m.select(r, true) orelse return error.SelectFailed;
        var good: u64 = 1;
        var bad: u64 = card - r + 1;
        // Gallop first, so a short run costs O(log run length).
        var step: u64 = 1;
        while (good + step < bad) : (step *|= 2) {
            const k = good + step;
            if (m.select(r + k - 1, true) == lo + (k - 1)) good = k else {
                bad = k;
                break;
            }
        }
        while (bad - good > 1) {
            const k = good + (bad - good) / 2;
            if (m.select(r + k - 1, true) == lo + (k - 1)) good = k else bad = k;
        }
        try out.append(gpa, .{ .lo = lo, .hi = lo + good });
        r += good;
    }
}

/// The members of a C map as maximal runs: its own serialized stream
/// read by the independent reference reader, then checked against the
/// C queries (each run full by sm_rank, the total by sm_cardinality, and
/// the run edges by sm_contains), so the result is the C library's
/// answer and not the reader's.
pub fn cRuns(gpa: std.mem.Allocator, m: CMap, out: *std.ArrayList(Run)) !void {
    const bytes = try m.serialize(gpa);
    defer gpa.free(bytes);
    try refwire.decodeRuns(gpa, bytes, out);
    if (refwire.runsCardinality(out.items) != m.cardinality()) return error.CRunsDisagree;
    // Check every run of a small map, a spread of runs of a large one.
    const stride = @max(1, out.items.len / 512);
    var i: usize = 0;
    while (i < out.items.len) : (i += stride) {
        const run = out.items[i];
        if (m.rankRange(run.lo, run.hi - 1, true) != run.hi - run.lo) return error.CRunsDisagree;
        if (run.lo > 0 and m.contains(run.lo - 1)) return error.CRunsDisagree;
        if (m.contains(run.hi)) return error.CRunsDisagree;
    }
}

/// Why two maps differ, for the failure report.
pub const Diff = struct {
    zig_card: u64,
    c_card: u64,
    /// Index of the first differing run, and the runs there (null past
    /// the end of that side).
    at: usize,
    zig_run: ?Run,
    c_run: ?Run,

    pub fn format(d: Diff, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("zig card {d} c card {d}; first differing run #{d}: zig ", .{ d.zig_card, d.c_card, d.at });
        try printRun(w, d.zig_run);
        try w.writeAll(" c ");
        try printRun(w, d.c_run);
    }
};

fn printRun(w: *std.Io.Writer, r: ?Run) std.Io.Writer.Error!void {
    if (r) |x| try w.print("[{d}, {d})", .{ x.lo, x.hi }) else try w.writeAll("none");
}

/// Scratch run lists reused across comparisons.
pub const Scratch = struct {
    zr: std.ArrayList(Run) = .empty,
    cr: std.ArrayList(Run) = .empty,

    pub fn deinit(s: *Scratch, gpa: std.mem.Allocator) void {
        s.zr.deinit(gpa);
        s.cr.deinit(gpa);
    }
};

/// Null when the Zig map and the C map hold exactly the same members,
/// else where they first differ.  Also requires the Zig map to pass its
/// own invariant check and the C map to pass sm_validate.
pub fn compare(gpa: std.mem.Allocator, s: *Scratch, z: *const SparseMap, cm: CMap) !?Diff {
    if (!z.validate()) return error.ZigInvalid;
    if (!cm.validate()) return error.CInvalid;
    try cRuns(gpa, cm, &s.cr);
    if (comptime Feature.select.enabled()) {
        try zigRuns(gpa, z, &s.zr);
    } else {
        try zigRunsByContains(gpa, z, s.cr.items, &s.zr);
    }
    const zc = z.cardinality();
    const cc = cm.cardinality();
    const n = @max(s.zr.items.len, s.cr.items.len);
    for (0..n) |i| {
        const a: ?Run = if (i < s.zr.items.len) s.zr.items[i] else null;
        const b: ?Run = if (i < s.cr.items.len) s.cr.items[i] else null;
        const same = a != null and b != null and a.?.lo == b.?.lo and a.?.hi == b.?.hi;
        if (!same) return .{ .zig_card = zc, .c_card = cc, .at = i, .zig_run = a, .c_run = b };
    }
    if (zc != cc) return .{ .zig_card = zc, .c_card = cc, .at = n, .zig_run = null, .c_run = null };
    return null;
}

/// Before the port has select: confirm each C run in the Zig map by
/// contains() at its edges and a sample inside, and report the run as
/// the Zig map's when all hold (a broken one as an empty run).  Weaker
/// than `zigRuns`; the cardinality check in `compare` covers the rest.
fn zigRunsByContains(gpa: std.mem.Allocator, z: *const SparseMap, c_runs: []const Run, out: *std.ArrayList(Run)) !void {
    out.clearRetainingCapacity();
    for (c_runs) |r| {
        const len = r.hi - r.lo;
        var ok = z.contains(r.lo) and z.contains(r.hi - 1) and !z.contains(r.hi);
        if (r.lo > 0) ok = ok and !z.contains(r.lo - 1);
        var k: u64 = 1;
        while (ok and k < len) : (k = k *| 3) ok = z.contains(r.lo + k);
        try out.append(gpa, if (ok) r else .{ .lo = r.lo, .hi = r.lo });
    }
}

/// Walk both maps member by member (Zig iterator against C
/// sm_next_member with a cursor); true when they agree.  For maps of at
/// most `limit` members; larger maps are compared by `compare` alone.
pub fn sameMemberWalk(z: *const SparseMap, cm: CMap, limit: u64) bool {
    if (comptime !Feature.iterator.enabled()) return true;
    if (z.cardinality() > limit) return true;
    var it = z.iterator();
    var cur: cmap.c.sm_cursor_t = .{ .offset = std.math.maxInt(usize), .start_idx = 0, .prev_offset = std.math.maxInt(usize) };
    var prev: u64 = cmap.idx_max;
    while (true) {
        const want = cmap.c.sm_next_member(cm.p, prev, &cur);
        const got = it.next();
        if (want == cmap.idx_max) return got == null;
        if (got != want) return false;
        prev = want;
    }
}

// ---------------------------------------------------------------------
// Adapters for API calls whose signature may vary while WP-Z lands it.
// Each returns error.Unsupported when the call is not present.
// ---------------------------------------------------------------------

pub const AdapterError = error{Unsupported};

fn ParamType(comptime name: []const u8, comptime i: usize) type {
    return @typeInfo(@TypeOf(@field(SparseMap, name))).@"fn".params[i].type.?;
}

/// Unwrap an error union or pass a plain value through.
fn unwrap(v: anytype) !Payload(@TypeOf(v)) {
    if (@typeInfo(@TypeOf(v)) == .error_union) return v;
    return v;
}

fn Payload(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .error_union => |eu| eu.payload,
        else => T,
    };
}

/// Serialize with the Zig writer into a fresh buffer owned by the
/// caller.  Supports serialize(self, []u8) returning the length (plain
/// or error union) and serialize(self, *std.Io.Writer).
pub fn zSerialize(gpa: std.mem.Allocator, m: *const SparseMap) ![]u8 {
    if (comptime !(Feature.serialize.enabled() and Feature.serialized_size.enabled())) {
        return error.Unsupported;
    }
    // The allocating form, checked against serializeInto and serializedSize.
    const buf = try m.serialize(gpa);
    errdefer gpa.free(buf);
    if (buf.len != m.serializedSize()) return error.SerializedSizeMismatch;
    const again = try gpa.alloc(u8, buf.len);
    defer gpa.free(again);
    if (m.serializeInto(again) != buf.len or !std.mem.eql(u8, again, buf)) {
        return error.SerializeIntoMismatch;
    }
    return buf;
}

/// Decode with the Zig reader.  The caller owns the result.
pub fn zDeserialize(gpa: std.mem.Allocator, bytes: []const u8) !SparseMap {
    if (comptime !Feature.deserialize.enabled()) return error.Unsupported;
    return SparseMap.deserialize(gpa, bytes);
}

/// The Zig map shifted by `offset`, as a new map owned by the caller.
/// Supports shifted(self, i64) and shifted(self, Allocator, i64).
pub fn zShifted(gpa: std.mem.Allocator, m: *const SparseMap, offset: i64) !SparseMap {
    if (comptime !@hasDecl(SparseMap, "shifted")) return error.Unsupported;
    const info = @typeInfo(@TypeOf(SparseMap.shifted)).@"fn";
    if (info.params.len == 3) return unwrap(m.shifted(gpa, offset));
    return unwrap(m.shifted(offset));
}

/// Split the Zig map at `idx`: `m` keeps the members below `idx`, the
/// returned map (owned by the caller) gets the rest.  Supports
/// split(self, idx) -> SparseMap, split(self, Allocator, idx) ->
/// SparseMap and split(self, idx, *SparseMap).
pub fn zSplit(gpa: std.mem.Allocator, m: *SparseMap, idx: u64) !SparseMap {
    if (comptime !@hasDecl(SparseMap, "split")) return error.Unsupported;
    const info = @typeInfo(@TypeOf(SparseMap.split)).@"fn";
    if (info.params.len == 3 and info.params[2].type.? == *SparseMap) {
        var other = SparseMap.init(gpa);
        errdefer other.deinit();
        _ = try unwrap(m.split(idx, &other));
        return other;
    }
    if (info.params.len == 3) return unwrap(m.split(gpa, idx));
    return unwrap(m.split(idx));
}

/// span(start, len, value) on the Zig map, or error.Unsupported.
pub fn zSpan(m: *const SparseMap, start: u64, len: u64, value: bool) !?u64 {
    if (comptime !@hasDecl(SparseMap, "span")) return error.Unsupported;
    const L = ParamType("span", 2);
    return unwrap(m.span(start, @as(L, @intCast(len)), value));
}
