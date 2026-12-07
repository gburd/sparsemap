/* SPDX-License-Identifier: MIT */
/*
 * test_reader_agree.c: every reader agrees on every buffer that
 * sm_deserialize (and so sm_validate) accepts.
 *
 * The stream generator builds wire v2 bodies directly from random
 * descriptors: every flag value in every slot, random payload words
 * (including the all-zero and all-one words the writer never stores),
 * RLE descriptors with random capacity and length, random gaps between
 * chunks, chunk starts near 2^64, small-set bodies at and past their
 * limits, and bit flips of real sm_serialize output.  For every body
 * sm_deserialize accepts, an independent reference reader in this file
 * decodes the members straight from the bytes (slot s bit b of a sparse
 * chunk is start + s * 64 + b, an RLE chunk is [start, start + length),
 * small-set word i bit b is i * 64 + b), and each library reader must
 * give the same answer.
 *
 * SM_FUZZ_STEPS sets the number of generated bodies (default a few
 * seconds' worth) and SM_FUZZ_SEED the seed.
 */
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "sm.h"

#define HDR        16    /* wire header bytes */
#define MAX_BODY   4096  /* largest generated body */
#define MAX_CHUNKS 600   /* chunks the reference records */
#define MAX_RUNS   40000 /* runs the reference records */
#define MAX_PROBES 320

/* An inclusive run of members [lo, hi]; inclusive so 2^64 - 1 fits. */
typedef struct {
	uint64_t lo;
	uint64_t hi;
} run_t;

static uint64_t rng_state;

static uint64_t
rng(void)
{
	uint64_t z;

	rng_state += UINT64_C(0x9e3779b97f4a7c15);
	z = rng_state;
	z = (z ^ (z >> 30)) * UINT64_C(0xbf58476d1ce4e5b9);
	z = (z ^ (z >> 27)) * UINT64_C(0x94d049bb133111eb);
	return (z ^ (z >> 31));
}

static void
put(uint8_t *p, uint64_t w)
{
	memcpy(p, &w, sizeof(w));
}

static uint64_t
get(const uint8_t *p)
{
	uint64_t w;

	memcpy(&w, p, sizeof(w));
	return (w);
}

/* ------------------------------------------------------------------
 * The reference reader
 * ------------------------------------------------------------------ */

static run_t ref_runs[MAX_RUNS];
static uint64_t ref_cum[MAX_RUNS + 1]; /* members in runs [0, i) */
static size_t ref_n;
static uint64_t ref_starts[MAX_CHUNKS];
static size_t ref_nstarts;
static int ref_wrapped; /* a member past 2^64 - 1 */

static void
ref_add(uint64_t lo, uint64_t len)
{
	if (len == 0)
		return;
	if (lo + (len - 1) < lo) {
		ref_wrapped = 1;
		return;
	}
	if (ref_n > 0 && ref_runs[ref_n - 1].hi != UINT64_MAX &&
	    ref_runs[ref_n - 1].hi + 1 == lo) {
		ref_runs[ref_n - 1].hi = lo + (len - 1);
		return;
	}
	if (ref_n < MAX_RUNS) {
		ref_runs[ref_n].lo = lo;
		ref_runs[ref_n].hi = lo + (len - 1);
		ref_n++;
	}
}

/* Every set bit of payload word w, whose bit 0 is member base. */
static void
ref_add_word(uint64_t base, uint64_t w)
{
	unsigned b = 0;

	while (b < 64) {
		unsigned e;
		if (((w >> b) & 1) == 0) {
			b++;
			continue;
		}
		e = b;
		while (e < 64 && ((w >> e) & 1) != 0)
			e++;
		ref_add(base + b, e - b);
		b = e;
	}
}

static int
run_cmp(const void *a, const void *b)
{
	const run_t *x = a;
	const run_t *y = b;

	return (x->lo < y->lo ? -1 : x->lo > y->lo ? 1 : 0);
}

/*
 * Decode body b of n bytes into ref_runs.  Returns 1 when the bytes
 * parse as a whole stream, 0 when they do not (truncated chunk, bytes
 * left over).  Sets *overlap when two runs share a member.
 */
static int
ref_decode(const uint8_t *b, size_t n, int *overlap)
{
	uint64_t w0;
	uint64_t i;
	size_t off;

	ref_n = 0;
	ref_nstarts = 0;
	ref_wrapped = 0;
	*overlap = 0;
	if (n < 8)
		return (0);
	w0 = get(b);
	if ((w0 >> 63) != 0) {
		const uint64_t nwords = w0 & UINT64_C(0xffffffff);
		if (nwords > (n - 8) / 8 || 8 + nwords * 8 != n)
			return (0);
		for (i = 0; i < nwords; i++)
			ref_add_word(i * 64, get(b + 8 + i * 8));
	} else {
		off = 8;
		for (i = 0; i < w0; i++) {
			uint64_t start, desc;
			if (n - off < 16)
				return (0);
			start = get(b + off);
			desc = get(b + off + 8);
			off += 16;
			if (ref_nstarts < MAX_CHUNKS)
				ref_starts[ref_nstarts++] = start;
			if ((desc >> 62) == 1) {
				ref_add(start, desc & UINT64_C(0x7fffffff));
			} else {
				unsigned s;
				for (s = 0; s < 32; s++) {
					const unsigned f =
					    (unsigned)(desc >> (2 * s)) & 3u;
					if (f == 3) {
						ref_add(start + s * 64, 64);
					} else if (f == 2) {
						if (n - off < 8)
							return (0);
						ref_add_word(start + s * 64,
						    get(b + off));
						off += 8;
					}
				}
			}
		}
		if (off != n)
			return (0);
	}
	/* The library keeps chunks ascending; sort so an accepted stream
	 * that is not still has a well-defined member set to compare. */
	qsort(ref_runs, ref_n, sizeof(run_t), run_cmp);
	ref_cum[0] = 0;
	for (i = 0; i < ref_n; i++) {
		if (i > 0 && ref_runs[i].lo <= ref_runs[i - 1].hi)
			*overlap = 1;
		ref_cum[i + 1] = ref_cum[i] +
		    (ref_runs[i].hi - ref_runs[i].lo + 1);
	}
	return (1);
}

/* Index of the last run with lo <= x, or -1. */
static long
ref_find(uint64_t x)
{
	long lo = 0, hi = (long)ref_n - 1, ans = -1;

	while (lo <= hi) {
		const long mid = lo + (hi - lo) / 2;
		if (ref_runs[mid].lo <= x) {
			ans = mid;
			lo = mid + 1;
		} else {
			hi = mid - 1;
		}
	}
	return (ans);
}

static int
ref_contains(uint64_t x)
{
	const long j = ref_find(x);

	return (j >= 0 && x <= ref_runs[j].hi);
}

/* Members <= x. */
static uint64_t
ref_le(uint64_t x)
{
	const long j = ref_find(x);

	if (j < 0)
		return (0);
	if (x >= ref_runs[j].hi)
		return (ref_cum[j + 1]);
	return (ref_cum[j] + (x - ref_runs[j].lo + 1));
}

/* Members in the inclusive range [x, y]. */
static uint64_t
ref_rank(uint64_t x, uint64_t y)
{
	if (x > y)
		return (0);
	return (ref_le(y) - (x == 0 ? 0 : ref_le(x - 1)));
}

/* ------------------------------------------------------------------
 * Failure reporting
 * ------------------------------------------------------------------ */

static int failures;
static uint64_t cur_step;
static int cur_mode;
static const uint8_t *cur_body;
static size_t cur_n;
static uint64_t checks;

static void
fail(const char *what, uint64_t at, uint64_t got, uint64_t want)
{
	size_t i;

	failures++;
	if (failures > 8)
		return;
	fprintf(stderr,
	    "FAIL step %" PRIu64 " mode %d %s at %" PRIu64 " (0x%" PRIx64
	    "): got %" PRIu64 " want %" PRIu64 "\n",
	    cur_step, cur_mode, what, at, at, got, want);
	fprintf(stderr, "  body (%zu bytes, u64 words):", cur_n);
	for (i = 0; i + 8 <= cur_n && i < 34 * 8; i += 8)
		fprintf(stderr, " %016" PRIx64, get(cur_body + i));
	fprintf(stderr, "\n");
}

#define EXPECT(what, at, got, want)                                       \
	do {                                                              \
		const uint64_t g_ = (uint64_t)(got);                      \
		const uint64_t w_ = (uint64_t)(want);                     \
		checks++;                                                 \
		if (g_ != w_)                                             \
			fail((what), (at), g_, w_);                       \
	} while (0)

/* ------------------------------------------------------------------
 * The readers under test
 * ------------------------------------------------------------------ */

static uint64_t probes[MAX_PROBES];
static size_t nprobes;

static void
probe(uint64_t x)
{
	if (nprobes < MAX_PROBES)
		probes[nprobes++] = x;
}

static int
u64_cmp(const void *a, const void *b)
{
	const uint64_t x = *(const uint64_t *)a;
	const uint64_t y = *(const uint64_t *)b;

	return (x < y ? -1 : x > y ? 1 : 0);
}

/* Interesting indices: run edges, chunk edges, and random points. */
static void
make_probes(void)
{
	size_t i, j;

	nprobes = 0;
	probe(0);
	probe(1);
	probe(SM_IDX_MAX - 1);
	probe(SM_IDX_MAX);
	for (i = 0; i < ref_nstarts && i < 16; i++) {
		const uint64_t s = ref_starts[i];
		probe(s - 1);
		probe(s);
		probe(s + 63);
		probe(s + 64);
		probe(s + 2047);
		probe(s + 2048);
		probe(s + (rng() % 2048));
	}
	for (i = 0; i < ref_n && nprobes + 8 < MAX_PROBES - 16; i++) {
		j = ref_n <= 24 ? i : (size_t)(rng() % ref_n);
		probe(ref_runs[j].lo - 1);
		probe(ref_runs[j].lo);
		probe(ref_runs[j].hi);
		probe(ref_runs[j].hi + 1);
		probe(ref_runs[j].lo +
		    rng() % (ref_runs[j].hi - ref_runs[j].lo + 1));
		if (i >= 24)
			break;
	}
	while (nprobes < MAX_PROBES - 8)
		probe(rng() >> (rng() % 64));
	qsort(probes, nprobes, sizeof(uint64_t), u64_cmp);
}

static void
check_readers(sm_t *m)
{
	const uint64_t card = ref_cum[ref_n];
	size_t i;

	make_probes();
	for (i = 0; i < nprobes; i++)
		EXPECT("contains", probes[i], sm_contains(m, probes[i], NULL),
		    ref_contains(probes[i]));
	EXPECT("cardinality", 0, sm_cardinality(m), card);
	for (i = 0; i < 48; i++) {
		uint64_t x = probes[rng() % nprobes];
		uint64_t y = probes[rng() % nprobes];
		uint64_t set, width;
		if (x > y) {
			const uint64_t t = x;
			x = y;
			y = t;
		}
		set = ref_rank(x, y);
		width = (y - x == UINT64_MAX) ? UINT64_MAX : y - x + 1;
		EXPECT("rank1", x, sm_rank(m, x, y, true), set);
		EXPECT("rank0", x, sm_rank(m, x, y, false), width - set);
	}
	EXPECT("rank1 all", 0, sm_rank(m, 0, SM_IDX_MAX - 1, true), card);
}

/* ------------------------------------------------------------------
 * The stream generator
 * ------------------------------------------------------------------ */

/* A payload word: sparse, dense, or one of the extremes. */
static uint64_t
gen_word(void)
{
	switch (rng() % 8) {
	case 0:
		return (0);
	case 1:
		return (UINT64_MAX);
	case 2:
		return (UINT64_C(1) << (rng() % 64));
	case 3:
		return (rng() | rng());
	case 4:
		return (~(UINT64_C(1) << (rng() % 64)));
	default:
		return (rng() & rng());
	}
}

static uint64_t
gen_rle_capacity(void)
{
	switch (rng() % 9) {
	case 0:
		return (2048);
	case 1:
		return (2048 * (1 + rng() % 8));
	case 2:
		return (1 + rng() % 4096);
	case 3:
		return (rng() % UINT64_C(0x80000000));
	case 4:
		return (UINT64_C(0x7FFFF800));
	case 5:
		return (UINT64_C(0x7FFFFFFF));
	case 6:
		return (0);
	case 7:
		return (64 * (1 + rng() % 32));
	default:
		return (2048 * (1 + rng() % 8) + 1 + rng() % 2047);
	}
}

static uint64_t
gen_rle_length(uint64_t cap)
{
	switch (rng() % 7) {
	case 0:
		return (cap);
	case 1:
		return (0);
	case 2:
		return (cap + 1);
	case 3:
		return (1 + rng() % 64);
	case 4:
		return (cap > 2048 ? cap - rng() % 2048 : cap);
	default:
		return (rng() % (cap + 1));
	}
}

/* One chunk at start: an RLE or a sparse descriptor with payloads.
 * Returns the bytes written and the span the chunk claims. */
static size_t
gen_chunk(uint8_t *p, uint64_t start, uint64_t *span)
{
	uint64_t desc = 0;
	size_t off = 16;
	unsigned s;

	put(p, start);
	if (rng() % 3 == 0) {
		const uint64_t cap = gen_rle_capacity() & UINT64_C(0x7fffffff);
		const uint64_t len = gen_rle_length(cap) &
		    UINT64_C(0x7fffffff);
		desc = UINT64_C(0x4000000000000000) | (cap << 31) | len;
		put(p + 8, desc);
		*span = cap;
		return (off);
	}
	for (s = 0; s < 32; s++) {
		const uint64_t r = rng() % 20;
		const uint64_t f = r < 6 ? 0 : r < 11 ? 3 : r < 17 ? 2 : 1;
		desc |= f << (2 * s);
	}
	put(p + 8, desc);
	*span = 2048;
	if ((desc >> 62) == 1)
		return (off); /* slot 31 NONE: the word reads as RLE */
	for (s = 0; s < 32; s++) {
		if (((desc >> (2 * s)) & 3) == 2) {
			put(p + off, gen_word());
			off += 8;
		}
	}
	return (off);
}

static uint64_t
gen_first_start(void)
{
	switch (rng() % 5) {
	case 0:
	case 1:
		return ((rng() % 8) * 2048);
	case 2:
		return (UINT64_C(0) - (1 + rng() % 8) * 2048);
	case 3:
		return (UINT64_C(0) - (UINT64_C(1) << (31 + rng() % 4)));
	default:
		return (rng() & ~UINT64_C(2047));
	}
}

/* A chunk-mode body of random descriptors. */
static size_t
gen_chunks(uint8_t *b)
{
	const unsigned nchunks = (unsigned)(rng() % 6);
	uint64_t start = gen_first_start();
	uint64_t count = nchunks;
	size_t off = 8;
	unsigned c;

	for (c = 0; c < nchunks; c++) {
		uint64_t span;
		uint64_t s = start;
		if (rng() % 32 == 0)
			s += 1 + rng() % 2047; /* unaligned */
		off += gen_chunk(b + off, s, &span);
		/* Next start: past the span, rounded to a chunk, plus a
		 * gap; now and then inside the span. */
		span = (span + 2047) & ~UINT64_C(2047);
		if (span == 0)
			span = 2048;
		if (rng() % 16 == 0)
			span = 2048 * (rng() % 2);
		start = s + span + 2048 * (rng() % 4 == 0 ? rng() % 5 : 0);
		start &= ~UINT64_C(2047);
	}
	if (rng() % 32 == 0)
		count += (rng() % 2) ? 1 : UINT64_MAX;
	put(b, count);
	return (off);
}

/* A small-set body: header word plus up to SM_SMALL_MAX_WORDS + 1
 * words, sometimes with junk in the unused header bits or a zero
 * trailing word. */
static size_t
gen_small(uint8_t *b)
{
	const uint64_t nwords = rng() % 18;
	uint64_t h = (UINT64_C(1) << 63) | nwords;
	uint64_t i;

	if (rng() % 16 == 0)
		h |= (rng() & UINT64_C(0x7fffffff)) << 32;
	put(b, h);
	for (i = 0; i < nwords; i++)
		put(b + 8 + i * 8, gen_word());
	if (rng() % 3 != 0 && nwords > 0 && get(b + nwords * 8) == 0)
		put(b + nwords * 8, 1 + (rng() >> 1));
	return (8 + nwords * 8);
}

/* Real writer output with 0 to 3 bits flipped. */
static size_t
gen_flip(uint8_t *b)
{
	static uint8_t wire[HDR + MAX_BODY];
	sm_t *m = sm_create(MAX_BODY - 64);
	const uint64_t base = rng() % 4 == 0 ?
	    UINT64_C(0) - (UINT64_C(1) << (12 + rng() % 24)) :
	    (rng() % 2 ? 0 : rng() & ~UINT64_C(2047));
	const uint64_t window = UINT64_C(1) << (6 + rng() % 16);
	const unsigned nops = (unsigned)(1 + rng() % 40);
	unsigned i, nflip;
	size_t n;

	if (m == NULL)
		return (0);
	for (i = 0; i < nops; i++) {
		const uint64_t x = base + rng() % window;
		const uint64_t r = rng() % 8;
		if (x >= SM_IDX_MAX)
			continue;
		if (r < 4) {
			(void)sm_add(m, x);
		} else if (r < 6) {
			const uint64_t len = 1 + rng() % (window / 2 + 1);
			if (x + len > x)
				(void)sm_add_range(m, x, x + len);
		} else {
			(void)sm_remove(m, x);
		}
	}
	n = sm_serialize(m, wire, sizeof(wire));
	sm_free(m);
	if (n <= HDR)
		return (0);
	n -= HDR;
	memcpy(b, wire + HDR, n);
	nflip = (unsigned)(rng() % 4);
	for (i = 0; i < nflip; i++) {
		const size_t bit = (size_t)(rng() % (n * 8));
		b[bit / 8] ^= (uint8_t)(1u << (bit % 8));
	}
	return (n);
}

int
main(void)
{
	static uint8_t wire[HDR + MAX_BODY];
	static uint64_t accepted[4], generated[4];
	uint64_t steps = 60000;
	const char *e;
	sm_t *empty;
	uint64_t step;

	rng_state = UINT64_C(0x5eed5eed5eed5eed);
	if ((e = getenv("SM_FUZZ_STEPS")) != NULL)
		steps = strtoull(e, NULL, 0);
	if ((e = getenv("SM_FUZZ_SEED")) != NULL)
		rng_state = strtoull(e, NULL, 0);
	printf("test_reader_agree: seed 0x%" PRIx64 " steps %" PRIu64 "\n",
	    rng_state, steps);

	/* The header this host's writer emits: magic, version, flags. */
	empty = sm_create(64);
	if (empty == NULL || sm_serialize(empty, wire, sizeof(wire)) == 0) {
		fprintf(stderr, "cannot serialize an empty map\n");
		return (1);
	}
	sm_free(empty);

	for (step = 0; step < steps; step++) {
		uint8_t *body = wire + HDR;
		size_t n;
		int overlap, parsed;
		sm_t *m;

		cur_step = step;
		cur_mode = (int)(rng() % 4);
		memset(body, 0, MAX_BODY);
		if (cur_mode <= 1)
			n = gen_chunks(body);
		else if (cur_mode == 2)
			n = gen_small(body);
		else
			n = gen_flip(body);
		if (n == 0)
			continue;
		generated[cur_mode]++;
		cur_body = body;
		cur_n = n;
		m = sm_deserialize(wire, HDR + n);
		if (m == NULL)
			continue;
		accepted[cur_mode]++;
		parsed = ref_decode(body, n, &overlap);
		if (!parsed || overlap || ref_wrapped || ref_n == MAX_RUNS) {
			fail("accepted a body the reference rejects", 0,
			    (uint64_t)parsed, 1);
			sm_free(m);
			continue;
		}
		check_readers(m);
		sm_free(m);
	}
	printf("test_reader_agree: generated %" PRIu64 "/%" PRIu64 "/%" PRIu64
	       "/%" PRIu64 " accepted %" PRIu64 "/%" PRIu64 "/%" PRIu64
	       "/%" PRIu64 " (chunks, chunks, small, flip), %" PRIu64
	       " checks\n",
	    generated[0], generated[1], generated[2], generated[3],
	    accepted[0], accepted[1], accepted[2], accepted[3], checks);
	if (failures) {
		fprintf(stderr, "test_reader_agree: %d failures\n", failures);
		return (1);
	}
	printf("test_reader_agree: ok\n");
	return (0);
}
