#!/usr/bin/env bash
# The last step of a small tool's release (`GitHub release` in the release.yml that the new-tool skill gives it)
# never writes to a published release or deletes it, takes no error for "not published", and leaves no draft as
# the release.
# Runs that step on made-up archives, with a stand-in for GitHub (fake-gh.sh). Needs jq and ruby, not the network.
#
#   scripts/template/check-tool-release.sh FOLDER     FOLDER: a checkout of the tool
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
flow="${1:?usage: check-tool-release.sh FOLDER}/.github/workflows/release.yml"
work=$(mktemp -d "${TMPDIR:-/tmp}/tool-release.XXXXXX")
trap 'rm -rf "${work:?}"' EXIT
die() { echo "check-tool-release: $case: $*" >&2; [[ ! -f "$work/log" ]] || sed 's/^/  | /' "$work/log" >&2; exit 1; }
case=setup

ruby -ryaml -e 'step = YAML.load_file(ARGV[0])["jobs"]["release"]["steps"].select { |s| s["name"] == "GitHub release" }
  abort "no step `GitHub release`" unless step.size == 1
  abort "an expression in its script" if step[0]["run"].include?("${{")
  print step[0]["run"]' "$flow" >"$work/step.sh"
mkdir "$work/bin" "$work/tree"
cp "$here/fake-gh.sh" "$work/bin/gh"
export PATH="$work/bin:$PATH" hub="$work/hub" GITHUB_REPOSITORY=example/tool TAG=v1.2.3 C=c0 TIP=c1 OVERRIDE=
export GITHUB_STEP_SUMMARY="$work/summary" RUNNER_TEMP="$work"
cd "$work/tree"

# The tag is there, as the step before leaves it, and nothing is released.
fresh() {
  case=$1
  rm -rf "$hub"
  mkdir -p "$hub/releases" "$hub/tags"
  echo c0 >"$hub/tags/$TAG"
}
build() { rm -rf dist && mkdir dist && echo "$1" >dist/tool.tar.gz && echo "sum of $1" >dist/tool.tar.gz.sha256; }
step() { bash -e "$work/step.sh" >"$work/log" 2>&1; }
# The release $1 is published, with the files of the build $2.
published() {
  [[ -e "$hub/releases/$1" && "$(jq .draft "$hub/releases/$1/json")" == false ]] || die "the release isn't published"
  build "$2"
  diff -r dist "$hub/releases/$1/files" >"$work/log" || die "it hasn't the files of build $2"
}

fresh "a first release"
build one
step || die "failed"
published 100 one

case="a run that is run again, and built again"
build two
step || die "failed"
published 100 one
[[ "$(ls "$hub/releases")" == 100 ]] || die "another release was made"

case="the same, and GitHub doesn't answer"
: >"$hub/down"
rm "$hub/calls"
build two
if step; then die "passed"; fi
published 100 one
[[ "$(grep -c . "$hub/calls")" == 1 ]] || die "it went on without an answer"

fresh "published, and GitHub's answer got lost"
build one
: >"$hub/lost"
if step; then die "passed"; fi
[[ ! -e "$hub/lost" ]] || die "it stopped before the publishing"
published 100 one
build two
step || die "the rerun failed"
published 100 one
[[ "$(ls "$hub/releases")" == 100 ]] || die "another release was made"

fresh "a draft that a stopped run left"
mkdir -p "$hub/releases/90/files"
echo '{"tag_name": "v1.2.3", "draft": true}' >"$hub/releases/90/json"
echo old >"$hub/releases/90/files/left-over.tar.gz"
build two
step || die "failed"
warned=0
if grep -q "::warning::there is a draft of v1.2.3" "$work/log"; then warned=1; fi
published 100 two
((warned)) || die "no warning"
[[ "$(ls "$hub/releases/90/files")" == left-over.tar.gz ]] || die "the draft was written to"

echo "check-tool-release: ok"
