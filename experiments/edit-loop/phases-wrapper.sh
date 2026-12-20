#!/usr/bin/env bash
# bash, not sh: cargo sets CARGO_BIN_EXE_<bin-name> and dash drops a variable whose name has a hyphen.
# RUSTC_WORKSPACE_WRAPPER that records rustc's `-Ztime-passes` for the workspace's own crates, for
# profiling only (the flag is nightly; RUSTC_BOOTSTRAP=1 lets stable 1.100 take it, and only inside
# this process, so cargo's fingerprints don't change and a warm build stays warm).
#
#   PHASE_DIR=/some/dir RUSTC_WORKSPACE_WRAPPER=$PWD/phases-wrapper.sh cargo nextest run --workspace --no-run
#
# One file per rustc invocation in $PHASE_DIR: `<crate>.<kind>.<pid>.txt`, holding the `time:` lines.
rustc=$1
shift
dir=${PHASE_DIR:?set PHASE_DIR}
mkdir -p "$dir"
name=unknown kind=lib
prev=
for a in "$@"; do
  [[ $prev == --crate-name ]] && name=$a
  [[ $prev == --crate-type ]] && kind=$a
  [ "$a" = --test ] && kind="test"
  prev=$a
done
tmp=$(mktemp "$dir/.rustc.XXXXXX")
RUSTC_BOOTSTRAP=1 "$rustc" "$@" -Ztime-passes 2>"$tmp"
status=$?
grep '^time:' "$tmp" >"$dir/$name.$kind.$$.txt"
grep -v '^time:' "$tmp" >&2
rm -f "$tmp"
exit $status
