# The RLE-free ("no-rle") variant

This is the **RLE-free sibling** of sparsemap.  It is the same library
and the same public API as the mainline (RLE) build, with the
run-length-encoded chunk representation removed and a compact
**small-set** mode added for near-zero index sets.  Both variants are
maintained together; the mainline stays the RLE version.

## What changed vs. the RLE build

- **No RLE chunks are ever written.**  A run of set bits longer than one
  2048-bit chunk window is stored as a stretch of adjacent *all-ONES
  sparse* chunks (descriptor `~0`, no payload words), not as a single
  RLE descriptor.  The maximal-run iterator, the set-algebra emitter,
  `sm_offset`, and `sm_split` all produce sparse-only output.  The
  encoder additionally never leaves the highest vector slot NONE, so no
  emitted descriptor ever has its top two bits set to `01`.
- **There is no RLE concept in the reader.**  This build has a single
  chunk kind: every descriptor in a deserialized stream is read as a
  *sparse* chunk.  It no longer inspects the descriptor's top-two-bits
  pattern.  Decode safety comes entirely from the structural checks in
  `sm_validate()`:
    - each chunk's size is bounded — a descriptor word plus at most 32
      payload words (264 bytes), one masked popcount of the descriptor
      — so the pre-validate stride walk can never be driven to over-read;
    - the running bound `p + SM_SIZEOF_OVERHEAD + chunk_size > end`
      rejects any chunk that would read past the buffer *before* the
      payload is touched (verified against a descriptor engineered to
      demand the maximal 264-byte stride against a 24-byte buffer);
    - chunk starts must be chunk-aligned and strictly ascending, spans
      must not overlap, the stored chunk count must match the walk
      exactly, every chunk must hold a member, and bit 2^64 - 1
      (`SM_IDX_MAX`, never a member) must be clear.  The readers drop an
      empty chunk (which `sm_split` through 5.8.5 could leave) before
      validating.
  A stream that fails any of these is rejected; `sm_open()` /
  `sm_deserialize()` return `NULL` (or, per the S1 contract, an empty
  map) rather than crashing or mis-decoding.
- **A foreign `01`-top-bit descriptor is rejected.**  The sibling RLE
  variant marks a run-length chunk with the descriptor top-two-bits
  pattern `01`, and its other 62 bits are a length and a capacity, not
  slot flags.  Read as a sparse chunk, those bits decode to members the
  writer did not store, and for some run lengths that decoding passes
  every structural check: through 5.9.0 this build accepted 1313 of
  20000 random RLE-build streams that hold a run, each as a valid map
  with the wrong members (a run `[0, 497)` loaded as `[128, 256)`).
  `sm_validate()` now rejects any descriptor whose slot 31 is NONE, so
  `sm_open()` / `sm_open_copy()` / `sm_deserialize()` refuse such a
  stream.  This build's encoder never leaves slot 31 NONE (see
  `tests/test_chunk_transitions.c`, `test_sparse_only_contract`), so
  nothing it wrote is affected.  A same-endian, sparse-only stream that
  carries no RLE chunk still round-trips between the two variants.

- **A long run costs one chunk per 2048 bits.**  An all-ONES chunk is
  16 bytes (start plus descriptor), so a run of 2^31 bits is 2^20
  chunks, 16 MiB, where the RLE build needs one.  The run-based paths
  (`sm_add_range`, `sm_remove_range`, `sm_flip_range`, the set ops and
  relations, the op iterators) are O(chunks) and never O(bits), but
  plain `sm_rank` / `sm_select` / `sm_contains` without a cursor walk
  those chunks; build a locator for O(log chunks) queries over such a
  map.  `sm_add_range` into a buffer too small for the run fails with
  `ENOSPC` and leaves the map unchanged.

Everything else — the sparse chunk codec, the 3-word `sm_t`, the wire
header, the hardening contracts (S1–S5), the full `sm_*` surface — is
identical to the RLE build's `sm.h` (minus the RLE-specific macros; note
that `sm.c` and `sm.h` in this variant contain **no** reference to RLE
at all).

## Small-set mode

Chunk mode carries an 8-byte chunk-count header plus, per 2048-bit
chunk, an 8-byte chunk-start and an 8-byte descriptor.  For a set whose
indices all sit near zero, that per-chunk addressing is most of the
footprint.

Small-set mode removes it: when every set index is below a small
threshold **and** the small form is no larger than the equivalent single
chunk, the map is stored as a bare `uint64 bitmapword[]` from bit 0
(bit *i* lives in word *i*/64) behind an 8-byte header.

### Layout

The mode is **self-describing in the `m_data` byte stream**, not in the
`sm_t` struct (which stays three machine words).  The same 8-byte header
word that holds the chunk count in chunk mode has its top bit set in
small mode, with the bitmapword count in the low 32 bits:

```
chunk mode:  [ chunk_count : 8 bytes ][ chunk 0 ][ chunk 1 ] ...
small mode:  [ 0x8000...00 | nwords : 8 bytes ][ word[0] ][ word[1] ] ... [ word[nwords-1] ]
             m_data_used = 8 + nwords * 8
```

A chunk count never approaches 2^63, so the top bit is free.  The cap is
`SM_SMALL_MAX_WORDS = 64` words (4096 bits, two chunk windows); above
that the map is always in chunk mode.  Readers through 5.10.0 refuse a
small body of more than 16 words.  A small-mode add prefers the chunk form whenever it is
smaller *and* fits in the current buffer in place; if a tight buffer
would force a grow just to shrink the representation, the map stays in
the small form rather than reallocating.  So the small form is normally
the smaller of the two, but a set built by ascending inserts into a
tightly-sized buffer can sit in a small form up to one word (8 bytes)
larger than its chunk equivalent.

### Footprint (bytes)

Small-set form = 8-byte header + `ceil((maxbit+1)/64) * 8`.

| set        | small-set | chunk mode |
|------------|-----------|------------|
| `{0}`      | **16**    | 32         |
| `{0..63}`  | **16**    | 24         |
| `{5,70}`   | **24**    | 40         |
| `{0,200}`  | **40**    | 40         |
| `{0,2000}` | (chunk)   | **40**     |
| `{200}`    | (chunk)   | **32**     |

The small form is used while it is the smaller of the two; once the
index span crosses the small cap, or a lone high index makes a flat
array from bit 0 wasteful, the map is in chunk mode.

An earlier version of this page compared both forms against PostgreSQL's
`Bitmapset`.  Measured on PostgreSQL workloads (TID sets for bitmap heap
scans, posting lists), sparsemap was neither smaller nor faster than
`Bitmapset`, so that comparison has been removed.

### Transitions

- **Promote** small → chunk when an added index leaves the small span,
  or when the equivalent chunk would be strictly smaller than the small
  form (a lone high index).  The chunk form is the smaller one in that
  case, so the promotion always fits in place.
- **Demote** chunk → small when removals (or a set-algebra result) bring
  every index back under the cap and the small form is no larger.

Transitions are transparent and lossless.  Every operation validates and
serialize-round-trips before and after a transition, and the small-set
and chunk representations of the same logical set compare equal via
`sm_equals` and serialize to forms each other's `sm_deserialize`
accepts.

### Every API works in both modes

The point / scalar / iteration primitives (`sm_contains`, `sm_add`,
`sm_remove`, `sm_cardinality`, `sm_minimum`, `sm_maximum`,
`sm_is_empty`, `sm_next_member`, `sm_prev_member`, `sm_get_size`,
`sm_get_data`, `sm_contains_many`, `sm_rank`, `sm_select`, `sm_span`,
`sm_scan`, `sm_statistics`, `sm_rank_many`, `sm_select_many`) read the
word array directly.  The
maximal-run iterator decodes a small map up front, so all run-based set
algebra, hashing and comparison (`sm_union`, `sm_intersection`,
`sm_difference`, `sm_xor`, `sm_extract_range`, `sm_hash`, `sm_equals`,
`sm_compare`, `sm_subset_compare`, the `*_cardinality` family,
`sm_jaccard_index`) are covered at one chokepoint.  The remaining
raw-chunk walker `sm_offset` operates on a transparently materialized
chunk view, and `sm_split` promotes in place.  A locator built over a
small map answers from its words.

## Wire format

The wire format is unchanged: a 16-byte header (magic `0x30316d73`,
version `2`, endian flag, cardinality) followed by the internal `m_data`
body copied verbatim.  Because the body *is* `m_data`, a small-set map
serializes to its small-set form automatically, and `sm_deserialize`
reconstructs it (the body's own header marker is authoritative;
reserved header byte 6 is set to `1` as a documented mirror of the mode,
and is `0` for any empty map, whichever mode it was emptied in).
`sm_deserialize` reads a stream from either byte order: every body word
is 64 bits, so a foreign stream is byte-swapped word by word and then
validated.
