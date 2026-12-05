//! Datasets: every input the driver measures, as sorted unique member lists
//! plus a query stream.
//!
//! Five sources:
//!
//!   - `file`: gen.py's `<name>.pos.bin` / `<name>.q.bin` pair (the
//!     succinct shapes); both are a little-endian u64 count followed by
//!     that many little-endian u64 values.
//!   - `realdata`: a CRoaring realdata directory, every `*.txt` file one
//!     bitmap of comma-separated u32, read in name order exactly as
//!     zroar's bench/datasets.zig reads them.
//!   - `oltp`: zroar's OLTP shape, 200 Zipf-sized posting lists over 10^7
//!     auto-increment row-ids (same constants as zroar's datasets.zig;
//!     the PRNG stream is ours, so the lists are not byte-identical to
//!     zroar's).
//!   - `sparse64`: 100,000 values spread over [2^48, 2^64 - 1).
//!   - `longruns`: one run of 2^31 + 1000 members at 2^40 (the partner
//!     set's run starts 2^30 later).
//!     Stored as ranges, never expanded: an implementation without range
//!     insertion must add 2^32 members one by one.
//!
//! A dataset is a list of bitmaps (`sets`).  The single-map rows use
//! `sets[0]`; the pairwise rows (union, intersection, difference) pair
//! `sets[i]` with `sets[i + 1]`, like CRoaring's realdata benchmarks.
//! Single-file datasets get a second set derived from the first (see
//! `partnerOf`), so every dataset has at least one pair.

const std = @import("std");

pub const Error = error{ BadFile, ValueTooLarge, OutOfMemory } ||
    std.Io.Dir.ReadFileAllocError || std.Io.Dir.OpenError || std.Io.Dir.Iterator.Error;

/// One bitmap's members: either an explicit sorted list or, for
/// `longruns`, half-open ranges.
pub const Set = struct {
    members: []u64 = &.{},
    ranges: []const [2]u64 = &.{},

    pub fn cardinality(s: Set) u64 {
        if (s.ranges.len == 0) return s.members.len;
        var n: u64 = 0;
        for (s.ranges) |r| n += r[1] - r[0];
        return n;
    }

    /// The i-th member in ascending order.
    pub fn member(s: Set, i: u64) u64 {
        if (s.ranges.len == 0) return s.members[@intCast(i)];
        var k = i;
        for (s.ranges) |r| {
            if (k < r[1] - r[0]) return r[0] + k;
            k -= r[1] - r[0];
        }
        unreachable; // callers pass i < cardinality()
    }
};

pub const Dataset = struct {
    name: []const u8,
    sets: []Set,
    queries: []u64,
    /// Members are below this; select queries draw ranks below
    /// `sets[0].cardinality()`.
    universe: u64,

    pub fn deinit(d: *Dataset, gpa: std.mem.Allocator) void {
        for (d.sets) |s| {
            gpa.free(s.members);
            gpa.free(s.ranges);
        }
        gpa.free(d.sets);
        gpa.free(d.queries);
        gpa.free(d.name);
    }
};

/// Queries every generated dataset carries (gen.py writes 10^6 as well).
const n_queries: usize = 1_000_000;

/// Reads a "u64 count + values" file.  The caller owns the result.
pub fn readU64File(io: std.Io, gpa: std.mem.Allocator, path: []const u8) Error![]u64 {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
    defer gpa.free(bytes);
    if (bytes.len < 8) return error.BadFile;
    const n = std.mem.readInt(u64, bytes[0..8], .little);
    if (bytes.len - 8 != n * 8) return error.BadFile;
    const out = try gpa.alloc(u64, @intCast(n));
    for (out, 0..) |*v, i| v.* = std.mem.readInt(u64, bytes[8 + 8 * i ..][0..8], .little);
    return out;
}

/// `dir/uniform-u100-d0.1.pos.bin` -> `uniform-u100-d0.1`.
pub fn datasetName(path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    const suffix = ".pos.bin";
    if (std.mem.endsWith(u8, base, suffix)) return base[0 .. base.len - suffix.len];
    return base;
}

/// The partner set of a single-file dataset: `members` shifted up by one
/// position, keeping those still below `universe`, plus every 3rd member
/// unshifted.  So the pair overlaps a lot (about a third of the members,
/// plus whatever adjacent pairs there are) and differs a lot, and runs in
/// `members` stay runs in the partner.
fn partnerOf(gpa: std.mem.Allocator, members: []const u64, universe: u64) ![]u64 {
    var out: std.ArrayList(u64) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, members.len + members.len / 3 + 1);
    for (members, 0..) |m, i| {
        if (i % 3 == 0) out.appendAssumeCapacity(m);
        if (m + 1 < universe) out.appendAssumeCapacity(m + 1);
    }
    std.mem.sort(u64, out.items, {}, std.sort.asc(u64));
    const n = dedup(out.items);
    out.shrinkRetainingCapacity(n);
    return out.toOwnedSlice(gpa);
}

/// Loads a gen.py dataset from its `.pos.bin` path.
pub fn loadFile(io: std.Io, gpa: std.mem.Allocator, pos_path: []const u8, universe: u64) !Dataset {
    const members = try readU64File(io, gpa, pos_path);
    errdefer gpa.free(members);
    const q_path = try std.fmt.allocPrint(gpa, "{s}.q.bin", .{pos_path[0 .. pos_path.len - ".pos.bin".len]});
    defer gpa.free(q_path);
    const queries = try readU64File(io, gpa, q_path);
    errdefer gpa.free(queries);
    const partner = try partnerOf(gpa, members, universe);
    errdefer gpa.free(partner);
    const sets = try gpa.alloc(Set, 2);
    sets[0] = .{ .members = members };
    sets[1] = .{ .members = partner };
    return .{
        .name = try gpa.dupe(u8, datasetName(pos_path)),
        .sets = sets,
        .queries = queries,
        .universe = universe,
    };
}

/// Loads a CRoaring realdata directory.  Queries are uniform over
/// [0, max value + 1), drawn from a fixed seed.
pub fn loadRealdata(io: std.Io, gpa: std.mem.Allocator, dir_path: []const u8) !Dataset {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".txt")) continue;
        try names.append(gpa, try gpa.dupe(u8, entry.name));
    }
    if (names.items.len < 2) return error.BadFile;
    // Directory order is arbitrary and the pairwise rows pair neighbours,
    // so fix the order (as zroar's datasets.zig does).
    std.mem.sort([]u8, names.items, {}, lessThanName);

    const sets = try gpa.alloc(Set, names.items.len);
    var done: usize = 0;
    errdefer {
        for (sets[0..done]) |s| gpa.free(s.members);
        gpa.free(sets);
    }
    var max: u64 = 0;
    for (names.items, 0..) |name, i| {
        const bytes = try dir.readFileAlloc(io, name, gpa, .limited(1 << 28));
        defer gpa.free(bytes);
        sets[i] = .{ .members = try parseValues(gpa, bytes) };
        done += 1;
        const m = sets[i].members;
        if (m.len > 0) max = @max(max, m[m.len - 1]);
    }
    return .{
        .name = try gpa.dupe(u8, std.fs.path.basename(dir_path)),
        .sets = sets,
        .queries = try uniformQueries(gpa, 0x5EED_0001, 0, max + 1),
        .universe = max + 1,
    };
}

fn lessThanName(_: void, a: []u8, b: []u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Parses comma-separated decimal u32 values (as CRoaring's loader reads
/// realdata), then sorts and deduplicates them.
fn parseValues(gpa: std.mem.Allocator, bytes: []const u8) ![]u64 {
    var vals: std.ArrayList(u64) = .empty;
    errdefer vals.deinit(gpa);
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] < '0' or bytes[i] > '9') {
            i += 1;
            continue;
        }
        var v: u64 = 0;
        while (i < bytes.len and bytes[i] >= '0' and bytes[i] <= '9') : (i += 1) {
            v = v * 10 + (bytes[i] - '0');
            if (v > std.math.maxInt(u32)) return error.ValueTooLarge;
        }
        try vals.append(gpa, v);
    }
    std.mem.sort(u64, vals.items, {}, std.sort.asc(u64));
    vals.shrinkRetainingCapacity(dedup(vals.items));
    return vals.toOwnedSlice(gpa);
}

/// Compacts a sorted slice in place; returns the number of distinct values.
fn dedup(vals: []u64) usize {
    var w: usize = 0;
    for (vals) |v| {
        if (w > 0 and vals[w - 1] == v) continue;
        vals[w] = v;
        w += 1;
    }
    return w;
}

fn uniformQueries(gpa: std.mem.Allocator, seed: u64, lo: u64, hi: u64) ![]u64 {
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();
    const q = try gpa.alloc(u64, n_queries);
    for (q) |*v| v.* = lo + rnd.uintLessThan(u64, hi - lo);
    return q;
}

/// zroar's OLTP index: list i of 200 has max(8, 500000 / (i+1)^1.07)
/// draws over [0, 10^7), deduplicated (constants from zroar's
/// bench/datasets.zig).
pub fn loadOltp(gpa: std.mem.Allocator) !Dataset {
    const rows: u64 = 10_000_000;
    const lists: usize = 200;
    var prng = std.Random.DefaultPrng.init(0x0C71_9A5E);
    const rnd = prng.random();
    const sets = try gpa.alloc(Set, lists);
    var done: usize = 0;
    errdefer {
        for (sets[0..done]) |s| gpa.free(s.members);
        gpa.free(sets);
    }
    for (sets, 0..) |*s, i| {
        const rank: f64 = @floatFromInt(i + 1);
        const size = @max(8, @as(usize, @intFromFloat(500_000.0 / std.math.pow(f64, rank, 1.07))));
        const buf = try gpa.alloc(u64, size);
        for (buf) |*v| v.* = rnd.uintLessThan(u64, rows);
        std.mem.sort(u64, buf, {}, std.sort.asc(u64));
        s.* = .{ .members = try gpa.realloc(buf, dedup(buf)) };
        done += 1;
    }
    return .{
        .name = try gpa.dupe(u8, "oltp"),
        .sets = sets,
        .queries = try uniformQueries(gpa, 0x5EED_0002, 0, rows),
        .universe = rows,
    };
}

/// 100,000 values spread over [2^48, 2^64 - 1): one per high48 key in
/// practice, zroar's design point.  Half the queries are members (so
/// contains has hits to find in a 2^64 universe), half uniform.
pub fn loadSparse64(gpa: std.mem.Allocator) !Dataset {
    const lo: u64 = 1 << 48;
    const top: u64 = std.math.maxInt(u64); // never a member
    var prng = std.Random.DefaultPrng.init(0x5EED_0003);
    const rnd = prng.random();
    const sets = try gpa.alloc(Set, 2);
    errdefer gpa.free(sets);
    for (sets) |*s| {
        const buf = try gpa.alloc(u64, 100_000);
        for (buf) |*v| v.* = lo + rnd.uintLessThan(u64, top - lo);
        std.mem.sort(u64, buf, {}, std.sort.asc(u64));
        s.* = .{ .members = try gpa.realloc(buf, dedup(buf)) };
    }
    // Make the pair overlap: every other member of set 0 joins set 1.
    const merged = try gpa.alloc(u64, sets[1].members.len + (sets[0].members.len + 1) / 2);
    var n: usize = 0;
    for (sets[0].members, 0..) |m, i| {
        if (i % 2 == 0) {
            merged[n] = m;
            n += 1;
        }
    }
    @memcpy(merged[n..][0..sets[1].members.len], sets[1].members);
    n += sets[1].members.len;
    std.mem.sort(u64, merged[0..n], {}, std.sort.asc(u64));
    gpa.free(sets[1].members);
    sets[1].members = try gpa.realloc(merged, dedup(merged[0..n]));

    const q = try gpa.alloc(u64, n_queries);
    const m0 = sets[0].members;
    for (q, 0..) |*v, i| v.* = if (i % 2 == 1)
        m0[rnd.uintLessThan(usize, m0.len)]
    else
        lo + rnd.uintLessThan(u64, top - lo);
    return .{ .name = try gpa.dupe(u8, "sparse64"), .sets = sets, .queries = q, .universe = top };
}

/// One run of 2^31 + 1000 members at 2^40; the partner set's run starts
/// 2^30 later, so the pair overlaps by about half.  Queries land in and
/// just around the run.
pub fn loadLongruns(gpa: std.mem.Allocator) !Dataset {
    const len: u64 = (1 << 31) + 1000;
    const sets = try gpa.alloc(Set, 2);
    errdefer gpa.free(sets);
    for (sets, 0..) |*s, k| {
        const shift: u64 = if (k == 0) 0 else 1 << 30;
        const lo: u64 = (1 << 40) + shift;
        const r = try gpa.alloc([2]u64, 1);
        r[0] = .{ lo, lo + len };
        s.* = .{ .ranges = r };
    }
    var prng = std.Random.DefaultPrng.init(0x5EED_0004);
    const rnd = prng.random();
    const q = try gpa.alloc(u64, n_queries);
    const r0 = sets[0].ranges[0];
    for (q) |*v| v.* = r0[0] - 4096 + rnd.uintLessThan(u64, len + 8192);
    return .{
        .name = try gpa.dupe(u8, "longruns"),
        .sets = sets,
        .queries = q,
        .universe = (1 << 42),
    };
}

test datasetName {
    try std.testing.expectEqualStrings("a-d0.1", datasetName("x/y/a-d0.1.pos.bin"));
}

test "partnerOf overlaps and differs" {
    const gpa = std.testing.allocator;
    const p = try partnerOf(gpa, &.{ 0, 1, 2, 10, 20 }, 21);
    defer gpa.free(p);
    try std.testing.expectEqualSlices(u64, &.{ 0, 1, 2, 3, 10, 11 }, p);
}

test "Set.member walks ranges" {
    const s: Set = .{ .ranges = &.{ .{ 10, 12 }, .{ 100, 103 } } };
    try std.testing.expectEqual(@as(u64, 5), s.cardinality());
    try std.testing.expectEqual(@as(u64, 11), s.member(1));
    try std.testing.expectEqual(@as(u64, 100), s.member(2));
    try std.testing.expectEqual(@as(u64, 102), s.member(4));
}

test parseValues {
    const gpa = std.testing.allocator;
    const v = try parseValues(gpa, "5,3,3,\n10");
    defer gpa.free(v);
    try std.testing.expectEqualSlices(u64, &.{ 3, 5, 10 }, v);
}
