/*
 * test_run_decompose.c: the run decomposition behind the fused
 * cardinalities, sm_equals, sm_compare, sm_hash, sm_xor, sm_overlap,
 * sm_is_subset, sm_subset_compare, sm_extract_range and the range
 * rewrites, checked against a bit-array oracle.
 *
 * Every map here is built so its words hold runs of every shape: single
 * bits, runs that start at bit 0 or end at bit 63 of a word (and so
 * continue into the next word or the next chunk), all-ones words, words
 * with up to 32 separate runs, small-set maps and long runs of all-ONES
 * chunks.  Each pair of maps is compared through every public consumer
 * of the decomposition, and two encodings of the same set (built in
 * different orders) must hash, compare and test equal.
 *
 * This is the no-rle build's copy: it has no RLE chunks, so a range is
 * stored as adjacent sparse chunks and the maps that take sm_add_range
 * get a buffer large enough for them (sm_add_range never grows a map).
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "sm.h"

#define UNIVERSE (64 * 2048)
#define WORDS (UNIVERSE / 64)

static uint64_t rng_state = UINT64_C(0x9e3779b97f4a7c15);

static uint64_t
rng(void)
{
	rng_state ^= rng_state << 13;
	rng_state ^= rng_state >> 7;
	rng_state ^= rng_state << 17;
	return (rng_state);
}

static int failures;

static void
check(int ok, const char *what, int round)
{
	if (!ok) {
		if (failures < 20)
			fprintf(stderr, "FAIL round %d: %s\n", round, what);
		failures++;
	}
}

/* Fill an oracle with one of several word shapes per word. */
static void
fill(uint64_t *bits, int shape_bias)
{
	size_t i;
	memset(bits, 0, WORDS * sizeof(*bits));
	for (i = 0; i < WORDS; i++) {
		const uint64_t r = rng();
		switch ((r + (uint64_t)shape_bias) % 9) {
		case 0:
		case 1:
			break; /* empty word */
		case 2:
			bits[i] = UINT64_MAX;
			break;
		case 3:
			bits[i] = rng() & rng(); /* scattered single bits */
			break;
		case 4:
			bits[i] = UINT64_C(0x5555555555555555) << (r & 1);
			break; /* 32 separate runs */
		case 5:
			bits[i] = UINT64_MAX << (rng() % 64); /* run to bit 63 */
			break;
		case 6:
			bits[i] = UINT64_MAX >> (rng() % 64); /* run from bit 0 */
			break;
		case 7: {
			const unsigned int lo = (unsigned int)(rng() % 64);
			const unsigned int len = 1 + (unsigned int)(rng() % (64 - lo));
			bits[i] = (len == 64 ? UINT64_MAX :
			    ((UINT64_C(1) << len) - 1)) << lo;
			break;
		}
		default:
			bits[i] = rng();
			break;
		}
	}
	/* Leave long empty stretches so maps have gaps between chunks. */
	for (i = 0; i < WORDS; i += 1 + (size_t)(rng() % 200)) {
		size_t j, n = (size_t)(rng() % 64);
		for (j = i; j < i + n && j < WORDS; j++)
			bits[j] = 0;
	}
}

static int
has(const uint64_t *bits, uint64_t i)
{
	return ((int)((bits[i / 64] >> (i % 64)) & 1));
}

/* Build a map from the oracle, ascending (order 0) or descending. */
static sm_t *
build(const uint64_t *bits, int order)
{
	sm_t *m = sm_create(1024);
	uint64_t k;
	if (order == 0) {
		for (k = 0; k < UNIVERSE; k++)
			if (has(bits, k))
				sm_add_grow(&m, k);
	} else {
		for (k = UNIVERSE; k-- > 0;)
			if (has(bits, k))
				sm_add_grow(&m, k);
	}
	return (m);
}

static uint64_t
count(const uint64_t *bits)
{
	uint64_t c = 0;
	size_t i;
	for (i = 0; i < WORDS; i++)
		c += (uint64_t)__builtin_popcountll(bits[i]);
	return (c);
}

static void
pair_round(int round, const uint64_t *a, const uint64_t *b)
{
	static uint64_t and_[WORDS], or_[WORDS], andnot_[WORDS], xor_[WORDS];
	sm_t *ma = build(a, round & 1), *mb = build(b, 0), *ma2, *mx;
	size_t i;
	uint64_t k, ca, cb, cand, cor, cdiff, cxor;
	int a_sub_b = 1, b_sub_a = 1, overlap = 0;

	for (i = 0; i < WORDS; i++) {
		and_[i] = a[i] & b[i];
		or_[i] = a[i] | b[i];
		andnot_[i] = a[i] & ~b[i];
		xor_[i] = a[i] ^ b[i];
		if (a[i] & ~b[i])
			a_sub_b = 0;
		if (b[i] & ~a[i])
			b_sub_a = 0;
		if (a[i] & b[i])
			overlap = 1;
	}
	ca = count(a);
	cb = count(b);
	cand = count(and_);
	cor = count(or_);
	cdiff = count(andnot_);
	cxor = count(xor_);

	check(sm_cardinality(ma) == ca, "cardinality a", round);
	check(sm_union_cardinality(ma, mb) == cor, "union_cardinality", round);
	check(sm_intersection_cardinality(ma, mb) == cand,
	    "intersection_cardinality", round);
	check(sm_difference_cardinality(ma, mb) == cdiff,
	    "difference_cardinality", round);
	check(sm_xor_cardinality(ma, mb) == cxor, "xor_cardinality", round);
	check(sm_overlap(ma, mb) == (overlap != 0), "overlap", round);
	check(sm_is_subset(ma, mb) == (a_sub_b != 0), "is_subset a b", round);
	check(sm_is_subset(mb, ma) == (b_sub_a != 0), "is_subset b a", round);
	check(sm_nonempty_difference(ma, mb) == (cdiff != 0),
	    "nonempty_difference", round);

	/* sm_xor and sm_extract_range return NULL for an empty result. */
	mx = sm_xor(ma, mb);
	check(mx == NULL ? cxor == 0 : sm_cardinality(mx) == cxor, "xor card",
	    round);
	for (k = 0; mx != NULL && k < UNIVERSE; k++) {
		if (sm_contains(mx, k, NULL) != (has(xor_, k) != 0)) {
			check(0, "xor member", round);
			break;
		}
	}

	/* Same set, other insertion order: equal, same hash, compare 0. */
	ma2 = build(a, (round & 1) ^ 1);
	check(sm_equals(ma, ma2), "equals across encodings", round);
	check(sm_hash(ma) == sm_hash(ma2), "hash across encodings", round);
	check(sm_compare(ma, ma2) == 0, "compare across encodings", round);
	check(sm_subset_compare(ma, ma2) == 0, "subset_compare equal", round);
	check(sm_equals(ma, mb) == (ca == cb && cand == ca), "equals a b",
	    round);
	if (cb > 0 && ca > 0) {
		const int c = sm_compare(ma, mb);
		check((c == 0) == (cxor == 0), "compare zero iff equal", round);
		check(sm_compare(mb, ma) == -c, "compare antisymmetric", round);
	}

	/* sm_extract_range over a random window, against the oracle. */
	{
		const uint64_t lo = rng() % UNIVERSE;
		const uint64_t hi = lo + rng() % (UNIVERSE - lo + 1);
		sm_t *ex = sm_extract_range(ma, lo, hi);
		uint64_t want = 0;
		for (k = lo; k < hi; k++)
			want += (uint64_t)has(a, k);
		check(ex == NULL ? want == 0 : sm_cardinality(ex) == want,
		    "extract_range", round);
		sm_free(ex);
	}

	sm_free(ma);
	sm_free(ma2);
	sm_free(mb);
	sm_free(mx);
}

int
main(void)
{
	static uint64_t a[WORDS], b[WORDS];
	int round;

	for (round = 0; round < 60; round++) {
		fill(a, round);
		if (round % 3 == 0)
			memcpy(b, a, sizeof(b)); /* equal sets */
		else
			fill(b, round * 7);
		if (round % 5 == 0) {
			/* Keep b's members inside a, so a is a superset. */
			size_t i;
			for (i = 0; i < WORDS; i++)
				b[i] &= a[i];
		}
		if (round % 7 == 0) {
			/* Near-zero sets exercise the small-set encoding. */
			memset(a + 16, 0, sizeof(a) - 16 * sizeof(a[0]));
			memset(b + 16, 0, sizeof(b) - 16 * sizeof(b[0]));
		}
		pair_round(round, a, b);
	}

	/* Small-set maps (every member below 1024) against small-set and
	 * chunk-mode maps.  fill() often clears the first 16 words, so these
	 * are filled directly. */
	for (round = 0; round < 40; round++) {
		size_t i;
		fill(b, round * 11);
		memset(a, 0, sizeof(a));
		for (i = 0; i < 16; i++) {
			const uint64_t r = rng() % 4;
			a[i] = r == 0 ? 0 : r == 1 ? UINT64_MAX :
			    r == 2 ? rng() & rng() : rng();
			if (round % 2 == 0)
				b[i] = rng();
		}
		if (round % 2 == 0)
			memset(b + 16, 0, sizeof(b) - 16 * sizeof(b[0]));
		pair_round(round, a, b);
	}

	/* Ranges against ranges and sparse windows, at random offsets (runs
	 * that start and end inside a window or a word).  64 KiB holds the
	 * whole universe as sparse chunks. */
	for (round = 0; round < 400; round++) {
		sm_t *r = sm_create(1 << 16), *t = sm_create(1 << 16);
		static uint64_t ra[WORDS], rb[WORDS];
		uint64_t k, want = 0, ca = 0, cb = 0;
		int j;
		memset(ra, 0, sizeof(ra));
		memset(rb, 0, sizeof(rb));
		for (j = 0; j < 4; j++) {
			const uint64_t lo = rng() % UNIVERSE;
			const uint64_t len = rng() % (UNIVERSE / 4);
			const uint64_t hi = lo + len > UNIVERSE ? UNIVERSE : lo + len;
			check(sm_add_range(r, lo, hi), "add_range r", round);
			for (k = lo; k < hi; k++)
				ra[k / 64] |= UINT64_C(1) << (k % 64);
		}
		for (j = 0; j < 3; j++) {
			const uint64_t lo = rng() % UNIVERSE;
			const uint64_t hi = lo + rng() % (UNIVERSE / 3);
			if (round % 2 == 0) {
				/* A run on this side too. */
				check(sm_add_range(t, lo,
				    hi > UNIVERSE ? UNIVERSE : hi), "add_range t",
				    round);
				for (k = lo; k < hi && k < UNIVERSE; k++)
					rb[k / 64] |= UINT64_C(1) << (k % 64);
			} else {
				/* Scattered bits, so windows stay sparse. */
				for (k = lo; k < hi && k < UNIVERSE; k += 1 + rng() % 9) {
					sm_add_grow(&t, k);
					rb[k / 64] |= UINT64_C(1) << (k % 64);
				}
			}
		}
		for (k = 0; k < WORDS; k++) {
			want += (uint64_t)__builtin_popcountll(ra[k] & rb[k]);
			ca += (uint64_t)__builtin_popcountll(ra[k]);
			cb += (uint64_t)__builtin_popcountll(rb[k]);
		}
		check(sm_intersection_cardinality(r, t) == want, "run inter", round);
		check(sm_intersection_cardinality(t, r) == want, "run inter rev", round);
		check(sm_union_cardinality(r, t) == ca + cb - want, "run union", round);
		check(sm_difference_cardinality(r, t) == ca - want, "run diff", round);
		check(sm_xor_cardinality(t, r) == ca + cb - 2 * want, "run xor", round);
		sm_free(r);
		sm_free(t);
	}

	/* A long run of all-ONES chunks (2^20 bits, 510 chunks) against
	 * mixed words at its edges.  Mainline runs this at 2^33 with one RLE
	 * chunk; here that would take 2^22 chunks (64 MiB). */
	{
		sm_t *r = sm_create(1 << 16), *s = sm_create(1024);
		check(sm_add_range(r, 4096, UINT64_C(1) << 20), "long add_range",
		    0);
		sm_add_grow(&s, 4095);
		sm_add_grow(&s, 4096);
		sm_add_grow(&s, (UINT64_C(1) << 20) - 1);
		sm_add_grow(&s, UINT64_C(1) << 20);
		check(sm_intersection_cardinality(r, s) == 2, "long edge inter", 0);
		check(sm_union_cardinality(r, s) ==
		    (UINT64_C(1) << 20) - 4096 + 2, "long edge union", 0);
		check(sm_difference_cardinality(s, r) == 2, "long edge diff", 0);
		check(sm_xor_cardinality(r, s) ==
		    (UINT64_C(1) << 20) - 4096 + 4 - 2 * 2, "long edge xor", 0);
		sm_free(r);
		sm_free(s);
	}

	if (failures) {
		fprintf(stderr, "%d failures\n", failures);
		return (1);
	}
	printf("test_run_decompose: ok\n");
	return (0);
}
