#!/usr/bin/env bash
# scope.sh BASE HEAD: whether HEAD only does what green.sh's bump pull request does to BASE. CI then skips its
# jobs, so a red main can't hold the release lock. Prints only=true|false and why=.
#
# release-plan scope judges the versions and the changelog. What it can't judge must be, byte for byte, what the
# bump makes of BASE's files:
#   - Cargo.toml and Cargo.lock when BASE is a pre-release: it knows only X.Y.Z (next-prerelease.sh)
#   - desktop/, a workspace of its own (set-version.sh) # strip:desktop
# CI runs BASE's copy of this script and of what it calls: the diff can't change its judge.
# Env: RELEASE_PLAN (required), the release-plan binary.
set -euo pipefail
base=$(git rev-parse "$1^{commit}")
head=$(git rev-parse "$2^{commit}")
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/rb-scope.XXXXXX")
trap 'rm -rf "${tmp:?}"' EXIT
no() { printf 'only=false\nwhy=%s\n' "$1"; exit 0; }
version_at() {
  git show "$1:Cargo.toml" | python3 -I -c 'import sys, tomllib; print(tomllib.load(sys.stdin.buffer)["workspace"]["package"]["version"])'
}

from=$(version_at "$base")
files=()
if [[ "$from" == *-* ]]; then files+=(Cargo.toml Cargo.lock); fi
if ! git diff --quiet "$base" "$head" -- desktop; then files+=(desktop/Cargo.toml desktop/Cargo.lock); fi # strip:desktop
if ((${#files[@]})); then
  to=$(version_at "$head") || no "Cargo.toml: no version"
  git show "$base:Cargo.toml" >"$tmp/Cargo.toml"
  for f in "${files[@]}"; do
    mkdir -p "$(dirname "$tmp/$f")"
    git show "$base:$f" >"$tmp/$f"
  done
  if [[ "$from" == *-* && "$to" != "$from" ]]; then
    next=$(cd "$tmp" && bash "$here/next-prerelease.sh")
    [[ "$to" == "$next" ]] || no "$to isn't the pre-release after $from"
  else
    (cd "$tmp" && bash "$here/set-version.sh" "$to" >&2) || no "main has no version $to"
  fi
  for f in "${files[@]}"; do
    git show "$head:$f" 2>/dev/null | cmp -s - "$tmp/$f" || no "$f: a change that is not a version"
  done
  # HEAD with BASE's copy of these files, for release-plan. Every other change is still in it.
  export GIT_INDEX_FILE="$tmp/index"
  git read-tree "$head"
  for f in "${files[@]}"; do git update-index --cacheinfo "$(git ls-tree --format='%(objectmode),%(objectname),%(path)' "$base" -- "$f")"; done
  tree=$(git write-tree)
  unset GIT_INDEX_FILE
  head=$(git -c user.name=scope -c user.email=scope@example.invalid -c commit.gpgsign=false commit-tree -p "$base" -m scope "$tree")
fi
"$RELEASE_PLAN" scope --base "$base" --head "$head"
