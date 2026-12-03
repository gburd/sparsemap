//! The implementations under test, each behind the same small interface so
//! that a row is written once and runs through all of them:
//!
//!   - `pub const name`: the label printed in the impl column;
//!   - `build(gpa, members)`: a map holding exactly the sorted, unique
//!     `members`, owned by the wrapper;
//!   - `deinit()`;
//!   - `bytes()`: the map's in-memory footprint in bytes;
//!   - `cardinality()`, `contains(x)`.
//!
//! An implementation whose module is the stub (see build.zig) is left out of
//! the `Maps` tuple at compile time.

const std = @import("std");
const csm = @import("csm.zig");
const zroar = @import("zroar");

/// True when the build was given a zroar checkout.
pub const have_zroar = !@hasDecl(zroar, "available");

/// C sparsemap under one SPARSEMAP_PREFIX.  With `locator`, point queries go
/// through sm_locator_build's directory, built once at setup (it is
/// transient and must be rebuilt after any mutation, so only read-only rows
/// use it).  `bytes` counts the map only: the C API does not report the
/// locator's size.
fn CSparsemap(comptime prefix: []const u8, comptime label: []const u8, comptime locator: bool) type {
    return struct {
        const Self = @This();
        const C = csm.Api(prefix);
        pub const name = label;

        map: *csm.Map,
        loc: if (locator) *csm.Locator else void,

        pub fn build(gpa: std.mem.Allocator, members: []const u64) !Self {
            _ = gpa;
            var m: ?*csm.Map = C.create(0) orelse return error.OutOfMemory;
            errdefer C.free(m);
            if (members.len > 0 and !C.add_many_grow(&m, members.ptr, members.len))
                return error.OutOfMemory;
            const map = m.?;
            const loc = if (locator) C.locator_build(map) orelse return error.OutOfMemory else {};
            return .{ .map = map, .loc = loc };
        }

        pub fn deinit(self: *Self) void {
            if (locator) C.locator_free(self.loc);
            C.free(self.map);
        }

        pub fn bytes(self: *const Self) usize {
            return C.get_size(self.map);
        }

        pub fn cardinality(self: *const Self) u64 {
            return C.cardinality(self.map);
        }

        pub fn contains(self: *const Self, x: u64) bool {
            if (locator) return C.locator_contains(self.loc, x);
            return C.contains(self.map, x, null);
        }
    };
}

/// zroar, built with fromSortedList and then compacted (as zroar's own
/// bench does before taking sizes), so `bytes` is the buffer a store would
/// write and hold.
const Zroar = if (have_zroar) struct {
    const Self = @This();
    pub const name = "zroar";

    bm: zroar.Bitmap,

    pub fn build(gpa: std.mem.Allocator, members: []const u64) !Self {
        var bm = try zroar.Bitmap.fromSortedList(gpa, members);
        errdefer bm.deinit();
        try bm.compact();
        return .{ .bm = bm };
    }

    pub fn deinit(self: *Self) void {
        self.bm.deinit();
    }

    pub fn bytes(self: *const Self) usize {
        return self.bm.cap * 2;
    }

    pub fn cardinality(self: *const Self) u64 {
        return self.bm.getCardinality();
    }

    pub fn contains(self: *const Self, x: u64) bool {
        return self.bm.contains(x);
    }
} else void;

pub const CNative = CSparsemap("smn_", "c-sm-O3native", false);
pub const CNativeLoc = CSparsemap("smn_", "c-sm-O3native+loc", true);
pub const CPortable = CSparsemap("smp_", "c-sm-O2portable", false);

/// Every implementation this build has, in report order.
const types = blk: {
    var list: []const type = &.{ CNative, CNativeLoc, CPortable };
    if (have_zroar) list = list ++ &[_]type{Zroar};
    break :blk list;
};

pub const Maps = std.meta.Tuple(types);

/// Builds every implementation's map from `members`.  On error every map
/// already built is released.
pub fn buildAll(gpa: std.mem.Allocator, members: []const u64) !Maps {
    var maps: Maps = undefined;
    var built: usize = 0;
    errdefer inline for (0..types.len) |i| {
        if (i < built) maps[i].deinit();
    };
    inline for (types, 0..) |T, i| {
        maps[i] = try T.build(gpa, members);
        built += 1;
    }
    return maps;
}

pub fn deinitAll(maps: *Maps) void {
    inline for (0..types.len) |i| maps[i].deinit();
}

/// Every map must hold exactly `want` members before anything is timed.
pub fn checkCardinality(maps: *const Maps, want: usize) !void {
    inline for (0..types.len) |i| {
        const got = maps[i].cardinality();
        if (got != want) {
            std.debug.print("{s}: cardinality {d}, want {d}\n", .{ types[i].name, got, want });
            return error.CardinalityMismatch;
        }
    }
}
