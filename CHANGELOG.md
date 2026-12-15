# Changelog

Notable changes per release.  The Rust port keeps its own log in
[rust/CHANGELOG.md](rust/CHANGELOG.md); versions are held in lockstep
across the C library, the Rust crate and the Python binding, so a
release exists even where one of them is functionally unchanged.

## Unreleased

### Fixed

- **32-bit hosts gave wrong answers for members at or above 2^32**, and
  have since 5.7.0.  The library kept member indices and counts in
  `size_t` in many places, which on an ILP32 host (i386, armv7) drops
  the high word.  `sm_split` moved the wrong members out of a chunk
  above 2^32; `sm_union`, `sm_intersection`, `sm_difference` and the
  run emitters lost or misplaced members past 2^32; `sm_offset`
  misplaced runs whose new start is past 2^32; and a small map answered
  `sm_contains` for 2^38 + 5 with bit 5, which `sm_remove(2^38 + 5)`
  then cleared.  Every such index is now 64-bit.  64-bit hosts are
  unchanged and write the same bytes.
- **Counts returned as `size_t` saturate at `SIZE_MAX` on 32-bit
  hosts** instead of wrapping modulo 2^32.  That covers
  `sm_cardinality`, `sm_rank`, `sm_rank_many`, `sm_locator_rank`,
  `sm_frozen_cardinality`, `sm_frozen_rank` and the `sm_*_cardinality`
  pair counts.  A map of 2^33 members used to report 0.  The wire
  header still records the exact count.  Signatures are unchanged.

## 5.11.0

Small maps up to 4096 bits are stored as PostgreSQL's `Bitmapset` stores
them, and the library's own results take the memory they need instead
of a 1 KiB floor.  Two small maps are compared and combined word by
word.

**A wire-compatibility note:** 5.11.0 writes a small-set body of up to
64 words, which readers through 5.10.0 (C, Rust and Zig) refuse; every
file 5.10.0 and earlier wrote still loads.  The wire-format version
stays 2.  `sizeof(struct sparsemap)` and every function signature are
unchanged.

### Changed

- **Small-set mode reaches 4096 bits (64 words), up from 1024.**  A set
  whose largest member is below 4096 is stored as a bare word array
  behind the 8-byte header, the same bytes as a PostgreSQL `Bitmapset`
  with the same largest member, whenever that is no larger than the
  chunk form.  **Readers through 5.10.0 refuse a small body of 17 to 64
  words**, in C (`sm_validate`, `sm_open`, `sm_deserialize`), the Rust
  crate and the Zig port; files written by 5.10.0 and earlier still
  load.  The wire-format version stays 2.
- **Results and constructors are sized to what they hold.**
  `sm_create(0)` is the 8-byte empty map (was 1024 bytes); the set
  operations, `sm_offset`, `sm_extract_range` and the `sm_create_*`
  constructors return a map at exact fit; `sm_copy` copies only the used
  bytes; `sm_add_grow` grows by half, at least 128 bytes (was doubling
  with a 4 KiB floor).  A non-growing `sm_add` on a fresh result now
  usually fails with ENOSPC; use `sm_add_grow`.
- **`sm_add` and `sm_remove` no longer refuse calls that need no room.**
  A remove that empties a word or a chunk, or an add into an existing
  payload word, now succeeds in an exact-fit buffer.

### Performance

Two small maps are compared and combined word by word, and the run
iterator no longer clears 16 KiB on every two-map query.  Instructions
per call against PostgreSQL's `bitmapset.c`, both at `-O2`, for a
three-member set in one word (callgrind):

| | Bitmapset | 5.10.0 | now |
|---|---|---|---|
| `sm_equals` | 22 | 34,309 | 125 |
| `sm_is_subset` | 23 | 34,154 | 81 |
| `sm_union` + free | 188 | 9,043 | 407 |
| `sm_add` of a member | 28 | 148 | 70 |
| `sm_cardinality` after an add | 75 | 205 | 82 |
| `sm_create_singleton` + free | 273 | 758 | 223 |

`sm_contains` and iteration are unchanged (34 and 238 instructions
against 19 and 104).  The union, intersection or singleton of a
three-member map takes 64 heap bytes (5.10.0: 1072).

### Fixed

- **A remove left a small map in the larger form.**  Emptying an
  interior word can make the chunk form smaller; `sm_remove` now takes
  it ({16, 131, 320} is 48 bytes, not 56).

### Toolchain

The dev shell is on nixos-26.11 (gcc 16, clang 21, meson 1.12), the
property tests on libhegel-v0.47.1, the Zig port on Zig 0.17, and CI on
current pinned actions.  gcc 16 found an out-of-bounds read warning in
`__sm_promote` in diagnostic builds (5.10.0 has it too); the copy is
now clamped.

## 5.10.0

A correctness release, and the first with a native Zig port.  Every fix
below is a bug in 5.9.0 and earlier, found by new tooling built for this
release: a fuzzer that runs every mutating call under tight buffers and
failing allocations, a generator that checks every reader against an
independent decoder on every stream `sm_validate` accepts, two libFuzzer
targets, a libcmc model check of the per-chunk code, and the Zig port's
differential soak against this library.  Each fix has a test that fails
on 5.9.0.

No wire-format version change (still 2).  `sizeof(struct sparsemap)`,
`sizeof(sm_cursor_t)` and every function signature are unchanged.

### Fixed: data loss and wrong answers

- **An in-place set operation turned an allocation failure into an empty
  result.**  `sm_union_inplace`, `sm_intersection_inplace`,
  `sm_difference_inplace` and `sm_xor_inplace` treated the NULL that a
  failed allocation returns as "the result is empty": `dst` was cleared
  and returned as a success.  They now return NULL and leave `dst`
  unchanged.
- **`sm_split` could leave members in both maps, or in neither.**  When
  the split point fell inside an RLE run and either buffer was short,
  `sm_split` stopped part way: it returned success with errno ENOSPC and
  members in both maps, or returned ENOSPC after moving members, so a
  caller that grew the buffer and retried split an already-changed map.
  Both maps passed `sm_validate`.  `sm_split` is now all-or-nothing: it
  completes, or it fails and both maps hold exactly what they held.  A
  split at or past the end of a run whose chunk was wider than the run
  also left an empty chunk behind (`sm_minimum` 0, `sm_validate` false).
- **`sm_rank`, `sm_rank_many`, the locator's rank and `sm_scan` misplaced
  bits after a reduced-capacity (NONE) slot.**  They skipped the slot
  without counting its 64 positions, so every later bit of the chunk was
  counted or delivered 64 positions too low, while `sm_contains`,
  `sm_select` and the iterators placed it correctly.  The writer never
  produces that shape, but `sm_validate` accepted it.
- **`sm_get_size` read a freshly wrapped buffer's leftover bytes as
  chunks.**  On an `sm_wrap` buffer that was never cleared,
  `sm_statistics` could crash and `sm_serialized_size` followed by
  `sm_cardinality` could report members that were never added.
- **`sm_rank_many` and `sm_select_many` returned no answers in a
  `SPARSEMAP_DIAGNOSTIC` build** (since 5.3.0): the sorted-input check
  consumed the loop counter.

### Fixed: a failed call now leaves the map unchanged

sm.h promises that a mutating call that fails leaves the map as it was.
These did not, though no member was lost:

- `sm_add` (and `sm_assign`, `sm_add_grow`) could return ENOSPC after
  turning an empty map into a small-set map, or after promoting a
  small-set map to chunk form.
- `sm_remove` (and `sm_pop_first`, `sm_pop_last`) could return ENOSPC
  after demoting the map to small-set form.
- `sm_add_many` returned false with errno 0, not ENOSPC, when two or more
  members did not fit.

sm.h now says that `sm_intersection_inplace` and `sm_difference_inplace`
can grow and relocate `dst` and can fail, like `sm_union_inplace`;
always assign their result.

### Changed: `sm_validate` checks the form the writers produce

`sm_validate` now rejects three shapes no current writer produces:

- a MIXED payload word of all zeros or all ones;
- a NONE slot below a data slot;
- an RLE capacity that is not a positive multiple of 2048, or that is
  larger than 0x7FFFF800.

Writers through 5.2.0 left the first two, and the capacities, in files,
and 5.8.5 wrote runs of up to 2^31 - 1 bits in one chunk.  On some of
them the readers answered wrongly: `sm_maximum` and `sm_minimum`
reported bits that are not members, and `sm_is_empty` disagreed with
`sm_cardinality`.  On others `sm_union`, `sm_add` and `sm_offset` built
invalid maps.

`sm_open`, `sm_open_copy` and `sm_deserialize` rewrite those shapes into
the current form when they load a stream, without changing any member.
A census of 32,000 maps from each writer version from 4.0.0 to 5.9.0
found no stream that 5.9.0 loads and 5.10.0 refuses; a few streams
written before 5.6.0 that 5.9.0 refused now load.  A 5.8.5 run longer
than 0x7FFFF800 bits is split, which needs 16 more bytes per split:
`sm_open`, which works in the caller's buffer, fails with ENOSPC and
leaves the buffer unchanged when that room is missing.  Use
`sm_open_copy` for such a map.

### Performance

Measured on a dedicated bare-metal x86-64 host (Xeon 8488C, Amazon
Linux 2023, gcc 11.5 -O3 -march=native, pinned to one core, frequency
fixed, three alternating rounds), 5.9.0 against 5.10.0 on the same maps:

| operation, two 10^6-member maps at density 1% in a 10^8 universe | 5.9.0 | 5.10.0 |
|---|---|---|
| `sm_union_cardinality` | 170 ms | 2.1 ms (82x) |
| `sm_intersection_cardinality` | 170 ms | 2.1 ms (82x) |
| `sm_difference_cardinality`, `sm_xor_cardinality` | 171 ms | 2.1 ms (83x) |
| `sm_union_cardinality`, 10^7 members at 10% | 629 ms | 5.8 ms (109x) |
| `sm_equals` plus `sm_hash` of one map | 252 ms | 81 ms (3.1x) |

- The fused cardinalities count window by window with popcount instead
  of decoding every member.
- The run iterator behind `sm_equals`, `sm_compare`, `sm_hash`, `sm_xor`,
  `sm_overlap` and the subset tests decodes each word's runs with
  count-trailing-zeros instead of one bit at a time.

bench/compare/REPORT-5.10.0.md has the full comparison of C sparsemap, the Zig
port, zroar and CRoaring from the same host.  In short: without its
locator C sparsemap answers a random contains, rank or select by
walking its chunk stream, so on large maps it is slower than the three
indexed implementations by orders of magnitude; with the locator it is
close: its select is the fastest of the four (0.7x to 1.0x the best),
its contains and rank are 1.1x to 4.6x the best, and its successor
query 2.3x to 5.4x.  The Zig port's point queries match or beat zroar
and CRoaring on most data sets, and it is the fastest at rank and
successor (zroar offers neither).  zroar is fastest at opening a stored buffer, at
iteration and at random inserts.  On run-heavy and clustered data
sparsemap is the smallest of the four; on uniform sparse data zroar
and CRoaring are about 2.8x smaller.

### Added

- **A native Zig port in `zig/`** (Zig 0.16, no dependencies, no C in
  the library).  It has the C library's set semantics, reads and writes
  wire format v2 in both byte orders, and keeps a sorted chunk index, so
  contains, rank, select and successor are a binary search.  See
  zig/README.md and zig/DESIGN.md.
- `zig/interop/`: wire tests in both directions and a differential soak
  of the Zig port against this library.  It found the `sm_split` and
  reduced-capacity rank bugs above.
- libFuzzer targets `tests/fuzz/fuzz_deserialize` and `fuzz_ops`
  (`-Dfuzz=enabled`, needs clang), with seed corpora replayed by the
  normal suite.
- `tests/cmc/`: a libcmc model check of the per-chunk code (rank, select,
  scan, contains, the descriptor helpers, word select, expand and encode,
  set and unset, and reader agreement on every one-chunk map
  `sm_validate` accepts), about 7.4 million states.
- `scripts/wire_corpus.sh`: C, Zig, Rust and the RLE-free variant each
  read every other's streams.
- CI: a per-push job where the implementations check each other, and a
  nightly workflow running the soak and the fuzzers for longer.
- `bench/compare/`: one harness timing C sparsemap, the Zig port, zroar
  and CRoaring on identical inputs, and `bench/zroar/REVIEW.md`, a review
  of zroar 0.2608.1.

### Tests

- `test_enospc_fuzz` runs every mutating call under tight and caller
  buffers and, per step, once for each allocation it makes with that
  allocation failing; `test_enospc_unchanged` holds the minimized cases.
- `test_reader_agree` generates streams from random descriptors and
  checks every reader against an independent decoder.
- `test_alloc_fail` fails each allocation of the operations that build a
  new map (the set operations, `sm_offset`, `sm_extract_range`, the
  constructors, `sm_freeze` and `sm_thaw`, `sm_locator_build`) and
  checks that the inputs are unchanged and nothing leaks.
- `test_run_decompose`, `test_rank_none`, `test_split_enospc`,
  `test_rle_capacity` and `test_batch_diag` cover the fixes above.

## 5.9.0

A correctness and performance release.  It fixes every defect found by a
review of sparsemap against the Rust succinct-structure crates sucds and
vers-vecs, an independent differential fuzz campaign (about 2.5 billion
checks against a sorted-interval oracle), and the CBMC cursor proofs.
It also adds the APIs that review recommended.

No API removal and no wire-format version change (still version 2).
`sizeof(struct sparsemap)` and `sizeof(sm_cursor_t)` are unchanged.
`sm_locator_t` changed layout (it is documented as opaque, but callers
that include sm.h must recompile).  Serialized output is byte-identical
to 5.8.5 for every map 5.8.5 encoded correctly; see "Wire format" below.

### Fixed: data loss and wrong answers (all present in 5.8.5)

- **Removing a chunk's last member next to an RLE run corrupted the
  run.**  Emptying a sparse chunk that sat between an RLE run and the
  next chunk coalesced using the removed chunk's stale state: the last
  2048 bits of the following run were cleared and the removed bits came
  back.  Cardinality stayed right and `sm_validate` passed.  Reached
  through `sm_remove`, `sm_remove_range`, `sm_flip_range` and
  `sm_pop_*`.
- **RLE runs of 2^31 bits or more were truncated** to their low 31
  bits: `sm_add_range(m, 0, 2^31)` returned success and left an empty
  map, and extending a run past 2^31 with `sm_add` lost the whole run.
  Long runs now span several RLE chunks.
- **The top of the 64-bit universe.**  A chunk or run ending at 2^64
  computed its end as 0.  `sm_and`, `sm_andnot` and `sm_or` lost members
  or built invalid maps there.  `sm_xor`, `sm_add_many`,
  `sm_create_from_array` and `sm_add_range` emitted an unaligned chunk
  that iteration skipped.  `sm_split`, `sm_remove` and the locator never
  matched the top chunk.  `sm_validate` (and so `sm_open` /
  `sm_deserialize`) skipped its overlap check after such a chunk.
- **`sm_select(map, n, false)` was wrong on any map with a gap between
  chunks**, and returned SM_IDX_MAX for unset bits past the last chunk
  (`{8192}`: select0(8192) was SM_IDX_MAX, not 8193).  select0 is now
  defined over [0, 2^64 - 1) and documented in sm.h.
  `sm_select(map, n, true)` with n >= 2^63 could return a member; it
  returns SM_IDX_MAX.
- **Duplicate chunk starts after `sm_offset`.**  `sm_offset` leaves a
  chunk with reduced capacity.  A later add into the uncovered tail of
  its 2048-bit window, or `sm_union` / `sm_difference` with an RLE run
  over it, wrote a second chunk with the same start (`sm_validate`
  false).  A sparse chunk now owns its whole window.
- **`sm_split` left an empty chunk in `other`**, so `sm_minimum(other)`
  returned 0.  `sm_validate` now rejects a chunk with no member;
  `sm_open`, `sm_open_copy` and `sm_deserialize` drop such chunks from
  older streams before validating, so every set 5.8.5 wrote still reads.
- **`sm_span` with a length longer than the rest of the universe**
  never returned.

### Fixed: contracts

- **The locator's stale contract.**  sm.h promised a stale
  `sm_locator_t` still returned correct answers.  It did not after a
  bit flipped inside an existing chunk (85 of 100 rank answers wrong).
  The contract now says any mutation invalidates the locator and a
  stale one can answer wrong; its cheap check also compares the buffer
  pointer, used size and cardinality cache.
- **SM_IDX_MAX (2^64 - 1) is not a member.**  It is the API's "not
  found" value, so storing it made `sm_add`, `sm_next_member`,
  `sm_select` and friends ambiguous.  The member universe is now
  [0, 2^64 - 1):
  - adding it fails with EINVAL and changes nothing, and
    `sm_add_grow` no longer grows the buffer on it;
  - the bulk builders reject an input that holds it;
  - `sm_validate` (and so every reader) rejects a buffer that sets it;
  - `sm_offset` onto it fails with ERANGE.
- An emptied small-set map serialized with the small-set header flag
  set; it now writes the same bytes as any other empty map (readers
  accept both).

### Performance

Measured on a dedicated bare-metal x86-64 host (Xeon 8488C, Fedora 45, gcc 16, pinned
to one core, three alternating rounds), against 5.8.5 with the same
harness and data (a 10^8 universe, 9 shapes):

| operation | 5.9 vs 5.8.5 |
|---|---|
| `sm_contains`, random | 2.6-7.5x faster |
| `sm_contains`, ascending cursor | 1.9-8.6x |
| `sm_rank` | 1.5-5.0x |
| `sm_select` | 7-85x |
| successor (`sm_next_member` from x) | 2.8-7.5x |
| full iteration | 1.0-2.5x |
| locator contains | 3.5-33x |
| locator rank | 16-235x |
| locator select | 17-708x |

On uniform density 1e-2 (48,829 chunks) the locator now answers
contains in 107 ns and rank / select in about 220 ns (5.8.5: 3.5 us,
40 us, 42 us).

- Chunk descriptor size, capacity and payload position are one popcount
  each.  In-word select skips words by popcount and uses `pdep` when
  built with BMI2.
- `sm_rank`, `sm_select`, `sm_span`, `sm_scan` and `sm_statistics` read
  small-set maps directly instead of building a chunk-mode copy on every
  call (about 29 us down to 20-50 ns; `sm_scan` about 180 ns).
- `sm_remove_range`, `sm_flip_range`, `sm_overlap`, `sm_is_subset` and
  `sm_nonempty_difference` work run by run instead of bit by bit (for
  example, `sm_is_subset` of two 200k-member maps went from 6.3 s to
  9.5 ms).  On a result that does not fit, `sm_remove_range` and
  `sm_flip_range` fail with ENOSPC and leave the map unchanged.
- `sm_prev_member` uses its cursor: a descending scan is O(1) per member
  within a chunk.
- x86 builds without POPCNT use an inline popcount instead of a libgcc
  call; pass `-mpopcnt` for the instruction.
- `sm_minimum` uses count-trailing-zeros on a mixed word.

### Added

- **`sm_locator_t` is a two-level chunk directory** (about 10 bytes per
  chunk): contains, rank and select of both values run in O(log chunks).
  New `sm_locator_next_member` and `sm_locator_prev_member` step in
  either direction in O(log chunks).
- **`sm_rank_many` and `sm_select_many`**: batch rank (set bits strictly
  below each position) and select over sorted queries, in one
  O(chunks + n) sweep.
- **`sm_next_member_op` and `sm_scan_op`** with `sm_op_t` (AND, OR,
  ANDNOT, XOR): iterate `a OP b` without building the result map.
- **`sm_freeze`, `sm_frozen_*` and `sm_thaw`**: a read-only Elias-Fano
  copy for very sparse, read-mostly maps (about 2 bytes per member at
  density 1e-4, against 22 for `sm_t`), with contains, rank, select,
  next and prev, and its own versioned little-endian serialization.
- **Cross-endian reads**: `sm_deserialize` reads a stream written on a
  host of the other byte order (it byte-swaps each 64-bit word, then
  validates as before).  The writer is unchanged.

### Wire format

Still version 2, and byte-identical to 5.8.5 for every map 5.8.5
encoded correctly.  In a differential of 5,000 maps built through the
public API, every map whose bytes differed was one 5.8.5 had built
wrongly: checked against a sorted oracle, 5.8.5 got 3,621 of them
wrong, 5.9.0 none.  Three deliberate changes:

- an emptied small-set map writes header byte 6 as 0;
- a run grown one bit at a time past 0x7FFFF800 bits is split into
  chunk-aligned pieces;
- a reader drops an empty chunk from an older stream.

### Documentation

- The README and sparsemap(7) no longer list PostgreSQL TID sets, bitmap
  heap scans and posting lists as a good fit, and the README, sm.c and
  docs/PERFORMANCE.md no longer compare against PostgreSQL's
  `Bitmapset`: measured on those workloads, sparsemap is neither smaller
  nor faster than `Bitmapset`.  docs/PERFORMANCE.md is marked as a
  3.0.0-era baseline.
- docs/ARCHITECTURE.md no longer claims the chunk stream can be
  binary-searched.

### Build

- Removed `scripts/check_chunk_vector_size_table.sh` and its generator;
  the table they checked no longer exists.

## 5.8.5

A correctness fix to the 5.8.4 read cursor, reported by pg_fts (found
with a CBMC proof, then reproduced natively).  No API, ABI, or
wire-format change: `sm_cursor_t` and `struct sparsemap` keep their
layout and serialized output is byte-identical to 5.8.4.

### Fixed

- **A read cursor could start its walk mid-chunk and answer wrong.**
  5.8.4 made a lookup in the gap before the cursor's cached chunk resume
  from the cursor's `prev_offset` hint.  It checked only that the word
  there was at most the index and that a descriptor read 8 bytes later
  sized a chunk ending exactly at the cached offset.  Neither check shows
  the hint is a chunk start, and a hint on a payload word can pass both.
  Example: three adjacent one-member chunks, the cursor on the third, and
  `prev_offset` 16 (chunk 0's vector word).  `sm_contains` then returned
  false for a member, with no sanitizer report.  Correct use of the API
  never produces such a hint.  A cursor kept across a mutation, copied
  from another map, or overwritten can.  The walk now starts only at
  chunk 0, or at the cached offset after its start word matches, as in
  5.8.3.  The 5.8.4 speedup is kept: a lookup that ends in the gap before
  a chunk caches that chunk's left neighbour, which the walk itself just
  verified, so the next lookup in the gap resumes there.  100,000
  ascending gap lookups over 20,000 chunks take 2.9 ms (5.8.3: 2,800 ms).
- **`sm_next_member` did not check its cursor at all.**  It resumed from
  `cur->offset` without checking the start word there, so a cursor whose
  offset had moved walked from the middle of a chunk.  It now checks, like
  `sm_contains`.  This is older than 5.8.4.

### Changed

- `sm.h`'s cursor contract says what the self-check does and does not
  catch.  It detects a chunk that moved, but a payload word can hold the
  same value, so a stale cursor can give a wrong answer, not only a slow
  one.  Reset a cursor after mutating the map; `sm_add_grow_cursor` keeps
  its own cursor valid.

### Tests

- `tests/test_cursor_gap.c` adds two checks: pg_fts's reproducer over
  every `prev_offset`, and `sm_contains` / `sm_next_member` through
  cursors at every offset of small maps with any `prev_offset`.  Both
  fail on 5.8.4.  pg_fts's CBMC harness verifies the fix (C1, C2, C3 and
  the C3x counterexample, on its four layouts), and so does a
  stale-offset property, which fails if the start-word check is removed.

## 5.8.4

A cursor performance fix contributed by pg_fts, and an out-of-bounds
read found while verifying it.  No API, ABI, or wire-format change:
`sizeof(struct sparsemap)` is unchanged, the wire format is still
version 2, and serialized output is byte-identical to 5.8.3.  A drop-in
source swap for any 5.8.x vendored copy.

### Fixed

- **A read cursor walked the chunk list from the start for every lookup in
  the gap before the cached chunk.**  A lookup that falls between chunks
  caches the chunk after it (the walk stops at the first chunk that ends
  after the index), and the next ascending lookup in the same gap failed
  the `idx >= cursor start` test, so `sm_contains` fell back to a walk
  from chunk 0.  An ascending pass over a sparse map -- one member per
  chunk -- was O(lookups x chunks) instead of O(lookups + chunks).  It
  surfaced in pg_fts, which tests every scored document id against a
  segment's deletions: with deletions scattered over a large table a
  ranked query became 60-300x slower.  The cursor now resumes from the
  cached chunk's left neighbour (the cursor already records it in
  `prev_offset`), after checking that the neighbour ends exactly where the
  cached chunk begins.  100,000 ascending gap lookups over 20,000 chunks:
  2,960 ms -> 3.8 ms (pg_fts's vendored copy, x86_64).  Answers are
  unchanged for any index and any cursor; no API, ABI or wire-format
  change.
- **`sm_add_range` read 8 bytes past its scratch buffer** (5.8.0-5.8.3).
  The internal helper that closes a gap in a map's byte stream sized its
  move from a length that counts the 8-byte chunk-count header, so every
  removal read 8 bytes past the used end, and past the allocation when
  the buffer was exactly full.  `sm_add_range` builds its result in a
  scratch map grown to an exact fit, then merges adjacent chunks in it,
  which removes bytes: AddressSanitizer reported a heap-buffer-overflow
  READ there.  The bytes read always landed past the new used end, so
  results were never wrong.  The move is now clamped to the buffer.

### Tests

- `tests/test_cursor_gap.c`: cursor answers equal cursor-free ones
  (ascending with repeats, and arbitrary order) on sparse, clustered and
  run-length maps, and a ceiling on 100,000 ascending gap lookups.  On
  Debian 13 x86_64 with gcc, the meson suite passes 28/28 in a
  release build and 28/28 under ASan+UBSan; the new test's gap pass takes
  2.5 ms, and against 5.8.3's `sm.c` it fails at 2,087 ms.
- `tests/test_remove_tail.c`: a minimised 19-range `sm_add_range`
  sequence, and the same at map capacities 64..4096, against a bit-array
  oracle.  Under AddressSanitizer it fails on 5.8.3.

## 5.8.3

Four correctness and memory-safety fixes contributed by pg_fts / pg_tre
(found by pg_tre's set-operation differential), one validator speedup,
and an alignment fix found with clang on riscv64.  No API, ABI, or
wire-format change: `sizeof(struct sparsemap)` is unchanged, the wire
format is still version 2, and serialized output is byte-identical to
5.8.2.  A drop-in source swap for any 5.8.x vendored copy.

### Fixed

- **`sm_union` / `sm_difference` double-counted bits.**  Where an RLE
  chunk overlapped a sparse chunk, the sparse chunk was expanded,
  combined with the run and emitted once -- but its cursor advanced only
  to the end of the overlap, so when the run ended inside the sparse
  chunk its tail was emitted a second time at the same start.  The
  result had two chunks with one start: `sm_validate` returned false and
  `sm_cardinality` counted the tail twice (e.g. `sm_union(sm_intersection
  (a, b), c)` with an RLE `[0, 164)` intersection reported 168 members
  for a 166-member set).
- **`sm_union` / `sm_intersection` emitted unaligned RLE chunks.**  The
  same defect 5.8.2 fixed in `sm_difference`, at the RLE emit sites in
  these two operations: a run clipped to a non-chunk-aligned start was
  appended at that start.  Runs now go out as chunk-aligned chunks.
- **`sm_validate` read 8 bytes past the buffer** when a chunk count
  over-claimed: it loaded a chunk's start before checking that the chunk
  header fit.  The load now follows the bounds check.
- **`sm_open` / `sm_init` with a buffer shorter than the 8-byte header**
  read (and `sm_init` wrote) the chunk-count header past the caller's
  buffer, and `sm_open(m, NULL, 0)` dereferenced NULL.  Such a buffer is
  now the empty map; nothing is read or written.
- **Small-set mode on a misaligned caller buffer was undefined
  behaviour.**  `sm_wrap` / `sm_init` / `sm_open` accept a caller buffer
  of any alignment, but the small-set word array was accessed through a
  plain `uint64_t *`.  clang's `-fsanitize=alignment` reports it at the
  first `sm_add`, and a strict-alignment cpu without misaligned-access
  emulation would trap.  The words are now accessed through the same
  alignment-safe type the chunk descriptors already use (identical code
  on x86_64 and aarch64).

### Changed

- `sm_validate`'s descriptor-capacity check is O(1) per chunk (a mask
  and a count-leading-zeros) instead of a 32-slot scan, with a
  `_Static_assert` pinning the flag encoding it relies on.
  Accept/reject behaviour is identical (checked over 160 million
  descriptor x capacity combinations).
- `sm.c` is warning-clean under clang `-Wcast-align` and gcc
  `-Wcast-align=strict` in all three SIMD tiers (scalar, SSE2, AVX2);
  the SSE2/AVX2 `loadu`/`storeu` casts are annotated, with no codegen
  change.

### Tests

- `tests/test_setop_rle_sparse.c`, `tests/test_open_short.c`,
  `tests/test_misaligned_buffer.c` (buffer offsets 0..7 under
  `-fsanitize=alignment`), and a count-overclaim case in
  `tests/test_validate.c`.

## 5.8.2

One bug fix, found by fuzzing on FreeBSD/arm64.  No API, ABI, or
wire-format change (`sizeof(struct sparsemap)` unchanged, wire still
version 2); a drop-in source swap for any 5.8.x vendored copy.

### Fixed

- **`sm_difference` could emit a structurally invalid map.**  When the
  difference clipped a run-length-encoded chunk to a sub-range whose
  start is not chunk-aligned (e.g. `{[10000,20000)} \ {[10000,13794)}`),
  `__sm_emit_chunk_bits` appended an output chunk anchored at the raw
  clipped start (13794) rather than the chunk-aligned floor.  The result
  had **correct membership** but failed `sm_validate`, so a consumer that
  validates a difference result would reject a logically-correct answer;
  a long clip also produced a single over-length RLE chunk spanning many
  chunk windows.  The clipped run is now emitted through the same
  chunk-aligned run emitter the other set operations use, so every
  output chunk starts on a 2048-bit boundary and splits across windows
  correctly.  Only `sm_difference`'s clipped-RLE path was affected
  (`sm_union`/`sm_intersection`/`sm_xor` already used the aligned
  emitter); the sparse (non-clipped) path is byte-for-byte unchanged.
  Membership is identical before and after -- only the chunk framing is
  corrected.

### Other

- Removed a dead static helper (`__sm_small_bytes_for`) that clang 21
  flagged as unused; `sm.c`/`sm.h` are warning-clean under the strict
  flag set on clang 21 as well as gcc.

## 5.8.1

Two bug fixes from a downstream consumer's (pg_weave) property testing.
No API, ABI, or wire-format change: `sizeof(struct sparsemap)` is
unchanged (32), the wire format is still version 2 and byte-identical,
and this is a drop-in source swap for any 5.8.0 vendored copy.

### Fixed

- **`sm_add_many` / `sm_create_from_array` use-after-free (memory
  safety).**  `sm_add_many` on an owned (`sm_create`'d) map that had to
  grow routed through `__sm_replace_buffer` -> `sm_set_data_size`, which
  reallocs the whole contiguous block (the `sm_t` included), freeing the
  caller's pointer -- yet `sm_add_many` returned `false`, whose
  documented meaning is "unchanged, retry with `sm_add_many_grow`", so a
  caller holding the now-freed pointer had a use-after-free.
  `sm_create_from_array` made it unconditional for inputs larger than its
  1 KiB seed: it then `sm_free`'d the stale pointer (a double free) and
  returned `NULL`, leaking the correct result.  `sm_add_many` now keeps
  its no-relocate contract -- on an owned map whose result would not fit
  the existing capacity it frees the scratch result and returns `false`
  leaving the caller's map valid and unchanged -- and
  `sm_create_from_array` uses the growing `sm_add_many_grow`.  Only the
  owned-must-grow path (previously the faulty one) changes behaviour.
- **`sm_validate` accepted a sparse descriptor the readers disagreed
  on.**  A sparse chunk's descriptor is 32 two-bit flags; a
  `SM_PAYLOAD_NONE` flag reduces the chunk's capacity.  `sm_validate`
  did not check that every data-bearing flag (`ONES`/`MIXED`) fits within
  that reduced capacity, so a crafted or corrupt buffer could place a
  data slot above the capacity: `sm_cardinality`/`sm_rank` (slot-indexed)
  counted it while `sm_contains`/`sm_next_member` (capacity-bounded)
  did not -- the two reader families answered inconsistently, and a
  single-byte flip could make a 2000-member map validate as claiming
  hundreds of millions.  `sm_validate` now rejects a sparse chunk whose
  highest `ONES`/`MIXED` slot extends past its capacity.  The encoder
  never writes such a chunk (verified against the full test suite and a
  randomized set-operation stress: tens of thousands of real outputs,
  zero false rejections), so no sparsemap-written buffer is affected.
  (Note: `NONE` legitimately appears interleaved among data slots in
  encoder output; the invariant is a capacity bound, not a flag-ordering
  rule.)

### Tests

- `tests/test_add_many_owned.c` -- the owned-grow path returns `false`
  with the caller's map intact, `sm_create_from_array` is
  AddressSanitizer-clean on inputs that exceed the seed capacity.
- `tests/test_validate_descriptor.c` -- every interior data-slot-past-
  capacity corruption is rejected, and for every buffer `sm_validate`
  accepts, `sm_cardinality` equals an `sm_next_member` walk.

## 5.8.0

A performance release from an all-APIs benchmark against CRoaring and
PostgreSQL `Bitmapset`/`TIDBitmap`.  Three hot paths that were the main
weaknesses are now orders of magnitude faster, reusing the existing run
emitter and a lazy cache.  **The wire format is unchanged (still
version 2, byte-identical to 5.7.x).**  There is one ABI change:
`sizeof(struct sparsemap)` grows from 24 to 32 bytes (a new runtime-only
field, never serialized) -- a consumer that embeds `sm_t` **by value**
must recompile against the new `sm.h`; on-disk data is unaffected.

### Performance

- **`sm_add_range` is O(runs), not O(bits).**  It routed each bit
  through `sm_add`; it now emits the run through the same run merger the
  set operations use.  `sm_add_range(m, 0, 10_000_000)` drops from ~140
  ms to ~1 us, and the result stays the same compact map (a solid run
  is still 24 bytes).
- **`sm_cardinality` is O(1).**  It walked every chunk popcounting on
  each call (linear, up to ~4 ms on a million-element map).  The count
  is now cached lazily in a runtime-only field, invalidated on any
  mutation and recomputed on first read -- so `sm_cardinality` and the
  operations built on it (`*_cardinality`, `sm_jaccard_index`, the
  `sm_equals` fast path) are constant-time.  This is the 24->32 byte
  field above; it is never written to the wire.
- **Bulk `sm_add_many` / `sm_add_many_grow` merge, not insert.**  They
  sort the input into runs and interval-union-merge them in one pass via
  the run emitter.  The pathological case -- inserting a batch of sparse
  bits into an already-large map -- drops from tens of seconds to
  milliseconds (a 50k-into-50k-chunk build measured ~36 s -> ~13 ms);
  ascending appends, already amortized, are modestly faster too.

### Fixed

- **`__sm_coalesce_map` heap over-read.**  The coalesce walk was bounded
  by the stored chunk count, but a coalesce shrinks `m_data_used` while
  the count can transiently over-report, so the walk pointer could read
  one chunk past the buffer (results were correct; the read was
  undefined behaviour, caught by AddressSanitizer via the new
  `sm_add_range` path).  The walk is now bounded by `m_data_used`.  This
  is shared code every set operation routes through.

### Docs

- The `SPARSEMAP_PREFIX` documentation now explains that value macros
  (`SM_IDX_MAX`, `SM_CURSOR_INIT`, ...) cannot be renamed by the
  preprocessor for a caller-chosen prefix -- the C preprocessor cannot
  form a macro name by token-pasting in a `#define` name position -- and
  gives the one-line consumer-side alias as the escape hatch.

### Variants

- All three variants ship these changes: the RLE build (`main`), the
  Rust crate + Python binding (`ports/rust`), and the RLE-free `no-rle`
  branch.  (The `no-rle` `__sm_coalesce_map` is a no-op stub -- adjacent
  all-ones sparse chunks need no merging -- so it never had the
  over-read; the fix is a no-op there.)

## 5.7.0

Adds a small-set representation that matches or beats PostgreSQL's
`Bitmapset` for near-zero index sets, plus two correctness fixes found
while qualifying it and a warning-clean pass under a strict compiler
flag set.  No wire-format change (still version 2, mutually readable
with 5.6.x); a drop-in source swap for any 5.6.x vendored copy.

### Added

- **Small-set mode.**  A map whose largest index is below a small cap
  (1024 bits) is stored as a bare `uint64` word array from bit 0 --
  exactly PostgreSQL's `Bitmapset` layout -- behind the same 8-byte
  header the chunk form uses (the header's top bit selects the mode, so
  it costs no extra bytes).  For near-zero sets this ties `Bitmapset`
  (`{0}` and `{0..63}` are 16 bytes, `{5,70}` is 24) instead of paying
  sparsemap's per-chunk addressing overhead, while the chunk form still
  wins once indices spread.  The promote decision is RLE-aware: a dense
  low run compresses to a single ~24-byte RLE chunk rather than the
  flat form, so runs, sparse scatter and wide spreads each land in the
  smallest of the three encodings.  The map promotes to chunk mode when
  an index exceeds the cap and demotes back on shrink; every public API
  works transparently in either mode.  The RLE-free `no-rle` variant
  carries the same small-set mode over sparse chunks only.

### Fixed

- **`sm_equals` / `sm_hash` / `sm_compare` on equal-but-differently-built
  maps.**  The run iterator decomposed runs per chunk and did not
  coalesce a run ending at a chunk boundary with the run beginning at
  the next chunk.  A contiguous range stored across a seam (as
  `sm_union` of split halves produces) decomposed differently from the
  same set built by one `sm_add_range`, so two logically-equal maps
  compared unequal and hashed differently.  The iterator now yields a
  canonical, maximal run decomposition.
- **`sm_split` could emit an invalid map.**  Splitting a source whose
  moved half contains a gap between two runs produced a map with the
  correct cardinality but a mis-structured chunk stream that failed
  `sm_validate`.  Both halves are now always valid for any split point.
- **`sm_offset` signed-integer overflow.**  A large `|offset|` near
  `SSIZE_MAX` overflowed a signed intermediate even when the final
  position was in range; the shift arithmetic is now well-defined and
  correct (the positive case is computed in `uint64_t`).
- A crafted length-1 RLE chunk whose sole bit is removed no longer
  reports a full-capacity run.

### Changed

- `sm.c` and `sm.h` compile with **zero warnings** under a strict flag
  set (`-Wall -Wextra -Wpedantic -std=c17` plus `-Wconversion`,
  `-Wsign-conversion`, `-Wc90-c99-compat`, `-Wshadow`, `-Wcast-align`,
  `-Wformat=2`, `-Wdouble-promotion` and the rest).  Declarations are
  hoisted to block scope (KNF style), `ULL`/`LL` literals use
  `UINT64_C`/`INT64_C`, and sign conversions are explicit.  No behavior
  change.

## 5.6.0

A security-hardening release, from a production-readiness review that
fuzzed every decode and mutation path with untrusted input.  No
wire-format change (still version 2); a drop-in source swap for any
5.5.x vendored copy.  The governing rule is now explicit: **any byte
stream the library did not produce itself is untrusted**, whichever
entry point it arrives through.

### Security

- **One definition of a valid map, enforced at every decode entry.**
  `sm_validate` now also rejects an RLE chunk whose length exceeds its
  capacity, a chunk start not aligned to the chunk width,
  `start + capacity` overflowing `uint64_t`, chunks whose spans
  overlap, and a stored chunk count that disagrees with the walk.
  `sm_open` and `sm_open_copy` run it and reject malformed input, as
  `sm_deserialize` already did -- previously they trusted the bytes and
  a crafted chunk could crash a later `sm_add`.
- **Memory safety on valid-but-adversarial maps.**  Fixed a source-side
  over-read in `sm_split`, a non-terminating per-bit loop, a
  destination over-write, and an out-of-range shift -- all reachable
  from maps that pass validation.
- **Termination and amplification.**  A 24-byte input can legitimately
  declare a two-billion-bit run.  `sm_xor`, `sm_extract_range`,
  `sm_hash`, the `*_cardinality` family, `sm_jaccard_index`,
  `sm_equals`, `sm_compare` and `sm_subset_compare` were O(set bits)
  and would hang for seconds on such input; they now work run-by-run
  and complete in microseconds.  `sm_to_array` is inherently
  O(cardinality) and is documented as such.
- **One NULL-map contract.**  A NULL map is an empty, read-only map;
  mutators return their documented failure value and set
  `errno = EINVAL`.  Nineteen public functions previously segfaulted on
  NULL.  Documented in `sm.h` and covered for all public functions.

### Rust and Python

- `SparseMap::from_bytes` uses checked arithmetic and rejects the same
  structurally-invalid chunks the C `sm_validate` does.  Release builds
  previously wrapped silently, producing maps that iterated out of
  order and gave wrong set-operation results; the Python wheel
  inherited this.  `from_bytes` now never panics and never returns a
  corrupt map on any input, and the Python binding raises `ValueError`
  on malformed bytes.  A `cargo-fuzz` target is committed.

### Tests and tooling

- A mutating libFuzzer harness (`tests/fuzz_mutate.c`) exercises the
  write paths the read-only harness never reached.
- The CI hegel download is verified against the `flake.nix` hashes and
  third-party actions are pinned to commit SHAs.
- `SECURITY.md` tracks the current release generically; `.gitignore`
  covers profiling data, dotenv secrets, keys, coverage/review build
  directories and fuzzer output; personal direnv hooks moved to an
  untracked `.envrc.local`; `CONTRIBUTING.md` warns that a build
  directory embeds the test environment.

### Docs and provenance

- The wire-format documentation now matches the code: the format is
  host-endian and a cross-endian file is rejected, not byte-swapped.
- The README credits Christoph Rupp's
  [cruppstahl/sparsemap](https://github.com/cruppstahl/sparsemap) as
  the origin, continued with his blessing; his copyright joins the
  source headers.

### Variants

- A separate `no-rle` branch provides an RLE-free build (sparse chunks
  only) with a small-set representation that matches or beats
  PostgreSQL's `Bitmapset` for near-zero index sets and transitions to
  the chunk representation as indices spread.  The RLE build on `main`
  is unchanged and remains the default.

## 5.5.1

Internal hardening.  No API or wire-format change; a drop-in source
swap for any 5.5.0 vendored copy.

### Changed

- `__sm_append_data`, the helper every chunk write goes through, now
  returns `bool` and is marked `warn_unused_result` (`_Check_return_` on
  MSVC).  It previously returned void and recorded its capacity
  precondition only through `__sm_assert`, which expands to `((void)0)`
  unless `SPARSEMAP_DIAGNOSTIC` is defined -- so in a release build a
  caller that forgot to reserve space got a silent heap overflow.  That
  is what happened in `sm_split` before 5.5.0, and the corruption
  surfaced much later as an unrelated glibc "realloc(): invalid next
  size".  All eight call sites now propagate a failure (`false` for the
  chunk appenders, `SM_IDX_MAX` for `__sm_map_set` and `sm_split`), and
  a future caller that forgets will not compile clean.

  The recovery *policy* deliberately stays with the caller: the
  library-owned result maps in `sm_union` and friends grow their buffer,
  while operations on a caller-supplied buffer must fail with
  `errno = ENOSPC`, and a callee cannot choose between the two.
  `sm_split` additionally keeps its up-front total, because its move
  loop cannot be unwound -- with only the per-append guard a refusal
  still leaves a partially filled destination.

  Performance-neutral: `sm_union`'s object code is byte-identical and
  total text grows 88 bytes.

### Testing

`test_split_undersized_destination` pins the contract: refusal,
`ENOSPC`, source unchanged, destination empty, and that a large-enough
destination still succeeds.  Verified to fail when the guard is removed.

Coverage is unchanged at 78.8% branches / 91.0% lines / 99.3%
functions.  (An earlier 80.2% reading was an artifact of reusing a
coverage build directory, which accumulates `.gcda` counters across runs
and inflates the denominators; `measure_coverage.sh` should be pointed
at a fresh directory.)

## 5.5.0

A correctness release.  Seven bugs, three of them data-loss or
corruption on ordinary inputs, plus one new API.  Anyone vendoring an
earlier 5.x should take this one; the wire format is unchanged (still
version 2) so upgrading is a drop-in source swap.

### Fixed

- **Big-endian hosts computed wrong answers for every counting and
  navigation operation.**  The sparse chunk descriptor packs
  thirty-two 2-bit flags into one 64-bit word, so flag byte *n* is bits
  [8n, 8n+7] of the *value*.  Ten sites read those bytes by aliasing the
  word with a `uint8_t *` and incrementing, which walks the flags in
  reverse on big-endian.  `sm_contains` was unaffected because it shifts
  the word directly, so maps stored and matched correctly and the bug
  hid behind a working membership test -- but `sm_cardinality`,
  `sm_minimum`, `sm_maximum`, `sm_rank`, `sm_select` and `sm_scan` were
  all wrong.  Measured on sparcv9 before the fix: 6 of 8 test suites
  failed, and a map with bits 42 and 1024 set reported cardinality 1,
  minimum 768 and maximum 1792.  Affects every release from v1.0.0.
- **`sm_difference` silently discarded every surviving bit when both
  chunks were RLE.**  `sm_union` and `sm_intersection` each have an
  explicit both-RLE branch; difference did not, so those overlaps fell
  into a fallback whose `else` arm assumed it was unreachable and zeroed
  the word buffers.  `sm_difference([0,16384), [0,16357))` returned an
  empty map instead of the 27-bit tail; a sweep of run lengths against
  chunk multiples failed 301 of 368 cases.
- **`sm_offset` produced structurally corrupt maps.**  Several source
  pieces can shift into the same aligned output chunk, and five
  independent append sites each chose their own start, so chunks with
  duplicate start offsets were emitted.  That breaks the ascending-start
  invariant every reader assumes: `sm_validate` rejected the result,
  `sm_contains` missed bits that `sm_next_member` still yielded, and
  `sm_deserialize` refused the map's own serialized bytes.  A related
  defect widened an RLE run to cover a later one, turning a 1000-bit gap
  into 1000 spurious set bits.  All emission now goes through one
  ordered emitter; a 6696-case sweep went from 3177 failures to 0.
- **`sm_select` returned an index that was not set.**  A saturated slot
  supplies exactly 64 candidates addressed n = 0..63, but the skip-ahead
  guard tested `n > 64` instead of `n >= 64`, so n = 64 returned a
  position one past the slot it had just declined to leave.  A map with
  bits [0,128) and [500,510) answered `sm_select(128, true) = 128`
  instead of 500.  Every multiple-of-64 rank on a dense range was
  affected.
- **`sm_split` overflowed a destination that was too small** instead of
  returning `SM_IDX_MAX` with `errno = ENOSPC` as documented.  It moved
  chunks with `__sm_append_data`, which does no bounds check.
- **`sm_locator_rank` and `sm_locator_select` crashed on a NULL
  locator.**  Both wrote their fallback as
  `sm_rank((sm_t *)(loc ? loc->map : NULL), ...)`, which looks like a
  guard but hands NULL to a function that does not accept one.
- **`sm_minimum`, `sm_maximum` and `sm_select` disagreed with
  `sm_contains`** about where a `SM_PAYLOAD_NONE` slot sits, on maps
  opened from a foreign buffer.  They now advance by one vector per NONE
  slot, matching the positional addressing `sm_contains` uses.
- Two latent defects that only became reachable once `sm_offset` emitted
  valid maps: `__sm_coalesce_map` held a `const` offset of 0 while its
  pointer walked forward, spinning forever on a successful coalesce; and
  `__sm_coalesce_chunk` located the adjacent chunk with the RLE stride
  even for an all-ONES *sparse* chunk, which also carries 32 payload
  words.

### Added

- `sm_xor_inplace(dst, src)` completes the in-place set-operation
  family.  Unlike its siblings it can grow `dst`, so it follows
  `sm_union_inplace`'s reallocating contract: assign the result, and
  NULL means failure with `dst` untouched.
- `scripts/check_prefix_coverage.sh` verifies every exported `sm_*`
  symbol has a `SPARSEMAP_PREFIX` `#define`.  Nothing checked this, so a
  new public function could silently become un-renameable and collide in
  a consumer that vendors two copies.
- `scripts/check_endian_safety.sh` rejects byte-pointer aliases of a
  chunk descriptor.  A little-endian host cannot test for that
  regression -- a byte walk and a shift are identical there -- so the
  guard has to be structural.
- `scripts/gen_api_index.sh` generates the `docs/API.md` function index
  from `sm.h` and `--check`s it in CI.
- The hegel property suite now runs in CI, and the version check covers
  the man pages.

### Changed

- `docs/ROADMAP.md` replaces the retired seven-phase cleanup plan, and
  records which questions are settled (scalar-only, not thread-safe,
  version lockstep) so they stop being reopened.
- The README's SIMD section is relabelled as a decision rather than
  future work, with measurements: `-O3 -march=native` already
  auto-vectorizes five loops and buys ~6-13% on set operations.
- The README and `ARCHITECTURE.md` no longer claim a lock-free variant
  is in design; that branch was last touched in 2024.
- `ARCHITECTURE.md`'s chunk layout said 4-byte counts and offsets, which
  became 8 bytes in v4.0.0; it now also documents the serialized header.

### Testing

Branch coverage 64.8% -> 78.9%, line coverage 80.7% -> 91.2%, function
coverage 99.3%.  Part of that gap was a measurement bug:
`measure_coverage.sh` ran with default timeouts, and a test killed by
timeout never flushes its `.gcda`, so the two largest suites had been
silently missing from the report.

New: randomized and shape-crossed differential tests for all set
operations against a dense oracle, an out-of-memory sweep with a
fault-injecting allocator over six source shapes, crafted maps built
through `sm_open_copy` that reach descriptor states no code path writes,
and regression tests for each fix above -- every one verified to fail
when its fix is reverted.

Verified on x86_64 Linux (gcc and clang, plus ASan/UBSan and valgrind),
sparcv9 big-endian, FreeBSD amd64, i686 ILP32, and aarch64 / riscv64 /
s390x under qemu.

## 5.4.0 and earlier

See the git history and the release notes attached to each tag.
