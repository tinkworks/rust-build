#!/usr/bin/env bash
# scope.sh BASE HEAD: whether HEAD only does what green.sh's bump pull request does to BASE. CI then skips its
# jobs, so a red main can't hold the release lock. Prints only=true|false and why=.
#
# release-plan scope judges the versions and the changelog.
# It doesn't know desktop/, a workspace of its own: those two files must be what set-version.sh makes of BASE's. # strip:desktop
# CI runs BASE's copy of this script and of what it calls: the diff can't change its judge.
# Env: RELEASE_PLAN (required), the release-plan binary.
set -euo pipefail
base=$(git rev-parse "$1^{commit}")
head=$(git rev-parse "$2^{commit}")
# strip:desktop begin
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/rb-scope.XXXXXX")
trap 'rm -rf "${tmp:?}"' EXIT
if ! git diff --quiet "$base" "$head" -- desktop; then
  files=(desktop/Cargo.toml desktop/Cargo.lock)
  mkdir "$tmp/desktop"
  git show "$base:Cargo.toml" >"$tmp/Cargo.toml"
  for f in "${files[@]}"; do git show "$base:$f" >"$tmp/$f"; done
  version=$(git show "$head:Cargo.toml" | python3 -I -c 'import sys, tomllib; print(tomllib.load(sys.stdin.buffer)["workspace"]["package"]["version"])')
  (cd "$tmp" && bash "$here/set-version.sh" "$version" >&2) || { printf 'only=false\nwhy=main has no version %s\n' "$version"; exit 0; }
  for f in "${files[@]}"; do
    git show "$head:$f" 2>/dev/null | cmp -s - "$tmp/$f" || { printf 'only=false\nwhy=%s: a change that is not a version\n' "$f"; exit 0; }
  done
  # HEAD with BASE's two files, for release-plan. Anything else in desktop/ is still in it.
  export GIT_INDEX_FILE="$tmp/index"
  git read-tree "$head"
  for f in "${files[@]}"; do git update-index --cacheinfo "$(git ls-tree --format='%(objectmode),%(objectname),%(path)' "$base" -- "$f")"; done
  tree=$(git write-tree)
  unset GIT_INDEX_FILE
  head=$(git -c user.name=scope -c user.email=scope@example.invalid -c commit.gpgsign=false commit-tree -p "$base" -m scope "$tree")
fi
# strip:desktop end
"$RELEASE_PLAN" scope --base "$base" --head "$head"
