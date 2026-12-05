//! A small timing driver for the Zig port, for development: it loads one
//! gen.py dataset (`<name>.pos.bin`, u64 count then sorted u64 members, and
//! the matching `<name>.q.bin` queries), builds the same partner set as the
//! comparison harness (every member shifted up by one, plus every third
//! member), and prints one `op ns_per_op` line per operation.  Timings on a
//! shared host are noisy; the comparison harness is the measurement of
//! record.
//!
//! usage: bench <path/name.pos.bin> [universe]

const std = @import("std");
const sparsemap = @import("sparsemap");
const SparseMap = sparsemap.SparseMap;

/// Counts bytes in use, so the report can give bytes per member.
const Counting = struct {
    parent: std.mem.Allocator,
    live: usize = 0,

    fn allocator(c: *Counting) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, n: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        const p = c.parent.rawAlloc(n, a, ra) orelse return null;
        c.live += n;
        return p;
    }

    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        if (!c.parent.rawResize(m, a, n, ra)) return false;
        c.live = c.live - m.len + n;
        return true;
    }

    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        const p = c.parent.rawRemap(m, a, n, ra) orelse return null;
        c.live = c.live - m.len + n;
        return p;
    }

    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const c: *Counting = @ptrCast(@alignCast(ctx));
        c.parent.rawFree(m, a, ra);
        c.live -= m.len;
    }
};

fn readU64s(io: std.Io, gpa: std.mem.Allocator, path: []const u8) ![]u64 {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
    defer gpa.free(bytes);
    if (bytes.len < 8) return error.BadDataset;
    const n: usize = @intCast(std.mem.readInt(u64, bytes[0..8], .little));
    if (bytes.len != 8 + 8 * n) return error.BadDataset;
    const out = try gpa.alloc(u64, n);
    for (out, 0..) |*v, i| v.* = std.mem.readInt(u64, bytes[8 + 8 * i ..][0..8], .little);
    return out;
}

/// The comparison harness's partner set: members shifted up by one (those
/// still below `universe`) plus every third member, sorted and unique.
fn partnerOf(gpa: std.mem.Allocator, members: []const u64, universe: u64) ![]u64 {
    var out: std.ArrayList(u64) = .empty;
    errdefer out.deinit(gpa);
    for (members, 0..) |m, i| {
        if (i % 3 == 0) try out.append(gpa, m);
        if (m + 1 < universe) try out.append(gpa, m + 1);
    }
    std.mem.sort(u64, out.items, {}, std.sort.asc(u64));
    var n: usize = 0;
    for (out.items) |v| {
        if (n > 0 and out.items[n - 1] == v) continue;
        out.items[n] = v;
        n += 1;
    }
    out.shrinkRetainingCapacity(n);
    return out.toOwnedSlice(gpa);
}

const Clock = struct {
    io: std.Io,
    t: std.Io.Clock.Timestamp,

    fn start(io: std.Io) Clock {
        return .{ .io = io, .t = std.Io.Clock.Timestamp.now(io, .awake) };
    }

    fn ns(c: Clock) u64 {
        return @intCast(c.t.untilNow(c.io).raw.toNanoseconds());
    }
};

/// Print `name` with the time per operation, repeating `f` until 300 ms
/// have passed.  `f` returns the number of operations it did plus a sink
/// value that keeps the work from being optimized away.
fn row(io: std.Io, name: []const u8, ctx: anytype, comptime f: anytype) !void {
    _ = try f(ctx); // warm-up
    var ops: u64 = 0;
    var sink: u64 = 0;
    const c = Clock.start(io);
    while (c.ns() < 300 * std.time.ns_per_ms) {
        const r = try f(ctx);
        ops += r[0];
        sink +%= r[1];
    }
    const per = @as(f64, @floatFromInt(c.ns())) / @as(f64, @floatFromInt(ops));
    std.debug.print("{s:<16} {d:>12.2} ns/op   (sink {x})\n", .{ name, per, sink });
}

const Ctx = struct {
    gpa: std.mem.Allocator,
    a: *const SparseMap,
    b: *const SparseMap,
    members: []const u64,
    queries: []const u64,
    order: []const u64,
    removes: []const u64,
};

const R = struct { u64, u64 };

/// Ascending inserts of the first 2^16 members, one `add` at a time.
fn buildAdd(c: *const Ctx) !R {
    var m = SparseMap.init(c.gpa);
    defer m.deinit();
    const xs = c.members[0..@min(c.members.len, 1 << 16)];
    for (xs) |x| _ = try m.add(x);
    return .{ xs.len, m.cardinality() };
}

fn buildSorted(c: *const Ctx) !R {
    var m = try SparseMap.fromSorted(c.gpa, c.members);
    defer m.deinit();
    return .{ c.members.len, m.cardinality() };
}

fn buildRandom(c: *const Ctx) !R {
    var m = SparseMap.init(c.gpa);
    defer m.deinit();
    for (c.order) |x| _ = try m.add(x);
    return .{ c.order.len, m.cardinality() };
}

fn contains(c: *const Ctx) !R {
    var n: u64 = 0;
    for (c.queries) |q| n += @intFromBool(c.a.contains(q));
    return .{ c.queries.len, n };
}

fn rank(c: *const Ctx) !R {
    var n: u64 = 0;
    for (c.queries) |q| n +%= c.a.rank(q);
    return .{ c.queries.len, n };
}

fn select(c: *const Ctx) !R {
    var n: u64 = 0;
    const card = c.a.cardinality();
    for (c.queries) |q| n +%= c.a.select(q % card, true).?;
    return .{ c.queries.len, n };
}

fn iterate(c: *const Ctx) !R {
    var n: u64 = 0;
    var it = c.a.iterator();
    while (it.next()) |x| n +%= x;
    return .{ c.a.cardinality(), n };
}

fn unionCard(c: *const Ctx) !R {
    return .{ 1, SparseMap.unionCardinality(c.a, c.b) };
}

fn interCard(c: *const Ctx) !R {
    return .{ 1, SparseMap.intersectionCardinality(c.a, c.b) };
}

fn unionOf(c: *const Ctx) !R {
    var u = try SparseMap.unionOf(c.gpa, c.a, c.b);
    defer u.deinit();
    return .{ 1, u.cardinality() };
}

fn interOf(c: *const Ctx) !R {
    var u = try SparseMap.intersectionOf(c.gpa, c.a, c.b);
    defer u.deinit();
    return .{ 1, u.cardinality() };
}

/// Removes from a fresh copy; the copy is included, so it is reported
/// separately as `clone` for subtraction.
fn removeMany(c: *const Ctx) !R {
    var m = try c.a.clone(c.gpa);
    defer m.deinit();
    var n: u64 = 0;
    for (c.removes) |x| n += @intFromBool(try m.remove(x));
    return .{ c.removes.len, n };
}

fn cloneOnly(c: *const Ctx) !R {
    var m = try c.a.clone(c.gpa);
    defer m.deinit();
    return .{ c.removes.len, m.cardinality() };
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        std.debug.print("usage: bench <path/name.pos.bin> [universe]\n", .{});
        return error.Usage;
    }
    const pos_path = args[1];
    const universe = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 100_000_000;
    const members = try readU64s(io, gpa, pos_path);
    defer gpa.free(members);
    const stem = pos_path[0 .. pos_path.len - ".pos.bin".len];
    const q_path = try std.fmt.allocPrint(gpa, "{s}.q.bin", .{stem});
    defer gpa.free(q_path);
    const queries = try readU64s(io, gpa, q_path);
    defer gpa.free(queries);
    const partner = try partnerOf(gpa, members, universe);
    defer gpa.free(partner);

    var counting: Counting = .{ .parent = gpa };
    var a = try SparseMap.fromSorted(counting.allocator(), members);
    defer a.deinit();
    const bytes = counting.live;
    var b = try SparseMap.fromSorted(gpa, partner);
    defer b.deinit();

    // A shuffled sample for random-order inserts, and removes that are
    // three quarters members, one quarter raw queries, as the harness does.
    var prng = std.Random.DefaultPrng.init(0x5EED_00FF);
    const order = try gpa.alloc(u64, @min(members.len, 1 << 16));
    defer gpa.free(order);
    for (order) |*v| v.* = members[prng.random().uintLessThan(usize, members.len)];
    prng.random().shuffle(u64, order);
    const removes = try gpa.alloc(u64, @min(members.len, 4096));
    defer gpa.free(removes);
    for (removes, 0..) |*v, i| {
        const q = queries[i % queries.len];
        v.* = if (i % 4 == 3) q else members[@intCast(q % members.len)];
    }

    std.debug.print("dataset {s}: {d} members, {d} entries, {d:.2} bytes/member\n", .{
        stem, members.len, a.entries.len, @as(f64, @floatFromInt(bytes)) / @as(f64, @floatFromInt(members.len)),
    });
    const ctx: Ctx = .{ .gpa = gpa, .a = &a, .b = &b, .members = members, .queries = queries, .order = order, .removes = removes };
    try row(io, "build_add", &ctx, buildAdd);
    try row(io, "build_sorted", &ctx, buildSorted);
    try row(io, "build_random", &ctx, buildRandom);
    try row(io, "contains", &ctx, contains);
    try row(io, "rank", &ctx, rank);
    try row(io, "select", &ctx, select);
    try row(io, "iterate", &ctx, iterate);
    try row(io, "union_card", &ctx, unionCard);
    try row(io, "inter_card", &ctx, interCard);
    try row(io, "union", &ctx, unionOf);
    try row(io, "inter", &ctx, interOf);
    try row(io, "remove+clone", &ctx, removeMany);
    try row(io, "clone/4096", &ctx, cloneOnly);
}
