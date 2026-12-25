#!/usr/bin/env bash
# The steps of release.yml that decide and write: which commit a release tags, its lock, its tag, and the pull
# request that moves main past it. release-plan (pinned) makes the decisions; this reads the facts and acts.
#
#   green.sh pick                     the lock another run left, then C. Outputs version, c, tip and, for a lock
#                                     this run has already, lock
#   green.sh lock                     takes the lock on $C. Output lock
#   green.sh check                    $C and $VERSION again, under the lock
#   green.sh held                     fails unless this run still holds the lock $LOCK
#   green.sh tag                      tags $C as v$VERSION, with $APP_TOKEN
#   green.sh fold VERSION COMMIT      writes VERSION's section of CHANGELOG.md from the fragments at COMMIT
#   green.sh bump                     main's next version and that section, as a pull request
#   green.sh unlock failure|success   deletes this run's lock $LOCK, if nothing is left to finish
#
# C is the newest main commit that is green on every workflow of ci/release-evidence.txt. The lock is the branch
# release-in-progress, on a commit of its own: a child of C, same tree, message `release lock: run <run id>`.
# Creating a branch fails when it exists, and a run deletes only its own lock, compare-and-set. The tag's
# annotation, `release: run <run id>`, is the only record of which run released a version.
#
# Env: GITHUB_REPOSITORY, GITHUB_RUN_ID, GITHUB_SHA, GH_TOKEN; for pick OVERRIDE, REQUIRE, MAX_COMMITS, MAX_HOURS,
# WAIT_MINUTES. RELEASE_PLAN: a release-plan binary to use instead of the pinned one.
# shellcheck disable=SC2153 # the workflow sets VERSION and LOCK
set -euo pipefail
cd "$(dirname "$0")/../.."
api="repos/${GITHUB_REPOSITORY:-}"
branch=release-in-progress
bump_branch=release-bump
tmp=$(mktemp -d "${TMPDIR:-/tmp}/rb-release.XXXXXX")
trap 'rm -rf "${tmp:?}"' EXIT

say() { echo "$*" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"; }
out() { echo "$1=$2" >>"${GITHUB_OUTPUT:-/dev/null}"; }
refuse() { echo "::error::$*"; exit 1; }
# A value of the key=value lines on stdin.
value() { sed -n "s/^$1=//p"; }
field() { value "$1" <"$tmp/plan"; }
# release-plan's key=value answer, for `field`. Without one, the step fails and says why.
plan() {
  RELEASE_PLAN=${RELEASE_PLAN:-$(scripts/ci/pinned-binary.sh tinkworks/release-plan)}
  if ! "$RELEASE_PLAN" "$@" >"$tmp/plan" 2>"$tmp/err"; then
    sed 's/^/::error::/' "$tmp/err"
    exit 2
  fi
}
delete_lock() {
  # shellcheck disable=SC2016 # GraphQL's variables, not the shell's
  gh api graphql -f id="$(gh api "$api" --jq .node_id)" -f before="$1" -f query='
    mutation($id: ID!, $before: GitObjectID!) { updateRefs(input: {repositoryId: $id, refUpdates: [{
      name: "refs/heads/release-in-progress", beforeOid: $before,
      afterOid: "0000000000000000000000000000000000000000"}]}) { clientMutationId } }' >/dev/null
}

pick() {
  local run=$GITHUB_RUN_ID tip=$GITHUB_SHA lock owner held parent facts why job args
  plan gather lock --run "$run"
  lock=$(field lock) owner=$(field owner) held=$(field held) parent=$(field parent)
  facts=(--owner "$owner")
  if [[ "$owner" != none && "$owner" != unknown && "$owner" != "$run" ]]; then
    facts+=(--owner-status "$(field owner-status)" --tag-run "$(field tag-run)" --held "$held")
  fi
  plan lock --run "$run" "${facts[@]}"
  why=$(field why)
  case "$(field action)" in
    continue)
      if [[ -n "$lock" && "$owner" == "$run" ]]; then
        say "$why: this release stays $held at ${parent:0:12}."
        out lock "$lock"
        out version "$held"
        out c "$parent"
        out tip "$tip"
        return
      fi
      ;;
    delete)
      delete_lock "$lock"
      say "$why: release run $owner's lock is deleted."
      ;;
    rerun-failed)
      gh run rerun "$owner" --failed --repo "$GITHUB_REPOSITORY" ||
        refuse "$why, and run $owner can't be re-run (older than 30 days?): README, When a release fails"
      refuse "$why: its failed jobs are running again. Dispatch again once main carries a version above $held."
      ;;
    rerun-bump)
      job=$(gh api "$api/actions/runs/$owner/jobs?per_page=100" --jq '.jobs[] | select(.name == "bump") | .id')
      gh run rerun --job "$job" --repo "$GITHUB_REPOSITORY" ||
        refuse "$why, and its bump job can't be re-run (older than 30 days?): README, When a release fails"
      refuse "$why: its bump pull request is being written again on main's tip. Merge it, then dispatch again."
      ;;
    *) refuse "$why ($branch is on $lock: README, When a release fails)" ;;
  esac

  args=(--tip "$tip" --commits "$tmp/commits" --wait-minutes "${WAIT_MINUTES:-45}")
  if [[ -n "${REQUIRE:-}" ]]; then args+=(--require "$REQUIRE"); fi
  python3 -I scripts/release/evidence.py "${args[@]}"
  # Only for highest=: its commits have ci.yml's verdict alone.
  plan gather pick --tip "$tip" --commits "$tmp/unused" --max-commits 0
  args=(--commits "$tmp/commits" --highest "$(field highest)" --max-commits "${MAX_COMMITS:-10}" --max-hours "${MAX_HOURS:-24}")
  if [[ -n "${OVERRIDE:-}" ]]; then args+=(--override "$OVERRIDE"); fi
  if [[ -n "${REQUIRE:-}" ]]; then args+=(--require "$REQUIRE"); fi
  plan pick "${args[@]}"
  [[ "$(field mode)" == release ]] || refuse "$(field why)"
  say "$(field version) at $(field c): $(field why)."
  out version "$(field version)"
  out c "$(field c)"
  out tip "$tip"
}

lock() {
  local tree sha
  tree=$(gh api "$api/git/commits/$C" --jq .tree.sha)
  sha=$(jq -n --arg m "release lock: run $GITHUB_RUN_ID" --arg t "$tree" --arg c "$C" '{message: $m, tree: $t, parents: [$c]}' |
    gh api --method POST "$api/git/commits" --input - --jq .sha)
  if ! gh api --method POST "$api/git/refs" -f "ref=refs/heads/$branch" -f "sha=$sha" >/dev/null 2>"$tmp/err"; then
    if grep -q 'already exists' "$tmp/err"; then refuse "another release took the lock first: wait for it"; fi
    refuse "$(tr '\n' ' ' <"$tmp/err")"
  fi
  out lock "$sha"
  say "Locked: $branch is on $sha."
}

# A release that went out since `pick` refuses this one. A lock this run had before this attempt ($RESUMED) takes
# the version's tag as done, when the tag names this run.
check() {
  plan gather tag --version "$VERSION"
  if [[ -n "${RESUMED:-}" && "$(field tag-run)" == "$GITHUB_RUN_ID" ]]; then
    echo "v$VERSION is this release's own tag already."
    return
  fi
  plan gather pick --tip "$C" --commits "$tmp/unused" --max-commits 0
  local highest
  highest=$(field highest)
  # `pick` found C green: what can have changed is the highest tag.
  echo "$C $(git log -1 --format=%ct "$C") success" >"$tmp/c"
  plan pick --commits "$tmp/c" --highest "$highest"
  [[ "$(field mode)" == release && "$(field version)" == "$VERSION" ]] || refuse "under the lock: $(field why)"
}

held() {
  local at
  at=$(gh api "$api/git/matching-refs/heads/$branch" --jq '.[] | select(.ref == "refs/heads/release-in-progress") | .object.sha')
  [[ "$at" == "$LOCK" ]] || refuse "this run no longer holds $branch (it is on ${at:-nothing}): stopping"
}

# Tags never move: the version's tag is made here, or is this run's own on C already.
tag() {
  local object
  plan gather tag --version "$VERSION"
  case "$(field tag-run)" in
    none)
      object=$(jq -n --arg t "v$VERSION" --arg m "release: run $GITHUB_RUN_ID" --arg o "$C" \
        '{tag: $t, message: $m, object: $o, type: "commit"}' |
        GH_TOKEN=$APP_TOKEN gh api --method POST "$api/git/tags" --input - --jq .sha)
      GH_TOKEN=$APP_TOKEN gh api --method POST "$api/git/refs" -f "ref=refs/tags/v$VERSION" -f "sha=$object" >/dev/null
      say "v$VERSION is on $C."
      ;;
    "$GITHUB_RUN_ID")
      [[ "$(field commit)" == "$C" ]] || refuse "v$VERSION is on $(field commit), not on $C: release the next version"
      echo "v$VERSION is this run's, on $C already"
      ;;
    *) refuse "v$VERSION names run $(field tag-run), not this one: release the next version" ;;
  esac
}

# fold_one VERSION COMMIT DATE: moves the fragments COMMIT had, and Unreleased's entries, under VERSION. Fragments
# added since stay. With none, there is no section.
fold_one() {
  local file kept="$tmp/kept" shipped=()
  if grep -qF "## [$1]" CHANGELOG.md; then return; fi
  rm -rf "$kept" && mkdir "$kept"
  git ls-tree -r --name-only "$2" -- changelog.d >"$tmp/shipped"
  for file in changelog.d/*.*.md; do
    [[ -e "$file" ]] || continue
    if grep -qxF "$file" "$tmp/shipped"; then shipped+=("$file"); else mv "$file" "$kept/"; fi
  done
  plan changelog section Unreleased
  if ((${#shipped[@]})) || [[ "$1" == "$folding" && -s "$tmp/plan" ]]; then plan changelog cut "$1" "$3"; fi
  for file in "$kept"/*.md; do
    if [[ -e "$file" ]]; then mv "$file" changelog.d/; fi
  done
}
# Earlier releases first: when main got past one before its bump pull request merged, its fragments are still
# there, and they aren't this release's.
fold() {
  local tag date of
  of=$(date -u +%F)
  folding=$1
  [[ -f CHANGELOG.md ]] || return 0
  while read -r tag date; do
    if [[ "$tag" == "v$1" ]]; then of=$date; continue; fi
    if git merge-base --is-ancestor "$tag" "$2"; then fold_one "${tag#v}" "$tag" "$date"; fi
  done < <(TZ=UTC git for-each-ref --sort=creatordate --format='%(refname:strip=2) %(creatordate:short-local)' 'refs/tags/v*')
  fold_one "$1" "$2" "$of"
}

# The version after a pre-release, which `release-plan bump` leaves to a person: rc.1 -> rc.2, rc -> rc.1.
after_prerelease() {
  local last=${1##*.}
  if [[ "${1#*-}" == *.* && "$last" =~ ^[0-9]+$ ]]; then echo "${1%.*}.$((10#$last + 1))"; else echo "$1.1"; fi
}

# lock_version OLD NEW: root Cargo.lock's own crates (the packages without a `source`) move from OLD to NEW, as
# `release-plan bump` does for X.Y.Z. An edit, since `cargo update` needs the registry's index.
lock_version() {
  OLD=$1 NEW=$2 perl -0pi -e 's/(\[\[package\]\]\nname = "[^"]+"\nversion = )"\Q$ENV{OLD}\E"\n(?!source)/$1"$ENV{NEW}"\n/g' Cargo.lock
}

bump() {
  local next pr owner=${GITHUB_REPOSITORY%%/*}
  plan gather tag --version "$VERSION"
  [[ "$(field tag-run)" == "$GITHUB_RUN_ID" ]] || refuse "v$VERSION's tag names run $(field tag-run): this run didn't release it"
  if [[ "$VERSION" == *-* ]]; then
    next=$(python3 -I -c 'import tomllib; print(tomllib.load(open("Cargo.toml", "rb"))["workspace"]["package"]["version"])')
    if [[ "$next" == "$VERSION" ]]; then
      next=$(after_prerelease "$VERSION")
      lock_version "$VERSION" "$next"
    fi
  else
    plan bump --released "$VERSION"
    next=$(field version)
  fi
  bash scripts/release/set-version.sh "$next"
  fold "$VERSION" "$C"
  if git diff --quiet HEAD; then
    say "main carries $next already: nothing to bump."
    unlock success
    return
  fi
  commit "Bump to $next after v$VERSION"
  pr=$(gh api "$api/pulls?state=open&base=main&head=$owner:$bump_branch" --jq '.[0].number // empty')
  if [[ -z "$pr" ]]; then
    pr=$(gh api --method POST "$api/pulls" -f "title=Bump to $next after v$VERSION" -f "head=$bump_branch" -f base=main \
      -f "body=v$VERSION is out: main moves to the next version, and its changelog fragments go under its heading. The next release can start once this is merged. CI checks only that nothing else changes (scripts/release/scope.sh)." --jq .number)
  else
    gh api -X PATCH "$api/pulls/$pr" -f "title=Bump to $next after v$VERSION" >/dev/null
  fi
  gh api --method POST "$api/issues/$pr/labels" -f "labels[]=no-changelog" >/dev/null
  say "Bump pull request: #$pr"
}

# The working tree's changes as one commit on HEAD, on the bump branch, through the API: GitHub signs it, and no
# token touches the disk.
commit() {
  local status file tree sha
  : >"$tmp/entries"
  while read -r status file; do
    if [[ "$status" == D ]]; then
      jq -n --arg p "$file" '{path: $p, mode: "100644", type: "blob", sha: null}'
    else
      jq -n --arg p "$file" --rawfile c "$file" '{path: $p, mode: "100644", type: "blob", content: $c}'
    fi >>"$tmp/entries"
  done < <(git diff --name-status --no-renames HEAD)
  tree=$(jq -s --arg b "$(git rev-parse 'HEAD^{tree}')" '{base_tree: $b, tree: .}' "$tmp/entries" |
    gh api --method POST "$api/git/trees" --input - --jq .sha)
  sha=$(jq -n --arg m "$1" --arg t "$tree" --arg p "$(git rev-parse HEAD)" '{message: $m, tree: $t, parents: [$p]}' |
    gh api --method POST "$api/git/commits" --input - --jq .sha)
  if [[ -n "$(gh api "$api/git/matching-refs/heads/$bump_branch" --jq '.[] | select(.ref == "refs/heads/release-bump") | .ref')" ]]; then
    gh api -X PATCH "$api/git/refs/heads/$bump_branch" -f "sha=$sha" -F force=true >/dev/null
  else
    gh api --method POST "$api/git/refs" -f "ref=refs/heads/$bump_branch" -f "sha=$sha" >/dev/null
  fi
}

# Asks `lock` about this run's own lock as another run would: it goes only when no tag needs this run any more.
# The working tree is main as it is now.
unlock() {
  local version tag_run
  plan gather lock --run "$GITHUB_RUN_ID"
  if [[ "$(field lock)" != "$LOCK" ]]; then
    echo "::warning::$branch isn't on this run's lock $LOCK any more: left as it is"
    return
  fi
  version=$(field held)
  plan gather tag --version "$version"
  tag_run=$(field tag-run)
  plan lock --run 0 --owner "$GITHUB_RUN_ID" --owner-status "$1" --tag-run "$tag_run" --held "$version"
  if [[ "$(field action)" != delete ]]; then
    say "The lock stays: $(field why)."
  elif delete_lock "$LOCK"; then
    say "Lock deleted: $(field why)."
  else
    echo "::warning::couldn't delete the lock $LOCK: the next dispatch does"
  fi
}

command=${1:-}
shift || true
case "$command" in
  pick | lock | check | held | tag | bump) "$command" ;;
  fold) fold "${1:?version}" "${2:?commit}" ;;
  unlock) unlock "${1:?failure or success}" ;;
  *) echo "usage: green.sh pick|lock|check|held|tag|fold|bump|unlock" >&2; exit 2 ;;
esac
