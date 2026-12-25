#!/usr/bin/env bash
# Main's CI broke at a merge: run all of CI at the commit before it, so the newest commit known to
# pass is as close to the break as it can be (#299). docs/ci.md, "The newest green commit".
#
#   scripts/ci/newest-green.sh <report.md>
#
# The report is `ci-verdict explain`'s; its last line names the first failing merge:
#   <!-- explain-red verdict: CI culprit <sha> -->
# Any other verdict (flaky, something outside the repository) or workflow has no such commit: nothing
# to do. Nor when CI already passed at the commit, or was dispatched there: every red run until the
# fix is explained, with the same merge.
#
# Env: GH_REPO, GH_TOKEN (Actions read; Contents write for the dispatch, scripts/ci/dispatch.sh).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
[[ $# == 1 ]] || { sed -n '2,/^set /p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
api="repos/$GH_REPO"

marker=$(sed -nE 's/^<!-- explain-red verdict: (.*) -->$/\1/p' "$1" | tail -n 1)
if [[ ! "$marker" =~ ^CI\ culprit\ ([0-9a-f]{40})$ ]]; then
  echo "newest-green: no merge broke CI (${marker:-no verdict}), so nothing to run."
  exit 0
fi
culprit=${BASH_REMATCH[1]}

# The report comes from a job that ran the repository's code: take only a commit that is on main.
on_main=$(gh api "$api/compare/$culprit...main" --jq .status)
if [[ "$on_main" != ahead && "$on_main" != identical ]]; then
  echo "::error title=newest-green::$culprit isn't on main ($on_main)"
  exit 1
fi
parent=$(gh api "$api/commits/$culprit" --jq '.parents[0].sha // ""')
if [[ -z "$parent" ]]; then
  echo "newest-green: ${culprit:0:9} is the first commit, so none is before it."
  exit 0
fi

# A push or scheduled run of the commit itself; a pull request's run tested a merge, not the commit.
passed=$(gh api "$api/actions/workflows/ci.yml/runs?branch=main&head_sha=$parent&status=success&per_page=100" \
  --jq '[.workflow_runs[] | select(.event == "push" or .event == "schedule")][0].html_url // ""')
if [[ -n "$passed" ]]; then
  echo "newest-green: CI already passed at ${parent:0:9}, before ${culprit:0:9}: $passed"
  exit 0
fi
# A dispatched run's head is main's, so its title names the commit (ci-dispatch.yml's run-name).
title="CI all at $parent"
asked=$(gh api "$api/actions/workflows/ci-dispatch.yml/runs?per_page=100" |
  jq -r --arg title "$title" '[.workflow_runs[] | select(.display_title == $title and .conclusion != "cancelled")][0].html_url // ""')
if [[ -n "$asked" ]]; then
  echo "newest-green: CI was already dispatched at ${parent:0:9}, before ${culprit:0:9}: $asked"
  exit 0
fi
"$here/dispatch.sh" ci all "$parent"
echo "newest-green: running all of CI at ${parent:0:9}, the commit before ${culprit:0:9}."
