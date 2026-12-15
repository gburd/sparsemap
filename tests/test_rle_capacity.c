/* SPDX-License-Identifier: MIT */
/*
 * test_rle_capacity.c: RLE chunks with the capacities older writers
 * stored load as the chunks the current writers store.
 *
 * An RLE descriptor holds a run length and a capacity.  Every writer
 * since 5.9.0 stores a capacity that is a positive multiple of 2048, at
 * most 0x7FFFF800: roundup(length, 2048) when it lays the run down, or
 * more after sm_remove shortens the run from its end.  It splits a run
 * longer than 0x7FFFF800 bits.  Writers through 5.2.0 also stored
 * capacities that are not a multiple of 2048 (or below 2048), and 5.8.5
 * grew one chunk to 2^31 - 1 bits with capacity 0x7FFFFFFF.  The readers
 * agreed on all of them, but sm_union and sm_add near the end of such a
 * chunk built maps sm_validate rejects.
 *
 * For each legacy (length, capacity) at several starts, including one
 * whose run ends at 2^64 - 1: in memory sm_validate rejects the chunk;
 * sm_open, sm_open_copy and sm_deserialize all load it with the same
 * members, as the current form (and leave a current-form chunk's bytes
 * alone); and sm_add, sm_union with one bit and
 * sm_offset near the end of the run build valid maps with the right
 * members.  A run that needs a split cannot be opened in place without
 * 16 bytes of slack: sm_open then fails with ENOSPC and leaves the
 * buffer unchanged.
 */
#define SM_EXPOSE_STRUCT 1
#include <sm.h>

#include <errno.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>

/* The wire header's endian flag for a body in host byte order, as
 * sm_serialize writes it: 0x01 on a little-endian host, 0 on a big one. */
static uint8_t
host_wire_flags(void)
{
	const uint16_t one = 1;

	return (((const uint8_t *)&one)[0] == 1 ? 1 : 0);
}

#define MAX_BODY UINT64_C(0x7FFFF800)

static int failures;

#define CHECK(c, what, len, cap, start)                                     \
	do {                                                                \
		if (!(c)) {                                                 \
			if (failures < 30)                                  \
				fprintf(stderr,                             \
				    "FAIL %s:%d %s (len %#" PRIx64          \
				    " cap %#" PRIx64 " start %#" PRIx64     \
				    "): %s\n",                              \
				    __FILE__, __LINE__, (what), (len),      \
				    (cap), (start), #c);                    \
			failures++;                                         \
		}                                                           \
	} while (0)

static uint64_t
rle(uint64_t cap, uint64_t len)
{
	return ((UINT64_C(1) << 62) | (cap << 31) | len);
}

/* The members of the run [start, start + len) at its edges, and the
 * non-members around it. */
static void
check_members(sm_t *m, const char *what, uint64_t len, uint64_t cap,
    uint64_t start)
{
	const uint64_t last = start + len - 1;

	CHECK(m != NULL && sm_validate(m), what, len, cap, start);
	if (m == NULL)
		return;
	CHECK(sm_cardinality(m) == len, what, len, cap, start);
	CHECK(sm_minimum(m) == start && sm_maximum(m) == last, what, len, cap,
	    start);
	CHECK(sm_contains(m, start, NULL) && sm_contains(m, last, NULL), what,
	    len, cap, start);
	CHECK(start == 0 || !sm_contains(m, start - 1, NULL), what, len, cap,
	    start);
	CHECK(last == SM_IDX_MAX - 1 || !sm_contains(m, last + 1, NULL), what,
	    len, cap, start);
	CHECK(sm_next_member(m, last, NULL) == SM_IDX_MAX, what, len, cap,
	    start);
	CHECK(sm_rank(m, start, last, true) == len, what, len, cap, start);
	CHECK(sm_select(m, len - 1, true) == last, what, len, cap, start);
}

static int
cap_ok(uint64_t cap)
{
	return (cap > 0 && cap % 2048 == 0 && cap <= MAX_BODY);
}

/* Every RLE chunk of a loaded map has the current form, and a chunk
 * that already had it keeps its capacity. */
static void
check_form(sm_t *m, uint64_t len, uint64_t cap, uint64_t start)
{
	const uint8_t *d = sm_get_data(m);
	uint64_t count, c;
	size_t off = 8;

	memcpy(&count, d, 8);
	for (c = 0; c < count; c++) {
		uint64_t desc, l, k;
		memcpy(&desc, d + off + 8, 8);
		off += 16;
		l = desc & UINT64_C(0x7FFFFFFF);
		k = (desc >> 31) & UINT64_C(0x7FFFFFFF);
		CHECK((desc >> 62) == 1 && l <= k && cap_ok(k) &&
		        (len > MAX_BODY || !cap_ok(cap) ?
		                k == (l + 2047) / 2048 * 2048 :
		                k == cap),
		    "current RLE form", len, cap, start);
	}
	CHECK(count == (len > MAX_BODY ? 2u : 1u), "piece count", len, cap,
	    start);
}

/* sm_add, sm_union and sm_offset near the end of the run. */
static void
check_writers(sm_t *m, uint64_t len, uint64_t cap, uint64_t start)
{
	const uint64_t last = start + len - 1;
	const int64_t deltas[] = { -1, 1, 2, 63, 64, 65, 2047, 2048, 2049,
		4096 };
	size_t i;

	for (i = 0; i < sizeof(deltas) / sizeof(deltas[0]); i++) {
		const uint64_t x = last + (uint64_t)deltas[i];
		const int inside = deltas[i] < 0;
		sm_t *a, *q, *u;
		if (x >= SM_IDX_MAX || x < start)
			continue;
		a = sm_copy(m);
		CHECK(a != NULL && sm_add_grow(&a, x) == x, "add", len, cap,
		    start);
		CHECK(a != NULL && sm_validate(a), "add validates", len, cap,
		    start);
		CHECK(a != NULL && sm_cardinality(a) == len + !inside,
		    "add cardinality", len, cap, start);
		sm_free(a);
		q = sm_create(64);
		CHECK(sm_add_grow(&q, x) == x, "add to q", len, cap, start);
		u = sm_union(m, q);
		CHECK(u != NULL && sm_validate(u), "union validates", len, cap,
		    start);
		CHECK(u != NULL && sm_cardinality(u) == len + !inside,
		    "union cardinality", len, cap, start);
		CHECK(u != NULL && sm_contains(u, x, NULL), "union member", len,
		    cap, start);
		sm_free(u);
		sm_free(q);
	}
	if (start >= 4096 && last < SM_IDX_MAX - 4096) {
		const ssize_t shifts[] = { -2048, -100, -1, 1, 100, 2048 };
		for (i = 0; i < sizeof(shifts) / sizeof(shifts[0]); i++) {
			sm_t *o = sm_offset(m, shifts[i]);
			CHECK(o != NULL && sm_validate(o), "offset validates",
			    len, cap, start);
			CHECK(o != NULL && sm_cardinality(o) == len,
			    "offset cardinality", len, cap, start);
			sm_free(o);
		}
	}
}

static void
one_case(uint64_t len, uint64_t cap, uint64_t start)
{
	uint64_t body[3];
	uint8_t wire[16 + sizeof(body)];
	const uint32_t magic = 0x30316d73u;
	const int split = len > MAX_BODY;
	sm_t *raw, *c, *d, o;
	uint64_t *buf;

	body[0] = 1;
	body[1] = start;
	body[2] = rle(cap, len);

	/* In memory, the legacy form fails sm_validate (unless it is
	 * already the current form, the control case). */
	raw = sm_wrap((uint8_t *)body, sizeof(body));
	raw->m_data_used = sizeof(body);
	CHECK(sm_validate(raw) == cap_ok(cap), "in-memory validate", len, cap,
	    start);
	sm_free(raw);

	c = sm_open_copy((const uint8_t *)body, sizeof(body), 0);
	memset(wire, 0, 16);
	memcpy(wire, &magic, 4);
	wire[4] = 2;
	wire[5] = host_wire_flags();
	memcpy(wire + 16, body, sizeof(body));
	d = sm_deserialize(wire, sizeof(wire));
	check_members(c, "open_copy", len, cap, start);
	check_members(d, "deserialize", len, cap, start);
	if (c != NULL)
		check_form(c, len, cap, start);
	if (c != NULL && d != NULL)
		CHECK(sm_equals(c, d), "open_copy == deserialize", len, cap,
		    start);

	/* sm_open in place: exactly the stream, then with room. */
	buf = malloc(sizeof(body) + 16);
	memcpy(buf, body, sizeof(body));
	memset(&o, 0, sizeof(o));
	errno = 0;
	sm_open(&o, (uint8_t *)buf, sizeof(body));
	if (split) {
		CHECK(errno == ENOSPC && sm_is_empty(&o) &&
		        memcmp(buf, body, sizeof(body)) == 0,
		    "open without room: ENOSPC, buffer unchanged", len, cap,
		    start);
		memset(&o, 0, sizeof(o));
		sm_open(&o, (uint8_t *)buf, sizeof(body) + 16);
	}
	check_members(&o, "open", len, cap, start);
	if (c != NULL)
		CHECK(sm_equals(&o, c), "open == open_copy", len, cap, start);
	free(buf);

	if (c != NULL)
		check_writers(c, len, cap, start);
	sm_free(c);
	sm_free(d);
}

int
main(void)
{
	/* (length, capacity) pairs older writers stored, and controls. */
	static const uint64_t pairs[][2] = {
		{ 1, 64 }, { 64, 64 }, { 100, 200 }, { 1000, 1024 },
		{ 1024, 1088 }, { 2047, 2047 }, { 2000, 2049 }, { 2048, 2048 },
		{ 2048, 3000 }, { 2500, 3000 }, { 4095, 4095 }, { 1024, 25088 },
		{ 5000, 200000 }, { 4096, 4096 }, { MAX_BODY, MAX_BODY },
		{ 1, 4096 }, { 6144, 8192 }, { 100, 26624 },
		{ MAX_BODY, UINT64_C(0x7FFFFFFF) },
		{ MAX_BODY + 1, UINT64_C(0x7FFFFFFF) },
		{ UINT64_C(0x7FFFFFFE), UINT64_C(0x7FFFFFFF) },
		{ UINT64_C(0x7FFFFFFF), UINT64_C(0x7FFFFFFF) },
	};
	size_t i;

	for (i = 0; i < sizeof(pairs) / sizeof(pairs[0]); i++) {
		const uint64_t len = pairs[i][0], cap = pairs[i][1];
		/* Top: the largest 2048-aligned start whose capacity fits
		 * below 2^64, one window lower when the run fills it, so
		 * the run never sets bit 2^64 - 1 (SM_IDX_MAX). */
		const uint64_t top = (UINT64_C(0) - cap) & ~UINT64_C(2047);
		one_case(len, cap, 0);
		one_case(len, cap, UINT64_C(1) << 40);
		one_case(len, cap, top - (top + len == 0 ? 2048 : 0));
	}
	if (failures) {
		fprintf(stderr, "test_rle_capacity: %d failures\n", failures);
		return (1);
	}
	printf("test_rle_capacity: ok\n");
	return (0);
}
