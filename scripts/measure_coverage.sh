#!/bin/sh
# SPDX-License-Identifier: MIT
#
# scripts/measure_coverage.sh -- run the test suite under gcov, then
# emit an lcov HTML report under coverage/.
#
# Usage: scripts/measure_coverage.sh [BUILDDIR [OUTDIR]]
#
# BUILDDIR defaults to "builddir-coverage" so we don't clobber a
# normal builddir.  The directory is reconfigured (or created) with
# coverage enabled, the test suite is run, and lcov produces
# OUTDIR/index.html (OUTDIR defaults to coverage/).
#
# FUZZ_CORPUS_DESERIALIZE and FUZZ_CORPUS_OPS, when set, name corpus
# directories (e.g. a libFuzzer campaign's) that are replayed through
# tests/fuzz/fuzz_*_replay after the suite, so the report counts them.
set -eu

BUILDDIR="${1:-builddir-coverage}"
OUTDIR="${2:-coverage}"

if ! command -v lcov >/dev/null 2>&1; then
    printf 'measure_coverage: lcov not found; install lcov first\n' >&2
    exit 1
fi

if [ ! -d "$BUILDDIR" ]; then
    meson setup "$BUILDDIR" -Db_coverage=true -Ddiagnostic=true
else
    meson setup --reconfigure "$BUILDDIR" -Db_coverage=true -Ddiagnostic=true
fi

ninja -C "$BUILDDIR"

# Run all tests, but don't fail the script on a single test failure --
# we still want the coverage report.  CI's regular build job is the
# pass/fail gate.
#
# gcov instrumentation slows the heavy suites (test_coverage, hegel)
# past their normal timeouts; a timed-out test is SIGTERMed before it
# can flush .gcda, so its coverage silently vanishes from the report
# (that alone moved the measured branch rate by ~17 points).  Give
# every test a generous multiplier here.
meson test -C "$BUILDDIR" --print-errorlogs --timeout-multiplier 10 || true

if [ -n "${FUZZ_CORPUS_DESERIALIZE:-}" ]; then
    "$BUILDDIR/tests/fuzz/fuzz_deserialize_replay" "$FUZZ_CORPUS_DESERIALIZE" || true
fi
if [ -n "${FUZZ_CORPUS_OPS:-}" ]; then
    "$BUILDDIR/tests/fuzz/fuzz_ops_replay" "$FUZZ_CORPUS_OPS" || true
fi

# Capture coverage data and produce HTML.  Use geninfo directly (lcov
# --capture's filter handling silently dropped sparsemap.c when the
# .gcda lived under tests/test_main.p/.._src_sparsemap.c.gcda due to
# a path-resolution quirk).
mkdir -p "$OUTDIR"
geninfo -o "$OUTDIR/coverage.info" \
        --rc lcov_branch_coverage=1 \
        --ignore-errors source \
        "$BUILDDIR" 2>/dev/null

# Strip system / test / generated paths from the report -- we only
# care about the library implementation.
lcov --extract "$OUTDIR/coverage.info" '*sm.c' \
     --output-file "$OUTDIR/coverage.info" \
     --rc lcov_branch_coverage=1 2>/dev/null

genhtml "$OUTDIR/coverage.info" \
        --output-directory "$OUTDIR" \
        --branch-coverage \
        --title "sparsemap coverage" 2>/dev/null

printf '\ncoverage report at %s/index.html\n' "$OUTDIR"

# Print a summary line for CI logs.
lcov --summary "$OUTDIR/coverage.info" --rc lcov_branch_coverage=1 2>&1 | grep -E 'lines|functions|branches' || true
