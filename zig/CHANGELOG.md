# Changelog: sparsemap for Zig

Changes to the Zig port in `zig/`.  The port is versioned in lockstep
with the C library (see the repository's CHANGELOG.md for the C side).

## 5.11.0 (2026-12-14)

- `deserialize` reads a small-set body of up to 64 words (4096 bits),
  which the C library writes from 5.11.0 on; 5.10.0 refused more than
  16.
- Requires Zig 0.17 (`minimum_zig_version` 0.17.0): the build scripts
  and the interop harness are ported; the library source is unchanged.

## 5.10.0 (2026-12-07)

First release of the native Zig port.

- `SparseMap`: a compressed bitmap over [0, 2^64 - 1) with the C
  library's set semantics.  Point and range updates (`add`, `remove`,
  `addRange`, `removeRange`, `flipRange`), `contains`, `cardinality`,
  `minimum`, `maximum`, `rank`, `rankRange`, `rankMany`, `select` for
  members and non-members, `selectMany`, `nextMember`, `prevMember`,
  forward and reverse iterators, `toArray`, `span`, `fromSorted` and
  `addSorted` (a one-pass bulk build from ascending values), set algebra
  in place and allocating, fused cardinalities, `intersects`,
  `isSubset`, `equals`, `shifted` (C `sm_offset`), `split` (C
  `sm_split`), `clone` and `validate`.
- Wire format v2 in both directions: `serialize`, `serializeInto`,
  `serializedSize` and `deserialize`.  The writer is little-endian on
  every host and splits runs at 0x7FFFF800 bits as C 5.9 does; the
  reader accepts streams of either byte order and applies the C
  `sm_validate` rules.
- Run lengths are 64-bit, so a run of 2^43 bits or more decodes and
  combines exactly.
- No C and no dependencies outside `std`; an explicit `Allocator`
  everywhere, precise error sets, and the map left unchanged on
  `OutOfMemory`.
- `zig/interop/`, a separate package that compiles the C library as an
  oracle: wire tests in both directions and both byte orders, hostile
  and bit-flipped streams, the examples, and a differential soak
  (`zig build diff -- --seed N --seconds S`).
- Examples: `examples/quickstart.zig` and `examples/posting_list.zig`.
