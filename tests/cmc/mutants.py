#!/usr/bin/env python3
"""mutants.py: plant one-line bugs in a copy of sm.c and show the
chunk_core models catch each one.

    python3 mutants.py SM_DIR LIBCMC_DIR LIBCMC_A OUT_DIR

For every mutant: copy SM_DIR/sm.c and sm.h to OUT_DIR/<name>/, apply
the replacement (it must match exactly once), build chunk_core against
the copy, and run the quick bounds of check.sh.  A mutant is caught when
some run is not a pass.  Prints one line per mutant and exits 1 if any
mutant survives.
"""
import os
import shutil
import subprocess
import sys

# (name, function it lives in, text in sm.c, replacement)
MUTANTS = [
    ("rank-none-continue", "__sm_chunk_rank",
     """				case SM_PAYLOAD_NONE:
				default:
					/* A NONE slot holds no bits but keeps its
					 * position, as in sm_contains, sm_select and
					 * the encoder: skip its 64 positions. */
					rank->rem = 0;""",
     """				case SM_PAYLOAD_NONE:
				default:
					continue;
					rank->rem = 0;"""),
    ("rank-rle-unset", "__sm_chunk_rank",
     "amt = to - end;", "amt = to - end - 1;"),
    ("position-off-by-one", "__sm_chunk_get_position",
     "if (!__sm_chunk_is_rle(chunk) && bv > 0) {",
     "if (!__sm_chunk_is_rle(chunk) && bv > 1) {"),
    ("capacity-mixed-mask", "__sm_chunk_get_capacity",
     "(size_t)SM_POPCOUNT64(__sm_desc_none_mask(*chunk->m_data)));",
     "(size_t)SM_POPCOUNT64(__sm_desc_mixed_mask(*chunk->m_data)));"),
    ("word-select-portable", "__sm_word_select",
     "\twhile (n > 0) {\n\t\tw &= w - 1;",
     "\twhile (n > 1) {\n\t\tw &= w - 1;"),
    ("word-select-pdep", "__sm_word_select",
     "return ((size_t)SM_CTZ64(_pdep_u64(UINT64_C(1) << n, w)));",
     "return ((size_t)SM_CTZ64(_pdep_u64(UINT64_C(1) << n, w | 1)));"),
    ("select-mixed-guard", "__sm_chunk_select",
     "if (n >= pc) {", "if (n > pc) {"),
    ("encode-ones", "__sm_encode_sparse_chunk",
     "} else if (words[i] == ~(__sm_bitvec_t)0) {",
     "} else if (words[i] == ~(__sm_bitvec_t)1) {"),
    ("expand-none-cap", "__sm_expand_sparse_chunk",
     "cap_flags[i] = (f != SM_PAYLOAD_NONE);",
     "cap_flags[i] = (f != SM_PAYLOAD_ZEROS);"),
    ("validate-shape", "sm_validate",
     "(size_t)SM_BITS_PER_VECTOR > capacity)",
     "(size_t)SM_BITS_PER_VECTOR > capacity + 64)"),
    ("set-bit-to-ones", "__sm_chunk_set_bit",
     "if (w == ~(__sm_bitvec_t)0) {",
     "if (w == ~(__sm_bitvec_t)0 >> 1) {"),
    ("clr-bit-to-zeros", "__sm_chunk_clr_bit",
     "if (w == 0) {\n\t\t\tSM_CHUNK_SET_FLAGS(*chunk->m_data, bv,",
     "if (w == 1) {\n\t\t\tSM_CHUNK_SET_FLAGS(*chunk->m_data, bv,"),
    ("rle-capacity-shift", "__sm_chunk_rle_get_capacity",
     "w >>= 31;", "w >>= 32;"),
    ("is-set-rle", "__sm_chunk_is_set",
     "if (idx < __sm_chunk_rle_get_length(chunk)) {",
     "if (idx <= __sm_chunk_rle_get_length(chunk)) {"),
    # skip >= 64 -> skip > 64 here is an equivalent mutant (skip == 64
    # then skips the slot through the next branch, with an extra
    # zero-length callback), so the planted bug drops a member instead.
    ("scan-ones-skip", "__sm_chunk_scan",
     "for (bb = skip;", "for (bb = skip + 1;"),
    ("popcount-payload", "__sm_chunk_popcount",
     "count += (size_t)SM_POPCOUNT64(chunk->m_data[1 + i]);",
     "count += (size_t)SM_POPCOUNT64(chunk->m_data[1 + i] >> 1);"),
]


def build(src_dir, libcmc, liba, harness, out, extra):
    """Compile chunk_core against the sm.c in src_dir; returns (ok, log)."""
    cmd = ["gcc", "-O2", "-std=c11", "-w", "-I" + src_dir,
           "-I" + os.path.join(libcmc, "include"), *extra, "-o", out,
           harness, liba, "-lpthread"]
    p = subprocess.run(cmd, capture_output=True, text=True, check=False)
    return p.returncode == 0, p.stderr


def main():
    """Plant every mutant, run the quick bounds, report."""
    sm_dir, libcmc, liba, out_dir = sys.argv[1:5]
    here = os.path.dirname(os.path.abspath(__file__))
    harness = os.path.join(here, "chunk_core.c")
    check = os.path.join(here, "check.sh")
    with open(os.path.join(sm_dir, "sm.c"), encoding="utf-8") as f:
        orig = f.read()
    survived = 0
    for name, func, old, new in MUTANTS:
        if orig.count(old) != 1:
            print(f"{name}: pattern matches {orig.count(old)} times")
            sys.exit(2)
        d = os.path.join(out_dir, name)
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, "sm.c"), "w", encoding="utf-8") as f:
            f.write(orig.replace(old, new))
        shutil.copy(os.path.join(sm_dir, "sm.h"), d)
        extra = ["-mbmi2"] if name == "word-select-pdep" else []
        ok, log = build(d, libcmc, liba, harness, os.path.join(d, "cc"),
                        extra)
        if not ok:
            print(f"{name}: build failed\n{log}")
            sys.exit(2)
        p = subprocess.run(["sh", check, os.path.join(d, "cc"), "16",
                            "quick"], capture_output=True, text=True,
                           check=False)
        why = [ln.strip() for ln in p.stdout.splitlines()
               if ln.startswith("  ") and "violated" not in ln]
        first = [ln for ln in p.stdout.splitlines()
                 if "VIOLATION" in ln or "ERROR" in ln or
                 "INCOMPLETE" in ln]
        if p.returncode == 0:
            survived += 1
            print(f"SURVIVED {name} ({func})")
        else:
            run = first[0].split()[1] if first else "?"
            print(f"caught   {name} ({func}): {run}: "
                  f"{why[0] if why else '?'}")
    print(f"mutants {len(MUTANTS)}, survived {survived}")
    sys.exit(1 if survived else 0)


if __name__ == "__main__":
    main()
