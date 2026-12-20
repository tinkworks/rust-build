#!/usr/bin/env bash
cd "$(dirname "$0")"
python3 bench.py cold mek rust
python3 bench.py why mek rust ucache
python3 bench.py matrix mek rust --strategies=ucache --edits=none,leaf-body,central-body,central-api,bump:rustls=0.23.49,bump:libc=0.2.192
python3 bench.py restore-times mek rust
python3 bench.py history mek rust --commits=10 --cmds=clippy,test-build --strategies=ucache
rm -f results/simee-lint.jsonl
for j in lint linux; do ./run_project.sh simee $j; done
python3 bench.py history mek rust --commits=10 --cmds=clippy,test-build --strategies=kept
