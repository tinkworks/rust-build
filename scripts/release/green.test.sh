#!/usr/bin/env bash
# green.sh, evidence.py and scope.sh, with the pinned release-plan and a stand-in for GitHub (fake-github.py) on
# a small repository: which commit is released, what happens to a lock another run left, that a run tags and
# unlocks only what is its own, and that each changelog fragment ships once. Only release-plan is fetched, once.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
RELEASE_PLAN=$(PINNED_DIR="${PINNED_DIR:-$root/target/tools}" "$root/scripts/ci/pinned-binary.sh" tinkworks/release-plan)
[[ "$RELEASE_PLAN" == /* ]] || RELEASE_PLAN="$root/$RELEASE_PLAN"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/rb-green.XXXXXX")
trap 'rm -rf "${tmp:?}"' EXIT
case=setup
fail() { echo "FAIL: $case: $*" >&2; [[ ! -f "$tmp/log" ]] || sed 's/^/  | /' "$tmp/log" >&2; exit 1; }

export GIT_CONFIG_GLOBAL="$tmp/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name green-test
git config --global user.email green-test@example.invalid
git config --global init.defaultBranch main
git config --global gc.auto 0
git config --global maintenance.auto false
mkdir "$tmp/bin"
printf '#!/bin/sh\nexec python3 -I "%s/fake-github.py" "$@"\n' "$here" >"$tmp/bin/gh"
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" RELEASE_PLAN HUB="$tmp/hub" GITHUB_REPOSITORY=o/r GH_TOKEN=t APP_TOKEN=app
export GITHUB_OUTPUT="$tmp/output" TMPDIR="$tmp" WAIT_MINUTES=0
unset GITHUB_STEP_SUMMARY OVERRIDE REQUIRE MAX_COMMITS MAX_HOURS RESUMED LOCK C VERSION

# Every workflow that runs on main's pushes says whether a release waits for it.
case="ci/release-evidence.txt"
for flow in "$root"/.github/workflows/*.yml; do
  name=${flow##*/}
  sed -n '/^on:/,/^[a-z].*:/p;/^on:/,/^jobs:/p' "$flow" | awk '/^  push:/{p=1; next} /^  [a-z_]+:/{p=0} p' | grep -q 'branches: \[main' || continue
  grep -q "^$name " "$root/ci/release-evidence.txt" || fail "$name runs on pushes to main and isn't in ci/release-evidence.txt"
done

# A repository on "GitHub" whose main has a green v0.1.0, as another run released it, and the bump to 0.1.1.
fresh() {
  case=$1
  cd "$tmp"
  rm -rf "$tmp/repo" "$tmp/hub"
  mkdir -p "$tmp/repo/scripts/ci" "$tmp/repo/ci" "$tmp/repo/changelog.d" "$tmp/repo/app/src" "$tmp/hub"
  cp -R "$here" "$tmp/repo/scripts/release"
  cd "$tmp/repo"
  printf 'ci.yml always\nhosts.yml always\npages.yml paths\nother.yml no\n' >ci/release-evidence.txt
  printf '[workspace]\nmembers = ["app"]\nresolver = "2"\n\n[workspace.package]\nversion = "0.1.0"\n\n[workspace.dependencies]\napp = { path = "app", version = "=0.1.0" }\n' >Cargo.toml
  printf '[package]\nname = "app"\nversion.workspace = true\nedition = "2021"\n' >app/Cargo.toml
  : >app/src/lib.rs
  printf 'version = 4\n\n[[package]]\nname = "app"\nversion = "0.1.0"\n' >Cargo.lock
  # strip:desktop begin
  mkdir desktop
  printf '[package]\nname = "desk"\nversion = "0.1.0"\n\n[dependencies]\nother = "0.1.0"\n' >desktop/Cargo.toml
  printf 'version = 4\n\n[[package]]\nname = "app"\nversion = "0.1.0"\n\n[[package]]\nname = "other"\nversion = "0.1.0"\nsource = "registry"\n\n[[package]]\nname = "desk"\nversion = "0.1.0"\ndependencies = [\n "app",\n]\n' >desktop/Cargo.lock
  # strip:desktop end
  printf '# Changelog\n\n## [Unreleased]\n\n## [0.1.0] - 2026-01-01\n\n- first\n' >CHANGELOG.md
  echo "# Fragments" >changelog.d/README.md
  git init -q
  git init -q --bare "$HUB/origin.git"
  git remote add origin "$HUB/origin.git"
  echo '{}' >"$HUB/runs.json"
  merge one
  green
  tagged 0.1.0 1
  sed -i.bak 's/0\.1\.0/0.1.1/' Cargo.toml Cargo.lock && rm ./*.bak
  bash scripts/release/set-version.sh 0.1.1
  merge bump
  export GITHUB_RUN_ID=500
}
# A merge to main, with the working tree's changes.
merge() {
  echo "$1" >"merged"
  git add -A
  git commit -qm "$1"
  git push -q origin HEAD:main
  GITHUB_SHA=$(git rev-parse HEAD)
  export GITHUB_SHA
}
# ran WORKFLOW CONCLUSION [SHA] [EVENT]: a run of a push, `running` for one that hasn't finished.
ran() {
  jq --arg w "$1" --arg c "$2" --arg s "${3:-$GITHUB_SHA}" --arg e "${4:-push}" '.[$w] = [{head_sha: $s, event: $e,
    status: (if $c == "running" then "in_progress" else "completed" end),
    conclusion: (if $c == "running" then null else $c end)}] + (.[$w] // [])' "$HUB/runs.json" >"$tmp/runs"
  mv "$tmp/runs" "$HUB/runs.json"
}
# A scheduled run at main's tip.
sampled() { ran "$1" "$2" "$GITHUB_SHA" schedule; }
green() { ran ci.yml success; ran hosts.yml success; if [[ "$(git log -1 --format=%s)" == one ]]; then ran pages.yml success; fi; }
tagged() { git tag -a "v$1" -m "release: run $2" && git push -q origin "v$1"; }
fragment() { echo "- $1" >"changelog.d/$1.added.md"; }
# green.sh, as a step: its outputs are read with `got`.
step() { : >"$GITHUB_OUTPUT"; bash scripts/release/green.sh "$@" >"$tmp/log" 2>&1; }
must() { step "$@" || fail "$* failed"; }
refuses() { local why=$1; shift; if step "$@"; then fail "$* passed"; fi; grep -q "::error::.*$why" "$tmp/log" || fail "no error with '$why'"; }
got() { sed -n "s/^$1=//p" "$GITHUB_OUTPUT"; }
picks() { must pick; [[ "$(got c)" == "$1" ]] || fail "picked $(got c), not $1"; }
locked() { git ls-remote origin refs/heads/release-in-progress | cut -f1; }
# Picks and locks: $C, $VERSION and $LOCK are the release's.
start() {
  must pick
  C=$(got c) VERSION=$(got version)
  export C VERSION
  must lock
  LOCK=$(got lock)
  export LOCK
  must check
}
finished() { echo "{\"id\": $1, \"status\": \"completed\", \"conclusion\": \"$2\"}" >"$HUB/run-$1.json"; }
no_lock() { [[ -z "$(locked)" ]] || fail "the lock is still there"; }

fresh "the newest commit green on all of them"
green
good=$GITHUB_SHA
picks "$good"
[[ "$(got version) $(got tip)" == "0.1.1 $GITHUB_SHA" ]] || fail "$(cat "$GITHUB_OUTPUT")"
merge "red on ci"
ran ci.yml failure
ran hosts.yml success
picks "$good"
merge "red on hosts only"
ran ci.yml success
ran hosts.yml failure
picks "$good"
merge "hosts was cancelled"
ran ci.yml success
ran hosts.yml cancelled
picks "$good"
merge "hosts never ran"
ran ci.yml success
picks "$good"
merge "pages red"
green
ran pages.yml failure
picks "$good"
merge "touches nothing of pages: still red"
green
picks "$good"
case="pages green again, then a commit it does not run on"
merge "pages fixed"
green
ran pages.yml success
merge "after pages"
green
picks "$GITHUB_SHA"
case="the tip's run hasn't finished"
merge running
ran ci.yml success
ran hosts.yml running
refuses "hasn't finished" pick
case="a rerun that passed counts, a second run of the commit"
ran hosts.yml success
picks "$GITHUB_SHA"

fresh "a sample counts where the push's run was cancelled"
green
good=$GITHUB_SHA
merge "cancelled while pending"
ran ci.yml cancelled
ran hosts.yml success
picks "$good"
sampled ci.yml failure
picks "$good"
sampled ci.yml success
picks "$GITHUB_SHA"
case="the next sample of the same commit is still going"
sampled ci.yml running
picks "$GITHUB_SHA"
good=$GITHUB_SHA
case="a sample says nothing about the other workflows"
merge "hosts was cancelled too"
ran ci.yml cancelled
ran hosts.yml cancelled
sampled ci.yml success
picks "$good"
case="a green sample doesn't undo the push's red run"
merge "red, then a green sample"
ran ci.yml failure
ran hosts.yml success
sampled ci.yml success
picks "$good"
case="a red nightly run of a workflow with a path filter decides nothing"
merge "green, with a red nightly run"
green
sampled pages.yml failure
picks "$GITHUB_SHA"

fresh "limits, an override and a commit it must contain"
green
good=$GITHUB_SHA
for i in 1 2 3; do merge "red $i"; ran ci.yml failure; done
export MAX_COMMITS=2
refuses "nearest the tip has a green" pick
OVERRIDE="a reason" must pick
[[ "$(got c)" == "$good" ]] || fail "the override didn't pick $good"
unset MAX_COMMITS
REQUIRE=$GITHUB_SHA refuses "${GITHUB_SHA:0:12}" pick
REQUIRE=$good must pick

fresh "a version that is out already"
sed -i.bak 's/0\.1\.1/0.1.0/' Cargo.toml && rm Cargo.toml.bak
merge "back to the released version"
green
refuses "isn't above the highest tag" pick

fresh "a release, from the lock to the bump"
fragment shipped
merge "with a fragment"
green
good=$GITHUB_SHA
fragment later
merge "red, with a fragment"
ran ci.yml failure
start
[[ "$C" == "$good" ]] || fail "picked $C"
must held
case="a second dispatch while it runs"
echo '{"id": 500, "status": "in_progress", "conclusion": null}' >"$HUB/run-500.json"
GITHUB_RUN_ID=501 refuses "500" pick
GITHUB_RUN_ID=501 refuses "took the lock first" lock
[[ "$(locked)" == "$LOCK" ]] || fail "the lock moved"
case="the tag, and again"
must tag
[[ "$(git ls-remote origin 'refs/tags/v0.1.1^{}' | cut -f1)" == "$C" ]] || fail "the tag isn't on C"
must tag
GITHUB_RUN_ID=501 refuses "names run 500" tag
case="a failure after the tag keeps the lock, and the next dispatch finishes the release"
must unlock failure
[[ "$(locked)" == "$LOCK" ]] || fail "the lock is gone"
finished 500 failure
GITHUB_RUN_ID=501 refuses "failed jobs are running again" pick
grep -q "^run rerun 500 --failed" "$HUB/calls" || fail "nothing was rerun"
case="a rerun of the whole run keeps its C"
must pick
[[ "$(got c) $(got version) $(got lock)" == "$C 0.1.1 $LOCK" ]] || fail "$(cat "$GITHUB_OUTPUT")"
RESUMED=$LOCK must check
case="the bump, on main's tip"
git fetch -q origin --tags
must bump
bumped=$(git ls-remote origin refs/heads/release-bump | cut -f1)
git fetch -q origin release-bump
[[ "$(git rev-parse "$bumped^")" == "$GITHUB_SHA" ]] || fail "it isn't on main's tip"
git diff --name-status "$bumped^" "$bumped" >"$tmp/log"
want=$'M\tCHANGELOG.md\nM\tCargo.lock\nM\tCargo.toml\nD\tchangelog.d/shipped.added.md'
want+=$'\nM\tdesktop/Cargo.lock\nM\tdesktop/Cargo.toml' # strip:desktop
[[ "$(cat "$tmp/log")" == "$want" ]] || fail "it changes other files"
git show "$bumped:CHANGELOG.md" | grep -A4 '^## \[0\.1\.1\]' | grep -q '^- shipped$' || fail "the fragment isn't in the changelog"
git show "$bumped:Cargo.toml" | grep -q '^version = "0.1.2"$' || fail "the version isn't 0.1.2"
git show "$bumped:desktop/Cargo.lock" | grep -A2 '^name = "other"$' | grep -q '^version = "0.1.0"$' || fail "another crate's version moved" # strip:desktop
jq -e '.[0] | .labels == ["no-changelog"] and .title == "Bump to 0.1.2 after v0.1.1"' "$HUB/pulls.json" >/dev/null || fail "$(cat "$HUB/pulls.json")"
bash scripts/release/scope.sh "$bumped^" "$bumped" >"$tmp/log" 2>&1
grep -qx only=true "$tmp/log" || fail "CI doesn't take it for a bump"
case="the bump again, after main moved"
git reset -q --hard "$GITHUB_SHA"
merge "main moved"
must bump
git fetch -q origin release-bump
[[ "$(git rev-parse FETCH_HEAD^)" == "$GITHUB_SHA" && "$(jq length "$HUB/pulls.json")" == 1 ]] || fail "it isn't rewritten on the new tip"
case="the next dispatch while the bump is open, then after it merged"
git reset -q --hard "$GITHUB_SHA"
finished 500 success
GITHUB_RUN_ID=501 refuses "is being written again" pick
git fetch -q origin release-bump
git merge -q --ff-only FETCH_HEAD
merge "the bump"
green
export GITHUB_RUN_ID=501
start
[[ "$VERSION" == 0.1.2 && "$(locked)" == "$LOCK" ]] || fail "it didn't take over"

case="another run's lock is left alone"
LOCK=$good refuses "no longer holds" held
LOCK=$good must unlock failure
[[ "$(locked)" == "$LOCK" ]] || fail "the lock is gone"
case="a failure before the tag deletes the lock"
must unlock failure
no_lock
refuses "no longer holds" held

fresh "a dead run's lock, without a tag"
green
start
finished 500 cancelled
GITHUB_RUN_ID=501 must pick
no_lock

fresh "a newer release went out before the lock"
green
must pick
C=$(got c) VERSION=$(got version)
export C VERSION
tagged 0.1.1 499
refuses "under the lock" check

fresh "main got past a release before its bump merged"
fragment shipped
merge "with a fragment"
green
tagged 0.1.1 499
fragment next
bash scripts/release/set-version.sh 0.2.0
merge "raises the version, with a fragment"
must fold 0.2.0 HEAD
[[ "$("$RELEASE_PLAN" changelog section 0.2.0 | grep '^- ')" == "- next" ]] || fail "$("$RELEASE_PLAN" changelog section 0.2.0)"
[[ "$("$RELEASE_PLAN" changelog section 0.1.1 | grep '^- ')" == "- shipped" ]] || fail "the earlier release has no section"
must fold 0.2.0 HEAD
[[ "$(grep -c '^- next$' CHANGELOG.md)" == 1 ]] || fail "folded twice"

fresh "a release with no fragment has no section"
must fold 0.1.1 HEAD
git diff --quiet HEAD || fail "it wrote $(git diff --name-only HEAD)"

fresh "a pre-release"
bash scripts/release/set-version.sh 0.2.0-rc.9
sed -i.bak 's/0\.1\.1/0.2.0-rc.9/' Cargo.lock && rm Cargo.lock.bak
printf '\n[[package]]\nname = "other"\nversion = "0.2.0-rc.9"\nsource = "registry"\n' >>Cargo.lock
fragment candidate
merge "a pre-release"
green
start
must tag
git fetch -q origin --tags
must bump
git fetch -q origin release-bump
git show FETCH_HEAD:Cargo.toml | grep -q '^version = "0.2.0-rc.10"$' || fail "main didn't move to rc.10"
[[ "$(git show FETCH_HEAD:Cargo.lock | sed -n 's/^version = "\(.*\)"$/\1/p' | xargs)" == "0.2.0-rc.10 0.2.0-rc.9" ]] ||
  fail "Cargo.lock doesn't move the workspace's crates, and only them: $(git show FETCH_HEAD:Cargo.lock)"
is_bump() {
  bash scripts/release/scope.sh "$1^" "$1" >"$tmp/log" 2>&1
  grep -qx "only=$2" "$tmp/log" || fail "CI's scope isn't only=$2"
}
case="a pre-release's bump: CI takes it for one, and nothing else"
git show FETCH_HEAD:CHANGELOG.md | grep -A4 '^## \[0\.2\.0-rc\.9\]' | grep -q '^- candidate$' || fail "the fragment isn't in the changelog"
bumped=$(git rev-parse FETCH_HEAD)
is_bump "$bumped" true
git reset -q --hard
for change in "echo '// more' >>app/src/lib.rs" "sed -i.bak '/^name = \"other\"/{n;s/rc.9/rc.10/;}' Cargo.lock" \
  "sed -i.bak 's/rc\.10/rc.11/' Cargo.toml" "echo '# more' >>Cargo.toml"; do
  case="a pre-release's bump with: $change"
  git checkout -q --detach "$bumped"
  eval "$change"
  find . -name '*.bak' -delete
  ! git diff --quiet || fail "it changes nothing"
  git commit -qa --amend --no-edit
  is_bump HEAD false
done
case="a pre-release's bump when main is past it: only the changelog"
git checkout -q main
bash scripts/release/set-version.sh 0.2.0
sed -i.bak '/^name = "app"/{n;s/0\.2\.0-rc\.9/0.2.0/;}' Cargo.lock && rm Cargo.lock.bak
merge "raises the version"
must bump
git fetch -q origin release-bump
[[ "$(git diff --name-only HEAD FETCH_HEAD | xargs)" == "CHANGELOG.md changelog.d/candidate.added.md" ]] || fail "$(git diff --name-only HEAD FETCH_HEAD)"
is_bump FETCH_HEAD true
git reset -q --hard

fresh "scope: anything else gets a full run"
other() {
  git add -A
  git commit -qm other
  bash scripts/release/scope.sh HEAD^ HEAD >"$tmp/log" 2>&1
  grep -qx only=false "$tmp/log" || fail "taken for a bump"
}
bash scripts/release/set-version.sh 0.1.2
echo '// more' >>app/src/lib.rs
other
# strip:desktop begin
sed -i.bak 's/^other = .*/other = "0.2.0"/' desktop/Cargo.toml && rm desktop/Cargo.toml.bak
other
echo x >desktop/new.rs
other
# strip:desktop end

echo "green.test.sh: ok"
