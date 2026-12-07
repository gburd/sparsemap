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
 * SM_FUZZ_STEPS sets the number of steps (default 20000), SM_FUZZ_SEED
 * the seed (default 1), and SM_FUZZ_STEP runs that one step only, to
 * reproduce a reported failure.
 */
#define SM_EXPOSE_STRUCT 1
#include <sm.h>

#include <errno.h>
#include <inttypes.h>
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

/*
 * True when the map holds exactly the oracle's members: it validates,
 * its cardinality, minimum and maximum agree, every interval is fully
 * set (rank), and the positions just outside each interval are clear.
 * With the cardinality equal to the total interval length, full
 * intervals leave no room for a stray member elsewhere.
 */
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
		if ((uint64_t)sm_rank(m, o->lo[i], o->hi[i] - 1, true) != len)
			return (false);
		if (!sm_contains(m, o->lo[i], NULL) ||
		    !sm_contains(m, o->hi[i] - 1, NULL))
			return (false);
		if (o->lo[i] > 0 && sm_contains(m, o->lo[i] - 1, NULL))
			return (false);
		if (sm_contains(m, o->hi[i], NULL))
			return (false);
	}
	if ((uint64_t)sm_cardinality(m) != total)
		return (false);
	if (o->n > 0 && (sm_minimum(m) != o->lo[0] ||
	    sm_maximum(m) != o->hi[o->n - 1] - 1))
		return (false);
	return (true);
}

/* One fuzz step's state. */
typedef struct {
	uint64_t seed;   /* run seed */
	uint64_t step;   /* step number */
	sm_t *m;         /* the map under test */
	uint8_t *buf;    /* caller buffer when wrapped, else NULL */
	size_t spare;    /* capacity requested past the used size */
	iv_t o;          /* oracle for the map before the op */
	uint8_t *snap;   /* the used bytes before the op */
	size_t snap_used;
	char what[160];  /* the op, for a failure report */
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
		    "seed %" PRIu64 " step %" PRIu64 " (%s, spare %zu, %zu "
		    "intervals): %s: %s\n",
		    st->seed, st->step, st->buf ? "wrapped" : "owned",
		    st->spare, st->o.n, st->what, why);
	if (!verbose)
		return;
	for (i = 0; i < st->o.n; i++)
		fprintf(stderr, "  [%" PRIu64 ", %" PRIu64 ")\n", st->o.lo[i],
		    st->o.hi[i]);
	dump_bytes("before", st->snap, st->snap_used);
	dump_bytes("after", st->m->m_data, st->m->m_data_used);
}

/* The call succeeded: the map must equal the oracle after the op. */
static void
judge_ok(const step_t *st, const iv_t *after)
{
	if (!matches(st->m, after))
		violation(st, "succeeded but the map differs from the oracle");
}

/*
 * The call reported failure: `failed` says the return value was the
 * failure value, `err` is errno after the call and `want` the errno sm.h
 * documents.  The used bytes must equal the snapshot.
 */
static void
judge_failed(const step_t *st, bool failed, int err, int want)
{
	if (!failed) {
		violation(st, "returned neither success nor failure");
		return;
	}
	if (err != want) {
		violation(st, "failed with the wrong errno");
		return;
	}
	if (st->m->m_data_used != st->snap_used ||
	    memcmp(st->m->m_data, st->snap, st->snap_used) != 0) {
		violation(st, "failed but changed the used bytes");
		return;
	}
	if (!matches(st->m, &st->o))
		violation(st, "failed and the map differs from the oracle");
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
			{
				iv_t out = { 0 };
				size_t i2;
				for (i2 = 0; i2 < o->n; i2++) {
					const uint64_t a = o->lo[i2];
					const uint64_t b = o->hi[i2];
					iv_push(&out, a, b < base ? b : base);
					iv_push(&out, a > base + len ? a :
					    base + len, b);
				}
				iv_swap(o, &out);
			}
			break;
		}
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

static void
op_add(rng_t *r, step_t *st)
{
	const uint64_t idx = pick_idx(r, &st->o);
	uint64_t rc;
	int err;
	snprintf(st->what, sizeof(st->what), "sm_add(%" PRIu64 ")", idx);
	errno = 0;
	rc = sm_add(st->m, idx);
	err = errno;
	if (idx == SM_IDX_MAX) {
		judge_failed(st, rc == SM_IDX_MAX, err, EINVAL);
	} else if (rc == idx) {
		iv_t after;
		iv_copy(&after, &st->o);
		iv_add(&after, idx, idx + 1);
		judge_ok(st, &after);
		iv_free(&after);
	} else {
		judge_failed(st, rc == SM_IDX_MAX, err, ENOSPC);
	}
}

/* One step: shape, tighten, snapshot, one op, judge. */
static void
run_step(uint64_t seed, uint64_t step)
{
	step_t st;
	rng_t r;
	memset(&st, 0, sizeof(st));
	st.seed = seed;
	st.step = step;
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

	op_add(&r, &st);

	free(st.snap);
	iv_free(&st.o);
	sm_free(st.m);
	free(st.buf);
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
	uint64_t step;

	if (only != NULL && *only != '\0') {
		verbose = true;
		run_step(seed, strtoull(only, NULL, 0));
	} else {
		for (step = 0; step < steps; step++)
			run_step(seed, step);
	}
	if (failures) {
		fprintf(stderr, "test_enospc_fuzz: %d failures\n", failures);
		return (1);
	}
	printf("test_enospc_fuzz: ok (seed %" PRIu64 ", %" PRIu64
	    " steps)\n", seed, only ? 1 : steps);
	return (0);
}
