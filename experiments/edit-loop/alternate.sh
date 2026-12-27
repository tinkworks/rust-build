#!/usr/bin/env bash
# Time the same edit in several variants, alternated in one sitting: every round edits and rebuilds
# each variant once, starting one variant later than the round before, so the host's drift falls on
# all of them alike.
#
#   alternate.sh ROUNDS EDIT VARIANT...
#
# VARIANT: NAME=WORKSPACE=TARGET_DIR[=VAR:VALUE,...]   the variables beat env.sh's settings
# EDIT:    body         a string literal inside a function body of simee-core changes
#          test:FILE    a new `#[test]` in FILE, or in tests/it/ beside it where the tests are merged
# Every variant is warmed up first, with an edit of its own that isn't counted. Prints one line per
# rebuild (round, variant, seconds, rustc runs) and, last, each variant's median, range and median
# difference from the first variant within a round. CMD overrides the command.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
rounds=$1 edit=$2
shift 2
cmd=${CMD:-cargo test --workspace --no-run --locked}
log=${LOG:-$(mktemp)}
rows=$(mktemp)
files=()
cleanup() {
  for f in "${files[@]}"; do mv "$f.orig" "$f"; done
  rm -f "$rows"
}

target_file() { # WORKSPACE
  local f
  if [[ $edit == body ]]; then
    f=$1/crates/sim-core/src/already.rs
  else
    f=$1/${edit#test:}
    [[ -f $f ]] || f=$(dirname "$f")/it/$(basename "$f")
  fi
  [[ -f $f ]] || { echo "no file for edit $edit in $1" >&2; exit 2; }
  printf '%s' "$f"
}

one() { # N NAME=WORKSPACE=TARGET[=VARS]
  local name ws target vars f start end
  IFS='=' read -r name ws target vars <<<"$2"
  f=$(target_file "$ws")
  cp "$f.orig" "$f"
  if [[ $edit == body ]]; then
    grep -q 'current state: shutdown' "$f"
    sed -i "s/current state: shutdown/current state: shutdown$1x$$/" "$f"
  else
    printf '\n#[test]\nfn edit_loop_probe_%s_%s() {}\n' "$1" "$$" >>"$f"
  fi
  start=$(date +%s.%N)
  (
    cd "$ws"
    export CARGO_TARGET_DIR=$target
    # shellcheck source=experiments/edit-loop/env.sh
    . "$here/env.sh"
    IFS=',' read -ra pairs <<<"${vars:-}"
    for p in "${pairs[@]}"; do export "${p%%:*}=${p#*:}"; done
    $cmd
  ) >"$log" 2>&1 || { tail -30 "$log" >&2; exit 1; }
  end=$(date +%s.%N)
  printf '%s %s %s %s\n' "$1" "$name" "$(python3 -I -c "print(round($end - $start, 2))")" \
    "$(grep -c '^ *Compiling' "$log")"
}

trap cleanup EXIT
for v in "$@"; do
  IFS='=' read -r _ ws _ <<<"$v"
  f=$(target_file "$ws")
  [[ -f $f.orig ]] || { cp "$f" "$f.orig"; files+=("$f"); }
done
for v in "$@"; do
  warm=$(one 0 "$v") # on its own line: inside echo, a failed build would not stop the script
  echo "warm-up $warm"
done
for ((r = 1; r <= rounds; r++)); do
  for ((i = 0; i < $#; i++)); do
    k=$(((i + r - 1) % $# + 1))
    one "$r" "${!k}" | tee -a "$rows"
  done
done
python3 -I - "$rows" "${1%%=*}" <<'PY'
import statistics
import sys

runs = {}
for line in open(sys.argv[1]):
    r, name, t, _ = line.split()
    runs.setdefault(name, {})[int(r)] = float(t)
base = runs[sys.argv[2]]
for name, got in runs.items():
    t = list(got.values())
    d = [100 * (got[r] / base[r] - 1) for r in got]
    print(f"{name}: median {statistics.median(t):.2f} s ({min(t):.2f}-{max(t):.2f}, n={len(t)}), "
          f"paired {statistics.median(d):+.1f}% ({min(d):+.1f} to {max(d):+.1f})")
PY
