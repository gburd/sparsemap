# bench/compare: C sparsemap, Zig sparsemap, zroar and CRoaring

One driver, `smcompare`, links every implementation into one ReleaseFast
binary.  It builds each implementation's maps from identical member lists
and runs identical query streams through all of them.  Before any timing
for a row is printed, every implementation's checksum for that row must
agree.  A disagreement means a bug in one of them, so the driver prints
both values and exits 1.  `run.sh` runs everything pinned to one CPU in
ABBA rounds.  `report.py` turns the results into a Markdown table.

## Running it on a fresh host

Requirements: Zig 0.16.0 (the ziglang.org tarball, no package manager
needed), python3, git and taskset (util-linux).  Zig compiles the C
libraries itself, so no separate C compiler is used.  Network access is
needed once, for git to fetch zroar and CRoaring.

```sh
curl -LO https://ziglang.org/download/0.16.0/zig-x86_64-linux-0.16.0.tar.xz
tar xf zig-x86_64-linux-0.16.0.tar.xz
export PATH=$PWD/zig-x86_64-linux-0.16.0:$PATH

git clone <sparsemap repository> sparsemap
cd sparsemap
bench/compare/run.sh -o ~/compare-results -c 2
```

The tarball's name and layout are as published on ziglang.org's download
page for 0.16.0; check the page for the exact file and its signature.

On a dedicated benchmark host, set the CPU frequency policy before the
run (it needs root, so run.sh only records it).  For example, on Linux:

```sh
sudo cpupower frequency-set -g performance
echo 1 | sudo tee /sys/devices/system/cpu/intel_pstate/no_turbo   # Intel
```

`run.sh` then:

1. clones zroar at commit 514fa9d (v0.2608.1) and CRoaring at tag v5.0.0
   into `<out>/deps` (or uses `--zroar DIR` / `--croaring DIR`);
2. writes `<out>/machine.txt`: the date, CPU model, CPU count, pinned
   CPU, governor, frequency range, turbo/boost state, SMT, kernel, the
   Zig and C compiler versions, the sparsemap, zroar and CRoaring
   revisions, and the implementations in the binary;
3. builds the driver (`zig build -Doptimize=ReleaseFast`) into
   `<out>/zig-out`, with the build log in `<out>/build.log`;
4. generates the datasets into `<out>/data` (gen.py, deterministic);
5. runs every dataset once per round, pinned with `taskset -c CPU`.
   Odd rounds time the implementations in build order, even rounds in
   reverse.  At least 3 rounds are required; the default is 4;
6. writes `<out>/report.md` and exits non-zero if any row's checksums
   disagreed or any dataset failed.

Options:

| option | meaning | default |
|---|---|---|
| `-o DIR` | output directory | `./compare-results-<UTC time>` |
| `-c CPU` | CPU to pin to | 2 |
| `-r N` | rounds (at least 3) | 4 |
| `-t MS` | time budget per row and implementation | 300 |
| `-q` | quick: small datasets only, one realdata set | off |
| `--zroar DIR` | zroar checkout to use | fetched |
| `--croaring DIR` | CRoaring checkout to use | fetched |
| `--no-croaring` | leave CRoaring out | included |
| `--zigsm FILE` | Zig sparsemap root file | `zig/src/sparsemap.zig` if present |
| `--no-zigsm` | leave the Zig port out (use it if the port's API has moved past `src/zigsm_adapter.zig` and the build fails) | included when found |
| `--quick-zig` | time only `zig-sm`, `c-O3native` and `c-O3native+loc`; zroar and CRoaring are neither fetched nor built, so the realdata sets are skipped | off |

To re-check the port quickly while it is being optimized:

```sh
bench/compare/run.sh --quick-zig -q -r 3 -t 50 -o /tmp/qz   # a few minutes
```

The three implementations still have to agree on every checksum.

A full run with the defaults takes a few hours.  Most of the time goes to
the plain C rows that walk chunks on every query (rank, select and set
operations without the locator on the larger sets) and to zroar on the
2^31-bit run.  `-q -t 30 -r 3` finishes in about 20 minutes.

## What is measured

Implementations (the `impl` column):

| impl | what |
|---|---|
| `c-O3native` | C sparsemap from ../../sm.c, `-O3`, compiled for the host CPU |
| `c-O3native+loc` | the same, with read-only queries through `sm_locator_build` |
| `c-O2portable` | sm.c at `-O2` for the architecture's baseline CPU (x86-64 v1 on x86) |
| `c-O2portable+loc` | the same, with the locator |
| `zig-sm` | the Zig sparsemap port (zig/), wired call by call; rows the port does not offer yet print n/a |
| `zroar` | zroar v0.2608.1, by path |
| `croaring64` | CRoaring 5.0.0 `roaring64_bitmap_t`, as a familiar reference |

The two C builds are the same source compiled twice with different
`SPARSEMAP_PREFIX` values, so both can live in one binary.  The locator
is transient: it must be rebuilt after any mutation.  The `+loc` rows
therefore run only read-only queries, and `locator_build` reports its
cost on its own.

Operations (the `op` column); `ns_per_op` is per the unit given:

| op | unit | notes |
|---|---|---|
| `build_sorted` | member | every set, from its sorted members: `sm_add_many_grow` (or `sm_add_range` for runs), `fromSortedList` + `compact`, `add_many` + `run_optimize`, the port's `add`/`addRange` |
| `build_random` | insert | a shuffled sample (up to 65,536 members) of the primary set, one insert at a time |
| `contains_rand` | query | 10^6 queries uniform over the universe (mostly misses on sparse sets) |
| `contains_hit` | query | members only: the member at rank (query mod cardinality) |
| `contains_asc` | query | the queries sorted.  C uses a cursor, CRoaring a bulk context: each library's API for in-order lookups |
| `rank` | query | members < x.  zroar: n/a |
| `select` | query | the k-th member, k = query mod cardinality.  zroar: n/a |
| `next` | query | the smallest member >= x.  zroar has only a forward iterator from the start: n/a |
| `locator_build` | build | `sm_locator_build` + `sm_locator_free` over the primary set |
| `iterate` | member | every member of every set: `sm_scan`, zroar's and CRoaring's iterators.  Skipped above 2^28 members in total |
| `cardinality` | set | C sparsemap and the port cache the count; zroar sums container headers; CRoaring walks containers |
| `union_card`, `intersection_card`, `difference_card` | pair | fused counts without a result, over successive pairs (set i, set i+1) |
| `union`, `intersection`, `difference` | pair | materialized results over the same pairs (zroar's difference is clone + `andNotInPlace`, as it has no allocating AndNot) |
| `remove` | remove | 4,096 removes (three of four are members) from a copy of the primary set; the copy and its release are not timed |
| `serialize` | set | into a preallocated buffer.  zroar's buffer is its serialized form, so this is a memcpy |
| `open_contains` | open | open one serialized set per call the way a store does per query, then answer one contains: `sm_deserialize` (validates and copies), zroar `fromBuffer(.borrow)` (version and length check only), CRoaring `portable_deserialize_safe` |
| `size_memory` | - | bytes per member in memory: `malloc_usable_size` of every block the implementation holds, for all sets |
| `size_serialized` | - | bytes per member serialized (C: wire v2 with its 16-byte header; zroar: compacted buffer; CRoaring: portable) |

Before timing, the driver checks that every map holds its set's exact
cardinality.  Each row's checksum folds every answer together with its
position in the query stream.  The serialize row's checksum is the
cardinality the serialized bytes reopen to.  Every implementation
allocates through one tallying malloc (`sm_set_allocator`,
`roaring_init_memory_hook`, and a Zig allocator over the same calls), so
in-memory bytes are measured the same way for all of them.

Timing uses `std.Io.Clock` (`.awake`).  Each row runs one untimed
verification call (the checksum), then timed calls until the budget is
spent.  If the verification call alone already took the budget, it is
the measurement.  That is the case for the slowest plain C rows, so
those are single samples; the round-to-round spread in the report shows
how far to trust them.

Datasets:

| dataset | source | pairs for set ops |
|---|---|---|
| `uniform-*`, `clustered-*`, `runs-*` | gen.py: the succinct-structure comparison's nine shapes in a 10^8 universe (byte-identical files) | the set and a derived partner (shifted by one plus every 3rd member) |
| `census1881`, `census-income`, `weather_sept_85`, `wikileaks-noquotes` | CRoaring realdata, every `.txt` one bitmap, read in name order as zroar's bench reads them | successive files |
| `census1881_srt` | CRoaring realdata, sorted variant (run-heavy) | successive files |
| `oltp` | zroar's OLTP shape: 200 Zipf-sized posting lists over 10^7 row-ids (zroar's constants, this driver's PRNG) | successive lists |
| `sparse64` | 100,000 values over [2^48, 2^64 - 1), zroar's design point | the set and one sharing half of it |
| `longruns` | one run of 2^31 + 1000 members at 2^40 | a second run starting 2^30 later |

For realdata and oltp the single-map rows use the largest bitmap of the
dataset.  `longruns` is held as ranges: C sparsemap, the port and
CRoaring build it with their range calls, while zroar, which has none,
inserts 2^31 + 1000 members one by one.

## Reading the report

`report.py RESULTS_DIR` prints one table per dataset.  Every ratio is
**impl time / c-O3native time: above 1 means slower than C sparsemap at
-O3, below 1 faster.**  Pass `--baseline zroar` (or any impl) for another
reference.  Each cell also shows the absolute median time.  `spread` is
the largest max/min over rounds among the row's implementations.  The
size table's ratio is impl bytes / baseline bytes, so above 1 means
larger.

The raw rows are `<out>/round-*/<dataset>.tsv`:

```text
dataset  op  impl  ns_per_op  bytes  checksum
```

`bytes` is the implementation's in-memory footprint for the dataset (its
serialized size on the serialize and open rows).  `n/a` marks an
operation the implementation does not offer.  For the size rows,
`ns_per_op` carries bytes per member and `checksum` the member count.

## Building or running the driver by hand

```sh
cd bench/compare
zig build -Dzroar=/path/to/zroar -Dcroaring=/path/to/CRoaring \
    -Dzigsm=../../zig/src/sparsemap.zig        # each of the three optional
zig build test                                  # the driver's unit tests
zig-out/bin/smcompare --list-impls
zig-out/bin/smcompare --time-ms 100 file:data/uniform-u100000000-d0.001.pos.bin:100000000
zig-out/bin/smcompare --op contains --impl zroar,c-O3native sparse64 longruns
```

A dataset argument is `file:<path>.pos.bin:<universe>`,
`realdata:<dir>`, `oltp`, `sparse64` or `longruns`.  `--op` and
`--impl` take comma-separated name substrings.  Without `-Dzroar`,
`-Dcroaring` or a Zig port (`-Dzigsm=none` forces it out), those
implementations are replaced by stub modules and left out of the
binary.  Checksums are compared only among the implementations that
run, so a single `--impl` checks nothing.

## Limits

- The Zig port is integrated through `src/zigsm_adapter.zig`.  The
  adapter calls only what the port declares, so the harness builds
  against a port that is still being written.  Rows whose call is
  missing print n/a.
- CRoaring's `next` creates an iterator per query, which is how its 64-bit
  API offers a successor query.  That cost is part of the row.
- One process runs every implementation, so allocator state left by one
  can affect the next.  The ABBA order makes such effects visible as
  spread; it does not remove them.
