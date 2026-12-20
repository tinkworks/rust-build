#!/usr/bin/env bash
cd "$(dirname "$0")"
for j in lint linux; do ./run_project.sh simee $j; done
python3 bench.py history mek rust --commits=10 --cmds=clippy,test-build --strategies=kept
