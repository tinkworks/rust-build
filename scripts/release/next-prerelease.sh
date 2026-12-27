#!/usr/bin/env bash
# next-prerelease.sh: moves the current directory's manifests and root Cargo.lock from the pre-release they carry to
# the next one, and prints it: rc.1 -> rc.2, rc -> rc.1. `release-plan bump` leaves pre-releases to a person.
# green.sh writes the bump pull request with it, and scope.sh checks that pull request with it.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
old=$(python3 -I -c 'import tomllib; print(tomllib.load(open("Cargo.toml", "rb"))["workspace"]["package"]["version"])')
[[ "$old" == *-* ]] || { echo "next-prerelease.sh: $old isn't a pre-release" >&2; exit 2; }
last=${old##*.}
if [[ "${old#*-}" == *.* && "$last" =~ ^[0-9]+$ ]]; then new="${old%.*}.$((10#$last + 1))"; else new="$old.1"; fi
bash "$here/set-version.sh" "$new" >&2
# This repository's own crates are the packages without a `source`. An edit, since `cargo update` needs the
# registry's index.
OLD=$old NEW=$new perl -0pi -e 's/(\[\[package\]\]\nname = "[^"]+"\nversion = )"\Q$ENV{OLD}\E"\n(?!source)/$1"$ENV{NEW}"\n/g' Cargo.lock
echo "$new"
