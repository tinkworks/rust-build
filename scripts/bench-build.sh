#!/usr/bin/env bash
# One build variant's times, the way docs/compiler-backend.md measures them: a fresh target
# directory per variant, CLEAN_RUNS clean builds, then a warm-up and a median of RUNS for a no-op, a
# one-line change in a leaf file and a one-line change in a file everything depends on. Deletes the
# target directory afterwards: a big workspace's costs gigabytes.
#
#   scripts/bench-build.sh LABEL [VAR=value ...] -- CMD [ARG ...]
#   LEAF_FILE=apps/rb/src/main.rs CORE_FILE=crates/rb-core/src/lib.rs CLEAN_RUNS=3 \
#     scripts/bench-build.sh wild 'CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER=/path/wild-cc' -- cargo t --no-run
#
# Run variants one after another, not at once (they share the CPUs and the source files), and
# repeat the first at the end: a host that drifted between them shows up as a different number.
# Results go to ${OUT:-target/bench-build}/LABEL: clean.txt, summary.txt and the host's load.
# The build goes to a new directory inside ${BENCH_TARGET_DIR:-${TMPDIR:-/tmp}}: only that one is deleted.
# The build settings come from the workspace's Cargo.toml, not the host's ~/.cargo/config.toml
# (scripts/bench-env.py); a VAR=value wins over them. host.txt lists what was set.
# Needs hyperfine (>= 1.20), Python 3.11 and git; the two files must be tracked and unmodified.
set -euo pipefail
(($# >= 3)) || { sed -n 2,17p "$0" >&2; exit 2; }
label=$1
shift
vars=()
while [[ ${1:-} != -- ]]; do
  vars+=("$1")
  shift
  (($#)) || { echo "missing -- before the command" >&2; exit 2; }
done
shift
cmd=("$@")
leaf=${LEAF_FILE:?set LEAF_FILE to a file nothing depends on}
core=${CORE_FILE:?set CORE_FILE to a file everything depends on}
clean_runs=${CLEAN_RUNS:-3} runs=${RUNS:-3}
git ls-files --error-unmatch -- "$leaf" "$core" >/dev/null || { echo "$leaf and $core must be tracked" >&2; exit 2; }
git diff --quiet -- "$leaf" "$core" || { echo "$leaf or $core has changes; commit or restore them first" >&2; exit 2; }
# macOS's bash 3.2 has no mapfile, and under `set -u` an empty array is unbound there.
pinned=$("$(dirname "$0")/bench-env.py" ${vars[@]+"${vars[@]}"} -- "${cmd[@]}")
pins=()
while IFS= read -r line; do [[ -z $line ]] || pins+=("$line"); done <<<"$pinned"
vars=(${pins[@]+"${pins[@]}"} ${vars[@]+"${vars[@]}"})
out=${OUT:-target/bench-build}/$label
mkdir -p "$out"
dir=$(mktemp -d "${BENCH_TARGET_DIR:-${TMPDIR:-/tmp}}/bench-build.XXXXXX")
: >"$out/clean.txt"
: >"$out/summary.txt"
trap 'git checkout -q -- "$leaf" "$core"; rm -rf "$dir"' EXIT
build() { env ${vars[@]+"${vars[@]}"} CARGO_TARGET_DIR="$dir" "${cmd[@]}" >"$out/last.log" 2>&1; }
echo "load before: $(cut -d' ' -f1-3 /proc/loadavg)" >"$out/host.txt"
echo "settings: ${vars[*]-}" >>"$out/host.txt"
for i in $(seq "$clean_runs"); do
  rm -rf "$dir"
  start=$(date +%s.%N)
  build || { echo "the build failed; see $out/last.log" >&2; exit 1; }
  end=$(date +%s.%N)
  echo "clean $i: $(python3 -I -c "print(round($end - $start, 1))") s" | tee -a "$out/clean.txt"
done
for scenario in noop leaf core; do
  case $scenario in
    noop) prepare=true ;;
    leaf) prepare="echo '// b '\$RANDOM >> $leaf" ;;
    core) prepare="echo '// b '\$RANDOM >> $core" ;;
  esac
  env ${vars[@]+"${vars[@]}"} CARGO_TARGET_DIR="$dir" hyperfine --runs "$runs" --warmup 1 --style none \
    --prepare "$prepare" --conclude "git checkout -q -- $leaf $core" \
    --export-json "$out/$scenario.json" "$(printf '%q ' "${cmd[@]}")" >/dev/null
  python3 -I - "$out/$scenario.json" "$scenario" <<'PY' | tee -a "$out/summary.txt"
import json, statistics, sys
t = [m["time_wall_clock"]["value"] for m in json.load(open(sys.argv[1]))["results"][0]["measurements"]]
print(f"{sys.argv[2]}: median {statistics.median(t):.2f} s, range {min(t):.2f}-{max(t):.2f} s, {len(t)} runs")
PY
done
echo "load after: $(cut -d' ' -f1-3 /proc/loadavg)" >>"$out/host.txt"
