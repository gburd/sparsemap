/* SPDX-License-Identifier: MIT */
/*
 * test_validate.c - S1 regression: one definition of a valid map.
 *
 * sm_validate must reject any RLE-flagged chunk (this RLE-free build
 * cannot represent one), unaligned chunk starts, start+capacity
 * overflow, overlapping spans, and a stored chunk count that disagrees
 * with the walk; and sm_open, sm_open_copy and sm_deserialize must all
 * enforce it (empty map / NULL on failure) -- exactly the contract
 * sm_deserialize already had.
 *
 * Without the S1 fix, sm_open_copy returns a half-parsed map that later
 * crashes sm_add / sm_offset, and sm_validate accepts unaligned /
 * overlapping / overflowing chunks.
 */
#define SM_EXPOSE_STRUCT 1
#include <sm.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

#define CHECK(c)                                                              \
	do {                                                                  \
		if (!(c)) {                                                   \
			fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__,        \
			    __LINE__, #c);                                   \
			return (1);                                          \
		}                                                            \
	} while (0)

static uint8_t body[4096];
static size_t
put(size_t off, uint64_t v)
{
	memcpy(body + off, &v, 8);
	return (off + 8);
}

/* Every hostile body must be rejected by all three decode entry points:
 * sm_open leaves an empty valid map, sm_open_copy returns NULL (or a
 * valid map), sm_deserialize returns NULL (or a valid map).  A survivor
 * that is not valid is a failure. */
static int
reject(const char *name, size_t n)
{
	/* sm_open: caller-supplied buffer. */
	{
		size_t cap = n + 64;
		uint8_t *data = calloc(1, cap);
		CHECK(data != NULL);
		memcpy(data, body, n);
		sm_t m;
		memset(&m, 0, sizeof m);
		sm_open(&m, data, cap);
		if (!sm_validate(&m)) {
			fprintf(stderr, "FAIL %s: sm_open left invalid map\n",
			    name);
			free(data);
			return (1);
		}
		/* An empty map is the required outcome for a hostile body. */
		free(data);
	}
	/* sm_open_copy: NULL or a valid map. */
	{
		sm_t *m = sm_open_copy(body, n, 64);
		if (m != NULL && !sm_validate(m)) {
			fprintf(stderr,
			    "FAIL %s: sm_open_copy returned invalid map\n",
			    name);
			sm_free(m);
			return (1);
		}
		sm_free(m);
	}
	/* sm_deserialize: wrap in the v2 wire header, LE. */
	{
		size_t wn = 16 + n;
		uint8_t *w = calloc(1, wn);
		CHECK(w != NULL);
		uint32_t magic = 0x30316d73u;
		memcpy(w, &magic, 4);
		w[4] = 2;
		w[5] = 1;
		memcpy(w + 16, body, n);
		sm_t *m = sm_deserialize(w, wn);
		if (m != NULL && !sm_validate(m)) {
			fprintf(stderr,
			    "FAIL %s: sm_deserialize returned invalid map\n",
			    name);
			free(w);
			sm_free(m);
			return (1);
		}
		free(w);
		sm_free(m);
	}
	return (0);
}

int
main(void)
{
	size_t o;

	/* (b) unaligned chunk start (not a multiple of 2048). */
	memset(body, 0, sizeof body);
	o = put(0, 1);
	o = put(o, 1000);
	o = put(o, 3);
	CHECK(reject("unaligned start", o) == 0);

	/* strictly-descending starts. */
	memset(body, 0, sizeof body);
	o = put(0, 2);
	o = put(o, 4096);
	o = put(o, 3ULL << 2);
	o = put(o, 0);
	o = put(o, 3ULL << 2);
	CHECK(reject("descending starts", o) == 0);

	/* duplicate starts. */
	memset(body, 0, sizeof body);
	o = put(0, 2);
	o = put(o, 2048);
	o = put(o, 3);
	o = put(o, 2048);
	o = put(o, 3);
	CHECK(reject("duplicate starts", o) == 0);

	/* (c) start near UINT64_MAX, run overflows the index space. */
	memset(body, 0, sizeof body);
	o = put(0, 1);
	o = put(o, UINT64_MAX - 100);
	o = put(o, 3);
	CHECK(reject("start near 2^64", o) == 0);

	/* (a) An RLE-flagged descriptor: this RLE-free build cannot
	 * represent one, so sm_validate rejects any chunk carrying the RLE
	 * flag (top two bits 01) regardless of its length/capacity fields.
	 * This particular one (length 5000 over capacity 100) is also
	 * structurally invalid read as sparse; the cases after (e) are
	 * not. */
	memset(body, 0, sizeof body);
	o = put(0, 1);
	o = put(o, 0);
	{
		uint64_t rle = (1ULL << 62) | ((uint64_t)100 << 31) | 5000;
		o = put(o, rle);
	}
	CHECK(reject("RLE flag rejected", o) == 0);

	/* (e) stored chunk count 2^32-1 but a tiny body. */
	memset(body, 0, sizeof body);
	o = put(0, 0xFFFFFFFFULL);
	o = put(o, 0);
	o = put(o, 3);
	CHECK(reject("count 2^32-1", o) == 0);

	/* (d) two RLE-flagged chunks: rejected on the first RLE flag seen
	 * (the RLE-free reader never reaches the overlap check). */
	memset(body, 0, sizeof body);
	o = put(0, 2);
	o = put(o, 0);
	{
		uint64_t rle = (1ULL << 62) | ((uint64_t)4096 << 31) | 100;
		o = put(o, rle);
	}
	o = put(o, 2048);
	{
		uint64_t rle = (1ULL << 62) | ((uint64_t)2048 << 31) | 10;
		o = put(o, rle);
	}
	CHECK(reject("RLE-flagged chunks", o) == 0);

	/* (a) RLE-flagged descriptors that read as a structurally valid
	 * sparse chunk.  The RLE build writes sm_add_range(m, 0, 497) as one
	 * chunk at 0 with descriptor 0x40000400000001f1 (length 497,
	 * capacity 2048); read as sparse flags that is slots 2 and 3 ONES,
	 * members [128, 256), and through no-rle 5.9.0 it loaded as that.
	 * The second is a one-bit run at 4096 after a sparse chunk holding
	 * member 36, which loaded as {36} alone.  Every entry point must
	 * refuse both, and sm_validate must reject them in memory. */
	{
		static const uint64_t descs[2] = {
			UINT64_C(0x40000400000001f1),
			(UINT64_C(1) << 62) | (UINT64_C(2048) << 31) | 1
		};
		int k;
		for (k = 0; k < 2; k++) {
			sm_t *m, *raw;
			memset(body, 0, sizeof body);
			if (k == 0) {
				o = put(0, 1);
				o = put(o, 0);
				o = put(o, descs[k]);
			} else {
				o = put(0, 2);
				o = put(o, 0);
				o = put(o, 2);
				o = put(o, (uint64_t)1 << 36);
				o = put(o, 4096);
				o = put(o, descs[k]);
			}
			raw = sm_wrap(body, sizeof body);
			CHECK(raw != NULL);
			raw->m_data_used = o;
			CHECK(!sm_validate(raw));
			sm_free(raw);
			CHECK(reject("RLE flag, valid as sparse", o) == 0);
			m = sm_open_copy(body, o, 64);
			CHECK(m == NULL);
			sm_free(m);
		}
	}

	/* (h) a chunk with no member (here NONE in every slot but 31).  The
	 * writers never leave one, and through 5.8.5 sm_split could;
	 * sm_minimum then reported 0.  sm_open_copy drops it so the rest of
	 * the map opens. */
	memset(body, 0, sizeof body);
	o = put(0, 2);
	o = put(o, 4096);
	o = put(o, UINT64_C(0x1555555555555555));
	o = put(o, 8192);
	o = put(o, 2);
	o = put(o, 1);
	{
		sm_t *m = sm_open_copy(body, o, 64);
		CHECK(m != NULL && sm_validate(m) && sm_cardinality(m) == 1 &&
		    sm_minimum(m) == 8192);
		sm_free(m);
	}

	/* (i) a MIXED payload word of all zeros or all ones.  The writers
	 * store those as ZEROS / ONES flags, and writers through 5.2.0 did
	 * not; on a MIXED 0 word sm_maximum reported a bit that is not a
	 * member.  sm_validate rejects the shape in memory, and the decode
	 * entry points rewrite it to the flag form.  Slots 3 and 20 are
	 * MIXED, slot 3 holds member 196, slot 20 holds the word under
	 * test (members 1280..1343 when it is all ones). */
	{
		const uint64_t words[2] = { 0, UINT64_MAX };
		const uint64_t want_desc[2] = { (uint64_t)2 << 6,
			((uint64_t)2 << 6) | ((uint64_t)3 << 40) };
		int k;
		for (k = 0; k < 2; k++) {
			sm_t *m, *raw;
			uint64_t got;
			memset(body, 0, sizeof body);
			o = put(0, 1);
			o = put(o, 0);
			o = put(o, ((uint64_t)2 << 6) | ((uint64_t)2 << 40));
			o = put(o, 0x10);
			o = put(o, words[k]);
			/* In memory, as a caller that wraps bytes without
			 * sm_open sees them. */
			raw = sm_wrap(body, sizeof body);
			CHECK(raw != NULL);
			raw->m_data_used = o;
			CHECK(!sm_validate(raw));
			sm_free(raw);
			m = sm_open_copy(body, o, 64);
			CHECK(m != NULL && sm_validate(m));
			CHECK(sm_get_size(m) == o - 8);
			memcpy(&got, sm_get_data(m) + 16, 8);
			CHECK(got == want_desc[k]);
			CHECK(sm_cardinality(m) == (k == 0 ? 1u : 65u));
			CHECK(sm_maximum(m) == (k == 0 ? 196u : 1343u));
			CHECK(sm_minimum(m) == 196);
			sm_free(m);
		}
	}

	/* A legitimate map at the very top of the index space must NOT be
	 * rejected: the last valid chunk ends exactly at 2^64. */
	{
		sm_t *m = sm_create(4096);
		CHECK(m != NULL);
		CHECK(sm_add_grow(&m, 0xfffffffffffff800ULL) ==
		    0xfffffffffffff800ULL);
		CHECK(sm_validate(m));
		size_t sz = sm_serialized_size(m);
		uint8_t *buf = malloc(sz);
		CHECK(buf != NULL);
		CHECK(sm_serialize(m, buf, sz) == sz);
		sm_t *back = sm_deserialize(buf, sz);
		CHECK(back != NULL);
		CHECK(sm_contains(back, 0xfffffffffffff800ULL, NULL));
		free(buf);
		sm_free(back);
		sm_free(m);
	}

	/* sm_validate's chunk loop loaded a chunk's start before checking
	 * that the chunk lies inside m_data_used.  On a library-owned map
	 * whose count claims a chunk the bytes do not hold -- sm_create(8),
	 * count = 1 written into sm_get_data(), no sm_open -- that read 8
	 * bytes past the allocation (ASan heap-buffer-overflow).  It must
	 * just reject. */
	{
		sm_t *m = sm_create(8);
		const uint64_t one = 1;
		CHECK(m != NULL);
		CHECK(sm_get_capacity(m) == 8 && sm_get_size(m) == 8);
		memcpy(sm_get_data(m), &one, 8);
		CHECK(!sm_validate(m));
		sm_free(m);
	}

	printf("test_validate: S1 invariants OK\n");
	return (0);
}
