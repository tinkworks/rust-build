#!/usr/bin/env bash
# lock-rules.sh against a fake `ci-setup` and a fake binary: a binary that can't be fetched fails with an
# annotation, and either check failing fails the script after both have run. Fetching and checking the
# archive is ci-setup's own test. No network.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$tmp/repo/scripts/ci" "$tmp/repo/ci" "$tmp/bin"
cp "$here/lock-rules.sh" "$here/ci-setup.sh" "$tmp/repo/scripts/ci/"
# Says what it was asked, and fails the check named in FAKE_FAIL.
cat >"$tmp/lock-rules" <<'EOF'
#!/bin/sh
echo "ran $*"
case "$1" in stale) me=stale ;; *) me=change ;; esac
[ "$me" != "${FAKE_FAIL:-}" ]
EOF
chmod +x "$tmp/lock-rules"
cat >"$tmp/bin/ci-setup" <<'EOF'
#!/usr/bin/env bash
[[ "$1" != --version ]] || { echo "ci-setup 1.0.0"; exit 0; }
[[ "$*" == "tools path tinkworks/lock-rules" ]] || { echo "unexpected: $*" >&2; exit 2; }
[[ -z "${FAKE_FETCH_FAILS:-}" ]] || { echo "ci-setup: tools: could not download" >&2; exit 1; }
echo "$FAKE/lock-rules"
EOF
chmod +x "$tmp/bin/ci-setup"
export PATH="$tmp/bin:$PATH" FAKE="$tmp"

cd "$tmp/repo"
echo "ci-setup 1.0.0" >ci/tools.txt
git init -q .
commit() { git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q --allow-empty -m "$1"; }
commit first
check() { scripts/ci/lock-rules.sh "$@" 2>&1; }

! out=$(FAKE_FETCH_FAILS=1 check) || fail "a binary that can't be fetched must fail the job: $out"
grep -q '^::error title=lock-rules' <<<"$out" || fail "a failed fetch gave no error: $out"

out=$(check) || fail "the first commit: $out"
! grep -q -- '--base' <<<"$out" || fail "the first commit has nothing to compare with: $out"

commit second
out=$(check) || fail "both checks pass: $out"
grep -qx 'ran --base HEAD^1 --warn duplicate --warn source' <<<"$out" || fail "the change wasn't checked: $out"
# A long commit message, and git failing, must not read as a first commit.
printf 'long\n\n%s\n' "$(printf 'x%.0s' {1..200000})" >"$tmp/message"
git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q --allow-empty -F "$tmp/message"
out=$(check) || fail "a long commit message: $out"
grep -q -- '--base HEAD^1' <<<"$out" || fail "a long commit message skipped the check: $out"
! out=$(GIT_DIR=/nonexistent check) || fail "git failing must fail: $out"
out=$(check origin/main) || fail "an explicit base: $out"
grep -q -- '--base origin/main' <<<"$out" || fail "the base was ignored: $out"
! out=$(FAKE_FAIL=change check) || fail "a failed change check must fail: $out"
# strip:desktop begin
! out=$(FAKE_FAIL=stale check) || fail "a stale desktop lockfile must fail: $out"
grep -q -- '--base' <<<"$out" || fail "the second check must still run: $out"
# strip:desktop end

echo "lock-rules.test.sh: ok"
