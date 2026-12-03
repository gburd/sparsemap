//! Minimal repros for the findings in REVIEW.md.  Each case is a few lines
//! against zroar's public API; run one with
//!
//!     zroar-repro <case>
//!
//! and compare its output with what REVIEW.md says.  Cases that end in a
//! safety-checked panic in ReleaseSafe are built ReleaseFast as well, to
//! show what a production build does with the same input.

const std = @import("std");
const zroar = @import("zroar");

const Bitmap = zroar.Bitmap;

const Case = enum {
    /// set() fails with OutOfMemory while growing the keys node: the key is
    /// already inserted, so the node is left full, which the next insert of
    /// a new key relies on never happening.
    oom_node_full,
    /// set() fails with OutOfMemory while growing a full array container:
    /// the value is already in the container, which is left with no free
    /// slot, so the next insert into it writes past its end.
    oom_array_full,
    /// A buffer whose keys node claims more keys than the buffer holds is
    /// accepted by fromBuffer; the first read walks off the end.
    hostile_num_keys,
    /// A buffer with a zero-size container makes cleanup loop forever.
    hostile_zero_size,
    /// A truncated buffer (shorter than min_buffer_bytes) opens as an empty
    /// bitmap with no error.
    truncated_is_empty,
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) {
        std.debug.print("usage: zroar-repro <case>; cases:", .{});
        for (std.enums.values(Case)) |c| std.debug.print(" {s}", .{@tagName(c)});
        std.debug.print("\n", .{});
        return error.BadArguments;
    }
    const case = std.meta.stringToEnum(Case, args[1]) orelse return error.BadArguments;
    const gpa = std.heap.c_allocator;
    switch (case) {
        .oom_node_full => try oomNodeFull(gpa),
        .oom_array_full => try oomArrayFull(gpa),
        .hostile_num_keys => try hostileNumKeys(gpa),
        .hostile_zero_size => try hostileZeroSize(gpa),
        .truncated_is_empty => try truncatedIsEmpty(gpa),
    }
}

fn oomNodeFull(gpa: std.mem.Allocator) !void {
    _ = gpa;
}

fn oomArrayFull(gpa: std.mem.Allocator) !void {
    _ = gpa;
}

fn hostileNumKeys(gpa: std.mem.Allocator) !void {
    _ = gpa;
}

fn hostileZeroSize(gpa: std.mem.Allocator) !void {
    _ = gpa;
}

fn truncatedIsEmpty(gpa: std.mem.Allocator) !void {
    _ = gpa;
}
