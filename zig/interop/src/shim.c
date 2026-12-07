/* SPDX-License-Identifier: MIT */
/*
 * Shims for the sm.h functions that take a bool argument.
 *
 * Zig 0.16.0 passes a bool argument of an extern function as an LLVM i1
 * with no zero-extension, so in ReleaseSafe and ReleaseFast the register
 * can carry garbage above bit 0, and a C callee compiled by clang (which
 * tests the whole register) then reads true for false about half the
 * time.  Passing an int and converting here sidesteps that.
 */
#include <sm.h>

size_t
smx_rank(sm_t *map, uint64_t lo, uint64_t hi, int value)
{
	return (sm_rank(map, lo, hi, value != 0));
}

uint64_t
smx_select(sm_t *map, uint64_t n, int value)
{
	return (sm_select(map, n, value != 0));
}

uint64_t
smx_span(sm_t *map, uint64_t start, size_t len, int value)
{
	return (sm_span(map, start, len, value != 0));
}
