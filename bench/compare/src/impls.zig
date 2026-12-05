//! The implementations under test, each behind one interface so that a row
//! is written once and runs through all of them.  An implementation type
//! provides:
//!
//!   - `name`, the label printed in the impl column;
//!   - `has_rank`, `has_select`, `locator` (comptime flags: rows an
//!     implementation does not offer print n/a, nothing is emulated;
//!     a locator variant serves only read-only rows);
//!   - `build(set)` / `buildRandomOrder(set, order)` / `deinit()`;
//!   - point queries: `contains`, `rank` (members < x), `select` (the
//!     k-th member, 0-based), `next` (smallest member >= x, or null);
//!   - whole-map queries: `cardinality`, `iterSum`;
//!   - `remove(x)` (on a map the caller owns and throws away);
//!   - pairwise: `unionCard`, `interCard`, `diffCard` (fused, no result)
//!     and `unionOf`, `interOf`, `diffOf` (materialized; return the
//!     result's cardinality and free it);
//!   - serialization: `serializedSize`, `serializeInto(buf)`, and
//!     `openCount(bytes, probe)` which opens a serialized map the way a
//!     store would per query (validate, attach or copy as the library
//!     requires) and answers one contains.
//!
//! Every implementation allocates through mem.zig's tallying malloc, so
//! in-memory bytes are measured one way for all of them.
//!
//! An implementation whose module is the stub (see build.zig) is left out
//! of `types` at compile time.

const std = @import("std");
const csm = @import("csm.zig");
const data = @import("data.zig");
const mem = @import("mem.zig");
const zroar = @import("zroar");
const zigsm = @import("zigsm");
const croaring = @import("croaring");

pub const have_zroar = !@hasDecl(zroar, "available");
pub const have_zigsm = !@hasDecl(zigsm, "available");
pub const have_croaring = !@hasDecl(croaring, "available");

pub const BuildError = error{ OutOfMemory, BuildFailed };

/// C sparsemap 5.9 under one SPARSEMAP_PREFIX.  With `use_locator`, every
/// read-only point query goes through sm_locator_build's directory, built
/// in `build`; the locator must be rebuilt after any mutation, so that
/// variant does not run the mutating rows.
fn CSparsemap(comptime prefix: []const u8, comptime label: []const u8, comptime use_locator: bool) type {
    return struct {
        const Self = @This();
        const C = csm.Api(prefix);
        pub const name = label;
        pub const has_rank = true;
        pub const has_select = true;
        pub const locator = use_locator;

        map: *csm.Map,
        loc: if (use_locator) *csm.Locator else void,

        pub fn hook() void {
            C.set_allocator(.{ .malloc = mem.cMalloc, .realloc = mem.cRealloc, .free = mem.cFree });
        }

        /// Trims the capacity slack sm_add_many_grow's geometric growth
        /// left (zroar is compacted and CRoaring shrunk to fit likewise),
        /// then builds the locator for the +loc variant.
        fn withLocator(grown: *csm.Map) BuildError!Self {
            const map = C.shrink_to_fit(grown) orelse {
                C.free(grown);
                return error.OutOfMemory;
            };
            errdefer C.free(map);
            const loc = if (use_locator) C.locator_build(map) orelse return error.OutOfMemory else {};
            return .{ .map = map, .loc = loc };
        }

        /// Sorted input: runs go in with sm_add_range (O(chunks) per run),
        /// lists with sm_add_many_grow (which sorts a private copy first).
        pub fn build(set: data.Set) BuildError!Self {
            var m: ?*csm.Map = C.create(0) orelse return error.OutOfMemory;
            errdefer C.free(m);
            for (set.ranges) |r| {
                if (!C.add_range(m.?, r[0], r[1])) {
                    // sm_add_range never grows the buffer: grow and retry.
                    m = C.set_data_size(m.?, null, C.get_capacity(m.?) * 2 + 4096) orelse
                        return error.OutOfMemory;
                    if (!C.add_range(m.?, r[0], r[1])) return error.BuildFailed;
                }
            }
            if (set.members.len > 0 and !C.add_many_grow(&m, set.members.ptr, set.members.len))
                return error.BuildFailed;
            return withLocator(m.?);
        }

        /// One sm_add_grow per value in the given (random) order.
        pub fn buildRandomOrder(set: data.Set, order: []const u64) BuildError!Self {
            _ = set;
            var m: ?*csm.Map = C.create(0) orelse return error.OutOfMemory;
            errdefer C.free(m);
            for (order) |x| if (C.add_grow(&m, x) == csm.idx_max) return error.BuildFailed;
            return withLocator(m.?);
        }

        pub fn deinit(self: *Self) void {
            if (use_locator) C.locator_free(self.loc);
            C.free(self.map);
        }

        pub fn cardinality(self: *const Self) u64 {
            return C.cardinality(self.map);
        }

        pub fn contains(self: *const Self, x: u64) bool {
            if (use_locator) return C.locator_contains(self.loc, x);
            return C.contains(self.map, x, null);
        }

        /// Ascending probes: the plain map threads a cursor, which is how
        /// the C API accelerates in-order lookups; the locator needs none.
        pub const AscState = if (use_locator) void else csm.Cursor;
        pub fn containsAsc(self: *const Self, st: *AscState, x: u64) bool {
            if (use_locator) return C.locator_contains(self.loc, x);
            return C.contains(self.map, x, st);
        }

        /// A writable copy for the remove row (plain variants only).
        pub fn clone(self: *const Self) BuildError!Self {
            const m = C.copy(self.map) orelse return error.OutOfMemory;
            return .{ .map = m, .loc = if (use_locator) unreachable else {} };
        }

        /// Builds and frees one locator over this map (the +loc variants'
        /// locator_build row).  Only the +loc variants run it.
        pub fn locatorBuildFree(self: *const Self) u64 {
            const loc = C.locator_build(self.map) orelse return 0;
            C.locator_free(loc);
            return 1;
        }

        pub fn rank(self: *const Self, x: u64) u64 {
            if (x == 0) return 0;
            if (use_locator) return C.locator_rank(self.loc, 0, x - 1, true);
            return C.rank(self.map, 0, x - 1, true);
        }

        pub fn select(self: *const Self, k: u64) u64 {
            if (use_locator) return C.locator_select(self.loc, k, true);
            return C.select(self.map, k, true);
        }

        pub fn next(self: *const Self, x: u64) ?u64 {
            // sm_next_member is strictly greater than its argument;
            // SM_IDX_MAX means "from the start".
            const prev = if (x == 0) csm.idx_max else x - 1;
            const r = if (use_locator)
                C.locator_next_member(self.loc, prev)
            else
                C.next_member(self.map, prev, null);
            return if (r == csm.idx_max) null else r;
        }

        /// Sum of all members through sm_scan, the C library's full
        /// iteration (a callback per batch of up to 64 members).
        pub fn iterSum(self: *const Self) u64 {
            var sum: u64 = 0;
            C.scan(self.map, scanSum, 0, &sum);
            return sum;
        }

        fn scanSum(vec: [*]u64, n: usize, aux: ?*anyopaque) callconv(.c) void {
            const sum: *u64 = @ptrCast(@alignCast(aux.?));
            for (vec[0..n]) |x| sum.* +%= x;
        }

        /// Removing from inside a run can need room (ENOSPC): grow and
        /// retry, as a caller of the fixed-buffer API must.
        pub fn remove(self: *Self, x: u64) bool {
            if (!C.contains(self.map, x, null)) return false;
            while (C.remove(self.map, x) == csm.idx_max) {
                self.map = C.set_data_size(self.map, null, C.get_capacity(self.map) * 2 + 4096) orelse
                    return false;
            }
            return true;
        }

        pub fn unionCard(a: *const Self, b: *const Self) u64 {
            return C.union_cardinality(a.map, b.map);
        }
        pub fn interCard(a: *const Self, b: *const Self) u64 {
            return C.intersection_cardinality(a.map, b.map);
        }
        pub fn diffCard(a: *const Self, b: *const Self) u64 {
            return C.difference_cardinality(a.map, b.map);
        }

        /// The C set operations return NULL for an empty result as well as
        /// on allocation failure; an empty result is reported as 0.
        fn resultCard(r: ?*csm.Map) u64 {
            const m = r orelse return 0;
            defer C.free(m);
            return C.cardinality(m);
        }
        pub fn unionOf(a: *const Self, b: *const Self) u64 {
            return resultCard(C.union_(a.map, b.map));
        }
        pub fn interOf(a: *const Self, b: *const Self) u64 {
            return resultCard(C.intersection(a.map, b.map));
        }
        pub fn diffOf(a: *const Self, b: *const Self) u64 {
            return resultCard(C.difference(a.map, b.map));
        }

        pub fn serializedSize(self: *const Self) usize {
            return C.serialized_size(self.map);
        }

        pub fn serializeInto(self: *const Self, buf: []u8) usize {
            return C.serialize(self.map, buf.ptr, buf.len);
        }

        /// sm_deserialize: header checks, byte-order swap when needed,
        /// sm_validate, and a copy into a fresh map.
        pub fn openCount(bytes: []const u8, probe: u64) u64 {
            const m = C.deserialize(bytes.ptr, bytes.len) orelse return std.math.maxInt(u64);
            defer C.free(m);
            return @intFromBool(C.contains(m, probe, null));
        }

        pub fn openCard(bytes: []const u8) u64 {
            const m = C.deserialize(bytes.ptr, bytes.len) orelse return std.math.maxInt(u64);
            defer C.free(m);
            return C.cardinality(m);
        }
    };
}

pub const CNative = CSparsemap("smn_", "c-O3native", false);
pub const CNativeLoc = CSparsemap("smn_", "c-O3native+loc", true);
pub const CPortable = CSparsemap("smp_", "c-O2portable", false);
pub const CPortableLoc = CSparsemap("smp_", "c-O2portable+loc", true);

/// zroar: built with fromSortedList (or one set per value) and compacted,
/// as zroar's own bench does before taking sizes, so the serialized form is
/// what a store would write.
const Zroar = if (have_zroar) struct {
    const Self = @This();
    pub const name = "zroar";
    pub const has_rank = false;
    pub const has_select = false;
    pub const locator = false;

    bm: zroar.Bitmap,

    pub fn hook() void {}

    pub fn build(set: data.Set) BuildError!Self {
        const gpa = mem.allocator();
        var bm = if (set.ranges.len == 0)
            try zroar.Bitmap.fromSortedList(gpa, set.members)
        else blk: {
            // No range insertion: one set per member.
            var b = try zroar.Bitmap.init(gpa);
            errdefer b.deinit();
            for (set.ranges) |r| {
                var x = r[0];
                while (x < r[1]) : (x += 1) _ = try b.set(x);
            }
            break :blk b;
        };
        errdefer bm.deinit();
        try bm.compact();
        return .{ .bm = bm };
    }

    pub fn buildRandomOrder(set: data.Set, order: []const u64) BuildError!Self {
        _ = set;
        var bm = try zroar.Bitmap.init(mem.allocator());
        errdefer bm.deinit();
        for (order) |x| _ = try bm.set(x);
        try bm.compact();
        return .{ .bm = bm };
    }

    pub fn deinit(self: *Self) void {
        self.bm.deinit();
    }

    pub fn cardinality(self: *const Self) u64 {
        return self.bm.getCardinality();
    }

    pub fn contains(self: *const Self, x: u64) bool {
        return self.bm.contains(x);
    }

    pub const has_next = false;
    pub fn rank(_: *const Self, _: u64) u64 {
        unreachable; // has_rank is false
    }
    pub fn select(_: *const Self, _: u64) u64 {
        unreachable; // has_select is false
    }
    pub fn next(_: *const Self, _: u64) ?u64 {
        unreachable; // has_next is false
    }

    /// The clone's buffer is owned, so remove may write it.  clone's
    /// error set includes UnsupportedFormatVersion (it reopens its own
    /// buffer); that cannot happen here.
    pub fn clone(self: *const Self) BuildError!Self {
        const bm = self.bm.clone() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BuildFailed,
        };
        return .{ .bm = bm };
    }

    pub fn iterSum(self: *const Self) u64 {
        var it = self.bm.iterator();
        var sum: u64 = 0;
        while (it.next()) |x| sum +%= x;
        return sum;
    }

    pub fn remove(self: *Self, x: u64) bool {
        return self.bm.remove(x);
    }

    pub fn unionCard(a: *const Self, b: *const Self) u64 {
        return zroar.Bitmap.orCardinality(&a.bm, &b.bm);
    }
    pub fn interCard(a: *const Self, b: *const Self) u64 {
        return zroar.Bitmap.andCardinality(&a.bm, &b.bm);
    }
    pub fn diffCard(a: *const Self, b: *const Self) u64 {
        return zroar.Bitmap.andNotCardinality(&a.bm, &b.bm);
    }

    pub fn unionOf(a: *const Self, b: *const Self) u64 {
        var r = zroar.Bitmap.Or(mem.allocator(), &a.bm, &b.bm) catch return std.math.maxInt(u64);
        defer r.deinit();
        return r.getCardinality();
    }
    pub fn interOf(a: *const Self, b: *const Self) u64 {
        var r = zroar.Bitmap.And(mem.allocator(), &a.bm, &b.bm) catch return std.math.maxInt(u64);
        defer r.deinit();
        return r.getCardinality();
    }
    /// zroar has no allocating AndNot: clone, then andNotInPlace.
    pub fn diffOf(a: *const Self, b: *const Self) u64 {
        var r = a.bm.clone() catch return std.math.maxInt(u64);
        defer r.deinit();
        r.andNotInPlace(&b.bm);
        return r.getCardinality();
    }

    pub fn serializedSize(self: *const Self) usize {
        return self.bm.toBuffer().len;
    }

    /// toBuffer is O(1) (the buffer is the serialized form); a store
    /// still has to copy it out, so the row times the copy.
    pub fn serializeInto(self: *const Self, buf: []u8) usize {
        const src = self.bm.toBuffer();
        @memcpy(buf[0..src.len], src);
        return src.len;
    }

    /// fromBuffer(.borrow): version and length checks, O(1).  Needs an
    /// 8-byte aligned buffer, which the driver provides.
    pub fn openCount(bytes: []const u8, probe: u64) u64 {
        const aligned: []align(8) const u8 = @alignCast(bytes);
        var bm = zroar.Bitmap.fromBuffer(mem.allocator(), aligned, .borrow) catch
            return std.math.maxInt(u64);
        defer bm.deinit();
        return @intFromBool(bm.contains(probe));
    }

    pub fn openCard(bytes: []const u8) u64 {
        const aligned: []align(8) const u8 = @alignCast(bytes);
        var bm = zroar.Bitmap.fromBuffer(mem.allocator(), aligned, .borrow) catch
            return std.math.maxInt(u64);
        defer bm.deinit();
        return bm.getCardinality();
    }
} else void;

/// CRoaring roaring64 (optional reference).  Built as CRoaring's own
/// microbenchmark builds it (add, then run_optimize), serialized in the
/// portable format, opened with portable_deserialize_safe.
const Roaring = if (have_croaring) struct {
    const Self = @This();
    const R = croaring.c;
    pub const name = "croaring64";
    pub const has_rank = true;
    pub const has_select = true;
    pub const has_next = true;
    pub const locator = false;

    r: *R.roaring64_bitmap_t,

    pub fn hook() void {
        R.roaring_init_memory_hook(.{
            .malloc = mem.cMalloc,
            .realloc = mem.cRealloc,
            .calloc = mem.cCalloc,
            .free = mem.cFree,
            .aligned_malloc = mem.cAlignedMalloc,
            .aligned_free = mem.cFree,
        });
    }

    pub fn build(set: data.Set) BuildError!Self {
        const r = R.roaring64_bitmap_create() orelse return error.OutOfMemory;
        for (set.ranges) |rg| R.roaring64_bitmap_add_range(r, rg[0], rg[1]);
        if (set.members.len > 0) R.roaring64_bitmap_add_many(r, set.members.len, set.members.ptr);
        _ = R.roaring64_bitmap_run_optimize(r);
        _ = R.roaring64_bitmap_shrink_to_fit(r);
        return .{ .r = r };
    }

    pub fn buildRandomOrder(set: data.Set, order: []const u64) BuildError!Self {
        _ = set;
        const r = R.roaring64_bitmap_create() orelse return error.OutOfMemory;
        for (order) |x| R.roaring64_bitmap_add(r, x);
        _ = R.roaring64_bitmap_run_optimize(r);
        _ = R.roaring64_bitmap_shrink_to_fit(r);
        return .{ .r = r };
    }

    pub fn deinit(self: *Self) void {
        R.roaring64_bitmap_free(self.r);
    }

    pub fn cardinality(self: *const Self) u64 {
        return R.roaring64_bitmap_get_cardinality(self.r);
    }
    pub fn contains(self: *const Self, x: u64) bool {
        return R.roaring64_bitmap_contains(self.r, x);
    }
    /// Ascending probes go through CRoaring's bulk context, its API for
    /// consecutive lookups.
    pub const AscState = R.roaring64_bulk_context_t;
    pub fn containsAsc(self: *const Self, st: *AscState, x: u64) bool {
        return R.roaring64_bitmap_contains_bulk(self.r, st, x);
    }
    pub fn clone(self: *const Self) BuildError!Self {
        return .{ .r = R.roaring64_bitmap_copy(self.r) orelse return error.OutOfMemory };
    }
    pub fn openCard(bytes: []const u8) u64 {
        const r = R.roaring64_bitmap_portable_deserialize_safe(bytes.ptr, bytes.len) orelse
            return std.math.maxInt(u64);
        defer R.roaring64_bitmap_free(r);
        return R.roaring64_bitmap_get_cardinality(r);
    }
    /// roaring64_bitmap_rank counts members <= x.
    pub fn rank(self: *const Self, x: u64) u64 {
        if (x == 0) return 0;
        return R.roaring64_bitmap_rank(self.r, x - 1);
    }
    pub fn select(self: *const Self, k: u64) u64 {
        var out: u64 = 0;
        if (!R.roaring64_bitmap_select(self.r, k, &out)) return std.math.maxInt(u64);
        return out;
    }
    pub fn next(self: *const Self, x: u64) ?u64 {
        const it = R.roaring64_iterator_create(self.r) orelse return null;
        defer R.roaring64_iterator_free(it);
        if (!R.roaring64_iterator_move_equalorlarger(it, x)) return null;
        return R.roaring64_iterator_value(it);
    }
    pub fn iterSum(self: *const Self) u64 {
        const it = R.roaring64_iterator_create(self.r) orelse return 0;
        defer R.roaring64_iterator_free(it);
        var sum: u64 = 0;
        while (R.roaring64_iterator_has_value(it)) {
            sum +%= R.roaring64_iterator_value(it);
            _ = R.roaring64_iterator_advance(it);
        }
        return sum;
    }
    pub fn remove(self: *Self, x: u64) bool {
        return R.roaring64_bitmap_remove_checked(self.r, x);
    }
    pub fn unionCard(a: *const Self, b: *const Self) u64 {
        return R.roaring64_bitmap_or_cardinality(a.r, b.r);
    }
    pub fn interCard(a: *const Self, b: *const Self) u64 {
        return R.roaring64_bitmap_and_cardinality(a.r, b.r);
    }
    pub fn diffCard(a: *const Self, b: *const Self) u64 {
        return R.roaring64_bitmap_andnot_cardinality(a.r, b.r);
    }
    fn resultCard(r: ?*R.roaring64_bitmap_t) u64 {
        const m = r orelse return std.math.maxInt(u64);
        defer R.roaring64_bitmap_free(m);
        return R.roaring64_bitmap_get_cardinality(m);
    }
    pub fn unionOf(a: *const Self, b: *const Self) u64 {
        return resultCard(R.roaring64_bitmap_or(a.r, b.r));
    }
    pub fn interOf(a: *const Self, b: *const Self) u64 {
        return resultCard(R.roaring64_bitmap_and(a.r, b.r));
    }
    pub fn diffOf(a: *const Self, b: *const Self) u64 {
        return resultCard(R.roaring64_bitmap_andnot(a.r, b.r));
    }
    pub fn serializedSize(self: *const Self) usize {
        return R.roaring64_bitmap_portable_size_in_bytes(self.r);
    }
    pub fn serializeInto(self: *const Self, buf: []u8) usize {
        return R.roaring64_bitmap_portable_serialize(self.r, buf.ptr);
    }
    pub fn openCount(bytes: []const u8, probe: u64) u64 {
        const r = R.roaring64_bitmap_portable_deserialize_safe(bytes.ptr, bytes.len) orelse
            return std.math.maxInt(u64);
        defer R.roaring64_bitmap_free(r);
        return @intFromBool(R.roaring64_bitmap_contains(r, probe));
    }
} else void;

/// The Zig sparsemap port, adapted to whatever subset of its API exists:
/// each optional query is wired only when the port declares it.
const ZigSm = if (have_zigsm) @import("zigsm_adapter.zig").Adapter(zigsm) else void;

/// Every implementation this build has, in report order.
pub const types = blk: {
    var list: []const type = &.{ CNative, CNativeLoc, CPortable, CPortableLoc };
    if (have_zigsm) list = list ++ &[_]type{ZigSm};
    if (have_zroar) list = list ++ &[_]type{Zroar};
    if (have_croaring) list = list ++ &[_]type{Roaring};
    break :blk list;
};

/// Installs the tallying allocator in every C library.
pub fn hookAll() void {
    inline for (types) |T| T.hook();
}

/// T's comptime capability flag `name`, true when T does not declare it.
pub fn flag(comptime T: type, comptime name: []const u8) bool {
    return !@hasDecl(T, name) or @field(T, name);
}
