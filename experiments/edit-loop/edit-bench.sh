#!/usr/bin/env bash
# Time the edit loop on a built workspace: apply one kind of edit, rebuild the test binaries, repeat.
#
#   edit-bench.sh WORKSPACE SCENARIO RUNS [-- CMD...]      (default CMD: cargo nextest run --workspace --no-run)
#
# SCENARIO: noop | body | comment | iface
#   noop     nothing changed
#   body     a string literal inside a function body changes (the interface is the same)
#   comment  a line comment is appended (the code is the same; spans move only below it)
#   iface    a new `pub fn` is added (the interface changes, nothing uses it)
# EDIT_FILE (default crates/sim-core/src/already.rs) is the file edited; body needs the literal
# "current state: shutdown" in it. The file is restored when the script exits. Prints one line per
# run and the median. Run it on a workspace that is already built with the same command.
set -euo pipefail
ws=$1 scenario=$2 runs=$3
shift 3
[[ ${1:-} == -- ]] && shift
cmd=("$@")
((${#cmd[@]})) || cmd=(cargo nextest run --workspace --no-run)
file=${EDIT_FILE:-crates/sim-core/src/already.rs}
cd "$ws"
trap 'git checkout -q -- "$file"' EXIT
times=()
for i in $(seq "$runs"); do
  case $scenario in
    noop) ;;
    body) git checkout -q -- "$file"; sed -i "s/current state: shutdown/current state: shutdown$i/" "$file" ;;
    comment) echo "// edit $i $RANDOM" >>"$file" ;;
    iface) echo "pub fn edit_loop_probe_$i() -> u32 { $i }" >>"$file" ;;
    *) echo "unknown scenario $scenario" >&2; exit 2 ;;
  esac
  start=$(date +%s.%N)
  "${cmd[@]}" >"${LOG:-/tmp/edit-bench.log}" 2>&1
  end=$(date +%s.%N)
  t=$(python3 -I -c "print(round($end - $start, 2))")
  echo "$scenario run $i: $t s"
  times+=("$t")
done
python3 -I -c "import statistics,sys; t=[float(x) for x in sys.argv[1:]]; print(f'$scenario median {statistics.median(t):.2f} s, range {min(t):.2f}-{max(t):.2f}, n={len(t)}')" "${times[@]}"
