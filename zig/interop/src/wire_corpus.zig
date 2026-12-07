//! The Zig side of the cross-language wire corpus check
//! (scripts/wire_corpus.sh), the counterpart of tests/wire/wire_corpus.c.
//!
//!   wire-corpus write SHAPES DIR   build each shape, write DIR/<name>.bin
//!   wire-corpus read FILE...       decode each file, print its description
//!
//! A description is one line: the shape name, the cardinality, then the
//! member runs as lo:hi (half open), found with rank and select only, the
//! same way the C tool finds them.  A stream the decoder rejects prints
//! REJECT.  The shapes file format is described in tests/wire/shapes.txt.
//! This tool uses only the Zig port; it neither imports nor links C.

const std = @import("std");
const sparsemap = @import("sparsemap");
const SparseMap = sparsemap.SparseMap;

const max_u64 = std.math.maxInt(u64);

const Range = struct { lo: u64, hi: u64 };

/// Build the map one shapes-file line describes, or null for a blank or
/// comment line.  The leading `!` (writers with O(1) runs only) does not
/// matter here: the Zig port builds every shape in O(ranges).
fn buildLine(gpa: std.mem.Allocator, line: []const u8, name: *[]const u8) !?SparseMap {
    var it = std.mem.tokenizeAny(u8, line, " \t\r");
    const first = it.next() orelse return null;
    if (first[0] == '#') return null;
    name.* = if (first[0] == '!') first[1..] else first;
    var m = SparseMap.init(gpa);
    errdefer m.deinit();
    while (it.next()) |tok| {
        const r = try parseRange(tok);
        var k: u64 = 0;
        while (k < r.count) : (k += 1) {
            try m.addRange(r.lo + k * r.stride, r.hi + k * r.stride);
        }
    }
    return m;
}

/// lo:hi or lo:hi*N+S.
fn parseRange(tok: []const u8) !struct { lo: u64, hi: u64, count: u64, stride: u64 } {
    const colon = std.mem.indexOfScalar(u8, tok, ':') orelse return error.BadRange;
    const lo = try std.fmt.parseInt(u64, tok[0..colon], 10);
    const rest = tok[colon + 1 ..];
    if (std.mem.indexOfScalar(u8, rest, '*')) |star| {
        const plus = std.mem.indexOfScalar(u8, rest, '+') orelse return error.BadRange;
        return .{
            .lo = lo,
            .hi = try std.fmt.parseInt(u64, rest[0..star], 10),
            .count = try std.fmt.parseInt(u64, rest[star + 1 .. plus], 10),
            .stride = try std.fmt.parseInt(u64, rest[plus + 1 ..], 10),
        };
    }
    return .{ .lo = lo, .hi = try std.fmt.parseInt(u64, rest, 10), .count = 1, .stride = 0 };
}

/// Print the description of `m` under `name`.  Each run [lo, hi) starts
/// at select(k); hi is found by binary search on rank.
fn describe(out: *std.Io.Writer, name: []const u8, m: *const SparseMap) !void {
    const card = m.cardinality();
    try out.print("{s} card={d}", .{ name, card });
    var k: u64 = 0;
    while (k < card) {
        const lo = m.select(k, true).?;
        var good: u64 = lo + 1;
        var bad: u64 = max_u64;
        while (bad - good > 1) {
            const mid = good + (bad - good) / 2;
            if (m.rank(mid) - k == mid - lo) good = mid else bad = mid;
        }
        if (bad == max_u64 and m.rank(bad) - k == bad - lo) good = bad;
        try out.print(" {d}:{d}", .{ lo, good });
        k += good - lo;
    }
    try out.writeAll("\n");
}

fn cmdWrite(gpa: std.mem.Allocator, io: std.Io, shapes: []const u8, dir: []const u8) !void {
    const text = try std.Io.Dir.cwd().readFileAlloc(io, shapes, gpa, .unlimited);
    defer gpa.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var name: []const u8 = "";
        var m = (try buildLine(gpa, line, &name)) orelse continue;
        defer m.deinit();
        const bytes = try m.serialize(gpa);
        defer gpa.free(bytes);
        const path = try std.fmt.allocPrint(gpa, "{s}/{s}.bin", .{ dir, name });
        defer gpa.free(path);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
    }
}

fn cmdRead(gpa: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, files: []const [:0]const u8) !void {
    for (files) |path| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
        defer gpa.free(bytes);
        const base = std.fs.path.basename(path);
        const name = if (std.mem.endsWith(u8, base, ".bin")) base[0 .. base.len - 4] else base;
        var m = SparseMap.deserialize(gpa, bytes) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => {
                try out.print("{s} REJECT\n", .{name});
                continue;
            },
        };
        defer m.deinit();
        try describe(out, name, &m);
    }
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var out_buf: [4096]u8 = undefined;
    var fw: std.Io.File.Writer = .init(.stdout(), io, &out_buf);
    const out = &fw.interface;
    if (args.len == 4 and std.mem.eql(u8, args[1], "write")) {
        try cmdWrite(gpa, io, args[2], args[3]);
    } else if (args.len >= 2 and std.mem.eql(u8, args[1], "read")) {
        try cmdRead(gpa, io, out, args[2..]);
    } else {
        std.debug.print("usage: wire-corpus write SHAPES DIR | read FILE...\n", .{});
        return 2;
    }
    try out.flush();
    return 0;
}
