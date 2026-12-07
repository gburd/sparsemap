/* SPDX-License-Identifier: MIT
 *
 * tests/wire/wire_corpus.c: the C side of the cross-language wire
 * corpus check (scripts/wire_corpus.sh).
 *
 *   wire_corpus spec SHAPES             print every shape's description
 *   wire_corpus write SHAPES DIR [--no-huge]
 *                                       build each shape, write DIR/<name>.bin
 *   wire_corpus read FILE...            decode each file, print its description
 *   wire_corpus swap IN OUT             write IN in the other byte order
 *
 * A description is one line: the shape name, the cardinality, then the
 * member runs as lo:hi (half open).  The reader finds runs with rank and
 * select only, so a 2^43-bit run costs O(log) queries, and every port
 * computes its description the same way.  A stream the reader rejects
 * prints REJECT.  The Zig (zig/interop/src/wire_corpus.zig) and Rust
 * (tests/wire/wire_corpus.rs) tools print the same lines.
 *
 * Linked against sm.c from the main branch, or from the no-rle branch
 * (whose writer emits no RLE chunks; pass --no-huge, since a 2^43-bit
 * range costs it 2^32 chunks).
 */
#include <errno.h>
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "sm.h"

#define MAX_RANGES 512
#define MAX_LINE 4096

typedef struct {
	char name[64];
	bool huge;
	size_t n;
	uint64_t lo[MAX_RANGES];
	uint64_t hi[MAX_RANGES];
} shape_t;

static void
die(const char *what, const char *arg)
{
	fprintf(stderr, "wire_corpus: %s: %s\n", what, arg);
	exit(2);
}

static uint64_t
parse_u64(const char *s, char **end)
{
	errno = 0;
	return (strtoull(s, end, 10));
}

/* Parse one shapes-file line; false for a blank or comment line. */
static bool
parse_shape(char *line, shape_t *sh)
{
	char *tok;
	char *save = NULL;

	line[strcspn(line, "\r\n")] = '\0';
	tok = strtok_r(line, " \t", &save);
	if (tok == NULL || tok[0] == '#')
		return (false);
	memset(sh, 0, sizeof(*sh));
	sh->huge = tok[0] == '!';
	snprintf(sh->name, sizeof(sh->name), "%s", tok + (sh->huge ? 1 : 0));
	while ((tok = strtok_r(NULL, " \t", &save)) != NULL) {
		char *p;
		uint64_t lo = parse_u64(tok, &p), hi, count = 1, stride = 0;
		uint64_t k;

		if (*p != ':')
			die("bad range", tok);
		hi = parse_u64(p + 1, &p);
		if (*p == '*') {
			count = parse_u64(p + 1, &p);
			if (*p != '+')
				die("bad repeat", tok);
			stride = parse_u64(p + 1, &p);
		}
		if (*p != '\0' || errno != 0 || lo >= hi)
			die("bad range", tok);
		for (k = 0; k < count; k++) {
			if (sh->n == MAX_RANGES)
				die("too many ranges", sh->name);
			sh->lo[sh->n] = lo + k * stride;
			sh->hi[sh->n] = hi + k * stride;
			sh->n++;
		}
	}
	return (true);
}

/* Read every shape of the file into a heap array. */
static shape_t *
load_shapes(const char *path, size_t *n_out)
{
	FILE *f = fopen(path, "r");
	char line[MAX_LINE];
	shape_t *v = NULL;
	size_t n = 0;

	if (f == NULL)
		die("cannot open", path);
	while (fgets(line, sizeof(line), f) != NULL) {
		v = realloc(v, (n + 1) * sizeof(shape_t));
		if (v == NULL)
			die("out of memory", path);
		if (parse_shape(line, &v[n]))
			n++;
	}
	fclose(f);
	*n_out = n;
	return (v);
}

static void
print_spec(const shape_t *sh)
{
	uint64_t card = 0;
	size_t i;

	for (i = 0; i < sh->n; i++)
		card += sh->hi[i] - sh->lo[i];
	printf("%s card=%" PRIu64, sh->name, card);
	for (i = 0; i < sh->n; i++)
		printf(" %" PRIu64 ":%" PRIu64, sh->lo[i], sh->hi[i]);
	printf("\n");
}

/* Members of m below x (exclusive rank). */
static uint64_t
rank_below(sm_t *m, uint64_t x)
{
	return (x == 0 ? 0 : sm_rank(m, 0, x - 1, true));
}

/* Print m's description, finding each run by binary search on rank. */
static void
describe(const char *name, sm_t *m)
{
	const uint64_t card = sm_cardinality(m);
	uint64_t k = 0;

	printf("%s card=%" PRIu64, name, card);
	while (k < card) {
		const uint64_t lo = sm_select(m, k, true);
		uint64_t good = lo + 1; /* [lo, good) is all members */
		uint64_t bad = UINT64_MAX; /* [lo, bad) is not, or bad is 2^64 - 1 */

		while (bad - good > 1) {
			const uint64_t mid = good + (bad - good) / 2;
			if (rank_below(m, mid) - k == mid - lo)
				good = mid;
			else
				bad = mid;
		}
		if (bad == UINT64_MAX && rank_below(m, bad) - k == bad - lo)
			good = bad;
		printf(" %" PRIu64 ":%" PRIu64, lo, good);
		k += good - lo;
	}
	printf("\n");
}

/* Build a shape, growing the buffer on ENOSPC. */
static sm_t *
build(const shape_t *sh)
{
	sm_t *m = sm_create(1024);
	size_t i;

	for (i = 0; m != NULL && i < sh->n; i++) {
		while (!sm_add_range(m, sh->lo[i], sh->hi[i])) {
			if (errno != ENOSPC)
				die("sm_add_range failed", sh->name);
			m = sm_set_data_size(m, NULL, 2 * sm_get_capacity(m));
			if (m == NULL)
				die("out of memory", sh->name);
		}
	}
	return (m);
}

static int
cmd_write(const char *shapes, const char *dir, bool no_huge)
{
	size_t n, i;
	shape_t *v = load_shapes(shapes, &n);

	for (i = 0; i < n; i++) {
		char path[1024];
		sm_t *m;
		uint8_t *buf;
		size_t sz;
		FILE *f;

		if (v[i].huge && no_huge)
			continue;
		m = build(&v[i]);
		sz = sm_serialized_size(m);
		buf = malloc(sz);
		if (buf == NULL || sm_serialize(m, buf, sz) != sz)
			die("sm_serialize failed", v[i].name);
		snprintf(path, sizeof(path), "%s/%s.bin", dir, v[i].name);
		f = fopen(path, "wb");
		if (f == NULL || fwrite(buf, 1, sz, f) != sz || fclose(f) != 0)
			die("cannot write", path);
		free(buf);
		sm_free(m);
	}
	free(v);
	return (0);
}

/* The whole file as bytes. */
static uint8_t *
slurp(const char *path, size_t *n_out)
{
	FILE *f = fopen(path, "rb");
	uint8_t *buf = NULL;
	size_t n = 0, cap = 0, got;

	if (f == NULL)
		die("cannot open", path);
	do {
		if (n == cap) {
			cap = cap ? 2 * cap : 4096;
			buf = realloc(buf, cap);
			if (buf == NULL)
				die("out of memory", path);
		}
		got = fread(buf + n, 1, cap - n, f);
		n += got;
	} while (got > 0);
	fclose(f);
	*n_out = n;
	return (buf);
}

/* The file's base name without its .bin suffix. */
static void
shape_name(const char *path, char *out, size_t outsz)
{
	const char *b = strrchr(path, '/');
	size_t len;

	b = b ? b + 1 : path;
	len = strlen(b);
	if (len > 4 && strcmp(b + len - 4, ".bin") == 0)
		len -= 4;
	snprintf(out, outsz, "%.*s", (int)len, b);
}

static int
cmd_read(int argc, char **argv)
{
	int i;

	for (i = 0; i < argc; i++) {
		char name[256];
		size_t n;
		uint8_t *buf = slurp(argv[i], &n);
		sm_t *m = sm_deserialize(buf, n);

		shape_name(argv[i], name, sizeof(name));
		if (m == NULL)
			printf("%s REJECT\n", name);
		else
			describe(name, m);
		sm_free(m);
		free(buf);
	}
	return (0);
}

/* Rewrite a stream in the other byte order: magic, flag, every word. */
static int
cmd_swap(const char *in, const char *out)
{
	size_t n, i, k;
	uint8_t *b = slurp(in, &n);
	FILE *f;

	if (n < 16 || n % 8 != 0)
		die("not a wire stream", in);
	for (k = 0; k < 2; k++) {
		const uint8_t t = b[k];
		b[k] = b[3 - k];
		b[3 - k] = t;
	}
	b[5] ^= 1;
	for (i = 8; i < n; i += 8) {
		for (k = 0; k < 4; k++) {
			const uint8_t t = b[i + k];
			b[i + k] = b[i + 7 - k];
			b[i + 7 - k] = t;
		}
	}
	f = fopen(out, "wb");
	if (f == NULL || fwrite(b, 1, n, f) != n || fclose(f) != 0)
		die("cannot write", out);
	free(b);
	return (0);
}

int
main(int argc, char **argv)
{
	if (argc >= 3 && strcmp(argv[1], "spec") == 0) {
		size_t n, i;
		shape_t *v = load_shapes(argv[2], &n);
		for (i = 0; i < n; i++)
			print_spec(&v[i]);
		free(v);
		return (0);
	}
	if (argc >= 4 && strcmp(argv[1], "write") == 0)
		return (cmd_write(argv[2], argv[3],
		    argc > 4 && strcmp(argv[4], "--no-huge") == 0));
	if (argc >= 2 && strcmp(argv[1], "read") == 0)
		return (cmd_read(argc - 2, argv + 2));
	if (argc == 4 && strcmp(argv[1], "swap") == 0)
		return (cmd_swap(argv[2], argv[3]));
	fprintf(stderr, "usage: wire_corpus spec SHAPES | write SHAPES DIR "
	    "[--no-huge] | read FILE... | swap IN OUT\n");
	return (2);
}
