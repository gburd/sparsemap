/*
 * test_rank_none.c: every reader agrees with sm_contains on a sparse
 * chunk whose SM_PAYLOAD_NONE flags sit below its data slots.
 *
 * A NONE flag (2#01) marks a slot with no bits that still keeps its 64
 * positions: sm_contains, sm_select, sm_minimum, sm_maximum, the
 * iterators and the encoder all address slot s at s * 64.  sm_validate
 * accepts NONE flags anywhere as long as the highest data slot fits the
 * reduced capacity, and the encoder can write NONE between data slots.
 * sm_rank skipped a NONE slot without advancing past its 64 positions,
 * so it counted every later slot's bits 64 positions too low: on
 * {NONE, ONES} sm_rank(0, 63) was 64 and sm_rank(64, 127) was 0.
 *
 * sm_scan had the same mistake in __sm_chunk_scan and delivered every
 * later slot's members 64 positions too low.
 *
 * The streams are built by hand so the descriptor shape is exact: random
 * flags per slot, NONE flags only where the capacity rule still holds,
 * random mixed payloads, and a second chunk after a gap.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "sm.h"

/* The wire header's endian flag for a body in host byte order, as
 * sm_serialize writes it: 0x01 on a little-endian host, 0 on a big one. */
static uint8_t
host_wire_flags(void)
{
	const uint16_t one = 1;

	return (((const uint8_t *)&one)[0] == 1 ? 1 : 0);
}

static uint64_t rng_state = UINT64_C(0x2545f4914f6cdd1d);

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
fail(const char *what, int round, uint64_t at, uint64_t got, uint64_t want)
{
	if (failures < 20)
		fprintf(stderr, "FAIL round %d %s at %llu: got %llu want %llu\n",
		    round, what, (unsigned long long)at,
		    (unsigned long long)got, (unsigned long long)want);
	failures++;
}

/* sm_scan output, collected for comparison with the oracle walk. */
static uint64_t scanned[4096];
static size_t nscanned;

static void
collect(uint64_t vec[], size_t n, void *aux)
{
	size_t i;

	(void)aux;
	for (i = 0; i < n; i++) {
		if (nscanned < 4096)
			scanned[nscanned] = vec[i];
		nscanned++;
	}
}

static void
put(uint8_t *p, uint64_t w)
{
	memcpy(p, &w, sizeof(w));
}

/*
 * Append one sparse chunk at `start` to the stream at b + *off, setting
 * the oracle bits for every member it holds.  Returns false when the
 * random descriptor has no member (an empty chunk is rejected by
 * sm_validate, so the caller retries).
 */
static int
add_chunk(uint8_t *b, size_t *off, uint64_t start, uint8_t *oracle)
{
	uint64_t desc = 0, payload[32];
	int s, highest = -1, nnone = 0, nmixed = 0;
	unsigned flag[32];

	for (s = 0; s < 32; s++) {
		const uint64_t r = rng() % 8;
		flag[s] = r < 2 ? 0u : r < 4 ? 1u : r < 6 ? 2u : 3u;
	}
	flag[31] = 0; /* NONE in slot 31 would read as an RLE descriptor */
	for (s = 0; s < 32; s++) {
		if (flag[s] & 2)
			highest = s;
		else if (flag[s] == 1)
			nnone++;
	}
	if (highest < 0)
		return (0);
	/* Keep the capacity rule: (highest + 1) * 64 <= 2048 - 64 * nnone. */
	for (s = 31; s >= 0 && (highest + 1) * 64 > 2048 - 64 * nnone; s--) {
		if (flag[s] == 1) {
			flag[s] = 0;
			nnone--;
		}
	}
	for (s = 0; s < 32; s++) {
		desc |= (uint64_t)flag[s] << (2 * s);
		if (flag[s] == 2) {
			uint64_t w;
			do {
				w = rng() & rng();
			} while (w == 0 || w == UINT64_MAX);
			payload[nmixed++] = w;
			{
				int bit;
				for (bit = 0; bit < 64; bit++)
					if ((w >> bit) & 1)
						oracle[(uint64_t)s * 64 + (uint64_t)bit +
						    (start == 0 ? 0 : 2048)] = 1;
			}
		} else if (flag[s] == 3) {
			memset(oracle + (uint64_t)s * 64 + (start == 0 ? 0 : 2048),
			    1, 64);
		}
	}
	put(b + *off, start);
	put(b + *off + 8, desc);
	*off += 16;
	for (s = 0; s < nmixed; s++) {
		put(b + *off, payload[s]);
		*off += 8;
	}
	return (1);
}

int
main(void)
{
	static uint8_t buf[16 + 8 + 2 * (16 + 32 * 8)];
	static uint8_t oracle[4096];
	const uint64_t second = 1u << 20; /* window of the second chunk */
	int round;

	for (round = 0; round < 3000; round++) {
		size_t off = 24, i;
		uint64_t ones = 0, min = SM_IDX_MAX, max = 0, card;
		sm_t *m;

		memset(oracle, 0, sizeof(oracle));
		/* Retry each chunk until its random descriptor holds a member. */
		while (!add_chunk(buf, &off, 0, oracle))
			;
		while (!add_chunk(buf, &off, second, oracle))
			;
		/* The magic is a host-order uint32_t, like the body. */
		{
			const uint32_t magic = 0x30316d73u;

			memcpy(buf, &magic, 4);
		}
		buf[4] = 2;
		buf[5] = host_wire_flags();
		buf[6] = buf[7] = 0;
		put(buf + 8, 0);
		put(buf + 16, 2);

		m = sm_deserialize(buf, off);
		if (m == NULL || !sm_validate(m)) {
			fail("deserialize", round, 0, 0, 1);
			sm_free(m);
			continue;
		}
		nscanned = 0;
		sm_scan(m, collect, 0, NULL);
		/* Oracle index i maps to member i (chunk 0) or second + i - 2048. */
		for (i = 0; i < 4096; i++) {
			const uint64_t x = i < 2048 ? i : second + i - 2048;
			if ((uint64_t)sm_contains(m, x, NULL) != oracle[i])
				fail("contains", round, x, !oracle[i], oracle[i]);
			if (oracle[i]) {
				if (min == SM_IDX_MAX)
					min = x;
				max = x;
				if (sm_select(m, ones, true) != x)
					fail("select1", round, x,
					    sm_select(m, ones, true), x);
				if (ones >= nscanned || scanned[ones] != x)
					fail("scan", round, x, ones < nscanned ?
					    scanned[ones] : SM_IDX_MAX, x);
				ones++;
			}
			if (i % 7 == 0 || oracle[i] != oracle[i ? i - 1 : 0]) {
				const size_t r1 = sm_rank(m, 0, x, true);
				uint64_t q = x + 1, rm = 0;
				if (r1 != ones)
					fail("rank1", round, x, r1, ones);
				sm_rank_many(m, &q, (size_t *)&rm, 1);
				if (rm != ones)
					fail("rank_many", round, x, rm, ones);
			}
		}
		if (nscanned != ones)
			fail("scan count", round, 0, nscanned, ones);
		card = sm_cardinality(m);
		if (card != ones)
			fail("cardinality", round, 0, card, ones);
		if (sm_minimum(m) != min)
			fail("minimum", round, 0, sm_minimum(m), min);
		if (sm_maximum(m) != max)
			fail("maximum", round, 0, sm_maximum(m), max);
		if (sm_next_member(m, SM_IDX_MAX, NULL) != min)
			fail("next_member", round, 0,
			    sm_next_member(m, SM_IDX_MAX, NULL), min);
		/* The unset tail is ~2^64 positions: SIZE_MAX on ILP32. */
		if (sm_rank(m, 1u << 30, SM_IDX_MAX - 1, false) !=
		    (SIZE_MAX < UINT64_MAX ? SIZE_MAX :
		                             (size_t)(SM_IDX_MAX - (1u << 30))))
			fail("rank0 tail", round, 0, 0, 0);
		sm_free(m);
	}
	if (failures) {
		fprintf(stderr, "%d failures\n", failures);
		return (1);
	}
	printf("test_rank_none: ok\n");
	return (0);
}
