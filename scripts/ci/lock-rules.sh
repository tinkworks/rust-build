#!/usr/bin/env bash
# Judges Cargo.lock with the pinned lock-rules binary (`ci-setup tools path`). Compiles nothing.
#
#   scripts/ci/lock-rules.sh [base]     base: the commit to compare with (default: HEAD^1)
#
# The default suits CI (fetch-depth: 2): a pull request's merge commit against main, or a push
# against the commit before it. Locally, pass `origin/main`.
#
# - Shows what the change did to Cargo.lock, and fails when a crate's checksum changed under the same
#   version, which cargo-deny doesn't look for. A new duplicate or source only warns: cargo-deny
#   judges those (deny.toml).
# - Fails when desktop/Cargo.lock is out of step with Cargo.lock about this repository's own crates. strip:desktop
#
# Nothing else checks these two, so a binary that can't be fetched or checked fails the job. Rerun it.
#
# What ci-setup has no command for, and this script keeps: the base (HEAD^1; none on a first commit) and
# the annotation.
set -euo pipefail
cd "$(dirname "$0")/../.."

bin=$(scripts/ci/ci-setup.sh tools path tinkworks/lock-rules) || {
  echo "::error title=lock-rules didn't run::could not get or check it, so Cargo.lock wasn't checked: rerun this job"
  exit 1
}

failed=0
# Every check runs, so one run reports everything.
"$bin" stale --lock desktop/Cargo.lock --with Cargo.lock || failed=1 # strip:desktop
# A repository's first commit has nothing to compare with. Read HEAD first: in a pipeline, git failing
# would look like a first commit.
head=$(git cat-file -p HEAD)
if [[ $# -gt 0 || "${head%%$'\n\n'*}" == *$'\nparent '* ]]; then
  "$bin" --base "${1:-HEAD^1}" --warn duplicate --warn source || failed=1
fi
exit "$failed"
