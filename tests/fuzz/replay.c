/* SPDX-License-Identifier: MIT
 *
 * tests/fuzz/replay.c: a main() for the libFuzzer targets, so they build
 * with any compiler and replay a corpus without libFuzzer.
 *
 *   fuzz_<target>_replay FILE|DIR...
 *
 * Every file (and every regular file directly inside a directory) is
 * passed once to LLVMFuzzerTestOneInput.  A target aborts on the first
 * violation; otherwise the program prints how many inputs it ran and
 * returns 0.  The meson suite replays the checked-in seed corpora this
 * way, and scripts/measure_coverage.sh replays a campaign corpus under
 * gcov.
 */
#include <dirent.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size);

static size_t ran;

/* Run one file through the target; skip anything that is not a file. */
static void
run_file(const char *path)
{
	struct stat st;
	FILE *f;
	uint8_t *buf;
	size_t n;

	if (stat(path, &st) != 0 || !S_ISREG(st.st_mode))
		return;
	f = fopen(path, "rb");
	if (f == NULL) {
		perror(path);
		exit(2);
	}
	buf = malloc((size_t)st.st_size + 1);
	if (buf == NULL) {
		fprintf(stderr, "%s: out of memory\n", path);
		exit(2);
	}
	n = fread(buf, 1, (size_t)st.st_size, f);
	fclose(f);
	(void)LLVMFuzzerTestOneInput(buf, n);
	free(buf);
	ran++;
}

int
main(int argc, char **argv)
{
	int i;

	for (i = 1; i < argc; i++) {
		DIR *d = opendir(argv[i]);
		struct dirent *e;

		if (d == NULL) {
			run_file(argv[i]);
			continue;
		}
		while ((e = readdir(d)) != NULL) {
			char path[4096];
			if (e->d_name[0] == '.')
				continue;
			snprintf(path, sizeof(path), "%s/%s", argv[i], e->d_name);
			run_file(path);
		}
		closedir(d);
	}
	printf("replayed %zu inputs\n", ran);
	return (ran > 0 ? 0 : 1);
}
