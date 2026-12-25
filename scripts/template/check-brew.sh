#!/usr/bin/env bash
# A project made from the template releases a Homebrew formula that Homebrew can load. For several
# repository names: rename a copy of HEAD with init.py, then run the steps of its release.yml that render,
# check and push the formula, on archives that its package-cli.sh makes of small files, and a tap that is a
# local folder. One project's binary has another name than its crates. An older
# release never replaces a newer formula, and no job that runs something of the tap's has the token. Only
# the pinned release-plan is fetched, once. check.sh runs this; like it, it checks HEAD, not the working
# tree.
#
#   scripts/template/check-brew.sh
#
# Needs ruby, as the release's own step does.
set -euo pipefail

root=$(git rev-parse --show-toplevel)
export PINNED_DIR="${PINNED_DIR:-$root/target/tools}"
work=$(mktemp -d "${TMPDIR:-/tmp}/template-brew.XXXXXX")
trap 'rm -rf "${work:?}"' EXIT
# Nobody's git settings, and no background repacking: it removes files that a clone is copying.
export GIT_CONFIG_GLOBAL="$work/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name template-check
git config --global user.email template-check@example.invalid
git config --global init.defaultBranch main
git config --global maintenance.auto false
git config --global gc.auto 0

die() { echo "check-brew: $*" >&2; exit 1; }
sum() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }

# From release.yml: `run JOB STEP` is a step's script (STEP is its id or name), `sparse JOB` the folders
# the job checks out, `env NAME` a variable of the whole workflow.
workflow() {
  ruby -ryaml -e '
    flow = YAML.load_file(".github/workflows/release.yml")
    what, job, step = ARGV
    if what == "env"
      puts flow.fetch("env").fetch(job)
      exit
    end
    steps = flow.fetch("jobs").fetch(job).fetch("steps")
    if what == "sparse"
      puts steps.find { |s| s.dig("with", "sparse-checkout") }.fetch("with").fetch("sparse-checkout")
    else
      script = steps.find { |s| [s["id"], s["name"]].include?(step) }.fetch("run")
      abort "a ${{ }} in the script of #{step}" if script.include?("${{")
      puts script
    end' "$@"
}

# The tap's own check can't get at the token: it runs in a job that has no environment and names no
# secret, after the formula was uploaded; and the job with the token runs one script, which starts
# nothing of the tap's.
token_apart() {
  ruby -ryaml -e '
    flow = YAML.load_file(".github/workflows/release.yml")
    check, push = flow.fetch("jobs").values_at("formula", "homebrew")
    abort "the formula job has an environment" if check.key?("environment")
    abort "the formula job names a secret" if check.to_s.match?(/secrets\b/)
    abort "the workflow gives every job a secret" if flow["env"].to_s.match?(/secrets\b/)
    ran = check["steps"].index { |s| s["run"].to_s.include?("scripts/check.sh") } or abort "nothing runs the check of the tap"
    kept = check["steps"].index { |s| s["uses"].to_s.start_with?("actions/upload-artifact@") } or abort "no upload"
    abort "the check of the tap runs before the formula is uploaded" if ran < kept
    # A failed check leaves the job `formula` green (continue-on-error): only the last line of the check says it passed.
    abort "homebrew does not wait for the check" unless push["needs"].include?("formula") && push["if"].include?("needs.formula.outputs.ready == \x27true\x27")
    said = check["steps"][ran]
    abort "ready does not mean that the check passed" unless said["id"] == "check" && check.dig("outputs", "ready") == "${{ steps.check.outputs.ready }}" &&
      said["run"].start_with?("set -euo pipefail\n") && said["run"].lines.last.include?("ready=true") && check["steps"].to_s.scan("ready=true").size == 1
    abort "homebrew has other steps than the download and the push" unless push["steps"].map { |s| s["uses"].to_s[/^[^@]*/] || "run" } == ["actions/download-artifact", ""]
    git = push["steps"].last["run"]
    abort "the push gives the token to any host" if git.match?(/credential\.helper="?\$/) || !git.include?("credential.https://github.com.helper=")
    abort "the push runs hooks" unless git.include?("core.hooksPath=/dev/null")
    abort "a prerelease reaches the tap" unless check["if"].include?("prerelease != \x27true\x27")
    abort "the push runs a script" if push["steps"].last["run"].match?(/scripts\/|\b(bash|sh) /)
    names = [check, push].map { |job| job["steps"].find { |s| s.dig("with", "name") == "homebrew-formula" } }
    abort "the two jobs name different artifacts" if names.any?(&:nil?)'
}

# Runs a step as GitHub does, in the job's checkout. `at` is the project's folder, `runner` the job's
# RUNNER_TEMP; the output goes to $at/log.
step() {
  local job=$1 name=$2
  workflow run "$job" "$name" >"$at/step.sh"
  (cd "$at/$job" && FORMULA_DESC=$desc GITHUB_REPOSITORY=$repo RUNNER_TEMP=$runner \
    GITHUB_OUTPUT=$runner/output GITHUB_STEP_SUMMARY=$runner/summary bash -e "$at/step.sh") >"$at/log" 2>&1
}
must() { step "$@" || { cat "$at/log" >&2; die "$repo: the step \`$2\` failed"; }; }
new_runner() { runner=$(mktemp -d "$at/runner.XXXXXX") && : >"$runner/output"; }

# A release's files with the archive label $2, for the checkout of job $1.
release_files() {
  local target
  for target in {aarch64,x86_64}-{apple-darwin,unknown-linux-gnu,unknown-linux-musl}; do
    mkdir -p "$at/project/target/$target/dist"
    echo "$1 $target" >"$at/project/target/$target/dist/$bin" # so that each has its own checksum
    (cd "$at/project" && bash scripts/release/package-cli.sh "$2" "$target")
  done
  (cd "$at/project/dist" && sum -- * >"$at/SHA256SUMS" && mv "$at/SHA256SUMS" SHA256SUMS)
  mv "$at/project/dist" "$at/$1/dist"
}

# The formula $1 is the class $2 and has everything a user gets from it; the checksums are job $3's, whose
# archives have the label $4.
formula_is() {
  local file=$1 class=$2 sums="$at/$3/dist/SHA256SUMS" label=$4 target sha want
  [[ "$(head -n 1 "$file")" == "class $class < Formula" ]] ||
    die "$repo: Homebrew looks for the class $class, the formula has: $(head -n 1 "$file")"
  for target in {aarch64,x86_64}-{apple-darwin,unknown-linux-musl}; do
    sha=$(awk -v f="$bin-$label-$target.tar.gz" '$2 == f { print $1 }' "$sums")
    want="      url \"https://github.com/$lower/releases/download/v1.2.3/$bin-1.2.3-$target.tar.gz\""
    [[ "$(grep -xF -A 1 -- "$want" "$file")" == "$want"$'\n'"      sha256 \"$sha\"" ]] ||
      die "$repo: the URL or checksum for $target is missing or wrong"
  done
  for want in "  desc \"$desc\"" "  homepage \"https://github.com/$lower\"" '  license "FSL-1.1-ALv2"' \
    '    strategy :github_latest' "    bin.install \"$bin\"" '    doc.install "README.md"' \
    "    assert_match \"$bin #{version}\", shell_output(\"#{bin}/$bin --version\")"; do
    grep -qxF -- "$want" "$file" || die "$repo: no line $want"
  done
}

tap_head() { git -C "$at/tap.git" rev-parse HEAD; }
# A tap that has nothing but what is in $at/tap now.
commit_tap() { git -C "$at/tap" add -A && git -C "$at/tap" commit -q --allow-empty -m tap && git -C "$at/tap" push -qf "$at/tap.git" main; }
# The formula job, then the start of the homebrew job, which gets the artifact and nothing else.
formula_job() {
  rm -rf "$at/formula/formula"
  new_runner
  TAG=v1.2.3 must formula "Render the formula"
  homebrew_gets "$at/formula/formula"
  TAG=v1.2.3 step formula "The tap's check"
}
homebrew_gets() {
  rm -rf "$at/homebrew" && mkdir "$at/homebrew" && cp -R "$1" "$at/homebrew/formula"
}

# project REPO CLASS [BINARY]: BINARY is acme, the crates' prefix, if left out.
project() {
  local name=$1 class=$2 job dirs before
  bin=${3:-acme}
  repo=example/$name
  lower=$(tr '[:upper:]' '[:lower:]' <<<"$repo")
  at=$(mktemp -d "$work/project.XXXXXX")
  # The tap's address leads to this project's own local one.
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$at/tap.git.insteadOf" \
    GIT_CONFIG_VALUE_0=https://github.com/example/homebrew-tap.git

  mkdir "$at/project"
  git -C "$root" archive HEAD | tar -x -C "$at/project"
  cd "$at/project"
  git init -q && git add -A && git commit -qm template
  python3 scripts/template/init.py --name acme --bin "$bin" --repo "$repo" --no-cargo >"$at/log" 2>&1 ||
    { cat "$at/log" >&2; die "init.py failed"; }
  git add -A && git commit -qm renamed
  token_apart || die "$repo: the tap's check is not kept apart from the token"
  desc=$(workflow env FORMULA_DESC)
  for job in checksums formula; do
    git clone -q "$at/project" "$at/$job"
    dirs=$(workflow sparse "$job")
    # shellcheck disable=SC2086 # one folder a word
    git -C "$at/$job" sparse-checkout set --cone $dirs
  done

  # The dry run, whose archives have a label of their own.
  release_files checksums 1.2.3-dev.1
  new_runner
  LABEL=1.2.3-dev.1 VERSION=1.2.3 must checksums "Homebrew formula renders"
  formula_is "$at/checksums/formula.rb" "$class" checksums 1.2.3-dev.1

  # The release, into a new tap that has nothing but a check of its own, which changes the formula in its clone.
  release_files formula 1.2.3
  mkdir -p "$at/tap/scripts"
  cat >"$at/tap/scripts/check.sh" <<'CHECK'
[[ "$*" == names ]] || exit 1
cd "$(dirname "$0")/.."
echo "the tap checked $(ls Formula)"
echo "# changed by the check" >>"$(ls Formula/*.rb)"
CHECK
  git init -q "$at/tap" && git init -q --bare "$at/tap.git"
  commit_tap
  formula_job || { cat "$at/log" >&2; die "$repo: the tap's check failed"; }
  grep -qxF "the tap checked ${lower#*/}.rb" "$at/log" || { cat "$at/log" >&2; die "$repo: the tap's own check didn't run"; }
  before=$(tap_head)
  new_runner
  if TAG=v1.2.3 GH_TOKEN='' step homebrew "Push the formula"; then die "$repo: a push without a token passed"; fi
  [[ "$(tap_head)" == "$before" ]] || die "$repo: pushed without a token"
  new_runner
  TAG=v1.2.3 GH_TOKEN=token must homebrew "Push the formula"
  git -C "$at/tap.git" show "HEAD:Formula/${lower#*/}.rb" >"$at/formula.rb"
  formula_is "$at/formula.rb" "$class" formula 1.2.3
  if grep -q "changed by the check" "$at/formula.rb"; then die "$repo: pushed what the tap's check made of the formula"; fi
  [[ "$(git -C "$at/tap.git" log -1 --format=%s)" == "${lower#*/} v1.2.3" ]] || die "$repo: the tap's commit has another subject"
  echo "$repo: class $class, binary $bin"
}

# A formula that the tap's check refuses fails the job that `homebrew` waits for.
refusal() {
  git -C "$at/tap" pull -q "$at/tap.git" main
  echo 'exit 1' >"$at/tap/scripts/check.sh"
  commit_tap
  if formula_job; then die "the tap's check refused the formula, and the step passed"; fi
}

# `release WANT TAG VERSION...`: the tap's formula has archives of each VERSION, and the release TAG is
# run (again). WANT is pushed, kept (the job passes, the tap stays as it is) or refused (the job fails).
release() {
  local want=$1 tag=$2 version before got=pushed
  shift 2
  local file="$at/tap/Formula/${lower#*/}.rb"
  echo 'class Acme < Formula' >"$file"
  for version in "$@"; do echo "      url \"https://github.com/$lower/releases/download/v$version/acme-$version-x.tar.gz\"" >>"$file"; done
  commit_tap
  mkdir -p "$at/new" && echo "# $tag" >"$at/new/${lower#*/}.rb"
  homebrew_gets "$at/new"
  before=$(tap_head)
  new_runner
  TAG=$tag GH_TOKEN=token step homebrew "Push the formula" || got=refused
  if [[ "$(tap_head)" == "$before" ]]; then
    [[ $got == refused ]] || got=kept
  else
    [[ $got == pushed && "$(git -C "$at/tap.git" show "HEAD:Formula/${lower#*/}.rb")" == "# $tag" ]] || got="pushed something else"
  fi
  [[ $got == "$want" ]] || { cat "$at/log" >&2; die "$tag over [$*] in the tap: $got, want $want"; }
}
versions() {
  release pushed v1.2.4 1.2.3
  release pushed v1.10.0 1.9.9
  release pushed v1.2.3 1.2.3 # the same release, with something else in its formula
  release kept v1.2.3 1.2.4
  grep -q "::warning::the tap has ${lower#*/} 1.2.4, newer than v1.2.3" "$at/log" || die "nothing says why an older formula wasn't pushed"
  release kept v1.9.9 1.10.0
  release kept v1.99.99 2.0.0
  # A version it can't read, or more than one.
  release refused v1.2.3
  release refused v1.2.3 1.2.2 1.2.4
  release refused v1.2.3 1.2.3-rc.1
  # The tap refuses the push, as when its main moved after the clone.
  echo 'case "$(git log -1 --format=%s "$3")" in *v9.0.0) exit 1 ;; esac' >"$at/tap.git/hooks/update"
  chmod +x "$at/tap.git/hooks/update"
  release refused v9.0.0 1.2.3
  grep -q "::error::couldn't push" "$at/log" || die "nothing says that the push was refused"
}

# The classes are what Homebrew's own Formulary.class_s gives the names in lower case, as it looks them up
# (Homebrew 7.0.22, 2026-12-22).
project acme Acme
# Run again, a release has nothing to push.
before=$(tap_head)
new_runner
TAG=v1.2.3 GH_TOKEN=token must homebrew "Push the formula"
[[ "$(tap_head)" == "$before" ]] || die "a second run pushed something"
refusal
versions
project acme-tools AcmeTools ac
project acme_tools2 AcmeTools2
project acme-2go.cli Acme2goCli
project AcmeTools Acmetools
echo "check-brew: ok"
