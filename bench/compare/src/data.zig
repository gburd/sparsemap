//! Dataset files.
//!
//! The succinct-shape generator (gen.py) writes `<name>.pos.bin` (sorted,
//! unique members) and `<name>.q.bin` (query positions); both are a
//! little-endian u64 count followed by that many little-endian u64 values.

const std = @import("std");

pub const ReadError = error{ BadFile, OutOfMemory } || std.Io.Dir.ReadFileAllocError;

/// Reads a "u64 count + values" file.  The caller owns the result.
pub fn readU64File(io: std.Io, gpa: std.mem.Allocator, path: []const u8) ReadError![]u64 {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
    defer gpa.free(bytes);
    if (bytes.len < 8) return error.BadFile;
    const n = std.mem.readInt(u64, bytes[0..8], .little);
    if (n > (bytes.len - 8) / 8 or (bytes.len - 8) != n * 8) return error.BadFile;
    const out = try gpa.alloc(u64, @intCast(n));
    for (out, 0..) |*v, i| v.* = std.mem.readInt(u64, bytes[8 + 8 * i ..][0..8], .little);
    return out;
}

/// `dir/uniform-u100-d0.1.pos.bin` -> `uniform-u100-d0.1`.
pub fn datasetName(path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    if (std.mem.endsWith(u8, base, ".pos.bin")) return base[0 .. base.len - ".pos.bin".len];
    return base;
}

test datasetName {
    try std.testing.expectEqualStrings("a-d0.1", datasetName("x/y/a-d0.1.pos.bin"));
}
