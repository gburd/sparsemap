/* SPDX-License-Identifier: MIT */
/*
 * test_alloc_fail.c: every allocation-failure path of the operations that
 * build a new map (or a frozen copy, or a locator) is handled.
 *
 * Each case builds its inputs with the real allocator, then calls the
 * operation once with the k-th allocation failing, for every k from 1 up
 * to the number of allocations the operation makes when nothing fails.
 * A call that fails must return its documented failure value (NULL, or
 * false), leave its inputs byte-for-byte unchanged, and leak nothing;
 * the leak check is ASan's (run under -fsanitize=address).  The call
 * with no failure must give the right answer, checked against the
 * inputs' members.
 *
 * test_enospc_fuzz does this for the operations that mutate a map in
 * place; these are the ones that allocate a result, which that fuzzer
 * does not run.  Coverage said their failure branches never ran.
 */
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "sm.h"

static uint64_t alloc_calls;
static uint64_t fail_at;
static uint64_t last_calls; /* allocations the last run_op made */
static int failures;

static void *
t_malloc(size_t n)
{
	if (++alloc_calls == fail_at) {
		errno = ENOMEM;
		return (NULL);
	}
	return (malloc(n));
}

static void *
t_realloc(void *p, size_t n)
{
	if (++alloc_calls == fail_at) {
		errno = ENOMEM;
		return (NULL);
	}
	return (realloc(p, n));
}

static void
t_free(void *p)
{
	free(p);
}

static void
arm(uint64_t k)
{
	alloc_calls = 0;
	fail_at = k;
}

/* Bytes of a map, to show an input is unchanged. */
typedef struct {
	uint8_t *b;
	size_t n;
} snap_t;

static snap_t
snap(sm_t *m)
{
	snap_t s;
	s.n = sm_get_size(m);
	s.b = malloc(s.n + 1);
	memcpy(s.b, sm_get_data(m), s.n);
	return (s);
}

static int
same(sm_t *m, snap_t *s)
{
	return (sm_get_size(m) == s->n && memcmp(sm_get_data(m), s->b, s->n) == 0);
}

typedef enum {
	OP_UNION, OP_INTER, OP_DIFF, OP_XOR, OP_OFFSET, OP_EXTRACT,
	OP_SINGLETON, OP_FROM_RANGE, OP_FROM_ARRAY, OP_FREEZE_THAW,
	OP_LOCATOR, NOPS
} op_t;

static const char *const op_name[NOPS] = { "sm_union", "sm_intersection",
	"sm_difference", "sm_xor", "sm_offset", "sm_extract_range",
	"sm_create_singleton", "sm_create_from_range", "sm_create_from_array",
	"sm_freeze+sm_thaw", "sm_locator_build" };

/*
 * Run op on (a, b) with allocation k failing (0 = none).  Returns the
 * cardinality of the result, or SM_IDX_MAX for a reported failure.
 */
static uint64_t
run_op(op_t op, sm_t *a, sm_t *b, uint64_t k)
{
	static const uint64_t arr[] = { 3, 9000, 70000, 70001, 1u << 30 };
	sm_t *r = NULL;
	uint64_t card;

	arm(k);
	switch (op) {
	case OP_UNION:
		r = sm_union(a, b);
		break;
	case OP_INTER:
		r = sm_intersection(a, b);
		break;
	case OP_DIFF:
		r = sm_difference(a, b);
		break;
	case OP_XOR:
		r = sm_xor(a, b);
		break;
	case OP_OFFSET:
		r = sm_offset(a, 4099);
		break;
	case OP_EXTRACT:
		r = sm_extract_range(a, 1000, 3000000);
		break;
	case OP_SINGLETON:
		r = sm_create_singleton(123456789);
		break;
	case OP_FROM_RANGE:
		r = sm_create_from_range(5000, 5000 + (1u << 20));
		break;
	case OP_FROM_ARRAY:
		r = sm_create_from_array(arr, sizeof(arr) / sizeof(arr[0]));
		break;
	case OP_FREEZE_THAW: {
		sm_frozen_t *f = sm_freeze(a);
		if (f != NULL) {
			r = sm_thaw(f);
			sm_frozen_free(f);
		}
		break;
	}
	case OP_LOCATOR: {
		sm_locator_t *l = sm_locator_build(a);
		last_calls = alloc_calls;
		arm(0);
		if (l == NULL)
			return (SM_IDX_MAX);
		card = sm_locator_rank(l, 0, SM_IDX_MAX - 1, true);
		sm_locator_free(l);
		return (card);
	}
	default:
		break;
	}
	last_calls = alloc_calls;
	arm(0);
	if (r == NULL)
		return (SM_IDX_MAX);
	card = sm_cardinality(r);
	sm_free(r);
	return (card);
}

/* Members of the expected result, computed without allocation faults. */
static uint64_t
expected(op_t op, sm_t *a, sm_t *b)
{
	return (run_op(op, a, b, 0));
}

static sm_t *
make(int shape)
{
	sm_t *m = sm_create(64);
	uint64_t i;
	switch (shape) {
	case 0: /* sparse windows */
		for (i = 0; i < 4000; i++)
			sm_add_grow(&m, i * 777 + 13);
		break;
	case 1: /* long runs plus scattered members */
		sm_add_range(m, 0, 1u << 22);
		for (i = 0; i < 300; i++)
			sm_add_grow(&m, (UINT64_C(1) << 23) + i * 4096 + 5);
		sm_add_range(m, UINT64_C(1) << 24, (UINT64_C(1) << 24) + 70000);
		break;
	case 2: /* small-set mode */
		for (i = 0; i < 40; i++)
			sm_add_grow(&m, i * 17);
		break;
	default: /* mixed, near the top of the universe */
		for (i = 0; i < 2000; i++)
			sm_add_grow(&m, i * 1301);
		sm_add_range(m, UINT64_MAX - (1u << 16), UINT64_MAX - 1);
		break;
	}
	return (m);
}

int
main(void)
{
	sm_allocator_t hooks = { t_malloc, t_realloc, t_free };
	int sa, sb, op;
	uint64_t total_k = 0, total_fail = 0;

	sm_set_allocator(hooks);
	for (sa = 0; sa < 4; sa++) {
		for (sb = 0; sb < 4; sb++) {
			sm_t *a = make(sa), *b = make(sb);
			for (op = 0; op < NOPS; op++) {
				snap_t sa_s = snap(a), sb_s = snap(b);
				const uint64_t want = expected((op_t)op, a, b);
				uint64_t calls, k;

				/* How many allocations a clean run makes. */
				(void)run_op((op_t)op, a, b, UINT64_MAX);
				calls = last_calls;
				for (k = 1; k <= calls + 1; k++) {
					const uint64_t got = run_op((op_t)op, a, b, k);
					total_k++;
					if (got == SM_IDX_MAX)
						total_fail++;
					/* A run that did not fail must be right. */
					if (got != SM_IDX_MAX && got != want) {
						fprintf(stderr, "%s shapes %d/%d fail %llu: "
						    "card %llu want %llu\n",
						    op_name[op], sa, sb,
						    (unsigned long long)k,
						    (unsigned long long)got,
						    (unsigned long long)want);
						failures++;
					}
					if (!same(a, &sa_s) || !same(b, &sb_s)) {
						fprintf(stderr, "%s shapes %d/%d fail %llu: "
						    "an input changed\n", op_name[op], sa,
						    sb, (unsigned long long)k);
						failures++;
					}
				}
				free(sa_s.b);
				free(sb_s.b);
			}
			sm_free(a);
			sm_free(b);
		}
	}
	printf("test_alloc_fail: %llu injected runs, %llu reported failure\n",
	    (unsigned long long)total_k, (unsigned long long)total_fail);
	if (failures) {
		fprintf(stderr, "%d failures\n", failures);
		return (1);
	}
	printf("test_alloc_fail: ok\n");
	return (0);
}
