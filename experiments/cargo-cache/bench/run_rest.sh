#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")"
python3 bench.py why mek rust archive
python3 bench.py matrix mek rust --strategies=archive,ucache,sccache,kept --edits=leaf-body,central-body,central-api
for j in lint linux; do ./run_project.sh simee $j; done
