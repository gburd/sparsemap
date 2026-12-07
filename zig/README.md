# sparsemap for Zig

A native Zig port of [sparsemap](../README.md), a compressed bitmap over
the 64-bit universe [0, 2^64 - 1).  It holds the same sets as the C
library, with the same semantics, and reads and writes the same wire
format (v2), so a map serialized by C on any host decodes here and the
other way round.

The library is pure Zig: no C, no dependencies outside `std`, and an
explicit `Allocator` for every operation that allocates.

Long runs cost almost nothing.  A run of set bits that starts on a
2048-bit window boundary is one entry with a 64-bit length, so
`addRange(0, 1 << 43)` stores one entry, and set algebra combines two
runs in O(1) however long they are.  Scattered members cost a 2-bit flag
per 64-bit word of their window, plus the words that are neither all
zeros nor all ones.  [DESIGN.md](DESIGN.md) describes the layout, the
invariants, the algorithms and the porting decisions.

## Install

Requires Zig 0.16.0.  The package lives in the `zig/` directory of the
sparsemap repository, whose top level is the C library.  Fetch the
repository at a release tag (the Zig port is versioned with the C
library, so the tag is the C release tag):

```sh
zig fetch --save=sparsemap git+https://codeberg.org/gregburd/sparsemap#v5.10.0
```

Because the fetched tree is the whole repository, point a module at the
port's root source file in your `build.zig`:

```zig
const repo = b.dependency("sparsemap", .{});
exe.root_module.addImport("sparsemap", b.createModule(.{
    .root_source_file = repo.path("zig/src/sparsemap.zig"),
    .target = target,
    .optimize = optimize,
}));
```

A tarball of the `zig/` directory alone is a complete package with its
own build.zig, and exports the module by name:

```zig
const sparsemap = b.dependency("sparsemap", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("sparsemap", sparsemap.module("sparsemap"));
```

## Quick start

This is [examples/quickstart.zig](examples/quickstart.zig), which the
interop package builds and runs in `zig build test`, so it always
compiles against the current API:

```zig
const std = @import("std");
const sparsemap = @import("sparsemap");

pub fn main() !void {
    var gpa_state: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(gpa_state.deinit() == .ok);
    const gpa = gpa_state.allocator();

    // A map owns its memory; release it with deinit.
    var pages = sparsemap.SparseMap.init(gpa);
    defer pages.deinit();

    // Single members, then a half-open range that becomes one run.
    _ = try pages.add(3);
    _ = try pages.add(70_000);
    try pages.addRange(1 << 40, (1 << 40) + 1_000_000);

    std.debug.assert(pages.contains(3));
    std.debug.assert(!pages.contains(4));
    std.debug.assert(pages.cardinality() == 1_000_002);

    // 2^64 - 1 is never a member, so adding it is an error.
    if (pages.add(std.math.maxInt(u64))) |_| unreachable else |err| {
        std.debug.assert(err == error.OutOfRange);
    }

    // Rank and select are inverse: the n-th member and how many lie below.
    const first_in_run = pages.select(2, true).?;
    std.debug.assert(first_in_run == 1 << 40);
    std.debug.assert(pages.rank(first_in_run) == 2);

    // Set algebra: an allocating form and an in-place form.
    var other = sparsemap.SparseMap.init(gpa);
    defer other.deinit();
    try other.addRange(0, 100);
    var both = try sparsemap.SparseMap.intersectionOf(gpa, &pages, &other);
    defer both.deinit();
    std.debug.assert(both.cardinality() == 1); // just 3
    try pages.unionWith(&other);
    std.debug.assert(pages.cardinality() == 1_000_002 + 99);

    // Iterate in order.
    var it = both.iterator();
    while (it.next()) |x| std.debug.print("member {d}\n", .{x});
}
```

[examples/posting_list.zig](examples/posting_list.zig) round-trips a
posting list through the wire format and shows a truncated stream being
rejected.

## API overview

Everything lives in `sparsemap.SparseMap`.  `m` is a `*SparseMap` (or
`*const SparseMap` for queries), `gpa` is an `std.mem.Allocator`.
"entries" below means the number of runs plus occupied windows.

| Operation | Signature | Notes |
|---|---|---|
| create, free | `init(gpa)`, `deinit()` | `init` does not allocate. |
| copy, reset | `clone(gpa)`, `clear()` | `clear` keeps the capacity. |
| size | `cardinality()`, `isEmpty()` | O(1). |
| membership | `contains(x)` | O(log entries). |
| point updates | `add(x) AddError!bool`, `remove(x) Error!bool` | Return whether the set changed.  `add(maxInt(u64))` is `error.OutOfRange`. |
| bulk build | `fromSorted(gpa, xs) SortedError!SparseMap`, `addSorted(xs) SortedError!void` | `xs` ascending, repeats allowed; one pass, O(xs.len).  `error.Unsorted`, `error.OutOfRange`; on error nothing changes. |
| ranges | `addRange(lo, hi)`, `removeRange(lo, hi)`, `flipRange(lo, hi)` | Half open, `lo >= hi` is a no-op.  Cost does not depend on the width. |
| extremes | `minimum()`, `maximum()` | `?u64`, O(1). |
| rank | `rank(x)`, `rankRange(lo, hi, value)`, `rankMany(xs, out)` | `rank` counts members below `x`; `rankRange` is the inclusive C `sm_rank`. |
| select | `select(n, value)`, `selectMany(ks, out)` | `?u64`; `value = false` selects non-members over [0, 2^64 - 1), like C 5.9. |
| neighbours | `nextMember(x)`, `prevMember(x)` | Inclusive: the C `sm_next_member` / `sm_prev_member` are exclusive. |
| spans | `span(start, len, value)` | `?u64`: the first `p >= start` with `len` positions of membership `value`, like C `sm_span`. |
| iteration | `iterator()`, `reverseIterator()`, `toArray(gpa)` | `it.next() ?u64`.  The map must not change during iteration. |
| set algebra, new map | `unionOf`, `intersectionOf`, `differenceOf`, `symmetricDifferenceOf` | `(gpa, a, b) Error!SparseMap`; also `combine(gpa, a, b, op)`. |
| set algebra, in place | `unionWith`, `intersectWith`, `differenceWith`, `symmetricDifferenceWith` | `(other) Error!void`; `other` may be the map itself.  Also `combineWith`. |
| fused cardinalities | `unionCardinality`, `intersectionCardinality`, `differenceCardinality`, `xorCardinality` | `(a, b) u64`, no allocation. |
| comparisons | `intersects(a, b)`, `isSubset(a, b)`, `equals(a, b)` | No allocation. |
| shift | `shifted(gpa, offset: i64) AddError!SparseMap` | A new map with every member moved by `offset` (C `sm_offset`); members below 0 are dropped, `error.OutOfRange` when one would reach 2^64 - 1. |
| split | `split(idx) Error!SparseMap` | Moves the members `>= idx` into a new map (C `sm_split`); `idx = maxInt(u64)` splits at the median member. |
| wire format | `serializedSize()`, `serializeInto(out) usize`, `serialize(gpa)`, `deserialize(gpa, bytes)` | See "Wire compatibility". |
| self check | `validate()` | Checks every structural invariant; for tests. |

The C library's frozen Elias-Fano view (`sm_freeze`) and locator have
no Zig counterpart.

## Member universe

Members are `u64` values in [0, 2^64 - 1).  The value 2^64 - 1
(`std.math.maxInt(u64)`, `SM_IDX_MAX` in C) is never a member: `add`
returns `error.OutOfRange` for it, `contains` is false, range operations
take a half-open `hi <= maxInt(u64)` and so never reach it, and
`deserialize` rejects a stream that sets it.  `sparsemap.max_member` is
2^64 - 2.

## Wire compatibility

`serialize` writes wire format v2 exactly as described in
[docs/ARCHITECTURE.md](../docs/ARCHITECTURE.md) ("Serialized wire
format"), little-endian on every host.  Runs are split into RLE chunks
of at most 0x7FFFF800 bits, as the C 5.9 writer does.  The bytes need
not equal what the C library writes for the same set (a C map can hold
reduced-capacity or adjacent chunks), but each side reads the other's.

`deserialize` reads streams from this port, from the C library on a
host of either byte order, and from the Rust crate.  It applies the C
`sm_validate` rules: any stream C rejects is an error here, empty chunks
are dropped first as in C, and a stream that decodes always yields a
valid map.  It never trusts the cardinality hint.  Arbitrary bytes are
safe input.

The interop package in [interop/](interop/) checks all of this against
the C library itself: a fixed set of shapes (small-set mode, sparse
windows, runs of 5000, 2^31 + 77 and 2^43 bits, gaps, the top window,
reduced capacity) in both directions and both byte orders, hostile and
bit-flipped streams, and a differential soak that drives the Zig port
and the C library with one random operation stream.

## Errors

Only operations that allocate or parse return error unions, and each
uses a precise error set:

- `Error = error{OutOfMemory}` for mutations that allocate.  On
  `OutOfMemory` the map is unchanged.
- `AddError = error{ OutOfMemory, OutOfRange }` for `add` and `shifted`.
- `SortedError = error{ OutOfMemory, OutOfRange, Unsorted }` for
  `fromSorted` and `addSorted`.
- `DecodeError = error{ TooShort, BadMagic, UnsupportedVersion, Corrupt,
  OutOfMemory }` for `deserialize`.

Queries never fail.  Lookups that can miss return an optional.

## Memory model and ownership

A `SparseMap` owns its memory and allocates it from the allocator passed
to `init` (or `clone`, `deserialize`, the allocating set operations).
Release it with `deinit` through that same map.  Slices returned by
`toArray` and `serialize` are allocated from the `gpa` argument and
belong to the caller.  An iterator borrows the map: any mutation
invalidates it.

## Thread safety

None internally.  Concurrent reads of a map that nothing modifies are
safe; any mutation needs exclusive access.

## Performance

Queries are a binary search over the entries plus O(1) work inside a
window (`contains`, `rank`, `select`, `nextMember`), and `cardinality`,
`minimum` and `maximum` are O(1).  A point update inside a window that
stays a bitmap is O(log entries) plus a bounded update of a blocked rank
directory; one that creates or removes an entry moves the later
entries.  Set operations and fused cardinalities walk both entry arrays
once.  `fromSorted` builds a map in one pass.  DESIGN.md has the full
cost table and development timings from a shared, noisy host.

No benchmark results are published for the Zig port yet.  The
comparison against the C library runs on dedicated hardware before a
release, and its results will be summarized here.

## Building and testing

In this directory:

```sh
zig build test        # unit and property tests, Debug, ReleaseSafe and ReleaseFast
zig build bench -- <name>.pos.bin   # development timings on one dataset
zig build test -Dtarget=s390x-linux -fqemu   # big-endian, needs qemu-user
zig fmt --check .
```

In [interop/](interop/), which compiles `../../sm.c` as an oracle and so
is a separate package (the library itself never links C):

```sh
zig build test                                 # wire tests, examples, 3 s soak
zig build diff -- --seed 7 --seconds 600       # longer differential soak
zig build c-bugs                               # known C library bugs (red until C is fixed)
```

## Versioning

The Zig port is versioned in lockstep with the C library: Zig release
X.Y.Z holds the same sets and reads and writes the same wire format as
C release X.Y.Z.  [CHANGELOG.md](CHANGELOG.md) lists the Zig-specific
changes.

## License

MIT, the same as the rest of the repository.  See [LICENSE](../LICENSE).
