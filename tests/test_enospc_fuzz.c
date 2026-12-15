/* SPDX-License-Identifier: MIT */
/*
 * test_enospc_fuzz.c - mutating operations under a tight buffer.
 *
 * sm.h promises that a mutating call either succeeds or reports failure
 * (ENOSPC when the buffer is too small) and leaves the map unchanged.
 * Each step builds a map of a random shape (RLE runs, sparse windows,
 * holes punched into runs, small-set mode, members near 2^64 - 2) and an
 * interval oracle, then gives the map a random tight capacity: either
 * sm_set_data_size to its used size plus a few bytes, or a caller buffer
 * of that size attached with sm_wrap and sm_open (the bytes past the
 * used end hold garbage).  It snapshots the used bytes, applies one
 * random mutating operation, and requires one of two outcomes:
 *
 *   - success, and the map validates and equals the oracle after the
 *     operation;
 *   - failure with the documented errno, and the map's used size and
 *     used bytes equal the snapshot exactly.
 *
 * Each step then runs again once per allocation the op made, with that
 * allocation failing (sm_set_allocator hooks): the op must still either
 * succeed and match the oracle, or fail and leave the used bytes as they
 * were.  Run under ASan with detect_leaks to catch a failure path that
 * leaks.
 *
 * SM_FUZZ_STEPS sets the number of steps (default 20000), SM_FUZZ_SEED
 * the seed (default 1), SM_FUZZ_MAX_INJECT the most allocations failed
 * per step (default 64), and SM_FUZZ_STEP (with SM_FUZZ_FAIL_AT) runs
 * that one step only, to reproduce a reported failure.
 */
#define SM_EXPOSE_STRUCT 1
#include <sm.h>

#include <errno.h>
#include <inttypes.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures;

static void
fatal(const char *msg)
{
	fprintf(stderr, "test_enospc_fuzz: %s\n", msg);
	exit(2);
}

/* splitmix64: one 64-bit state, good enough for test input. */
typedef struct {
	uint64_t s;
} rng_t;

static uint64_t
rnd(rng_t *r)
{
	uint64_t z = (r->s += UINT64_C(0x9E3779B97F4A7C15));
	z = (z ^ (z >> 30)) * UINT64_C(0xBF58476D1CE4E5B9);
	z = (z ^ (z >> 27)) * UINT64_C(0x94D049BB133111EB);
	return (z ^ (z >> 31));
}

/*
 * The oracle: sorted, disjoint, non-adjacent half-open intervals
 * [lo[i], hi[i]).  hi never exceeds UINT64_MAX, so SM_IDX_MAX is never a
 * member.
 */
typedef struct {
	uint64_t *lo;
	uint64_t *hi;
	size_t n;
	size_t cap;
} iv_t;

static void
iv_push(iv_t *v, uint64_t lo, uint64_t hi)
{
	if (lo >= hi)
		return;
	if (v->n == v->cap) {
		v->cap = v->cap ? v->cap * 2 : 16;
		v->lo = realloc(v->lo, v->cap * sizeof(*v->lo));
		v->hi = realloc(v->hi, v->cap * sizeof(*v->hi));
		if (v->lo == NULL || v->hi == NULL)
			fatal("out of memory");
	}
	v->lo[v->n] = lo;
	v->hi[v->n] = hi;
	v->n++;
}

static void
iv_free(iv_t *v)
{
	free(v->lo);
	free(v->hi);
	memset(v, 0, sizeof(*v));
}

/* Replace *v with *out. */
static void
iv_swap(iv_t *v, iv_t *out)
{
	iv_free(v);
	*v = *out;
}

/* v := v U [lo, hi). */
static void
iv_add(iv_t *v, uint64_t lo, uint64_t hi)
{
	iv_t out = { 0 };
	size_t i = 0;
	if (lo >= hi)
		return;
	while (i < v->n && v->hi[i] < lo) {
		iv_push(&out, v->lo[i], v->hi[i]);
		i++;
	}
	while (i < v->n && v->lo[i] <= hi) {
		if (v->lo[i] < lo)
			lo = v->lo[i];
		if (v->hi[i] > hi)
			hi = v->hi[i];
		i++;
	}
	iv_push(&out, lo, hi);
	for (; i < v->n; i++)
		iv_push(&out, v->lo[i], v->hi[i]);
	iv_swap(v, &out);
}

/* *dst := copy of *src. */
static void
iv_copy(iv_t *dst, const iv_t *src)
{
	size_t i;
	memset(dst, 0, sizeof(*dst));
	for (i = 0; i < src->n; i++)
		iv_push(dst, src->lo[i], src->hi[i]);
}

/* v := v \ [lo, hi). */
static void
iv_del(iv_t *v, uint64_t lo, uint64_t hi)
{
	iv_t out = { 0 };
	size_t i;
	if (lo >= hi)
		return;
	for (i = 0; i < v->n; i++) {
		const uint64_t a = v->lo[i], b = v->hi[i];
		iv_push(&out, a, b < lo ? b : lo);
		iv_push(&out, a > hi ? a : hi, b);
	}
	iv_swap(v, &out);
}

/* v := v XOR [lo, hi). */
static void
iv_flip(iv_t *v, uint64_t lo, uint64_t hi)
{
	iv_t inside = { 0 };
	uint64_t gap = lo;
	size_t i;
	if (lo >= hi)
		return;
	/* The complement of v within [lo, hi). */
	for (i = 0; i < v->n; i++) {
		const uint64_t a = v->lo[i] > lo ? v->lo[i] : lo;
		const uint64_t b = v->hi[i] < hi ? v->hi[i] : hi;
		if (a >= b)
			continue;
		iv_push(&inside, gap, a);
		gap = b;
	}
	iv_push(&inside, gap, hi);
	iv_del(v, lo, hi);
	for (i = 0; i < inside.n; i++)
		iv_add(v, inside.lo[i], inside.hi[i]);
	iv_free(&inside);
}

/*
 * *out := v shifted by off, members below 0 dropped.  Returns false
 * (out unspecified) when a member would reach SM_IDX_MAX: sm_offset's
 * ERANGE case.
 */
/*
 * An int64 offset as sm_offset() can take it.  The offsets this harness
 * draws reach 2^63, which a 32-bit ssize_t (ILP32) cannot hold, and the
 * cast would hand sm_offset() a different shift from the one the oracle
 * applies.  There, keep the low bits that fit, with the sign, so the
 * oracle and the library shift by the same amount.  On LP64 every
 * offset fits and is returned as drawn.
 */
static int64_t
fit_ssize(int64_t off)
{
	const uint64_t mag = off < 0 ? (uint64_t)(-(off + 1)) + 1 :
	                               (uint64_t)off;
	int64_t m;

	if (mag <= (uint64_t)SSIZE_MAX)
		return (off);
	m = (int64_t)(mag % ((uint64_t)SSIZE_MAX + 1));
	return (off < 0 ? -m : m);
}

static bool
iv_shift(iv_t *out, const iv_t *v, int64_t off)
{
	size_t i;
	memset(out, 0, sizeof(*out));
	for (i = 0; i < v->n; i++) {
		const uint64_t lo = v->lo[i], hi = v->hi[i];
		if (off >= 0) {
			if (hi - 1 >= SM_IDX_MAX - (uint64_t)off)
				return (false);
			iv_push(out, lo + (uint64_t)off, hi + (uint64_t)off);
		} else {
			const uint64_t d = (uint64_t)(-(off + 1)) + 1;
			if (hi > d)
				iv_push(out, lo > d ? lo - d : 0, hi - d);
		}
	}
	return (true);
}

/*
 * True when the map holds exactly the oracle's members: it validates,
 * its cardinality, minimum and maximum agree, every interval is fully
 * set (rank), and the positions just outside each interval are clear.
 * With the cardinality equal to the total interval length, full
 * intervals leave no room for a stray member elsewhere.
 */
/* What a size_t count returns for a 64-bit count: the count itself, or
 * SIZE_MAX on ILP32 when it does not fit. */
static uint64_t
sat(uint64_t n)
{
	return (n > SIZE_MAX ? SIZE_MAX : n);
}

static bool
matches(sm_t *m, const iv_t *o)
{
	uint64_t total = 0;
	size_t i;
	if (!sm_validate(m))
		return (false);
	for (i = 0; i < o->n; i++) {
		const uint64_t len = o->hi[i] - o->lo[i];
		total += len;
		if ((uint64_t)sm_rank(m, o->lo[i], o->hi[i] - 1, true) !=
		    sat(len))
			return (false);
		if (!sm_contains(m, o->lo[i], NULL) ||
		    !sm_contains(m, o->hi[i] - 1, NULL))
			return (false);
		if (o->lo[i] > 0 && sm_contains(m, o->lo[i] - 1, NULL))
			return (false);
		if (sm_contains(m, o->hi[i], NULL))
			return (false);
	}
	if ((uint64_t)sm_cardinality(m) != sat(total))
		return (false);
	if (o->n > 0 && (sm_minimum(m) != o->lo[0] ||
	    sm_maximum(m) != o->hi[o->n - 1] - 1))
		return (false);
	return (true);
}

/* The operations under test, for the outcome counts. */
enum {
	OP_ADD,
	OP_REMOVE,
	OP_ASSIGN,
	OP_ADD_RANGE,
	OP_REMOVE_RANGE,
	OP_FLIP_RANGE,
	OP_UNION_INPLACE,
	OP_INTERSECTION_INPLACE,
	OP_DIFFERENCE_INPLACE,
	OP_XOR_INPLACE,
	OP_POP,
	OP_ADD_MANY,
	OP_ADD_MANY_GROW,
	OP_ADD_GROW,
	OP_ADD_GROW_CURSOR,
	OP_SPLIT,
	OP_OFFSET,
	OP_SET_DATA_SIZE,
	OP_SHRINK_TO_FIT,
	NOPS
};

static const char *const op_names[NOPS] = { "sm_add", "sm_remove",
	"sm_assign", "sm_add_range", "sm_remove_range", "sm_flip_range",
	"sm_union_inplace", "sm_intersection_inplace",
	"sm_difference_inplace", "sm_xor_inplace", "sm_pop_first/last",
	"sm_add_many", "sm_add_many_grow", "sm_add_grow",
	"sm_add_grow_cursor", "sm_split", "sm_offset", "sm_set_data_size",
	"sm_shrink_to_fit" };

/*
 * Allocation-failure injection.  The fuzzer installs these hooks with
 * sm_set_allocator.  While armed they count malloc and realloc calls
 * and fail the one numbered fail_at (1-based; 0 fails none).
 */
static bool armed;
static uint64_t alloc_calls;
static uint64_t fail_at;
static bool injected; /* the armed op saw a failed allocation */

static bool
inject_now(void)
{
	if (!armed)
		return (false);
	alloc_calls++;
	if (alloc_calls == fail_at) {
		injected = true;
		return (true);
	}
	return (false);
}

static void *
f_malloc(size_t n)
{
	return (inject_now() ? NULL : malloc(n));
}

static void *
f_realloc(void *p, size_t n)
{
	return (inject_now() ? NULL : realloc(p, n));
}

/* Count (and with n > 0 fail the n'th of) the allocations that follow. */
static void
arm(uint64_t n)
{
	alloc_calls = 0;
	fail_at = n;
	injected = false;
	armed = true;
}

static void
disarm(void)
{
	armed = false;
}

/* Per op: calls that succeeded, and calls that failed as allowed. */
static uint64_t n_ok[NOPS];
static uint64_t n_failed[NOPS];

/* One fuzz step's state. */
typedef struct {
	int op;          /* OP_* */
	uint64_t seed;   /* run seed */
	uint64_t step;   /* step number */
	sm_t *m;         /* the map under test */
	uint8_t *buf;    /* caller buffer when wrapped, else NULL */
	uint8_t *buf2;   /* a second caller buffer (sm_set_data_size) */
	size_t spare;    /* capacity requested past the used size */
	iv_t o;          /* oracle for the map before the op */
	uint8_t *snap;   /* the used bytes before the op */
	size_t snap_used;
	char what[160];  /* the op, for a failure report */
	uint64_t fail_at; /* the injected allocation failure, 0 = none */
} step_t;

/* Set by SM_FUZZ_STEP: dump the oracle and both byte images. */
static bool verbose;

static void
dump_bytes(const char *tag, const uint8_t *p, size_t n)
{
	size_t i;
	fprintf(stderr, "  %s (%zu bytes):", tag, n);
	for (i = 0; i < n; i++)
		fprintf(stderr, "%s%02x", i % 8 == 0 ? " " : "", p[i]);
	fprintf(stderr, "\n");
}

static void
violation(const step_t *st, const char *why)
{
	size_t i;
	failures++;
	if (failures <= 20)
		fprintf(stderr,
		    "seed %" PRIu64 " step %" PRIu64 " fail_at %" PRIu64
		    " (%s, spare %zu, %zu intervals): %s: %s\n",
		    st->seed, st->step, st->fail_at,
		    st->buf ? "wrapped" : "owned", st->spare, st->o.n,
		    st->what, why);
	if (!verbose)
		return;
	for (i = 0; i < st->o.n; i++)
		fprintf(stderr, "  [%" PRIu64 ", %" PRIu64 ")\n", st->o.lo[i],
		    st->o.hi[i]);
	dump_bytes("before", st->snap, st->snap_used);
	dump_bytes("after", st->m->m_data, st->m->m_data_used);
}

/* True when the map's used size and bytes equal the snapshot. */
static bool
bytes_unchanged(const step_t *st)
{
	return (st->m->m_data_used == st->snap_used &&
	    memcmp(st->m->m_data, st->snap, st->snap_used) == 0);
}

/* The call succeeded: the map must equal the oracle after the op. */
static void
judge_ok(const step_t *st, const iv_t *after)
{
	if (!matches(st->m, after))
		violation(st, "succeeded but the map differs from the oracle");
	else
		n_ok[st->op]++;
}

/*
 * The call reported failure: `failed` says the return value was the
 * failure value, `err` is errno after the call and `want` the errno sm.h
 * documents (0: the call has no documented failure but allocation).
 * The used bytes must equal the snapshot.
 */
static void
judge_failed(const step_t *st, bool failed, int err, int want)
{
	if (!failed) {
		violation(st, "returned neither success nor failure");
		return;
	}
	/* Under an injected allocation failure any errno will do; sm.h
	 * names none for it. */
	if (!injected && want == 0) {
		violation(st, "failed with no allocation failure");
		return;
	}
	if (!injected && err != want) {
		violation(st, "failed with the wrong errno");
		return;
	}
	if (!bytes_unchanged(st)) {
		violation(st, "failed but changed the used bytes");
		return;
	}
	if (!matches(st->m, &st->o))
		violation(st, "failed and the map differs from the oracle");
	else
		n_failed[st->op]++;
}

/*
 * A random index biased toward the places that change the encoding:
 * interval edges, chunk boundaries, small-set positions, the top of the
 * universe, and SM_IDX_MAX itself.
 */
static uint64_t
pick_idx(rng_t *r, const iv_t *o)
{
	const uint64_t top = SM_IDX_MAX - 1;
	switch (rnd(r) % 8) {
	case 0:
	case 1:
		if (o->n > 0) {
			const size_t i = (size_t)(rnd(r) % o->n);
			const uint64_t lo = o->lo[i], hi = o->hi[i];
			switch (rnd(r) % 6) {
			case 0:
				return (lo > 0 ? lo - 1 : lo);
			case 1:
				return (lo);
			case 2:
				return (hi - 1);
			case 3:
				return (hi == SM_IDX_MAX ? hi - 1 : hi);
			case 4:
				return (lo + (hi - lo) / 2);
			default:
				return (lo + rnd(r) % (hi - lo));
			}
		}
		return (rnd(r) % 4096);
	case 2:
		return (UINT64_C(2048) * (rnd(r) % 64) +
		    (rnd(r) % 2 ? 2047 : 0));
	case 3:
		return (rnd(r) % 1024);
	case 4:
		return (top - rnd(r) % 5000);
	case 5:
		return (rnd(r) % (UINT64_C(1) << 20));
	case 6:
		return (rnd(r) % 64 == 0 ? SM_IDX_MAX : rnd(r) % 100000);
	default: {
		const uint64_t x = rnd(r);
		return (x == SM_IDX_MAX ? top : x);
	}
	}
}

/* A piece's base position. */
static uint64_t
pick_base(rng_t *r, bool small, const iv_t *o)
{
	if (small)
		return (rnd(r) % 1024);
	switch (rnd(r) % 6) {
	case 0:
		return (0);
	case 1:
		return (UINT64_C(2048) * (rnd(r) % 64));
	case 2:
		return (rnd(r) % (UINT64_C(1) << 24));
	case 3:
		return (SM_IDX_MAX - 1 - rnd(r) % (UINT64_C(1) << 16));
	case 4:
		if (o->n > 0)
			return (o->hi[rnd(r) % o->n]);
		return (rnd(r) % 100000);
	default:
		return (rnd(r) % (SM_IDX_MAX - 1));
	}
}

/* A piece's length: short, around a chunk or two, or long. */
static uint64_t
pick_len(rng_t *r, bool small)
{
	if (small)
		return (1 + rnd(r) % 64);
	switch (rnd(r) % 5) {
	case 0:
		return (1 + rnd(r) % 100);
	case 1:
		return (2048 + rnd(r) % 8192);
	case 2:
		return (UINT64_C(2048) * (1 + rnd(r) % 4));
	case 3:
		return (1 + rnd(r) % (UINT64_C(1) << 20));
	default:
		return (1 + rnd(r) % 4096);
	}
}

/*
 * Build a map of a random shape in a roomy buffer, recording its
 * members in *o.  Pieces are runs, scattered points and holes punched
 * into what is already there.  One map in five keeps every member below
 * 1024 so it may stay in small-set mode.
 */
static sm_t *
build(rng_t *r, iv_t *o)
{
	sm_t *m = sm_create(1 << 16);
	const bool small = rnd(r) % 5 == 0;
	const int pieces = (int)(rnd(r) % 7);
	int p;
	if (m == NULL)
		fatal("sm_create failed");
	/* One map in twelve has a single member: the edge case of the
	 * median split, pop and the small-set transitions. */
	if (rnd(r) % 12 == 0) {
		const uint64_t x = pick_base(r, small, o);
		if (sm_add(m, x) != x)
			fatal("sm_add failed while building");
		iv_add(o, x, x + 1);
		return (m);
	}
	for (p = 0; p < pieces; p++) {
		const uint64_t base = pick_base(r, small, o);
		uint64_t len = pick_len(r, small);
		int i, npts;
		if (len > UINT64_MAX - base)
			len = UINT64_MAX - base;
		if (len == 0)
			continue;
		switch (rnd(r) % 4) {
		case 0:
		case 1:
			if (!sm_add_range(m, base, base + len))
				fatal("sm_add_range failed while building");
			iv_add(o, base, base + len);
			break;
		case 2:
			npts = 1 + (int)(rnd(r) % 40);
			for (i = 0; i < npts; i++) {
				const uint64_t x = base + rnd(r) % len;
				if (sm_add(m, x) != x)
					fatal("sm_add failed while building");
				iv_add(o, x, x + 1);
			}
			break;
		default:
			if (!sm_remove_range(m, base, base + len))
				fatal("sm_remove_range failed while building");
			iv_del(o, base, base + len);
			break;
		}
	}
	/* One map in six is moved by sm_offset by an amount that is not a
	 * multiple of 2048, which leaves sparse chunks whose trailing
	 * slots are NONE (reduced capacity).  Half of those land the
	 * minimum below 1024: a chunk-mode map the small-set form could
	 * also hold, where the demote paths run. */
	if (!small && o->n > 0 && rnd(r) % 6 == 0) {
		const int64_t off = fit_ssize(rnd(r) % 2 == 0 ?
		    (int64_t)(rnd(r) % 6000) - 3000 :
		    -(int64_t)(o->lo[0] % (UINT64_C(1) << 62)) +
		        (int64_t)(rnd(r) % 1024));
		iv_t shifted;
		sm_t *s;
		if (!iv_shift(&shifted, o, off)) {
			iv_free(&shifted);
			return (m);
		}
		s = sm_offset(m, (ssize_t)off);
		if (s == NULL && shifted.n > 0)
			fatal("sm_offset failed while building");
		if (s == NULL)
			s = sm_create(1 << 16);
		else
			s = sm_set_data_size(s, NULL, sm_get_size(s) + (1 << 16));
		if (s == NULL)
			fatal("could not resize the shifted map");
		sm_free(m);
		m = s;
		iv_swap(o, &shifted);
	}
	return (m);
}

/*
 * Give st->m a tight capacity: its used size plus st->spare bytes,
 * either by sm_set_data_size or by moving it into a caller buffer of
 * that size (garbage past the used end) with sm_wrap and sm_open.
 */
static void
tighten(rng_t *r, step_t *st)
{
	const size_t used = st->m->m_data_used;
	const size_t size = used + st->spare;
	if (rnd(r) % 3 != 0) {
		st->m = sm_set_data_size(st->m, NULL, size);
		if (st->m == NULL)
			fatal("sm_set_data_size failed");
		return;
	}
	st->buf = malloc(size + 8);
	if (st->buf == NULL)
		fatal("out of memory");
	memset(st->buf, 0xA5, size + 8);
	memcpy(st->buf, st->m->m_data, used);
	sm_free(st->m);
	st->m = sm_wrap(st->buf, size);
	if (st->m == NULL)
		fatal("sm_wrap failed");
	sm_open(st->m, st->buf, size);
}

/* The oracle after an op: kind 0 adds, 1 deletes, 2 flips [lo, hi). */
static void
judge_ok_range(const step_t *st, int kind, uint64_t lo, uint64_t hi)
{
	iv_t after;
	iv_copy(&after, &st->o);
	if (kind == 0)
		iv_add(&after, lo, hi);
	else if (kind == 1)
		iv_del(&after, lo, hi);
	else
		iv_flip(&after, lo, hi);
	judge_ok(st, &after);
	iv_free(&after);
}

/*
 * sm_add, sm_remove and sm_assign: idx on success, SM_IDX_MAX with
 * ENOSPC on a full buffer, SM_IDX_MAX with EINVAL for idx SM_IDX_MAX.
 */
static void
op_point(rng_t *r, step_t *st)
{
	const uint64_t idx = pick_idx(r, &st->o);
	const int which = (int)(rnd(r) % 3);
	const bool value = which == 0 || (which == 2 && rnd(r) % 2 == 0);
	uint64_t rc;
	int err;
	st->op = which == 2 ? OP_ASSIGN : value ? OP_ADD : OP_REMOVE;
	if (which == 2)
		snprintf(st->what, sizeof(st->what), "sm_assign(%" PRIu64
		    ", %d)", idx, value);
	else
		snprintf(st->what, sizeof(st->what), "%s(%" PRIu64 ")",
		    value ? "sm_add" : "sm_remove", idx);
	arm(st->fail_at);
	errno = 0;
	if (which == 2)
		rc = sm_assign(st->m, idx, value);
	else
		rc = value ? sm_add(st->m, idx) : sm_remove(st->m, idx);
	err = errno;
	disarm();
	if (idx == SM_IDX_MAX)
		judge_failed(st, rc == SM_IDX_MAX, err, EINVAL);
	else if (rc == idx)
		judge_ok_range(st, value ? 0 : 1, idx, idx + 1);
	else
		judge_failed(st, rc == SM_IDX_MAX, err, ENOSPC);
}

/*
 * sm_add_range, sm_remove_range and sm_flip_range: true on success
 * (and for an empty range), false with ENOSPC when the result does not
 * fit.  The library may also fail its scratch allocation (no errno
 * promised); with the libc allocator that does not happen here.
 */
static void
op_range(rng_t *r, step_t *st)
{
	static const char *const names[] = { "sm_add_range",
		"sm_remove_range", "sm_flip_range" };
	const int kind = (int)(rnd(r) % 3);
	uint64_t lo = pick_idx(r, &st->o);
	uint64_t hi;
	bool ok;
	int err;
	st->op = OP_ADD_RANGE + kind;
	if (lo == SM_IDX_MAX)
		lo--;
	switch (rnd(r) % 4) {
	case 0:
		hi = lo + 1 + rnd(r) % 64;
		break;
	case 1:
		hi = lo + 1 + rnd(r) % 8192;
		break;
	case 2:
		hi = pick_idx(r, &st->o);
		break;
	default:
		hi = lo + rnd(r) % (UINT64_C(1) << 22);
		break;
	}
	/* An RLE chunk holds at most 2^31 - 2048 bits, so a range of width
	 * W costs W / 2^31 output chunks; keep W below 2^36. */
	if (hi < lo || hi - lo > (UINT64_C(1) << 36))
		hi = UINT64_MAX - lo > (UINT64_C(1) << 36) ?
		    lo + rnd(r) % (UINT64_C(1) << 36) : UINT64_MAX;
	snprintf(st->what, sizeof(st->what), "%s(%" PRIu64 ", %" PRIu64 ")",
	    names[kind], lo, hi);
	arm(st->fail_at);
	errno = 0;
	if (kind == 0)
		ok = sm_add_range(st->m, lo, hi);
	else if (kind == 1)
		ok = sm_remove_range(st->m, lo, hi);
	else
		ok = sm_flip_range(st->m, lo, hi);
	err = errno;
	disarm();
	if (ok)
		judge_ok_range(st, kind, lo, hi);
	else
		judge_failed(st, true, err, ENOSPC);
}

/* *out := a OP b for kind 0 union, 1 intersection, 2 difference, 3 xor. */
static void
iv_setop(iv_t *out, const iv_t *a, const iv_t *b, int kind)
{
	iv_t diff;
	size_t i;
	iv_copy(out, a);
	for (i = 0; i < b->n; i++) {
		if (kind == 0)
			iv_add(out, b->lo[i], b->hi[i]);
		else if (kind == 3)
			iv_flip(out, b->lo[i], b->hi[i]);
		else
			iv_del(out, b->lo[i], b->hi[i]);
	}
	if (kind != 1)
		return;
	/* a INT b = a \ (a \ b). */
	diff = *out;
	iv_copy(out, a);
	for (i = 0; i < diff.n; i++)
		iv_del(out, diff.lo[i], diff.hi[i]);
	iv_free(&diff);
}

/*
 * The in-place set operations: the (possibly relocated) dst on success,
 * NULL on allocation failure with dst unchanged.  They grow dst instead
 * of failing with ENOSPC.  One src in eight is a copy of dst, so that
 * intersection, difference and xor also produce empty results.
 */
static void
op_inplace(rng_t *r, step_t *st)
{
	static sm_t *(*const fns[4])(sm_t *, const sm_t *) = {
		sm_union_inplace, sm_intersection_inplace,
		sm_difference_inplace, sm_xor_inplace
	};
	const int kind = (int)(rnd(r) % 4);
	iv_t so = { 0 };
	iv_t after;
	sm_t *src;
	sm_t *res;
	int err;
	st->op = OP_UNION_INPLACE + kind;
	disarm();
	if (rnd(r) % 8 == 0) {
		src = sm_copy(st->m);
		iv_copy(&so, &st->o);
	} else {
		src = build(r, &so);
	}
	if (src == NULL)
		fatal("could not build src");
	snprintf(st->what, sizeof(st->what), "%s(src of %zu intervals)",
	    op_names[st->op], so.n);
	arm(st->fail_at);
	errno = 0;
	res = fns[kind](st->m, src);
	err = errno;
	disarm();
	iv_setop(&after, &st->o, &so, kind);
	if (res != NULL) {
		st->m = res;
		judge_ok(st, &after);
	} else {
		judge_failed(st, true, err, 0);
	}
	iv_free(&after);
	iv_free(&so);
	sm_free(src);
}

/*
 * sm_pop_first and sm_pop_last: the member removed, or SM_IDX_MAX for an
 * empty map.  Removing the end of an RLE run can need a new chunk, so a
 * full buffer gives SM_IDX_MAX with ENOSPC and the map unchanged.
 */
static void
op_pop(rng_t *r, step_t *st)
{
	const bool first = rnd(r) % 2 == 0;
	uint64_t rc, want;
	int err;
	st->op = OP_POP;
	snprintf(st->what, sizeof(st->what), "%s",
	    first ? "sm_pop_first" : "sm_pop_last");
	arm(st->fail_at);
	errno = 0;
	rc = first ? sm_pop_first(st->m) : sm_pop_last(st->m);
	err = errno;
	disarm();
	if (st->o.n == 0) {
		if (rc != SM_IDX_MAX || !bytes_unchanged(st))
			violation(st, "popped from an empty map");
		else
			n_failed[st->op]++;
		return;
	}
	want = first ? st->o.lo[0] : st->o.hi[st->o.n - 1] - 1;
	if (rc == want)
		judge_ok_range(st, 1, want, want + 1);
	else
		judge_failed(st, rc == SM_IDX_MAX, err, ENOSPC);
}

/*
 * sm_add_many and sm_add_many_grow.  The fixed-buffer form fails with
 * ENOSPC (map unchanged) when the result does not fit; the growing form
 * relocates instead and fails only when an allocation does.  Either
 * rejects an input holding SM_IDX_MAX whole with EINVAL.
 */
static void
op_add_many(rng_t *r, step_t *st)
{
	const bool grow = rnd(r) % 2 == 0;
	const size_t n = (size_t)(rnd(r) % 5 == 0 ? rnd(r) % 3 :
	    rnd(r) % 200);
	uint64_t *arr = malloc((n + 1) * sizeof(*arr));
	bool has_max = false;
	bool ok;
	int err;
	size_t i;
	iv_t after;
	if (arr == NULL)
		fatal("out of memory");
	for (i = 0; i < n; i++) {
		/* Clustered around one base so runs form, sometimes not. */
		arr[i] = i > 0 && rnd(r) % 3 != 0 ?
		    arr[i - 1] + 1 + rnd(r) % 3 : pick_idx(r, &st->o);
		if (arr[i] == SM_IDX_MAX && rnd(r) % 4 != 0)
			arr[i]--;
		has_max = has_max || arr[i] == SM_IDX_MAX;
	}
	st->op = grow ? OP_ADD_MANY_GROW : OP_ADD_MANY;
	snprintf(st->what, sizeof(st->what), "%s(%zu members, first %"
	    PRIu64 ")", op_names[st->op], n, n > 0 ? arr[0] : 0);
	arm(st->fail_at);
	errno = 0;
	ok = grow ? sm_add_many_grow(&st->m, arr, n) :
	    sm_add_many(st->m, arr, n);
	err = errno;
	disarm();
	iv_copy(&after, &st->o);
	for (i = 0; i < n; i++)
		iv_add(&after, arr[i], arr[i] + 1);
	if (has_max)
		judge_failed(st, !ok, err, EINVAL);
	else if (ok)
		judge_ok(st, &after);
	else
		judge_failed(st, true, err, grow ? 0 : ENOSPC);
	iv_free(&after);
	free(arr);
}

/*
 * sm_add_grow and sm_add_grow_cursor: idx on success (growing the buffer
 * as needed), SM_IDX_MAX when the grow allocation fails (map unchanged)
 * or with EINVAL for idx SM_IDX_MAX.  The cursor is fresh or warmed by a
 * lookup at or below idx, as an ascending build would leave it.
 */
static void
op_add_grow(rng_t *r, step_t *st)
{
	const bool use_cur = rnd(r) % 2 == 0;
	const uint64_t idx = pick_idx(r, &st->o);
	sm_cursor_t cur = SM_CURSOR_INIT;
	uint64_t rc;
	int err;
	st->op = use_cur ? OP_ADD_GROW_CURSOR : OP_ADD_GROW;
	if (use_cur && rnd(r) % 2 == 0 && idx != SM_IDX_MAX)
		(void)sm_contains(st->m, idx - (idx > 0 ? rnd(r) % idx : 0) %
		    5000, &cur);
	snprintf(st->what, sizeof(st->what), "%s(%" PRIu64 ")",
	    op_names[st->op], idx);
	arm(st->fail_at);
	errno = 0;
	rc = use_cur ? sm_add_grow_cursor(&st->m, idx, &cur) :
	    sm_add_grow(&st->m, idx);
	err = errno;
	disarm();
	if (idx == SM_IDX_MAX)
		judge_failed(st, rc == SM_IDX_MAX, err, EINVAL);
	else if (rc == idx)
		judge_ok_range(st, 0, idx, idx + 1);
	else
		judge_failed(st, rc == SM_IDX_MAX, err, 0);
}

/* *out := the members of *v in [lo, hi). */
static void
iv_keep(iv_t *out, const iv_t *v, uint64_t lo, uint64_t hi)
{
	iv_copy(out, v);
	iv_del(out, 0, lo);
	iv_del(out, hi, UINT64_MAX);
}

/* The member of rank k (0-based) of *v; k must be below its size. */
static uint64_t
iv_select(const iv_t *v, uint64_t k)
{
	size_t i;
	for (i = 0; i < v->n; i++) {
		const uint64_t len = v->hi[i] - v->lo[i];
		if (k < len)
			return (v->lo[i] + k);
		k -= len;
	}
	fatal("iv_select past the end");
	return (0);
}

static uint64_t
iv_card(const iv_t *v)
{
	uint64_t total = 0;
	size_t i;
	for (i = 0; i < v->n; i++)
		total += v->hi[i] - v->lo[i];
	return (total);
}

/*
 * sm_split into an empty destination of a random tight size, at a
 * random index or (SM_IDX_MAX) at the median.  Success returns the split
 * point with the source holding the members below it and the
 * destination the rest; ENOSPC (or ENOMEM for its own snapshot) leaves
 * both maps unchanged.  A median split of fewer than two members has no
 * split point and must change nothing.
 */
static void
op_split(rng_t *r, step_t *st)
{
	static const size_t ocaps[] = { 8, 16, 24, 32, 48, 64, 96, 128, 256,
		1024, 1 << 16 };
	const size_t ocap = ocaps[rnd(r) % (sizeof(ocaps) / sizeof(ocaps[0]))];
	const uint64_t card = iv_card(&st->o);
	uint64_t idx = rnd(r) % 4 == 0 ? SM_IDX_MAX : pick_idx(r, &st->o);
	uint8_t *obuf = NULL;
	sm_t *other;
	uint8_t osnap[16];
	size_t oused;
	uint64_t rc;
	int err;
	st->op = OP_SPLIT;
	if (rnd(r) % 3 == 0) {
		obuf = malloc(ocap + 8);
		if (obuf == NULL)
			fatal("out of memory");
		memset(obuf, 0x5A, ocap + 8);
		other = sm_wrap(obuf, ocap);
		if (other != NULL)
			sm_clear(other);
	} else {
		other = sm_create(ocap);
	}
	if (other == NULL)
		fatal("could not create the destination");
	if (rnd(r) % 4 == 0 && sm_add(other, 5) == 5)
		(void)sm_remove(other, 5); /* an empty small-set map */
	/* An empty destination is at most a header word. */
	oused = other->m_data_used;
	if (oused > sizeof(osnap))
		fatal("the destination is not empty");
	memcpy(osnap, other->m_data, oused);
	snprintf(st->what, sizeof(st->what), "sm_split(%" PRIu64
	    ", other cap %zu%s)", idx, ocap, obuf ? " wrapped" : "");
	arm(st->fail_at);
	errno = 0;
	rc = sm_split(st->m, idx, other);
	err = errno;
	disarm();
	if (idx == SM_IDX_MAX && card < 2) {
		if (rc != SM_IDX_MAX || !bytes_unchanged(st) ||
		    sm_cardinality(other) != 0)
			violation(st, "median split of < 2 members changed a map");
		else
			n_failed[st->op]++;
	} else if (rc != SM_IDX_MAX) {
		const uint64_t at = idx == SM_IDX_MAX ?
		    iv_select(&st->o, card / 2) : idx;
		iv_t left, right;
		iv_keep(&left, &st->o, 0, at);
		iv_keep(&right, &st->o, at, UINT64_MAX);
		if (rc != at)
			violation(st, "split at the wrong index");
		else if (!matches(other, &right))
			violation(st, "split: the destination differs");
		else
			judge_ok(st, &left);
		iv_free(&left);
		iv_free(&right);
	} else if (other->m_data_used != oused ||
	    memcmp(other->m_data, osnap, oused) != 0) {
		violation(st, "split failed but changed the destination");
	} else {
		judge_failed(st, true, err, ENOSPC);
	}
	sm_free(other);
	free(obuf);
}

/*
 * sm_offset: a new map with every member moved by the offset, members
 * shifted below 0 dropped; NULL when nothing is left, with ERANGE when
 * the top member would reach SM_IDX_MAX, or on allocation failure.  The
 * source is const and must never change.
 */
static void
op_offset(rng_t *r, step_t *st)
{
	const uint64_t max = st->o.n ? st->o.hi[st->o.n - 1] - 1 : 0;
	int64_t off;
	sm_t *res;
	int err;
	iv_t after;
	bool erange;
	st->op = OP_OFFSET;
	switch (rnd(r) % 5) {
	case 0:
		off = (int64_t)(rnd(r) % 10000) - 5000;
		break;
	case 1:
		off = 2048 * ((int64_t)(rnd(r) % 9) - 4) +
		    (int64_t)(rnd(r) % 5) - 2;
		break;
	case 2:
		/* Toward the top of the universe: ERANGE or just short. */
		off = (int64_t)((SM_IDX_MAX - 1 - max) % (UINT64_C(1) << 62)) -
		    (int64_t)(rnd(r) % 3) + 1;
		break;
	case 3:
		off = -(int64_t)(max % (UINT64_C(1) << 62)) -
		    (int64_t)(rnd(r) % 3) + 1;
		break;
	default:
		off = (int64_t)(rnd(r) >> 1) * (rnd(r) % 2 ? 1 : -1);
		break;
	}
	off = fit_ssize(off);
	snprintf(st->what, sizeof(st->what), "sm_offset(%" PRId64 ")", off);
	erange = !iv_shift(&after, &st->o, off);
	arm(st->fail_at);
	errno = 0;
	res = sm_offset(st->m, (ssize_t)off);
	err = errno;
	disarm();
	if (!bytes_unchanged(st)) {
		violation(st, "sm_offset changed its source");
	} else if (res != NULL) {
		if (erange)
			violation(st, "succeeded past the top of the universe");
		else if (!matches(res, &after))
			violation(st, "the shifted map differs from the oracle");
		else
			n_ok[st->op]++;
	} else if (erange) {
		if (err != ERANGE && !injected)
			violation(st, "ERANGE expected");
		else
			n_failed[st->op]++;
	} else if (after.n > 0 && !injected) {
		violation(st, "returned NULL for a non-empty result");
	} else {
		n_failed[st->op]++;
	}
	sm_free(res);
	iv_free(&after);
}

/*
 * sm_set_data_size and sm_shrink_to_fit.  A library resize to at least
 * the used size returns the (possibly relocated) map with the same
 * bytes, or NULL on allocation failure with the map untouched.  A
 * caller-supplied buffer holding a copy of the used bytes re-points the
 * map at it.  sm_shrink_to_fit leaves a wrapped map as it is.
 */
static void
op_resize(rng_t *r, step_t *st)
{
	const size_t used = st->m->m_data_used;
	const int kind = (int)(rnd(r) % 3);
	size_t size;
	sm_t *res;
	switch (rnd(r) % 3) {
	case 0:
		size = used + (size_t)(rnd(r) % 16);
		break;
	case 1:
		size = used + (size_t)(rnd(r) % 4096);
		break;
	default:
		size = sm_get_capacity(st->m) * 2 + 8;
		break;
	}
	st->op = kind == 2 ? OP_SHRINK_TO_FIT : OP_SET_DATA_SIZE;
	if (kind == 1) {
		st->buf2 = malloc(size + 8);
		if (st->buf2 == NULL)
			fatal("out of memory");
		memset(st->buf2, 0x3C, size + 8);
		memcpy(st->buf2, st->m->m_data, used);
	}
	snprintf(st->what, sizeof(st->what), "%s(%zu%s)",
	    op_names[st->op], kind == 2 ? 0 : size,
	    kind == 1 ? ", caller buffer" : "");
	arm(st->fail_at);
	errno = 0;
	if (kind == 2)
		res = sm_shrink_to_fit(st->m);
	else
		res = sm_set_data_size(st->m, kind == 1 ? st->buf2 : NULL,
		    size);
	disarm();
	if (res == NULL) {
		if (!injected)
			violation(st, "resize failed with no allocation failure");
		else if (!bytes_unchanged(st) || !matches(st->m, &st->o))
			violation(st, "resize failed but changed the map");
		else
			n_failed[st->op]++;
		return;
	}
	st->m = res;
	if (!bytes_unchanged(st) || sm_get_capacity(st->m) < used)
		violation(st, "resize changed the used bytes");
	else
		judge_ok(st, &st->o);
}

/*
 * One step: shape, tighten, snapshot, one op, judge.  With fail_at > 0
 * the op runs with its fail_at'th allocation failing.  Returns the
 * number of allocations the op made.
 */
static uint64_t
run_step(uint64_t seed, uint64_t step, uint64_t inject)
{
	step_t st;
	rng_t r;
	memset(&st, 0, sizeof(st));
	st.seed = seed;
	st.step = step;
	st.fail_at = inject;
	r.s = seed * UINT64_C(0x2545F4914F6CDD1D) + step;
	st.m = build(&r, &st.o);
	if (!matches(st.m, &st.o))
		fatal("the built map differs from its oracle");
	st.spare = rnd(&r) % 4 == 0 ? 0 : (size_t)(rnd(&r) % 97);
	tighten(&r, &st);
	if (!matches(st.m, &st.o))
		fatal("the tightened map differs from its oracle");
	st.snap_used = st.m->m_data_used;
	st.snap = malloc(st.snap_used + 1);
	if (st.snap == NULL)
		fatal("out of memory");
	memcpy(st.snap, st.m->m_data, st.snap_used);

	alloc_calls = 0;
	switch (rnd(&r) % 9) {
	case 0:
		op_point(&r, &st);
		break;
	case 1:
		op_range(&r, &st);
		break;
	case 2:
		op_inplace(&r, &st);
		break;
	case 3:
		op_pop(&r, &st);
		break;
	case 4:
		op_add_many(&r, &st);
		break;
	case 5:
		op_add_grow(&r, &st);
		break;
	case 6:
		op_split(&r, &st);
		break;
	case 7:
		op_offset(&r, &st);
		break;
	default:
		op_resize(&r, &st);
		break;
	}
	disarm();

	free(st.snap);
	iv_free(&st.o);
	sm_free(st.m);
	free(st.buf);
	free(st.buf2);
	return (alloc_calls);
}

static uint64_t
env_u64(const char *name, uint64_t dflt)
{
	const char *s = getenv(name);
	return (s != NULL && *s != '\0' ? strtoull(s, NULL, 0) : dflt);
}

int
main(void)
{
	const uint64_t steps = env_u64("SM_FUZZ_STEPS", 20000);
	const uint64_t seed = env_u64("SM_FUZZ_SEED", 1);
	const char *only = getenv("SM_FUZZ_STEP");
	const uint64_t max_inject = env_u64("SM_FUZZ_MAX_INJECT", 64);
	const sm_allocator_t hooks = { f_malloc, f_realloc, NULL };
	uint64_t n_injected = 0;
	uint64_t step;

	sm_set_allocator(hooks);
	if (only != NULL && *only != '\0') {
		verbose = true;
		(void)run_step(seed, strtoull(only, NULL, 0),
		    env_u64("SM_FUZZ_FAIL_AT", 0));
	} else {
		for (step = 0; step < steps; step++) {
			/* Learn the op's allocation count, then rerun the
			 * same step failing each of those allocations. */
			const uint64_t n = run_step(seed, step, 0);
			uint64_t k;
			for (k = 1; k <= n && k <= max_inject; k++) {
				(void)run_step(seed, step, k);
				n_injected++;
			}
		}
	}
	for (step = 0; step < NOPS; step++)
		printf("  %-16s ok %10" PRIu64 "  failed %10" PRIu64 "\n",
		    op_names[step], n_ok[step], n_failed[step]);
	if (failures) {
		fprintf(stderr, "test_enospc_fuzz: %d failures\n", failures);
		return (1);
	}
	printf("test_enospc_fuzz: ok (seed %" PRIu64 ", %" PRIu64
	    " steps, %" PRIu64 " injected allocation failures)\n", seed,
	    only ? 1 : steps, n_injected);
	return (0);
}
