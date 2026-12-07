#!/bin/sh
# SPDX-License-Identifier: MIT
#
# scripts/wire_corpus.sh: cross-language wire corpus check.
#
# Every available writer builds each shape in tests/wire/shapes.txt and
# writes its wire v2 stream.  Every reader then decodes every writer's
# streams, both as written and byte-swapped (as a writer of the other
# byte order emits them), and prints one description line per stream:
# the name, the cardinality and the member runs.  The lines must equal
# the shape's own description (wire_corpus.c spec); a rejected stream or
# a different member set is a failure.
#
#   c      the C library in this tree (tests/wire/wire_corpus.c).
#   zig    the Zig port in zig/ (zig/interop/src/wire_corpus.zig), when
#          zig is on PATH.  ZIG_FLAGS is passed to zig build.
#   norle  the RLE-free C library, when NO_RLE_SRC names a directory
#          holding the no-rle branch's sm.c and sm.h.  It writes no RLE
#          chunks, and as a reader it accepts no RLE chunk either, so it
#          reads only its own streams; every other reader reads them.
#          It skips the !-marked shapes as a writer.
#   rust   the Rust crate in RUST_DIR (default: rust/ in this tree, as
#          on the ports/rust branch), when that directory exists and
#          cargo is on PATH.  tests/wire/wire_corpus.rs is built as a
#          small package in WORKDIR that depends on the crate by path,
#          so the crate's tree is not touched.  It skips the !-marked
#          shapes as a writer.
#
# On the main branch this covers C and Zig (and no-rle with
# NO_RLE_SRC).  On ports/rust, run it from the repository root the same
# way and it adds the crate; to check a crate elsewhere, set RUST_DIR:
#   git archive ports/rust rust | tar -x -C /some/dir
#   RUST_DIR=/some/dir/rust scripts/wire_corpus.sh
#
# Usage: scripts/wire_corpus.sh [WORKDIR]   (default: a mktemp dir)
# Exit status 0 when every reader agrees with every stream.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SHAPES="$ROOT/tests/wire/shapes.txt"
WORK=${1:-$(mktemp -d)}
CC=${CC:-cc}
RUST_DIR=${RUST_DIR:-$ROOT/rust}
mkdir -p "$WORK"

build_c() {
	"$CC" -O2 -std=c11 -D_GNU_SOURCE -I"$1" "$ROOT/tests/wire/wire_corpus.c" \
		"$1/sm.c" -o "$2"
}

tools="c"
build_c "$ROOT" "$WORK/c"
"$WORK/c" spec "$SHAPES" > "$WORK/expect.txt"

if [ -n "${NO_RLE_SRC:-}" ]; then
	build_c "$NO_RLE_SRC" "$WORK/norle"
	tools="$tools norle"
fi

if command -v zig >/dev/null 2>&1; then
	# shellcheck disable=SC2086 # ZIG_FLAGS is a list of flags
	(cd "$ROOT/zig/interop" &&
		zig build wire-corpus --prefix "$WORK/zig-out" ${ZIG_FLAGS:-})
	ln -sf "$WORK/zig-out/bin/wire-corpus" "$WORK/zig"
	tools="$tools zig"
fi

if [ -d "$RUST_DIR" ] && command -v cargo >/dev/null 2>&1; then
	mkdir -p "$WORK/rust-pkg/src"
	cat > "$WORK/rust-pkg/Cargo.toml" <<EOF
[package]
name = "wire-corpus"
version = "0.0.0"
edition = "2021"
publish = false

[dependencies]
sparsemap = { path = "$RUST_DIR" }

[workspace]
EOF
	cp "$ROOT/tests/wire/wire_corpus.rs" "$WORK/rust-pkg/src/main.rs"
	cargo build -q --release --manifest-path "$WORK/rust-pkg/Cargo.toml" \
		--target-dir "$WORK/rust-target"
	ln -sf "$WORK/rust-target/release/wire-corpus" "$WORK/rust"
	tools="$tools rust"
fi

fail=0
for w in $tools; do
	out="$WORK/from-$w"
	mkdir -p "$out" "$out-swapped"
	case $w in
	norle) "$WORK/$w" write "$SHAPES" "$out" --no-huge ;;
	*) "$WORK/$w" write "$SHAPES" "$out" ;;
	esac
	# The spec lines of the shapes this writer wrote, in read order.
	want="$WORK/want-$w.txt"
	: > "$want"
	for f in "$out"/*.bin; do
		"$WORK/c" swap "$f" "$out-swapped/$(basename "$f")"
		grep "^$(basename "$f" .bin) card=" "$WORK/expect.txt" >> "$want"
	done
	for r in $tools; do
		if [ "$r" = norle ] && [ "$w" != norle ]; then
			continue
		fi
		for dir in "$out" "$out-swapped"; do
			got="$WORK/got-$w-$r-$(basename "$dir").txt"
			"$WORK/$r" read "$dir"/*.bin > "$got"
			if cmp -s "$want" "$got"; then
				echo "ok: writer $w, reader $r, $(basename "$dir"):" \
				    "$(wc -l < "$got" | tr -d ' ') shapes"
			else
				echo "MISMATCH: writer $w, reader $r, $(basename "$dir")"
				diff "$want" "$got" | cut -c1-160 | head -6
				fail=1
			fi
		done
	done
done
exit "$fail"
