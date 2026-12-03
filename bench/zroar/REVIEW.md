# zroar: a review

This is a review of zroar, the Zig roaring-bitmap library by Manish R
Jain, at upstream commit 514fa9d (release v0.2608.1, format version 1),
read against its README.md, DESIGN.md, BENCHMARKS.md and every file under
src/.  I built it with Zig 0.16.0.  I ran its own test suite and its own
differential test against CRoaring 5.0.0, then a differential test of my
own (bench/zroar/difftest.zig) against a sorted-array oracle, and wrote
minimal repros (bench/zroar/repro.zig) for each finding below.  All runs
were on one x86-64 Linux host.

The review has four parts.  The design comes first, in my own words.
Then come the bugs, each with a repro, then the trust model, and last
the workloads zroar fits and the ones it does not, compared with
sparsemap.

## How to reproduce

```sh
cd bench/zroar
zig build -Dzroar=/path/to/zroar                       # ReleaseSafe
zig build -Dzroar=/path/to/zroar -Doptimize=ReleaseFast --prefix zig-out-fast
zig-out/bin/zroar-difftest --seed 1 --seconds 600     # phases: ops, oom, allocops, all
zig-out/bin/zroar-repro oom_node_full                 # one case per finding
```

`zroar-repro` with no argument lists the cases.  The ReleaseSafe build
shows each bug as a failed safety check.  The ReleaseFast build shows what
a production build does with the same input.

## Design summary

A zroar bitmap is one flat, 8-byte-aligned buffer of u16 words.  That
buffer is also the serialized form: `toBuffer` returns it as bytes and
`fromBuffer` wraps bytes back into a bitmap in O(1).  The open path checks
only the length and the 16-bit format version.  It does no parsing and
allocates nothing.

The front of the buffer is the keys node.  It is an array of u64: a
header word (format version in the low 16 bits, node size in u16 units
above), the number of keys, then sorted pairs of (high 48 bits of a
value, offset of its container in u16 units).  Key 0 always exists, so
an all-zero slot is never mistaken for a real key.  A lookup bisects the
pairs down to a 16-key window, then scans it.  A thread-local hint
remembers the last index found, so ascending lookups usually cost a
compare or two.

The containers follow the node.  Each has an 8-byte header holding the
allocated size, the type, and the cardinality as a u32.  There are two
types.  An array container holds the sorted low 16 bits of its values.
Its sizes follow a fixed ladder from 8 to 3072 u16s, and it always keeps
one free slot.  A bitmap container is a fixed 8 KiB of 1024 u64 words.
An array that would outgrow 3072 u16s (about 3068 values) becomes a
bitmap.  There are no run containers, by design.

Growth reallocates the whole buffer.  It tries `remap` first, then
copies.  An array container that must grow and is not last in the buffer
moves to the end, and its old slot becomes a dead slot: an empty array
container that no key points at.  Once dead slots pass a quarter of the
buffer, the next mutation runs `cleanup`, which compacts them away.
Removals never shrink anything.  `compact` rewrites the bitmap into the
smallest buffer that holds it.  DESIGN.md calls `compact` the
canonicalizer, the step to run before storing a buffer.

Reads take `*const Bitmap` and never fail.  Only operations that
allocate return `error{OutOfMemory}`.  A bitmap opened with `.borrow`
copies its buffer out on the first mutation (`ensureOwned`).  The
infallible mutators (`remove`, `cleanup`, `andInPlace`, `andNotInPlace`)
assert that this copy has already happened.

The library has about 3,500 lines of non-test code across seven files.
It uses SIMD through `@Vector` in the bitmap-container word kernels, the
array scan and one intersection kernel.  The code is careful and well
commented.  Every design decision in DESIGN.md has its reason written
next to it, which made this review much faster.

## Correctness: what I ran

- zroar's own suite (`zig build test`: 122 tests in Debug, 122 with
  `-Doptimize=ReleaseSafe`)
  passes.
- zroar's own differential test against CRoaring (`zig build difftest
  -Dcroaring=...`) passes: "810000 ops over 8 streams, 810 cardinality
  checkpoints, 93 content checkpoints".
- My differential test against a sorted-array oracle, built ReleaseSafe
  so every zroar assertion stays on.
  - Phase `ops`: random streams of set, remove and contains (45/20/34
    percent).  Values come from five profiles: scattered over all of
    u64; clustered near four bases (one at 0, one just below 2^64);
    dense enough under one key to force bitmap containers; edge values
    (0, 65535, 65536, 2^32, 2^48, 2^64-1 and neighbours); and a mix.
    Every answer is checked as it happens.  At checkpoints I compare the
    full observable state (cardinality, isEmpty, minimum, maximum,
    toArray, the iterator, and contains on every member and both its
    neighbours) and the layout invariants DESIGN.md states.  Between
    checkpoints the stream also runs toBufferCopy plus fromBuffer
    (`.borrow` and `.own`), fromBufferCopy of an unaligned copy, clone,
    compact and cleanup.  It runs And, Or, fastOr, the three in-place
    forms and the three fused cardinalities against a second random
    bitmap, then continues on one of the results.
  - Phase `oom`: inserts through std.testing.FailingAllocator, failing
    one allocation and every remap, then lifting the failure and carrying
    on.
  - Phase `allocops`: fails allocation k of And, Or, fastOr, orInPlace,
    compact, clone, fromSortedList and toArray for every k until the
    operation succeeds.  DebugAllocator checks for leaks at exit.

The budget I actually ran, on the local host with one process per seed:

| phase | harness | checks | failures |
|---|---|---|---|
| ops, 6 seeds x 1500 s | before the canonical-form and full-node checks | 1.377e11 | 0 |
| allocops, 2 seeds, stopped at 750 s | before the full-node check | 1.93e10 | 0 |
| ops, 4 seeds x 1200 s | final | 4.86e10 | 0 (666 non-canonical compacts, B4) |
| allocops, 2 seeds x 1200 s | final but one (no per-op split) | 2.08e10 | 0 besides 21,440 B3 cases |
| oom, 2 seeds x 1200 s | final but one | 1.23e10 | 0 besides 98,997 B1/B2 cases |

A "check" is one compared answer: one set, remove or contains result, one
element of a toArray or iterator comparison, or one invariant.  Across
random point operations, round trips, compaction and every set operation,
zroar's answers matched the oracle every time, about 2.4e11 checks in
all.  I found no wrong answer on
any path where allocation succeeded and the input buffer was zroar's own.

## Bugs found

Severity is mine.  Each bug has a case in bench/zroar/repro.zig.

### B1. `set` leaves the keys node full after OutOfMemory (data loss)

`setKey` writes the new key into the node first and grows the node
afterwards.  If that growth fails, `set` returns error.OutOfMemory but
the key stays, and the node is now full.  DESIGN.md requires that the
node is never observed full, and `Keys.set` relies on it: it asserts
`!isFull()` and then shifts one pair to the right.  The next insert of a
new key therefore writes one key/offset pair past the end of the node,
on top of the first container's header.

```text
$ zroar-repro oom_node_full                     # ReleaseSafe
set(0x40000) -> OutOfMemory; contains(0x40000) = false; keys node full: numKeys 5, maxKeys 5
allocator healthy again; set(0x50000) (a new key) ...
panic: reached unreachable code   (keys.zig:247 assert(!self.isFull()))

$ zroar-repro oom_node_full                     # ReleaseFast
...
returned; contains(5) = false (want true), cardinality = 4 (want 6)
```

In ReleaseFast the second `set` succeeds and silently loses a member
that was inserted before the failure.  The difftest's `oom` phase hits
this in about one round in five.

Fix: grow the node before inserting the key when the insert would fill
it.  Alternatively, on a failed growth, take the key back out before
returning the error.

### B2. `set` leaves an array container full after OutOfMemory (heap overflow)

`set` adds the value to the array container first.  If that fills the
container, it calls `expandContainer`.  If the expansion fails, `set`
returns error.OutOfMemory with the value already present and the
container full.  That breaks the free-slot invariant `array.add` relies
on.  The next insert into that container writes one u16 past its end.
When the container is last in the buffer, that write lands past the end
of the allocation.

```text
$ zroar-repro oom_array_full                    # ReleaseSafe
set(3) -> error.OutOfMemory; contains(3) = true; buffer 32 of 32 u16s used
allocator healthy again; set(4) ...
panic: reached unreachable code   (zroar.zig:491, via the free-slot assertion)

$ valgrind zroar-repro oom_array_full           # ReleaseFast, -Dcpu=x86_64_v2
Invalid write of size 2
   at container.zig:320 (array.add) by zroar.zig:487 (Bitmap.set)
 Address ... is 0 bytes after a block of size 64 alloc'd
```

The error contract also misleads.  The call returned OutOfMemory, yet
the value was added.

Fix: expand before adding when the add would fill the container, or
undo the add when the expansion fails.

### B3. `orInPlace` leaves the same damage after OutOfMemory

`orInPlace` inserts keys through the same `setKey` and grows containers
through `copyAt`.  The difftest's `allocops` phase finds bitmaps with a
full keys node after `orInPlace` returns error.OutOfMemory.  It counts
them as "oom-damaged after or_in_place" and finds none after And, Or,
fastOr, compact, clone, fromSortedList or toArray.  Those either build a
fresh result or pre-size the node, and they left their operands intact on
every injected failure.  B3 shares B1's root cause, and the same fix
covers both.  A partial union after OutOfMemory is otherwise acceptable:
the result held a superset of the left operand and a subset of the union
every time I checked.

### B4. `compact` is not canonical

DESIGN.md says that `compact` is the canonicalizer: "equal sets compact
to identical bytes".  That holds when `compact` rewrites the buffer.  It
does not hold on the shortcut path.  When the bitmap is owned and its
capacity already equals the compacted size, `compact` only zeroes slack
and keeps the existing container order.  Containers sit in creation
order, not key order, so two bitmaps holding the same set can compact to
different bytes:

```text
$ zroar-repro compact_not_canonical
compacted sizes 160 and 160; offset of key 1<<16: 56 and 64; identical bytes: false
```

Here {1<<16, 2<<16, 3<<16} is built in two insertion orders, cloned (a
clone's capacity is exactly its length), then compacted.  The difftest
saw this in a few percent of its canonical-form checks.

This is not a wrong answer: both buffers decode to the same set.  But a
store that deduplicates, hashes or compares stored buffers byte for byte
because of that promise would treat equal sets as different.  Fix:
require the containers to be in key order before taking the shortcut,
or drop the shortcut.  Otherwise, weaken the promise in DESIGN.md.

### B5. `remove` on a borrowed bitmap writes into the caller's buffer

`fromBuffer(.borrow)` promises that "`buf` is never written to".  `set`
and `orInPlace` keep that promise by calling `ensureOwned`.  `remove`,
`cleanup`, `andInPlace` and `andNotInPlace` only `assert(self.owned)`,
and the doc comments ask the caller to call `ensureOwned` first.  In
ReleaseFast the assertion is gone, so a caller who forgets writes into
the borrowed buffer.  If that buffer is read-only memory (the README
names `toBuffer`'s view and a read-only mapping as fine to borrow), the
write faults.

```text
$ zroar-repro borrow_remove_writes              # ReleaseFast
remove(2) = true; caller's buffer unchanged: false
```

This is documented, so it is an API hazard rather than a bug.  It is
still the easiest way to corrupt shared state with this library.  A
`remove` that returns `!bool` and calls `ensureOwned` would remove the
hazard at the cost of an error union.

### B6. `fromSortedList` with unsorted input silently drops values

The sortedness requirement is enforced only by a debug assertion.  In
ReleaseFast an unsorted input produces a bitmap that is missing values,
with no error:

```text
fromSortedList({5, 3, 1<<16, 7}): cardinality 2, contains(3) false, contains(5) false, contains(7) true
```

The values 3 and 5 were lost.  The input here is caller-controlled data,
not a bitmap buffer.  Fix: check the order in the counting loop that
already runs over the input (one compare per value), and return an
error.

## Trust model: hostile buffers

The README says that "buffers are trusted input; integrity checks belong
a layer above".  DESIGN.md adds that buffers are validated "only by debug
assertions".  `fromBuffer` checks the length (even, and at least
`min_buffer_bytes` = 48) and the version.  Nothing else.  I confirmed
what that means in practice:

| repro case | buffer | ReleaseSafe | ReleaseFast |
|---|---|---|---|
| hostile_num_keys | valid 64-byte buffer, key count set to 1000 | assertion | segfault in getCardinality |
| truncated_half | first 16016 of 32032 bytes of a valid buffer | assertion | getCardinality = 1000, read past the slice |
| hostile_zero_size | valid buffer, one container's size set to 0 | assertion | `cleanup` never returns (killed after 10 s) |
| truncated_is_empty | first 0, 2, 40 or 47 bytes of a valid buffer | opens as an empty bitmap, no error | same |

The last row is a quieter problem.  A buffer cut short below 48 bytes is
not an error: `fromBuffer` returns a fresh empty bitmap.  A storage layer
that loses the tail of a short record gets an empty posting list rather
than a failure.

This is the documented contract, and it is a coherent one for a library
whose open must cost nanoseconds.  It does mean that zroar's buffers
should never be read from anything a third party can write.  A caller
that wants a safe open needs a validator, and zroar has none, not even
an optional one.  The invariants are all checkable in one O(buffer)
pass, the same pass bench/zroar/difftest.zig's `checkInvariants` makes:

- keys ascending and masked;
- key 0 present and the node not full;
- offsets 4-aligned and inside the buffer;
- container sizes legal and containers disjoint;
- array payloads strictly ascending with a free slot;
- bitmap cardinalities equal to their popcount.

I recommend shipping that pass as a public `validate` (or a
`fromBufferChecked`).  That is what sparsemap's `sm_deserialize` does.

### Endianness

zroar defines its format as little-endian and refuses big-endian targets
at compile time.  I checked this: building any use of zroar for
`s390x-linux` stops with "zroar's on-disk format is little-endian;
big-endian targets are unsupported".  So a big-endian host can never
misread a buffer.  It also cannot read one at all.  sparsemap's v2
stream records the writer's byte order and its reader swaps.

### Alignment

`fromBuffer` takes `[]align(8) const u8`, so the type system enforces
alignment, and `fromBufferCopy` is the path for unaligned bytes.  The
difftest opens unaligned copies that way.  This is sound.  A caller who
`@alignCast`s an unaligned buffer to satisfy the type is on their own,
as with any Zig API.

### Smaller observations

- `fromBuffer` of a buffer that fails the size checks returns an empty
  bitmap.  An unknown version returns an error.  A truncated buffer is
  more likely to be damage than intent, so I would return an error for
  both.
- The keys-node search hint is a `threadlocal` global.  It keeps
  `contains` `*const`, and it is only a hint, checked before use.  A
  coroutine that migrates threads costs one bisection.  I could not make
  it misbehave.
- Removals never shrink containers or remove keys until `cleanup` or
  `compact`.  A remove-heavy workload keeps its peak footprint.  That is
  documented.

## Fit: zroar against sparsemap, by construction

Both libraries store 64-bit members in a buffer that is its own
serialized form.  They make opposite choices about what that buffer
indexes.  zroar keys on the high 48 bits and keeps the key index at the
front, so reaching any value is a bisection plus one container lookup.
sparsemap keys on 2048-bit windows in a variable-width chunk stream with
run encoding.  Reaching chunk k without its optional locator is a linear
walk.

The table below comes from bench/compare's smoke run on the development
host: 3 ABBA rounds, a 30 ms budget per row, medians, one CPU pinned, no
frequency control.  The times are noisy and only for orientation; the
sizes are exact.  "C" is C sparsemap 5.9 at -O3 without the locator,
"C+loc" with it.

| dataset | bytes/member C / zroar (serialized) | contains_rand C / C+loc / zroar | open + one contains, C / zroar |
|---|---|---|---|
| uniform, 10^8 universe, density 1e-4 | 19.25 / 5.82 | 19 us / 108 ns / 90 ns | 252 us / 96 ns |
| uniform, density 1e-3 | 12.5 / 2.38 | 110 us / 144 ns / 103 ns | 1.53 ms / 112 ns |
| clustered, density 1e-3 | 0.435 / 2.16 | 2.0 us / 78 ns / 78 ns | 40 us / 85 ns |
| runs, density 0.1 | 0.004 / 0.760 | 4.0 us / 89 ns / 98 ns | 45 us / 129 ns |
| census1881 (realdata, 200 bitmaps) | 4.70 / 2.04 | 6.8 us / 96 ns / 92 ns | 16.5 us / 40 ns |
| sparse64 (10^5 values over 2^48..2^64) | 24 / 32 | 331 us / 234 ns / 169 ns | 3.7 ms / 185 ns |
| one run of 2^31 + 1000 bits | 2.6e-8 / 0.125 | 15 ns / 19 ns / 202 ns | 142 ns / 227 ns |

Where zroar is better, by construction:

- Random point queries with no extra index.  For random `contains`,
  zroar answers in about 100 ns on every shape above except the long
  run.  Plain C sparsemap walks chunks from the start, so it takes
  microseconds to hundreds of microseconds.  With `sm_locator_build`, C
  sparsemap comes within about 1.5x of zroar.  The locator, though, is a
  separate structure that must be rebuilt after any mutation; zroar
  needs none.
- Opening a stored buffer per query.  zroar's open is O(1), so open plus
  one contains takes about 100 ns.  sparsemap's `sm_deserialize`
  validates and copies the whole map, which costs microseconds to
  milliseconds; `sm_open` attaches without a copy but still walks the
  chunks to size the map.
- Uniform random sparse data.  On the uniform 10^8-universe sets and on
  census1881, zroar's compacted buffer is 2.3 to 5.3 times smaller than
  C sparsemap's serialized map.  A sparsemap chunk costs a 16-byte header
  per 2048-bit window it touches plus 8 bytes per mixed word, and a
  uniform set at these densities touches nearly every window with one or
  two members.  zroar's array container costs 2 bytes per value plus a
  16-byte key pair per 65,536-value key.
- Point mutation and set algebra on sparse data.  zroar's `set` and
  `remove` touch one container found by bisection.  C sparsemap's
  `sm_add` and `sm_remove` walk the chunk stream to the place, then
  shift its tail.  In the smoke run, 4,096 removes from census1881's
  largest bitmap cost about 125 ns each in zroar and 12 us in C.  For
  union and intersection over successive census1881 pairs, zroar was 25
  to 75 times faster.  The C library's fused counts
  (`sm_union_cardinality` and friends) were slower there than building
  the result and counting it.  That is a sparsemap problem the harness
  found, not a property of zroar.

Where sparsemap is better, by construction:

- Long runs.  zroar has no run containers.  A run of 2^31 consecutive
  members costs zroar 269,221,952 bytes after `compact` (32,768 bitmap
  containers of 8 KiB), and building it with `set` took about 7.9 s.
  sparsemap stores the same run in 56 serialized bytes, and
  `sm_add_range` builds it in O(chunks).  On the runs-density-0.1 set
  sparsemap's map is 190 times smaller.  On the 2^31-bit run, its set
  operations take about a microsecond where zroar's take 0.1 to 0.3 s.
  A run of 2^43 bits would need 2^27 bitmap containers in zroar (about
  1 TiB), which is not representable in practice.  sparsemap's
  `sm_add_range(0, 2^43)` gives a 65,576-byte serialized map.
- Run-heavy real data.  zroar's own BENCHMARKS.md leaves out the `_srt`
  and wikileaks sets for this reason ("run containers save CRoaring
  64-90%").  The comparison harness in bench/compare includes one `_srt`
  set.
- Rank, select and range operations.  zroar offers no rank or select,
  no range add or remove, no split, and no predecessor or successor
  query other than a forward iterator from the start.  The harness
  reports these rows as n/a for zroar, not emulated.
- Lone values scattered over the 64-bit space.  Each lone value costs
  zroar one keys-node pair (16 bytes) plus a minimum container (16
  bytes), 32 bytes per value; C sparsemap needs 24.  zroar's DESIGN.md
  names this shape its design point, and its binary-searched index does
  make point queries on it fast.  But it is not the denser form.
- Clustered data.  On the clustered set above, sparsemap is 5 times
  smaller, because members that share a 64-bit word share its 8 bytes.
- Empty and tiny sets.  An empty zroar bitmap is 64 bytes after
  `compact`; an empty sparsemap serializes to 24.
- Big-endian hosts and hostile input (see above).

Where they are close, or it depends:

- Growth in the middle of a large set.  zroar moves a growing container
  to the end of the buffer (one container copy plus a dead slot) and
  inserts a new key by shifting the keys node.  sparsemap shifts the
  byte stream after the chunk it changes.  Both are O(buffer) in the
  worst case.  zroar's README names random interleaved insert/remove as
  its one clear loss to CRoaring.
- Iteration.  Both are linear.  In the smoke run, zroar's iterator was
  8 to 20 times faster than `sm_scan` on the uniform shapes, census1881
  and sparse64, and 1.4 times faster on the clustered set.  On the
  run-heavy shape, `sm_scan` was about twice as fast.

## Recommendations to the zroar maintainer, in priority order

1. Fix B1/B3 and B2: make `set` and `orInPlace` leave the bitmap
   unchanged when they return error.OutOfMemory.  Add a
   FailingAllocator test over `set`.  bench/zroar/difftest.zig's `oom`
   phase is one such test.
2. Make `compact` canonical (B4), or stop promising that it is.
3. Ship an optional O(buffer) validator for buffers from outside the
   process, and make a short buffer an error rather than an empty
   bitmap.
4. Check sortedness in `fromSortedList` (B6).
5. Consider making `remove` and the in-place set operations call
   `ensureOwned` themselves (B5).
