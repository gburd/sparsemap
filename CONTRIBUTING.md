# Contributing to sparsemap

Thanks for your interest.  Sparsemap is a small library with a
narrow scope; contributions are welcome but tend to be deliberate.

## Scope

Sparsemap is a compressed bitmap library targeting embedded use
cases (PostgreSQL extensions, undo logs, posting trees, bloom
builders).  Contributions that fit:

- Bug fixes with regression tests
- Performance work backed by reproducible benchmarks
  (`tests/soak.c` is the comparison harness)
- Portability fixes (new architectures, new compilers)
- API additions that close concrete gaps in the consumer-facing
  surface
- Documentation improvements

Contributions that probably don't fit:

- Speculative features without a downstream consumer asking for
  them
- Wire-format changes (the format is stable since v1.0; changes
  go through a major version bump and have to justify the cost
  to every existing consumer)
- SIMD work without measured-bottleneck profile data (see the
  README's "Future work: SIMD" section)
- Cosmetic refactors that don't change behavior

If you're not sure, open an issue first and describe what you want
to do.  A short conversation up front saves everyone time.

## Building and testing

```
nix develop --command bash -c 'meson setup builddir && ninja -C builddir && meson test -C builddir'
```

Without Nix:

```
meson setup builddir
ninja -C builddir
meson test -C builddir
```

Required tools: meson ≥ 0.61, ninja, a C99 compiler (gcc or clang).

## Sanitizers

Every patch must pass under both ASan and UBSan:

```
meson setup builddir-asan -Db_sanitize=address
ninja -C builddir-asan
meson test -C builddir-asan

meson setup builddir-ubsan -Db_sanitize=undefined
ninja -C builddir-ubsan
meson test -C builddir-ubsan
```

CI runs both on every push.  Patches that fail either are returned.

## Coverage

```
./scripts/measure_coverage.sh builddir-coverage
```

Set `FUZZ_CORPUS_DESERIALIZE` and `FUZZ_CORPUS_OPS` to campaign
corpus directories to count them too, and run
`scripts/unreached_errors.py coverage/coverage.info sm.c` for the
error branches nothing reaches.

We aim for ≥ 80% line and ≥ 80% branch coverage.  New code without
tests is unwelcome; new code without branch coverage is unwelcome.

## Fuzzing

Two libFuzzer targets live in `tests/fuzz/`: `fuzz_deserialize`
(untrusted bytes through `sm_deserialize`, `sm_open_copy` and
`sm_open`; every reader must agree on what they accept) and `fuzz_ops`
(operation programs against two maps and an interval-set oracle).  They
need clang:

```
CC=clang meson setup builddir-fuzz -Dfuzz=enabled
ninja -C builddir-fuzz
mkdir -p work
./builddir-fuzz/tests/fuzz/fuzz_deserialize work tests/fuzz-corpus \
    tests/fuzz/corpus/deserialize -max_total_time=600
./builddir-fuzz/tests/fuzz/fuzz_ops work tests/fuzz/corpus/ops \
    -max_total_time=600
```

Fuzz into a scratch directory (`work` above), never into the
checked-in seeds.  The meson suite replays the seeds with any compiler
(`fuzz_deserialize_replay`, `fuzz_ops_replay`).  Patches that touch
`sm_open`, `sm_deserialize`, a chunk-codec parsing path or a mutating
operation should run the matching target for at least 10 minutes
locally before submission.

## Cross-implementation checks

`scripts/wire_corpus.sh` has the C library, the Zig port (when `zig`
is on PATH), the RLE-free library (`NO_RLE_SRC=<dir with its sm.c>`)
and the Rust crate (`RUST_DIR=<rust dir>`, default `rust/` on the
ports/rust branch) each write every shape in `tests/wire/shapes.txt`
and read every other's streams.  `zig build diff -- --seed N --seconds
S` in `zig/interop` runs the Zig/C differential soak.  CI runs both on
every push and longer versions nightly.

## Code style

- C99.  Use `-Wall -Wextra -Wpedantic` without warnings.
- Functions ≤ 100 lines, cyclomatic complexity ≤ 8.
- Public symbols are `sm_*` (functions) and `SM_*` (macros).
- Internal helpers are `__sm_*`.  Static where possible.
- The type `sm_t` stays — do not rename.
- 2-space indentation, no tabs in C source.
- One commit per logical change.  Imperative-mood subject line
  ≤ 72 chars.  No "WIP" or "fix typo" commits in the history of
  a submitted patch.

## Submitting

1. Fork on Codeberg.  GitHub is a mirror; PRs there are
   accepted but Codeberg is primary.
2. Create a feature branch off `main`.  Name it
   `fix/short-description` or `feat/short-description`.
3. Run the full test matrix locally (regular + ASan + UBSan +
   coverage).
4. Open a pull request against `main`.  Describe what the change
   does and why.  Reference any issue.
5. Be patient.  This is a single-maintainer project.

## Vulnerability reports

See `SECURITY.md` for the process.  Don't open public issues for
security problems.

## Never commit build directories or core dumps

A build directory is as sensitive as a core dump, and both can leak
secrets:

- Meson records `meson-logs/testlog.json` in every build directory,
  and that file captures the **full environment of every test** --
  including any token exported into your shell (e.g.
  `CARGO_REGISTRY_TOKEN`).  Never `git add` a `builddir*/`, `build*/`,
  `cov*/`, or coverage directory.  `.gitignore` covers the standard
  names; if you use a different one, add it there first.
- The kernel's `core_pattern` may drop `core.PID` files into the
  working tree when a test binary crashes, and a core dump contains the
  process's entire memory and environment.  Run tests with `ulimit -c
  0` so crashes can't write cores, and never commit a `core`,
  `core.*`, or `vgcore.*` file.  If one appears, delete it.

If you ever discover a committed core dump or build directory, treat
any secret that could have been in your environment as compromised and
rotate it.

## Copyright

The library is MIT-licensed.  By submitting a patch you affirm
that you have the right to do so under MIT.  No CLA.
