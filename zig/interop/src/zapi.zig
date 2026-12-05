//! Adapters from the harness to the Zig port's public API.
//!
//! WP-Z lands the API piece by piece, so every operation the harness
//! uses is looked up at comptime: an operation is enabled only when
//! `sparsemap.SparseMap` declares it with the parameter count the
//! harness expects.  `report` lists what was enabled, so a soak run says
//! exactly what it exercised.

const std = @import("std");
const sparsemap = @import("sparsemap");

pub const SparseMap = sparsemap.SparseMap;

/// True when SparseMap declares a function `name` taking `params`
/// parameters (counting `self`).
pub fn hasFn(comptime name: []const u8, comptime params: usize) bool {
    if (!@hasDecl(SparseMap, name)) return false;
    const T = @TypeOf(@field(SparseMap, name));
    const info = @typeInfo(T);
    if (info != .@"fn") return false;
    return info.@"fn".params.len == params;
}

/// The operations the harness knows how to drive, with the declaration
/// and parameter count each needs.
pub const Feature = enum {
    add,
    remove,
    contains,
    cardinality,
    is_empty,
    clear,
    clone,
    add_range,
    remove_range,
    flip_range,
    minimum,
    maximum,
    rank,
    rank_range,
    rank_many,
    select,
    select_many,
    next_member,
    prev_member,
    span,
    iterator,
    reverse_iterator,
    to_array,
    union_with,
    intersect_with,
    difference_with,
    symmetric_difference_with,
    union_of,
    intersection_of,
    difference_of,
    symmetric_difference_of,
    union_cardinality,
    intersection_cardinality,
    difference_cardinality,
    xor_cardinality,
    is_subset,
    intersects,
    equals,
    shifted,
    split,
    serialized_size,
    serialize,
    deserialize,
    validate,
    from_sorted,
    add_sorted,

    /// The declaration name and parameter count (self included).
    pub fn decl(f: Feature) struct { []const u8, usize } {
        return switch (f) {
            .add => .{ "add", 2 },
            .remove => .{ "remove", 2 },
            .contains => .{ "contains", 2 },
            .cardinality => .{ "cardinality", 1 },
            .is_empty => .{ "isEmpty", 1 },
            .clear => .{ "clear", 1 },
            .clone => .{ "clone", 2 },
            .add_range => .{ "addRange", 3 },
            .remove_range => .{ "removeRange", 3 },
            .flip_range => .{ "flipRange", 3 },
            .minimum => .{ "minimum", 1 },
            .maximum => .{ "maximum", 1 },
            .rank => .{ "rank", 2 },
            .rank_range => .{ "rankRange", 4 },
            .rank_many => .{ "rankMany", 3 },
            .select => .{ "select", 3 },
            .select_many => .{ "selectMany", 3 },
            .next_member => .{ "nextMember", 2 },
            .prev_member => .{ "prevMember", 2 },
            .span => .{ "span", 4 },
            .iterator => .{ "iterator", 1 },
            .reverse_iterator => .{ "reverseIterator", 1 },
            .to_array => .{ "toArray", 2 },
            .union_with => .{ "unionWith", 2 },
            .intersect_with => .{ "intersectWith", 2 },
            .difference_with => .{ "differenceWith", 2 },
            .symmetric_difference_with => .{ "symmetricDifferenceWith", 2 },
            .union_of => .{ "unionOf", 3 },
            .intersection_of => .{ "intersectionOf", 3 },
            .difference_of => .{ "differenceOf", 3 },
            .symmetric_difference_of => .{ "symmetricDifferenceOf", 3 },
            .union_cardinality => .{ "unionCardinality", 2 },
            .intersection_cardinality => .{ "intersectionCardinality", 2 },
            .difference_cardinality => .{ "differenceCardinality", 2 },
            .xor_cardinality => .{ "xorCardinality", 2 },
            .is_subset => .{ "isSubset", 2 },
            .intersects => .{ "intersects", 2 },
            .equals => .{ "equals", 2 },
            .shifted => .{ "shifted", 3 },
            .split => .{ "split", 2 },
            .serialized_size => .{ "serializedSize", 1 },
            .serialize => .{ "serialize", 2 },
            .deserialize => .{ "deserialize", 2 },
            .validate => .{ "validate", 1 },
            .from_sorted => .{ "fromSorted", 2 },
            .add_sorted => .{ "addSorted", 2 },
        };
    }

    /// True when the Zig port provides this feature.
    pub fn enabled(comptime f: Feature) bool {
        const d = comptime f.decl();
        return comptime hasFn(d[0], d[1]);
    }
};

/// Write one line per feature (enabled or not) to `w`.
pub fn report(w: *std.Io.Writer) std.Io.Writer.Error!void {
    var on: usize = 0;
    inline for (std.meta.fields(Feature)) |fld| {
        const f: Feature = @enumFromInt(fld.value);
        if (comptime f.enabled()) on += 1;
    }
    try w.print("zig API: {d} of {d} harness features present\n", .{ on, std.meta.fields(Feature).len });
    inline for (std.meta.fields(Feature)) |fld| {
        const f: Feature = @enumFromInt(fld.value);
        const d = comptime f.decl();
        if (comptime !f.enabled()) try w.print("  missing: {s}\n", .{d[0]});
    }
}
