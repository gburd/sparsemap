//! smcompare: one driver, identical inputs, every implementation.
//!
//! For each dataset the driver builds one map per implementation from the
//! same sorted member list, then runs each operation row over the same
//! query stream through every implementation in turn.  Before a row's
//! timings are reported, every implementation's checksum over a fixed
//! verification prefix of the query stream must agree; a disagreement is a
//! bug in somebody, so the driver prints both values and exits 1.
//!
//! Output: one TSV line per (dataset, op, impl) on stdout:
//!
//!     dataset  op  impl  ns_per_op  bytes  checksum
//!
//! `bytes` is the implementation's in-memory size for the dataset's map, so
//! every row of one implementation carries the same value; rows that are
//! not supported by an implementation print `n/a` in the time column.

const std = @import("std");
const builtin = @import("builtin");
const data = @import("data.zig");
const impls = @import("impls.zig");

/// Per-row, per-implementation wall-time budget (default; see --time-ms).
const default_budget_ms: u64 = 300;

/// Queries the checksum pass runs (default; see --verify).
const default_verify: usize = 4096;

/// Queries one timed batch runs before the clock is read again.
const batch: usize = 256;

pub const Options = struct {
    budget_ns: u64 = default_budget_ms * std.time.ns_per_ms,
    verify: usize = default_verify,
    /// Only rows whose op name contains this substring, when set.
    op_filter: ?[]const u8 = null,
    /// Only implementations whose name contains this substring, when set.
    impl_filter: ?[]const u8 = null,
};

/// A point-query row: one operation per query value.
pub const Op = enum {
    contains_rand,

    pub fn name(op: Op) []const u8 {
        return @tagName(op);
    }
};

/// What a row runs over: the members and the query stream.
pub const Ctx = struct {
    io: std.Io,
    name: []const u8,
    members: []const u64,
    queries: []const u64,
    opts: Options,
    out: *std.Io.Writer,
};

/// Folds one answer into a checksum.  Position-sensitive (the query index
/// is mixed in), so two implementations that answer the same queries
/// differently cannot cancel out.
pub fn mix(sum: u64, i: usize, answer: u64) u64 {
    return sum +% (answer +% 1) *% (@as(u64, i) *% 0x9E37_79B9_7F4A_7C15 | 1);
}

/// Runs the point queries `queries[start..start+n]` through `op` on `m`.
fn runQueries(m: anytype, op: Op, queries: []const u64, start: usize, n: usize) u64 {
    var sum: u64 = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const qi = (start + i) % queries.len;
        const q = queries[qi];
        const answer: u64 = switch (op) {
            .contains_rand => @intFromBool(m.contains(q)),
        };
        sum = mix(sum, qi, answer);
    }
    return sum;
}

/// Times `op` on `m`: one warm-up batch, then batches cycling through the
/// query stream until the budget is spent.  Returns ns per query.
fn timeQueries(ctx: *const Ctx, m: anytype, op: Op) f64 {
    var sink: u64 = runQueries(m, op, ctx.queries, 0, @min(batch, ctx.queries.len));
    var done: usize = 0;
    const start = std.Io.Clock.Timestamp.now(ctx.io, .awake);
    var elapsed: u64 = 0;
    while (elapsed < ctx.opts.budget_ns) {
        sink +%= runQueries(m, op, ctx.queries, done, batch);
        done += batch;
        elapsed = @intCast(start.untilNow(ctx.io).raw.toNanoseconds());
    }
    std.mem.doNotOptimizeAway(sink);
    return @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(done));
}

/// One point-query row through every implementation: checksums first, then
/// timings.
fn queryRow(ctx: *const Ctx, maps: anytype, op: Op) !void {
    if (!wanted(ctx.opts.op_filter, op.name())) return;
    const nverify = @min(ctx.opts.verify, ctx.queries.len);
    var want: ?u64 = null;
    var want_impl: []const u8 = "";
    inline for (maps) |m| {
        if (wanted(ctx.opts.impl_filter, @TypeOf(m).name)) {
            const got = runQueries(m, op, ctx.queries, 0, nverify);
            if (want) |w| {
                if (w != got) disagree(ctx, op.name(), want_impl, w, @TypeOf(m).name, got);
            } else {
                want = got;
                want_impl = @TypeOf(m).name;
            }
        }
    }
    inline for (maps) |m| {
        if (wanted(ctx.opts.impl_filter, @TypeOf(m).name)) {
            const ns = timeQueries(ctx, m, op);
            try ctx.out.print("{s}\t{s}\t{s}\t{d:.2}\t{d}\t{d}\n", .{
                ctx.name, op.name(), @TypeOf(m).name, ns, m.bytes(), want.?,
            });
            try ctx.out.flush();
        }
    }
}

fn disagree(ctx: *const Ctx, op: []const u8, a: []const u8, av: u64, b: []const u8, bv: u64) noreturn {
    std.debug.print(
        "CHECKSUM DISAGREEMENT: dataset {s} op {s}: {s} = {d}, {s} = {d}\n",
        .{ ctx.name, op, a, av, b, bv },
    );
    std.process.exit(1);
}

fn wanted(filter: ?[]const u8, name: []const u8) bool {
    const f = filter orelse return true;
    return std.mem.indexOf(u8, name, f) != null;
}

/// Builds every implementation's map for one dataset and runs every row.
fn runDataset(ctx: *const Ctx, gpa: std.mem.Allocator) !void {
    var maps = try impls.buildAll(gpa, ctx.members);
    defer impls.deinitAll(&maps);
    try impls.checkCardinality(&maps, ctx.members.len);
    inline for (comptime std.enums.values(Op)) |op| try queryRow(ctx, maps, op);
}

const usage =
    \\usage: smcompare [--time-ms N] [--verify N] [--op S] [--impl S]
    \\                 --pos <file.pos.bin> --q <file.q.bin> [--name NAME]
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    // The C library and CRoaring allocate with malloc, so the Zig
    // implementations do too: the comparison is then about the data
    // structures, not the allocators.
    const gpa = std.heap.c_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var opts: Options = .{};
    var pos_path: ?[]const u8 = null;
    var q_path: ?[]const u8 = null;
    var name: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (i + 1 >= args.len) return fail(usage);
        const v = args[i + 1];
        i += 1;
        if (std.mem.eql(u8, a, "--time-ms")) {
            opts.budget_ns = (std.fmt.parseInt(u64, v, 10) catch return fail(usage)) *
                std.time.ns_per_ms;
        } else if (std.mem.eql(u8, a, "--verify")) {
            opts.verify = std.fmt.parseInt(usize, v, 10) catch return fail(usage);
        } else if (std.mem.eql(u8, a, "--op")) {
            opts.op_filter = v;
        } else if (std.mem.eql(u8, a, "--impl")) {
            opts.impl_filter = v;
        } else if (std.mem.eql(u8, a, "--pos")) {
            pos_path = v;
        } else if (std.mem.eql(u8, a, "--q")) {
            q_path = v;
        } else if (std.mem.eql(u8, a, "--name")) {
            name = v;
        } else return fail(usage);
    }
    const pp = pos_path orelse return fail(usage);
    const qp = q_path orelse return fail(usage);

    const members = try data.readU64File(io, gpa, pp);
    defer gpa.free(members);
    const queries = try data.readU64File(io, gpa, qp);
    defer gpa.free(queries);
    if (queries.len == 0) return fail("query file is empty\n");

    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    const ctx: Ctx = .{
        .io = io,
        .name = name orelse data.datasetName(pp),
        .members = members,
        .queries = queries,
        .opts = opts,
        .out = &w.interface,
    };
    try runDataset(&ctx, gpa);
    try w.interface.flush();
}

fn fail(msg: []const u8) error{BadArguments} {
    std.debug.print("{s}", .{msg});
    return error.BadArguments;
}

test "mix is position sensitive" {
    try std.testing.expect(mix(mix(0, 0, 1), 1, 0) != mix(mix(0, 0, 0), 1, 1));
}
