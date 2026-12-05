/*
 * test_split_enospc.c: sm_split either completes or leaves both maps
 * unchanged.
 *
 * sm.h promises SM_IDX_MAX with errno ENOSPC when a buffer is too small.
 * When the split point fell inside a chunk and the source had only a few
 * spare bytes, sm_split stopped part way: each member at or above the
 * split point was copied into the destination, the clear from the
 * source failed with ENOSPC (the clear reserves room up front), and
 * sm_split still returned success, so members sat in both maps.  Both
 * maps still passed sm_validate.
 *
 * This is the no-rle build's copy of the mainline test.  Here
 * sm_add_range stores a run as adjacent all-ONES sparse chunks, so the
 * run shapes below are runs of full chunks.  Every case builds a map
 * (runs, sparse windows, a mix, near the top of the universe), gives it
 * every spare size from 0 to 160 bytes and a destination of several
 * sizes, and splits at points inside runs, at window edges and at the
 * median.  The outcome must be one of: success with errno untouched and
 * the exact partition, or SM_IDX_MAX with ENOSPC and both maps holding
 * exactly what they held before.
 */
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "sm.h"

static int failures;

/* Members of m, as a sorted array (caller frees). */
static uint64_t *
members(sm_t *m, size_t *n)
{
	uint64_t *v = malloc((sm_cardinality(m) + 1) * sizeof(*v));
	size_t k = 0;
	uint64_t x = SM_IDX_MAX;
	while ((x = sm_next_member(m, x, NULL)) != SM_IDX_MAX)
		v[k++] = x;
	*n = k;
	return (v);
}

typedef struct {
	const char *name;
	uint64_t lo[3], hi[3]; /* runs [lo, hi), hi == 0 ends the list */
	uint64_t extra[4];     /* single members, 0 ends the list */
} shape_t;

static sm_t *
build(const shape_t *s, size_t spare)
{
	sm_t *m = sm_create(1 << 16);
	int i;
	for (i = 0; i < 3 && s->hi[i] != 0; i++)
		sm_add_range(m, s->lo[i], s->hi[i]);
	for (i = 0; i < 4 && s->extra[i] != 0; i++)
		sm_add_grow(&m, s->extra[i]);
	return (sm_set_data_size(m, NULL, sm_get_size(m) + spare));
}

static void
one(const shape_t *s, size_t spare, size_t ocap, uint64_t at)
{
	sm_t *m = build(s, spare), *o = sm_create(ocap);
	size_t n_before, n_after_m, n_after_o, i;
	uint64_t *before = members(m, &n_before), *am, *ao, rc, split;
	int err;

	errno = 0;
	rc = sm_split(m, at, o);
	err = errno;
	am = members(m, &n_after_m);
	ao = members(o, &n_after_o);
	if (!sm_validate(m) || !sm_validate(o)) {
		fprintf(stderr, "%s spare %zu ocap %zu at %llu: invalid map\n",
		    s->name, spare, ocap, (unsigned long long)at);
		failures++;
	} else if (rc == SM_IDX_MAX) {
		/* Failure: ENOSPC, and both maps exactly as before. */
		if (err != ENOSPC || n_after_o != 0 || n_after_m != n_before ||
		    memcmp(am, before, n_before * sizeof(*am)) != 0) {
			fprintf(stderr,
			    "%s spare %zu ocap %zu at %llu: failed but changed "
			    "(errno %d, map %zu of %zu, other %zu)\n",
			    s->name, spare, ocap, (unsigned long long)at, err,
			    n_after_m, n_before, n_after_o);
			failures++;
		}
	} else {
		/* Success: errno untouched and the exact partition at rc. */
		split = rc;
		for (i = 0; i < n_after_m && am[i] < split; i++)
			;
		if (err != 0 || i != n_after_m ||
		    n_after_m + n_after_o != n_before ||
		    memcmp(am, before, n_after_m * sizeof(*am)) != 0 ||
		    memcmp(ao, before + n_after_m, n_after_o * sizeof(*ao)) != 0 ||
		    (n_after_o > 0 && ao[0] < split)) {
			fprintf(stderr,
			    "%s spare %zu ocap %zu at %llu: bad split at %llu "
			    "(errno %d, map %zu + other %zu of %zu)\n",
			    s->name, spare, ocap, (unsigned long long)at,
			    (unsigned long long)rc, err, n_after_m, n_after_o,
			    n_before);
			failures++;
		}
	}
	free(before);
	free(am);
	free(ao);
	sm_free(m);
	sm_free(o);
}

int
main(void)
{
	const uint64_t top = UINT64_C(0xFFFFFFFFFFFFF000);
	const shape_t shapes[] = {
		{ "run", { 0 }, { 10000 }, { 0 } },
		{ "run+far", { 0 }, { 10000 }, { 20000 } },
		{ "short run", { 2048 }, { 4701 }, { 20000 } },
		{ "two runs", { 100, 9000 }, { 6000, 15000 }, { 7000 } },
		{ "sparse", { 0 }, { 0 }, { 5, 2047, 2048, 7000 } },
		{ "top run", { top }, { top + 3000 }, { 0 } },
		/* Too many chunks after the middle one for a 320-byte `other`. */
		{ "long run", { 0 }, { 40000 }, { 0 } },
	};
	/* 320 bytes holds the middle chunk sm_split reserves room for (272
	 * bytes) but not the chunks it moves after it: the case that returned
	 * ENOSPC after copying the middle chunk's members into `other`. */
	const size_t ocaps[] = { 64, 128, 320, 1024, 1 << 16 };
	size_t si, spare, oi;

	for (si = 0; si < sizeof(shapes) / sizeof(shapes[0]); si++) {
		const shape_t *s = &shapes[si];
		const uint64_t base = s->hi[0] ? s->lo[0] : s->extra[0];
		const uint64_t ats[] = { base + 1, base + 2049, base + 4097,
			base + 2048, base + 6143, SM_IDX_MAX };
		for (spare = 0; spare <= 160; spare += 8) {
			for (oi = 0; oi < sizeof(ocaps) / sizeof(ocaps[0]); oi++) {
				size_t ai;
				for (ai = 0; ai < sizeof(ats) / sizeof(ats[0]); ai++)
					one(s, spare, ocaps[oi], ats[ai]);
			}
		}
	}
	if (failures) {
		fprintf(stderr, "%d failures\n", failures);
		return (1);
	}
	printf("test_split_enospc: ok\n");
	return (0);
}
