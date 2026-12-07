#!/usr/bin/env python3
"""List the error and ENOSPC branches of sm.c that a coverage run never reached.

Reads an lcov tracefile (scripts/measure_coverage.sh output) and sm.c.
An "error site" is a source line that is part of a failure path: it sets
errno (ENOSPC, ENOMEM, EINVAL, ERANGE), or returns a failure value
(SM_IDX_MAX, NULL or false) directly under a
condition, or calls SM_ENOUGH_SPACE (its ENOSPC return is inside the
macro, so the branch is on the calling line).  For each site the report
gives the enclosing function, the line, the code, and whether the line
ran (and, for SM_ENOUGH_SPACE lines, whether the failing side of the
branch was taken).

Usage: scripts/unreached_errors.py COVERAGE.INFO SM.C > UNREACHED.md

COVERAGE.INFO is OUTDIR/coverage.info from scripts/measure_coverage.sh;
SM.C must be the source that build compiled (line numbers must match).
"""

import re
import sys

FAIL_RET = re.compile(r"return \((SM_IDX_MAX|NULL|false)\);")
ERRNO = re.compile(r"errno = (ENOSPC|ENOMEM|EINVAL|ERANGE)")
FUNC = re.compile(r"^([A-Za-z_][A-Za-z_0-9]*)\(")


def load(info):
    lines, branches = {}, {}
    cur = None
    for raw in open(info):
        raw = raw.strip()
        if raw.startswith("SF:"):
            cur = raw[3:]
        elif cur is not None and cur.endswith("sm.c"):
            if raw.startswith("DA:"):
                n, hits = raw[3:].split(",")[:2]
                lines[int(n)] = int(hits)
            elif raw.startswith("BRDA:"):
                n, _blk, _br, taken = raw[5:].split(",")
                branches.setdefault(int(n), []).append(
                    0 if taken == "-" else int(taken)
                )
    return lines, branches


def functions(src):
    """Map each line to the function whose body contains it."""
    owner, name = {}, "(file scope)"
    for i, text in enumerate(src, 1):
        m = FUNC.match(text)
        if m and not text.rstrip().endswith(";"):
            name = m.group(1)
        owner[i] = name
    return owner


def sites(src):
    """Yield (line, kind) for every failure-path line of sm.c."""
    in_macro = False
    for i, text in enumerate(src, 1):
        stripped = text.strip()
        if stripped.startswith("#define"):
            in_macro = stripped.endswith("\\")
            continue
        if in_macro:
            in_macro = stripped.endswith("\\")
            continue
        if stripped.startswith(("*", "/*", "//")):
            continue
        m = ERRNO.search(text)
        if m:
            yield i, m.group(1)
        elif "SM_ENOUGH_SPACE(" in text:
            yield i, "ENOSPC (SM_ENOUGH_SPACE)"
        elif FAIL_RET.search(text):
            yield i, "return " + FAIL_RET.search(text).group(1)


def main():
    info, smc = sys.argv[1], sys.argv[2]
    lines, branches = load(info)
    src = open(smc).read().split("\n")
    owner = functions(src)
    unreached = []
    total = 0
    for n, kind in sites(src):
        if n not in lines:
            continue  # not an executable line (e.g. a continuation)
        total += 1
        if kind.startswith("ENOSPC (SM_"):
            # The line runs on every insert; the question is whether
            # the macro's failing side was ever taken.  gcov numbers
            # the branches of the line in source order; the macro's
            # comparison is the first pair.
            b = branches.get(n, [])
            if len(b) >= 2 and min(b[0], b[1]) == 0:
                unreached.append((n, kind, "failing side never taken"))
            continue
        if lines[n] == 0:
            unreached.append((n, kind, "never executed"))
    print("# Error and ENOSPC branches of sm.c that nothing reaches\n")
    print(
        "Source: %s, against %s.  %d failure-path sites, %d never "
        "reached.\n" % (info, smc, total, len(unreached))
    )
    print("| function | line | kind | code |")
    print("|---|---|---|---|")
    for n, kind, why in unreached:
        code = src[n - 1].strip().replace("|", "\\|")
        print("| %s | %d | %s (%s) | `%s` |" % (owner[n], n, kind, why, code[:70]))


if __name__ == "__main__":
    main()
