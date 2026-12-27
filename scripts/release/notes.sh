#!/usr/bin/env bash
# notes.sh <tag> [<commit>]: release notes = why it is behind main (if $OVERRIDE says) + CHANGELOG section (if
# any; the release job writes it first, green.sh fold) + commits since the previous tag + the merges after it up
# to $TIP, which it leaves out + install/verify instructions. <commit> defaults to <tag>.
set -euo pipefail
tag="$1" version="${1#v}" rev="${2:-$1}" repo="${GITHUB_REPOSITORY:-tinkworks/rust-build}"
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
root=$(cd "$here/../.." && pwd)
# RELEASE_PLAN: a release-plan binary to use instead of the pinned one (tests).
plan=${RELEASE_PLAN:-$("$root/scripts/ci/pinned-binary.sh" tinkworks/release-plan)}
prev="$(git describe --tags --abbrev=0 --match 'v*' "${rev}^" 2>/dev/null || true)"
url="https://github.com/${repo}/releases/download/${tag}"
section="$("$plan" changelog section "$version")"
[[ -z "${OVERRIDE:-}" ]] || printf 'Released from a commit further behind main than usual: %s\n\n' "$OVERRIDE"
[[ -n "$section" ]] && printf '%s\n\n' "$section"
echo "## Changes${prev:+ since $prev}"
echo
git log --no-merges --format='- %s (%h)' "${prev:+$prev..}$rev"
if [[ -n "${TIP:-}" && "$(git rev-parse "$TIP")" != "$(git rev-parse "$rev^{commit}")" ]]; then
  printf '\n## Not in this release\n\nMerged after it, and not yet green on main when it was made:\n\n'
  git log --first-parent --format='- %s (%h)' "$rev..$TIP"
fi
cat <<NOTES

## Install

\`\`\`sh
brew install tinkworks/tap/rust-build                  # macOS / Linux (stable releases)
docker pull ghcr.io/${repo}:${version}
curl -LO ${url}/rb-${version}-x86_64-unknown-linux-gnu.tar.gz   # or -musl, aarch64-*, *-apple-darwin, .zip on Windows
\`\`\`

## Verify

\`\`\`sh
curl -LO ${url}/SHA256SUMS && sha256sum -c --ignore-missing SHA256SUMS
gh attestation verify rb-${version}-x86_64-unknown-linux-gnu.tar.gz -R ${repo}
gh attestation verify oci://ghcr.io/${repo}:${version} -R ${repo}
\`\`\`

The desktop app (\`rb-desktop-*\`) is ad-hoc signed on macOS: after unzipping, run
\`xattr -dr com.apple.quarantine rust-build.app\`. On Linux it needs \`libxkbcommon-x11-0\`,
\`libwayland-client0\` and a Vulkan driver. musl builds are static but use musl's slower allocator, and \`brew install\` on Linux installs one:
for \`loadgen\` and \`serve\` under load, download the gnu archive.
NOTES
