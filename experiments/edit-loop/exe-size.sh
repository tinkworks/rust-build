#!/usr/bin/env bash
# Count and total size of the executables a test build produces (test binaries, examples, bins),
# read from cargo's own list, so a stale binary from an earlier layout isn't counted.
#   exe-size.sh [cargo test arguments]     (default: --workspace)
(($#)) || set -- --workspace
cargo test --no-run --message-format=json "$@" 2>/dev/null | python3 -I -c '
import json, os, sys
seen = set()
for line in sys.stdin:
    if line.startswith("{"):
        exe = json.loads(line).get("executable")
        if exe:
            seen.add(exe)
size = sum(os.path.getsize(p) for p in seen)
print(f"{len(seen)} executables, {size / 1e9:.2f} GB")
'
