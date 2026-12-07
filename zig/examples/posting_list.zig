//! A posting list round trip through the wire format: build a sorted
//! document-id list, serialize it, decode it, and walk it back.  The bytes
//! are the sparsemap wire format v2, so the C library's sm_deserialize
//! reads them too.  Built and run by `zig build test` in zig/interop/.

const std = @import("std");
const sparsemap = @import("sparsemap");

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(gpa_state.deinit() == .ok);
    const gpa = gpa_state.allocator();

    // Document ids for one term: a few scattered ids and a dense block.
    var postings = sparsemap.SparseMap.init(gpa);
    defer postings.deinit();
    for ([_]u64{ 17, 4_096, 4_097, 99_999, 1 << 33 }) |doc| _ = try postings.add(doc);
    try postings.addRange(200_000, 210_000);

    // Encode into a buffer sized by serializedSize.
    const bytes = try gpa.alloc(u8, postings.serializedSize());
    defer gpa.free(bytes);
    _ = postings.serializeInto(bytes);

    // Decode.  A malformed buffer is an error, never a crash.
    var decoded = try sparsemap.SparseMap.deserialize(gpa, bytes);
    defer decoded.deinit();
    std.debug.assert(decoded.equals(&postings));

    // Walk the list: the first five ids, then "how many ids below 200_500".
    var it = decoded.iterator();
    var shown: usize = 0;
    while (it.next()) |doc| : (shown += 1) {
        if (shown == 5) break;
        std.debug.print("doc {d}\n", .{doc});
    }
    std.debug.print("{d} docs below 200500, {d} bytes on the wire\n", .{
        decoded.rank(200_500), bytes.len,
    });

    // A truncated buffer is rejected.
    if (sparsemap.SparseMap.deserialize(gpa, bytes[0 .. bytes.len - 8])) |m| {
        var bad = m;
        bad.deinit();
        unreachable;
    } else |err| std.debug.print("truncated stream: {s}\n", .{@errorName(err)});
}
