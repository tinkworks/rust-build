#!/usr/bin/env bash
# The whole measurement of one project and job, in the order the strategies need.
#   run_project.sh mek rust
set -uo pipefail
p=$1; j=$2
cd "$(dirname "$0")" || exit 1
python3 bench.py setup "$p"
python3 bench.py cold "$p" "$j"
python3 bench.py keep "$p" "$j"
python3 bench.py sccache-cold "$p" "$j"
python3 bench.py why "$p" "$j" archive
python3 bench.py why "$p" "$j" ucache
python3 bench.py matrix "$p" "$j" --strategies=archive,ucache,sccache,kept --edits=none,leaf-body,central-body,central-api
