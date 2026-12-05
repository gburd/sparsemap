//! A checked Zig wrapper over the C library's public API (sm.h), the
//! oracle for the wire tests and the differential soak.
//!
//! The C library works in a caller-sized buffer and reports a full
//! buffer as ENOSPC.  Every mutating call here treats ENOSPC as "grow
//! the buffer and retry", never as a result, so callers see the same
//! contract as the Zig port: an operation either happens or fails with
//! OutOfMemory (or OutOfRange for the non-member 2^64 - 1).

const std = @import("std");

/// The translated sm.h declarations.
pub const c = @import("sm_c");

/// SM_IDX_MAX: 2^64 - 1, never a member, the C "not found" value.
pub const idx_max: u64 = std.math.maxInt(u64);

/// Errors the wrapper reports.  OutOfRange is C's EINVAL for
/// SM_IDX_MAX on add, or ERANGE from sm_offset.
pub const Error = error{ OutOfMemory, OutOfRange };

/// The set operations the C library offers in place and allocating.
pub const SetOp = enum { @"union", intersection, difference, xor };

const enospc: c_int = @intFromEnum(std.posix.E.NOSPC);
const einval: c_int = @intFromEnum(std.posix.E.INVAL);
const erange: c_int = @intFromEnum(std.posix.E.RANGE);

// The bool-taking sm.h calls go through src/shim.c, which takes an int:
// see the comment there for the Zig 0.16.0 extern-bool problem.
extern fn smx_rank(map: ?*c.sm_t, lo: u64, hi: u64, value: c_int) usize;
extern fn smx_select(map: ?*c.sm_t, n: u64, value: c_int) u64;
extern fn smx_span(map: ?*c.sm_t, start: u64, len: usize, value: c_int) u64;

fn errno() c_int {
    return std.c._errno().*;
}

fn clearErrno() void {
    std.c._errno().* = 0;
}

/// One C sparsemap.  Owns its sm_t; release it with `deinit`.
pub const CMap = struct {
    p: *c.sm_t,

    /// An empty map with the C default 1 KiB buffer.
    pub fn init() Error!CMap {
        const p = c.sm_create(0) orelse return error.OutOfMemory;
        return .{ .p = p };
    }

    /// Decode a serialized stream with sm_deserialize; null when the C
    /// reader rejects it.
    pub fn deserialize(bytes: []const u8) ?CMap {
        const p = c.sm_deserialize(bytes.ptr, bytes.len) orelse return null;
        return .{ .p = p };
    }

    /// A deep copy.
    pub fn clone(self: CMap) Error!CMap {
        const p = c.sm_copy(self.p) orelse return error.OutOfMemory;
        return .{ .p = p };
    }

    /// Release the map.
    pub fn deinit(self: *CMap) void {
        c.sm_free(self.p);
        self.* = undefined;
    }

    /// Double the buffer (4 KiB floor).  Never changes the members.
    fn grow(self: *CMap) Error!void {
        const cap = c.sm_get_capacity(self.p);
        const want = @max(cap * 2, 4096);
        self.p = c.sm_set_data_size(self.p, null, want) orelse return error.OutOfMemory;
    }

    /// Add `x`; true when it was not a member.  OutOfRange for
    /// 2^64 - 1 (C's EINVAL).
    pub fn add(self: *CMap, x: u64) Error!bool {
        if (self.contains(x)) return false;
        while (true) {
            clearErrno();
            if (c.sm_add(self.p, x) != idx_max) return true;
            if (errno() == einval) return error.OutOfRange;
            if (errno() != enospc) return error.OutOfMemory;
            try self.grow();
        }
    }

    /// Remove `x`; true when it was a member.
    pub fn remove(self: *CMap, x: u64) Error!bool {
        if (!self.contains(x)) return false;
        while (true) {
            clearErrno();
            if (c.sm_remove(self.p, x) != idx_max) return true;
            if (errno() != enospc) return error.OutOfMemory;
            try self.grow();
        }
    }

    const RangeFn = *const fn (?*c.sm_t, u64, u64) callconv(.c) bool;

    fn rangeOp(self: *CMap, f: RangeFn, lo: u64, hi: u64) Error!void {
        while (true) {
            clearErrno();
            if (f(self.p, lo, hi)) return;
            if (errno() != enospc) return error.OutOfMemory;
            try self.grow();
        }
    }

    /// Set [lo, hi).
    pub fn addRange(self: *CMap, lo: u64, hi: u64) Error!void {
        return self.rangeOp(c.sm_add_range, lo, hi);
    }

    /// Clear [lo, hi).
    pub fn removeRange(self: *CMap, lo: u64, hi: u64) Error!void {
        return self.rangeOp(c.sm_remove_range, lo, hi);
    }

    /// Complement [lo, hi).
    pub fn flipRange(self: *CMap, lo: u64, hi: u64) Error!void {
        return self.rangeOp(c.sm_flip_range, lo, hi);
    }

    /// Add every value in `xs` (any order) with sm_add_many_grow.
    pub fn addMany(self: *CMap, xs: []const u64) Error!void {
        clearErrno();
        if (c.sm_add_many_grow(@ptrCast(&self.p), xs.ptr, xs.len)) return;
        return if (errno() == einval) error.OutOfRange else error.OutOfMemory;
    }

    pub fn clear(self: *CMap) void {
        c.sm_clear(self.p);
    }

    pub fn contains(self: CMap, x: u64) bool {
        return c.sm_contains(self.p, x, null);
    }

    pub fn isEmpty(self: CMap) bool {
        return c.sm_is_empty(self.p);
    }

    pub fn cardinality(self: CMap) u64 {
        return c.sm_cardinality(self.p);
    }

    /// Members below `x` (the exclusive rank1 of sm_rank_many).
    pub fn rank(self: CMap, x: u64) u64 {
        if (x == 0) return 0;
        return smx_rank(self.p, 0, x - 1, 1);
    }

    /// sm_rank over the inclusive range [lo, hi].
    pub fn rankRange(self: CMap, lo: u64, hi: u64, value: bool) u64 {
        return smx_rank(self.p, lo, hi, @intFromBool(value));
    }

    /// The n'th (0-based) position holding `value`, or null.
    pub fn select(self: CMap, n: u64, value: bool) ?u64 {
        return found(smx_select(self.p, n, @intFromBool(value)));
    }

    /// The lowest member >= x, or null (the Zig port's inclusive form;
    /// sm_next_member is exclusive).
    pub fn nextMember(self: CMap, x: u64) ?u64 {
        if (x == 0) return found(c.sm_next_member(self.p, idx_max, null));
        return found(c.sm_next_member(self.p, x - 1, null));
    }

    /// The highest member <= x, or null (inclusive, like the Zig port;
    /// sm_prev_member is exclusive, and SM_IDX_MAX means "from the end",
    /// which is the same answer because 2^64 - 1 is never a member).
    pub fn prevMember(self: CMap, x: u64) ?u64 {
        if (x == idx_max) return found(c.sm_prev_member(self.p, idx_max, null));
        return found(c.sm_prev_member(self.p, x + 1, null));
    }

    pub fn minimum(self: CMap) ?u64 {
        if (self.isEmpty()) return null;
        return c.sm_minimum(self.p);
    }

    pub fn maximum(self: CMap) ?u64 {
        if (self.isEmpty()) return null;
        return c.sm_maximum(self.p);
    }

    /// First position >= start beginning `len` consecutive `value` bits.
    pub fn span(self: CMap, start: u64, len: usize, value: bool) ?u64 {
        return found(smx_span(self.p, start, len, @intFromBool(value)));
    }

    /// The C wire-format bytes; caller frees with `gpa`.
    pub fn serialize(self: CMap, gpa: std.mem.Allocator) Error![]u8 {
        const n = c.sm_serialized_size(self.p);
        const buf = try gpa.alloc(u8, n);
        errdefer gpa.free(buf);
        if (c.sm_serialize(self.p, buf.ptr, buf.len) != n) return error.OutOfMemory;
        return buf;
    }

    pub fn validate(self: CMap) bool {
        return c.sm_validate(self.p);
    }

    pub fn equals(self: CMap, other: CMap) bool {
        return c.sm_equals(self.p, other.p);
    }

    pub fn isSubset(self: CMap, other: CMap) bool {
        return c.sm_is_subset(self.p, other.p);
    }

    pub fn overlaps(self: CMap, other: CMap) bool {
        return c.sm_overlap(self.p, other.p);
    }

    /// |self OP other| without building it.
    pub fn opCardinality(self: CMap, op: SetOp, other: CMap) u64 {
        return switch (op) {
            .@"union" => c.sm_union_cardinality(self.p, other.p),
            .intersection => c.sm_intersection_cardinality(self.p, other.p),
            .difference => c.sm_difference_cardinality(self.p, other.p),
            .xor => c.sm_xor_cardinality(self.p, other.p),
        };
    }

    /// self := self OP other.
    pub fn opInPlace(self: *CMap, op: SetOp, other: CMap) Error!void {
        const r = switch (op) {
            .@"union" => c.sm_union_inplace(self.p, other.p),
            .intersection => c.sm_intersection_inplace(self.p, other.p),
            .difference => c.sm_difference_inplace(self.p, other.p),
            .xor => c.sm_xor_inplace(self.p, other.p),
        };
        self.p = r orelse return error.OutOfMemory;
    }

    /// A new map holding self OP other.  C returns NULL for an empty
    /// result; that becomes an empty map here.
    pub fn opNew(self: CMap, op: SetOp, other: CMap) Error!CMap {
        clearErrno();
        const r = switch (op) {
            .@"union" => c.sm_union(self.p, other.p),
            .intersection => c.sm_intersection(self.p, other.p),
            .difference => c.sm_difference(self.p, other.p),
            .xor => c.sm_xor(self.p, other.p),
        };
        if (r) |p| return .{ .p = p };
        if (errno() == @intFromEnum(std.posix.E.NOMEM)) return error.OutOfMemory;
        return init();
    }

    /// sm_offset: every member moved by `offset`, those below 0 dropped.
    /// OutOfRange when a member would reach 2^64 - 1 or beyond (ERANGE).
    pub fn shifted(self: CMap, offset: i64) Error!CMap {
        clearErrno();
        if (c.sm_offset(self.p, @intCast(offset))) |p| return .{ .p = p };
        if (errno() == erange) return error.OutOfRange;
        if (errno() == @intFromEnum(std.posix.E.NOMEM)) return error.OutOfMemory;
        return init();
    }

    /// sm_split: move members >= idx into `other` (which must be empty).
    /// Returns sm_split's result: idx, or the median for idx == 2^64 - 1,
    /// or null when sm_split reports SM_IDX_MAX for a reason other than
    /// a full buffer.
    ///
    /// Unlike the other mutations this cannot grow and retry: C 5.9.0's
    /// sm_split can modify both maps before it reports ENOSPC, and can
    /// report success with ENOSPC set and members in both maps (BUGS.md
    /// C2).  So both buffers get room for the whole source plus 64 KiB
    /// first, enough for the RLE separation, and an ENOSPC after that is
    /// error.SplitEnospc rather than a silent retry.
    pub fn split(self: *CMap, idx: u64, other: *CMap) (Error || error{SplitEnospc})!?u64 {
        const room = c.sm_get_size(self.p) + (64 << 10);
        self.p = c.sm_set_data_size(self.p, null, c.sm_get_size(self.p) + room) orelse return error.OutOfMemory;
        other.p = c.sm_set_data_size(other.p, null, room) orelse return error.OutOfMemory;
        clearErrno();
        const r = c.sm_split(self.p, idx, other.p);
        if (errno() == enospc) return error.SplitEnospc;
        return if (r == idx_max) null else r;
    }
};

fn found(x: u64) ?u64 {
    return if (x == idx_max) null else x;
}
