/* SPDX-License-Identifier: MIT */
/*
 * test_enospc_unchanged.c - a mutating call that fails leaves the map
 * as it was.
 *
 * sm.h promises ENOSPC and an unchanged map when the buffer is too
 * small.  Each case below is a minimised test_enospc_fuzz report: it
 * builds a map, fits its buffer tightly, snapshots the used bytes, makes
 * the call that must fail, and compares the bytes.
 *
 * sm_add on an empty chunk-mode map wrote a small-set header before it
 * knew the member's word fits, and returned ENOSPC with the map turned
 * into a small-set map; on a small-set map it promoted to chunk form,
 * then failed the insert and returned ENOSPC with the map left promoted.
 * Both still passed sm_validate and held the same members, but the
 * bytes a caller may have persisted or compared had changed.  In the
 * no-rle variant the [0, 94) case already fails in the promote; a map
 * {0} with a little slack promotes and then fails the insert.
 *
 * The in-place set operations build the result out of place and copy it
 * in.  The out-of-place constructors return NULL for an empty result and
 * for an allocation failure alike, and the in-place wrappers took every
 * NULL as "empty": a failed allocation cleared dst and returned it as a
 * success.  They must return NULL and leave dst alone.
 *
 * sm_split restored both maps only when its body failed with ENOSPC.  A
 * median split (idx SM_IDX_MAX) of a one-member small-set map has no
 * split point and fails with errno 0, after the body has promoted the
 * map to chunk form in place.
 *
 * sm_add_many of two or more members into a buffer too small for the
 * result returned false with errno untouched (one member goes through
 * sm_add and did set ENOSPC), so a caller could not tell a full buffer
 * from a failed allocation.
 *
 * sm_remove demoted the map to small-set form after __sm_map_unset had
 * already failed with ENOSPC.  A clear that turns a ONES word MIXED in
 * an exact-fit buffer cannot take the payload word it needs, so the call
 * fails and must leave the map as it was.  A clear that only shrinks the
 * stream (emptying a chunk) needs no room and succeeds.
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

/* The used bytes of m before a call. */
typedef struct {
	uint8_t b[1024];
	size_t used;
} snap_t;

static void
take(snap_t *s, const sm_t *m)
{
	s->used = m->m_data_used;
	memcpy(s->b, m->m_data, s->used);
}

static void
expect_unchanged(const char *what, const snap_t *s, const sm_t *m,
    uint64_t rc, int err)
{
	if (rc != SM_IDX_MAX || err != ENOSPC) {
		fprintf(stderr, "%s: expected ENOSPC, got rc %" PRIu64
		    " errno %d\n", what, rc, err);
		failures++;
		return;
	}
	if (m->m_data_used != s->used ||
	    memcmp(m->m_data, s->b, s->used) != 0) {
		fprintf(stderr, "%s: failed but changed the map (%zu -> %zu "
		    "bytes)\n", what, s->used, m->m_data_used);
		failures++;
	}
}

/* sm_add of a small-set member into an empty map with no room. */
static void
add_into_empty(void)
{
	sm_t *m = sm_create(8);
	snap_t s;
	uint64_t rc;
	int err;
	take(&s, m);
	errno = 0;
	rc = sm_add(m, 1000);
	err = errno;
	expect_unchanged("sm_add(1000) on an empty 8-byte map", &s, m, rc, err);
	sm_free(m);
}

/* sm_add past the small-set span into a small-set map that fits
 * exactly: the promote fits, the new chunk does not. */
static void
add_past_small(void)
{
	sm_t *m = sm_create(1024);
	snap_t s;
	uint64_t rc;
	int err;
	if (!sm_add_range(m, 0, 94))
		failures++;
	m = sm_set_data_size(m, NULL, sm_get_size(m));
	take(&s, m);
	errno = 0;
	rc = sm_add(m, 81920);
	err = errno;
	expect_unchanged("sm_add(81920) on [0, 94) at exact fit", &s, m, rc,
	    err);
	sm_free(m);
}

/* Fails the next allocation once armed. */
static bool fail_next;

static void *
failing_malloc(size_t n)
{
	if (fail_next) {
		fail_next = false;
		return (NULL);
	}
	return (malloc(n));
}

/* Each in-place set op with its first allocation failing. */
static void
inplace_alloc_failure(void)
{
	static sm_t *(*const fns[4])(sm_t *, const sm_t *) = {
		sm_union_inplace, sm_intersection_inplace,
		sm_difference_inplace, sm_xor_inplace
	};
	static const char *const names[4] = { "sm_union_inplace",
		"sm_intersection_inplace", "sm_difference_inplace",
		"sm_xor_inplace" };
	const sm_allocator_t hooks = { failing_malloc, NULL, NULL };
	const sm_allocator_t libc = { NULL, NULL, NULL };
	int k;
	for (k = 0; k < 4; k++) {
		sm_t *dst = sm_create(4096);
		sm_t *src = sm_create(4096);
		sm_t *rc;
		snap_t s;
		sm_add(dst, 5000);
		sm_add(dst, 9000);
		sm_add(src, 9000);
		sm_add(src, 20000);
		take(&s, dst);
		sm_set_allocator(hooks);
		fail_next = true;
		rc = fns[k](dst, src);
		fail_next = false;
		sm_set_allocator(libc);
		if (rc != NULL || dst->m_data_used != s.used ||
		    memcmp(dst->m_data, s.b, s.used) != 0) {
			fprintf(stderr, "%s: allocation failure gave %s with "
			    "%zu members (want NULL, 2 members)\n", names[k],
			    rc == NULL ? "NULL" : "dst", sm_cardinality(dst));
			failures++;
		}
		sm_free(dst);
		sm_free(src);
	}
}

/* sm_split at the median of a one-member small-set map. */
static void
split_median_single(void)
{
	sm_t *m = sm_create(64);
	sm_t *other = sm_create(64);
	snap_t s;
	uint64_t rc;
	sm_add(m, 0);
	take(&s, m);
	rc = sm_split(m, SM_IDX_MAX, other);
	if (rc != SM_IDX_MAX || m->m_data_used != s.used ||
	    memcmp(m->m_data, s.b, s.used) != 0 ||
	    sm_cardinality(other) != 0) {
		fprintf(stderr, "sm_split median of {0}: rc %" PRIu64 ", map "
		    "%zu -> %zu bytes\n", rc, s.used, m->m_data_used);
		failures++;
	}
	sm_free(m);
	sm_free(other);
}

/* sm_add_many of members that need a second chunk, at exact fit. */
static void
add_many_full(void)
{
	static const uint64_t arr[] = { 100000, 100001, 300000 };
	sm_t *m = sm_create(1024);
	snap_t s;
	bool ok;
	int err;
	sm_add_range(m, 5000, 9000);
	m = sm_set_data_size(m, NULL, sm_get_size(m));
	take(&s, m);
	errno = 0;
	ok = sm_add_many(m, arr, 3);
	err = errno;
	expect_unchanged("sm_add_many of 3 at exact fit", &s, m,
	    ok ? 0 : SM_IDX_MAX, err);
	sm_free(m);
}

/* sm_remove that needs one more vector, at exact fit. */
static void
remove_full(void)
{
	sm_t *src = sm_create(1024);
	sm_t *m;
	snap_t s;
	uint64_t rc;
	int err;
	sm_add(src, 5156);
	m = sm_offset(src, -5000);
	sm_free(src);
	m = sm_set_data_size(m, NULL, sm_get_size(m));
	take(&s, m);
	errno = 0;
	rc = sm_remove(m, 156);
	err = errno;
	/* Emptying the chunk shrinks the stream, so it needs no room. */
	if (rc != 156 || sm_contains(m, 156, NULL) || !sm_is_empty(m)) {
		fprintf(stderr, "sm_remove(156) of {156} at exact fit: rc %"
		    PRIu64 " errno %d\n", rc, err);
		failures++;
	}
	sm_free(m);

	/* Clearing one bit of a ONES word turns it MIXED, which needs a
	 * payload word that an exact-fit buffer does not have. */
	m = sm_create(1024);
	sm_add_range(m, 5120, 5184);
	sm_add(m, 5000);
	m = sm_set_data_size(m, NULL, sm_get_size(m));
	take(&s, m);
	errno = 0;
	rc = sm_remove(m, 5150);
	err = errno;
	expect_unchanged("sm_remove(5150) of a ONES word at exact fit", &s, m,
	    rc, err);
	sm_free(m);
}

/* sm_add past the small-set span into a small-set map {0} with 16
 * bytes of slack: the promote fits, the new chunk does not. */
static void
add_past_small_slack(void)
{
	sm_t *m = sm_create(1024);
	snap_t s;
	uint64_t rc;
	int err;
	sm_add(m, 0);
	m = sm_set_data_size(m, NULL, 32);
	take(&s, m);
	errno = 0;
	rc = sm_add(m, 76242);
	err = errno;
	expect_unchanged("sm_add(76242) on {0} in 32 bytes", &s, m, rc, err);
	sm_free(m);
}

/* sm_add into an exact-fit sm_offset result whose chunk has NONE slots:
 * widening the chunk rewrites its descriptor, so the add must find no
 * room before it widens. */
static void
add_reduced_capacity_full(void)
{
	sm_t *src = sm_create(0);
	sm_t *m;
	snap_t s;
	uint64_t rc;
	int err;
	sm_add_grow(&src, 1069);
	m = sm_offset(src, -490);
	sm_free(src);
	m = sm_set_data_size(m, NULL, sm_get_size(m));
	take(&s, m);
	errno = 0;
	rc = sm_add(m, 960);
	err = errno;
	expect_unchanged("sm_add(960) into an exact-fit sm_offset result", &s,
	    m, rc, err);
	sm_free(m);
}

/* sm_add that fails for room next to a stretch of full words: the
 * failed add must leave the bytes alone.  The body is a set-op result
 * the review fuzzer found, little-endian words. */
static void
add_beside_full_words(void)
{
	static const uint64_t body[] = {
		UINT64_C(0x0000000000000004), UINT64_C(0x0000000000000000), UINT64_C(0x8000000a0282a8aa),
		UINT64_C(0xff00100000000800), UINT64_C(0x0000000000000fff), UINT64_C(0x0000000000000004),
		UINT64_C(0x0000000800000004), UINT64_C(0x0000000000200000), UINT64_C(0x0000000000000002),
		UINT64_C(0x0000000000000004), UINT64_C(0x0021000000000001), UINT64_C(0x0000000000000002),
		UINT64_C(0x0000040000000000), UINT64_C(0x0000000000000100), UINT64_C(0x0000000080000000),
		UINT64_C(0xfffffffffffffffc), UINT64_C(0x0000000000000800), UINT64_C(0xffffffffffffffff),
		UINT64_C(0x0000000000001000), UINT64_C(0x0000000000000bff), UINT64_C(0x07ffffffffffffff),
		UINT64_C(0x0000000000004800), UINT64_C(0x0000200000000000), UINT64_C(0x0000004000000000),
	};
	uint8_t bytes[sizeof(body)];
	sm_t *m;
	snap_t s;
	uint64_t rc;
	int err;
	size_t i;
	for (i = 0; i < sizeof(body) / 8; i++) {
		int b;
		for (b = 0; b < 8; b++)
			bytes[i * 8 + (size_t)b] = (uint8_t)(body[i] >> (8 * b));
	}
	m = sm_open_copy(bytes, sizeof(bytes), 0);
	if (m == NULL) {
		fprintf(stderr, "add_beside_full_words: body rejected\n");
		failures++;
		return;
	}
	take(&s, m);
	errno = 0;
	rc = sm_add(m, 4480);
	err = errno;
	expect_unchanged("sm_add(4480) beside full words at exact fit", &s, m, rc,
	    err);
	sm_free(m);
}

/* The first add into an empty chunk-mode map needs only the 24 bytes of
 * its chunk, not the insert slack. */
static void
first_add_exact(void)
{
	uint8_t buf[32];
	sm_t m;
	sm_init(&m, buf, sizeof(buf));
	if (sm_add(&m, 1024) != 1024 || sm_get_size(&m) != 32 ||
	    !sm_validate(&m)) {
		fprintf(stderr, "sm_add(1024) into a 32-byte buffer failed\n");
		failures++;
	}
}

int
main(void)
{
	add_into_empty();
	add_reduced_capacity_full();
	add_beside_full_words();
	first_add_exact();
	add_past_small();
	add_past_small_slack();
	inplace_alloc_failure();
	split_median_single();
	add_many_full();
	remove_full();
	if (failures) {
		fprintf(stderr, "test_enospc_unchanged: %d failures\n",
		    failures);
		return (1);
	}
	printf("test_enospc_unchanged: ok\n");
	return (0);
}
