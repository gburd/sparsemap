# libFuzzer targets.  Each compiles its own copy of ../../sm.c with the
# fuzzer and sanitizer instrumentation, so libFuzzer's coverage feedback
# sees the library's branches, not only the harness's.  UBSan findings
# abort (no recovery), so libFuzzer saves the input that caused them.
fuzz_args = ['-fsanitize=fuzzer,address,undefined',
  '-fno-sanitize-recover=all', '-g', '-O1']
foreach name : ['fuzz_deserialize', 'fuzz_ops']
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
