# libFuzzer targets and their corpus replay.
#
# Each target is also built as fuzz_<target>_replay: the same harness
# with replay.c's main() instead of libFuzzer, linked against the
# library like any other test, with any compiler.  The suite replays the
# checked-in seed corpora with it (under the build's sanitizers, if any),
# and scripts/measure_coverage.sh uses it to replay a campaign corpus
# under gcov.
seeds = {
  'fuzz_deserialize' : [meson.project_source_root() / 'tests' / 'fuzz-corpus',
    meson.current_source_dir() / 'corpus' / 'deserialize'],
  'fuzz_ops' : [meson.current_source_dir() / 'corpus' / 'ops'],
}
foreach name, dirs : seeds
  replay = executable(name + '_replay',
    name + '.c',
    'replay.c',
    dependencies : libsparsemap_dep,
    c_args : ['-Wno-unused-parameter'],
  )
  test(name + '_replay', replay, args : dirs, timeout : 300)
endforeach

# The libFuzzer builds proper: clang only, with -Dfuzz=enabled.  Each
# compiles its own copy of ../../sm.c with the fuzzer and sanitizer
# instrumentation, so libFuzzer's coverage feedback sees the library's
# branches, not only the harness's.  UBSan findings abort (no
# recovery), so libFuzzer saves the input that caused them.
fuzz_opt = get_option('fuzz')
if fuzz_opt.allowed() and cc.get_id() == 'clang'
  fuzz_args = ['-fsanitize=fuzzer,address,undefined',
    '-fno-sanitize-recover=all', '-g', '-O1']
  foreach name, dirs : seeds
    executable(name,
      name + '.c',
      '../../sm.c',
      include_directories : inc,
      c_args : fuzz_args,
      link_args : fuzz_args,
      build_by_default : true,
    )
  endforeach

  # Mutating harness over decoded input; links the library proper.
  executable('fuzz_mutate',
    '../fuzz_mutate.c',
    dependencies : libsparsemap_dep,
    c_args : fuzz_args,
    link_args : fuzz_args,
    build_by_default : true,
  )
elif fuzz_opt.enabled()
  error('fuzz requires clang (-fsanitize=fuzzer is clang-only)')
endif
