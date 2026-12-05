//! Wire compatibility between the C library and the Zig port, both
//! directions and both byte orders, over a fixed set of shapes.
//!
//! For each shape the C library builds a map; the test checks that
//!   - the Zig reader decodes C's stream to exactly C's members,
//!   - the Zig reader decodes the big-endian form of C's stream too,
//!   - the same shape built through the Zig API holds the same members,
//!   - C's sm_deserialize accepts the Zig writer's stream (and its
//!     big-endian form) and holds the same members,
//!   - Zig re-encoding its own decode round-trips.
//! Members are compared run by run through the public query APIs (see
//! harness.zig), so the 2^43-bit run is checked exactly.

const std = @import("std");
const testing = std.testing;
const h = @import("harness.zig");
const refwire = @import("refwire.zig");
const CMap = h.CMap;
const SparseMap = h.SparseMap;
const Feature = h.Feature;

const gpa = testing.allocator;

/// How a shape is built, applied identically to both libraries.
const Step = union(enum) {
    add: u64,
    add_range: [2]u64,
    add_many: []const u64,
    /// Shift the map built so far (C sm_offset; Zig `shifted`).
    shift: i64,
};

const Shape = struct {
    name: []const u8,
    steps: []const Step,
};

const w = h.window;
const top = h.max_member;

/// u64 values from a fixed seed, for the sm_add_many shape.
const random_u64s: [200]u64 = blk: {
    @setEvalBranchQuota(20000);
    var out: [200]u64 = undefined;
    var x: u64 = 0x9e3779b97f4a7c15;
    for (&out) |*o| {
        // splitmix64
        x +%= 0x9e3779b97f4a7c15;
        var z = x;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        z ^= z >> 31;
        o.* = if (z == h.max_u64) z - 1 else z;
    }
    break :blk out;
};

const shapes = [_]Shape{
    .{ .name = "empty", .steps = &.{} },
    .{ .name = "small-set", .steps = &.{ .{ .add = 0 }, .{ .add = 1 }, .{ .add = 63 }, .{ .add = 64 }, .{ .add = 500 }, .{ .add = 1023 } } },
    .{ .name = "small-set single", .steps = &.{.{ .add = 7 }} },
    .{ .name = "sparse windows", .steps = &.{ .{ .add = 1024 }, .{ .add = 2047 }, .{ .add = 2048 }, .{ .add = 3 * w + 5 }, .{ .add = 100 * w + 1 }, .{ .add = 1 << 33 } } },
    .{ .name = "run 5000", .steps = &.{.{ .add_range = .{ 0, 5000 } }} },
    .{ .name = "run 4 windows", .steps = &.{.{ .add_range = .{ 8 * w, 12 * w } }} },
    .{ .name = "run 2^31+77", .steps = &.{.{ .add_range = .{ 3 * w, 3 * w + (1 << 31) + 77 } }} },
    .{ .name = "run 2^43", .steps = &.{.{ .add_range = .{ 0, 1 << 43 } }} },
    .{ .name = "run 2^43 unaligned", .steps = &.{.{ .add_range = .{ 5, (1 << 43) + 999 } }} },
    .{ .name = "runs and gaps", .steps = &.{
        .{ .add_range = .{ 10, 20 } },                           .{ .add_range = .{ w - 3, w + 3 } },
        .{ .add_range = .{ 5 * w, 7 * w + 1 } },                 .{ .add = 1 << 40 },
        .{ .add_range = .{ (1 << 40) + 2, (1 << 40) + 3 * w } },
    } },
    .{ .name = "top window", .steps = &.{ .{ .add = top - 2047 }, .{ .add = top - 1 }, .{ .add = top } } },
    .{ .name = "top run", .steps = &.{.{ .add_range = .{ top - 5 * w, h.max_u64 } }} },
    .{ .name = "top window full", .steps = &.{.{ .add_range = .{ h.max_u64 - 2047, h.max_u64 } }} },
    .{ .name = "add_many random u64", .steps = &.{.{ .add_many = &random_u64s }} },
    .{ .name = "offset +77 (reduced capacity)", .steps = &.{
        .{ .add_range = .{ 0, 3000 } },      .{ .add = 6080 }, .{ .add = 20000 },
        .{ .add_range = .{ 30000, 40000 } }, .{ .shift = 77 },
    } },
    .{ .name = "offset +64 (reduced capacity)", .steps = &.{ .{ .add = 6080 }, .{ .add = 20000 }, .{ .shift = 64 } } },
    .{ .name = "offset -100", .steps = &.{
        .{ .add_range = .{ 2048, 12000 } }, .{ .add = 30001 }, .{ .shift = -100 },
    } },
};

/// Build `s` in the C library.
fn buildC(s: Shape) !CMap {
    var m = try CMap.init();
    errdefer m.deinit();
    for (s.steps) |st| switch (st) {
        .add => |x| _ = m.add(x) catch |e| if (e != error.OutOfRange) return e,
        .add_range => |r| try m.addRange(r[0], r[1]),
        .add_many => |xs| try m.addMany(xs),
        .shift => |off| {
            const n = try m.shifted(off);
            m.deinit();
            m = n;
        },
    };
    return m;
}

/// Build `s` through the Zig API, or error.Unsupported when a step needs
/// an operation the port does not have yet.
fn buildZig(s: Shape) !SparseMap {
    var m = SparseMap.init(gpa);
    errdefer m.deinit();
    for (s.steps) |st| switch (st) {
        .add => |x| _ = m.add(x) catch |e| if (e != error.OutOfRange) return e,
        .add_range => |r| try m.addRange(r[0], r[1]),
        .add_many => |xs| for (xs) |x| {
            _ = try m.add(x);
        },
        .shift => |off| {
            var n = try h.zShifted(gpa, &m, off);
            m.deinit();
            m = n;
            _ = &n;
        },
    };
    return m;
}

fn expectSame(s: *h.Scratch, what: []const u8, name: []const u8, z: *const SparseMap, c: CMap) !void {
    if (try h.compare(gpa, s, z, c)) |d| {
        std.debug.print("{s}: shape '{s}': {f}\n", .{ what, name, d });
        return error.TestUnexpectedResult;
    }
    if (!h.sameMemberWalk(z, c, 1 << 16)) {
        std.debug.print("{s}: shape '{s}': iterator walk differs\n", .{ what, name });
        return error.TestUnexpectedResult;
    }
}

test "Zig builds the same members as C for every shape" {
    var s: h.Scratch = .{};
    defer s.deinit(gpa);
    for (shapes) |shape| {
        var c = try buildC(shape);
        defer c.deinit();
        var z = buildZig(shape) catch |e| {
            if (e == error.Unsupported) continue;
            return e;
        };
        defer z.deinit();
        try expectSame(&s, "build", shape.name, &z, c);
    }
}

test "C streams decode in Zig to the same members (both byte orders)" {
    if (comptime !Feature.deserialize.enabled()) return error.SkipZigTest;
    var s: h.Scratch = .{};
    defer s.deinit(gpa);
    for (shapes) |shape| {
        var c = try buildC(shape);
        defer c.deinit();
        const bytes = try c.serialize(gpa);
        defer gpa.free(bytes);
        for ([_]bool{ false, true }) |big| {
            if (big) refwire.swapEndian(bytes);
            var z = h.zDeserialize(gpa, bytes) catch |e| {
                std.debug.print("shape '{s}' big={}: Zig rejects C stream: {s}\n", .{ shape.name, big, @errorName(e) });
                return e;
            };
            defer z.deinit();
            try expectSame(&s, if (big) "C(be)->Zig" else "C->Zig", shape.name, &z, c);
        }
    }
}

test "Zig streams decode in C to the same members (both byte orders)" {
    if (comptime !(Feature.serialize.enabled() and Feature.serialized_size.enabled())) {
        return error.SkipZigTest;
    }
    var s: h.Scratch = .{};
    defer s.deinit(gpa);
    for (shapes) |shape| {
        var z = buildZig(shape) catch |e| {
            if (e == error.Unsupported) continue;
            return e;
        };
        defer z.deinit();
        const bytes = try h.zSerialize(gpa, &z);
        defer gpa.free(bytes);
        // The port writes little-endian on every host.
        try testing.expectEqual(@as(u8, 1), bytes[5] & 1);
        for ([_]bool{ false, true }) |big| {
            if (big) refwire.swapEndian(bytes);
            var c = CMap.deserialize(bytes) orelse {
                std.debug.print("shape '{s}' big={}: sm_deserialize rejects the Zig stream\n", .{ shape.name, big });
                return error.TestUnexpectedResult;
            };
            defer c.deinit();
            try expectSame(&s, if (big) "Zig(be)->C" else "Zig->C", shape.name, &z, c);
        }
    }
}

test "C stream -> Zig -> Zig stream -> C keeps every member" {
    if (comptime !(Feature.deserialize.enabled() and Feature.serialize.enabled())) {
        return error.SkipZigTest;
    }
    var s: h.Scratch = .{};
    defer s.deinit(gpa);
    for (shapes) |shape| {
        var c = try buildC(shape);
        defer c.deinit();
        const cb = try c.serialize(gpa);
        defer gpa.free(cb);
        var z = try h.zDeserialize(gpa, cb);
        defer z.deinit();
        const zb = try h.zSerialize(gpa, &z);
        defer gpa.free(zb);
        var c2 = CMap.deserialize(zb) orelse return error.TestUnexpectedResult;
        defer c2.deinit();
        try testing.expect(c.equals(c2));
        // Decoding the Zig stream in Zig gives back an equal map.
        var z2 = try h.zDeserialize(gpa, zb);
        defer z2.deinit();
        try testing.expect(z.equals(&z2));
        try expectSame(&s, "round trip", shape.name, &z2, c2);
    }
}

// ---------------------------------------------------------------------
// Hostile and malformed streams: the Zig reader must reject what the C
// reader rejects, and must never accept a stream that decodes to a map
// failing its own invariants.  The cases follow the Rust port's
// serialize.rs `mod hostile` and the format rules in ARCHITECTURE.md.
// ---------------------------------------------------------------------

const span31: u64 = 0x7fff_ffff;

fn rleDesc(cap: u64, len: u64) u64 {
    return (@as(u64, 1) << 62) | ((cap & span31) << 31) | (len & span31);
}

const all_ones: u64 = h.max_u64;
const top_base: u64 = h.max_u64 - 2047;

/// A little-endian stream from a header word (chunk count or small-set
/// header) and body words.
fn stream(buf: *std.ArrayList(u8), head: u64, body: []const u64) !void {
    buf.clearRetainingCapacity();
    var hdr: [16]u8 = .{ 0x73, 0x6d, 0x31, 0x30, 2, 1, 0, 0 } ++ .{0} ** 8;
    try buf.appendSlice(gpa, &hdr);
    var word: [8]u8 = undefined;
    std.mem.writeInt(u64, &word, head, .little);
    try buf.appendSlice(gpa, &word);
    for (body) |x| {
        std.mem.writeInt(u64, &word, x, .little);
        try buf.appendSlice(gpa, &word);
    }
}

const Hostile = struct { name: []const u8, head: u64, body: []const u64 };

const hostile = [_]Hostile{
    .{ .name = "rle length > capacity", .head = 1, .body = &.{ 0, rleDesc(w, 2 * w) } },
    .{ .name = "unaligned start", .head = 1, .body = &.{ 100, rleDesc(w, w) } },
    .{ .name = "start + capacity overflows", .head = 1, .body = &.{ top_base, rleDesc(2 * w, 2 * w) } },
    .{ .name = "overlapping chunk spans", .head = 2, .body = &.{ 0, rleDesc(2 * w, 2 * w), w, all_ones } },
    .{ .name = "non-ascending starts", .head = 2, .body = &.{ w, all_ones, 0, all_ones } },
    .{ .name = "duplicate starts", .head = 2, .body = &.{ w, all_ones, w, all_ones } },
    .{ .name = "sets 2^64-1: sparse all ones", .head = 1, .body = &.{ top_base, all_ones } },
    .{ .name = "sets 2^64-1: mixed top bit", .head = 1, .body = &.{ top_base, 0b10 << 62, 1 << 63 } },
    .{ .name = "sets 2^64-1: rle full top window", .head = 1, .body = &.{ top_base, rleDesc(w, w) } },
    .{ .name = "sets 2^64-1: rle 4 windows", .head = 1, .body = &.{ top_base - 3 * w, rleDesc(4 * w, 4 * w) } },
    .{ .name = "chunk count past the end", .head = 3, .body = &.{ 0, all_ones } },
    .{ .name = "chunk count short", .head = 1, .body = &.{ 0, all_ones, w, all_ones } },
    .{ .name = "missing payload word", .head = 1, .body = &.{ 0, 0b10 } },
    .{ .name = "huge chunk count", .head = 1 << 57, .body = &.{ 0, all_ones } },
    .{ .name = "small set: 17 words", .head = (1 << 63) | 17, .body = &(.{1} ** 17) },
    .{ .name = "small set: count past the end", .head = (1 << 63) | 3, .body = &.{ 1, 2 } },
    .{ .name = "small set: trailing bytes", .head = (1 << 63) | 1, .body = &.{ 1, 2 } },
};

/// True when the Zig reader rejects `bytes`, or accepts it as a map that
/// passes its own check and equals what C decodes (when C accepts).
/// When C's own readers disagree on the stream (see BUGS.md C1: a
/// sparse chunk with a reduced-capacity flag below a data slot), the
/// Zig map is held to the independent reference reader instead.
fn zigHandles(bytes: []const u8) !bool {
    var z = h.zDeserialize(gpa, bytes) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => return true,
    };
    defer z.deinit();
    if (!z.validate()) return false;
    var c = CMap.deserialize(bytes) orelse return false;
    defer c.deinit();
    var s: h.Scratch = .{};
    defer s.deinit(gpa);
    const d = h.compare(gpa, &s, &z, c) catch |e| switch (e) {
        error.CRunsDisagree => return sameAsReference(&s, &z, bytes),
        else => return e,
    };
    return d == null;
}

/// True when the Zig map holds exactly the members the reference reader
/// (refwire.zig) finds in `bytes`.
fn sameAsReference(s: *h.Scratch, z: *const SparseMap, bytes: []const u8) !bool {
    try refwire.decodeRuns(gpa, bytes, &s.cr);
    try h.zigRuns(gpa, z, &s.zr);
    return std.mem.eql(u8, std.mem.sliceAsBytes(s.zr.items), std.mem.sliceAsBytes(s.cr.items));
}

test "hostile streams: C and Zig both reject" {
    if (comptime !Feature.deserialize.enabled()) return error.SkipZigTest;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    for (hostile) |hc| {
        try stream(&buf, hc.head, hc.body);
        for ([_]bool{ false, true }) |big| {
            if (big) refwire.swapEndian(buf.items);
            if (CMap.deserialize(buf.items)) |c| {
                var cc = c;
                cc.deinit();
                std.debug.print("hostile '{s}' big={}: C accepts (fix the case)\n", .{ hc.name, big });
                return error.TestUnexpectedResult;
            }
            if (h.zDeserialize(gpa, buf.items)) |z| {
                var zz = z;
                zz.deinit();
                std.debug.print("hostile '{s}' big={}: Zig accepts, C rejects\n", .{ hc.name, big });
                return error.TestUnexpectedResult;
            } else |_| {}
        }
    }
}

test "a NONE flag below a data slot (C1): Zig rejects or matches the reference reader" {
    // C 5.9 accepts this stream but its readers disagree on it (BUGS.md
    // C1): sm_rank puts slot 1 at bits 0..63, sm_contains at 64..127.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const descs = [_]u64{ 0b01 | (0b11 << 2), 0b01 | (0b10 << 2), 0b0101 | (0b11 << 62) };
    for (descs) |desc| {
        const mixed = @popCount(desc & 0xAAAA_AAAA_AAAA_AAAA & ~(desc << 1));
        try stream(&buf, 1, if (mixed == 0) &.{ 0, desc } else &.{ 0, desc, 0x8001 });
        for ([_]bool{ false, true }) |big| {
            if (big) refwire.swapEndian(buf.items);
            try testing.expect(try zigHandles(buf.items));
        }
    }
}

test "valid hand-built streams near the top decode identically" {
    if (comptime !Feature.deserialize.enabled()) return error.SkipZigTest;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const ok = [_]Hostile{
        .{ .name = "top rle 2047", .head = 1, .body = &.{ top_base, rleDesc(w, w - 1) } },
        .{ .name = "top sparse short of max", .head = 1, .body = &.{ top_base, (all_ones & ~(@as(u64, 0b11) << 62)) | (0b10 << 62), h.max_u64 >> 1 } },
        .{ .name = "top single bit", .head = 1, .body = &.{ top_base, 0b10, 1 } },
        .{ .name = "rle capacity > length", .head = 1, .body = &.{ 0, rleDesc(3 * w, 5000) } },
        .{ .name = "small set from bit 0", .head = (1 << 63) | 2, .body = &.{ 1 | (1 << 63), 1 << 6 } },
        // C 5.9 drops empty chunks before it validates, so these decode
        // to the empty map on both sides (the Rust port rejects the
        // zero-capacity one; C is the reference).
        .{ .name = "zero-capacity rle (dropped)", .head = 1, .body = &.{ 0, rleDesc(0, 0) } },
        .{ .name = "empty rle chunk (dropped)", .head = 1, .body = &.{ 0, rleDesc(w, 0) } },
        .{ .name = "empty sparse chunk (dropped)", .head = 1, .body = &.{ 0, 0 } },
        .{ .name = "empty chunk between two (dropped)", .head = 3, .body = &.{ 0, 0b11, w, 0, 2 * w, 0b11 } },
    };
    for (ok) |hc| {
        try stream(&buf, hc.head, hc.body);
        for ([_]bool{ false, true }) |big| {
            if (big) refwire.swapEndian(buf.items);
            var c = CMap.deserialize(buf.items) orelse {
                std.debug.print("'{s}': C rejects a stream it should accept\n", .{hc.name});
                return error.TestUnexpectedResult;
            };
            defer c.deinit();
            var z = h.zDeserialize(gpa, buf.items) catch |e| {
                std.debug.print("'{s}' big={}: Zig rejects a stream C accepts: {s}\n", .{ hc.name, big, @errorName(e) });
                return e;
            };
            defer z.deinit();
            var s: h.Scratch = .{};
            defer s.deinit(gpa);
            try expectSame(&s, "hand-built", hc.name, &z, c);
        }
    }
}

test "mutated C streams: Zig never accepts a corrupt map" {
    if (comptime !Feature.deserialize.enabled()) return error.SkipZigTest;
    var prng = std.Random.DefaultPrng.init(0xbadc0de);
    const r = prng.random();
    for (shapes) |shape| {
        var c = try buildC(shape);
        defer c.deinit();
        const bytes = try c.serialize(gpa);
        defer gpa.free(bytes);
        const mut = try gpa.alloc(u8, bytes.len);
        defer gpa.free(mut);
        for (0..200) |_| {
            @memcpy(mut, bytes);
            const n = 1 + r.uintLessThan(usize, 4);
            for (0..n) |_| {
                const i = r.uintLessThan(usize, mut.len);
                mut[i] ^= @as(u8, 1) << r.int(u3);
            }
            const cut = if (r.boolean()) mut.len else r.uintLessThan(usize, mut.len + 1);
            if (!try zigHandles(mut[0..cut])) {
                std.debug.print("shape '{s}': a mutated stream decodes to a map C disagrees with\n", .{shape.name});
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "every Zig error is a precise DecodeError" {
    if (comptime !Feature.deserialize.enabled()) return error.SkipZigTest;
    const cases = [_]struct { bytes: []const u8, want: []const u8 }{
        .{ .bytes = "", .want = "TooShort" },
        .{ .bytes = "sm1", .want = "TooShort" },
        .{ .bytes = "xxxx\x02\x01\x00\x00" ++ "\x00" ** 16, .want = "BadMagic" },
        .{ .bytes = "sm10\x03\x01\x00\x00" ++ "\x00" ** 16, .want = "UnsupportedVersion" },
    };
    for (cases) |cs| {
        if (h.zDeserialize(gpa, cs.bytes)) |z| {
            var zz = z;
            zz.deinit();
            return error.TestUnexpectedResult;
        } else |e| {
            testing.expectEqualStrings(cs.want, @errorName(e)) catch |x| {
                std.debug.print("input len {d}\n", .{cs.bytes.len});
                return x;
            };
        }
    }
}

test "the reference wire reader" {
    _ = refwire;
}
