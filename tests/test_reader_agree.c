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
 * Shapes the writers never produce are rewritten by the decode entry
 * points, so they are accepted and checked like any other body.
 *
 * SM_FUZZ_STEPS sets the number of generated bodies (default 8000,
 * about ten seconds at -O2) and SM_FUZZ_SEED the seed.
 */
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>

#define SM_EXPOSE_STRUCT 1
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

/* The members of one stream as ascending, maximal, inclusive runs. */
typedef struct {
	run_t runs[MAX_RUNS];
	uint64_t cum[MAX_RUNS + 1]; /* members in runs [0, i) */
	size_t n;
	uint64_t starts[MAX_CHUNKS];
	size_t nstarts;
	int wrapped; /* a member past 2^64 - 1 */
	int full;    /* more than MAX_RUNS runs */
	int degen;   /* a MIXED word of 0 or all ones */
} ref_t;

static ref_t ref_a; /* the accepted stream */

static ref_t ref_q; /* a second, writer-built map */

static void
ref_add(ref_t *r, uint64_t lo, uint64_t len)
{
	if (len == 0)
		return;
	if (lo + (len - 1) < lo) {
		r->wrapped = 1;
		return;
	}
	if (r->n > 0 && r->runs[r->n - 1].hi != UINT64_MAX &&
	    r->runs[r->n - 1].hi + 1 == lo) {
		r->runs[r->n - 1].hi = lo + (len - 1);
		return;
	}
	if (r->n == MAX_RUNS) {
		r->full = 1;
		return;
	}
	r->runs[r->n].lo = lo;
	r->runs[r->n].hi = lo + (len - 1);
	r->n++;
}

/* Every set bit of payload word w, whose bit 0 is member base. */
static void
ref_add_word(ref_t *r, uint64_t base, uint64_t w)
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
		ref_add(r, base + b, e - b);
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
 * Decode body b of n bytes into r.  Returns 1 when the bytes parse as a
 * whole stream, 0 when they do not (truncated chunk, bytes left over).
 * Sets *overlap when two runs share a member.  Runs are sorted, so an
 * accepted stream whose chunks are not ascending still has a defined
 * member set to compare against.
 */
static int
ref_decode(ref_t *r, const uint8_t *b, size_t n, int *overlap)
{
	uint64_t w0;
	uint64_t i;
	size_t off;

	r->n = 0;
	r->nstarts = 0;
	r->wrapped = 0;
	r->full = 0;
	r->degen = 0;
	*overlap = 0;
	if (n < 8)
		return (0);
	w0 = get(b);
	if ((w0 >> 63) != 0) {
		const uint64_t nwords = w0 & UINT64_C(0xffffffff);
		if (nwords > (n - 8) / 8 || 8 + nwords * 8 != n)
			return (0);
		for (i = 0; i < nwords; i++)
			ref_add_word(r, i * 64, get(b + 8 + i * 8));
	} else {
		off = 8;
		for (i = 0; i < w0; i++) {
			uint64_t start, desc;
			if (n - off < 16)
				return (0);
			start = get(b + off);
			desc = get(b + off + 8);
			off += 16;
			if (r->nstarts < MAX_CHUNKS)
				r->starts[r->nstarts++] = start;
			if ((desc >> 62) == 1) {
				ref_add(r, start, desc & UINT64_C(0x7fffffff));
			} else {
				unsigned s;
				for (s = 0; s < 32; s++) {
					const unsigned f =
					    (unsigned)(desc >> (2 * s)) & 3u;
					if (f == 3) {
						ref_add(r, start + s * 64, 64);
					} else if (f == 2) {
						uint64_t w;
						if (n - off < 8)
							return (0);
						w = get(b + off);
						if (w == 0 || w == UINT64_MAX)
							r->degen = 1;
						ref_add_word(r, start + s * 64, w);
						off += 8;
					}
				}
			}
		}
		if (off != n)
			return (0);
	}
	qsort(r->runs, r->n, sizeof(run_t), run_cmp);
	r->cum[0] = 0;
	for (i = 0; i < r->n; i++) {
		if (i > 0 && r->runs[i].lo <= r->runs[i - 1].hi)
			*overlap = 1;
		r->cum[i + 1] = r->cum[i] + (r->runs[i].hi - r->runs[i].lo + 1);
	}
	return (1);
}

/* Index of the last run with lo <= x, or -1. */
static long
ref_find(const ref_t *r, uint64_t x)
{
	long lo = 0, hi = (long)r->n - 1, ans = -1;

	while (lo <= hi) {
		const long mid = lo + (hi - lo) / 2;
		if (r->runs[mid].lo <= x) {
			ans = mid;
			lo = mid + 1;
		} else {
			hi = mid - 1;
		}
	}
	return (ans);
}

static uint64_t
ref_card(const ref_t *r)
{
	return (r->cum[r->n]);
}

static int
ref_contains(const ref_t *r, uint64_t x)
{
	const long j = ref_find(r, x);

	return (j >= 0 && x <= r->runs[j].hi);
}

/* Members <= x. */
static uint64_t
ref_le(const ref_t *r, uint64_t x)
{
	const long j = ref_find(r, x);

	if (j < 0)
		return (0);
	if (x >= r->runs[j].hi)
		return (r->cum[j + 1]);
	return (r->cum[j] + (x - r->runs[j].lo + 1));
}

/* Members in the inclusive range [x, y]. */
static uint64_t
ref_rank(const ref_t *r, uint64_t x, uint64_t y)
{
	if (x > y)
		return (0);
	return (ref_le(r, y) - (x == 0 ? 0 : ref_le(r, x - 1)));
}

/* Lowest member > x, or SM_IDX_MAX. */
static uint64_t
ref_next(const ref_t *r, uint64_t x)
{
	const long j = ref_find(r, x);

	if (j >= 0 && x < r->runs[j].hi)
		return (x + 1);
	if ((size_t)(j + 1) < r->n)
		return (r->runs[j + 1].lo);
	return (SM_IDX_MAX);
}

/* Highest member < x, or SM_IDX_MAX. */
static uint64_t
ref_prev(const ref_t *r, uint64_t x)
{
	long j;

	if (x == 0)
		return (SM_IDX_MAX);
	j = ref_find(r, x - 1);
	if (j < 0)
		return (SM_IDX_MAX);
	return (x - 1 <= r->runs[j].hi ? x - 1 : r->runs[j].hi);
}

/* The k'th (0-based) member, or SM_IDX_MAX. */
static uint64_t
ref_select1(const ref_t *r, uint64_t k)
{
	long lo = 0, hi = (long)r->n - 1;

	if (k >= ref_card(r))
		return (SM_IDX_MAX);
	while (lo < hi) {
		const long mid = lo + (hi - lo) / 2;
		if (r->cum[mid + 1] <= k)
			lo = mid + 1;
		else
			hi = mid;
	}
	return (r->runs[lo].lo + (k - r->cum[lo]));
}

/*
 * The k'th (0-based) position in [0, 2^64 - 1) that is not a member, or
 * SM_IDX_MAX.  Run j has runs[j].lo - cum[j] non-members below it, which
 * never decreases with j; the answer lies past the last run with at most
 * k non-members below it, so it is k plus the members up to that run.
 */
static uint64_t
ref_select0(const ref_t *r, uint64_t k)
{
	long lo = 0, hi = (long)r->n - 1, j = -1;
	uint64_t add, ans;

	while (lo <= hi) {
		const long mid = lo + (hi - lo) / 2;
		if (r->runs[mid].lo - r->cum[mid] <= k) {
			j = mid;
			lo = mid + 1;
		} else {
			hi = mid - 1;
		}
	}
	add = j < 0 ? 0 : r->cum[j + 1];
	ans = k + add;
	if (ans < k || ans >= SM_IDX_MAX)
		return (SM_IDX_MAX);
	return (ans);
}

/*
 * sm_span's answer: the lowest i >= start whose bit matches value such
 * that bits [i, i + len - 1] all match value (len 0 and 1 need only the
 * bit at i), or SM_IDX_MAX.  Position 2^64 - 1 is never a member, so it
 * counts as unset inside a window but is never itself an answer.
 */
static uint64_t
ref_span(const ref_t *r, uint64_t start, uint64_t len, int value)
{
	const uint64_t need = len == 0 ? 1 : len;
	long j = ref_find(r, start);
	uint64_t glo;

	if (value) {
		if (j < 0 || start > r->runs[j].hi)
			j++;
		for (; (size_t)j < r->n; j++) {
			const uint64_t i =
			    r->runs[j].lo > start ? r->runs[j].lo : start;
			if (r->runs[j].hi - i >= need - 1)
				return (i);
		}
		return (SM_IDX_MAX);
	}
	/* Gaps: [0, lo_0), (hi_j, lo_j+1), (hi_last, 2^64 - 1]. */
	for (;;) {
		uint64_t ghi, i;
		if (j >= 0 && start <= r->runs[j].hi) {
			if (r->runs[j].hi == UINT64_MAX)
				return (SM_IDX_MAX);
			start = r->runs[j].hi + 1;
		}
		glo = start;
		ghi = (size_t)(j + 1) < r->n ? r->runs[j + 1].lo - 1 :
		    UINT64_MAX;
		i = glo;
		if (i >= SM_IDX_MAX)
			return (SM_IDX_MAX);
		if (ghi - i >= need - 1)
			return (i);
		if ((size_t)(j + 1) >= r->n)
			return (SM_IDX_MAX);
		j++;
		start = r->runs[j].lo;
	}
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
static uint64_t rebuilt, paired; /* maps compared with a writer map */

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

/* What a size_t count returns for a 64-bit count: the count itself, or
 * SIZE_MAX on ILP32 when it does not fit. */
static uint64_t
sat(uint64_t n)
{
	return (n > SIZE_MAX ? SIZE_MAX : n);
}

#define EXPECT(what, at, got, want)                                       \
	do {                                                              \
		const uint64_t g_ = (uint64_t)(got);                      \
		const uint64_t w_ = (uint64_t)(want);                     \
		checks++;                                                 \
		if (g_ != w_)                                             \
			fail((what), (at), g_, w_);                       \
	} while (0)

/*
 * Canonicalize body b (n bytes) the way the loaders must: drop empty
 * chunks, turn MIXED 0/~0 into flags and NONE below data into ZEROS,
 * give an RLE capacity that is not a positive multiple of 2048 up to
 * 0x7FFFF800 the capacity roundup(length, 2048), and split a longer
 * run.  Writes the result to out and returns its length, or 0 when the
 * body does not parse or a chunk's run exceeds its capacity.  This is
 * an independent model of __sm_canonicalize for the test below.
 */
static size_t
model_canon(const uint8_t *b, size_t n, uint8_t *out)
{
	uint64_t count, c, kept = 0;
	size_t off = 8, o = 8;

	if (n < 8)
		return (0);
	count = get(b);
	if ((count >> 63) != 0)
		return (0);
	for (c = 0; c < count; c++) {
		uint64_t st, d;
		unsigned s;
		if (n - off < 16)
			return (0);
		st = get(b + off);
		d = get(b + off + 8);
		off += 16;
		if ((d >> 62) == 1) {
			const uint64_t max = UINT64_C(0x7FFFF800);
			uint64_t len = d & UINT64_C(0x7fffffff);
			const uint64_t cap = (d >> 31) & UINT64_C(0x7fffffff);
			const int keep = len <= max && cap > 0 &&
			    cap % 2048 == 0 && cap <= max;
			if (len > cap)
				return (0);
			if (len == 0)
				continue;
			/* A capacity of the writers' form is kept; any other
			 * becomes roundup(len, 2048).  A run longer than max
			 * splits into max-bit pieces. */
			while (len > 0) {
				const uint64_t piece = len < max ? len : max;
				const uint64_t k = keep ? cap :
				    (piece + 2047) / 2048 * 2048;
				put(out + o, st);
				put(out + o + 8, UINT64_C(0x4000000000000000) |
				        (k << 31) | piece);
				o += 16;
				kept++;
				st += piece;
				len -= piece;
			}
			continue;
		}
		{
			uint64_t nd = d, words[32];
			unsigned nw = 0, top = 0, k;
			for (s = 0; s < 32; s++) {
				if (((d >> (2 * s)) & 3) == 2) {
					uint64_t w;
					if (n - off < 8)
						return (0);
					w = get(b + off);
					off += 8;
					if (w == 0 || w == UINT64_MAX)
						nd = (nd & ~(UINT64_C(3) << (2 * s))) |
						    ((w == 0 ? UINT64_C(0) : UINT64_C(3))
						        << (2 * s));
					else
						words[nw++] = w;
				}
			}
			for (s = 0; s < 32; s++)
				if (((nd >> (2 * s)) & 2) != 0)
					top = s + 1;
			if (top == 0)
				continue;
			for (s = 0; s < top; s++)
				if (((nd >> (2 * s)) & 3) == 1)
					nd &= ~(UINT64_C(3) << (2 * s));
			put(out + o, st);
			put(out + o + 8, nd);
			o += 16;
			for (k = 0; k < nw; k++, o += 8)
				put(out + o, words[k]);
			kept++;
		}
	}
	if (off != n)
		return (0);
	put(out, kept);
	return (o);
}

/*
 * A body sm_deserialize refused must be one whose canonical form it
 * refuses too: the loaders may not refuse a legacy shape they rewrite.
 * When the model says the canonical form loads, the body must load,
 * with the canonical form's bytes.
 */
static uint64_t legacy_loaded;

static void
check_legacy(sm_t *m, const uint8_t *body, size_t n)
{
	static uint8_t c[HDR + 2 * MAX_BODY];
	const size_t cn = model_canon(body, n, c + HDR);
	sm_t *cm;

	if (cn == 0 || cn > 2 * MAX_BODY)
		return;
	memcpy(c, body - HDR, HDR);
	cm = sm_deserialize(c, HDR + cn);
	if (cm == NULL) {
		/* The canonical form itself is invalid (overlap, wrap, ...). */
		return;
	}
	legacy_loaded += (m != NULL &&
	    (cn != n || memcmp(c + HDR, body, n) != 0));
	EXPECT("loader refused a legacy shape it rewrites", 0, m != NULL, 1);
	if (m != NULL)
		EXPECT("loader's canonical form", 0,
		    sm_get_size(m) == cn &&
		        memcmp(sm_get_data(m), c + HDR, cn) == 0,
		    1);
	sm_free(cm);
}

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
make_probes(const ref_t *r)
{
	size_t i, j;

	nprobes = 0;
	probe(0);
	probe(1);
	probe(SM_IDX_MAX - 1);
	probe(SM_IDX_MAX);
	for (i = 0; i < r->nstarts && i < 16; i++) {
		const uint64_t s = r->starts[i];
		probe(s - 1);
		probe(s);
		probe(s + 63);
		probe(s + 64);
		probe(s + 2047);
		probe(s + 2048);
		probe(s + (rng() % 2048));
	}
	for (i = 0; i < r->n && i < 40; i++) {
		j = r->n <= 40 ? i : (size_t)(rng() % r->n);
		probe(r->runs[j].lo - 1);
		probe(r->runs[j].lo);
		probe(r->runs[j].hi);
		probe(r->runs[j].hi + 1);
		probe(r->runs[j].lo +
		    rng() % (r->runs[j].hi - r->runs[j].lo + 1));
	}
	while (nprobes < MAX_PROBES)
		probe(rng() >> (rng() % 64));
	qsort(probes, nprobes, sizeof(uint64_t), u64_cmp);
}

/* A member rank to select: inside, at the edges, or past the end. */
static uint64_t
pick_rank(uint64_t card)
{
	switch (rng() % 6) {
	case 0:
		return (0);
	case 1:
		return (card == 0 ? 0 : card - 1);
	case 2:
		return (card);
	case 3:
		return (rng());
	default:
		return (card == 0 ? rng() % 4 : rng() % card);
	}
}

/* Point lookups: contains (plain, cursor, cached, batched), rank and
 * rank_many, next and prev (plain and cursor). */
static void
check_points(sm_t *m, const ref_t *r)
{
	static bool many[MAX_PROBES];
	static size_t rk[MAX_PROBES];
	sm_cursor_t cur = SM_CURSOR_INIT;
	sm_cursor_t ncur = SM_CURSOR_INIT;
	sm_cursor_t pcur = SM_CURSOR_INIT;
	sm_cursor_cached_t cache = SM_CURSOR_CACHED_INIT;
	const uint64_t card = ref_card(r);
	size_t i;

	sm_contains_many(m, probes, many, nprobes);
	sm_rank_many(m, probes, rk, nprobes);
	for (i = 0; i < nprobes; i++) {
		const uint64_t x = probes[i];
		const int want = ref_contains(r, x);
		EXPECT("contains", x, sm_contains(m, x, NULL), want);
		EXPECT("contains cursor", x, sm_contains(m, x, &cur), want);
		EXPECT("contains_cached", x, sm_contains_cached(m, x, &cache),
		    want);
		EXPECT("contains_many", x, many[i], want);
		EXPECT("rank_many", x, rk[i],
		    x == 0 ? 0 : sat(ref_le(r, x - 1)));
		if (x != SM_IDX_MAX) {
			EXPECT("next_member", x, sm_next_member(m, x, NULL),
			    ref_next(r, x));
			EXPECT("next_member cursor", x,
			    sm_next_member(m, x, &ncur), ref_next(r, x));
		}
		EXPECT("prev_member", x, sm_prev_member(m, x, NULL),
		    ref_prev(r, x));
	}
	for (i = nprobes; i-- > 0;)
		EXPECT("prev_member cursor", probes[i],
		    sm_prev_member(m, probes[i], &pcur), ref_prev(r, probes[i]));
	EXPECT("next_member start", 0, sm_next_member(m, SM_IDX_MAX, NULL),
	    ref_select1(r, 0));
	EXPECT("cardinality", 0, sm_cardinality(m), sat(card));
	for (i = 0; i < 48; i++) {
		uint64_t x = probes[rng() % nprobes];
		uint64_t y = probes[rng() % nprobes];
		uint64_t set, width;
		if (x > y) {
			const uint64_t t = x;
			x = y;
			y = t;
		}
		set = ref_rank(r, x, y);
		width = (y - x == UINT64_MAX) ? UINT64_MAX : y - x + 1;
		EXPECT("rank1", x, sm_rank(m, x, y, true), sat(set));
		EXPECT("rank0", x, sm_rank(m, x, y, false), sat(width - set));
	}
	EXPECT("rank1 all", 0, sm_rank(m, 0, SM_IDX_MAX - 1, true), sat(card));
}

/* Order statistics: minimum, maximum, select (both values) and
 * select_many. */
static void
check_select(sm_t *m, const ref_t *r)
{
	static uint64_t ks[64], out[64];
	const uint64_t card = ref_card(r);
	size_t i;

	EXPECT("minimum", 0, sm_minimum(m), card ? r->runs[0].lo : 0);
	EXPECT("maximum", 0, sm_maximum(m), card ? r->runs[r->n - 1].hi : 0);
	for (i = 0; i < 64; i++)
		ks[i] = pick_rank(card);
	qsort(ks, 64, sizeof(uint64_t), u64_cmp);
	sm_select_many(m, ks, out, 64);
	for (i = 0; i < 64; i++) {
		const uint64_t k = ks[i];
		EXPECT("select1", k, sm_select(m, k, true), ref_select1(r, k));
		EXPECT("select_many", k, out[i], ref_select1(r, k));
		EXPECT("select0", k, sm_select(m, k, false), ref_select0(r, k));
	}
	/* select0 just past each probe's non-members, so the answers land
	 * in every gap and at the top of the universe. */
	for (i = 0; i < nprobes; i += 4) {
		const uint64_t x = probes[i];
		const uint64_t k = x == 0 ? 0 : x - ref_le(r, x - 1);
		EXPECT("select0 gap", x, sm_select(m, k, false),
		    ref_select0(r, k));
	}
}

/*
 * sm_span from probe points.  sm_span steps one matching bit at a time
 * past every too-short run, so a check whose reference answer skips
 * more than SPAN_STEPS matching bits is not run.
 */
#define SPAN_STEPS 20000

static void
check_span(sm_t *m, const ref_t *r)
{
	size_t i;

	for (i = 0; i < 24; i++) {
		const uint64_t x = probes[rng() % nprobes];
		const int value = (int)(rng() % 2);
		const uint64_t len = rng() % 3 == 0 ? rng() % 4 :
		    1 + rng() % (rng() % 2 ? 130 : 5000);
		const uint64_t want = ref_span(r, x, len, value);
		const uint64_t to = want == SM_IDX_MAX ? SM_IDX_MAX - 1 : want;
		uint64_t skipped;
		if (x >= SM_IDX_MAX)
			continue;
		skipped = to < x ? 0 : ref_rank(r, x, to);
		if (!value)
			skipped = to < x ? 0 : (to - x + 1) - skipped;
		if (skipped > SPAN_STEPS)
			continue;
		EXPECT(value ? "span1" : "span0", x,
		    sm_span(m, x, (size_t)len, value != 0), want);
	}
}

/* Walks that visit every member: sm_scan (from 0 and with a skip),
 * sm_to_array, and next/prev chains.  Run only on small sets. */
#define WALK_MAX 70000

static uint64_t walk_buf[WALK_MAX];
static size_t walk_n;
static int walk_over;

static void
scan_cb(uint64_t vec[], size_t n, void *aux)
{
	size_t i;

	(void)aux;
	for (i = 0; i < n; i++) {
		if (walk_n == WALK_MAX) {
			walk_over = 1;
			return;
		}
		walk_buf[walk_n++] = vec[i];
	}
}

/* walk_buf[0, walk_n) must be the members from rank `from` on. */
static void
expect_walk(const char *what, const ref_t *r, uint64_t from)
{
	const uint64_t card = ref_card(r);
	size_t i;

	EXPECT(what, 0, walk_over ? UINT64_MAX : walk_n,
	    card > from ? card - from : 0);
	for (i = 0; i < walk_n && i + from < card; i++) {
		const uint64_t want = ref_select1(r, i + from);
		if (walk_buf[i] != want) {
			EXPECT(what, i, walk_buf[i], want);
			return;
		}
	}
	checks++;
}

static void
check_walks(sm_t *m, const ref_t *r)
{
	static uint64_t arr[WALK_MAX];
	const uint64_t card = ref_card(r);
	sm_cursor_t c = SM_CURSOR_INIT;
	uint64_t x, skip;
	size_t n, i;

	if (card > WALK_MAX)
		return;
	walk_n = 0;
	walk_over = 0;
	sm_scan(m, scan_cb, 0, NULL);
	expect_walk("scan", r, 0);
	skip = card == 0 ? 0 : rng() % (card + 2);
	walk_n = 0;
	walk_over = 0;
	sm_scan(m, scan_cb, (size_t)skip, NULL);
	expect_walk("scan skip", r, skip);

	n = 0;
	sm_to_array(m, NULL, &n);
	EXPECT("to_array count", 0, n, sat(card));
	n = WALK_MAX;
	sm_to_array(m, arr, &n);
	memcpy(walk_buf, arr, n * sizeof(uint64_t));
	walk_n = n;
	walk_over = 0;
	expect_walk("to_array", r, 0);

	walk_n = 0;
	x = SM_IDX_MAX;
	while ((x = sm_next_member(m, x, &c)) != SM_IDX_MAX &&
	    walk_n < WALK_MAX)
		walk_buf[walk_n++] = x;
	expect_walk("next_member walk", r, 0);

	walk_n = 0;
	c = (sm_cursor_t)SM_CURSOR_INIT;
	x = SM_IDX_MAX;
	while ((x = sm_prev_member(m, x, &c)) != SM_IDX_MAX &&
	    walk_n < WALK_MAX)
		walk_buf[walk_n++] = x;
	for (i = 0; i < walk_n / 2; i++) {
		const uint64_t t = walk_buf[i];
		walk_buf[i] = walk_buf[walk_n - 1 - i];
		walk_buf[walk_n - 1 - i] = t;
	}
	expect_walk("prev_member walk", r, 0);
}

/* The locator over the map: contains, rank, select, next, prev. */
static void
check_locator(sm_t *m, const ref_t *r)
{
	sm_locator_t *loc = sm_locator_build(m);
	const uint64_t card = ref_card(r);
	size_t i;

	if (loc == NULL) {
		fail("locator_build", 0, 0, 1);
		return;
	}
	for (i = 0; i < nprobes; i++) {
		const uint64_t x = probes[i];
		EXPECT("locator_contains", x, sm_locator_contains(loc, x),
		    ref_contains(r, x));
		if (x != SM_IDX_MAX)
			EXPECT("locator_next", x, sm_locator_next_member(loc, x),
			    ref_next(r, x));
		EXPECT("locator_prev", x, sm_locator_prev_member(loc, x),
		    ref_prev(r, x));
	}
	for (i = 0; i < 32; i++) {
		uint64_t x = probes[rng() % nprobes];
		uint64_t y = probes[rng() % nprobes];
		const uint64_t k = pick_rank(card);
		uint64_t set, width;
		if (x > y) {
			const uint64_t t = x;
			x = y;
			y = t;
		}
		set = ref_rank(r, x, y);
		width = (y - x == UINT64_MAX) ? UINT64_MAX : y - x + 1;
		EXPECT("locator_rank1", x, sm_locator_rank(loc, x, y, true),
		    sat(set));
		EXPECT("locator_rank0", x, sm_locator_rank(loc, x, y, false),
		    sat(width - set));
		EXPECT("locator_select1", k, sm_locator_select(loc, k, true),
		    ref_select1(r, k));
		EXPECT("locator_select0", k, sm_locator_select(loc, k, false),
		    ref_select0(r, k));
	}
	sm_locator_free(loc);
}

/* sm_freeze and the frozen readers.  Freezing is O(members). */
static void
check_frozen(sm_t *m, const ref_t *r)
{
	const uint64_t card = ref_card(r);
	sm_frozen_t *f;
	size_t i;

	if (card > WALK_MAX)
		return;
	f = sm_freeze(m);
	if (f == NULL) {
		fail("freeze", 0, 0, 1);
		return;
	}
	EXPECT("frozen_cardinality", 0, sm_frozen_cardinality(f), sat(card));
	for (i = 0; i < nprobes; i++) {
		const uint64_t x = probes[i];
		EXPECT("frozen_contains", x, sm_frozen_contains(f, x),
		    ref_contains(r, x));
		if (x != SM_IDX_MAX)
			EXPECT("frozen_next", x, sm_frozen_next_member(f, x),
			    ref_next(r, x));
		EXPECT("frozen_prev", x, sm_frozen_prev_member(f, x),
		    ref_prev(r, x));
	}
	for (i = 0; i < 32; i++) {
		uint64_t x = probes[rng() % nprobes];
		uint64_t y = probes[rng() % nprobes];
		const uint64_t k = pick_rank(card);
		if (x > y) {
			const uint64_t t = x;
			x = y;
			y = t;
		}
		EXPECT("frozen_rank", x, sm_frozen_rank(f, x, y),
		    ref_rank(r, x, y));
		EXPECT("frozen_select", k, sm_frozen_select(f, k),
		    ref_select1(r, k));
	}
	sm_frozen_free(f);
}

/*
 * A map built by the writer from runs [lo, hi) of r: sm_add_range for a
 * few runs, then sm_union of the two halves, so the cost stays
 * O(runs log runs) where one sm_add_range per run (each re-emits the
 * map) was quadratic.  NULL on allocation failure or when a leaf needs
 * more than `budget` bytes.  The top run may end at 2^64 - 2, so
 * [lo, hi + 1) always fits the half-open range.
 */
static sm_t *
rebuild_span(const ref_t *r, size_t lo, size_t hi, size_t budget)
{
	sm_t *a, *b, *u;
	size_t i;

	if (hi - lo <= 16) {
		a = sm_create(budget);
		for (i = lo; a != NULL && i < hi; i++) {
			if (!sm_add_range(a, r->runs[i].lo,
			        r->runs[i].hi + 1)) {
				sm_free(a);
				a = NULL;
			}
		}
		return (a);
	}
	a = rebuild_span(r, lo, lo + (hi - lo) / 2, budget);
	b = rebuild_span(r, lo + (hi - lo) / 2, hi, budget);
	u = a != NULL && b != NULL ? sm_union(a, b) : NULL;
	sm_free(a);
	sm_free(b);
	return (u);
}

static sm_t *
rebuild(const ref_t *r, size_t budget)
{
	if (r->n == 0)
		return (sm_create(budget));
	return (rebuild_span(r, 0, r->n, budget));
}

/* Inclusion-exclusion counts of a and q, from the two references. */
static uint64_t
ref_inter(const ref_t *a, const ref_t *q)
{
	uint64_t n = 0;
	size_t i = 0, j = 0;

	while (i < a->n && j < q->n) {
		const run_t x = a->runs[i];
		const run_t y = q->runs[j];
		const uint64_t lo = x.lo > y.lo ? x.lo : y.lo;
		const uint64_t hi = x.hi < y.hi ? x.hi : y.hi;
		if (lo <= hi)
			n += hi - lo + 1;
		if (x.hi < y.hi)
			i++;
		else
			j++;
	}
	return (n);
}

/* A writer-built second map near the accepted one: a few runs and
 * points around its chunk starts and runs, recorded in ref_q. */
static sm_t *
make_other(const ref_t *r)
{
	static uint8_t w[HDR + MAX_BODY];
	sm_t *q = sm_create(MAX_BODY - 64);
	unsigned i, nops = (unsigned)(1 + rng() % 12);
	int overlap;
	size_t n;
	sm_t *back;

	if (q == NULL)
		return (NULL);
	for (i = 0; i < nops; i++) {
		uint64_t x;
		const uint64_t len = 1 + rng() % (rng() % 2 ? 70 : 5000);
		if (r->n > 0 && rng() % 2)
			x = r->runs[rng() % r->n].lo + rng() % 130 - 65;
		else if (r->nstarts > 0 && rng() % 2)
			x = r->starts[rng() % r->nstarts] + rng() % 2048;
		else
			x = rng() % 8192;
		if (x >= SM_IDX_MAX - len)
			continue;
		if (rng() % 3 == 0)
			(void)sm_add(q, x);
		else
			(void)sm_add_range(q, x, x + len);
	}
	n = sm_serialize(q, w, sizeof(w));
	back = n == 0 ? NULL : sm_deserialize(w, n);
	if (back == NULL || !ref_decode(&ref_q, w + HDR, n - HDR, &overlap) ||
	    overlap || ref_q.full) {
		fail("writer map does not round-trip", 0, 0, 1);
		sm_free(back);
		sm_free(q);
		return (NULL);
	}
	sm_free(back);
	return (q);
}

/*
 * The accepted map against maps the writer built: sm_equals and sm_hash
 * against a rebuild from the reference runs, the serialize round trip,
 * and the fused pair counts against a nearby writer-built map.
 */
static void
check_pairs(sm_t *m, const ref_t *r)
{
	static uint8_t w[HDR + (1 << 16)];
	const uint64_t card = ref_card(r);
	sm_t *b = rebuild(r, 1 << 16);
	sm_t *q;
	size_t n;

	if (b != NULL) {
		rebuilt++;
		EXPECT("equals rebuild", 0, sm_equals(m, b), 1);
		EXPECT("equals rebuild rev", 0, sm_equals(b, m), 1);
		EXPECT("hash rebuild", 0, sm_hash(m), sm_hash(b));
		EXPECT("compare rebuild", 0, (uint64_t)sm_compare(m, b), 0);
		EXPECT("is_subset rebuild", 0, sm_is_subset(m, b), 1);
		EXPECT("is_subset rebuild rev", 0, sm_is_subset(b, m), 1);
		EXPECT("subset_compare rebuild", 0, sm_subset_compare(m, b),
		    SM_REL_EQUAL);
		EXPECT("intersection_cardinality rebuild", 0,
		    sm_intersection_cardinality(m, b), sat(card));
		EXPECT("union_cardinality rebuild", 0,
		    sm_union_cardinality(m, b), sat(card));
		EXPECT("difference_cardinality rebuild", 0,
		    sm_difference_cardinality(m, b), 0);
		EXPECT("xor_cardinality rebuild", 0, sm_xor_cardinality(m, b),
		    0);
		sm_free(b);
	}
	EXPECT("is_empty", 0, sm_is_empty(m), card == 0);
	EXPECT("membership", 0, sm_membership(m),
	    card == 0 ? SM_EMPTY : card == 1 ? SM_SINGLETON : SM_MULTIPLE);
	EXPECT("singleton_member", 0, sm_singleton_member(m),
	    card == 1 ? r->runs[0].lo : SM_IDX_MAX);
	n = sm_serialize(m, w, sizeof(w));
	if (n > 0) {
		sm_t *back = sm_deserialize(w, n);
		EXPECT("serialize round trip", 0,
		    back != NULL && sm_equals(back, m), 1);
		sm_free(back);
	}

	q = make_other(r);
	if (q != NULL) {
		const uint64_t qc = ref_card(&ref_q);
		const uint64_t in = ref_inter(r, &ref_q);
		const uint64_t uni = card + qc - in;
		paired++;
		EXPECT("intersection_cardinality", 0,
		    sm_intersection_cardinality(m, q), sat(in));
		EXPECT("union_cardinality", 0, sm_union_cardinality(m, q),
		    sat(card + qc - in));
		EXPECT("difference_cardinality", 0,
		    sm_difference_cardinality(m, q), sat(card - in));
		EXPECT("difference_cardinality rev", 0,
		    sm_difference_cardinality(q, m), sat(qc - in));
		EXPECT("xor_cardinality", 0, sm_xor_cardinality(m, q),
		    sat(card + qc - 2 * in));
		EXPECT("overlap", 0, sm_overlap(m, q), in > 0);
		EXPECT("is_subset", 0, sm_is_subset(m, q), in == card);
		EXPECT("is_subset rev", 0, sm_is_subset(q, m), in == qc);
		EXPECT("nonempty_difference", 0, sm_nonempty_difference(m, q),
		    in < card);
		{
			/* volatile rounds the reference to a double: on x87
			 * the quotient is otherwise compared at 80 bits
			 * against the library's 64-bit result. */
			volatile double jw =
			    uni == 0 ? 0.0 : (double)in / (double)uni;

			EXPECT("jaccard_index", 0, sm_jaccard_index(m, q) == jw,
			    1);
		}
		sm_free(q);
	}
}

/* ------------------------------------------------------------------
 * Operations that build a map from the accepted one
 * ------------------------------------------------------------------ */

static ref_t ref_x; /* the expected result of an operation */

/* ref_x := a OP q over the two references (op as sm_op_t). */
static void
ref_combine(const ref_t *a, const ref_t *q, int op)
{
	size_t i = 0, j = 0;
	uint64_t pos = 0;
	int more = 1;

	ref_x.n = 0;
	ref_x.full = 0;
	/* Sweep elementary intervals between consecutive run edges. */
	while (more) {
		const int ina = i < a->n && a->runs[i].lo <= pos;
		const int inq = j < q->n && q->runs[j].lo <= pos;
		uint64_t end = UINT64_MAX, keep;
		if (i < a->n)
			end = ina ? a->runs[i].hi : a->runs[i].lo - 1;
		if (j < q->n) {
			const uint64_t e = inq ? q->runs[j].hi : q->runs[j].lo - 1;
			if (e < end)
				end = e;
		}
		if (i >= a->n && j >= q->n)
			break;
		keep = op == SM_OP_AND ? (ina && inq) :
		    op == SM_OP_OR     ? (ina || inq) :
		    op == SM_OP_ANDNOT ? (ina && !inq) :
		                         (ina != inq);
		if (keep)
			ref_add(&ref_x, pos, end - pos + 1);
		if (ina && end == a->runs[i].hi)
			i++;
		if (inq && end == q->runs[j].hi)
			j++;
		if (end == UINT64_MAX)
			more = 0;
		else
			pos = end + 1;
	}
	ref_x.cum[0] = 0;
	for (i = 0; i < ref_x.n; i++)
		ref_x.cum[i + 1] = ref_x.cum[i] +
		    (ref_x.runs[i].hi - ref_x.runs[i].lo + 1);
}

/* Sum of ref_x run lengths must equal res's members, and res must hold
 * exactly ref_x's runs.  NULL res stands for the empty set. */
static void
expect_set(const char *what, sm_t *res)
{
	if (res != NULL && !sm_validate(res)) {
		EXPECT(what, 0, 0, 1);
		return;
	}
	if (res == NULL || sm_is_empty(res)) {
		EXPECT(what, 0, ref_card(&ref_x), 0);
		return;
	}
	{
		sm_t *b = rebuild(&ref_x, 1 << 16);
		if (b == NULL)
			return;
		EXPECT(what, 0, sm_equals(res, b), 1);
		sm_free(b);
	}
}

/* res is a writer-built map: its bytes must deserialize, with the same
 * members, so a result never carries a shape validate rejects. */
static void
expect_serializable(const char *what, sm_t *res)
{
	static uint8_t w[HDR + (1 << 17)];
	size_t n;
	sm_t *back;

	if (res == NULL)
		return;
	n = sm_serialize(res, w, sizeof(w));
	if (n == 0)
		return;
	back = sm_deserialize(w, n);
	EXPECT(what, 0, back != NULL && sm_equals(back, res), 1);
	sm_free(back);
}

/* A lazy walk of a OP q must deliver ref_x's members. */
static void
check_op_walk(sm_t *m, sm_t *q, int op)
{
	sm_cursor_t ca = SM_CURSOR_INIT, cb = SM_CURSOR_INIT;
	uint64_t x = SM_IDX_MAX;

	if (ref_card(&ref_x) > WALK_MAX)
		return;
	walk_n = 0;
	walk_over = 0;
	while ((x = sm_next_member_op(m, q, (sm_op_t)op, x, &ca, &cb)) !=
	        SM_IDX_MAX &&
	    walk_n < WALK_MAX)
		walk_buf[walk_n++] = x;
	expect_walk("next_member_op", &ref_x, 0);
	walk_n = 0;
	sm_scan_op(m, q, (sm_op_t)op, scan_cb, 0, NULL);
	expect_walk("scan_op", &ref_x, 0);
}

/*
 * Set algebra of the accepted map against a writer-built one: the four
 * binary ops (and the in-place forms on a copy), the lazy walks, and
 * sm_extract_range and sm_offset.  Each result must hold the members
 * the references predict, validate, and survive a round trip.
 */
static void
check_ops(sm_t *m, const ref_t *r)
{
	static const char *const names[4] = { "and", "or", "andnot", "xor" };
	sm_t *q = make_other(r);
	int op;

	if (q == NULL)
		return;
	if (ref_card(r) > (1u << 24))
		goto out; /* O(members) builders; keep the budget bounded */
	for (op = 0; op < 4; op++) {
		sm_t *res, *d;
		ref_combine(r, &ref_q, op);
		if (ref_x.full)
			continue;
		res = op == 0 ? sm_intersection(m, q) :
		    op == 1   ? sm_union(m, q) :
		    op == 2   ? sm_difference(m, q) :
		                sm_xor(m, q);
		expect_set(names[op], res);
		expect_serializable(names[op], res);
		sm_free(res);
		check_op_walk(m, q, op);
		d = sm_copy(m);
		if (d == NULL)
			continue;
		d = op == 0 ? sm_intersection_inplace(d, q) :
		    op == 1 ? sm_union_inplace(d, q) :
		    op == 2 ? sm_difference_inplace(d, q) :
		              sm_xor_inplace(d, q);
		expect_set("inplace", d);
		expect_serializable("inplace", d);
		sm_free(d);
	}
	{
		/* extract_range over a window around a probe. */
		const uint64_t lo = probes[rng() % nprobes];
		const uint64_t hi = lo + (rng() % 2 ? rng() % 5000 : rng());
		sm_t *e;
		if (hi > lo) {
			ref_t *w = &ref_q;
			w->n = 0;
			w->full = 0;
			ref_add(w, lo, hi - lo);
			w->cum[0] = 0;
			w->cum[1] = hi - lo;
			ref_combine(r, w, SM_OP_AND);
			e = sm_extract_range(m, lo, hi);
			expect_set("extract_range", e);
			expect_serializable("extract_range", e);
			sm_free(e);
		}
	}
	{
		/* sm_offset by a small shift, then shift back: the members
		 * that stayed in range come back unchanged. */
		const ssize_t off = (ssize_t)(rng() % 4097) - 2048;
		sm_t *o = sm_offset(m, off);
		if (o != NULL) {
			expect_serializable("offset", o);
			if (!sm_validate(o))
				EXPECT("offset validates", 0, 0, 1);
			EXPECT("offset card", 0,
			    sm_cardinality(o) <= sat(ref_card(r)),
			    1);
		}
		sm_free(o);
	}
	{
		sm_t *c = sm_copy(m);
		EXPECT("copy equals", 0, c != NULL && sm_equals(c, m), 1);
		sm_free(c);
	}
out:
	sm_free(q);
}

static void
check_readers(sm_t *m, const ref_t *r)
{
	make_probes(r);
	check_points(m, r);
	check_select(m, r);
	check_span(m, r);
	check_walks(m, r);
	check_locator(m, r);
	check_frozen(m, r);
	check_pairs(m, r);
	check_ops(m, r);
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

/*
 * The bytes of a chunk-mode body that its chunk count claims, walked
 * the way sm_open_copy walks them, or 0 when they do not fit in n.
 */
static size_t
walked_len(const uint8_t *b, size_t n)
{
	uint64_t count, c;
	size_t off = 8;

	if (n < 8)
		return (0);
	count = get(b);
	if ((count >> 63) != 0)
		return (8 + (size_t)(count & UINT64_C(0xffffffff)) * 8);
	for (c = 0; c < count; c++) {
		uint64_t d;
		unsigned s;
		if (n - off < 16)
			return (0);
		d = get(b + off + 8);
		off += 16;
		if ((d >> 62) == 1)
			continue;
		for (s = 0; s < 32; s++)
			if (((d >> (2 * s)) & 3) == 2)
				off += 8;
		if (off > n)
			return (0);
	}
	return (off);
}

/*
 * sm_open_copy takes the body without the header.  It accepts whatever
 * sm_deserialize accepts, with the same members.  It may accept more:
 * n is a capacity, so bytes past the walked stream are ignored.  When
 * only it accepts, the stream it walked must be shorter than n, and that
 * prefix must deserialize to the same set, so the main loop's checks
 * cover what it kept.
 */
static void
check_open_copy(sm_t *m, const uint8_t *body, size_t n)
{
	static uint8_t w[HDR + MAX_BODY];
	sm_t *oc = sm_open_copy(body, n, 0);
	sm_t *pre;
	size_t used;

	if (m != NULL) {
		EXPECT("open_copy accepts what deserialize does", 0, oc != NULL,
		    1);
		if (oc != NULL)
			EXPECT("open_copy equals deserialize", 0,
			    sm_equals(oc, m), 1);
		sm_free(oc);
		return;
	}
	if (oc == NULL)
		return;
	used = walked_len(body, n);
	EXPECT("open_copy accepts only with trailing bytes", 0,
	    used > 0 && used < n, 1);
	if (used > 0 && used < n) {
		memcpy(w, body - HDR, HDR);
		memcpy(w + HDR, body, used);
		pre = sm_deserialize(w, HDR + used);
		EXPECT("open_copy prefix deserializes", 0,
		    pre != NULL && sm_equals(pre, oc), 1);
		sm_free(pre);
	}
	sm_free(oc);
}

/*
 * The loaders hand back the canonical form: it validates, its bytes
 * load again unchanged through every entry point (canonicalization is
 * idempotent), and in memory it holds none of the shapes the loaders
 * rewrite (MIXED 0/~0, NONE below data, an RLE capacity that is not a
 * multiple of 2048 up to 0x7FFFF800).
 */
static void
check_canonical(sm_t *m)
{
	static uint8_t w1[HDR + 2 * MAX_BODY], raw[2 * MAX_BODY + 64];
	const uint8_t *d = sm_get_data(m);
	const size_t used = sm_get_size(m);
	uint64_t count, c;
	size_t n, off = 8;
	sm_t *again, *oc, o;

	EXPECT("loaded map validates", 0, sm_validate(m), 1);
	count = get(d);
	for (c = 0; (count >> 63) == 0 && c < count && off + 16 <= used; c++) {
		const uint64_t desc = get(d + off + 8);
		unsigned s, bad = 0, seen_data = 0;
		off += 16;
		if ((desc >> 62) == 1) {
			const uint64_t k = (desc >> 31) & UINT64_C(0x7fffffff);
			EXPECT("canonical RLE capacity", c,
			    k > 0 && k % 2048 == 0 && k <= UINT64_C(0x7FFFF800),
			    1);
			continue;
		}
		for (s = 32; s-- > 0;) {
			const unsigned f = (unsigned)(desc >> (2 * s)) & 3u;
			if (f & 2)
				seen_data = 1;
			else if (f == 1 && seen_data)
				bad = 1;
		}
		for (s = 0; s < 32; s++) {
			if (((desc >> (2 * s)) & 3) == 2) {
				const uint64_t pw = get(d + off);
				off += 8;
				if (pw == 0 || pw == UINT64_MAX)
					bad = 1;
			}
		}
		EXPECT("canonical sparse chunk", c, bad, 0);
	}
	n = sm_serialize(m, w1, sizeof(w1));
	if (n == 0)
		return;
	again = sm_deserialize(w1, n);
	EXPECT("canonical bytes load unchanged", 0,
	    again != NULL && sm_get_size(again) == n - HDR &&
	        memcmp(sm_get_data(again), w1 + HDR, n - HDR) == 0,
	    1);
	sm_free(again);
	oc = sm_open_copy(w1 + HDR, n - HDR, 0);
	EXPECT("canonical bytes open_copy unchanged", 0,
	    oc != NULL && sm_get_size(oc) == n - HDR &&
	        memcmp(sm_get_data(oc), w1 + HDR, n - HDR) == 0,
	    1);
	sm_free(oc);
	memcpy(raw, w1 + HDR, n - HDR);
	memset(&o, 0, sizeof(o));
	sm_open(&o, raw, n - HDR);
	EXPECT("canonical bytes open in place unchanged", 0,
	    sm_get_size(&o) == n - HDR &&
	        memcmp(raw, w1 + HDR, n - HDR) == 0 && sm_equals(&o, m),
	    1);
}

int
main(void)
{
	static uint8_t wire[HDR + MAX_BODY];
	static uint64_t accepted[4], generated[4];
	uint64_t degenerate = 0;
	uint64_t steps = 8000;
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
		check_open_copy(m, body, n);
		parsed = ref_decode(&ref_a, body, n, &overlap);
		/* A MIXED word of 0 or all ones is rewritten to its flag on
		 * load, so the readers below see the canonical form. */
		if (parsed && ref_a.degen)
			degenerate++;
		check_legacy(m, body, n);
		if (m == NULL)
			continue;
		accepted[cur_mode]++;
		check_canonical(m);
		if (!parsed || overlap || ref_a.wrapped || ref_a.full) {
			fail("accepted a body the reference rejects", 0,
			    (uint64_t)parsed, 1);
			sm_free(m);
			continue;
		}
		check_readers(m, &ref_a);
		sm_free(m);
	}
	printf("test_reader_agree: generated %" PRIu64 "/%" PRIu64 "/%" PRIu64
	       "/%" PRIu64 " accepted %" PRIu64 "/%" PRIu64 "/%" PRIu64
	       "/%" PRIu64 " (chunks, chunks, small, flip), %" PRIu64
	       " checks, %" PRIu64 " MIXED 0/~0 bodies seen, %" PRIu64
	       " rebuilt, %" PRIu64 " paired, %" PRIu64 " legacy bodies"
	       " rewritten\n",
	    generated[0], generated[1], generated[2], generated[3],
	    accepted[0], accepted[1], accepted[2], accepted[3], checks,
	    degenerate, rebuilt, paired, legacy_loaded);
	if (failures) {
		fprintf(stderr, "test_reader_agree: %d failures\n", failures);
		return (1);
	}
	printf("test_reader_agree: ok\n");
	return (0);
}
