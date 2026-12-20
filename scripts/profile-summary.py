#!/usr/bin/env python3
"""Where a build's time went, from rustc's `-Zself-profile` output (docs/compiler-backend.md).

    RUSTFLAGS='-Zthreads=1 -Zself-profile=DIR -Zself-profile-events=default' cargo +nightly build
    scripts/profile-summary.py DIR

Needs `summarize` from measureme (`cargo install --locked --git https://github.com/rust-lang/measureme
--branch stable summarize`). Prints the shares of frontend, LLVM and linking, the longest queries and
passes, and the crates that took the most. The times are the self times of events summed over every
thread, so they exceed the wall time on a parallel build: read them as shares.
"""
import collections
import glob
import json
import os
import subprocess
import sys


def kind(label):
    if label.startswith("link") or label == "run_linker":
        return "link"
    if label.startswith("LLVM") or label.startswith("codegen_module") or label == "codegen_crate":
        return "llvm"
    return "frontend"


def main(directory):
    per_label = collections.Counter()
    per_crate = collections.defaultdict(collections.Counter)
    for profile in glob.glob(os.path.join(directory, "*.mm_profdata")):
        prefix = profile[: -len(".mm_profdata")]
        subprocess.run(["summarize", "summarize", "--json", prefix], check=True, capture_output=True)
        with open(prefix + ".json") as f:
            data = json.load(f)
        crate = os.path.basename(prefix).rsplit("-", 1)[0]
        for query in data["query_data"]:
            t = query["self_time"]
            seconds = t["secs"] + t["nanos"] / 1e9
            per_label[query["label"]] += seconds
            per_crate[crate][kind(query["label"])] += seconds
    total = collections.Counter()
    for label, seconds in per_label.items():
        total[kind(label)] += seconds
    everything = sum(total.values()) or 1.0
    print("shares:", ", ".join(f"{k} {100 * v / everything:.0f}%" for k, v in sorted(total.items())))
    print("\nlongest events (s):")
    for label, seconds in per_label.most_common(15):
        print(f"  {seconds:8.1f}  {label}")
    print("\ncrates (s): total frontend llvm link")
    ranked = sorted(per_crate.items(), key=lambda item: -sum(item[1].values()))
    for crate, kinds in ranked[:15]:
        print(f"  {sum(kinds.values()):8.1f}  {crate}  {kinds['frontend']:.1f} {kinds['llvm']:.1f} {kinds['link']:.1f}")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(sys.argv[1])
