#!/usr/bin/env bash
# repo-rules.sh against a fake `ci-setup` and a fake binary: a binary that can't be fetched fails with an
# annotation, its exit code is passed on, and the base is the commit before HEAD. Fetching and checking
# the archive is ci-setup's own test. No network.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$tmp/bin" "$tmp/repo/scripts/ci" "$tmp/repo/ci"
cp "$here/repo-rules.sh" "$here/ci-setup.sh" "$tmp/repo/scripts/ci/"
# The fake tool prints its arguments and exits with $FAKE_RC.
printf '#!/bin/sh\necho "ran $*"\nexit "${FAKE_RC:-0}"\n' >"$tmp/repo-rules"
chmod +x "$tmp/repo-rules"
# The fake ci-setup: `tools path` records PINNED_DIR and prints the fake tool, or fails.
cat >"$tmp/bin/ci-setup" <<'EOF'
#!/usr/bin/env bash
[[ "$1" != --version ]] || { echo "ci-setup 1.0.0"; exit 0; }
[[ "$*" == "tools path tinkworks/repo-rules" ]] || { echo "unexpected: $*" >&2; exit 2; }
echo "${PINNED_DIR-unset}" >>"$FAKE/pinned-dir"
[[ ! -e "$FAKE/offline" ]] || { echo "ci-setup: tools: could not download" >&2; exit 1; }
echo "$FAKE/repo-rules"
EOF
chmod +x "$tmp/bin/ci-setup"
export FAKE=$tmp PATH="$tmp/bin:$PATH"
unset REPO_RULES_DIR PINNED_DIR # a caller's shared folder must not get the fakes

cd "$tmp/repo"
echo "ci-setup 1.0.0" >ci/tools.txt
git init -q
commit() { git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q --allow-empty -m "$1"; }
commit first
check() { scripts/ci/repo-rules.sh "$@" 2>&1; }

touch "$tmp/offline"
if out=$(check); then fail "a binary that can't be fetched passed: $out"; fi
grep -q '^::error title=repo-rules' <<<"$out" || fail "a failed fetch gave no error: $out"
rm "$tmp/offline"

[[ "$(check)" == "ran check --base HEAD" ]] || fail "the first commit isn't compared with itself"
commit second
[[ "$(check)" == "ran check --base HEAD^1" ]] || fail "the default base isn't HEAD^1"
[[ "$(check origin/main)" == "ran check --base origin/main" ]] || fail "the base argument is ignored"
# Copies of the repository share one binary through REPO_RULES_DIR.
: >"$tmp/pinned-dir"
REPO_RULES_DIR=$tmp/shared check >/dev/null
[[ "$(cat "$tmp/pinned-dir")" == "$tmp/shared" ]] || fail "REPO_RULES_DIR isn't passed on as PINNED_DIR"
for want in 1 2; do
  rc=0; FAKE_RC=$want check >/dev/null || rc=$?
  [[ $rc -eq $want ]] || fail "exit code $want came back as $rc"
done
echo "repo-rules.test.sh: ok"
