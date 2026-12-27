#!/usr/bin/env bash
# The two Homebrew jobs of a small tool's release (`formula` and `homebrew` in the release.yml that the new-tool
# skill gives it) update the tool's formula in the tap: from the published files, never back to an older version,
# and with the tap's token only in the job that pushes, which takes it from the environment `release`.
# Runs the jobs' scripts on made-up archives, with a stand-in for `gh` and a tap that is a local folder. Needs ruby
# and jq; only the pinned release-plan is fetched, once.
#
#   scripts/template/check-tool-tap.sh FOLDER     FOLDER: a checkout of the tool
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
tool=$(cd "${1:?usage: check-tool-tap.sh FOLDER}" && pwd)
flow="$tool/.github/workflows/release.yml"
export PINNED_DIR="${PINNED_DIR:-$root/target/tools}"
mkdir -p "$PINNED_DIR"
work=$(mktemp -d "${TMPDIR:-/tmp}/tool-tap.XXXXXX")
trap 'rm -rf "${work:?}"' EXIT
case=setup
die() { echo "check-tool-tap: $case: $*" >&2; [[ ! -f "$work/log" ]] || sed 's/^/  | /' "$work/log" >&2; exit 1; }
sum() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }

# Which job has the token, and what waits for which.
ruby -ryaml -e '
  flow = YAML.load_file(ARGV[0])
  jobs = flow["jobs"]
  check, push = jobs.fetch("formula"), jobs.fetch("homebrew")
  named = jobs.select { |_, job| job.to_s.include?("HOMEBREW_TAP_TOKEN") }.keys
  abort "the token is in #{named}, not only in homebrew" unless named == ["homebrew"] && !flow["env"].to_s.include?("secrets.")
  abort "formula names a secret or has an environment" if check.to_s.match?(/secrets\b/) || check.key?("environment")
  abort "homebrew is not in the environment release, which has the token" unless push["environment"] == "release"
  abort "homebrew can run in a pull request" unless push["if"].include?("github.event_name == \x27workflow_dispatch\x27")
  abort "homebrew does not wait for the check" unless push["needs"].include?("formula") && push["if"].include?("needs.formula.outputs.ready == \x27true\x27")
  abort "a prerelease reaches the tap" unless check["if"].include?("!contains(needs.pick.outputs.version, \x27-\x27)")
  waits = jobs.select { |name, job| name != "homebrew" && !([job["needs"]].flatten & %w[formula homebrew]).empty? }.keys
  abort "#{waits} wait for the tap" unless waits.empty?
  abort "a failure at the tap fails the release" unless push["continue-on-error"] == true && check["continue-on-error"].to_s.include?("dry == \x27false\x27")
  ran = check["steps"].index { |s| s["run"].to_s.include?("scripts/check.sh") } or abort "nothing runs the check of the tap"
  kept = check["steps"].index { |s| s["uses"].to_s.start_with?("actions/upload-artifact@") } or abort "no upload"
  abort "the check of the tap runs before the formula is uploaded" if ran < kept
  git = push["steps"].last["run"]
  abort "the push runs a script or hooks" if git.match?(/scripts\/|\b(bash|sh) /) || !git.include?("core.hooksPath=/dev/null")
  abort "the push gives the token to any host" if git.match?(/credential\.helper="?\$/) || !git.include?("credential.https://github.com.helper=")
' "$flow" 2>"$work/log" || die "the jobs aren't as they should be"

# Nobody's git settings; the tap's address leads to the local one.
export GIT_CONFIG_GLOBAL="$work/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name template-check
git config --global user.email template-check@example.invalid
git config --global init.defaultBranch main
git config --global maintenance.auto false
git config --global gc.auto 0
git config --global "url.file://$work/tap.git.insteadOf" https://github.com/tinkworks/homebrew-tap.git

NAME=$(sed -n 's/^name = "\(.*\)"$/\1/p' "$tool/Cargo.toml" | head -n 1)
export NAME GITHUB_REPOSITORY="example/$NAME" C=c0 published="$work/published" manifest="$tool/Cargo.toml"
row="| [\`$NAME\`](https://github.com/$GITHUB_REPOSITORY) | Answers one question | no |"

# GitHub's side: the files in $published are the release's, numbered in the order of `ls`.
mkdir "$work/bin"
cat >"$work/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  "api repos/$GITHUB_REPOSITORY/releases/tags/$TAG --jq "*)
    # shellcheck disable=SC2012 # names without spaces, made here
    ls "$published" | jq -Rn '{assets: [inputs | {id: input_line_number, name: .}]}' | jq -r "$4" ;;
  "api -H Accept: application/octet-stream repos/$GITHUB_REPOSITORY/releases/assets/"*)
    cat "$published/$(ls "$published" | sed -n "${4##*/}p")" ;;
  "api repos/$GITHUB_REPOSITORY/contents/Cargo.toml?ref=$C -H Accept: application/vnd.github.raw") cat "$manifest" ;;
  *) echo "stand-in gh: $*" >&2; exit 1 ;;
esac
GH
chmod +x "$work/bin/gh"
export PATH="$work/bin:$PATH"

# Runs the step $2 of the job $1 as GitHub does, in the job's folder.
step() {
  ruby -ryaml -e 'step = YAML.load_file(ARGV[0])["jobs"].fetch(ARGV[1])["steps"].find { |s| s["name"] == ARGV[2] } or abort "no step #{ARGV[2]}"
    abort "an expression in its script" if step["run"].include?("${{")
    print step["run"]' "$flow" "$1" "$2" >"$work/step.sh"
  (cd "$work/$1" && RUNNER_TEMP=$runner GITHUB_OUTPUT=$runner/output GITHUB_STEP_SUMMARY=$runner/summary \
    bash -e "$work/step.sh") >"$work/log" 2>&1
}
new_job() {
  rm -rf "${work:?}/$1" && mkdir "$work/$1"
  runner=$(mktemp -d "$work/runner.XXXXXX")
  : >"$runner/output"
  ln -s "$PINNED_DIR" "$runner/tools" # where the step keeps the release-plan it downloads
}
# The release $1 is published.
publish() {
  local target file
  export TAG=$1
  rm -rf "$published" && mkdir "$published"
  for target in {x86_64,aarch64}-unknown-linux-musl aarch64-apple-darwin; do
    file="$NAME-$target-$TAG.tar.gz"
    echo "$TAG $target" >"$work/$NAME" # so that each has its own checksum
    tar -czf "$published/$file" -C "$work" "$NAME"
    (cd "$published" && sum "$file" >"$file.sha256")
  done
}
# The job `formula`; `homebrew` then gets what it uploaded and nothing else.
formula() {
  new_job formula
  cp -R "$tool/ci" "$tool/scripts" "$work/formula"
  step formula "Published files" || return
  step formula "Render the formula" || return
  grep -qx rendered=true "$runner/output" || return 0
  new_push "$work/formula/formula"
  step formula "The tap's check" || return
}
ready() { grep -qx ready=true "$runner/output"; }
new_push() { rm -rf "$work/uploaded" && cp -R "$1" "$work/uploaded"; }
push() {
  new_job homebrew
  cp -R "$work/uploaded" "$work/homebrew/formula"
  GH_TOKEN=$1 step homebrew "Push the formula"
}
# The tap has the README row $1 and what is in $work/tap otherwise; its check changes the formula in its clone.
tap() {
  mkdir -p "$work/tap/scripts" "$work/tap/Formula"
  echo "$1" >"$work/tap/README.md"
  # shellcheck disable=SC2016 # the check's shell expands it
  echo '[[ "$*" == names ]] && echo "# changed by the check" >>"$(ls "$(dirname "$0")"/../Formula/'"$NAME"'.rb)"' >"$work/tap/scripts/check.sh"
  git -C "$work/tap" add -A && git -C "$work/tap" commit -q --allow-empty -m tap && git -C "$work/tap" push -qf "$work/tap.git" main
}
head_of_tap() { git -C "$work/tap.git" rev-parse HEAD; }
in_tap() { git -C "$work/tap.git" show "HEAD:Formula/$NAME.rb"; }

git init -q "$work/tap" && git init -q --bare "$work/tap.git"

case="a tool the tap doesn't have"
tap "no row"
publish v1.2.3
formula || die "failed"
if ready; then die "there is a formula to push"; fi
grep -q "::warning::tinkworks/homebrew-tap has no $NAME" "$work/log" || die "no warning"

case="a formula without a row in the tap's README"
echo "class Old < Formula" >"$work/tap/Formula/$NAME.rb"
tap "no row"
if formula; then die "passed"; fi

case="a new version"
echo "  url \"https://github.com/$GITHUB_REPOSITORY/releases/download/v1.2.2/x.tar.gz\"" >"$work/tap/Formula/$NAME.rb"
tap "$row"
formula || die "the job formula failed"
ready || die "homebrew wouldn't run"
before=$(head_of_tap)
if push ''; then die "a push without a token passed"; fi
[[ "$(head_of_tap)" == "$before" ]] || die "pushed without a token"
push token || die "the push failed"
in_tap >"$work/log"
for file in "$published"/*.tar.gz; do
  want="url \"https://github.com/$GITHUB_REPOSITORY/releases/download/v1.2.3/${file##*/}\""
  sha=$(sum "$file" | cut -d' ' -f1)
  [[ "$(grep -F -A 1 -- "$want" "$work/log")" == *"sha256 \"$sha\""* ]] || die "the formula hasn't ${file##*/} with its checksum"
done
grep -qxF '  desc "Answers one question"' "$work/log" || die "the description isn't the tap's"
if grep -q "changed by the check" "$work/log"; then die "pushed what the tap's check made of the formula"; fi

case="the same release again"
before=$(head_of_tap)
formula || die "the job formula failed"
push token || die "failed"
[[ "$(head_of_tap)" == "$before" ]] || die "pushed something"

case="an older release again"
publish v1.2.1
formula || die "the job formula failed"
push token || die "failed"
[[ "$(head_of_tap)" == "$before" ]] || die "went back a version"
grep -q "::warning::the tap has $NAME 1.2.3, newer than v1.2.1" "$work/log" || die "no warning"

case="a push that the tap refuses"
publish v1.10.0
formula || die "the job formula failed"
printf '#!/bin/sh\nexit 1\n' >"$work/tap.git/hooks/update"
chmod +x "$work/tap.git/hooks/update"
if push token; then die "passed"; fi
grep -q "::error::couldn't push" "$work/log" || die "nothing says so"
rm "$work/tap.git/hooks/update"
push token || die "a rerun failed"
[[ "$(git -C "$work/tap.git" log -1 --format=%s)" == "$NAME v1.10.0" ]] || die "the rerun didn't push it"

echo "check-tool-tap: ok"
