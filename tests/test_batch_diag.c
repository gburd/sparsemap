/* SPDX-License-Identifier: MIT
 *
 * test_batch_diag.c: sm_rank_many and sm_select_many answer every query
 * in a SPARSEMAP_DIAGNOSTIC build.
 *
 * Under SPARSEMAP_DIAGNOSTIC both functions first check that their
 * queries are sorted, with a loop over the same cursor q that the
 * answer loop then continues from.  The check left q at n, so the
 * answer loop had nothing left to do and out[] was never written: every
 * diagnostic build (the CI sanitizer, valgrind and coverage jobs) saw
 * uninitialized ranks and selects.  sm_contains_many resets its cursor
 * and was not affected; it is checked here too.
 *
 * This file includes ../sm.c with SPARSEMAP_DIAGNOSTIC defined, like
 * test_desc_popcount.c includes it, so it tests the diagnostic code in
 * every build of the suite.  Each query set covers both map forms: a
 * small-set map (members below 1024) and a chunk map with a run of
 * all-ONES chunks.
 */
#define SPARSEMAP_DIAGNOSTIC 1
#include "../sm.c"

#include <stdint.h>
#include <stdio.h>
#include <string.h>

static int failures;

static void
check(bool ok, const char *what, size_t i, uint64_t got, uint64_t want)
{
	if (!ok) {
		fprintf(stderr, "FAIL %s[%zu]: got %llu want %llu\n", what, i,
		    (unsigned long long)got, (unsigned long long)want);
		failures++;
	}
}

/* Batched answers must equal the one-at-a-time answers. */
static void
check_map(sm_t *m)
{
	const uint64_t xs[6] = { 0, 3, 64, 900, 5000, UINT64_C(1) << 40 };
	const uint64_t ks[5] = { 0, 1, 2, 3, 1000000 };
	size_t ranks[6];
	uint64_t sel[5];
	bool in[6];
	size_t i;

	memset(ranks, 0xA5, sizeof(ranks));
	memset(sel, 0xA5, sizeof(sel));
	memset(in, 0xA5, sizeof(in));
	sm_rank_many(m, xs, ranks, 6);
	sm_select_many(m, ks, sel, 5);
	sm_contains_many(m, xs, in, 6);
	for (i = 0; i < 6; i++) {
		const size_t want = xs[i] == 0 ? 0 :
		    sm_rank(m, 0, xs[i] - 1, true);
		check(ranks[i] == want, "rank_many", i, ranks[i], want);
		check(in[i] == sm_contains(m, xs[i], NULL), "contains_many", i,
		    in[i], sm_contains(m, xs[i], NULL));
	}
	for (i = 0; i < 5; i++)
		check(sel[i] == sm_select(m, ks[i], true), "select_many", i,
		    sel[i], sm_select(m, ks[i], true));
}

int
main(void)
{
	sm_t *small = sm_create(1024);
	sm_t *chunks = sm_create(4096);

	sm_add(small, 3);
	sm_add(small, 70);
	sm_add(small, 900);
	check_map(small);

	sm_add(chunks, 10);
	sm_add_range(chunks, 2048, 2048 * 4);
	sm_add(chunks, UINT64_C(1) << 41);
	check_map(chunks);

	sm_free(small);
	sm_free(chunks);
	if (failures) {
		fprintf(stderr, "test_batch_diag: %d failures\n", failures);
		return (1);
	}
	printf("test_batch_diag: ok\n");
	return (0);
}
