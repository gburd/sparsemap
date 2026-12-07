//! The C sparsemap library as the driver sees it: the slice of sm.h it
//! calls, declared by hand for one SPARSEMAP_PREFIX.
//!
//! build.zig compiles ../../sm.c twice with different prefixes (the native
//! -O3 build and the portable -O2 build), so every function is looked up by
//! its prefixed linker name with `@extern`.  Every type that crosses is an
//! opaque pointer, an integer, a bool or a small extern struct, so no
//! `@cImport` is needed.

const std = @import("std");

/// SM_IDX_MAX: never a member, and the "not found" return of every lookup.
pub const idx_max: u64 = std.math.maxInt(u64);

/// sm_cursor_t, field for field.
pub const Cursor = extern struct {
    offset: usize = std.math.maxInt(usize),
    start_idx: u64 = 0,
    prev_offset: usize = std.math.maxInt(usize),
};

pub const Map = opaque {};
pub const Locator = opaque {};

/// sm_allocator_t.
pub const Allocator = extern struct {
    malloc: *const fn (usize) callconv(.c) ?*anyopaque,
    realloc: *const fn (?*anyopaque, usize) callconv(.c) ?*anyopaque,
    free: *const fn (?*anyopaque) callconv(.c) void,
};

/// The C API under `prefix`, e.g. `Api("smn_")`.
pub fn Api(comptime prefix: []const u8) type {
    return struct {
        fn ext(comptime T: type, comptime name: []const u8) T {
            return @extern(T, .{ .name = prefix ++ name });
        }

        pub const set_allocator = ext(*const fn (Allocator) callconv(.c) void, "sm_set_allocator");
        pub const create = ext(*const fn (usize) callconv(.c) ?*Map, "sm_create");
        pub const copy = ext(*const fn (*const Map) callconv(.c) ?*Map, "sm_copy");
        pub const get_capacity = ext(*const fn (*const Map) callconv(.c) usize, "sm_get_capacity");
        pub const set_data_size = ext(
            *const fn (*Map, ?[*]u8, usize) callconv(.c) ?*Map,
            "sm_set_data_size",
        );
        pub const add_grow_cursor = ext(
            *const fn (*?*Map, u64, *Cursor) callconv(.c) u64,
            "sm_add_grow_cursor",
        );
        pub const free = ext(*const fn (?*Map) callconv(.c) void, "sm_free");
        pub const add_grow = ext(*const fn (*?*Map, u64) callconv(.c) u64, "sm_add_grow");
        pub const add_many_grow = ext(
            *const fn (*?*Map, [*]const u64, usize) callconv(.c) bool,
            "sm_add_many_grow",
        );
        pub const remove = ext(*const fn (*Map, u64) callconv(.c) u64, "sm_remove");
        pub const contains = ext(
            *const fn (*const Map, u64, ?*Cursor) callconv(.c) bool,
            "sm_contains",
        );
        pub const cardinality = ext(*const fn (*Map) callconv(.c) usize, "sm_cardinality");
        pub const get_size = ext(*const fn (*Map) callconv(.c) usize, "sm_get_size");
        pub const rank = ext(
            *const fn (*Map, u64, u64, bool) callconv(.c) usize,
            "sm_rank",
        );
        pub const select = ext(*const fn (*Map, u64, bool) callconv(.c) u64, "sm_select");
        pub const next_member = ext(
            *const fn (*const Map, u64, ?*Cursor) callconv(.c) u64,
            "sm_next_member",
        );
        pub const scan = ext(
            *const fn (*const Map, *const fn ([*]u64, usize, ?*anyopaque) callconv(.c) void, usize, ?*anyopaque) callconv(.c) void,
            "sm_scan",
        );
        pub const to_array = ext(
            *const fn (*const Map, ?[*]u64, *usize) callconv(.c) void,
            "sm_to_array",
        );
        pub const union_ = ext(*const fn (*const Map, *const Map) callconv(.c) ?*Map, "sm_union");
        pub const intersection = ext(
            *const fn (*const Map, *const Map) callconv(.c) ?*Map,
            "sm_intersection",
        );
        pub const difference = ext(
            *const fn (*const Map, *const Map) callconv(.c) ?*Map,
            "sm_difference",
        );
        pub const union_cardinality = ext(
            *const fn (*const Map, *const Map) callconv(.c) usize,
            "sm_union_cardinality",
        );
        pub const intersection_cardinality = ext(
            *const fn (*const Map, *const Map) callconv(.c) usize,
            "sm_intersection_cardinality",
        );
        pub const difference_cardinality = ext(
            *const fn (*const Map, *const Map) callconv(.c) usize,
            "sm_difference_cardinality",
        );
        pub const add_range = ext(*const fn (*Map, u64, u64) callconv(.c) bool, "sm_add_range");
        pub const serialized_size = ext(
            *const fn (*const Map) callconv(.c) usize,
            "sm_serialized_size",
        );
        pub const serialize = ext(
            *const fn (*const Map, [*]u8, usize) callconv(.c) usize,
            "sm_serialize",
        );
        pub const deserialize = ext(
            *const fn ([*]const u8, usize) callconv(.c) ?*Map,
            "sm_deserialize",
        );
        pub const shrink_to_fit = ext(*const fn (*Map) callconv(.c) ?*Map, "sm_shrink_to_fit");
        pub const validate = ext(*const fn (*const Map) callconv(.c) bool, "sm_validate");
        pub const locator_build = ext(
            *const fn (*const Map) callconv(.c) ?*Locator,
            "sm_locator_build",
        );
        pub const locator_free = ext(*const fn (?*Locator) callconv(.c) void, "sm_locator_free");
        pub const locator_contains = ext(
            *const fn (*const Locator, u64) callconv(.c) bool,
            "sm_locator_contains",
        );
        pub const locator_rank = ext(
            *const fn (*const Locator, u64, u64, bool) callconv(.c) usize,
            "sm_locator_rank",
        );
        pub const locator_select = ext(
            *const fn (*const Locator, u64, bool) callconv(.c) u64,
            "sm_locator_select",
        );
        pub const locator_next_member = ext(
            *const fn (*const Locator, u64) callconv(.c) u64,
            "sm_locator_next_member",
        );
    };
}
