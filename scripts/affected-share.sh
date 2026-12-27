#!/usr/bin/env bash
# How often `one-unit affected` can't tell (125) for a repository's last merges, without and with this
# checkout's ignore list (`[workspace.metadata.one-unit]` in Cargo.toml). Row A1 of docs/benchmarks.md.
#
#   ONE_UNIT=<binary> scripts/affected-share.sh [-n MERGES] [-v] [REPO [REF]]
#
# Plans each first-parent commit of REF (default origin/main) in REPO (default: here) against its
# parent, in throwaway worktrees, one for each CPU; builds nothing. Needs a one-unit that has
# `affected --plan`, and MERGES + 1 commits of history. The list goes in as `--ignore`, only the
# entries a commit has; the crates' `reads` are the ones the commit had. -v also prints each merge
# that is still 125, with one-unit's reason.
set -euo pipefail

merges=50 verbose=0
while getopts n:v o; do
  case $o in n) merges=$OPTARG ;; v) verbose=1 ;; *) exit 2 ;; esac
done
shift $((OPTIND - 1))
here=$(cd "$(dirname "$0")/.." && pwd)
repo=$(cd "${1:-$here}" && pwd) ref=${2:-origin/main}
tool=$(command -v "${ONE_UNIT:-one-unit}") || { echo "affected-share: no one-unit; set ONE_UNIT" >&2; exit 2; }
grep -q -- --plan <<<"$("$tool" affected --help)" || { echo "affected-share: $tool has no \`affected --plan\`" >&2; exit 2; }

work=$(mktemp -d "${TMPDIR:-/tmp}/affected-share.XXXXXX")
jobs=$(getconf _NPROCESSORS_ONLN)
cleanup() {
  for ((j = 0; j < jobs; j++)); do git -C "$repo" worktree remove --force "$work/$j" 2>/dev/null || true; done
  rm -rf "$work"
}
trap cleanup EXIT
python3 - "$here/Cargo.toml" >"$work/list" <<'PY'
import sys, tomllib
with open(sys.argv[1], "rb") as f:
    print(*tomllib.load(f)["workspace"]["metadata"]["one-unit"]["ignore"], sep="\n")
PY
git -C "$repo" rev-list --first-parent -n "$merges" "$ref" >"$work/commits"
last=$(tail -n 1 "$work/commits")
if [[ $(wc -l <"$work/commits") -ne $merges ]] || ! git -C "$repo" rev-parse -q --verify "$last^" >/dev/null; then
  echo "affected-share: $repo has no $merges merges and a parent; fetch more" >&2
  exit 2
fi

plan() { # plan LOG BASE [--ignore PATH]...: exit code 0 or 125, anything else stops the shard
  local log=$1 code=0
  "$tool" affected "$2" --plan "${@:3}" >"$log" 2>&1 || code=$?
  [[ $code == 0 || $code == 125 ]] || { cat "$log" >&2; return 1; }
  echo "$code"
}
shard() { # every jobs-th commit, starting at $1
  local dir=$work/$1 c path before after why flags
  git -C "$repo" worktree add -q --detach "$dir" "$ref"
  cd "$dir"
  while read -r c; do
    git checkout -q --detach "$c"
    flags=()
    while read -r path; do
      if git cat-file -e "$c:$path" 2>/dev/null; then flags+=(--ignore "$path"); fi
    done <"$work/list"
    before=$(plan "$dir.log" "$c^")
    after=$(plan "$dir.log" "$c^" ${flags[@]+"${flags[@]}"})
    why=$(grep '^one-unit: ' "$dir.log" | tail -n 1 || true)
    printf '%s\t%s\t%s\t%s\n' "${c:0:12}" "$before" "$after" "$why"
  done < <(awk -v n="$jobs" -v i="$1" 'NR % n == i' "$work/commits") >"$dir.tsv"
}
pids=()
for ((j = 0; j < jobs; j++)); do (shard "$j") & pids+=($!); done
for p in "${pids[@]}"; do wait "$p" || { echo "affected-share: a shard failed" >&2; exit 1; }; done
awk -F'\t' -v v="$verbose" '
  $2 == 125 { before++ }
  $3 == 125 { after++; if ($4 ~ /no changed file belongs to a crate/) none++; if (v) print $1 "  " substr($4, 1, 300) }
  END { printf "%d merges: 125 for %d without the list, %d with it (%d of those change no crate)\n", NR, before, after, none }
' "$work"/*.tsv
