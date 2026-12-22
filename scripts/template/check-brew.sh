#!/usr/bin/env bash
# A project made from the template releases a Homebrew formula that Homebrew can load. For several
# repository names: rename a copy of HEAD with init.py, then run the steps of its release.yml that render,
# commit and push the formula, on small archives made here and a tap that is a local folder. Only the
# pinned release-plan is fetched, once. check.sh runs this; like it, it checks HEAD, not the working tree.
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
  local dir="$at/$1/dist" files target
  files=$(mktemp -d "$at/files.XXXXXX")
  mkdir "$dir"
  echo readme >"$files/README.md"
  for target in {aarch64,x86_64}-{apple-darwin,unknown-linux-gnu,unknown-linux-musl}; do
    echo "$1 $target" >"$files/acme" # so that each has its own checksum
    tar -czf "$dir/acme-$2-$target.tar.gz" -C "$files" acme README.md
    echo '{}' >"$dir/acme-$2-$target.cdx.json"
  done
  (cd "$dir" && sum -- * >"$files/SHA256SUMS" && mv "$files/SHA256SUMS" SHA256SUMS)
}

# The formula $1 is the class $2 and has everything a user gets from it; the checksums are job $3's, whose
# archives have the label $4.
formula_is() {
  local file=$1 class=$2 sums="$at/$3/dist/SHA256SUMS" label=$4 target sha want
  [[ "$(head -n 1 "$file")" == "class $class < Formula" ]] ||
    die "$repo: Homebrew looks for the class $class, the formula has: $(head -n 1 "$file")"
  for target in {aarch64,x86_64}-{apple-darwin,unknown-linux-musl}; do
    sha=$(awk -v f="acme-$label-$target.tar.gz" '$2 == f { print $1 }' "$sums")
    want="      url \"https://github.com/$lower/releases/download/v1.2.3/acme-1.2.3-$target.tar.gz\""
    [[ "$(grep -xF -A 1 -- "$want" "$file")" == "$want"$'\n'"      sha256 \"$sha\"" ]] ||
      die "$repo: the URL or checksum for $target is missing or wrong"
  done
  # shellcheck disable=SC2016 # Ruby's
  for want in "  desc \"$desc\"" "  homepage \"https://github.com/$lower\"" '  license "FSL-1.1-ALv2"' \
    '    strategy :github_latest' '    bin.install "acme"' '    doc.install "README.md"' \
    '    assert_match "acme #{version}", shell_output("#{bin}/acme --version")'; do
    grep -qxF -- "$want" "$file" || die "$repo: no line $want"
  done
}

project() {
  local name=$1 class=$2 job dirs before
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
  python3 scripts/template/init.py --name acme --repo "$repo" --no-cargo >"$at/log" 2>&1 ||
    { cat "$at/log" >&2; die "init.py failed"; }
  git add -A && git commit -qm renamed
  desc=$(workflow env FORMULA_DESC)
  for job in checksums homebrew; do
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

  # The release, into a new tap that has nothing but a check of its own.
  release_files homebrew 1.2.3
  mkdir -p "$at/tap/scripts"
  # shellcheck disable=SC2016 # for the tap's shell
  echo '[[ "$*" == names ]] && echo "the tap checked $(ls "$(dirname "$0")/../Formula")"' >"$at/tap/scripts/check.sh"
  git init -q "$at/tap" && git -C "$at/tap" add -A && git -C "$at/tap" commit -qm tap
  git clone -q --bare "$at/tap" "$at/tap.git"
  new_runner
  TAG=v1.2.3 must homebrew formula
  grep -qxF "the tap checked ${lower#*/}.rb" "$at/log" || { cat "$at/log" >&2; die "$repo: the tap's own check didn't run"; }
  grep -qx changed=true "$runner/output" || die "$repo: a new formula, but nothing to push"
  before=$(git -C "$at/tap.git" rev-parse HEAD)
  if GH_TOKEN='' step homebrew "Push the formula"; then die "$repo: a push without a token passed"; fi
  [[ "$(git -C "$at/tap.git" rev-parse HEAD)" == "$before" ]] || die "$repo: pushed without a token"
  GH_TOKEN=token must homebrew "Push the formula"
  git -C "$at/tap.git" show "HEAD:Formula/${lower#*/}.rb" >"$at/formula.rb"
  formula_is "$at/formula.rb" "$class" homebrew 1.2.3
  [[ "$(git -C "$at/tap.git" log -1 --format=%s)" == "${lower#*/} v1.2.3" ]] || die "$repo: the tap's commit has another subject"
  echo "$repo: class $class"
}

# Run again, a release has nothing to push; and a formula that the tap's check refuses is not committed.
rerun_and_refusal() {
  new_runner
  TAG=v1.2.3 must homebrew formula
  [[ ! -s "$runner/output" ]] || die "a second run has something to push"
  echo 'exit 1' >"$at/tap/scripts/check.sh"
  git -C "$at/tap" commit -qam refuse && git -C "$at/tap" push -qf "$at/tap.git" main
  new_runner
  if TAG=v1.2.3 step homebrew formula; then die "the tap's check refused the formula, and the step passed"; fi
  [[ ! -s "$runner/output" ]] || die "a refused formula would be pushed"
}

# The classes are what Homebrew's own Formulary.class_s gives the names in lower case, as it looks them up
# (Homebrew 7.0.22, 2026-12-22).
project acme Acme
rerun_and_refusal
project acme-tools AcmeTools
project acme_tools2 AcmeTools2
project acme-2go.cli Acme2goCli
project AcmeTools Acmetools
echo "check-brew: ok"
