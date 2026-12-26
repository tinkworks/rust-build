#!/usr/bin/env bash
# ci-setup.sh with a fake pinned-binary.sh: called from a subfolder it still finds the downloaded binary, whose
# path is relative to the root, and runs it in the caller's folder; an absolute path (PINNED_DIR) is kept;
# a failed download's exit code is passed on. No network. Run: bash scripts/ci/ci-setup.test.sh
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$tmp/bin" "$tmp/repo/scripts/ci" "$tmp/repo/ci" "$tmp/repo/sub" "$tmp/repo/target/tools"
cp "$here/ci-setup.sh" "$tmp/repo/scripts/ci/"
echo "ci-setup 1.0.0" >"$tmp/repo/ci/tools.txt"
# The binary that was "downloaded" prints its folder and arguments.
printf '#!/bin/sh\necho "$(pwd -P): $*"\n' >"$tmp/repo/target/tools/ci-setup-abc"
cat >"$tmp/repo/scripts/ci/pinned-binary.sh" <<'EOF'
#!/usr/bin/env bash
[[ -z "${FAKE_RC:-}" ]] || exit "$FAKE_RC"
echo "${PINNED_DIR:-target/tools}/ci-setup-abc"
EOF
# A ci-setup on PATH at another version is not used, and every host has a prebuilt binary.
printf '#!/bin/sh\necho "ci-setup 0.0.1"\n' >"$tmp/bin/ci-setup"
printf '#!/bin/sh\n[ "$1" = -m ] && echo x86_64 || echo Linux\n' >"$tmp/bin/uname"
chmod +x "$tmp/bin/"* "$tmp/repo/scripts/ci/"* "$tmp/repo/target/tools/ci-setup-abc"
export PATH="$tmp/bin:$PATH"
unset PINNED_DIR FAKE_RC

cd "$tmp/repo"
out=$(scripts/ci/ci-setup.sh apt a b 2>&1) || fail "from the root: $out"
[[ "$out" == "$tmp/repo: apt a b" ]] || fail "from the root: $out"

# As a job with a working-directory calls it.
cd "$tmp/repo/sub"
out=$(../scripts/ci/ci-setup.sh apt a b 2>&1) || fail "from a subfolder: $out"
[[ "$out" == "$tmp/repo/sub: apt a b" ]] || fail "from a subfolder: $out"
out=$(PINNED_DIR=$tmp/repo/target/tools ../scripts/ci/ci-setup.sh apt 2>&1) || fail "an absolute path: $out"
[[ "$out" == "$tmp/repo/sub: apt" ]] || fail "an absolute path: $out"

rc=0
FAKE_RC=3 ../scripts/ci/ci-setup.sh apt 2>/dev/null || rc=$?
[[ $rc -eq 3 ]] || fail "a failed download's exit code 3 came back as $rc"
echo "ci-setup.test.sh: ok"
