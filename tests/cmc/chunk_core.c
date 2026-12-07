/* SPDX-License-Identifier: MIT */
/*
 * chunk_core.c: a libcmc direct-mode core whose world is one sparse
 * sparsemap chunk, checked against a bit-by-bit reference.
 *
 * The state is a chunk exactly as sm.c stores it: the 64-bit descriptor
 * (thirty-two 2-bit flags) followed by one payload word per MIXED flag.
 * Only the low `slots` flags vary; the rest stay ZEROS.  Two actions
 * reach every state of that space:
 *
 *   ASSIGN(s, v)  slot s becomes ZEROS, NONE, ONES or MIXED with one of
 *                 five payload words (the descriptor alphabet);
 *   SET(b)        sets bit b through the library's own path: widen a
 *                 reduced-capacity chunk with __sm_chunk_increase_capacity
 *                 as __sm_map_set does, then the two-phase
 *                 __sm_chunk_set_bit protocol of __sparsemap_add.
 *
 * The invariant is checked in every reachable state: __sm_chunk_rank
 * (value true) over every [from, to] drawn from a boundary set equals
 * the count of set bits computed from the expanded words.
 *
 * sm.c is included directly so its static functions are reachable.  The
 * build picks the sm.c to check with -I (the worktree's, or an old
 * release's extracted with git show).
 */
#define _GNU_SOURCE
#include "sm.c"

#include "cmc.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CK_MAXSLOTS 8
#define CK_NVALUES  8 /* ZEROS, NONE, ONES, five MIXED payloads */

enum { CK_ASSIGN = 1, CK_SET = 2 };

/* The five MIXED payloads: a low bit, the top bit, both alternating
 * patterns, and one fixed irregular word. */
static const uint64_t ck_payload[5] = {
	UINT64_C(0x0000000000000001), UINT64_C(0x8000000000000000),
	UINT64_C(0x5555555555555555), UINT64_C(0xAAAAAAAAAAAAAAAA),
	UINT64_C(0x0F1E2D3C4B5A6978),
};

typedef struct {
	int slots; /* flags 0 .. slots-1 vary */
} CkCfg;

/* One chunk: m[0] is the descriptor, m[1 ..] its payload words, and
 * every word past the last payload word is zero (the state is
 * canonical: equal chunks have equal bytes). */
typedef struct {
	uint64_t m[1 + CK_MAXSLOTS];
} CkState;

/*
 * Decode a chunk into per-slot flags and the 64 bits each slot holds,
 * without any sm.c helper.  NONE and ZEROS hold no bit.
 */
static void
ck_expand(const uint64_t *m, unsigned flags[32], uint64_t words[32])
{
	size_t next = 1;
	int s;

	for (s = 0; s < 32; s++) {
		flags[s] = (unsigned)((m[0] >> (2 * s)) & 3u);
		switch (flags[s]) {
		case SM_PAYLOAD_ONES:
			words[s] = ~UINT64_C(0);
			break;
		case SM_PAYLOAD_MIXED:
			words[s] = m[next++];
			break;
		default:
			words[s] = 0;
			break;
		}
	}
}

/* Build a canonical chunk from flags and words (the inverse of
 * ck_expand), again without sm.c. */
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

/* Set bits of the expanded chunk in [0, x), x <= 2048. */
static uint64_t
ck_below(const uint64_t words[32], uint64_t x)
{
	uint64_t n = 0;
	uint64_t s;

	for (s = 0; s < x / 64; s++)
		n += (uint64_t)__builtin_popcountll(words[s]);
	if (x % 64 != 0)
		n += (uint64_t)__builtin_popcountll(words[x / 64] &
		    ((UINT64_C(1) << (x % 64)) - 1));
	return (n);
}

/* ---- the vtable ------------------------------------------------------ */

static void
ck_cfg_default(void *cfgv)
{
	CkCfg *c = cfgv;

	c->slots = 4;
}

static int
ck_cfg_set(void *cfgv, const char *k, const char *v)
{
	CkCfg *c = cfgv;

	if (strcmp(k, "slots") == 0) {
		c->slots = atoi(v);
		return (c->slots >= 1 && c->slots <= CK_MAXSLOTS ? 0 : -1);
	}
	return (-1);
}

static int
ck_nnodes(const void *cfg)
{
	(void)cfg;
	return (1);
}

static void
ck_init(const void *cfg, int node, void *sv)
{
	(void)cfg;
	(void)node;
	memset(sv, 0, sizeof(CkState));
}

/* The bit positions SET may target in slot s: its first two and its
 * last. */
static const unsigned ck_set_off[3] = { 0, 1, 63 };

static int
ck_actions(const void *cfgv, const void *sv, CmcAction *a, int max)
{
	const CkCfg *c = cfgv;
	int n = 0;
	int s;
	int v;
	int k;

	(void)sv;
	for (s = 0; s < c->slots; s++) {
		for (v = 0; v < CK_NVALUES && n < max; v++)
			a[n++] = CMC_ACT(CK_ASSIGN, s, v, 0, 0);
		for (k = 0; k < 3 && n < max; k++)
			a[n++] = CMC_ACT(CK_SET, 0, 0, 0,
			    (uint32_t)(64 * s) + ck_set_off[k]);
	}
	return (n);
}

/*
 * Set bit idx of the chunk in m (room for 34 words) the way
 * __sm_map_set and __sparsemap_add do for a bit inside a sparse chunk.
 */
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

static void
ck_step(const void *cfgv, int node, void *sv, const CmcEvent *ev,
    CmcOut *out)
{
	CkState *st = sv;
	unsigned flags[32];
	uint64_t words[32];
	uint64_t buf[34];

	(void)cfgv;
	(void)node;
	out->n = 0;
	if (CMC_ACT_KIND(ev->action) == CK_ASSIGN) {
		const unsigned s = CMC_ACT_A(ev->action);
		const unsigned v = CMC_ACT_B(ev->action);

		ck_expand(st->m, flags, words);
		flags[s] = v == 0 ? SM_PAYLOAD_ZEROS :
		    v == 1 ? SM_PAYLOAD_NONE : v == 2 ? SM_PAYLOAD_ONES :
		    SM_PAYLOAD_MIXED;
		words[s] = v >= 3 ? ck_payload[v - 3] : 0;
		ck_build(st, flags, words);
		return;
	}
	memset(buf, 0, sizeof(buf));
	memcpy(buf, st->m, sizeof(st->m));
	ck_lib_set(buf, CMC_ACT_D(ev->action));
	memcpy(st->m, buf, sizeof(st->m));
}

/* ---- the property ---------------------------------------------------- */

/* The [from, to] endpoints the rank property tries: the first, second,
 * second-to-last and last position of each varying slot and of the
 * slot after them, and the top of the chunk. */
static size_t
ck_points(const CkCfg *c, uint64_t *pt)
{
	size_t n = 0;
	int s;

	for (s = 0; s <= c->slots; s++) {
		pt[n++] = (uint64_t)(64 * s);
		pt[n++] = (uint64_t)(64 * s + 1);
		pt[n++] = (uint64_t)(64 * s + 62);
		pt[n++] = (uint64_t)(64 * s + 63);
	}
	pt[n++] = 2047;
	return (n);
}

static bool
inv_rank(const CmcWorld *w, CmcWhy *why)
{
	const CkCfg *c = cmc_cfg(w);
	const CkState *st = cmc_node(w, 0);
	__sm_chunk_t chunk;
	unsigned flags[32];
	uint64_t words[32];
	uint64_t pt[4 * (CK_MAXSLOTS + 1) + 1];
	const size_t np = ck_points(c, pt);
	size_t i;
	size_t j;

	ck_expand(st->m, flags, words);
	__sm_chunk_init(&chunk, (uint8_t *)(uintptr_t)st->m);
	for (i = 0; i < np; i++) {
		for (j = i; j < np; j++) {
			const uint64_t from = pt[i];
			const uint64_t to = pt[j];
			const uint64_t want =
			    ck_below(words, to + 1) - ck_below(words, from);
			__sm_chunk_rank_t rank;
			const size_t got = __sm_chunk_rank(&rank, true, &chunk,
			    (size_t)from, (size_t)to);

			if ((uint64_t)got != want) {
				cmc_why(why,
				    "rank1[%llu, %llu] = %zu, reference %llu",
				    (unsigned long long)from,
				    (unsigned long long)to, got,
				    (unsigned long long)want);
				return (false);
			}
		}
	}
	return (true);
}

/* ---- descriptions ---------------------------------------------------- */

static void
ck_describe(const void *cfgv, int node, const void *sv, FILE *f)
{
	const CkCfg *c = cfgv;
	const CkState *st = sv;
	static const char *const name[4] = { "ZEROS", "NONE", "MIXED",
		"ONES" };
	unsigned flags[32];
	uint64_t words[32];
	int s;

	(void)node;
	ck_expand(st->m, flags, words);
	fprintf(f, "  desc=%016llx", (unsigned long long)st->m[0]);
	for (s = 0; s < c->slots; s++) {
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
		fprintf(f, "SET(%u)", (unsigned)CMC_ACT_D(a));
}

static const CmcCore ck_core = {
	.name = "chunk",
	.state_size = sizeof(CkState),
	.durable_size = 0,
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
	CMC_INVARIANT(Rank1, inv_rank),
};

static const CmcModel ck_model = {
	"chunk", &ck_core, ck_props, 1, 0, false, 0, NULL, NULL,
};

int
main(int argc, char **argv)
{
	static const CmcModelEntry models[] = { { "chunk", &ck_model } };

	return (cmc_main(argc, argv, models, 1));
}
