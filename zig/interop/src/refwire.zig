//! A small, independent reader of the sparsemap wire format v2
//! (docs/ARCHITECTURE.md "Serialized wire format"), used as a third
//! opinion next to the C and Zig decoders.  It turns a stream into the
//! sorted list of maximal runs [lo, hi) of members, so two maps can be
//! compared exactly however long their runs are.  It is written for
//! clarity, not speed, and accepts only well-formed streams.

const std = @import("std");

/// The magic as a little-endian u32: the bytes 73 6d 31 30 ("sm10").
pub const magic: u32 = 0x30316d73;
/// Length of the stream header.
pub const header_len: usize = 16;

/// A half-open run of members [lo, hi); hi <= 2^64 - 1.
pub const Run = struct { lo: u64, hi: u64 };

pub const Error = error{ TooShort, BadMagic, UnsupportedVersion, Corrupt, OutOfMemory };

/// Read body word `i` of `bytes` in byte order `endian`.
fn word(bytes: []const u8, i: usize, endian: std.builtin.Endian) Error!u64 {
    const off = header_len + i * 8;
    if (off + 8 > bytes.len) return error.Corrupt;
    return std.mem.readInt(u64, bytes[off..][0..8], endian);
}

/// Appends members to a run list, merging adjacent runs.
const RunList = struct {
    gpa: std.mem.Allocator,
    runs: *std.ArrayList(Run),
    /// Exclusive end of everything emitted so far (u65 so that a stream
    /// claiming bit 2^64 - 1 is caught instead of wrapping).
    end: u65 = 0,

    fn push(r: *RunList, lo: u65, hi: u65) Error!void {
        if (lo >= hi) return;
        if (lo < r.end) return error.Corrupt; // chunks out of order or overlapping
        if (hi > std.math.maxInt(u64)) return error.Corrupt; // sets 2^64 - 1
        const items = r.runs.items;
        if (items.len > 0 and items[items.len - 1].hi == lo) {
            items[items.len - 1].hi = @intCast(hi);
        } else {
            try r.runs.append(r.gpa, .{ .lo = @intCast(lo), .hi = @intCast(hi) });
        }
        r.end = hi;
    }

    /// Emit the set bits of `w`, which holds bits [base, base + 64).
    fn pushWord(r: *RunList, base: u65, w: u64) Error!void {
        var x = w;
        while (x != 0) {
            const lo: u7 = @ctz(x);
            const ones: u7 = @ctz(~(x >> @intCast(lo)));
            try r.push(base + lo, base + lo + ones);
            if (lo + ones >= 64) break;
            x &= ~((@as(u64, 1) << @intCast(lo + ones)) - 1);
        }
    }
};

/// Decode `bytes` into its member runs, appended to `out` (cleared
/// first).  The caller owns `out`.
pub fn decodeRuns(gpa: std.mem.Allocator, bytes: []const u8, out: *std.ArrayList(Run)) Error!void {
    out.clearRetainingCapacity();
    if (bytes.len < header_len + 8) return error.TooShort;
    const flags = bytes[5];
    const endian: std.builtin.Endian = if (flags & 1 != 0) .little else .big;
    if (std.mem.readInt(u32, bytes[0..4], endian) != magic) return error.BadMagic;
    if (bytes[4] != 2) return error.UnsupportedVersion;
    if ((bytes.len - header_len) % 8 != 0) return error.Corrupt;
    var rl: RunList = .{ .gpa = gpa, .runs = out };
    const head = try word(bytes, 0, endian);
    if (head >> 63 != 0) {
        const n: usize = @intCast(head & 0xffff_ffff);
        if (n > 64 or header_len + 8 + n * 8 != bytes.len) return error.Corrupt;
        for (0..n) |i| try rl.pushWord(@as(u65, i) * 64, try word(bytes, 1 + i, endian));
        return;
    }
    var i: usize = 1;
    var chunk: u64 = 0;
    while (chunk < head) : (chunk += 1) {
        const start: u65 = try word(bytes, i, endian);
        const desc = try word(bytes, i + 1, endian);
        i += 2;
        if (start % 2048 != 0) return error.Corrupt;
        if (desc >> 62 == 0b01) {
            const len: u65 = desc & 0x7fff_ffff;
            const cap: u65 = (desc >> 31) & 0x7fff_ffff;
            if (len > cap) return error.Corrupt;
            try rl.push(start, start + len);
            // A chunk owns its capacity: the next one starts at or after.
            rl.end = @max(rl.end, start + cap);
            continue;
        }
        for (0..32) |s| {
            const base = start + @as(u65, s) * 64;
            switch (@as(u2, @truncate(desc >> @intCast(s * 2)))) {
                0b11 => try rl.push(base, base + 64),
                0b10 => {
                    try rl.pushWord(base, try word(bytes, i, endian));
                    i += 1;
                },
                else => {},
            }
        }
        rl.end = @max(rl.end, start + 2048);
    }
    if (header_len + i * 8 != bytes.len) return error.Corrupt;
}

/// Total members in a run list.
pub fn runsCardinality(runs: []const Run) u64 {
    var n: u64 = 0;
    for (runs) |r| n += r.hi - r.lo;
    return n;
}

/// Rewrite a little-endian stream in place as the stream a big-endian
/// writer of the same map would produce, or the reverse: byte-swap the
/// magic, the cardinality hint and every body word, and flip flags bit 0.
pub fn swapEndian(bytes: []u8) void {
    std.mem.reverse(u8, bytes[0..4]);
    bytes[5] ^= 1;
    std.mem.reverse(u8, bytes[8..16]);
    var off: usize = header_len;
    while (off + 8 <= bytes.len) : (off += 8) std.mem.reverse(u8, bytes[off..][0..8]);
}

test "decodeRuns reads a hand-built little-endian stream" {
    const gpa = std.testing.allocator;
    // Two chunks: an RLE run of 5000 bits at 0 (capacity 6144), then a
    // sparse chunk at 8192 with slot 0 all ones and slot 1 mixed (bit 3).
    const words = [_]u64{
        2,
        0,
        (@as(u64, 1) << 62) | (6144 << 31) | 5000,
        8192,
        0b1011,
        1 << 3,
    };
    var buf: [header_len + words.len * 8]u8 = undefined;
    std.mem.writeInt(u32, buf[0..4], magic, .little);
    buf[4] = 2;
    buf[5] = 1;
    buf[6] = 0;
    buf[7] = 0;
    std.mem.writeInt(u64, buf[8..16], 5000 + 64 + 1, .little);
    for (words, 0..) |w, k| std.mem.writeInt(u64, buf[header_len + k * 8 ..][0..8], w, .little);
    var runs: std.ArrayList(Run) = .empty;
    defer runs.deinit(gpa);
    try decodeRuns(gpa, &buf, &runs);
    try std.testing.expectEqualSlices(Run, &.{
        .{ .lo = 0, .hi = 5000 },
        .{ .lo = 8192, .hi = 8192 + 64 },
        .{ .lo = 8192 + 67, .hi = 8192 + 68 },
    }, runs.items);
    swapEndian(&buf);
    try decodeRuns(gpa, &buf, &runs);
    try std.testing.expectEqual(@as(u64, 5065), runsCardinality(runs.items));
}
