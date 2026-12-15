/* SPDX-License-Identifier: MIT
 *
 * tests/fuzz/fuzz_ops.c: libFuzzer target that runs an operation
 * program against two C maps and an interval-set oracle.
 *
 * The input bytes are a program.  Each step reads an opcode and its
 * operands from the input and applies one operation to map A (and
 * sometimes B): add, remove, assign, ranges (add, remove, flip), bulk
 * add, set operations with B (allocating and in place), split, offset,
 * extract, pop, clear, copy, the constructors, a serialize round trip
 * in both byte orders and through sm_open_copy, and a shrink of A's
 * buffer to a tight capacity.  Queries are checked against the oracle:
 * contains, rank and select for both values, the batched forms,
 * minimum, maximum, next and prev, span, the fused cardinalities, the
 * predicates, sm_compare, the locator, and the lazy a OP b iteration.
 * After every mutation the map must pass sm_validate and hold exactly
 * the oracle's members (its cardinality matches and every oracle
 * interval is fully set, which together leave no room for a stray
 * member).
 *
 * The oracle is a sorted list of disjoint half-open intervals, so a
 * 2^31-bit range costs one entry.  A mutating call that reports ENOSPC
 * must leave the map's members unchanged; the harness then grows the
 * buffer and retries, so tight buffers are exercised without losing
 * the program.  Byte-for-byte equality on ENOSPC is WP-H1's check
 * (tests/test_enospc_fuzz.c), not this one.
 *
 * A violation prints the step, the operation and both answers, then
 * aborts so libFuzzer saves the input.
 */
#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>

#include <sm.h>

#define MAX_STEPS 160
#define MAX_IVS 2048 /* oracle intervals; bigger programs stop early */
#define LIST_LIMIT 4096
#define TOP UINT64_MAX /* 2^64 - 1: never a member */

static const char *cur_op = "start";
static int cur_step;

#define CHECK(cond, ...)                                                  \
	do {                                                              \
		if (!(cond)) {                                            \
			fprintf(stderr, "fuzz_ops: step %d op %s: %s:%d: ",\
			    cur_step, cur_op, __FILE__, __LINE__);        \
			fprintf(stderr, __VA_ARGS__);                     \
			fprintf(stderr, "\n");                            \
			abort();                                          \
		}                                                         \
	} while (0)

#define U(x) ((unsigned long long)(x))

/* ---------------------------------------------------------------------
 * Interval-set oracle
 * ------------------------------------------------------------------- */

typedef struct {
	uint64_t lo;
	uint64_t hi; /* exclusive, at most TOP */
} iv_t;

typedef struct {
	iv_t *v;
	size_t n;
	size_t cap;
} ivs_t;

enum { OP_OR, OP_AND, OP_ANDNOT, OP_XOR };

static void
ivs_free(ivs_t *s)
{
	free(s->v);
	s->v = NULL;
	s->n = s->cap = 0;
}

/* Append [lo, hi) after everything in s, merging an adjacent interval. */
static void
ivs_emit(ivs_t *s, uint64_t lo, uint64_t hi)
{
	if (lo >= hi)
		return;
	if (s->n > 0 && s->v[s->n - 1].hi == lo) {
		s->v[s->n - 1].hi = hi;
		return;
	}
	if (s->n == s->cap) {
		s->cap = s->cap ? 2 * s->cap : 16;
		s->v = realloc(s->v, s->cap * sizeof(iv_t));
		CHECK(s->v != NULL, "oracle out of memory");
	}
	s->v[s->n].lo = lo;
	s->v[s->n].hi = hi;
	s->n++;
}

static bool
op_apply(int op, bool a, bool b)
{
	switch (op) {
	case OP_OR:
		return (a || b);
	case OP_AND:
		return (a && b);
	case OP_ANDNOT:
		return (a && !b);
	default:
		return (a != b);
	}
}

/*
 * out = a OP b, by a sweep over the interval boundaries of both sets.
 * Between two consecutive boundaries membership is constant on both
 * sides, so the result is constant there too.
 */
static void
ivs_combine(const ivs_t *a, const ivs_t *b, int op, ivs_t *out)
{
	size_t i = 0, j = 0;
	bool ina = false, inb = false;
	uint64_t x = 0;

	out->n = 0;
	for (;;) {
		const bool ha = i < a->n, hb = j < b->n;
		uint64_t na = 0, nb = 0, p;

		if (!ha && !hb)
			break;
		if (ha)
			na = ina ? a->v[i].hi : a->v[i].lo;
		if (hb)
			nb = inb ? b->v[j].hi : b->v[j].lo;
		p = !ha ? nb : !hb ? na : (na < nb ? na : nb);
		if (op_apply(op, ina, inb))
			ivs_emit(out, x, p);
		x = p;
		if (ha && na == p) {
			if (ina)
				i++;
			ina = !ina;
		}
		if (hb && nb == p) {
			if (inb)
				j++;
			inb = !inb;
		}
	}
}

/* s = s OP [lo, hi). */
static void
ivs_range(ivs_t *s, uint64_t lo, uint64_t hi, int op)
{
	ivs_t r = { NULL, 0, 0 }, out = { NULL, 0, 0 };

	ivs_emit(&r, lo, hi);
	ivs_combine(s, &r, op, &out);
	ivs_free(&r);
	ivs_free(s);
	*s = out;
}

static void
ivs_copy(ivs_t *dst, const ivs_t *src)
{
	size_t i;

	dst->n = 0;
	for (i = 0; i < src->n; i++)
		ivs_emit(dst, src->v[i].lo, src->v[i].hi);
}

static uint64_t
ivs_card(const ivs_t *s)
{
	uint64_t c = 0;
	size_t i;

	for (i = 0; i < s->n; i++)
		c += s->v[i].hi - s->v[i].lo;
	return (c);
}

static bool
ivs_contains(const ivs_t *s, uint64_t x)
{
	size_t i;

	for (i = 0; i < s->n && s->v[i].lo <= x; i++)
		if (x < s->v[i].hi)
			return (true);
	return (false);
}

/* Members in the inclusive range [x, y]. */
static uint64_t
ivs_count(const ivs_t *s, uint64_t x, uint64_t y)
{
	uint64_t c = 0;
	size_t i;

	if (x > y)
		return (0);
	if (y == TOP)
		y = TOP - 1; /* TOP is never a member */
	for (i = 0; i < s->n; i++) {
		const uint64_t lo = s->v[i].lo > x ? s->v[i].lo : x;
		const uint64_t hi = s->v[i].hi - 1 < y ? s->v[i].hi - 1 : y;
		if (lo <= hi)
			c += hi - lo + 1;
	}
	return (c);
}

/* The n'th (0-based) member, or TOP. */
static uint64_t
ivs_select1(const ivs_t *s, uint64_t n)
{
	size_t i;

	for (i = 0; i < s->n; i++) {
		const uint64_t len = s->v[i].hi - s->v[i].lo;
		if (n < len)
			return (s->v[i].lo + n);
		n -= len;
	}
	return (TOP);
}

/* The n'th (0-based) non-member in [0, 2^64 - 1), or TOP. */
static uint64_t
ivs_select0(const ivs_t *s, uint64_t n)
{
	uint64_t prev = 0;
	size_t i;

	for (i = 0; i < s->n; i++) {
		const uint64_t gap = s->v[i].lo - prev;
		if (n < gap)
			return (prev + n);
		n -= gap;
		prev = s->v[i].hi;
	}
	return (n < TOP - prev ? prev + n : TOP);
}

/* The lowest member > p (p == TOP: the lowest member), or TOP. */
static uint64_t
ivs_next(const ivs_t *s, uint64_t p)
{
	const uint64_t want = p == TOP ? 0 : p + 1;
	size_t i;

	for (i = 0; i < s->n; i++) {
		if (s->v[i].hi > want)
			return (s->v[i].lo > want ? s->v[i].lo : want);
	}
	return (TOP);
}

/* The highest member < p, or TOP. */
static uint64_t
ivs_prev(const ivs_t *s, uint64_t p)
{
	size_t i = s->n;

	while (i > 0) {
		i--;
		if (s->v[i].lo < p)
			return (s->v[i].hi - 1 < p - 1 ? s->v[i].hi - 1 : p - 1);
	}
	return (TOP);
}

/* sm_span's answer: the first q >= start with [q, q + len) all value. */
static uint64_t
ivs_span(const ivs_t *s, uint64_t start, uint64_t len, bool value)
{
	uint64_t prev = 0;
	size_t i;

	if (value) {
		for (i = 0; i < s->n; i++) {
			const uint64_t q = s->v[i].lo > start ? s->v[i].lo : start;
			if (q < s->v[i].hi && s->v[i].hi - q >= len)
				return (q);
		}
		return (TOP);
	}
	/* The gaps; the last one runs to 2^64 (TOP is a non-member), but
	 * a span never starts at TOP. */
	for (i = 0; i <= s->n; i++) {
		const uint64_t q = prev > start ? prev : start;
		if (i < s->n) {
			if (q < s->v[i].lo && s->v[i].lo - q >= len)
				return (q);
			prev = s->v[i].hi;
		} else if (q < TOP && len - 1 <= TOP - q) {
			return (q);
		}
	}
	return (TOP);
}

/* Shift every member by off, dropping those below 0. */
static void
ivs_shift(const ivs_t *s, ssize_t off, ivs_t *out)
{
	size_t i;

	out->n = 0;
	for (i = 0; i < s->n; i++) {
		uint64_t lo = s->v[i].lo, hi = s->v[i].hi;
		if (off >= 0) {
			ivs_emit(out, lo + (uint64_t)off, hi + (uint64_t)off);
		} else {
			const uint64_t neg = (uint64_t)(-(off + 1)) + 1;
			if (hi <= neg)
				continue;
			lo = lo > neg ? lo - neg : 0;
			ivs_emit(out, lo, hi - neg);
		}
	}
}

/* ---------------------------------------------------------------------
 * Program reader
 * ------------------------------------------------------------------- */

typedef struct {
	const uint8_t *p;
	size_t n;
	size_t i;
} rd_t;

static uint64_t
get(rd_t *r, int bytes)
{
	uint64_t v = 0;
	int k;

	for (k = 0; k < bytes; k++) {
		v <<= 8;
		if (r->i < r->n)
			v |= r->p[r->i++];
	}
	return (v);
}

static bool
rd_done(const rd_t *r)
{
	return (r->i >= r->n);
}

static uint64_t
sat_add(uint64_t a, uint64_t b)
{
	return (a > TOP - b ? TOP : a + b);
}

/* An index near an interesting region, or near an oracle boundary. */
static uint64_t
pick_idx(rd_t *r, const ivs_t *o)
{
	static const uint64_t base[8] = { 0, 2048 * 3,
		(UINT64_C(1) << 31) - 2048, UINT64_C(1) << 32,
		UINT64_C(1) << 43, UINT64_C(1) << 63, TOP - (UINT64_C(1) << 20),
		TOP - 4 * 2048 };
	const uint64_t sel = get(r, 1);
	uint64_t off;

	if ((sel >> 5) == 7 && o->n > 0) {
		const iv_t *v = &o->v[get(r, 1) % o->n];
		switch (sel & 3) {
		case 0:
			return (v->lo);
		case 1:
			return (v->hi - 1);
		case 2:
			return (v->hi);
		default:
			return (v->lo - 1);
		}
	}
	switch ((sel >> 3) & 3) {
	case 0:
		off = get(r, 1);
		break;
	case 1:
		off = get(r, 2);
		break;
	case 2:
		off = (get(r, 1) % 5) * 2048 + (get(r, 1) & 1) * 2047;
		break;
	default:
		off = get(r, 4);
		break;
	}
	return (sat_add(base[sel & 7], off));
}

static uint64_t
pick_len(rd_t *r)
{
	switch (get(r, 1) % 8) {
	case 0:
	case 1:
	case 2:
		return (1 + get(r, 1));
	case 3:
		return (2047 + get(r, 1) % 3);
	case 4:
		return (1 + get(r, 2));
	case 5:
		return ((UINT64_C(1) << 31) + 77);
	case 6:
		return (2048 * (1 + get(r, 1) % 40));
	default:
		return (64 * (1 + get(r, 1) % 33));
	}
}

/* ---------------------------------------------------------------------
 * Checks against the oracle
 * ------------------------------------------------------------------- */

/* What a size_t count returns for a 64-bit count: the count itself, or
 * SIZE_MAX on ILP32 when it does not fit. */
static uint64_t
sat(uint64_t n)
{
	return (n > SIZE_MAX ? SIZE_MAX : n);
}

/* m holds exactly o's members (NULL is the empty map). */
static void
check_equal(const char *what, sm_t *m, const ivs_t *o)
{
	size_t i;

	if (m == NULL) {
		CHECK(o->n == 0, "%s: NULL map, oracle has %llu members", what,
		    U(ivs_card(o)));
		return;
	}
	CHECK(sm_validate(m), "%s: map fails sm_validate", what);
	CHECK(sm_cardinality(m) == sat(ivs_card(o)),
	    "%s: cardinality %llu, oracle %llu", what, U(sm_cardinality(m)),
	    U(ivs_card(o)));
	for (i = 0; i < o->n; i++) {
		const uint64_t lo = o->v[i].lo, hi = o->v[i].hi;
		CHECK(sm_rank(m, lo, hi - 1, true) == sat(hi - lo),
		    "%s: [%llu, %llu) holds %llu members, oracle all", what,
		    U(lo), U(hi), U(sm_rank(m, lo, hi - 1, true)));
	}
}

/* sm_rank's unset count: the width minus the set count, saturated. */
static uint64_t
want_rank0(const ivs_t *o, uint64_t x, uint64_t y)
{
	uint64_t width;

	if (x > y)
		return (0);
	width = (y - x == TOP) ? UINT64_MAX : y - x + 1;
	return (sat(width - ivs_count(o, x, y)));
}

/* Point queries at p on m against o. */
static void
check_point(sm_t *m, const ivs_t *o, uint64_t p, uint64_t q)
{
	const uint64_t x = p < q ? p : q, y = p < q ? q : p;
	const uint64_t card = ivs_card(o);
	const uint64_t r = ivs_count(o, 0, p);
	sm_cursor_t cur = SM_CURSOR_INIT;

	CHECK(sm_contains(m, p, NULL) == ivs_contains(o, p),
	    "contains(%llu)", U(p));
	CHECK(sm_contains(m, p, &cur) == ivs_contains(o, p),
	    "cursor contains(%llu)", U(p));
	CHECK(sm_rank(m, x, y, true) == sat(ivs_count(o, x, y)),
	    "rank1 [%llu, %llu] = %llu, oracle %llu", U(x), U(y),
	    U(sm_rank(m, x, y, true)), U(ivs_count(o, x, y)));
	CHECK(sm_rank(m, x, y, false) == want_rank0(o, x, y),
	    "rank0 [%llu, %llu] = %llu, oracle %llu", U(x), U(y),
	    U(sm_rank(m, x, y, false)), U(want_rank0(o, x, y)));
	CHECK(sm_select(m, r, true) == ivs_select1(o, r), "select1(%llu)",
	    U(r));
	CHECK(sm_select(m, q % (card + 2), true) ==
	    ivs_select1(o, q % (card + 2)), "select1(%llu)", U(q % (card + 2)));
	CHECK(sm_select(m, p, false) == ivs_select0(o, p),
	    "select0(%llu) = %llu, oracle %llu", U(p),
	    U(sm_select(m, p, false)), U(ivs_select0(o, p)));
	CHECK(sm_select(m, q & 0xFFFF, false) == ivs_select0(o, q & 0xFFFF),
	    "select0(%llu)", U(q & 0xFFFF));
	CHECK(sm_next_member(m, p, NULL) == ivs_next(o, p), "next(%llu)",
	    U(p));
	CHECK(sm_prev_member(m, p, NULL) == ivs_prev(o, p),
	    "prev(%llu) = %llu, oracle %llu", U(p),
	    U(sm_prev_member(m, p, NULL)), U(ivs_prev(o, p)));
	CHECK(sm_minimum(m) == (card ? ivs_select1(o, 0) : 0), "minimum");
	CHECK(sm_maximum(m) == (card ? ivs_select1(o, card - 1) : 0),
	    "maximum");
	CHECK(sm_is_empty(m) == (card == 0), "is_empty");
}

/* sm_span at start for a short length, both values. */
static void
check_span(sm_t *m, const ivs_t *o, uint64_t start, uint64_t len)
{
	/* C steps select by select through spans that are too short;
	 * keep the walk bounded. */
	if (o->n > 256)
		return;
	CHECK(sm_span(m, start, (size_t)len, true) ==
	    ivs_span(o, start, len, true), "span(%llu, %llu, true) = %llu, "
	    "oracle %llu", U(start), U(len), U(sm_span(m, start, (size_t)len,
	    true)), U(ivs_span(o, start, len, true)));
	CHECK(sm_span(m, start, (size_t)len, false) ==
	    ivs_span(o, start, len, false), "span(%llu, %llu, false) = %llu, "
	    "oracle %llu", U(start), U(len), U(sm_span(m, start, (size_t)len,
	    false)), U(ivs_span(o, start, len, false)));
}

/* sm_compare's sign from the oracles: lexicographic member order. */
static int
want_compare(const ivs_t *a, const ivs_t *b)
{
	ivs_t d = { NULL, 0, 0 };
	uint64_t x;
	int r;

	ivs_combine(a, b, OP_XOR, &d);
	if (d.n == 0) {
		ivs_free(&d);
		return (0);
	}
	x = d.v[0].lo;
	ivs_free(&d);
	if (ivs_contains(a, x))
		r = ivs_next(b, x) != TOP ? -1 : 1;
	else
		r = ivs_next(a, x) != TOP ? 1 : -1;
	return (r);
}

static int
sign(int v)
{
	return ((v > 0) - (v < 0));
}

/* Fused cardinalities and predicates of A and B. */
static void
check_pair(const sm_t *a, const sm_t *b, const ivs_t *oa, const ivs_t *ob)
{
	ivs_t u = { NULL, 0, 0 }, n = { NULL, 0, 0 }, d = { NULL, 0, 0 },
	      x = { NULL, 0, 0 }, e = { NULL, 0, 0 };
	sm_subset_relation_t rel;

	ivs_combine(oa, ob, OP_OR, &u);
	ivs_combine(oa, ob, OP_AND, &n);
	ivs_combine(oa, ob, OP_ANDNOT, &d);
	ivs_combine(oa, ob, OP_XOR, &x);
	ivs_combine(ob, oa, OP_ANDNOT, &e);
	CHECK(sm_union_cardinality(a, b) == sat(ivs_card(&u)),
	    "union_cardinality");
	CHECK(sm_intersection_cardinality(a, b) == sat(ivs_card(&n)),
	    "intersection_cardinality %llu, oracle %llu",
	    U(sm_intersection_cardinality(a, b)), U(ivs_card(&n)));
	CHECK(sm_difference_cardinality(a, b) == sat(ivs_card(&d)),
	    "difference_cardinality");
	CHECK(sm_xor_cardinality(a, b) == sat(ivs_card(&x)),
	    "xor_cardinality");
	CHECK(sm_nonempty_difference(a, b) == (d.n > 0), "nonempty_difference");
	CHECK(sm_overlap(a, b) == (n.n > 0), "overlap");
	CHECK(sm_is_subset(a, b) == (d.n == 0), "is_subset");
	CHECK(sm_is_superset(a, b) == (e.n == 0), "is_superset");
	CHECK(sm_equals(a, b) == (x.n == 0), "equals");
	CHECK(sign(sm_compare(a, b)) == want_compare(oa, ob),
	    "compare = %d, oracle %d", sm_compare(a, b), want_compare(oa, ob));
	rel = sm_subset_compare(a, b);
	CHECK(rel == (x.n == 0 ? SM_REL_EQUAL : d.n == 0 ? SM_REL_SUBSET_A :
	    e.n == 0 ? SM_REL_SUBSET_B : SM_REL_DIFFERENT), "subset_compare");
	if (x.n == 0)
		CHECK(sm_hash(a) == sm_hash(b), "equal maps hash differently");
	ivs_free(&u);
	ivs_free(&n);
	ivs_free(&d);
	ivs_free(&x);
	ivs_free(&e);
}

/* ---------------------------------------------------------------------
 * Mutations with ENOSPC retry
 * ------------------------------------------------------------------- */

enum { M_ADD, M_REMOVE, M_ADD_RANGE, M_REMOVE_RANGE, M_FLIP_RANGE,
	M_ASSIGN0, M_ASSIGN1 };

/*
 * One call; true on success.  A point call returns its index on
 * success and SM_IDX_MAX on failure, so at a == SM_IDX_MAX (always
 * rejected) the return value alone cannot tell; errno does.
 */
static bool
mut_once(sm_t *m, int kind, uint64_t a, uint64_t b)
{
	switch (kind) {
	case M_ADD:
		return (sm_add(m, a) == a && a != TOP);
	case M_REMOVE:
		return (sm_remove(m, a) == a && a != TOP);
	case M_ADD_RANGE:
		return (sm_add_range(m, a, b));
	case M_REMOVE_RANGE:
		return (sm_remove_range(m, a, b));
	case M_FLIP_RANGE:
		return (sm_flip_range(m, a, b));
	case M_ASSIGN0:
		return (sm_assign(m, a, false) == a && a != TOP);
	default:
		return (sm_assign(m, a, true) == a && a != TOP);
	}
}

/*
 * Give *mp room after an ENOSPC: twice its used size plus 4 KiB, or
 * double its capacity when it already has that much.  Sizing from the
 * used bytes keeps a map that is not the full one (sm_split's source
 * when the destination is short) from doubling on every retry.
 */
static void
grow(sm_t **mp)
{
	const size_t used = sm_get_size(*mp);
	const size_t cap = sm_get_capacity(*mp);
	const size_t want = 2 * used + 4096 > cap ? 2 * used + 4096 : 2 * cap;
	sm_t *g = sm_set_data_size(*mp, NULL, want);

	CHECK(g != NULL, "sm_set_data_size failed to grow");
	*mp = g;
}

/*
 * Apply a point or range mutation to *mp.  ENOSPC must leave the
 * members as they were; the buffer then doubles and the call repeats.
 * Returns false when the call is rejected with EINVAL (an index of
 * 2^64 - 1), which must also leave the map unchanged.
 */
static bool
mutate(sm_t **mp, int kind, uint64_t a, uint64_t b)
{
	int tries;

	for (tries = 0;; tries++) {
		sm_t *snap = sm_copy(*mp);
		int err;

		CHECK(snap != NULL, "sm_copy failed");
		errno = 0;
		if (mut_once(*mp, kind, a, b)) {
			sm_free(snap);
			return (true);
		}
		err = errno;
		CHECK(sm_validate(*mp), "failed call left an invalid map");
		CHECK(sm_equals(*mp, snap), "failed call (errno %d) changed "
		    "the members", err);
		sm_free(snap);
		if (err == EINVAL)
			return (false);
		CHECK(err == ENOSPC, "failed with errno %d", err);
		CHECK(tries < 40, "still ENOSPC after 40 grows");
		grow(mp);
	}
}

/* Mirror a successful mutation into the oracle. */
static void
mutate_oracle(ivs_t *o, int kind, uint64_t a, uint64_t b)
{
	switch (kind) {
	case M_ADD:
	case M_ASSIGN1:
		ivs_range(o, a, a + 1, OP_OR);
		break;
	case M_REMOVE:
	case M_ASSIGN0:
		ivs_range(o, a, a + 1, OP_ANDNOT);
		break;
	case M_ADD_RANGE:
		ivs_range(o, a, b, OP_OR);
		break;
	case M_REMOVE_RANGE:
		ivs_range(o, a, b, OP_ANDNOT);
		break;
	default:
		ivs_range(o, a, b, OP_XOR);
		break;
	}
}

/* ---------------------------------------------------------------------
 * The program state and its operations
 * ------------------------------------------------------------------- */

typedef struct {
	sm_t *m[2];
	ivs_t o[2];
} state_t;

/* Replace map k (and its oracle) with r and its oracle ro. */
static void
replace(state_t *s, int k, sm_t *r, ivs_t *ro)
{
	if (r == NULL)
		r = sm_create(64);
	CHECK(r != NULL, "sm_create failed");
	sm_free(s->m[k]);
	s->m[k] = r;
	ivs_free(&s->o[k]);
	s->o[k] = *ro;
	ro->v = NULL;
	ro->n = ro->cap = 0;
}

static void
do_point_or_range(state_t *s, rd_t *r, int kind)
{
	const uint64_t lo = pick_idx(r, &s->o[0]);
	const uint64_t hi = sat_add(lo, pick_len(r));
	const bool point = kind == M_ADD || kind == M_REMOVE ||
	    kind == M_ASSIGN0 || kind == M_ASSIGN1;
	bool ok;

	ok = mutate(&s->m[0], kind, lo, hi);
	CHECK(ok == !(point && lo == TOP), "EINVAL mismatch at %llu", U(lo));
	if (ok)
		mutate_oracle(&s->o[0], kind, lo, hi);
	check_equal("after mutation", s->m[0], &s->o[0]);
}

/* Set operation of A and B; the result replaces A or is dropped. */
static void
do_setop(state_t *s, rd_t *r)
{
	static const int ops[4] = { OP_OR, OP_AND, OP_ANDNOT, OP_XOR };
	const uint64_t sel = get(r, 1);
	const int op = ops[sel & 3];
	const int swap = (int)((sel >> 2) & 1);
	const sm_t *a = s->m[swap], *b = s->m[!swap];
	ivs_t want = { NULL, 0, 0 };
	sm_t *res;

	ivs_combine(&s->o[swap], &s->o[!swap], op, &want);
	switch (op) {
	case OP_OR:
		res = (sel & 8) ? sm_or(a, b) : sm_union(a, b);
		break;
	case OP_AND:
		res = (sel & 8) ? sm_and(a, b) : sm_intersection(a, b);
		break;
	case OP_ANDNOT:
		res = (sel & 8) ? sm_andnot(a, b) : sm_difference(a, b);
		break;
	default:
		res = sm_xor(a, b);
		break;
	}
	check_equal("set op result", res, &want);
	if (sel & 16) {
		replace(s, 0, res, &want);
	} else {
		sm_free(res);
		ivs_free(&want);
	}
}

static void
do_setop_inplace(state_t *s, rd_t *r)
{
	static const int ops[4] = { OP_OR, OP_AND, OP_ANDNOT, OP_XOR };
	const uint64_t sel = get(r, 1);
	const int op = ops[sel & 3];
	const bool self = (sel & 4) != 0;
	sm_t *src = self ? sm_copy(s->m[0]) : s->m[1];
	ivs_t want = { NULL, 0, 0 };
	sm_t *res;

	CHECK(src != NULL, "sm_copy failed");
	ivs_combine(&s->o[0], self ? &s->o[0] : &s->o[1], op, &want);
	switch (op) {
	case OP_OR:
		res = sm_union_inplace(s->m[0], src);
		break;
	case OP_AND:
		res = sm_intersection_inplace(s->m[0], src);
		break;
	case OP_ANDNOT:
		res = sm_difference_inplace(s->m[0], src);
		break;
	default:
		res = sm_xor_inplace(s->m[0], src);
		break;
	}
	CHECK(res != NULL, "in-place set op returned NULL");
	s->m[0] = res;
	if (self)
		sm_free(src);
	ivs_free(&s->o[0]);
	s->o[0] = want;
	check_equal("in-place result", s->m[0], &s->o[0]);
	check_equal("in-place source", s->m[1], &s->o[1]);
}

/* Split A at an index or at the median; B becomes the upper part. */
static void
do_split(state_t *s, rd_t *r)
{
	uint64_t idx = (get(r, 1) & 3) == 0 ? TOP : pick_idx(r, &s->o[0]);
	const bool median = idx == TOP; /* SM_IDX_MAX asks for the median */
	const uint64_t card = ivs_card(&s->o[0]);
	size_t cap = (size_t)(16 + get(r, 1) * 8);
	ivs_t low = { NULL, 0, 0 }, high = { NULL, 0, 0 };
	int tries;

	if (median) {
		if (card < 2 || ivs_select1(&s->o[0], 0) ==
		    ivs_select1(&s->o[0], card - 1))
			idx = TOP; /* no split */
		else
			idx = ivs_select1(&s->o[0], card / 2);
	}
	for (tries = 0;; tries++) {
		sm_t *other = sm_create(cap);
		sm_t *snap = sm_copy(s->m[0]);
		uint64_t rc;
		int err;

		CHECK(other != NULL && snap != NULL, "allocation failed");
		errno = 0;
		rc = sm_split(s->m[0], median ? TOP : idx, other);
		err = errno;
		if (rc == TOP && err == ENOSPC) {
			CHECK(sm_equals(s->m[0], snap) && sm_is_empty(other),
			    "split ENOSPC changed a map");
			sm_free(snap);
			sm_free(other);
			CHECK(tries < 40, "split still ENOSPC");
			if (sm_get_capacity(s->m[0]) < 2 * sm_get_size(s->m[0]) + 4096)
				grow(&s->m[0]);
			cap = 2 * cap + 64;
			continue;
		}
		sm_free(snap);
		if (idx == TOP) {
			CHECK(rc == TOP && sm_is_empty(other),
			    "median split of a map with < 2 distinct members");
			check_equal("unsplit", s->m[0], &s->o[0]);
			sm_free(other);
			return;
		}
		CHECK(rc == idx, "split returned %llu, want %llu (errno %d)",
		    U(rc), U(idx), err);
		ivs_copy(&low, &s->o[0]);
		ivs_range(&low, idx, TOP, OP_ANDNOT);
		ivs_copy(&high, &s->o[0]);
		ivs_range(&high, 0, idx, OP_ANDNOT);
		ivs_free(&s->o[0]);
		s->o[0] = low;
		check_equal("split low", s->m[0], &s->o[0]);
		check_equal("split high", other, &high);
		replace(s, 1, other, &high);
		return;
	}
}

static ssize_t
pick_offset(rd_t *r)
{
	const uint64_t sel = get(r, 1);
	uint64_t mag;

	switch ((sel >> 1) % 6) {
	case 0:
		mag = 1 + get(r, 1) % 64;
		break;
	case 1:
		mag = 2048;
		break;
	case 2:
		mag = 3 * 2048 + get(r, 1);
		break;
	case 3:
		mag = get(r, 4);
		break;
	case 4:
		mag = (UINT64_C(1) << 40) + get(r, 2);
		break;
	default:
		mag = (UINT64_C(1) << 62) + get(r, 2);
		break;
	}
	return ((sel & 1) ? -(ssize_t)mag : (ssize_t)mag);
}

/* sm_offset of A; a non-empty result replaces B. */
static void
do_offset(state_t *s, rd_t *r)
{
	const ssize_t off = pick_offset(r);
	const uint64_t card = ivs_card(&s->o[0]);
	const uint64_t max = card ? ivs_select1(&s->o[0], card - 1) : 0;
	const bool erange = card > 0 && off > 0 && max >= TOP - (uint64_t)off;
	ivs_t want = { NULL, 0, 0 };
	sm_t *res;

	errno = 0;
	res = sm_offset(s->m[0], off);
	if (erange) {
		CHECK(res == NULL && errno == ERANGE, "offset %lld past the top "
		    "did not fail with ERANGE", (long long)off);
		return;
	}
	ivs_shift(&s->o[0], off, &want);
	check_equal("offset result", res, &want);
	if (res != NULL)
		replace(s, 1, res, &want);
	else
		ivs_free(&want);
	check_equal("offset source", s->m[0], &s->o[0]);
}

/* The other-endian stream: header magic and card, every body word. */
static void
swap_stream(uint8_t *b, size_t n)
{
	size_t i;
	uint8_t t;

	t = b[0], b[0] = b[3], b[3] = t;
	t = b[1], b[1] = b[2], b[2] = t;
	b[5] ^= 1;
	for (i = 8; i + 8 <= n; i += 8) {
		size_t k;
		for (k = 0; k < 4; k++) {
			t = b[i + k];
			b[i + k] = b[i + 7 - k];
			b[i + 7 - k] = t;
		}
	}
}

/* Serialize A; every reader of the bytes must give A back. */
static void
do_roundtrip(state_t *s, rd_t *r)
{
	const size_t sz = sm_serialized_size(s->m[0]);
	const size_t slack = (size_t)get(r, 1);
	uint8_t *buf = malloc(sz + 8);
	sm_t *back;

	CHECK(buf != NULL && sz >= 24, "serialized size %zu", sz);
	CHECK(sm_serialize(s->m[0], buf, sz - 1) == 0,
	    "serialize into a buffer one byte short succeeded");
	CHECK(sm_serialize(s->m[0], buf, sz + 8) == sz, "serialize");
	back = sm_deserialize(buf, sz);
	check_equal("deserialize", back, &s->o[0]);
	CHECK(back != NULL, "deserialize rejected the writer's output");
	CHECK(sm_hash(back) == sm_hash(s->m[0]), "round trip hash");
	sm_free(back);
	back = sm_open_copy(buf + 16, sz - 16, slack);
	check_equal("open_copy of the body", back, &s->o[0]);
	sm_free(back);
	swap_stream(buf, sz);
	back = sm_deserialize(buf, sz);
	check_equal("deserialize, other byte order", back, &s->o[0]);
	sm_free(back);
	free(buf);
}

/* Shrink A's buffer to its used size plus a few bytes. */
static void
do_tight(state_t *s, rd_t *r)
{
	const size_t want = sm_get_size(s->m[0]) + (size_t)(get(r, 1) % 24);
	sm_t *g = sm_set_data_size(s->m[0], NULL, want);

	CHECK(g != NULL, "sm_set_data_size(%zu) failed", want);
	s->m[0] = g;
	check_equal("tight buffer", s->m[0], &s->o[0]);
}

static void
do_bulk_add(state_t *s, rd_t *r)
{
	uint64_t xs[24];
	const size_t n = (size_t)(get(r, 1) % 25);
	bool has_top = false;
	size_t i;

	for (i = 0; i < n; i++) {
		xs[i] = pick_idx(r, &s->o[0]);
		has_top = has_top || xs[i] == TOP;
	}
	errno = 0;
	CHECK(sm_add_many_grow(&s->m[0], xs, n) == !has_top,
	    "add_many_grow (top %d, errno %d)", has_top, errno);
	if (!has_top)
		for (i = 0; i < n; i++)
			ivs_range(&s->o[0], xs[i], xs[i] + 1, OP_OR);
	check_equal("add_many_grow", s->m[0], &s->o[0]);
}

static void
do_add_grow(state_t *s, rd_t *r)
{
	const uint64_t x = pick_idx(r, &s->o[0]);
	sm_cursor_t cur = SM_CURSOR_INIT;
	const uint64_t rc = (x & 1) ? sm_add_grow(&s->m[0], x) :
	    sm_add_grow_cursor(&s->m[0], x, &cur);

	CHECK(rc == (x == TOP ? TOP : x), "add_grow(%llu) = %llu", U(x),
	    U(rc));
	if (x != TOP)
		ivs_range(&s->o[0], x, x + 1, OP_OR);
	check_equal("add_grow", s->m[0], &s->o[0]);
}

/* pop_first / pop_last: ENOSPC may refuse, without changing members. */
static void
do_pop(state_t *s, rd_t *r)
{
	const bool first = (get(r, 1) & 1) != 0;
	const uint64_t card = ivs_card(&s->o[0]);
	const uint64_t want = card == 0 ? TOP :
	    ivs_select1(&s->o[0], first ? 0 : card - 1);
	uint64_t got;

	errno = 0;
	got = first ? sm_pop_first(s->m[0]) : sm_pop_last(s->m[0]);
	if (got == TOP && want != TOP) {
		CHECK(errno == ENOSPC, "pop failed with errno %d", errno);
	} else {
		CHECK(got == want, "pop = %llu, oracle %llu", U(got), U(want));
		if (want != TOP)
			ivs_range(&s->o[0], want, want + 1, OP_ANDNOT);
	}
	check_equal("pop", s->m[0], &s->o[0]);
}

static void
do_extract(state_t *s, rd_t *r)
{
	const uint64_t lo = pick_idx(r, &s->o[0]);
	const uint64_t hi = sat_add(lo, pick_len(r));
	ivs_t want = { NULL, 0, 0 };
	sm_t *res = sm_extract_range(s->m[0], lo, hi);

	ivs_copy(&want, &s->o[0]);
	ivs_range(&want, 0, lo, OP_ANDNOT);
	ivs_range(&want, hi, TOP, OP_ANDNOT);
	check_equal("extract_range", res, &want);
	if (res != NULL)
		replace(s, 1, res, &want);
	else
		ivs_free(&want);
}

/* Constructors, copy and clear; the result becomes B (or A is cleared). */
static void
do_build(state_t *s, rd_t *r)
{
	const uint64_t sel = get(r, 1) % 5;
	const uint64_t lo = pick_idx(r, &s->o[0]);
	const uint64_t hi = sat_add(lo, pick_len(r));
	ivs_t want = { NULL, 0, 0 };
	sm_t *res;

	switch (sel) {
	case 0:
		sm_clear(s->m[0]);
		ivs_free(&s->o[0]);
		check_equal("clear", s->m[0], &s->o[0]);
		return;
	case 1:
		res = sm_copy(s->m[0]);
		ivs_copy(&want, &s->o[0]);
		break;
	case 2:
		res = sm_create_from_range(lo, hi);
		ivs_emit(&want, lo, hi);
		break;
	case 3:
		errno = 0;
		res = sm_create_singleton(lo);
		if (lo == TOP) {
			CHECK(res == NULL && errno == EINVAL, "singleton(top)");
			return;
		}
		ivs_emit(&want, lo, lo + 1);
		break;
	default: {
		uint64_t xs[8];
		size_t i;
		for (i = 0; i < 8; i++) {
			xs[i] = sat_add(lo, get(r, 1) * (1 + (hi - lo) / 256));
			if (xs[i] == TOP)
				xs[i] = TOP - 1;
			ivs_range(&want, xs[i], xs[i] + 1, OP_OR);
		}
		res = sm_create_from_array(xs, 8);
		break;
	}
	}
	CHECK(res != NULL, "constructor %llu returned NULL", U(sel));
	check_equal("constructor", res, &want);
	replace(s, 1, res, &want);
}

static void
do_queries(state_t *s, rd_t *r)
{
	const int k = (int)(get(r, 1) & 1);
	const uint64_t p = pick_idx(r, &s->o[k]);
	const uint64_t q = pick_idx(r, &s->o[k]);
	uint64_t len = 1 + get(r, 1) % 130;

	check_point(s->m[k], &s->o[k], p, q);
	check_span(s->m[k], &s->o[k], p, len);
}

/* Batched rank and select against the oracle, sorted queries. */
static void
do_batched(state_t *s, rd_t *r)
{
	uint64_t xs[16], ks[16], sel[16];
	size_t ranks[16];
	const uint64_t card = ivs_card(&s->o[0]);
	size_t i, j;

	for (i = 0; i < 16; i++) {
		xs[i] = pick_idx(r, &s->o[0]);
		ks[i] = get(r, 2) % (card + 2);
	}
	/* Insertion sort: 16 elements. */
	for (i = 1; i < 16; i++) {
		for (j = i; j > 0 && xs[j - 1] > xs[j]; j--) {
			const uint64_t t = xs[j];
			xs[j] = xs[j - 1];
			xs[j - 1] = t;
		}
		for (j = i; j > 0 && ks[j - 1] > ks[j]; j--) {
			const uint64_t t = ks[j];
			ks[j] = ks[j - 1];
			ks[j - 1] = t;
		}
	}
	sm_rank_many(s->m[0], xs, ranks, 16);
	sm_select_many(s->m[0], ks, sel, 16);
	for (i = 0; i < 16; i++) {
		const uint64_t want = xs[i] == 0 ? 0 :
		    sat(ivs_count(&s->o[0], 0, xs[i] - 1));
		CHECK(ranks[i] == want, "rank_many(%llu) = %llu, oracle %llu",
		    U(xs[i]), U(ranks[i]), U(want));
		CHECK(sel[i] == ivs_select1(&s->o[0], ks[i]),
		    "select_many(%llu)", U(ks[i]));
	}
}

static void
do_locator(state_t *s, rd_t *r)
{
	sm_locator_t *loc = sm_locator_build(s->m[0]);
	const ivs_t *o = &s->o[0];
	int i;

	CHECK(loc != NULL, "locator build failed");
	for (i = 0; i < 4; i++) {
		const uint64_t p = pick_idx(r, o), q = pick_idx(r, o);
		const uint64_t x = p < q ? p : q, y = p < q ? q : p;
		CHECK(sm_locator_contains(loc, p) == ivs_contains(o, p),
		    "loc contains(%llu)", U(p));
		CHECK(sm_locator_rank(loc, x, y, true) ==
		        sat(ivs_count(o, x, y)),
		    "loc rank1 [%llu, %llu]", U(x), U(y));
		CHECK(sm_locator_rank(loc, x, y, false) == want_rank0(o, x, y),
		    "loc rank0 [%llu, %llu]", U(x), U(y));
		CHECK(sm_locator_select(loc, q & 0xFFFF, true) ==
		    ivs_select1(o, q & 0xFFFF), "loc select1");
		CHECK(sm_locator_select(loc, p, false) == ivs_select0(o, p),
		    "loc select0(%llu)", U(p));
		CHECK(sm_locator_next_member(loc, p) == ivs_next(o, p),
		    "loc next(%llu)", U(p));
		CHECK(sm_locator_prev_member(loc, p) == ivs_prev(o, p),
		    "loc prev(%llu)", U(p));
	}
	sm_locator_free(loc);
}

/* Collects sm_scan_op output, up to LIST_LIMIT members. */
struct scan_acc {
	uint64_t v[LIST_LIMIT];
	size_t n;
};

static void
scan_cb(uint64_t vec[], size_t n, void *aux)
{
	struct scan_acc *acc = aux;
	size_t i;

	for (i = 0; i < n; i++) {
		CHECK(acc->n < LIST_LIMIT, "scan_op delivered too many");
		acc->v[acc->n++] = vec[i];
	}
}

/* Lazy a OP b iteration against the combined oracle. */
static void
do_lazy(state_t *s, rd_t *r)
{
	static const sm_op_t sops[4] = { SM_OP_AND, SM_OP_OR, SM_OP_ANDNOT,
		SM_OP_XOR };
	static const int ops[4] = { OP_AND, OP_OR, OP_ANDNOT, OP_XOR };
	static struct scan_acc acc;
	const int k = (int)(get(r, 1) & 3);
	ivs_t want = { NULL, 0, 0 };
	sm_cursor_t ca = SM_CURSOR_INIT, cb = SM_CURSOR_INIT;
	uint64_t prev = (get(r, 1) & 1) ? TOP : pick_idx(r, &s->o[0]);
	uint64_t card;
	size_t skip;
	int i;

	ivs_combine(&s->o[0], &s->o[1], ops[k], &want);
	for (i = 0; i < 8; i++) {
		const uint64_t got = sm_next_member_op(s->m[0], s->m[1], sops[k],
		    prev, &ca, &cb);
		CHECK(got == ivs_next(&want, prev), "next_member_op %d after "
		    "%llu = %llu, oracle %llu", k, U(prev), U(got),
		    U(ivs_next(&want, prev)));
		if (got == TOP)
			break;
		prev = got;
	}
	card = ivs_card(&want);
	skip = (size_t)(get(r, 1) % 70);
	if (card <= LIST_LIMIT) {
		acc.n = 0;
		sm_scan_op(s->m[0], s->m[1], sops[k], scan_cb, skip, &acc);
		CHECK(acc.n == (card > skip ? card - skip : 0),
		    "scan_op delivered %zu, oracle %llu", acc.n,
		    U(card > skip ? card - skip : 0));
		for (i = 0; (size_t)i < acc.n; i++)
			CHECK(acc.v[i] == ivs_select1(&want, skip + (size_t)i),
			    "scan_op member %d", i);
	}
	ivs_free(&want);
}

static void
do_shrink_to_fit(state_t *s)
{
	sm_t *g = sm_shrink_to_fit(s->m[0]);

	CHECK(g != NULL, "shrink_to_fit failed");
	s->m[0] = g;
	check_equal("shrink_to_fit", s->m[0], &s->o[0]);
}

static void
do_swap(state_t *s)
{
	sm_t *t = s->m[0];
	ivs_t to = s->o[0];

	s->m[0] = s->m[1];
	s->m[1] = t;
	s->o[0] = s->o[1];
	s->o[1] = to;
}

static const char *const op_names[] = { "add", "remove", "add_range",
	"remove_range", "flip_range", "assign0", "assign1", "setop",
	"setop_inplace", "split", "offset", "roundtrip", "tight", "bulk_add",
	"add_grow", "pop", "extract", "build", "queries", "pair", "batched",
	"locator", "lazy", "shrink_to_fit", "swap" };

static void
step(state_t *s, rd_t *r, int op)
{
	cur_op = op_names[op];
	switch (op) {
	case 0:
		do_point_or_range(s, r, M_ADD);
		break;
	case 1:
		do_point_or_range(s, r, M_REMOVE);
		break;
	case 2:
		do_point_or_range(s, r, M_ADD_RANGE);
		break;
	case 3:
		do_point_or_range(s, r, M_REMOVE_RANGE);
		break;
	case 4:
		do_point_or_range(s, r, M_FLIP_RANGE);
		break;
	case 5:
		do_point_or_range(s, r, M_ASSIGN0);
		break;
	case 6:
		do_point_or_range(s, r, M_ASSIGN1);
		break;
	case 7:
		do_setop(s, r);
		break;
	case 8:
		do_setop_inplace(s, r);
		break;
	case 9:
		do_split(s, r);
		break;
	case 10:
		do_offset(s, r);
		break;
	case 11:
		do_roundtrip(s, r);
		break;
	case 12:
		do_tight(s, r);
		break;
	case 13:
		do_bulk_add(s, r);
		break;
	case 14:
		do_add_grow(s, r);
		break;
	case 15:
		do_pop(s, r);
		break;
	case 16:
		do_extract(s, r);
		break;
	case 17:
		do_build(s, r);
		break;
	case 18:
		do_queries(s, r);
		break;
	case 19:
		check_pair(s->m[0], s->m[1], &s->o[0], &s->o[1]);
		break;
	case 20:
		do_batched(s, r);
		break;
	case 21:
		do_locator(s, r);
		break;
	case 22:
		do_lazy(s, r);
		break;
	case 23:
		do_shrink_to_fit(s);
		break;
	default:
		do_swap(s);
		break;
	}
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size);

int
LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
	const int nops = (int)(sizeof(op_names) / sizeof(op_names[0]));
	rd_t r = { data, size, 0 };
	state_t s;
	int k;

	memset(&s, 0, sizeof(s));
	s.m[0] = sm_create((size_t)(8 + get(&r, 1) * 8));
	s.m[1] = sm_create((size_t)(8 + get(&r, 1) * 8));
	CHECK(s.m[0] != NULL && s.m[1] != NULL, "sm_create failed");
	for (cur_step = 0; cur_step < MAX_STEPS && !rd_done(&r); cur_step++) {
		if (s.o[0].n > MAX_IVS || s.o[1].n > MAX_IVS)
			break;
		step(&s, &r, (int)(get(&r, 1) % (uint64_t)nops));
	}
	for (k = 0; k < 2; k++) {
		sm_free(s.m[k]);
		ivs_free(&s.o[k]);
	}
	return (0);
}
