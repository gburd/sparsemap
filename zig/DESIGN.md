# Design of the Zig port

This is the native Zig implementation of sparsemap: the set semantics of
the C library (`sm.h`, `sm.c`), its wire format v2 in both directions, and
no C in the library module.  This file describes the in-memory layout, the
invariants the code keeps, the algorithms behind each operation, their
costs, and what changed in the move from C to Zig.

## Layout

A `SparseMap` keeps the members of [0, 2^64 - 1) in four arrays.

- `entries`, a `std.MultiArrayList(Entry)` sorted by `start`.  An entry
  covers one 2048-bit window (a bitmap entry) or a run of set bits that
  begins on a window boundary (a run entry).  The multi-array list stores
  each field in its own array, so the binary search in `findEntry` reads
  only the `start` array.
- `words`, a `std.ArrayList(u64)` pool holding the mixed words of every
  bitmap entry.
- `blocks`, the upper level of the rank directory: the number of members
  before each block of 256 entries.
- `total` (the cardinality) and `garbage` (pool words no entry uses).

An `Entry` has four `u64` fields.

| field   | bitmap entry                                   | run entry                     |
|---------|------------------------------------------------|-------------------------------|
| `start` | first bit of the window, a multiple of 2048    | first bit of the run, ditto   |
| `desc`  | 32 two-bit flags, one per 64-bit word          | exactly `run_tag` (top bits 01) |
| `aux`   | pool index of the first mixed word             | run length in bits, `u64`     |
| `cum`   | members before this entry within its block     | same                          |

The descriptor flags are those of the C sparse chunk: 00 an all-zero word,
11 an all-ones word, 10 a mixed word stored in the pool.  Flag 01 (the C
library's reduced capacity) never appears in memory; the reader expands
it.  Because a bitmap descriptor never uses 01 in slot 31, the value
`0x4000_0000_0000_0000` (the C RLE tag) is free to mark a run.

A run's length is a full `u64`, so a run of 2^43 bits, or of every member
in the universe, is one entry.  The Rust crate counts runs in `u32`
windows and truncates at 2^43 bits; this port must not and does not.

An entry's mixed words are contiguous and in slot order, but entries need
not be in pool order.  When a point mutation gives a bitmap one more mixed
word and its words are not at the end of the pool, they move to the end
and the old copy becomes garbage.  When garbage passes a quarter of the
pool (and 64 words), `maybeCompact` repacks the pool in entry order.

Memory per member is therefore 32 bytes per entry plus 8 bytes per mixed
word, plus the directory (8 bytes per 256 entries) and at most a third of
the live words in garbage.  Measured locally on the uniform density-1%
dataset in a 10^8 universe (995,114 members, 48,829 entries, 737,992 mixed
words) a map built by `fromSorted` takes 7.5 bytes per member: 5.9 for the
mixed words and 1.6 for the entries.  The words dominate, so packing the
entry (e.g., a `u32` local count) would save at most a fifth.  It is not
done: a local count must cover a whole block of runs, which can reach 2^64
members, so it cannot shrink without a second representation for blocks
holding long runs.

## Invariants

`validate()` checks every one of these; the property tests call it after
every operation.

1. Entries are sorted by `start`, every `start` is a multiple of 2048, and
   an entry begins after the last window of the one before it.
2. A bitmap entry has no flag 01, is neither empty nor a prefix window
   (see 4), and its mixed words are neither 0 nor all ones.
3. A run has a length of at least 1 and ends at or before 2^64 - 1.
4. The representation is canonical: a window whose bits form a prefix
   [0, n) is a run, never a bitmap, and a run that ends on a window
   boundary absorbs a run starting there.  So two equal sets have equal
   entry arrays, and `equals` compares arrays, not members.
5. Bit 2^64 - 1 is never set.
6. `blocks[k]` is the member count before entry 256k, the first entry of
   each block has local count 0, and `blocks[k] + entries[i].cum` is the
   count before entry i.  The sum of the entries is `total`.
7. Live mixed words plus `garbage` equal the pool length.

## Algorithms

**Lookup.**  `findEntry(x)` binary-searches `start` for the last entry
starting at or below x.  `contains`, `rank`, `nextMember`, and
`prevMember` do this, then answer from the one entry: a run by comparing
offsets, a bitmap by reading the flag of x's slot and, when mixed, the
word at `aux + popcount(mixed flags below the slot)`.

**Rank and select.**  `cumAt(i)` (block count plus local count) gives the
members before entry i in O(1).  `rank` adds the members of x's own entry
below x.  `select(n, true)` binary-searches `cumAt`; `select(n, false)`
binary-searches `start - cumAt`, the non-members before each entry, which
never decreases.  Both finish inside one entry with a word-level select.

**The Builder.**  Every bulk result goes through `Builder`, which takes
windows and runs in ascending order and emits canonical entries: empty
windows vanish, prefix windows become runs, and adjacent runs merge.  A
run is held open until something that cannot extend it arrives.

**Merge.**  Set algebra, range operations, and fused counts all run
`merge(sink, a, b, op, lo, hi)` over two sources (maps, or a range).  Each
source reports the span starting at a window: zero, all ones (with the
span's end), or one window of bits.  Spans where the result is fixed (and
with a zero side, or andnot by ones) are skipped whole; spans where both
sides are constant become one run; only windows with mixed bits on either
side are combined.  Those are combined as descriptor views (the
descriptor plus a slice of mixed words): slots where neither side is
mixed combine their flags with one word operation, and only slots where
a side is mixed and the operation can produce a bit read words.  The
fused counts use the same walk with a counting sink, so nothing is built.

**Point mutations.**  `add` and `remove` first try `setBitInPlace`: a bit
flip inside a bitmap entry that stays a mixed bitmap rewrites the
descriptor and the entry's words (in place, or at the end of the pool if
it gains a mixed word) and bumps at most 255 local counts and the block
counts after it.  Adding a bit, other than the first, to a window with no
entry inserts a one-word bitmap entry directly (`insertBitWindow`).
Everything else (a run split or extended, a window becoming a run or
emptying, the first bit of a window) goes through `rewrite`, which merges
the window and its neighbours through a Builder and splices the result
in.

**Ranges.**  `addRange`, `removeRange`, and `flipRange` are `rewrite` with
a range source, so a 2^43-bit range is a few entries of work.

**Serialization.**  The writer emits wire format v2 little-endian on every
host and splits runs into RLE chunks of at most 0x7FFFF800 bits, as the C
5.9 writer does.  The reader accepts either byte order, the small-set
body, and reduced-capacity sparse chunks, drops empty chunks before
validation as C does, applies the C `sm_validate` rules, and builds the
map through the Builder, so a decoded map is canonical however the stream
encoded it.

**span, shifted, split.**  `span` hops between maximal runs of the wanted
value with `nextMember` and `nextAbsent`, so it costs one lookup per run
that is too short, never one per bit.  `shifted` lays every shifted word
and run into a `Placer`, which buffers the one output window still
filling and passes whole windows of a run to the Builder as a run.
`split` builds the upper half with a merge against [idx, 2^64 - 1), then
removes that range from the map, so OutOfMemory leaves both untouched.

## Costs

E is the number of entries, W the mixed words, n the input length, and
runs cost O(1) however long they are.

| operation                                    | cost                                          |
|----------------------------------------------|-----------------------------------------------|
| `contains`, `rank`, `nextMember`, `prevMember` | O(log E)                                   |
| `select` (either value)                      | O(log E) plus one window                      |
| `minimum`, `maximum`, `cardinality`          | O(1)                                          |
| `add`, `remove` inside a bitmap that stays one | O(log E + E / 256 + 256), amortized pool work |
| `add` to an empty window                     | O(E) (moves later entries)                    |
| other `add` / `remove`, `addRange` and kin   | O(E + output)                                 |
| set ops, `combine`, in-place forms           | O(E_a + E_b + W_a + W_b)                      |
| fused cardinalities, `intersects`, `isSubset` | same, no allocation                          |
| `equals`                                     | O(E + W)                                      |
| `span`                                       | O(log E) per maximal run examined             |
| `shifted`                                    | O(E + W)                                      |
| `split`                                      | O(E + W)                                      |
| `fromSorted`                                 | O(n)                                          |
| `addSorted`                                  | O(n + E + W)                                  |
| iteration                                    | O(1) per member, O(1) per run step            |
| `serializedSize`                             | O(E)                                          |
| `serialize`, `deserialize`                   | O(bytes)                                      |

## Measured (local, noisy)

`zig build bench -- <name>.pos.bin` times the main operations on one
gen.py dataset.  The host is a shared Intel Xeon Platinum 8375C running
other work, so these numbers are noisy; the comparison harness on a
dedicated host is the measurement of record.  Uniform density 1% in a
10^8 universe, against the harness's partner set:

| row                            | before   | after    |
|--------------------------------|----------|----------|
| contains                       | 101 ns   | 101 ns   |
| rank                           | 128 ns   | 129 ns   |
| select                         | 265 ns   | 223 ns   |
| iterate, per member            | 3.8 ns   | 3.9 ns   |
| union cardinality, per pair    | 16.4 ms  | 2.1 ms   |
| intersection cardinality       | 16.4 ms  | 2.1 ms   |
| union, per pair                | 28.2 ms  | 8.8 ms   |
| intersection, per pair         | 23.7 ms  | 7.9 ms   |
| remove (clone subtracted)      | 89 us    | 0.28 us  |
| random-order insert            | 16.6 us  | 8.7 us   |
| ascending add                  | 403 ns   | 51 ns    |
| build from sorted, per member  | 403 ns (`add`) | 16 ns (`fromSorted`) |
| bytes per member               | 10.9     | 7.5      |

"Before" is the port at e7b3804 (before the performance commits), "after"
is 4af44ea, each one run of `zig build bench`.  Repeated runs of the same
binary moved by up to a quarter (union read 7.0 ms on another run).

## Porting notes: C to Zig

**Memory: caller buffers versus allocators.**  The C map lives in a
caller-supplied buffer; an operation that runs out of room fails with
ENOSPC, the caller grows the buffer (`sm_set_data_size`), and retries, or
uses the `_grow` variants.  Zig passes an `Allocator` to `init` and
stores it, so the map grows itself and every allocating operation returns
`error{OutOfMemory}`.  The port reserves all memory an operation needs
before it changes anything, so OutOfMemory always leaves the map as it
was; a test runs `std.testing.checkAllAllocationFailures` over every
allocating operation and compares the map against a snapshot after each
induced failure.  Only operations that allocate or parse return error
unions.

**Errors.**  C reports through `errno` (EINVAL, ENOSPC, ERANGE) and
sentinel returns (`SM_IDX_MAX`, NULL).  The port uses precise error sets
(`Error`, `AddError`, `SortedError`, `DecodeError`) and optionals (`?u64`)
for "not found", so no value of the universe doubles as a sentinel.
Note that 2^64 - 1 is still outside the universe: `add` of it is
`error.OutOfRange`.

**Iteration.**  C's `sm_scan` takes a function pointer and a `void *`
context.  The port has `iterator()` and `reverseIterator()` whose `next()`
returns `?u64`; the loop stays in the caller, inlines, and needs no
context pointer.  A buffered iterator that decoded several words per
refill was tried: about 2% faster on uniform data, but 0.9 -> 1.9 ns per
member on the runs dataset and 0.9 -> 1.4 on the clustered one, so the
iterator decodes one word at a time with `@ctz`.

**Bit tricks.**  C wraps `__builtin_popcountll`, `__builtin_ctzll`, and
BMI2 `pdep` behind `#if` blocks with portable fallbacks.  Zig's
`@popCount`, `@ctz`, and `@clz` lower to the right instruction for the
target and are defined for every input (`@ctz(0)` is 64).  The port's
word select uses a popcount-guided binary search instead of `pdep`, so
every target gives the same answer from the same code.  A `pdep` path
behind `builtin.cpu.features` was not tried; select is not the slow row.

**Byte order.**  C reads with host-endian `memcpy` and byte-swaps a
big-endian writer's stream.  The port reads and writes with
`std.mem.readInt` / `writeInt` and an explicit `std.builtin.Endian`
chosen from the stream's flag, and always writes little-endian.

**Arithmetic at the top of the universe.**  C guards each addition near
2^64 by hand (`__sm_end` saturates; 5.9 fixed several wrap bugs there).
Zig traps overflow in Debug and ReleaseSafe, so the test suite, which runs
in both, turns any missed case into a crash.  Where wrapping is meant the
code says so (`+%`, used for count deltas that are applied in two's
complement), saturation uses `+|`, and `std.math.add` is used where an
overflow means "no answer" (select0 past the end).  Last-window indices
are kept as window numbers (`start >> 11`) so the top window never needs
the value 2^64.  `shifted` computes in `i128`, where C needs a careful
unsigned-magnitude helper to avoid signed overflow.

**Symbol prefixes.**  C renames every symbol through `SPARSEMAP_PREFIX`
so two vendored copies can link together.  Zig namespaces by module, so
nothing is needed.

**Tables and constants.**  The port uses no lookup tables: flag masks are
`comptime` constants and per-descriptor counts are a `@popCount` of a
mask.

**SIMD.**  zroar uses `@Vector` for container operations.  The port's hot
loops (the view combine, the popcount of a slot set) touch only the few
words per window that the descriptor selects, so `@Vector` was not tried.

**Semantics that differ from C.**
- `nextMember(x)` and `prevMember(x)` are inclusive; C's are exclusive.
- `shifted` returns an empty map where `sm_offset` returns NULL for an
  empty result; it fails whole with OutOfRange where `sm_offset` fails
  with ERANGE (the largest member would reach 2^64 - 1 or beyond).
- `split` returns the new upper map instead of filling a caller's empty
  map, and never fails part-way.
- `fromSorted` / `addSorted` require ascending input and report
  `error.Unsorted`; `sm_add_many` sorts a private copy.
- The writer always emits little-endian chunk streams; it never writes
  the small-set body or reduced-capacity chunks, which the reader still
  accepts.
