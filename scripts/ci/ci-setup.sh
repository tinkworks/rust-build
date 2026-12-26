#!/usr/bin/env bash
# Runs the pinned ci-setup binary (version in ci/tools.txt, sums in ci/tools.sha256), leaving the
# caller's working directory alone: ci-setup's subcommands act on it. Compiles nothing.
#
#   scripts/ci/ci-setup.sh <subcommand> [args...]
#
# A ci-setup already on PATH at the pinned version (the action puts one there) is used as it is;
# otherwise the binary is downloaded once into target/tools (scripts/ci/pinned-binary.sh).
#
# `ci-setup tools` reads ci/tools.txt from the current folder: run it from the repository root.
# There is no ci-setup build for Intel Macs (Darwin x86_64) or Windows, so `make tools` does not
# work there: this script stops with a message (exit 2) instead of a failed download.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
version=$(awk '$1 == "ci-setup" { print $2; exit }' "$root/ci/tools.txt")
if command -v ci-setup >/dev/null && [[ "$(ci-setup --version 2>/dev/null || true)" == "ci-setup $version" ]]; then
  exec ci-setup "$@"
fi
case "$(uname -s) $(uname -m)" in
  "Linux x86_64" | "Linux aarch64" | "Darwin arm64") ;;
  *) echo "ci-setup: no prebuilt binary for $(uname -sm); use Linux or an Apple-silicon Mac (ci/tools.txt lists the versions to install by hand)" >&2; exit 2 ;;
esac
bin=$(cd "$root" && scripts/ci/pinned-binary.sh tinkworks/ci-setup)
# The path is relative to the root (target/tools/...), and the caller can be in another folder.
[[ "$bin" == /* ]] || bin=$root/$bin
exec "$bin" "$@"
