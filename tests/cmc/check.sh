#!/bin/sh
# check.sh: run every chunk_core model at the bounds README.md states.
#
#   sh check.sh BINARY [WORKERS] [quick]
#
# Prints one line per run (model, cfg, verdict, distinct states, depth,
# seconds) and a total; exits 1 if any run is not a pass.  "quick" runs
# the subset the mutation check uses.
set -eu

bin=$1
workers=${2:-8}
mode=${3:-full}
nrun=0
nbad=0
states=0

# The invariants and the action property of each model; the witnesses
# are added only where the bound can reach them (see the calls).
inv_chunk=Canonical,Helpers,Contains,Rank,Select,Scan,WordSelect
inv_chunk=$inv_chunk,ExpandEncode
inv_chunk=$inv_chunk,ValidIffAgree,SetUnset
inv_rle=RleHelpers,RleQueries,ValidIffAgree,SomeValid,SomeInvalid

run() {
	model=$1
	cfg=$2
	props=$3
	rc=0
	out=$("$bin" --model "$model" --cfg "$cfg" --bfs --inv "$props" \
	    --workers "$workers" 2>&1) || rc=$?
	distinct=$(printf '%s\n' "$out" |
	    sed -n 's/.* \([0-9][0-9]*\) distinct states found.*/\1/p')
	depth=$(printf '%s\n' "$out" |
	    sed -n 's/^The depth of the complete state graph search is \([0-9]*\).*/\1/p')
	secs=$(printf '%s\n' "$out" | sed -n 's/^Finished in \([0-9.]*\)s.*/\1/p')
	case $rc in
	0) verdict=pass ;;
	1) verdict=VIOLATION ;;
	2) verdict=INCOMPLETE ;;
	*) verdict=ERROR ;;
	esac
	printf '%-5s %-34s %-10s %9s %3s %7s\n' "$model" "$cfg" "$verdict" \
	    "${distinct:-?}" "${depth:-?}" "${secs:-?}"
	nrun=$((nrun + 1))
	states=$((states + ${distinct:-0}))
	if [ "$rc" -ne 0 ]; then
		nbad=$((nbad + 1))
		printf '%s\n' "$out" | grep -E 'violated|^  ' | head -12
	fi
}

# The RLE descriptor: every capacity and length pair from the boundary
# set, at index 0 and at the top of the universe.
run rle top=0 "$inv_rle"
run rle top=1 "$inv_rle"

# Every flag pattern over an 8-slot window (4^8, or 4^7 * 3 where the
# window holds slot 31, which may not be NONE) with one MIXED payload,
# for each window and each fill of the other 24 slots.
#
# The witnesses SomeValid and SomeBadShape must be reached wherever the
# bound allows, so ValidIffAgree is tested on both sides.  Two bounds
# cannot reach one: with ZEROS outside a window below slot 24, no data
# slot can sit past the capacity (that needs highest + 1 + NONE count
# > 32); with NONE outside a window from slot 16 up, no chunk is valid
# (24 or more NONE flags leave at most 8 slots of capacity).
for base in 0 8 16 24; do
	for rest in 0 1 2 3; do
		[ "$mode" = quick ] && [ "$base" -ne 0 ] && [ "$base" -ne 24 ] &&
		    continue
		wit=SomeValid,SomeBadShape
		[ "$rest" -eq 0 ] && [ "$base" -lt 24 ] && wit=SomeValid
		[ "$rest" -eq 3 ] && [ "$base" -ge 16 ] && wit=SomeBadShape
		run chunk "slots=8,vals=4,ops=0,base=$base,rest=$rest" \
		    "$inv_chunk,$wit"
	done
done
run chunk "slots=8,vals=4,ops=0,base=24,rest=0,top=1" \
    "$inv_chunk,SomeValid,SomeBadShape"

# Every payload of the alphabet and every SET/UNSET result over a
# 3-slot window at the bottom, the middle and the top of the chunk.  SET
# widens the capacity, so a valid chunk is always reachable; a bad shape
# is not with ZEROS outside a window below slot 29.
for base in 0 15 29; do
	for rest in 0 1 2 3; do
		[ "$mode" = quick ] && [ "$rest" -ne 0 ] && [ "$rest" -ne 3 ] &&
		    continue
		wit=SomeValid,SomeBadShape
		[ "$rest" -eq 0 ] && [ "$base" -lt 29 ] && wit=SomeValid
		run chunk "slots=3,vals=8,ops=2,base=$base,rest=$rest" \
		    "$inv_chunk,$wit"
	done
done

# MIXED payloads of 0 and ~0, which no writer produces: sm_validate
# must reject them unless every reader agrees (degen=1 adds the two
# words to ASSIGN), over 3-slot windows at the bottom and the top.
for base in 0 29; do
	for rest in 0 1 3; do
		[ "$mode" = quick ] && [ "$rest" -ne 0 ] && continue
		wit=SomeValid,SomeBadShape
		[ "$rest" -eq 0 ] && [ "$base" -lt 29 ] && wit=SomeValid
		run chunk "slots=3,vals=4,ops=2,degen=1,base=$base,rest=$rest" \
		    "$inv_chunk,$wit"
	done
done

# Every single-slot variation over all 32 slots, each fill, both
# placements of the chunk.  At the top of the universe with ONES outside
# the window, slot 31 holds bit 2^64 - 1 (SM_IDX_MAX), which rule (g)
# rejects, so no valid chunk is reachable unless the window is slot 31.
if [ "$mode" != quick ]; then
	for base in $(seq 0 31); do
		for rest in 0 1 2 3; do
			for top in 0 1; do
				wit=,SomeValid
				[ "$top" -eq 1 ] && [ "$rest" -eq 1 ] &&
				    [ "$base" -lt 31 ] && wit=
				run chunk \
				    "slots=1,vals=8,ops=2,base=$base,rest=$rest,top=$top" \
				    "$inv_chunk$wit"
			done
		done
	done
fi

printf 'runs %d, failed %d, distinct states %d\n' "$nrun" "$nbad" "$states"
[ "$nbad" -eq 0 ]
