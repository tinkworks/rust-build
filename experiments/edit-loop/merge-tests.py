#!/usr/bin/env python3
"""Merge each crate's integration tests (tests/*.rs) into one binary: tests/it/main.rs.

    merge-tests.py WORKSPACE [CRATE_DIR ...]      # default: every crate with two or more tests/*.rs

Each tests/NAME.rs moves to tests/it/NAME.rs (git mv) and tests/it/main.rs gets `mod NAME;`. Cargo
then finds one test target, `it`, in place of one per file. A scratch measurement, not a refactor:
files that declare `mod x;` of their own, or read a file relative to themselves, will need hand
edits, so the script lists them and the build tells which break. Undo with `git checkout . && git clean -fd`.
"""
import os
import re
import subprocess
import sys


def merge(crate):
    tests = os.path.join(crate, "tests")
    files = sorted(f for f in os.listdir(tests) if f.endswith(".rs") and f != "main.rs")
    if len(files) < 2:
        return None
    os.makedirs(os.path.join(tests, "it"), exist_ok=True)
    mods = []
    notes = []
    for f in files:
        name = f[:-3]
        src = os.path.join(tests, f)
        text = open(src).read()
        if re.search(r"^\s*mod\s+\w+\s*;", text, re.M):
            notes.append(f"{f}: declares a `mod x;` of its own")
        if re.search(r"include_(str|bytes)!\(\s*\"\.", text):
            notes.append(f"{f}: include_str!/include_bytes! with a relative path")
        subprocess.run(["git", "mv", src, os.path.join(tests, "it", f)], check=True)
        mods.append(name)
    with open(os.path.join(tests, "it", "main.rs"), "w") as out:
        for m in mods:
            out.write(f"mod {m};\n")
    return mods, notes


def main(ws, *crates):
    os.chdir(ws)
    if not crates:
        crates = []
        for base in ("crates", "apps"):
            for d in sorted(os.listdir(base)):
                if os.path.isdir(os.path.join(base, d, "tests")):
                    crates.append(os.path.join(base, d))
    for crate in crates:
        got = merge(crate)
        if got:
            print(f"{crate}: {len(got[0])} -> 1")
            for n in got[1]:
                print("   note:", n)


if __name__ == "__main__":
    main(*sys.argv[1:])
