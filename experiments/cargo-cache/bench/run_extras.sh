#!/usr/bin/env bash
# What comes after the main matrix of a project: restore times, why a full archive rebuilds, dependency bumps, 10 commits.
set -uo pipefail
cd "$(dirname "$0")" || exit 1
p=$1; j=$2; shift 2
python3 bench.py restore-times "$p" "$j"
python3 bench.py why "$p" "$j" archive-full
python3 bench.py matrix "$p" "$j" --strategies=archive,ucache,sccache,kept "--edits=$*"
