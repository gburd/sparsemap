/* SPDX-License-Identifier: MIT */
/*
 * test_validate.c - S1 regression: one definition of a valid map.
 *
 * sm_validate must reject RLE-length-over-capacity, unaligned chunk
 * starts, start+capacity overflow, overlapping spans, and a stored
 * chunk count that disagrees with the walk; and sm_open, sm_open_copy
 * and sm_deserialize must all enforce it (empty map / NULL on failure)
 * -- exactly the contract sm_deserialize already had.
 *
 * Without the S1 fix, sm_open_copy returns a half-parsed map that later
 * crashes sm_add / sm_offset (the review's RLE-len>cap crash), and
 * sm_validate accepts unaligned / overlapping / overflowing chunks.
 */
#define SM_EXPOSE_STRUCT 1
#include <sm.h>

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>

/* The wire header's endian flag for a body in host byte order, as
 * sm_serialize writes it: 0x01 on a little-endian host, 0 on a big one. */
static uint8_t
host_wire_flags(void)
{
	const uint16_t one = 1;

	return (((const uint8_t *)&one)[0] == 1 ? 1 : 0);
}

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
		w[5] = host_wire_flags();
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

/* Stricter than reject(): the body must not load at all.  sm_open
 * leaves the empty map, the others return NULL. */
static int
refuse(const char *name, size_t n)
{
	uint8_t w[16 + sizeof(body)] = { 0 };
	const uint32_t magic = 0x30316d73u;
	uint8_t *data = calloc(1, n + 64);
	sm_t m, *c;

	CHECK(data != NULL);
	memcpy(data, body, n);
	memset(&m, 0, sizeof m);
	sm_open(&m, data, n + 64);
	if (!sm_is_empty(&m)) {
		fprintf(stderr, "FAIL %s: sm_open kept members\n", name);
		free(data);
		return (1);
	}
	free(data);
	c = sm_open_copy(body, n, 64);
	if (c != NULL) {
		fprintf(stderr, "FAIL %s: sm_open_copy accepted it\n", name);
		sm_free(c);
		return (1);
	}
	memcpy(w, &magic, 4);
	w[4] = 2;
	w[5] = 1;
	memcpy(w + 16, body, n);
	c = sm_deserialize(w, 16 + n);
	if (c != NULL) {
		fprintf(stderr, "FAIL %s: sm_deserialize accepted it\n", name);
		sm_free(c);
		return (1);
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

	/* (a) RLE length > capacity. */
	memset(body, 0, sizeof body);
	o = put(0, 1);
	o = put(o, 0);
	{
		uint64_t rle = (1ULL << 62) | ((uint64_t)100 << 31) | 5000;
		o = put(o, rle);
	}
	CHECK(reject("RLE len > cap", o) == 0);

	/* (e) stored chunk count 2^32-1 but a tiny body. */
	memset(body, 0, sizeof body);
	o = put(0, 0xFFFFFFFFULL);
	o = put(o, 0);
	o = put(o, 3);
	CHECK(reject("count 2^32-1", o) == 0);

	/* (e) stored chunk count 2^32 + 1 over one valid chunk.  A 32-bit
	 * size_t read it as 1, so every loader accepted the body. */
	memset(body, 0, sizeof body);
	o = put(0, (1ULL << 32) + 1);
	o = put(o, 0);
	o = put(o, 3);
	CHECK(refuse("count 2^32+1", o) == 0);

	/* A small-set header claiming 2^32 - 1 words: on a 32-bit size_t
	 * the body size 8 + 8 * (2^32 - 1) wraps to 0. */
	memset(body, 0, sizeof body);
	o = put(0, (1ULL << 63) | 0xFFFFFFFFULL);
	CHECK(refuse("small 2^32-1 words", o) == 0);

	/* (d) two RLE chunks whose spans overlap: start 0 with cap 4096
	 * covers [0, 4096), the second starts at 2048 (< 4096). */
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
	CHECK(reject("overlapping spans", o) == 0);

	/* (d) a chunk after one that reaches 2^64: RLE start 2^64 - 8192,
	 * cap 8192, then a sparse chunk at 2^64 - 6144, inside that span.
	 * Through 5.8.5 the overlap test was skipped when the previous
	 * end wrapped to 0, and sm_or produced exactly this map. */
	memset(body, 0, sizeof body);
	o = put(0, 2);
	o = put(o, UINT64_MAX - 8191);
	{
		uint64_t rle = (1ULL << 62) | ((uint64_t)8192 << 31) | 8191;
		o = put(o, rle);
	}
	o = put(o, UINT64_MAX - 6143);
	o = put(o, 3);
	CHECK(reject("chunk after the 2^64 end", o) == 0);
	{
		/* 5.8.5 accepted it as valid, so reject() alone cannot tell. */
		sm_t *m = sm_open_copy(body, o, 64);
		CHECK(m == NULL || sm_is_empty(m));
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
