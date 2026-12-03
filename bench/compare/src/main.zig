//! smcompare: one driver, identical inputs, every implementation.
//!
//! For each dataset the driver builds one map per implementation from the
//! same sorted member lists, then runs every operation row through every
//! implementation in turn.  Before a row's timings are printed, each
//! implementation's checksum for the row must agree; a disagreement is a
//! bug in somebody, so the driver prints both values and exits 1.
//!
//! Output: one TSV line per (dataset, op, impl) on stdout,
//!
//!     dataset  op  impl  ns_per_op  bytes  checksum
//!
//! `ns_per_op` is `n/a` where an implementation does not offer the
//! operation (zroar has no rank or select, for example); nothing is
//! emulated.  `bytes` is the implementation's in-memory size, as tallied
//! by mem.zig, for the map(s) the row used.  Lines starting with `#` are
//! metadata (the build, the dataset's cardinality).
//!
//! Timing: every row runs one untimed warm-up call, then calls until the
//! row's budget is spent (std.Io.Clock .awake), and reports total time
//! divided by operations.  Point-query rows count one operation per query;
//! whole-map rows (iteration, cardinality, serialize, ...) count one per
//! member or per call as their name says (see `Op`).

const std = @import("std");
const builtin = @import("builtin");
const data = @import("data.zig");
const impls = @import("impls.zig");
const mem = @import("mem.zig");
const rows = @import("rows.zig");

const usage =
    \\usage: smcompare [options] <dataset>...
    \\  a dataset is one of:
    \\    file:<path/name.pos.bin>:<universe>   a gen.py dataset
    \\    realdata:<dir>                        a CRoaring realdata directory
    \\    oltp | sparse64 | longruns            built in
    \\options:
    \\  --time-ms N    per-row, per-implementation budget (default 300)
    \\  --op S[,S..]   only rows whose op contains one of the S
    \\  --impl S[,S..] only implementations whose name contains one of the S
    \\  --reverse      time the implementations in reverse order (ABBA rounds)
    \\  --list-impls   print the implementations in this build and exit
    \\
;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = std.heap.c_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var opts: rows.Options = .{};
    var specs: std.ArrayList([]const u8) = .empty;
    defer specs.deinit(gpa);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--reverse")) {
            opts.reverse = true;
            continue;
        }
        if (std.mem.eql(u8, a, "--list-impls")) {
            inline for (impls.types) |T| std.debug.print("{s}\n", .{T.name});
            return;
        }
        if (std.mem.startsWith(u8, a, "--")) {
            if (i + 1 >= args.len) return fail(usage);
            i += 1;
            const v = args[i];
            if (std.mem.eql(u8, a, "--time-ms")) {
                const ms = std.fmt.parseInt(u64, v, 10) catch return fail(usage);
                opts.budget_ns = ms * std.time.ns_per_ms;
            } else if (std.mem.eql(u8, a, "--op")) {
                opts.op_filter = v;
            } else if (std.mem.eql(u8, a, "--impl")) {
                opts.impl_filter = v;
            } else return fail(usage);
        } else try specs.append(gpa, a);
    }
    if (specs.items.len == 0) return fail(usage);

    impls.hookAll();
    var buf: [1 << 14]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    const out = &w.interface;
    try out.print("# zig {s} optimize {s} cpu {s}\n", .{
        builtin.zig_version_string, @tagName(builtin.mode), builtin.cpu.model.name,
    });
    for (specs.items) |spec| {
        var ds = loadSpec(io, gpa, spec) catch |err| {
            std.debug.print("cannot load dataset {s}: {s}\n", .{ spec, @errorName(err) });
            return err;
        };
        defer ds.deinit(gpa);
        var total: u64 = 0;
        for (ds.sets) |s| total += s.cardinality();
        try out.print("# dataset {s} sets {d} members {d} queries {d}\n", .{
            ds.name, ds.sets.len, total, ds.queries.len,
        });
        try out.flush();
        try rows.runDataset(.{ .io = io, .gpa = gpa, .ds = &ds, .opts = opts, .out = out });
    }
    try out.flush();
}

fn loadSpec(io: std.Io, gpa: std.mem.Allocator, spec: []const u8) !data.Dataset {
    if (std.mem.eql(u8, spec, "oltp")) return data.loadOltp(gpa);
    if (std.mem.eql(u8, spec, "sparse64")) return data.loadSparse64(gpa);
    if (std.mem.eql(u8, spec, "longruns")) return data.loadLongruns(gpa);
    if (std.mem.startsWith(u8, spec, "realdata:")) return data.loadRealdata(io, gpa, spec["realdata:".len..]);
    if (std.mem.startsWith(u8, spec, "file:")) {
        const rest = spec["file:".len..];
        const colon = std.mem.lastIndexOfScalar(u8, rest, ':') orelse return error.BadSpec;
        const universe = try std.fmt.parseInt(u64, rest[colon + 1 ..], 10);
        return data.loadFile(io, gpa, rest[0..colon], universe);
    }
    return error.BadSpec;
}

fn fail(msg: []const u8) error{BadArguments} {
    std.debug.print("{s}", .{msg});
    return error.BadArguments;
}

test {
    _ = data;
    _ = mem;
    _ = rows;
}
