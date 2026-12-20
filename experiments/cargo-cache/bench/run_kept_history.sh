#!/usr/bin/env bash
cd "$(dirname "$0")"
while kill -0 "$1" 2>/dev/null; do sleep 10; done
python3 bench.py history mek rust --commits=10 --cmds=clippy,test-build --strategies=kept
