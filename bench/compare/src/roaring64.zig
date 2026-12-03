//! The slice of CRoaring's roaring64 C API the driver calls, declared by
//! hand (its headers pull in internal container code that Zig's C
//! translator does not accept; every type that crosses is an opaque
//! pointer, an integer, a bool or the memory-hook struct).  Imported as
//! `croaring` only when build.zig was given a CRoaring checkout.

/// The raw declarations, as roaring64.h and memory.h spell them.
pub const c = struct {
    pub const roaring64_bitmap_t = opaque {};
    pub const roaring64_iterator_t = opaque {};
    pub const roaring64_bulk_context_t = extern struct {
        high_bytes: [6]u8 = .{0} ** 6,
        leaf: ?*anyopaque = null,
    };

    pub const roaring_memory_t = extern struct {
        malloc: *const fn (usize) callconv(.c) ?*anyopaque,
        realloc: *const fn (?*anyopaque, usize) callconv(.c) ?*anyopaque,
        calloc: *const fn (usize, usize) callconv(.c) ?*anyopaque,
        free: *const fn (?*anyopaque) callconv(.c) void,
        aligned_malloc: *const fn (usize, usize) callconv(.c) ?*anyopaque,
        aligned_free: *const fn (?*anyopaque) callconv(.c) void,
    };

    pub extern fn roaring_init_memory_hook(hook: roaring_memory_t) void;
    pub extern fn roaring64_bitmap_create() ?*roaring64_bitmap_t;
    pub extern fn roaring64_bitmap_free(r: *roaring64_bitmap_t) void;
    pub extern fn roaring64_bitmap_add(r: *roaring64_bitmap_t, val: u64) void;
    pub extern fn roaring64_bitmap_add_many(r: *roaring64_bitmap_t, n: usize, vals: [*]const u64) void;
    pub extern fn roaring64_bitmap_add_range(r: *roaring64_bitmap_t, min: u64, max: u64) void;
    pub extern fn roaring64_bitmap_remove_checked(r: *roaring64_bitmap_t, val: u64) bool;
    pub extern fn roaring64_bitmap_contains(r: *const roaring64_bitmap_t, val: u64) bool;
    pub extern fn roaring64_bitmap_contains_bulk(r: *const roaring64_bitmap_t, ctx: *roaring64_bulk_context_t, val: u64) bool;
    pub extern fn roaring64_bitmap_copy(r: *const roaring64_bitmap_t) ?*roaring64_bitmap_t;
    pub extern fn roaring64_bitmap_rank(r: *const roaring64_bitmap_t, val: u64) u64;
    pub extern fn roaring64_bitmap_select(r: *const roaring64_bitmap_t, rank: u64, element: *u64) bool;
    pub extern fn roaring64_bitmap_get_cardinality(r: *const roaring64_bitmap_t) u64;
    pub extern fn roaring64_bitmap_run_optimize(r: *roaring64_bitmap_t) bool;
    pub extern fn roaring64_bitmap_shrink_to_fit(r: *roaring64_bitmap_t) usize;
    pub extern fn roaring64_bitmap_portable_size_in_bytes(r: *const roaring64_bitmap_t) usize;
    pub extern fn roaring64_bitmap_portable_serialize(r: *const roaring64_bitmap_t, buf: [*]u8) usize;
    pub extern fn roaring64_bitmap_portable_deserialize_safe(buf: [*]const u8, maxbytes: usize) ?*roaring64_bitmap_t;
    pub extern fn roaring64_bitmap_and(a: *const roaring64_bitmap_t, b: *const roaring64_bitmap_t) ?*roaring64_bitmap_t;
    pub extern fn roaring64_bitmap_or(a: *const roaring64_bitmap_t, b: *const roaring64_bitmap_t) ?*roaring64_bitmap_t;
    pub extern fn roaring64_bitmap_andnot(a: *const roaring64_bitmap_t, b: *const roaring64_bitmap_t) ?*roaring64_bitmap_t;
    pub extern fn roaring64_bitmap_and_cardinality(a: *const roaring64_bitmap_t, b: *const roaring64_bitmap_t) u64;
    pub extern fn roaring64_bitmap_or_cardinality(a: *const roaring64_bitmap_t, b: *const roaring64_bitmap_t) u64;
    pub extern fn roaring64_bitmap_andnot_cardinality(a: *const roaring64_bitmap_t, b: *const roaring64_bitmap_t) u64;
    pub extern fn roaring64_iterator_create(r: *const roaring64_bitmap_t) ?*roaring64_iterator_t;
    pub extern fn roaring64_iterator_free(it: *roaring64_iterator_t) void;
    pub extern fn roaring64_iterator_has_value(it: *const roaring64_iterator_t) bool;
    pub extern fn roaring64_iterator_value(it: *const roaring64_iterator_t) u64;
    pub extern fn roaring64_iterator_advance(it: *roaring64_iterator_t) bool;
    pub extern fn roaring64_iterator_move_equalorlarger(it: *roaring64_iterator_t, val: u64) bool;
};
