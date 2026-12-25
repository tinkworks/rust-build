#!/usr/bin/env bash
# plan.sh: what this release.yml run does, as key=value lines for $GITHUB_OUTPUT: a dispatched run releases
# $VERSION, the version green.sh picked; a pull request's run is a dry run, by the pinned release-plan
# (scripts/ci/pinned-binary.sh, https://github.com/tinkworks/release-plan). Prints mode, why, version, tag and
# prerelease, and what follows from the mode: label, sha, epoch, publish, retention.
# Env: EVENT (github.event_name), VERSION (workflow_dispatch only).
# Fails, with no mode, when a version disagrees or release-plan can't decide: it never guesses a missing fact.
# shellcheck disable=SC2153 # the workflow sets VERSION
set -euo pipefail
cd "$(dirname "$0")/../.."
plan=$(scripts/ci/pinned-binary.sh tinkworks/release-plan) || {
  echo "::error::plan.sh: couldn't get release-plan; if the download failed, rerun the job" >&2
  exit 1
}
err=$(mktemp)
trap 'rm -f "$err"' EXIT
# ask ARG...: release-plan, with the reason for a failure on the run's page too.
ask() {
  local rc=0
  "$plan" "$@" 2>"$err" || rc=$?
  if ((rc)); then sed 's/^/::error::/' "$err" >&2; else cat "$err" >&2; fi
  return "$rc"
}

# The internal pins, and the manifests below, have the workspace version.
manifests=()
manifests+=(desktop/Cargo.toml) # strip:desktop
rc=0
ask check ${manifests[@]+"${manifests[@]}"} >&2 || rc=$?
((rc != 1)) || echo "::error::can't release: run scripts/release/set-version.sh to make the versions agree" >&2
((rc == 0)) || exit "$rc"

case "${EVENT:-}" in
  # green.sh picked this commit and holds the lock for this version.
  workflow_dispatch)
    prerelease=false
    if [[ "$VERSION" == *-* ]]; then prerelease=true; fi
    decision=$(printf 'mode=release\nwhy=picked from main (green.sh)\nversion=%s\ntag=v%s\nprerelease=%s\n' "$VERSION" "$VERSION" "$prerelease")
    ;;
  pull_request) decision=$(ask manual) ;;
  *) echo "::error::plan.sh: no rule for EVENT=${EVENT:-}" >&2; exit 2 ;;
esac

field() { sed -n "s/^$1=//p" <<<"$decision"; }
version=$(field version)
if [[ "$version" == *+* ]]; then
  echo "::error::can't release $version: an image tag can't hold a +" >&2
  exit 2
fi
sha=$(git rev-parse HEAD)
if [[ "$(field mode)" == release ]]; then
  publish=true label=$version retention=30 # as long as a job can be rerun
else
  publish=false label="$version-dev.$(date -u +%Y%m%d).${sha:0:7}" retention=14
fi
cat <<OUT
$decision
label=$label
sha=$sha
epoch=$(git log -1 --format=%ct)
publish=$publish
retention=$retention
OUT
