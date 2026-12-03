#!/usr/bin/env python3
"""report.py - render smcompare TSV results as a Markdown report.

Usage: python3 report.py RESULTS_DIR > report.md

RESULTS_DIR is what run.sh writes: round-<r>-<order>/<dataset>.tsv files
holding smcompare's output, plus machine.txt.  Rows are

    dataset  op  impl  ns_per_op  bytes  checksum

and lines starting with '#' are metadata.  For every (dataset, op, impl)
the report takes the median ns over all rounds and shows the spread
(max/min over rounds) so drift between forward and reversed rounds is
visible.  Size rows (size_memory, size_serialized) carry bytes per member
in the ns column and are reported as such.

Every ratio column is "impl's time divided by the baseline's time", so a
value above 1 means the implementation is SLOWER than the baseline and
below 1 FASTER.  The baseline is c-O3native unless --baseline says
otherwise.  The report states the direction again above every table.
"""
import argparse
import collections
import os
import statistics
import sys

SIZE_OPS = ("size_memory", "size_serialized")


def load(results):
    """{(dataset, op, impl): [ns, ...]}, {(dataset, op, impl): bytes},
    checksums per (dataset, op) -> {impl: checksum} per round."""
    times = collections.defaultdict(list)
    sizes = {}
    order = {"dataset": [], "op": [], "impl": []}
    bad = []
    for root, _dirs, files in sorted(os.walk(results)):
        for fn in sorted(files):
            if not fn.endswith(".tsv"):
                continue
            sums = collections.defaultdict(dict)
            for line in open(os.path.join(root, fn)):
                line = line.rstrip("\n")
                if not line or line.startswith("#"):
                    continue
                f = line.split("\t")
                if len(f) != 6:
                    continue
                ds, op, impl, ns, nbytes, ck = f
                for k, v in (("dataset", ds), ("op", op), ("impl", impl)):
                    if v not in order[k]:
                        order[k].append(v)
                if ns == "n/a":
                    times.setdefault((ds, op, impl), [])
                    continue
                times[(ds, op, impl)].append(float(ns))
                sizes[(ds, op, impl)] = nbytes
                if op not in SIZE_OPS and ck != "-":
                    sums[(ds, op)][impl] = ck
            for (ds, op), by_impl in sums.items():
                if len(set(by_impl.values())) > 1:
                    bad.append((root, fn, ds, op, by_impl))
    return times, sizes, order, bad


def fmt_ns(x):
    if x is None:
        return "n/a"
    if x >= 1e6:
        return "%.3g ms" % (x / 1e6)
    if x >= 1e3:
        return "%.3g us" % (x / 1e3)
    return "%.3g ns" % x


def fmt_ratio(x):
    if x is None:
        return "n/a"
    if x >= 100 or x <= 0.01:
        return "%.3gx" % x
    return "%.2fx" % x


def med(v):
    return statistics.median(v) if v else None


def spread(v):
    if len(v) < 2 or min(v) <= 0:
        return None
    return max(v) / min(v)


def render(times, sizes, order, bad, baseline, machine):
    out = []
    w = out.append
    w("# sparsemap comparison: C sparsemap, Zig sparsemap, zroar, CRoaring\n")
    if machine:
        w("## Machine\n")
        w("```text")
        w(machine.rstrip())
        w("```\n")
    if bad:
        w("## CHECKSUM DISAGREEMENTS\n")
        w("These rows produced different answers in different implementations.")
        w("Their timings are not comparable; each is a bug to chase.\n")
        for root, fn, ds, op, by_impl in bad:
            w("- %s/%s %s %s: %s" % (root, fn, ds, op, by_impl))
        w("")
    impls = order["impl"]
    w("## How to read this\n")
    w("- Times are the median over every round run.  run.sh alternates the "
      "order the implementations are timed in (ABBA), so a column that "
      "drifts with position shows up as a wide spread.")
    w("- **Every ratio is impl time / %s time. Above 1 = slower than %s, "
      "below 1 = faster.**" % (baseline, baseline))
    w("- `spread` is the largest max/min over rounds among the row's "
      "implementations: 1.10 means some implementation's round-to-round "
      "times varied by 10%.")
    w("- n/a: the implementation does not offer the operation; nothing is "
      "emulated (zroar has no rank, select or successor).")
    w("- Size rows: bytes per member, in memory (malloc_usable_size of every "
      "live block) and serialized.  The ratio there is impl bytes / %s "
      "bytes, so above 1 = larger.\n" % baseline)
    for ds in order["dataset"]:
        w("## %s\n" % ds)
        w("Ratio = impl time / %s time (above 1 = slower).\n" % baseline)
        head = ["op"] + ["%s" % i for i in impls] + ["spread"]
        w("| " + " | ".join(head) + " |")
        w("|" + "---|" * len(head))
        for op in order["op"]:
            if op in SIZE_OPS:
                continue
            if not any((ds, op, i) in times for i in impls):
                continue
            base = med(times.get((ds, op, baseline), []))
            cells = [op]
            spr = []
            for i in impls:
                v = times.get((ds, op, i))
                if v is None:
                    cells.append("")
                    continue
                m = med(v)
                if m is None:
                    cells.append("n/a")
                    continue
                s = spread(v)
                if s:
                    spr.append(s)
                if i == baseline or base is None or base == 0:
                    cells.append(fmt_ns(m))
                else:
                    cells.append("%s (%s)" % (fmt_ratio(m / base), fmt_ns(m)))
            cells.append("%.2f" % max(spr) if spr else "")
            w("| " + " | ".join(cells) + " |")
        w("")
        w("Bytes per member (ratio = impl bytes / %s bytes, above 1 = larger):\n" % baseline)
        head = ["size"] + impls
        w("| " + " | ".join(head) + " |")
        w("|" + "---|" * len(head))
        for op in SIZE_OPS:
            base = med(times.get((ds, op, baseline), []))
            cells = [op]
            for i in impls:
                v = times.get((ds, op, i))
                m = med(v) if v else None
                if m is None:
                    cells.append("n/a" if v is not None else "")
                elif i == baseline or not base:
                    cells.append("%.4g B" % m)
                else:
                    cells.append("%s (%.4g B)" % (fmt_ratio(m / base), m))
            w("| " + " | ".join(cells) + " |")
        w("")
    return "\n".join(out) + "\n"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("results")
    ap.add_argument("--baseline", default="c-O3native")
    a = ap.parse_args()
    times, sizes, order, bad = load(a.results)
    if not times:
        sys.exit("no results under %s" % a.results)
    if a.baseline not in order["impl"]:
        sys.exit("baseline %s not in results (have %s)" % (a.baseline, order["impl"]))
    mpath = os.path.join(a.results, "machine.txt")
    machine = open(mpath).read() if os.path.exists(mpath) else ""
    sys.stdout.write(render(times, sizes, order, bad, a.baseline, machine))
    if bad:
        sys.exit(1)


if __name__ == "__main__":
    main()
