#!/usr/bin/env bash
# What a "skip the dependent" wrapper would run into on stable: rustc records the SVH (crate hash)
# of every crate it was built against, and refuses to mix versions (E0460).
#
#   svh-probe.sh            uses `rustc` on PATH; prints one line per step
#
# Steps: build a (lib), b (lib using a), c (bin using a and b). Then edit only a function body in a
# (its public interface is the same), rebuild a alone, and link c against the new a and the OLD b,
# which is what skipping b's rebuild would do. Then the same with a comment edit, and with a
# rebuild of unchanged source.
set -euo pipefail
d=$(mktemp -d "${TMPDIR:-/tmp}/rb-test-svh.XXXXXX")
trap 'rm -rf "$d"' EXIT
cd "$d"
mkdir deps
src_a() { printf 'pub fn f() -> u32 { %s }\n%s' "$1" "${2:-}"; }
rc() { rustc --edition 2024 -C metadata=probe "$@"; }
src_a 1 >a.rs
echo 'pub fn g() -> u32 { a::f() + 1 }' >b.rs
echo 'fn main() { println!("{}", b::g() + a::f()); }' >c.rs
rc --crate-type rlib --crate-name a a.rs --out-dir deps
rc --crate-type rlib --crate-name b b.rs --out-dir deps --extern a=deps/liba.rlib -L deps
check() { # label, a-source
  rc --crate-type rlib --crate-name a a.rs --out-dir deps   # overwrites a: cargo's file name is the same
  if rc --crate-type bin --crate-name c c.rs -o c.bin --extern a=deps/liba.rlib --extern b=deps/libb.rlib -L deps 2>err.txt; then
    echo "$1: c links against the new a and the old b: OK ($(./c.bin))"
  else
    echo "$1: c refuses: $(grep -m1 '^error' err.txt)"
  fi
}
cp a.rs a.orig
check "rebuild, same source      "
src_a 2 >a.rs
check "body edit (f returns 2)    "
cp a.orig a.rs; echo '// a comment' >>a.rs
check "comment appended           "
