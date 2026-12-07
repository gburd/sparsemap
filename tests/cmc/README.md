# Model-checking sm.c's per-chunk code with libcmc

`chunk_core.c` is a [libcmc](https://codeberg.org/gregburd/libcmc) core
in direct mode: the world is one sparsemap chunk exactly as `sm.c`
stores it, the actions edit that chunk, and libcmc's breadth-first
search checks a set of properties in every reachable state.  It includes
`sm.c` directly, so the static per-chunk functions are called as they
ship.  Every property compares the library against a reference decoded
from the chunk words without any `sm.c` helper.

```sh
make check        # the bounds below, about 5 minutes with 16 workers
make check-degen  # MIXED 0 / ~0 payloads (needs WP-H2's sm_validate)
make teeth        # v5.9.0's sm.c must fail (the sm_rank NONE bug)
make mutants      # 16 planted bugs must each be caught (about 8 minutes)
make LIBCMC=/path/to/libcmc SM_DIR=/path/to/sparsemap check
```

`LIBCMC` (default `~/ws/libcmc`) is a libcmc checkout, v2.5.0 or later.
The Makefile builds the library out of tree into `$(B)/libcmc` and
fails if the library's version differs from `cmc.h`'s, so a stale
`build/libcmc.a` in the checkout cannot be linked by mistake.  `B`
(default `/scratch/sparsemap/wph5/build`) holds every build product.

## The models

### `chunk`: one sparse chunk

The state is the descriptor (32 two-bit flags) and up to 32 payload
words, canonical: one payload word per MIXED flag, the rest zero.  A
window of `slots` flags starting at slot `base` varies, and every other
flag holds the fill `rest` (0 ZEROS, 1 ONES, 2 MIXED, 3 NONE; NONE is
never put in slot 31, which would make the chunk RLE).  Actions:

- `ASSIGN(s, v)`: window slot `s` becomes ZEROS, NONE, ONES, or MIXED
  with a payload from the alphabet 0x0F1E2D3C4B5A6978, 0x1,
  0x8000000000000000, 0x5555555555555555, 0xAAAAAAAAAAAAAAAA
  (`vals=4` uses only the first, `vals=8` all five).
- `SET(b)`: sets bit `b` as `__sm_map_set` and `__sparsemap_add` do:
  `__sm_chunk_increase_capacity` on a reduced-capacity chunk, then the
  two-phase `__sm_chunk_set_bit` protocol, inserting or removing the
  payload word it asks for.
- `UNSET(b)`: clears bit `b` as `__sm_map_unset` does: a no-op past the
  capacity, else the two-phase `__sm_chunk_clr_bit` protocol.

`SET` and `UNSET` target the first, second, second-to-last, and last
bit of each window slot (`ops=2`), or none (`ops=0`).  With `top=1` the
map-level property places the chunk at 2^64 - 2048 instead of 0.  With
`degen=1` `ASSIGN` can also write MIXED with payload 0 or ~0, shapes no
writer produces, so the search reaches chunks `sm_validate` must reject.

### `rle`: one RLE descriptor

Capacity and length each take a value from 1, 63, 64, 65, 2047, 2048,
2049, 4096, 0x7FFFF800, and 0x7FFFFFFF (length also 0), so all 110
pairs are reached, including the invalid ones (length 0 or above the
capacity).  With `top=1` the map places the chunk as high as its
capacity allows.

## The properties

Invariants of `chunk`, checked in every reachable state:

| property | checks |
|---|---|
| Canonical | payload words match the MIXED flags; no payload is 0 or ~0; slot 31 is not NONE |
| Helpers | `__sm_chunk_get_capacity`, `__sm_chunk_get_size`, `__sm_chunk_get_position` (slots 0..33 and SIZE_MAX), `__sm_desc_mixed_mask`, `__sm_desc_none_mask`, `__sm_desc_flag_byte`, `__sm_chunk_popcount`, `__sm_chunk_window_end`; and, on chunks with no MIXED 0 or ~0, `__sm_chunk_is_empty`, `__sm_chunk_is_empty_any`, and `__sm_chunk_get_run_length` (they read the flags alone) |
| Contains | `__sm_chunk_is_set` at all 2048 positions, and false at 2048, 4096, and SIZE_MAX |
| Rank | `__sm_chunk_rank` over every [from, to] pair of boundary points (first, second, second-to-last, and last bit of each window slot and its neighbours, and of the chunk); value true on every chunk whose data slots fit the capacity, value false on every chunk with no NONE slot |
| Select | `__sm_chunk_select` for both values at every n that is the count of matching bits below a boundary point (and one more), and at 0, 1, and the total and its neighbours: the position, and the remainder handed to the next chunk |
| Scan | `__sm_chunk_scan` at every skip Select uses, with the chunk at 0 or at the top: the indices it delivers and the count it skipped |
| WordSelect | `__sm_word_select` for every n below the popcount of every payload word and of its complement |
| ExpandEncode | `__sm_expand_sparse_chunk` gives the reference words and capacity flags, and `__sm_encode_sparse_chunk` turns them into the canonical chunk for those words (the same chunk, with a MIXED 0 or ~0 written as ZEROS or ONES): descriptor, payload words, and has-bits flag |
| ValidImpliesAgree | when `sm_validate` accepts a map holding only this chunk, `sm_is_empty`, `sm_contains`, `sm_cardinality`, `sm_minimum`, `sm_maximum`, `sm_rank` (both values), `sm_rank_many`, `sm_select` (both values), `sm_scan` (at four skips), `sm_next_member`, `sm_prev_member`, and the locator (contains, rank, select of both values, next, prev) all agree with the reference.  A map `sm_validate` rejects carries no obligation, so the property is stated in terms of reader agreement, not of today's validation rules, and holds for any stricter `sm_validate`. |

The action property `SetUnset` checks every transition: `SET(b)` leaves
exactly the old members plus `b` and no NONE slot; `UNSET(b)` removes
exactly `b` inside the capacity, is a no-op past it, and changes no
other slot's flag.  Two witnesses keep `ValidImpliesAgree` from passing
vacuously, and both are stated without `sm_validate`'s rules:
`SomeValid` (a nonempty map `sm_validate` accepts, so the obligation
applies) and `SomeDisagree` (a nonempty map some reader disagrees on, so
`sm_validate` has something it must reject).  Each must be reached
wherever the bound allows; check.sh says where it does not, and why.

The `rle` model checks `RleHelpers` (the descriptor `__sm_chunk_set_rle`,
`__sm_chunk_rle_set_capacity`, and `__sm_chunk_rle_set_length` write;
the RLE accessors; size, position, popcount, run length, emptiness, and
window end), `RleQueries` (`__sm_chunk_is_set` on every pair; rank and
select of both values and `__sm_chunk_scan` at six skips on every valid
pair), and `ValidImpliesAgree`, with the same two witnesses.

## The bounds `make check` searches

The full descriptor space is 4^32 flag patterns times the payloads, far
beyond an explicit-state search.  The per-chunk functions act per slot:
each slot contributes by its own flag, its payload (MIXED), and the
count of MIXED and NONE flags below it.  The search therefore covers:

1. Every flag pattern over an 8-slot window (65,536 patterns; 49,152 for
   the window holding slot 31, which may not be NONE) at slots 0-7,
   8-15, 16-23, and 24-31, with each of the four fills outside the
   window, and the top window again with the chunk at the top of the
   universe.  17 runs.
2. Every flag and every payload of the alphabet over a 3-slot window at
   slots 0-2, 15-17, and 29-31, with each fill, plus every state SET and
   UNSET reach from those (531,441 to 555,830 states per run).  12 runs.
3. Every single-slot value at each of the 32 slots, each fill, both
   placements.  256 runs.
4. The 110 RLE capacity and length pairs, at 0 and at the top.  2 runs.

On werk at 374f633 (2f157f5 plus the scan fix below) with libcmc 2.5.0
and 16 workers, `make check` is 287 runs, 7,430,131 distinct states,
maximum depth 17, 3 minutes 28 seconds of wall time on a shared host,
and no violation.

`make check-degen` adds MIXED payloads of 0 and ~0 (`degen=1`): every
flag and the alphabet's first payload, 0, and ~0 over 3-slot windows at
slots 0-2 and 29-31, fills ZEROS, ONES, and NONE, with SET and UNSET (6
runs).  No writer produces those words, and today's `sm_validate`
accepts them while `sm_is_empty` disagrees (H34-2), so this target
fails on this branch and passes on WP-H2's wip/harden-readers, whose
check (i) rejects them: there it is 6 runs, 797,544 distinct states,
14 seconds, and no violation.

This branch carries the `__sm_chunk_scan` NONE fix (H34-1) as a
cherry-pick of f12fc98 from wip/harden-fuzz (374f633), so `make check`
passes on it alone.

## What is not covered

- Flag patterns that differ from the fill in more than 8 slots at
  once, or that mix MIXED payloads in more than 3 slots, are not
  enumerated.  Item 1 covers every count of MIXED and NONE flags below
  a slot from 0 to 31 (by the fill), which is what the position and
  capacity arithmetic depends on, but not every arrangement.
- Payloads are the five words above (plus whatever SET and UNSET make
  of them), not all 2^64.
- `__sm_chunk_rank` with value false on a chunk with NONE slots is not
  checked: it skips NONE positions and stops at the reduced capacity,
  which matches no positional reading, and no caller asks for it.
- The map-level property covers a map of exactly one chunk.  Gaps
  between chunks, chunk ordering, and the coalescing and RLE separation
  that `__sm_map_set` and `__sm_map_unset` do across chunks are not
  modelled.  Nor are small-set mode, the buffer bookkeeping (ENOSPC,
  `__sm_insert_data`), or `__sm_chunk_next_set` and
  `__sm_chunk_prev_set` directly (the public next/prev readers that use
  them are).
- RLE capacity and length are the ten boundary values, not every value.
- The search is exhaustive over the bounds above and nothing else.  A
  pass says nothing about states outside them.

## Teeth

`make teeth` builds the core against `git show v5.9.0:sm.c` and must
fail.  It does, on a two-action trace: `ASSIGN(slot 0, NONE)`,
`ASSIGN(slot 1, ONES)` gives `rank1[0, 0] = 1, reference 0` (the
`__sm_chunk_rank` NONE bug fixed in d573e14), and `ValidImpliesAgree`
reports the same chunk as one `sm_validate` accepts while `sm_rank`
disagrees.

The same trace finds the `__sm_chunk_scan` NONE bug (H34-1 in the 5.10
hardening log, fixed in f12fc98) in v5.9.0 and in 2f157f5:
`scan(skip 0)[0] = 0, reference 64`, and through `ValidImpliesAgree`
as `sm_scan`.  With `degen=1` a two-action trace (one slot MIXED with
payload 0) finds H34-2 on 2f157f5: `sm_validate accepts, but sm_is_empty
0, reference 1`.

`make mutants` plants 16 one-line bugs (mutants.py lists them) in 14
functions: `__sm_chunk_rank` (2), `__sm_chunk_get_position`,
`__sm_chunk_get_capacity`, `__sm_word_select` (portable and BMI2),
`__sm_chunk_select`, `__sm_chunk_scan`, `__sm_encode_sparse_chunk`,
`__sm_expand_sparse_chunk`, `sm_validate`, `__sm_chunk_set_bit`,
`__sm_chunk_clr_bit`, `__sm_chunk_rle_get_capacity`, `__sm_chunk_is_set`,
and `__sm_chunk_popcount`.  The quick bounds (17 runs) catch all 16.
Run it against an sm.c the model passes (`SM_DIR`), or the live bugs
mask the planted ones.  One planted bug I tried first in
`__sm_chunk_scan` (`skip >= 64` to `skip > 64`) is an equivalent mutant
and survives: with `skip == 64` the partial-skip branch then delivers
nothing, which is still right.
