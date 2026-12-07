/* SPDX-License-Identifier: MIT */
/*
 * chunk_core.c: libcmc direct-mode models of sparsemap's per-chunk code,
 * each checked in every reachable state against a reference computed
 * bit by bit (sparse) or in closed form over intervals (RLE).
 *
 * Model "chunk": the world is one sparse chunk exactly as sm.c stores it,
 * the descriptor (thirty-two 2-bit flags) followed by one payload word per
 * MIXED flag, canonical (unused words zero).  A window of `slots` flags
 * starting at `base` varies; every other flag holds the `rest` fill.
 * Actions:
 *   ASSIGN(s, v)  window slot s becomes ZEROS, NONE, ONES or MIXED with a
 *                 payload from a small alphabet (`vals`);
 *   SET(b)        sets bit b the way __sm_map_set and __sparsemap_add do:
 *                 __sm_chunk_increase_capacity on a reduced-capacity
 *                 chunk, then the two-phase __sm_chunk_set_bit protocol
 *                 with the payload word inserted or removed;
 *   UNSET(b)      clears bit b the way __sm_map_unset does: a no-op past
 *                 the capacity, else the two-phase __sm_chunk_clr_bit.
 * SET and UNSET target the first, second, second-to-last and last bit of
 * each window slot (`ops`).
 *
 * Model "rle": the world is one RLE descriptor whose capacity and length
 * each take a value from a boundary set; the actions assign them.
 *
 * Both models also check the map-level property ValidImpliesAgree: when
 * sm_validate accepts a map holding just this chunk (at index 0, or at
 * the top of the universe with top=1), every public reader (is_empty,
 * contains, cardinality, minimum, maximum, rank, rank_many, select,
 * scan, next and prev member, and the locator) agrees with the
 * reference.  It says nothing about what sm_validate rejects, so
 * tightening sm_validate cannot break it.
 *
 * sm.c is included directly so its static functions are reachable.  The
 * build picks the sm.c to check with -I (the worktree's, or an old
 * release's extracted with git show).  Properties keep no writable
 * global state, so a search may run with several workers.
 */
#define _GNU_SOURCE
#include "sm.c"

#include "cmc.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ==== the reference set: sorted disjoint inclusive intervals ========= */

#define IV_MAX 1100
#define PT_MAX 256
#define NS_MAX 512

typedef struct {
	size_t n;
	uint64_t lo[IV_MAX];
	uint64_t hi[IV_MAX];      /* inclusive */
	uint64_t pre[IV_MAX + 1]; /* members in the intervals before i */
} CkSet;

static void
iv_init(CkSet *s)
{
	s->n = 0;
	s->pre[0] = 0;
}

/* Append [lo, hi], which lies above every interval so far.  An interval
 * that touches the last one extends it. */
static void
iv_add(CkSet *s, uint64_t lo, uint64_t hi)
{
	if (s->n > 0 && s->hi[s->n - 1] + 1 == lo) {
		s->hi[s->n - 1] = hi;
	} else {
		s->lo[s->n] = lo;
		s->hi[s->n] = hi;
		s->n++;
	}
	s->pre[s->n] = s->pre[s->n - 1] + (s->hi[s->n - 1] -
	    s->lo[s->n - 1] + 1);
}

static uint64_t
iv_card(const CkSet *s)
{
	return (s->pre[s->n]);
}

/* The index of the last interval with lo <= x, or -1. */
static long
iv_find(const CkSet *s, uint64_t x)
{
	size_t a = 0;
	size_t b = s->n;

	while (a < b) {
		const size_t m = a + (b - a) / 2;

		if (s->lo[m] <= x)
			a = m + 1;
		else
			b = m;
	}
	return ((long)a - 1);
}

static bool
iv_has(const CkSet *s, uint64_t x)
{
	const long i = iv_find(s, x);

	return (i >= 0 && x <= s->hi[i]);
}

/* Members strictly below x. */
static uint64_t
iv_below(const CkSet *s, uint64_t x)
{
	long i;
	uint64_t top;

	if (x == 0)
		return (0);
	i = iv_find(s, x - 1);
	if (i < 0)
		return (0);
	top = s->hi[i] < x - 1 ? s->hi[i] : x - 1;
	return (s->pre[i] + (top - s->lo[i] + 1));
}

/* Members in the inclusive range [a, b], a <= b. */
static uint64_t
iv_rank1(const CkSet *s, uint64_t a, uint64_t b)
{
	return (iv_below(s, b) + (iv_has(s, b) ? 1 : 0) - iv_below(s, a));
}

/* The n-th member (0-based), or SM_IDX_MAX. */
static uint64_t
iv_select1(const CkSet *s, uint64_t n)
{
	size_t a = 0;
	size_t b = s->n;

	if (n >= iv_card(s))
		return (SM_IDX_MAX);
	while (a < b) {
		const size_t m = a + (b - a) / 2;

		if (s->pre[m] <= n)
			a = m + 1;
		else
			b = m;
	}
	return (s->lo[a - 1] + (n - s->pre[a - 1]));
}

/* The n-th position in [0, SM_IDX_MAX) that is not a member, or
 * SM_IDX_MAX.  lo[i] - pre[i] counts the non-members below interval i
 * and never decreases with i. */
static uint64_t
iv_select0(const CkSet *s, uint64_t n)
{
	size_t a = 0;
	size_t b = s->n;

	while (a < b) {
		const size_t m = a + (b - a) / 2;

		if (s->lo[m] - s->pre[m] > n)
			b = m;
		else
			a = m + 1;
	}
	if (a < s->n)
		return (n + s->pre[a]);
	if (s->n > 0 && s->hi[s->n - 1] == UINT64_MAX)
		return (SM_IDX_MAX);
	return (n < SM_IDX_MAX - iv_card(s) ? n + iv_card(s) : SM_IDX_MAX);
}

/* The lowest member > prev (SM_IDX_MAX: the lowest member), or
 * SM_IDX_MAX. */
static uint64_t
iv_next(const CkSet *s, uint64_t prev)
{
	const uint64_t x = prev == SM_IDX_MAX ? 0 : prev + 1;
	const long i = iv_find(s, x);

	if (i >= 0 && x <= s->hi[i])
		return (x);
	if ((size_t)(i + 1) < s->n)
		return (s->lo[i + 1]);
	return (SM_IDX_MAX);
}

/* The highest member < x, or SM_IDX_MAX. */
static uint64_t
iv_prev(const CkSet *s, uint64_t x)
{
	long i;

	if (x == 0)
		return (SM_IDX_MAX);
	i = iv_find(s, x - 1);
	if (i < 0)
		return (SM_IDX_MAX);
	return (s->hi[i] < x - 1 ? s->hi[i] : x - 1);
}

/* Sort a short array ascending and drop duplicates; returns the new
 * length. */
static size_t
ck_sort_unique(uint64_t *a, size_t n)
{
	size_t i;
	size_t j;
	size_t k = 0;

	for (i = 1; i < n; i++) {
		const uint64_t v = a[i];

		for (j = i; j > 0 && a[j - 1] > v; j--)
			a[j] = a[j - 1];
		a[j] = v;
	}
	for (i = 0; i < n; i++)
		if (k == 0 || a[k - 1] != a[i])
			a[k++] = a[i];
	return (k);
}

/* What a scan callback delivered: the indices in order, and whether more
 * arrived than fit. */
#define SCAN_MAX 4160

typedef struct {
	size_t n;
	bool overflow;
	uint64_t v[SCAN_MAX];
} CkScan;

static void
ck_scan_cb(uint64_t vec[], size_t n, void *aux)
{
	CkScan *sc = aux;

	if (n > SCAN_MAX - sc->n) {
		sc->overflow = true;
		return;
	}
	memcpy(&sc->v[sc->n], vec, n * sizeof(vec[0]));
	sc->n += n;
}

/* ==== map-level: does every public reader agree with the set? ======== */

/*
 * A map holding one chunk at index `start`: the chunk count, the start,
 * then the chunk words.  The buffer has zeroed slack past m_data_used.
 */
typedef struct {
	sm_t map;
	uint8_t buf[16 + 8 * 34 + 64];
} CkMap;

static void
ck_map(CkMap *cm, uint64_t start, const uint64_t *words, size_t nwords)
{
	memset(cm, 0, sizeof(*cm));
	__sm_store_u64(cm->buf, 1);
	__sm_store_u64(cm->buf + 8, start);
	memcpy(cm->buf + 16, words, nwords * 8);
	cm->map.m_data = cm->buf;
	cm->map.m_data_used = 16 + nwords * 8;
	__sm_set_cap_kind(&cm->map, sizeof(cm->buf), SM_WRAPPED);
}

/* Absolute query points: the chunk-relative points shifted by start,
 * plus the edges of the universe and of the chunk. */
static size_t
ck_abs_points(uint64_t start, uint64_t span, const uint64_t *rel,
    size_t nrel, uint64_t *out)
{
	size_t n = 0;
	size_t i;

	for (i = 0; i < nrel; i++)
		if (rel[i] <= UINT64_MAX - start)
			out[n++] = start + rel[i];
	out[n++] = 0;
	out[n++] = 1;
	out[n++] = SM_IDX_MAX - 1;
	out[n++] = SM_IDX_MAX;
	if (start > 0)
		out[n++] = start - 1;
	if (span <= UINT64_MAX - start)
		out[n++] = start + span;
	return (ck_sort_unique(out, n));
}

/* The queries the map-level property asks: points for contains, next,
 * prev, rank_many and the locator; a smaller set whose pairs bound
 * sm_rank; and select arguments for each value. */
typedef struct {
	uint64_t pt[PT_MAX];
	size_t np;
	uint64_t pr[PT_MAX];
	size_t npr;
	uint64_t ns1[NS_MAX];
	size_t n1;
	uint64_t ns0[NS_MAX + 4];
	size_t n0;
} CkQuery;

#define CK_DISAGREE(...)                    \
	do {                                \
		cmc_why(why, __VA_ARGS__); \
		return (false);             \
	} while (0)

/* contains, cardinality, minimum, maximum, next and prev member. */
static bool
ck_agree_points(sm_t *m, const CkSet *s, const uint64_t *pt, size_t np,
    CmcWhy *why)
{
	const uint64_t card = iv_card(s);
	const uint64_t mn = card ? s->lo[0] : 0;
	const uint64_t mx = card ? s->hi[s->n - 1] : 0;
	const uint64_t skips[4] = { card <= 4096 ? 0 : card,
		card - (card < 64 ? card : 64), card - (card < 1 ? card : 1),
		card };
	CkScan sc;
	size_t i;
	size_t k;

	for (k = 0; k < 4; k++) {
		sc.n = 0;
		sc.overflow = false;
		sm_scan(m, ck_scan_cb, (size_t)skips[k], &sc);
		if (sc.overflow || sc.n != card - skips[k])
			CK_DISAGREE("sm_scan(skip %llu) delivered %zu, reference "
			    "%llu", (unsigned long long)skips[k], sc.n,
			    (unsigned long long)(card - skips[k]));
		for (i = 0; i < sc.n; i++)
			if (sc.v[i] != iv_select1(s, skips[k] + i))
				CK_DISAGREE("sm_scan(skip %llu)[%zu] = %llu, "
				    "reference %llu",
				    (unsigned long long)skips[k], i,
				    (unsigned long long)sc.v[i],
				    (unsigned long long)iv_select1(s,
				        skips[k] + i));
	}
	if (sm_is_empty(m) != (card == 0))
		CK_DISAGREE("sm_is_empty %d, reference %d", sm_is_empty(m),
		    card == 0);
	if ((uint64_t)sm_cardinality(m) != card)
		CK_DISAGREE("sm_cardinality %zu, reference %llu",
		    sm_cardinality(m), (unsigned long long)card);
	if (sm_minimum(m) != mn || sm_maximum(m) != mx)
		CK_DISAGREE("sm_minimum/maximum %llu/%llu, reference %llu/%llu",
		    (unsigned long long)sm_minimum(m),
		    (unsigned long long)sm_maximum(m),
		    (unsigned long long)mn, (unsigned long long)mx);
	for (i = 0; i < np; i++) {
		const uint64_t x = pt[i];
		uint64_t got;

		if (sm_contains(m, x, NULL) != iv_has(s, x))
			CK_DISAGREE("sm_contains(%llu) = %d",
			    (unsigned long long)x, sm_contains(m, x, NULL));
		got = sm_next_member(m, x, NULL);
		if (got != iv_next(s, x))
			CK_DISAGREE("sm_next_member(%llu) = %llu, reference %llu",
			    (unsigned long long)x, (unsigned long long)got,
			    (unsigned long long)iv_next(s, x));
		got = sm_prev_member(m, x, NULL);
		if (got != iv_prev(s, x))
			CK_DISAGREE("sm_prev_member(%llu) = %llu, reference %llu",
			    (unsigned long long)x, (unsigned long long)got,
			    (unsigned long long)iv_prev(s, x));
	}
	return (true);
}

/* The width of [a, b] as sm_rank counts it (saturated at SIZE_MAX). */
static uint64_t
ck_width(uint64_t a, uint64_t b)
{
	return (b - a == UINT64_MAX ? (uint64_t)SIZE_MAX : b - a + 1);
}

/* sm_rank over every pair of points (both values), and sm_rank_many. */
static bool
ck_agree_rank(sm_t *m, const CkSet *s, const uint64_t *pt, size_t np,
    CmcWhy *why)
{
	size_t out[PT_MAX];
	size_t i;
	size_t j;

	for (i = 0; i < np; i++) {
		for (j = i; j < np; j++) {
			const uint64_t w1 = iv_rank1(s, pt[i], pt[j]);
			const uint64_t w0 = ck_width(pt[i], pt[j]) - w1;
			const size_t g1 = sm_rank(m, pt[i], pt[j], true);
			const size_t g0 = sm_rank(m, pt[i], pt[j], false);

			if ((uint64_t)g1 != w1 || (uint64_t)g0 != w0)
				CK_DISAGREE("sm_rank[%llu, %llu] = %zu/%zu, "
				    "reference %llu/%llu",
				    (unsigned long long)pt[i],
				    (unsigned long long)pt[j], g1, g0,
				    (unsigned long long)w1,
				    (unsigned long long)w0);
		}
	}
	sm_rank_many(m, pt, out, np);
	for (i = 0; i < np; i++)
		if ((uint64_t)out[i] != iv_below(s, pt[i]))
			CK_DISAGREE("sm_rank_many(%llu) = %zu, reference %llu",
			    (unsigned long long)pt[i], out[i],
			    (unsigned long long)iv_below(s, pt[i]));
	return (true);
}

/* sm_select of both values for every n in ns1 (set) and ns0 (unset). */
static bool
ck_agree_select(sm_t *m, const CkSet *s, const uint64_t *ns1, size_t n1,
    const uint64_t *ns0, size_t n0, CmcWhy *why)
{
	size_t i;

	for (i = 0; i < n1; i++) {
		const uint64_t got = sm_select(m, ns1[i], true);

		if (got != iv_select1(s, ns1[i]))
			CK_DISAGREE("sm_select(%llu, true) = %llu, reference %llu",
			    (unsigned long long)ns1[i], (unsigned long long)got,
			    (unsigned long long)iv_select1(s, ns1[i]));
	}
	for (i = 0; i < n0; i++) {
		const uint64_t got = sm_select(m, ns0[i], false);

		if (got != iv_select0(s, ns0[i]))
			CK_DISAGREE("sm_select(%llu, false) = %llu, "
			    "reference %llu",
			    (unsigned long long)ns0[i], (unsigned long long)got,
			    (unsigned long long)iv_select0(s, ns0[i]));
	}
	return (true);
}

/* The locator's contains, rank, select (both values), next and prev. */
static bool
ck_agree_locator(sm_t *m, const CkSet *s, const CkQuery *q, CmcWhy *why)
{
	sm_locator_t *loc = sm_locator_build(m);
	size_t i;
	bool ok = true;

	if (loc == NULL)
		CK_DISAGREE("sm_locator_build failed");
	for (i = 0; ok && i < q->np; i++) {
		const uint64_t x = q->pt[i];
		const uint64_t r = iv_rank1(s, 0, x);

		if (sm_locator_contains(loc, x) != iv_has(s, x) ||
		    (uint64_t)sm_locator_rank(loc, 0, x, true) != r ||
		    sm_locator_next_member(loc, x) != iv_next(s, x) ||
		    sm_locator_prev_member(loc, x) != iv_prev(s, x)) {
			cmc_why(why, "locator disagrees at %llu",
			    (unsigned long long)x);
			ok = false;
		}
	}
	for (i = 0; ok && i < q->n1; i++) {
		if (sm_locator_select(loc, q->ns1[i], true) !=
		    iv_select1(s, q->ns1[i])) {
			cmc_why(why, "sm_locator_select(%llu, true) = %llu",
			    (unsigned long long)q->ns1[i],
			    (unsigned long long)sm_locator_select(loc,
			        q->ns1[i], true));
			ok = false;
		}
	}
	for (i = 0; ok && i < q->n0; i++) {
		if (sm_locator_select(loc, q->ns0[i], false) !=
		    iv_select0(s, q->ns0[i])) {
			cmc_why(why, "sm_locator_select(%llu, false) = %llu",
			    (unsigned long long)q->ns0[i],
			    (unsigned long long)sm_locator_select(loc,
			        q->ns0[i], false));
			ok = false;
		}
	}
	sm_locator_free(loc);
	return (ok);
}

/*
 * Whether every public reader agrees with the reference set on this
 * map; `dis` says where the first one does not.  The locator is built
 * only when `locator` is set (sm_locator_build expects a valid map).
 */
static bool
ck_readers_agree(CkMap *cm, const CkSet *s, const CkQuery *q, bool locator,
    CmcWhy *dis)
{
	return (ck_agree_points(&cm->map, s, q->pt, q->np, dis) &&
	    ck_agree_rank(&cm->map, s, q->pr, q->npr, dis) &&
	    ck_agree_select(&cm->map, s, q->ns1, q->n1, q->ns0, q->n0, dis) &&
	    (!locator || ck_agree_locator(&cm->map, s, q, dis)));
}

/*
 * The shared map-level property: a map sm_validate accepts is one every
 * reader agrees on.  A map it rejects carries no obligation, whatever
 * the reason, so the property holds for any sm_validate at least as
 * strict as reader agreement.
 */
static bool
ck_valid_implies_agree(CkMap *cm, const CkSet *s, const CkQuery *q,
    CmcWhy *why)
{
	CmcWhy dis;

	if (sm_validate(&cm->map) && !ck_readers_agree(cm, s, q, true, &dis)) {
		cmc_why(why, "sm_validate accepts, but %s", dis.msg);
		return (false);
	}
	return (true);
}

/* ==== model "chunk": one sparse chunk ================================= */

enum { CK_ASSIGN = 1, CK_SET = 2, CK_UNSET = 3 };

/* MIXED payloads: one fixed irregular word, a low bit, the top bit, and
 * both alternating patterns.  vals=4 uses only the first. */
static const uint64_t ck_payload[5] = {
	UINT64_C(0x0F1E2D3C4B5A6978), UINT64_C(0x0000000000000001),
	UINT64_C(0x8000000000000000), UINT64_C(0x5555555555555555),
	UINT64_C(0xAAAAAAAAAAAAAAAA),
};

typedef struct {
	int slots; /* window width */
	int base;  /* first window slot */
	int rest;  /* other slots: 0 ZEROS, 1 ONES, 2 MIXED, 3 NONE */
	int vals;  /* 4: ZEROS, NONE, ONES, MIXED; 8: five MIXED payloads */
	int ops;   /* SET/UNSET bits per slot: 0 none, 1 {0,63}, 2 {0,1,62,63} */
	int top;   /* map-level: chunk at 2^64 - 2048 instead of 0 */
	int degen; /* ASSIGN also writes MIXED 0 and MIXED ~0 */
} CkCfg;

typedef struct {
	uint64_t m[1 + 32];
} CkState;

/* Everything the properties compare against, derived bit by bit from
 * the chunk words without any sm.c helper. */
typedef struct {
	unsigned flags[32];
	uint64_t words[32];
	uint16_t cnt[2049]; /* set bits in [0, p) */
	uint16_t one[2048]; /* set positions, ascending */
	uint16_t zero[2048];
	size_t card;
	size_t nzero;
	size_t nnone;
	size_t nmixed;
	int highest; /* highest ONES or MIXED slot, -1 if none */
	size_t cap;  /* 2048 - 64 per NONE flag */
} CkRef;

static void
ck_expand(const uint64_t *m, unsigned flags[32], uint64_t words[32])
{
	size_t next = 1;
	int s;

	for (s = 0; s < 32; s++) {
		flags[s] = (unsigned)((m[0] >> (2 * s)) & 3u);
		if (flags[s] == SM_PAYLOAD_ONES)
			words[s] = ~UINT64_C(0);
		else if (flags[s] == SM_PAYLOAD_MIXED)
			words[s] = m[next++];
		else
			words[s] = 0;
	}
}

static void
ck_build(CkState *st, const unsigned flags[32], const uint64_t words[32])
{
	size_t next = 1;
	int s;

	memset(st, 0, sizeof(*st));
	for (s = 0; s < 32; s++) {
		st->m[0] |= (uint64_t)flags[s] << (2 * s);
		if (flags[s] == SM_PAYLOAD_MIXED)
			st->m[next++] = words[s];
	}
}

static void
ck_ref(const uint64_t *m, CkRef *r)
{
	size_t p;
	int s;

	ck_expand(m, r->flags, r->words);
	r->card = r->nzero = r->nnone = r->nmixed = 0;
	r->highest = -1;
	for (s = 0; s < 32; s++) {
		r->nnone += r->flags[s] == SM_PAYLOAD_NONE;
		r->nmixed += r->flags[s] == SM_PAYLOAD_MIXED;
		if (r->flags[s] & 2u)
			r->highest = s;
	}
	r->cap = 2048 - 64 * r->nnone;
	for (p = 0; p < 2048; p++) {
		r->cnt[p] = (uint16_t)r->card;
		if ((r->words[p / 64] >> (p % 64)) & 1u)
			r->one[r->card++] = (uint16_t)p;
		else
			r->zero[r->nzero++] = (uint16_t)p;
	}
	r->cnt[2048] = (uint16_t)r->card;
}

static bool
ck_bit(const CkRef *r, size_t p)
{
	return (((r->words[p / 64] >> (p % 64)) & 1u) != 0);
}

/* Every data-bearing slot lies inside the capacity (2048 less 64 per
 * NONE flag), the shape __sm_chunk_rank's capacity cut-off assumes. */
static bool
ck_shape_ok(const CkRef *r)
{
	return (r->highest < 0 || (size_t)(r->highest + 1) * 64 <= r->cap);
}

/* Every MIXED payload has a set and an unset bit (the writers' form). */
static bool
ck_mixed_proper(const CkRef *r)
{
	int s;

	for (s = 0; s < 32; s++)
		if (r->flags[s] == SM_PAYLOAD_MIXED &&
		    (r->words[s] == 0 || r->words[s] == ~UINT64_C(0)))
			return (false);
	return (true);
}

/* The members as intervals, shifted by start. */
static void
ck_ref_set(const CkRef *r, uint64_t start, CkSet *s)
{
	size_t p = 0;

	iv_init(s);
	while (p < 2048) {
		size_t q;

		if (!ck_bit(r, p)) {
			p++;
			continue;
		}
		for (q = p; q + 1 < 2048 && ck_bit(r, q + 1); q++)
			;
		iv_add(s, start + p, start + q);
		p = q + 1;
	}
}

static uint64_t
ck_start(const CkCfg *c)
{
	return (c->top ? UINT64_MAX - 2047 : 0);
}

/* Chunk-relative query points: the first, second, second-to-last and
 * last bit of each window slot and of its neighbours, and the chunk's
 * own first two and last two bits. */
static size_t
ck_points(const CkCfg *c, uint64_t *pt)
{
	size_t n = 0;
	int s;

	pt[n++] = 0;
	pt[n++] = 1;
	pt[n++] = 2046;
	pt[n++] = 2047;
	for (s = c->base - 1; s <= c->base + c->slots; s++) {
		if (s < 0 || s > 31)
			continue;
		pt[n++] = (uint64_t)(64 * s);
		pt[n++] = (uint64_t)(64 * s + 1);
		pt[n++] = (uint64_t)(64 * s + 62);
		pt[n++] = (uint64_t)(64 * s + 63);
	}
	return (ck_sort_unique(pt, n));
}

/* Select arguments for one value: the count of matching bits below each
 * point and one more, and the edges of the total. */
static size_t
ck_nset(const CkRef *r, bool value, const uint64_t *pt, size_t np,
    uint64_t *ns)
{
	const uint64_t total = value ? r->card : r->nzero;
	size_t n = 0;
	size_t i;

	ns[n++] = 0;
	ns[n++] = 1;
	ns[n++] = total;
	ns[n++] = total + 1;
	if (total > 0)
		ns[n++] = total - 1;
	for (i = 0; i < np; i++) {
		const uint64_t below = value ? r->cnt[pt[i]] :
		    pt[i] - r->cnt[pt[i]];

		ns[n++] = below;
		ns[n++] = below + 1;
	}
	return (ck_sort_unique(ns, n));
}

/* ---- vtable ---------------------------------------------------------- */

static void
ck_cfg_default(void *cfgv)
{
	CkCfg *c = cfgv;

	c->slots = 4;
	c->base = 0;
	c->rest = 0;
	c->vals = 8;
	c->ops = 2;
	c->top = 0;
	c->degen = 0;
}

static int
ck_int(const char *v, int lo, int hi, int *out)
{
	char *end;
	const long x = strtol(v, &end, 10);

	if (*v == '\0' || *end != '\0' || x < lo || x > hi)
		return (-1);
	*out = (int)x;
	return (0);
}

static int
ck_cfg_set(void *cfgv, const char *k, const char *v)
{
	CkCfg *c = cfgv;

	if (strcmp(k, "slots") == 0)
		return (ck_int(v, 1, 32, &c->slots));
	if (strcmp(k, "base") == 0)
		return (ck_int(v, 0, 31, &c->base));
	if (strcmp(k, "rest") == 0)
		return (ck_int(v, 0, 3, &c->rest));
	if (strcmp(k, "vals") == 0)
		return (ck_int(v, 4, 8, &c->vals));
	if (strcmp(k, "ops") == 0)
		return (ck_int(v, 0, 2, &c->ops));
	if (strcmp(k, "top") == 0)
		return (ck_int(v, 0, 1, &c->top));
	if (strcmp(k, "degen") == 0)
		return (ck_int(v, 0, 1, &c->degen));
	return (-1);
}

static int
ck_nnodes(const void *cfg)
{
	(void)cfg;
	return (1);
}

static void
ck_init(const void *cfgv, int node, void *sv)
{
	static const unsigned fill[4] = { SM_PAYLOAD_ZEROS, SM_PAYLOAD_ONES,
		SM_PAYLOAD_MIXED, SM_PAYLOAD_NONE };
	const CkCfg *c = cfgv;
	unsigned flags[32];
	uint64_t words[32];
	int s;

	(void)node;
	for (s = 0; s < 32; s++) {
		const bool in = s >= c->base && s < c->base + c->slots;

		flags[s] = in ? SM_PAYLOAD_ZEROS : fill[c->rest];
		/* NONE in slot 31 is the RLE marker. */
		if (s == 31 && flags[s] == SM_PAYLOAD_NONE)
			flags[s] = SM_PAYLOAD_ZEROS;
		words[s] = flags[s] == SM_PAYLOAD_MIXED ? ck_payload[0] : 0;
	}
	ck_build(sv, flags, words);
}

static const unsigned ck_off[2][4] = { { 0, 63, 0, 0 }, { 0, 1, 62, 63 } };

static int
ck_actions(const void *cfgv, const void *sv, CmcAction *a, int max)
{
	const CkCfg *c = cfgv;
	const int noff = c->ops == 0 ? 0 : c->ops == 1 ? 2 : 4;
	int n = 0;
	int s;
	int v;
	int k;

	(void)sv;
	for (s = c->base; s < c->base + c->slots && s < 32; s++) {
		for (v = 0; v < c->vals && n + 2 <= max; v++)
			if (!(s == 31 && v == 1))
				a[n++] = CMC_ACT(CK_ASSIGN, s, v, 0, 0);
		for (v = 8; c->degen && v < 10 && n + 2 <= max; v++)
			a[n++] = CMC_ACT(CK_ASSIGN, s, v, 0, 0);
		for (k = 0; k < noff && n + 2 <= max; k++) {
			const uint32_t b = (uint32_t)(64 * s) +
			    ck_off[c->ops - 1][k];

			a[n++] = CMC_ACT(CK_SET, 0, 0, 0, b);
			a[n++] = CMC_ACT(CK_UNSET, 0, 0, 0, b);
		}
	}
	return (n);
}

/* Set bit idx in m (34 words of room) as __sm_map_set and
 * __sparsemap_add do for a bit inside a sparse chunk. */
static void
ck_lib_set(uint64_t *m, uint64_t idx)
{
	__sm_chunk_t chunk;
	size_t used;
	size_t pos = 0;

	__sm_chunk_init(&chunk, (uint8_t *)m);
	if (__sm_chunk_get_capacity(&chunk) < SM_CHUNK_MAX_CAPACITY)
		__sm_chunk_increase_capacity(&chunk, SM_CHUNK_MAX_CAPACITY);
	used = __sm_chunk_get_size(&chunk) / sizeof(uint64_t);
	switch (__sm_chunk_set_bit(&chunk, idx, &pos)) {
	case SM_NEEDS_TO_GROW:
		memmove(&m[pos + 1], &m[pos], (used - pos) * sizeof(uint64_t));
		m[pos] = 0;
		pos = (size_t)-1;
		__sm_chunk_set_bit(&chunk, idx, &pos);
		break;
	case SM_NEEDS_TO_SHRINK:
		memmove(&m[pos], &m[pos + 1],
		    (used - pos - 1) * sizeof(uint64_t));
		m[used - 1] = 0;
		break;
	default:
		break;
	}
}

/* Clear bit idx in m as __sm_map_unset does.  When the chunk empties
 * the library drops it from the map; the model keeps the empty chunk. */
static void
ck_lib_unset(uint64_t *m, uint64_t idx)
{
	__sm_chunk_t chunk;
	size_t used;
	size_t pos = 0;

	__sm_chunk_init(&chunk, (uint8_t *)m);
	if (idx >= __sm_chunk_get_capacity(&chunk))
		return;
	used = __sm_chunk_get_size(&chunk) / sizeof(uint64_t);
	switch (__sm_chunk_clr_bit(&chunk, idx, &pos)) {
	case SM_NEEDS_TO_GROW:
		memmove(&m[pos + 1], &m[pos], (used - pos) * sizeof(uint64_t));
		m[pos] = ~UINT64_C(0);
		__sm_chunk_clr_bit(&chunk, idx, &pos);
		break;
	case SM_NEEDS_TO_SHRINK:
		memmove(&m[pos], &m[pos + 1],
		    (used - pos - 1) * sizeof(uint64_t));
		m[used - 1] = 0;
		break;
	default:
		break;
	}
}

static void
ck_step(const void *cfgv, int node, void *sv, const CmcEvent *ev,
    CmcOut *out)
{
	CkState *st = sv;
	const unsigned kind = CMC_ACT_KIND(ev->action);
	uint64_t buf[34];

	(void)cfgv;
	(void)node;
	out->n = 0;
	if (kind == CK_ASSIGN) {
		const unsigned s = CMC_ACT_A(ev->action);
		const unsigned v = CMC_ACT_B(ev->action);
		unsigned flags[32];
		uint64_t words[32];

		ck_expand(st->m, flags, words);
		flags[s] = v == 0 ? SM_PAYLOAD_ZEROS :
		    v == 1 ? SM_PAYLOAD_NONE : v == 2 ? SM_PAYLOAD_ONES :
		    SM_PAYLOAD_MIXED;
		words[s] = v == 8 ? 0 : v == 9 ? ~UINT64_C(0) :
		    v >= 3 ? ck_payload[v - 3] : v == 2 ? ~UINT64_C(0) : 0;
		ck_build(st, flags, words);
		return;
	}
	memset(buf, 0, sizeof(buf));
	memcpy(buf, st->m, sizeof(st->m));
	if (kind == CK_SET)
		ck_lib_set(buf, CMC_ACT_D(ev->action));
	else
		ck_lib_unset(buf, CMC_ACT_D(ev->action));
	memcpy(st->m, buf, sizeof(st->m));
}

/* ---- properties ------------------------------------------------------ */

#define CK_FAIL(...)                        \
	do {                                \
		cmc_why(why, __VA_ARGS__); \
		return (false);             \
	} while (0)

/* Payload words are exactly the MIXED slots', none is 0 or ~0, unused
 * words are zero, and slot 31 is not NONE (that would read as RLE). */
static bool
inv_canonical(const CmcWorld *w, CmcWhy *why)
{
	const CkCfg *c = cmc_cfg(w);
	const CkState *st = cmc_node(w, 0);
	unsigned flags[32];
	uint64_t words[32];
	size_t nmixed = 0;
	size_t i;
	int s;

	ck_expand(st->m, flags, words);
	for (s = 0; s < 32; s++) {
		if (flags[s] != SM_PAYLOAD_MIXED)
			continue;
		nmixed++;
		if (!c->degen && (words[s] == 0 || words[s] == ~UINT64_C(0)))
			CK_FAIL("slot %d is MIXED with payload %016llx", s,
			    (unsigned long long)words[s]);
	}
	for (i = 1 + nmixed; i < 33; i++)
		if (st->m[i] != 0)
			CK_FAIL("word %zu past the payload is %016llx", i,
			    (unsigned long long)st->m[i]);
	if (flags[31] == SM_PAYLOAD_NONE)
		CK_FAIL("slot 31 is NONE (an RLE descriptor)");
	return (true);
}

/* The expected __sm_chunk_get_run_length: the length L when the members
 * are exactly [0, L) and L >= 64 (a run that starts with a ONES slot),
 * else 0. */
static size_t
ck_ref_run(const CkRef *r)
{
	if (r->card < 64 || r->cnt[r->card] != r->card)
		return (0);
	return (r->card);
}

/* The descriptor helpers: capacity, size, position, flag masks and
 * bytes, popcount, emptiness, run length and window end. */
static bool
inv_helpers(const CmcWorld *w, CmcWhy *why)
{
	const CkState *st = cmc_node(w, 0);
	const uint64_t desc = st->m[0];
	__sm_chunk_t chunk;
	CkRef r;
	uint64_t mm = 0;
	uint64_t nm = 0;
	size_t below = 0;
	size_t bv;

	ck_ref(st->m, &r);
	__sm_chunk_init(&chunk, (uint8_t *)(uintptr_t)st->m);
	if (__sm_chunk_is_rle(&chunk))
		CK_FAIL("__sm_chunk_is_rle on a sparse chunk");
	if (__sm_chunk_get_capacity(&chunk) != r.cap)
		CK_FAIL("__sm_chunk_get_capacity %zu, reference %zu",
		    __sm_chunk_get_capacity(&chunk), r.cap);
	if (__sm_chunk_get_size(&chunk) != 8 * (1 + r.nmixed))
		CK_FAIL("__sm_chunk_get_size %zu, reference %zu",
		    __sm_chunk_get_size(&chunk), 8 * (1 + r.nmixed));
	for (bv = 0; bv < 32; bv++) {
		if (__sm_chunk_get_position(&chunk, bv) != below)
			CK_FAIL("__sm_chunk_get_position(%zu) %zu, reference %zu",
			    bv, __sm_chunk_get_position(&chunk, bv), below);
		below += r.flags[bv] == SM_PAYLOAD_MIXED;
		if (r.flags[bv] == SM_PAYLOAD_MIXED)
			mm |= UINT64_C(1) << (2 * bv + 1);
		if (r.flags[bv] == SM_PAYLOAD_NONE)
			nm |= UINT64_C(1) << (2 * bv + 1);
	}
	if (__sm_chunk_get_position(&chunk, 32) != 0 ||
	    __sm_chunk_get_position(&chunk, 33) != 0 ||
	    __sm_chunk_get_position(&chunk, SIZE_MAX) != 0)
		CK_FAIL("__sm_chunk_get_position past slot 31 is not 0");
	if (__sm_desc_mixed_mask(desc) != mm || __sm_desc_none_mask(desc) != nm)
		CK_FAIL("descriptor masks %016llx/%016llx, reference %016llx/%016llx",
		    (unsigned long long)__sm_desc_mixed_mask(desc),
		    (unsigned long long)__sm_desc_none_mask(desc),
		    (unsigned long long)mm, (unsigned long long)nm);
	for (bv = 0; bv < 8; bv++)
		if (__sm_desc_flag_byte(desc, bv) !=
		    (uint8_t)((desc >> (8 * bv)) & 0xFFu))
			CK_FAIL("__sm_desc_flag_byte(%zu)", bv);
	if (__sm_chunk_popcount(&chunk) != r.card)
		CK_FAIL("__sm_chunk_popcount %zu, reference %zu",
		    __sm_chunk_popcount(&chunk), r.card);
	/* Emptiness and run length read the flags alone, so they hold only
	 * for chunks in the writers' form (no MIXED 0 or ~0), the form
	 * sm_validate admits. */
	if (!ck_mixed_proper(&r))
		goto rest;
	if (__sm_chunk_is_empty(&chunk) != (r.highest < 0) ||
	    __sm_chunk_is_empty_any(&chunk) != (r.highest < 0))
		CK_FAIL("__sm_chunk_is_empty(_any) %d/%d, reference %d",
		    __sm_chunk_is_empty(&chunk), __sm_chunk_is_empty_any(&chunk),
		    r.highest < 0);
	if (__sm_chunk_get_run_length(&chunk) != ck_ref_run(&r))
		CK_FAIL("__sm_chunk_get_run_length %zu, reference %zu",
		    __sm_chunk_get_run_length(&chunk), ck_ref_run(&r));
rest:
	if (__sm_chunk_window_end(&chunk, 0) != 2048 ||
	    __sm_chunk_window_end(&chunk, UINT64_MAX - 2047) != UINT64_MAX)
		CK_FAIL("__sm_chunk_window_end");
	return (true);
}

/* __sm_chunk_is_set at every position, and false past the chunk. */
static bool
inv_contains(const CmcWorld *w, CmcWhy *why)
{
	const CkState *st = cmc_node(w, 0);
	__sm_chunk_t chunk;
	CkRef r;
	size_t p;

	ck_ref(st->m, &r);
	__sm_chunk_init(&chunk, (uint8_t *)(uintptr_t)st->m);
	for (p = 0; p < 2048; p++)
		if (__sm_chunk_is_set(&chunk, p) != ck_bit(&r, p))
			CK_FAIL("__sm_chunk_is_set(%zu) = %d", p,
			    __sm_chunk_is_set(&chunk, p));
	if (__sm_chunk_is_set(&chunk, 2048) || __sm_chunk_is_set(&chunk, 4096) ||
	    __sm_chunk_is_set(&chunk, SIZE_MAX))
		CK_FAIL("__sm_chunk_is_set past the chunk is true");
	return (true);
}

/*
 * __sm_chunk_rank over every [from, to] of the points.  value true is
 * checked on every chunk sm_validate's shape rule admits (the rank
 * early-outs at the capacity, so a data slot past it is not counted).
 * value false is checked on chunks with no NONE slot: with NONE slots
 * it skips their positions and stops at the capacity, which matches no
 * positional reading, and no caller asks for it.
 */
static bool
inv_rank(const CmcWorld *w, CmcWhy *why)
{
	const CkCfg *c = cmc_cfg(w);
	const CkState *st = cmc_node(w, 0);
	__sm_chunk_t chunk;
	CkRef r;
	uint64_t pt[PT_MAX];
	size_t np;
	size_t i;
	size_t j;

	ck_ref(st->m, &r);
	if (!ck_shape_ok(&r))
		return (true);
	np = ck_points(c, pt);
	__sm_chunk_init(&chunk, (uint8_t *)(uintptr_t)st->m);
	for (i = 0; i < np; i++) {
		for (j = i; j < np; j++) {
			const size_t from = (size_t)pt[i];
			const size_t to = (size_t)pt[j];
			const size_t w1 = (size_t)(r.cnt[to + 1] - r.cnt[from]);
			const size_t w0 = to - from + 1 - w1;
			__sm_chunk_rank_t rk;
			const size_t g1 =
			    __sm_chunk_rank(&rk, true, &chunk, from, to);

			if (g1 != w1)
				CK_FAIL("rank1[%zu, %zu] = %zu, reference %zu",
				    from, to, g1, w1);
			if (r.nnone == 0) {
				const size_t g0 = __sm_chunk_rank(&rk, false,
				    &chunk, from, to);

				if (g0 != w0)
					CK_FAIL("rank0[%zu, %zu] = %zu, "
					    "reference %zu", from, to, g0, w0);
			}
		}
	}
	return (true);
}

/* __sm_chunk_select of both values: the n-th matching position over the
 * 2048-bit window (NONE positions count as unset), or the remainder and
 * 2048 when the chunk has n or fewer. */
static bool
inv_select(const CmcWorld *w, CmcWhy *why)
{
	const CkCfg *c = cmc_cfg(w);
	const CkState *st = cmc_node(w, 0);
	__sm_chunk_t chunk;
	CkRef r;
	uint64_t pt[PT_MAX];
	uint64_t ns[NS_MAX];
	size_t np;
	int v;

	ck_ref(st->m, &r);
	np = ck_points(c, pt);
	__sm_chunk_init(&chunk, (uint8_t *)(uintptr_t)st->m);
	for (v = 0; v < 2; v++) {
		const bool value = v == 1;
		const size_t total = value ? r.card : r.nzero;
		const size_t nn = ck_nset(&r, value, pt, np, ns);
		size_t i;

		for (i = 0; i < nn; i++) {
			const ssize_t n = (ssize_t)ns[i];
			ssize_t off = n;
			const size_t got =
			    __sm_chunk_select(&chunk, n, &off, value);
			const bool found = ns[i] < total;
			const size_t want = !found ? 2048 :
			    value ? r.one[ns[i]] : r.zero[ns[i]];
			const ssize_t woff = found ? -1 :
			    n - (ssize_t)total;

			if (got != want || off != woff)
				CK_FAIL("select%d(%zd) = %zu off %zd, reference "
				    "%zu off %zd", v, n, got, off, want, woff);
		}
	}
	return (true);
}

/* __sm_chunk_scan at every skip the select property uses: it delivers
 * start + p for each member p from the skip-th on, and returns how many
 * members it skipped.  The chunk is scanned at both placements. */
static bool
inv_scan(const CmcWorld *w, CmcWhy *why)
{
	const CkCfg *c = cmc_cfg(w);
	const CkState *st = cmc_node(w, 0);
	const uint64_t start = ck_start(c);
	__sm_chunk_t chunk;
	CkRef r;
	CkScan sc;
	uint64_t pt[PT_MAX];
	uint64_t ns[NS_MAX];
	size_t np;
	size_t nn;
	size_t i;
	size_t k;

	ck_ref(st->m, &r);
	np = ck_points(c, pt);
	nn = ck_nset(&r, true, pt, np, ns);
	__sm_chunk_init(&chunk, (uint8_t *)(uintptr_t)st->m);
	for (i = 0; i < nn; i++) {
		const size_t skip = (size_t)ns[i];
		const size_t want = skip < r.card ? skip : r.card;
		size_t got;

		sc.n = 0;
		sc.overflow = false;
		got = __sm_chunk_scan(&chunk, (__sm_idx_t)start, ck_scan_cb,
		    skip, &sc);
		if (got != want || sc.overflow || sc.n != r.card - want)
			CK_FAIL("scan(skip %zu) skipped %zu delivered %zu, "
			    "reference %zu/%zu", skip, got, sc.n, want,
			    r.card - want);
		for (k = 0; k < sc.n; k++)
			if (sc.v[k] != start + r.one[want + k])
				CK_FAIL("scan(skip %zu)[%zu] = %llu, reference "
				    "%llu", skip, k, (unsigned long long)sc.v[k],
				    (unsigned long long)(start + r.one[want + k]));
	}
	return (true);
}

/* __sm_word_select on every payload word of the chunk and its
 * complement, for every n below its popcount. */
static bool
inv_word_select(const CmcWorld *w, CmcWhy *why)
{
	const CkState *st = cmc_node(w, 0);
	unsigned flags[32];
	uint64_t words[32];
	int s;
	int k;

	ck_expand(st->m, flags, words);
	for (s = 0; s < 32; s++) {
		if (flags[s] != SM_PAYLOAD_MIXED)
			continue;
		for (k = 0; k < 2; k++) {
			const uint64_t x = k ? ~words[s] : words[s];
			size_t n = 0;
			size_t b;

			for (b = 0; b < 64; b++) {
				if (!((x >> b) & 1u))
					continue;
				if (__sm_word_select(x, n) != b)
					CK_FAIL("__sm_word_select(%016llx, %zu) = "
					    "%zu, reference %zu",
					    (unsigned long long)x, n,
					    __sm_word_select(x, n), b);
				n++;
			}
		}
	}
	return (true);
}

/* __sm_expand_sparse_chunk gives the reference words and capacity flags,
 * and __sm_encode_sparse_chunk turns them into the canonical chunk for
 * those words: the same chunk, except that a MIXED payload of 0 or ~0
 * becomes ZEROS or ONES. */
static bool
inv_expand_encode(const CmcWorld *w, CmcWhy *why)
{
	const CkState *st = cmc_node(w, 0);
	__sm_chunk_t chunk;
	CkRef r;
	CkState canon;
	int ncanon = 0;
	__sm_bitvec_t words[32];
	__sm_bitvec_t vecs[32];
	__sm_bitvec_t desc;
	int cf[32];
	int nv;
	bool has;
	int s;

	ck_ref(st->m, &r);
	__sm_chunk_init(&chunk, (uint8_t *)(uintptr_t)st->m);
	__sm_expand_sparse_chunk(&chunk, words, cf);
	for (s = 0; s < 32; s++)
		if (words[s] != r.words[s] ||
		    cf[s] != (r.flags[s] != SM_PAYLOAD_NONE))
			CK_FAIL("expand slot %d: %016llx cap %d", s,
			    (unsigned long long)words[s], cf[s]);
	for (s = 0; s < 32; s++) {
		if (r.flags[s] != SM_PAYLOAD_NONE)
			r.flags[s] = r.words[s] == 0 ? SM_PAYLOAD_ZEROS :
			    r.words[s] == ~UINT64_C(0) ? SM_PAYLOAD_ONES :
			    SM_PAYLOAD_MIXED;
		ncanon += r.flags[s] == SM_PAYLOAD_MIXED;
	}
	ck_build(&canon, r.flags, r.words);
	has = __sm_encode_sparse_chunk(words, cf, &desc, vecs, &nv);
	if (desc != canon.m[0] || nv != ncanon || has != (r.card > 0))
		CK_FAIL("encode: desc %016llx nvecs %d has %d, reference %016llx",
		    (unsigned long long)desc, nv, has,
		    (unsigned long long)canon.m[0]);
	for (s = 0; s < nv; s++)
		if (vecs[s] != canon.m[1 + s])
			CK_FAIL("encode: payload %d is %016llx", s,
			    (unsigned long long)vecs[s]);
	return (true);
}

/* Unset positions below the chunk come before the chunk's own; add the
 * edges of the universe's unset count. */
static void
ck_shift_ns0(CkQuery *q, uint64_t start, uint64_t card)
{
	size_t i;

	for (i = 0; i < q->n0; i++)
		q->ns0[i] += start;
	q->ns0[q->n0++] = 0;
	q->ns0[q->n0++] = SM_IDX_MAX - card - 1;
	q->ns0[q->n0++] = SM_IDX_MAX - card;
	q->n0 = ck_sort_unique(q->ns0, q->n0);
}

/* The map, reference set and queries of the map-level property for the
 * chunk in world w. */
static void
ck_world_map(const CmcWorld *w, CkMap *cm, CkSet *s, CkQuery *qp)
{
	const CkCfg *c = cmc_cfg(w);
	const CkState *st = cmc_node(w, 0);
	const uint64_t start = ck_start(c);
	CkQuery q;
	CkRef r;
	uint64_t rel[PT_MAX];
	size_t nrel;
	int k;

	ck_ref(st->m, &r);
	ck_ref_set(&r, start, s);
	ck_map(cm, start, st->m, 1 + r.nmixed);
	nrel = ck_points(c, rel);
	q.npr = ck_abs_points(start, 2048, rel, nrel, q.pr);
	q.n1 = ck_nset(&r, true, rel, nrel, q.ns1);
	q.n0 = ck_nset(&r, false, rel, nrel, q.ns0);
	ck_shift_ns0(&q, start, iv_card(s));
	/* Contains, next and prev also probe the first and last member of
	 * every slot, so a member past the capacity is always asked about. */
	for (k = 0; k < 32; k++) {
		if (r.words[k] == 0)
			continue;
		rel[nrel++] = (uint64_t)(64 * k + __builtin_ctzll(r.words[k]));
		rel[nrel++] = (uint64_t)(64 * k + 63 -
		    __builtin_clzll(r.words[k]));
	}
	q.np = ck_abs_points(start, 2048, rel, nrel, q.pt);
	*qp = q;
}

static bool
inv_valid_implies_agree(const CmcWorld *w, CmcWhy *why)
{
	CkMap cm;
	CkSet s;
	CkQuery q;

	ck_world_map(w, &cm, &s, &q);
	return (ck_valid_implies_agree(&cm, &s, &q, why));
}

/*
 * Witnesses, so ValidImpliesAgree is not vacuous: the search reaches a
 * nonempty map sm_validate accepts (the property's obligation applies),
 * and a nonempty map some reader disagrees on (one sm_validate must
 * reject).  Both are stated without sm_validate's rules.
 */
static bool
wit_valid(const CmcWorld *w, CmcWhy *why)
{
	CkMap cm;
	CkSet s;
	CkQuery q;

	(void)why;
	ck_world_map(w, &cm, &s, &q);
	return (iv_card(&s) > 0 && sm_validate(&cm.map));
}

static bool
wit_disagree(const CmcWorld *w, CmcWhy *why)
{
	CkMap cm;
	CkSet s;
	CkQuery q;
	CmcWhy dis;

	(void)why;
	ck_world_map(w, &cm, &s, &q);
	return (iv_card(&s) > 0 && !ck_readers_agree(&cm, &s, &q, false, &dis));
}

/* SET(b) leaves exactly the old members plus b, with no NONE slot left;
 * UNSET(b) removes b when it lies inside the capacity and is otherwise a
 * no-op, and changes no other slot's flag. */
static bool
act_set_unset(const CmcWorld *pre, CmcAction a, const CmcWorld *post,
    CmcWhy *why)
{
	const unsigned kind = CMC_ACT_KIND(a);
	const size_t b = CMC_ACT_D(a);
	const uint64_t bit = UINT64_C(1) << (b % 64);
	const CkState *s0 = cmc_node(pre, 0);
	const CkState *s1 = cmc_node(post, 0);
	unsigned f0[32];
	unsigned f1[32];
	uint64_t w0[32];
	uint64_t w1[32];
	size_t nnone0 = 0;
	size_t p;

	if (kind == CK_ASSIGN)
		return (true);
	ck_expand(s0->m, f0, w0);
	ck_expand(s1->m, f1, w1);
	for (p = 0; p < 32; p++)
		nnone0 += f0[p] == SM_PAYLOAD_NONE;
	if (kind == CK_SET)
		w0[b / 64] |= bit;
	else if (b < 2048 - 64 * nnone0)
		w0[b / 64] &= ~bit;
	for (p = 0; p < 32; p++) {
		if (w1[p] != w0[p])
			CK_FAIL("%s(%zu): slot %zu holds %016llx, reference "
			    "%016llx", kind == CK_SET ? "SET" : "UNSET", b, p,
			    (unsigned long long)w1[p],
			    (unsigned long long)w0[p]);
		if (kind == CK_SET && f1[p] == SM_PAYLOAD_NONE)
			CK_FAIL("SET(%zu) left slot %zu NONE", b, p);
		if (kind == CK_UNSET && p != b / 64 && f1[p] != f0[p])
			CK_FAIL("UNSET(%zu) changed slot %zu's flag", b, p);
	}
	return (true);
}

/* ---- descriptions ---------------------------------------------------- */

static void
ck_describe(const void *cfgv, int node, const void *sv, FILE *f)
{
	static const char *const name[4] = { "ZEROS", "NONE", "MIXED",
		"ONES" };
	const CkCfg *c = cfgv;
	const CkState *st = sv;
	unsigned flags[32];
	uint64_t words[32];
	int s;

	(void)node;
	ck_expand(st->m, flags, words);
	fprintf(f, "  desc=%016llx", (unsigned long long)st->m[0]);
	for (s = c->base; s < c->base + c->slots && s < 32; s++) {
		fprintf(f, " [%d]=%s", s, name[flags[s]]);
		if (flags[s] == SM_PAYLOAD_MIXED)
			fprintf(f, ":%016llx", (unsigned long long)words[s]);
	}
	fprintf(f, "\n");
}

static void
ck_describe_action(const void *cfgv, CmcAction a, FILE *f)
{
	(void)cfgv;
	if (CMC_ACT_KIND(a) == CK_ASSIGN)
		fprintf(f, "ASSIGN(slot %u, value %u)", CMC_ACT_A(a),
		    CMC_ACT_B(a));
	else
		fprintf(f, "%s(%u)", CMC_ACT_KIND(a) == CK_SET ? "SET" :
		    "UNSET", (unsigned)CMC_ACT_D(a));
}

static const CmcCore ck_core = {
	.name = "chunk",
	.state_size = sizeof(CkState),
	.cfg_size = sizeof(CkCfg),
	.cfg_default = ck_cfg_default,
	.cfg_set = ck_cfg_set,
	.nnodes = ck_nnodes,
	.init = ck_init,
	.step = ck_step,
	.describe = ck_describe,
	.direct_actions = ck_actions,
	.describe_action = ck_describe_action,
};

static const CmcProp ck_props[] = {
	CMC_INVARIANT(Canonical, inv_canonical),
	CMC_INVARIANT(Helpers, inv_helpers),
	CMC_INVARIANT(Contains, inv_contains),
	CMC_INVARIANT(Rank, inv_rank),
	CMC_INVARIANT(Select, inv_select),
	CMC_INVARIANT(Scan, inv_scan),
	CMC_INVARIANT(WordSelect, inv_word_select),
	CMC_INVARIANT(ExpandEncode, inv_expand_encode),
	CMC_INVARIANT(ValidImpliesAgree, inv_valid_implies_agree),
	CMC_ACTION_PROPERTY(SetUnset, act_set_unset),
	CMC_WITNESS_PROP(SomeValid, wit_valid),
	CMC_WITNESS_PROP(SomeDisagree, wit_disagree),
};

static const CmcModel ck_model = {
	.name = "chunk",
	.core = &ck_core,
	.props = ck_props,
	.nprops = (int)(sizeof(ck_props) / sizeof(ck_props[0])),
};

/* ==== model "rle": one RLE descriptor ================================= */

/* The brief's boundary values, and the 31-bit field maximum. */
static const uint64_t cr_caps[] = { 1, 63, 64, 65, 2047, 2048, 2049, 4096,
	0x7FFFF800, 0x7FFFFFFF };
#define CR_NCAPS (sizeof(cr_caps) / sizeof(cr_caps[0]))

enum { CR_CAP = 1, CR_LEN = 2 };

typedef struct {
	int top; /* map-level: chunk ends at the top of the universe */
} CrCfg;

typedef struct {
	uint64_t cap;
	uint64_t len;
} CrState;

static void
cr_cfg_default(void *cfgv)
{
	((CrCfg *)cfgv)->top = 0;
}

static int
cr_cfg_set(void *cfgv, const char *k, const char *v)
{
	if (strcmp(k, "top") == 0)
		return (ck_int(v, 0, 1, &((CrCfg *)cfgv)->top));
	return (-1);
}

static void
cr_init(const void *cfg, int node, void *sv)
{
	CrState *st = sv;

	(void)cfg;
	(void)node;
	st->cap = 1;
	st->len = 1;
}

/* Length takes every capacity value and 0. */
static int
cr_actions(const void *cfg, const void *sv, CmcAction *a, int max)
{
	int n = 0;
	size_t i;

	(void)cfg;
	(void)sv;
	for (i = 0; i < CR_NCAPS && n + 2 <= max; i++) {
		a[n++] = CMC_ACT(CR_CAP, i, 0, 0, 0);
		a[n++] = CMC_ACT(CR_LEN, i + 1, 0, 0, 0);
	}
	if (n < max)
		a[n++] = CMC_ACT(CR_LEN, 0, 0, 0, 0);
	return (n);
}

static void
cr_step(const void *cfg, int node, void *sv, const CmcEvent *ev,
    CmcOut *out)
{
	CrState *st = sv;
	const unsigned i = CMC_ACT_A(ev->action);

	(void)cfg;
	(void)node;
	out->n = 0;
	if (CMC_ACT_KIND(ev->action) == CR_CAP)
		st->cap = cr_caps[i];
	else
		st->len = i == 0 ? 0 : cr_caps[i - 1];
}

/* The descriptor written independently of sm.c: 2#01, capacity, length. */
static uint64_t
cr_desc(const CrState *st)
{
	return ((UINT64_C(1) << 62) | (st->cap << 31) | st->len);
}

/* The chunk starts on a chunk boundary; with top=1 as high as its
 * capacity allows. */
static uint64_t
cr_start(const CrCfg *c, const CrState *st)
{
	return (c->top ? (UINT64_MAX - st->cap + 1) & ~UINT64_C(2047) : 0);
}

static bool
cr_valid_shape(const CrState *st)
{
	return (st->len >= 1 && st->len <= st->cap);
}

/* Chunk-relative query points around 0, the word and chunk edges, the
 * end of the run and the capacity. */
static size_t
cr_points(const CrState *st, uint64_t *pt)
{
	const uint64_t edge[] = { 0, 1, 62, 63, 64, 65, 2046, 2047, 2048,
		2049, 4095, 4096 };
	size_t n = 0;
	size_t i;

	for (i = 0; i < sizeof(edge) / sizeof(edge[0]); i++)
		pt[n++] = edge[i];
	if (st->len > 0)
		pt[n++] = st->len - 1;
	pt[n++] = st->len;
	pt[n++] = st->len + 1;
	pt[n++] = st->cap - 1;
	pt[n++] = st->cap;
	pt[n++] = st->cap + 1;
	return (ck_sort_unique(pt, n));
}

/* Select arguments around the length, the unset count and the
 * capacity. */
static size_t
cr_nset(const CrState *st, uint64_t *ns)
{
	const uint64_t unset = st->len < st->cap ? st->cap - st->len : 0;
	const uint64_t base[] = { 0, 1, st->len, st->len + 1, unset,
		unset + 1, st->cap, st->cap + 1 };
	size_t n = 0;
	size_t i;

	for (i = 0; i < sizeof(base) / sizeof(base[0]); i++) {
		ns[n++] = base[i];
		if (base[i] > 0)
			ns[n++] = base[i] - 1;
	}
	return (ck_sort_unique(ns, n));
}

/* The RLE accessors, the descriptor the library's setters write, and the
 * helpers; checked on every capacity and length pair. */
static bool
inv_rle_helpers(const CmcWorld *w, CmcWhy *why)
{
	const CrCfg *c = cmc_cfg(w);
	const CrState *st = cmc_node(w, 0);
	uint64_t d = cr_desc(st);
	uint64_t made = 0;
	const uint64_t start = cr_start(c, st);
	const uint64_t end = st->cap > UINT64_MAX - start ? UINT64_MAX :
	    start + st->cap;
	__sm_chunk_t chunk;
	size_t bv;

	__sm_chunk_init(&chunk, (uint8_t *)&made);
	__sm_chunk_set_rle(&chunk);
	__sm_chunk_rle_set_capacity(&chunk, (size_t)st->cap);
	__sm_chunk_rle_set_length(&chunk, (size_t)st->len);
	if (made != d)
		CK_FAIL("the setters wrote %016llx, reference %016llx",
		    (unsigned long long)made, (unsigned long long)d);
	__sm_chunk_init(&chunk, (uint8_t *)&d);
	if (!__sm_chunk_is_rle(&chunk) || !SM_IS_CHUNK_RLE(&chunk))
		CK_FAIL("not recognized as RLE");
	if (__sm_chunk_rle_get_capacity(&chunk) != st->cap ||
	    __sm_chunk_get_capacity(&chunk) != st->cap ||
	    __sm_chunk_rle_get_length(&chunk) != st->len)
		CK_FAIL("capacity/length read back wrong");
	if (__sm_chunk_get_size(&chunk) != 8)
		CK_FAIL("__sm_chunk_get_size %zu", __sm_chunk_get_size(&chunk));
	for (bv = 0; bv < 34; bv++)
		if (__sm_chunk_get_position(&chunk, bv) != 0)
			CK_FAIL("__sm_chunk_get_position(%zu) != 0", bv);
	if (__sm_chunk_popcount(&chunk) != st->len ||
	    __sm_chunk_get_run_length(&chunk) != st->len)
		CK_FAIL("popcount %zu run length %zu, reference %llu",
		    __sm_chunk_popcount(&chunk),
		    __sm_chunk_get_run_length(&chunk),
		    (unsigned long long)st->len);
	if (__sm_chunk_is_empty_any(&chunk) != (st->len == 0))
		CK_FAIL("__sm_chunk_is_empty_any");
	if (__sm_chunk_window_end(&chunk, start) != end)
		CK_FAIL("__sm_chunk_window_end %llu, reference %llu",
		    (unsigned long long)__sm_chunk_window_end(&chunk, start),
		    (unsigned long long)end);
	return (true);
}

/* __sm_chunk_scan of an RLE chunk at skips that deliver at most a few
 * thousand indices: it delivers [skip, length) and returns the number
 * it skipped. */
static bool
cr_scan(const CrState *st, const __sm_chunk_t *chunk, CmcWhy *why)
{
	const uint64_t L = st->len;
	const uint64_t skips[6] = { L <= 4096 ? 0 : L, L > 0 ? L - 1 : 0,
		L > 64 ? L - 64 : 0, L > 65 ? L - 65 : 0, L, L + 1 };
	CkScan *sc = malloc(sizeof(*sc));
	size_t i;
	size_t k;
	bool ok = true;

	if (sc == NULL)
		CK_FAIL("out of memory");
	for (i = 0; ok && i < 6; i++) {
		const uint64_t want = skips[i] < L ? skips[i] : L;
		size_t got;

		sc->n = 0;
		sc->overflow = false;
		got = __sm_chunk_scan(chunk, 2048, ck_scan_cb,
		    (size_t)skips[i], sc);
		if (got != want || sc->overflow || sc->n != L - want) {
			cmc_why(why, "RLE scan(skip %llu) skipped %zu delivered "
			    "%zu", (unsigned long long)skips[i], got, sc->n);
			ok = false;
		}
		for (k = 0; ok && k < sc->n; k++) {
			if (sc->v[k] != 2048 + want + k) {
				cmc_why(why, "RLE scan(skip %llu)[%zu] = %llu",
				    (unsigned long long)skips[i], k,
				    (unsigned long long)sc->v[k]);
				ok = false;
			}
		}
	}
	free(sc);
	return (ok);
}

/* __sm_chunk_is_set, rank (both values) and select (both values) on
 * every RLE chunk sm_validate admits (1 <= length <= capacity); is_set
 * on every chunk. */
static bool
inv_rle_queries(const CmcWorld *w, CmcWhy *why)
{
	const CrState *st = cmc_node(w, 0);
	/* A second word so the compiler can see the sparse branch of
	 * __sm_chunk_is_set stays in bounds; an RLE chunk never reads it. */
	uint64_t d[2] = { cr_desc(st), 0 };
	const uint64_t L = st->len;
	const uint64_t C = st->cap;
	__sm_chunk_t chunk;
	uint64_t pt[PT_MAX];
	uint64_t ns[NS_MAX];
	const size_t np = cr_points(st, pt);
	size_t nn;
	size_t i;
	size_t j;

	__sm_chunk_init(&chunk, (uint8_t *)d);
	for (i = 0; i < np; i++)
		if (__sm_chunk_is_set(&chunk, (size_t)pt[i]) != (pt[i] < L))
			CK_FAIL("__sm_chunk_is_set(%llu)",
			    (unsigned long long)pt[i]);
	if (!cr_valid_shape(st))
		return (true);
	for (i = 0; i < np; i++) {
		for (j = i; j < np; j++) {
			const uint64_t lo = pt[i];
			const uint64_t hi = pt[j] < C ? pt[j] : C - 1;
			const uint64_t in = lo > hi ? 0 : hi - lo + 1;
			const uint64_t w1 = lo > hi || lo >= L ? 0 :
			    (hi < L ? hi : L - 1) - lo + 1;
			__sm_chunk_rank_t rk;

			if (__sm_chunk_rank(&rk, true, &chunk, (size_t)pt[i],
			        (size_t)pt[j]) != w1 ||
			    __sm_chunk_rank(&rk, false, &chunk, (size_t)pt[i],
			        (size_t)pt[j]) != in - w1)
				CK_FAIL("rank[%llu, %llu], reference %llu/%llu",
				    (unsigned long long)pt[i],
				    (unsigned long long)pt[j],
				    (unsigned long long)w1,
				    (unsigned long long)(in - w1));
		}
	}
	nn = cr_nset(st, ns);
	for (i = 0; i < nn; i++) {
		const ssize_t n = (ssize_t)ns[i];
		ssize_t off1 = n;
		ssize_t off0 = n;
		const size_t g1 = __sm_chunk_select(&chunk, n, &off1, true);
		const size_t g0 = __sm_chunk_select(&chunk, n, &off0, false);
		const bool f1 = ns[i] < L;
		const bool f0 = ns[i] < C - L;

		if (g1 != (f1 ? ns[i] : C) ||
		    off1 != (f1 ? -1 : n - (ssize_t)L))
			CK_FAIL("select1(%zd) = %zu off %zd", n, g1, off1);
		if (g0 != (f0 ? L + ns[i] : C) ||
		    off0 != (f0 ? -1 : n - (ssize_t)(C - L)))
			CK_FAIL("select0(%zd) = %zu off %zd", n, g0, off0);
	}
	return (cr_scan(st, &chunk, why));
}

/* The map, reference set and queries of the map-level property for the
 * RLE chunk in world w: the members are [start, start + length). */
static void
cr_world_map(const CmcWorld *w, CkMap *cm, CkSet *s, CkQuery *q)
{
	const CrCfg *c = cmc_cfg(w);
	const CrState *st = cmc_node(w, 0);
	const uint64_t start = cr_start(c, st);
	const uint64_t d = cr_desc(st);
	uint64_t rel[PT_MAX];
	size_t nrel;

	iv_init(s);
	if (st->len > 0)
		iv_add(s, start, start + st->len - 1);
	ck_map(cm, start, &d, 1);
	nrel = cr_points(st, rel);
	q->np = ck_abs_points(start, st->cap, rel, nrel, q->pt);
	memcpy(q->pr, q->pt, q->np * sizeof(q->pt[0]));
	q->npr = q->np;
	q->n1 = cr_nset(st, q->ns1);
	q->n0 = cr_nset(st, q->ns0);
	ck_shift_ns0(q, start, iv_card(s));
}

static bool
inv_rle_valid_implies_agree(const CmcWorld *w, CmcWhy *why)
{
	CkMap cm;
	CkSet s;
	CkQuery q;

	cr_world_map(w, &cm, &s, &q);
	return (ck_valid_implies_agree(&cm, &s, &q, why));
}

/* Witnesses as for the sparse model: an accepted nonempty RLE chunk, and
 * a nonempty one some reader disagrees on. */
static bool
wit_rle_valid(const CmcWorld *w, CmcWhy *why)
{
	CkMap cm;
	CkSet s;
	CkQuery q;

	(void)why;
	cr_world_map(w, &cm, &s, &q);
	return (iv_card(&s) > 0 && sm_validate(&cm.map));
}

static bool
wit_rle_disagree(const CmcWorld *w, CmcWhy *why)
{
	CkMap cm;
	CkSet s;
	CkQuery q;
	CmcWhy dis;

	(void)why;
	cr_world_map(w, &cm, &s, &q);
	return (iv_card(&s) > 0 && !ck_readers_agree(&cm, &s, &q, false, &dis));
}

static void
cr_describe(const void *cfg, int node, const void *sv, FILE *f)
{
	const CrState *st = sv;

	(void)cfg;
	(void)node;
	fprintf(f, "  RLE capacity=%llu length=%llu\n",
	    (unsigned long long)st->cap, (unsigned long long)st->len);
}

static void
cr_describe_action(const void *cfg, CmcAction a, FILE *f)
{
	const unsigned i = CMC_ACT_A(a);

	(void)cfg;
	if (CMC_ACT_KIND(a) == CR_CAP)
		fprintf(f, "capacity := %llu", (unsigned long long)cr_caps[i]);
	else
		fprintf(f, "length := %llu",
		    (unsigned long long)(i == 0 ? 0 : cr_caps[i - 1]));
}

static const CmcCore cr_core = {
	.name = "rle",
	.state_size = sizeof(CrState),
	.cfg_size = sizeof(CrCfg),
	.cfg_default = cr_cfg_default,
	.cfg_set = cr_cfg_set,
	.nnodes = ck_nnodes,
	.init = cr_init,
	.step = cr_step,
	.describe = cr_describe,
	.direct_actions = cr_actions,
	.describe_action = cr_describe_action,
};

static const CmcProp cr_props[] = {
	CMC_INVARIANT(RleHelpers, inv_rle_helpers),
	CMC_INVARIANT(RleQueries, inv_rle_queries),
	CMC_INVARIANT(ValidImpliesAgree, inv_rle_valid_implies_agree),
	CMC_WITNESS_PROP(SomeValid, wit_rle_valid),
	CMC_WITNESS_PROP(SomeDisagree, wit_rle_disagree),
};

static const CmcModel cr_model = {
	.name = "rle",
	.core = &cr_core,
	.props = cr_props,
	.nprops = (int)(sizeof(cr_props) / sizeof(cr_props[0])),
};

int
main(int argc, char **argv)
{
	static const CmcModelEntry models[] = {
		{ "chunk", &ck_model },
		{ "rle", &cr_model },
	};

	return (cmc_main(argc, argv, models, 2));
}
