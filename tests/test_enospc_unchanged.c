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
 */
#define SM_EXPOSE_STRUCT 1
#include <sm.h>

#include <errno.h>
#include <inttypes.h>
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

int
main(void)
{
	add_into_empty();
	add_past_small();
	add_past_small_slack();
	if (failures) {
		fprintf(stderr, "test_enospc_unchanged: %d failures\n",
		    failures);
		return (1);
	}
	printf("test_enospc_unchanged: ok\n");
	return (0);
}
