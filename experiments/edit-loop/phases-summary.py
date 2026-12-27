#!/usr/bin/env python3
"""Sum the files phases-wrapper.sh wrote into phases by crate and by rustc phase.

    phases-summary.py PHASE_DIR [CARGO_TIMING_HTML]

The `time:` lines of `-Ztime-passes` nest (a pass inside a pass), so only the top-level passes below
are added up; `other` is the invocation's `total` minus them. The numbers are the self-reported wall
time of each rustc process, summed over processes: on 4 cores they add up to more than the build's
wall time. With the cargo timing report it also prints how much of the wall time rustc ran 4 jobs
wide, and what is on the critical path.
"""
import collections
import glob
import json
import os
import re
import sys

GROUPS = {
    "macro expansion": ["expand_crate"],
    "name resolution": ["resolve_crate"],
    "type checking": ["type_check_crate", "coherence_checking", "misc_checking_1", "misc_checking_3"],
    "borrow checking": ["MIR_borrow_checking"],
    "MIR and monomorphization": ["monomorphization_collector_graph_walk", "partition_and_assert_distinct_symbols"],
    "LLVM IR generation": ["codegen_to_LLVM_IR"],
    "LLVM passes and object code": ["LLVM_passes"],
    "linking executables (test, bin)": ["link_crate"],
    "linking libraries (rlib)": ["link_rlib"],
    "incremental cache writes": ["incr_comp_persist_result_cache", "serialize_dep_graph"],
    "metadata encoding": ["encode_metadata", "metadata_encode_crate", "write_crate_metadata"],
}
LINE = re.compile(r"^time:\s+([\d.]+);.*\t(\S+)$")


def read(path):
    labels = collections.Counter()
    for line in open(path):
        m = LINE.match(line.rstrip("\n"))
        if m:
            labels[m.group(2)] += float(m.group(1))
    return labels


def main(directory, timing=None):
    by_group = collections.Counter()
    by_crate = collections.defaultdict(collections.Counter)
    links = 0
    for path in glob.glob(os.path.join(directory, "*.txt")):
        crate, kind = os.path.basename(path).split(".")[:2]
        labels = read(path)
        if kind == "lib" and "link_crate" in labels:
            labels["link_rlib"] = labels.pop("link_crate")
        total = labels.get("total", 0.0)
        accounted = 0.0
        for group, names in GROUPS.items():
            t = sum(labels.get(n, 0.0) for n in names)
            accounted += t
            by_group[group] += t
            by_crate[crate][group] += t
        by_group["other (parsing, lints, setup)"] += max(total - accounted, 0.0)
        by_crate[crate]["other (parsing, lints, setup)"] += max(total - accounted, 0.0)
        by_crate[crate]["total"] += total
        if kind != "lib" and labels.get("link_binary"):
            links += 1
    grand = sum(by_group.values())
    print(f"{len(glob.glob(os.path.join(directory, '*.txt')))} rustc runs, {links} links, {grand:.0f} s of rustc time\n")
    for group, t in by_group.most_common():
        print(f"{t:8.1f} s {100 * t / grand:5.1f}%  {group}")
    print("\nby crate (s): total | " + " | ".join(GROUPS))
    for crate, c in sorted(by_crate.items(), key=lambda kv: -kv[1]["total"])[:15]:
        print(f"{c['total']:7.1f} {crate:22} " + " ".join(f"{c[g]:6.1f}" for g in GROUPS))
    if timing:
        html = open(timing).read()
        units = json.loads(re.search(r"const UNIT_DATA = (\[.*?\]);\n", html, re.S).group(1))
        end = max(u["start"] + u["duration"] for u in units)
        events = sorted([(u["start"], 1) for u in units] + [(u["start"] + u["duration"], -1) for u in units])
        busy = collections.Counter()
        running, last = 0, 0.0
        for t, d in events:
            busy[min(running, 4)] += t - last
            running += d
            last = t
        print(f"\ncargo wall time {end:.0f} s; seconds with n rustc running: " + ", ".join(f"{n}: {busy[n]:.0f}" for n in range(5)))


if __name__ == "__main__":
    main(*sys.argv[1:3])
