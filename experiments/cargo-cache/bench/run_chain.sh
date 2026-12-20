#!/usr/bin/env bash
cd "$(dirname "$0")"
while kill -0 "$1" 2>/dev/null; do sleep 10; done
./run_extras.sh mek rust bump:rustls=0.23.49,bump:libc=0.2.192
python3 bench.py history mek rust --commits=10 --cmds=clippy,test-build
for j in lint linux; do ./run_project.sh simee $j; done
