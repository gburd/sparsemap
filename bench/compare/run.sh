#!/usr/bin/env bash
# run.sh - run the sparsemap comparison end to end, unattended.
#
# Needs: zig 0.16.0 on PATH (the ziglang.org tarball is enough: zig
# compiles the C libraries itself), python3, git and taskset (util-linux).
# gcc is only recorded in machine.txt if present.  Fetches zroar and
# CRoaring at pinned commits unless given checkouts, generates the
# datasets, builds one ReleaseFast driver, then runs every dataset in ABBA
# rounds pinned to one CPU and renders report.md.
#
# Usage: bench/compare/run.sh [options]
#   -o DIR        output directory (default ./compare-results-<UTC time>)
#   -c CPU        CPU to pin to (default 2)
#   -r ROUNDS     rounds, at least 3 (default 4: forward, reverse, ...)
#   -t MS         per-row, per-implementation budget in ms (default 300)
#   -q            quick: small datasets only, 1 realdata set (smoke test)
#   --quick-zig   only the Zig port and the C library (c-O3native and its
#                 locator variant), datasets as chosen by -q or not;
#                 zroar and CRoaring are neither fetched nor built, so
#                 the realdata sets (which come with CRoaring) are skipped
#   --zroar DIR   use this zroar checkout instead of fetching
#   --croaring DIR  use this CRoaring checkout instead of fetching
#   --zigsm FILE  the Zig sparsemap root file (default: <repo>/zig/src/sparsemap.zig
#                 if present, else skipped)
#   --no-croaring leave CRoaring out
#   --no-zigsm    leave the Zig port out (if its API no longer matches
#                 src/zigsm_adapter.zig, the build fails without this)
#
# Results: DIR/machine.txt, DIR/round-<r>-<fwd|rev>/<dataset>.tsv,
# DIR/report.md, DIR/build.log.  Exit status is non-zero if any
# implementation disagreed with another on any row (see report.md).
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)

ZROAR_URL=https://github.com/manishrjain/zroar
ZROAR_REV=514fa9d771b06c26b36a534295482791c042b36b # v0.2608.1
CROARING_URL=https://github.com/RoaringBitmap/CRoaring
CROARING_REF=v5.0.0

out="compare-results-$(date -u +%Y%m%dT%H%M%SZ)"
cpu=2
rounds=4
time_ms=300
quick=0
zroar=""
croaring=""
use_croaring=1
zigsm=""
use_zigsm=1
quick_zig=0
while [ $# -gt 0 ]; do
  case "$1" in
  -o)
    out=$2
    shift 2
    ;;
  -c)
    cpu=$2
    shift 2
    ;;
  -r)
    rounds=$2
    shift 2
    ;;
  -t)
    time_ms=$2
    shift 2
    ;;
  -q)
    quick=1
    shift
    ;;
  --zroar)
    zroar=$2
    shift 2
    ;;
  --croaring)
    croaring=$2
    shift 2
    ;;
  --zigsm)
    zigsm=$2
    shift 2
    ;;
  --no-croaring)
    use_croaring=0
    shift
    ;;
  --no-zigsm)
    use_zigsm=0
    shift
    ;;
  --quick-zig)
    quick_zig=1
    use_croaring=0
    shift
    ;;
  -h | --help)
    sed -n '2,30p' "$0"
    exit 0
    ;;
  *)
    echo "run.sh: unknown option $1" >&2
    exit 2
    ;;
  esac
done
if [ "$rounds" -lt 3 ]; then
  echo "run.sh: -r must be at least 3" >&2
  exit 2
fi

for tool in zig python3 git taskset; do
  command -v "$tool" >/dev/null || {
    echo "run.sh: $tool not on PATH" >&2
    exit 2
  }
done
zig_version=$(zig version)
case "$zig_version" in
0.16.*) ;;
*)
  echo "run.sh: need zig 0.16, have $zig_version" >&2
  exit 2
  ;;
esac

mkdir -p "$out"
out=$(cd "$out" && pwd)
deps="$out/deps"
mkdir -p "$deps"
ulimit -c 0

# Third-party sources, pinned.
if [ "$quick_zig" = 1 ]; then
  zroar=""
elif [ -z "$zroar" ]; then
  zroar="$deps/zroar"
  if [ ! -d "$zroar/.git" ]; then
    git clone --quiet "$ZROAR_URL" "$zroar"
  fi
  git -C "$zroar" checkout --quiet "$ZROAR_REV"
fi
if [ "$use_croaring" = 1 ] && [ -z "$croaring" ]; then
  croaring="$deps/CRoaring"
  if [ ! -d "$croaring/.git" ]; then
    git clone --quiet --depth 1 --branch "$CROARING_REF" "$CROARING_URL" "$croaring"
  fi
fi
if [ "$use_zigsm" = 0 ]; then
  zigsm=""
elif [ -z "$zigsm" ] && [ -f "$repo/zig/src/sparsemap.zig" ]; then
  zigsm="$repo/zig/src/sparsemap.zig"
fi

# The machine, recorded before anything runs.
{
  echo "date_utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "cpu_model: $(sed -n 's/^model name[[:space:]]*: //p' /proc/cpuinfo | head -1)"
  echo "nproc: $(nproc)"
  echo "pinned_cpu: $cpu"
  freq="/sys/devices/system/cpu/cpu$cpu/cpufreq"
  echo "governor: $(cat "$freq/scaling_governor" 2>/dev/null || echo unknown)"
  echo "freq_khz_min_max: $(cat "$freq/scaling_min_freq" 2>/dev/null || echo '?')" \
    "$(cat "$freq/scaling_max_freq" 2>/dev/null || echo '?')"
  echo "boost_no_turbo: $(cat /sys/devices/system/cpu/intel_pstate/no_turbo 2>/dev/null || cat /sys/devices/system/cpu/cpufreq/boost 2>/dev/null || echo unknown)"
  echo "smt: $(cat /sys/devices/system/cpu/smt/active 2>/dev/null || echo unknown)"
  echo "kernel: $(uname -sr)"
  echo "zig: $zig_version"
  echo "cc (zig cc): $(zig cc --version 2>/dev/null | head -1)"
  echo "gcc: $(gcc --version 2>/dev/null | head -1 || echo none)"
  echo "python3: $(python3 --version 2>&1)"
  echo "sparsemap: $(git -C "$repo" describe --always --dirty 2>/dev/null || echo unknown)"
  echo "zroar: $(git -C "${zroar:-/nonexistent}" rev-parse --short HEAD 2>/dev/null || echo "${zroar:-absent}")"
  if [ "$use_croaring" = 1 ]; then
    echo "croaring: $(sed -n 's/.*ROARING_VERSION "\(.*\)".*/\1/p' "$croaring/include/roaring/roaring_version.h")"
  fi
  echo "zigsm: ${zigsm:-absent}"
  echo "rounds: $rounds  budget_ms: $time_ms  quick: $quick  quick_zig: $quick_zig"
} >"$out/machine.txt"
cat "$out/machine.txt"

# One ReleaseFast driver with every implementation linked in (zroar,
# CRoaring or the port only when present and wanted).
build_args=(-Doptimize=ReleaseFast)
if [ -n "$zroar" ]; then
  build_args+=("-Dzroar=$zroar")
fi
if [ "$use_croaring" = 1 ]; then
  build_args+=("-Dcroaring=$croaring")
fi
if [ -n "$zigsm" ]; then
  build_args+=("-Dzigsm=$zigsm")
else
  build_args+=("-Dzigsm=none")
fi
(cd "$here" && zig build "${build_args[@]}" \
  --cache-dir "$out/zig-cache" --prefix "$out/zig-out" >"$out/build.log" 2>&1) || {
  cat "$out/build.log" >&2
  exit 1
}
bin="$out/zig-out/bin/smcompare"
"$bin" --list-impls | sed 's/^/impl: /' | tee -a "$out/machine.txt"

# Datasets.
data="$out/data"
if [ ! -f "$data/manifest.txt" ]; then
  if [ "$quick" = 1 ]; then
    python3 "$here/gen.py" "$data" --quick >/dev/null
  else
    python3 "$here/gen.py" "$data" >/dev/null
  fi
fi
specs=()
while read -r name universe _n; do
  specs+=("file:$data/$name.pos.bin:$universe")
done <"$data/manifest.txt"
if [ "$use_croaring" = 1 ]; then
  rd="$croaring/benchmarks/realdata"
  if [ "$quick" = 1 ]; then
    sets=(census1881)
  else
    sets=(census1881 census-income weather_sept_85 wikileaks-noquotes census1881_srt)
  fi
  for s in "${sets[@]}"; do specs+=("realdata:$rd/$s"); done
fi
specs+=(sparse64 longruns)
[ "$quick" = 1 ] || specs+=(oltp)

# --quick-zig times only the port and C -O3 (plain and +loc); the driver's
# --impl takes a comma-separated list of name substrings.
impl_flag=()
if [ "$quick_zig" = 1 ]; then
  if [ -z "$zigsm" ]; then
    echo "run.sh: --quick-zig needs the Zig port (--zigsm FILE or zig/src/sparsemap.zig)" >&2
    exit 2
  fi
  impl_flag=(--impl "zig-sm,c-O3native")
fi

# ABBA rounds: odd rounds time the implementations in build order, even
# rounds in reverse, so a position effect shows up as round-to-round
# spread instead of a bias.
status=0
for r in $(seq 1 "$rounds"); do
  if [ $((r % 2)) = 1 ]; then
    dir=fwd
    flag=()
  else
    dir=rev
    flag=(--reverse)
  fi
  rdir="$out/round-$r-$dir"
  mkdir -p "$rdir"
  for spec in "${specs[@]}"; do
    name=$(basename "${spec#*:}")
    name=${name%%:*}
    name=${name%.pos.bin}
    echo "round $r/$rounds ($dir) $name $(date -u +%T)"
    if ! taskset -c "$cpu" "$bin" --time-ms "$time_ms" "${flag[@]}" "${impl_flag[@]}" "$spec" \
      >"$rdir/$name.tsv" 2>"$rdir/$name.err"; then
      echo "run.sh: $name failed in round $r; see $rdir/$name.err" >&2
      status=1
    fi
  done
done

python3 "$here/report.py" "$out" >"$out/report.md" || status=1
echo "report: $out/report.md"
exit $status
