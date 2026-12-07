# Reference implementations used as oracles by the property tests
# (roaring) and as performance reference samplers (tdigest).
# Built once as a shared static library so both the main test binary
# and the bench/ executables can link against it.
support = static_library('sparsemap_test_support',
  'roaring.c',
  'tdigest.c',
  c_args : ['-Wno-unused-function', '-Wno-unused-parameter'],
)

# munit: the test harness used by the main test/test.c suite.
munit = static_library('sparsemap_munit',
  'munit.c',
  c_args : ['-Wno-unused-parameter'],
)

# Main munit-driven suite.  Exercises the public API exactly as a
# downstream consumer would, linking the installed library.  White-box
# chunk-codec property tests now live in test_hegel_white.c (hegel-c);
# the former QCC generators / _tst_* checks (qc.c, sm_white.c) were
# retired when the property tests moved to hegel.
test_main = executable('test_main',
  'test.c',
  'common.c',
  'midl.c',
  c_args : [
    '-DSPARSEMAP_TESTING',
    '-Wno-unused-parameter',
    '-Wno-unused-function',
  ],
  link_with : [support, munit],
  dependencies : [
    libsparsemap_dep,
    cc.find_library('m', required : false),
    dependency('threads'),
  ],
  include_directories : [inc, include_directories('.')],
)

# Standalone tests link against the library proper (not its source) so
# they exercise the public API exactly as a downstream consumer would.
#
# Under a coverage build, tell the tests so the timing-ratio scaling
# guards can skip themselves: gcov's per-arc counters distort the
# small-vs-large ratio they measure, and a spurious failure also
# truncates the coverage report (a failing test is killed before it
# flushes .gcda).
test_defines = ['-Wno-unused-parameter']
if get_option('b_coverage')
  test_defines += '-DSM_COVERAGE_BUILD=1'
endif

foreach name : ['test_rle_standalone', 'test_heisenbug', 'test_empty_map', 'test_coverage', 'test_portability', 'test_large_index', 'test_validate', 'test_validate_descriptor', 'test_amplify', 'test_split_safety', 'test_null', 'test_smallset', 'test_smallset_api', 'test_smallset_transitions', 'test_add_range', 'test_add_many', 'test_add_many_owned', 'test_cardinality_cache', 'test_difference_align', 'test_open_short', 'test_setop_rle_sparse', 'test_misaligned_buffer', 'test_cursor_gap', 'test_remove_tail', 'test_select0', 'test_smallset_query', 'test_top_universe', 'test_remove_between_runs', 'test_run_decompose', 'test_rank_none', 'test_split_enospc', 'test_reduced_capacity', 'test_empty_chunk', 'test_range_ops', 'test_offset_overflow', 'test_locator', 'test_rank_select_many', 'test_prev_cursor', 'test_op_iter', 'test_wire_endian', 'test_frozen',
  'test_enospc_unchanged', 'test_reader_agree']
  exe = executable(name,
    name + '.c',
    dependencies : libsparsemap_dep,
    c_args : test_defines,
  )
  # test_coverage is the long one; give the whole family enough headroom
  # that a gcov-instrumented run cannot be SIGTERMed mid-flight (a killed
  # test never writes its .gcda, so its coverage silently disappears from
  # the report rather than failing loudly).
  test(name, exe, timeout : 300)
endforeach

# The ENOSPC / allocation-failure fuzzer.  This build stores a long run
# as one chunk per 2048 bits, so its steps cost about ten times what
# they do in the RLE build; run fewer by default (SM_FUZZ_STEPS in the
# environment still overrides it).
test_enospc_fuzz = executable('test_enospc_fuzz',
  'test_enospc_fuzz.c',
  dependencies : libsparsemap_dep,
  c_args : test_defines,
)
test('test_enospc_fuzz', test_enospc_fuzz, env : ['SM_FUZZ_STEPS=2000'],
  timeout : 300)

# White-box check of the popcount chunk descriptor helpers against the
# v5.8.5 byte-table loops.  Compiles its own copy of ../sm.c (like
# test_hegel_white) to reach the file-static helpers.  On x86-64 a second
# copy built with -mbmi2 exercises the pdep in-word select; that binary
# skips itself (exit 77) on a cpu without BMI2.
test_desc_popcount = executable('test_desc_popcount',
  'test_desc_popcount.c',
  include_directories : inc,
  c_args : test_defines + ['-Wno-unused-function'],
)
test('test_desc_popcount', test_desc_popcount, timeout : 300)

# The batched queries in a SPARSEMAP_DIAGNOSTIC build: like
# test_desc_popcount, this compiles its own copy of ../sm.c (with the
# diagnostic checks on), so every build of the suite covers that code.
test_batch_diag = executable('test_batch_diag',
  'test_batch_diag.c',
  include_directories : inc,
  c_args : test_defines + ['-Wno-unused-function'],
)
test('test_batch_diag', test_batch_diag, timeout : 60)
if host_machine.cpu_family() == 'x86_64' and cc.has_argument('-mbmi2')
  test_desc_popcount_bmi2 = executable('test_desc_popcount_bmi2',
    'test_desc_popcount.c',
    include_directories : inc,
    c_args : test_defines + ['-Wno-unused-function', '-mbmi2',
      '-DSM_TEST_REQUIRE_BMI2=1'],
  )
  test('test_desc_popcount_bmi2', test_desc_popcount_bmi2, timeout : 300)
endif

# The big munit-driven suite.  Long-running scale/perf cases live here.
test('main', test_main, timeout : 600)

# Symbol-prefix regression: compile a private copy of the library with
# -DSPARSEMAP_PREFIX and link a consumer that uses the renamed API.  Guards
# against the SPARSEMAP_PREFIX list in sm.h drifting out of sync with the
# exported symbol set.
test_prefix = executable('test_prefix',
  'test_prefix.c',
  '../sm.c',
  c_args : ['-DSPARSEMAP_PREFIX=smtest_'],
  include_directories : inc,
)
test('prefix', test_prefix, timeout : 60)

# Chunk-transition corners + the RLE-free contract.  Unlike the API-only
# suites above, this file #includes ../sm.c (like test_prefix /
# test_hegel_white) so it can walk the real chunk stream with the
# library's own codec and prove the encoder never emits an RLE
# descriptor; it therefore compiles its own copy of the source and does
# NOT link libsparsemap_dep (that would duplicate every symbol).
test_chunk_transitions = executable('test_chunk_transitions',
  'test_chunk_transitions.c',
  include_directories : inc,
  c_args : test_defines + ['-Wno-unused-function'],
)
test('chunk_transitions', test_chunk_transitions, timeout : 120)

# Property tests using hegel-c (optional).  hegel-c has no pkg-config
# file and is usually vendored or installed by hand, so we probe for
# the header and the libraries it links against (-lhegel -lcbor -lz).
# With -Dhegel=auto the target is built only when all are present;
# -Dhegel=enabled turns a missing dependency into a hard error;
# -Dhegel=disabled skips it entirely.
hegel_opt = get_option('hegel')
# hegel-c spawns the server subprocess and links libcbor/zlib that the
# sanitizers don't instrument, which makes ASan/UBSan abort spuriously.
# Skip the hegel targets whenever a sanitizer is active; they still run
# in the plain and coverage builds.
sanitize = get_option('b_sanitize')
if not hegel_opt.disabled() and sanitize == 'none'
  # Official hegeldev/hegel-rust hegel-c: an in-process FFI (libhegel,
  # header <hegel.h>).  No server, no libcbor/zlib.  The dev shell
  # (flake.nix) exposes the header dir and libhegel via CFLAGS/LDFLAGS
  # env; cc.find_library picks it up.
  hegel_lib = cc.find_library('hegel', required : false)
  have_hegel = hegel_lib.found() and cc.has_header('hegel.h')
  if have_hegel
    test_hegel = executable('test_hegel',
      'test_hegel.c',
      dependencies : [libsparsemap_dep, hegel_lib],
    )
    test('hegel', test_hegel, timeout : 300)

    # White-box chunk-codec properties.  Compiles its own copy of
    # ../sm.c (like sm_white.c) so it can reach the file-static chunk
    # primitives; this is the hegel replacement for the old QCC
    # _tst_chunk_* properties.
    test_hegel_white = executable('test_hegel_white',
      'test_hegel_white.c',
      dependencies : [hegel_lib],
      include_directories : inc,
      c_args : ['-Wno-unused-function', '-Wno-unused-parameter'],
    )
    test('hegel_white', test_hegel_white, timeout : 300)
  elif hegel_opt.enabled()
    error('hegel=enabled but the official hegel-c (hegel.h + libhegel) was not found')
  endif
endif

# Soak is a stochastic stress harness, not a pass/fail gate.  Build it
# (so it stays compiling) but don't add it to `meson test`; run on
# demand with `ninja -C build sparsemap_soak && ./build/tests/soak`.
executable('sparsemap_soak',
  'soak.c',
  'common.c',
  link_with : [support],
  dependencies : [
    libsparsemap_dep,
    cc.find_library('m', required : false),
    dependency('threads'),
  ],
  c_args : ['-Wno-unused-parameter', '-Wno-unused-function'],
  build_by_default : false,
)

# libFuzzer harness for the deserialization path.  Requires clang
# with -fsanitize=fuzzer support.  Disabled by default; enable with
#   meson setup builddir-fuzz -Dfuzz=enabled
fuzz_opt = get_option('fuzz')
if fuzz_opt.allowed()
  if cc.get_id() != 'clang'
    if fuzz_opt.enabled()
      error('fuzz requires clang (-fsanitize=fuzzer is clang-only)')
    endif
  else
    fuzz_args = ['-fsanitize=fuzzer,address,undefined', '-g', '-O1']
    executable('fuzz_deserialize',
      'fuzz_deserialize.c',
      dependencies : libsparsemap_dep,
      c_args : fuzz_args,
      link_args : fuzz_args,
      build_by_default : true,
    )
    # Mutating harness: reaches the write paths fuzz_deserialize cannot.
    executable('fuzz_mutate',
      'fuzz_mutate.c',
      dependencies : libsparsemap_dep,
      c_args : fuzz_args,
      link_args : fuzz_args,
      build_by_default : true,
    )
  endif
endif
