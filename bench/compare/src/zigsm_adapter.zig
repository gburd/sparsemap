//! Adapter for the Zig sparsemap port (WP-Z).  Written against the port's
//! API as it stands: `SparseMap.init(gpa)`, `deinit`, `add`, `addRange`,
//! `remove`, `contains`, `cardinality`, `clone(gpa)`, the allocating
//! `unionOf`/`intersectionOf`/`differenceOf(gpa, a, b)` and the fused
//! `unionCardinality`/`intersectionCardinality`/`differenceCardinality(a,
//! b)`; and against what its brief promises next: `rank(x)` (members <
//! x), `select(n, true)` (?u64), `nextMember`, `iterator().next()`,
//! `serializedSize`, `serialize(slice)`, `deserialize(gpa, bytes)`.
//!
//! The port is being written while this harness is, so every call is
//! wired only when the port declares it (`@hasDecl`), and a row whose
//! call is missing prints n/a for the port instead of failing the build.
//! Where a declared signature differs, the compile error points here,
//! which is where it gets fixed.

const std = @import("std");
const data = @import("data.zig");
const mem = @import("mem.zig");

pub fn Adapter(comptime mod: type) type {
    const SM = mod.SparseMap;
    return struct {
        const Self = @This();
        pub const name = "zig-sm";
        pub const has_rank = @hasDecl(SM, "rank");
        pub const has_select = @hasDecl(SM, "select");
        pub const has_next = @hasDecl(SM, "nextMember");
        pub const has_iter = @hasDecl(SM, "iterator");
        pub const has_fused = @hasDecl(SM, "unionCardinality") and
            @hasDecl(SM, "intersectionCardinality") and @hasDecl(SM, "differenceCardinality");
        pub const has_setops = @hasDecl(SM, "unionOf") and @hasDecl(SM, "intersectionOf") and
            @hasDecl(SM, "differenceOf");
        pub const has_serialize = @hasDecl(SM, "serialize") and @hasDecl(SM, "serializedSize") and
            (@hasDecl(mod, "deserialize") or @hasDecl(SM, "deserialize"));
        pub const has_clone = @hasDecl(SM, "clone");
        pub const locator = false;

        m: SM,

        pub fn hook() void {}

        pub fn build(set: data.Set) error{ OutOfMemory, BuildFailed }!Self {
            var m = SM.init(mem.allocator());
            errdefer m.deinit();
            for (set.ranges) |r| m.addRange(r[0], r[1]) catch return error.OutOfMemory;
            if (@hasDecl(SM, "addSorted")) {
                m.addSorted(set.members) catch return error.BuildFailed;
            } else {
                for (set.members) |x| _ = m.add(x) catch return error.BuildFailed;
            }
            return .{ .m = m };
        }

        pub fn buildRandomOrder(set: data.Set, order: []const u64) error{ OutOfMemory, BuildFailed }!Self {
            _ = set;
            var m = SM.init(mem.allocator());
            errdefer m.deinit();
            for (order) |x| _ = m.add(x) catch return error.BuildFailed;
            return .{ .m = m };
        }

        pub fn deinit(self: *Self) void {
            self.m.deinit();
        }

        pub fn cardinality(self: *const Self) u64 {
            return self.m.cardinality();
        }

        pub fn contains(self: *const Self, x: u64) bool {
            return self.m.contains(x);
        }

        pub fn rank(self: *const Self, x: u64) u64 {
            if (!has_rank) unreachable;
            return self.m.rank(x);
        }

        pub fn select(self: *const Self, k: u64) u64 {
            if (!has_select) unreachable;
            return self.m.select(k, true) orelse std.math.maxInt(u64);
        }

        /// Smallest member >= x.  The brief's nextMember mirrors C's
        /// sm_next_member (strictly greater than its argument); the
        /// adapter asks for > x - 1, and for x == 0 checks 0 itself.
        pub fn next(self: *const Self, x: u64) ?u64 {
            if (!has_next) unreachable;
            if (x == 0) {
                if (self.m.contains(0)) return 0;
                return self.m.nextMember(0);
            }
            return self.m.nextMember(x - 1);
        }

        pub fn iterSum(self: *const Self) u64 {
            var sum: u64 = 0;
            if (has_iter) {
                var it = self.m.iterator();
                while (it.next()) |x| sum +%= x;
            } else unreachable;
            return sum;
        }

        pub fn remove(self: *Self, x: u64) bool {
            return self.m.remove(x) catch false;
        }

        pub fn unionCard(a: *const Self, b: *const Self) u64 {
            return SM.unionCardinality(&a.m, &b.m);
        }
        pub fn interCard(a: *const Self, b: *const Self) u64 {
            return SM.intersectionCardinality(&a.m, &b.m);
        }
        pub fn diffCard(a: *const Self, b: *const Self) u64 {
            return SM.differenceCardinality(&a.m, &b.m);
        }

        fn resultCard(r: anytype) u64 {
            var m = r catch return std.math.maxInt(u64);
            defer m.deinit();
            return m.cardinality();
        }
        pub fn unionOf(a: *const Self, b: *const Self) u64 {
            return resultCard(SM.unionOf(mem.allocator(), &a.m, &b.m));
        }
        pub fn interOf(a: *const Self, b: *const Self) u64 {
            return resultCard(SM.intersectionOf(mem.allocator(), &a.m, &b.m));
        }
        pub fn diffOf(a: *const Self, b: *const Self) u64 {
            return resultCard(SM.differenceOf(mem.allocator(), &a.m, &b.m));
        }

        pub fn serializedSize(self: *const Self) usize {
            return self.m.serializedSize();
        }

        pub fn serializeInto(self: *const Self, buf: []u8) usize {
            const n = self.m.serializedSize();
            _ = self.m.serialize(buf[0..n]) catch return 0;
            return n;
        }

        pub fn clone(self: *const Self) error{ OutOfMemory, BuildFailed }!Self {
            return .{ .m = try self.m.clone(mem.allocator()) };
        }

        pub fn openCard(bytes: []const u8) u64 {
            const deser = if (@hasDecl(SM, "deserialize")) SM.deserialize else mod.deserialize;
            var m = deser(mem.allocator(), bytes) catch return std.math.maxInt(u64);
            defer m.deinit();
            return m.cardinality();
        }

        pub fn openCount(bytes: []const u8, probe: u64) u64 {
            const deser = if (@hasDecl(SM, "deserialize")) SM.deserialize else mod.deserialize;
            var m = deser(mem.allocator(), bytes) catch return std.math.maxInt(u64);
            defer m.deinit();
            return @intFromBool(m.contains(probe));
        }
    };
}
