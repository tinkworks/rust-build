#!/usr/bin/env bash
# plan.sh with a stand-in for release-plan: each event gets its mode, which
# decides the fields plan.sh adds, and a failure prints no mode. What release-plan decides is
# tested in its own repository.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$tmp/repo/scripts/release" "$tmp/repo/scripts/ci"
cp "$here/plan.sh" "$tmp/repo/scripts/release/"
printf '#!/bin/sh\n[ "$*" = tinkworks/release-plan ] && echo "%s/release-plan"\n' "$tmp" >"$tmp/repo/scripts/ci/pinned-binary.sh"
# Records its arguments, one call per line. FAKE_CHECK and FAKE_RC are its exit codes.
cat >"$tmp/release-plan" <<'FAKE'
#!/bin/sh
echo "$*" >>"$FAKE/calls"
if [ "$1" = check ]; then [ "${FAKE_CHECK:-0}" = 0 ] || echo "release-plan: no" >&2; exit "${FAKE_CHECK:-0}"; fi
[ "${FAKE_RC:-0}" = 0 ] || { echo "release-plan: can't decide" >&2; exit "$FAKE_RC"; }
printf 'mode=%s\nwhy=because\nversion=%s\ntag=v1.2.0\nprerelease=false\n' "$FAKE_MODE" "${FAKE_VERSION:-1.2.0}"
FAKE
chmod +x "$tmp/release-plan" "$tmp/repo/scripts/ci/pinned-binary.sh"
export FAKE=$tmp FAKE_MODE=dry-run
cd "$tmp/repo"
git init -q
git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q --allow-empty -m first
sha=$(git rev-parse HEAD)

# run VAR=value...: plan.sh's stdout, with only these set; its calls are in $tmp/calls.
run() {
  : >"$tmp/calls"
  env -u EVENT -u VERSION "$@" bash scripts/release/plan.sh 2>"$tmp/err"
}
run EVENT=pull_request >/dev/null || fail "$(cat "$tmp/err")"
[[ "$(tail -n1 "$tmp/calls")" == manual ]] || fail "a pull request asked $(tail -n1 "$tmp/calls")"
grep -qx 'check desktop/Cargo.toml' "$tmp/calls" || fail "desktop's version isn't checked" # strip:desktop

has() { grep -qxF -- "$2" <<<"$1" || fail "no $2 in: $1"; }
out=$(run EVENT=workflow_dispatch VERSION=1.2.0)
for line in mode=release version=1.2.0 tag=v1.2.0 prerelease=false label=1.2.0 publish=true retention=30 "sha=$sha" \
  "epoch=$(git log -1 --format=%ct)"; do
  has "$out" "$line"
done
has "$(run EVENT=workflow_dispatch VERSION=1.2.0-rc.1)" prerelease=true
out=$(run EVENT=pull_request FAKE_MODE=dry-run)
has "$out" why=because
has "$out" publish=false
has "$out" retention=14
grep -qE "^label=1\.2\.0-dev\.[0-9]{8}\.${sha:0:7}$" <<<"$out" || fail "not a dev label: $out"

refused() {
  if out=$(run "$@"); then fail "$*: passed"; fi
  [[ -z "$out" ]] || fail "$*: printed $out"
}
# The run's page shows why, and the advice only when the versions disagree.
says() { grep -qF -- "$1" "$tmp/err" || fail "no $1 in: $(cat "$tmp/err")"; }
refused EVENT=pull_request FAKE_RC=2
says "::error::release-plan: can't decide"
refused EVENT=workflow_dispatch VERSION=1.2.0 FAKE_CHECK=1
says "set-version.sh"
refused EVENT=pull_request FAKE_CHECK=2
says "::error::release-plan: no"
! grep -q set-version.sh "$tmp/err" || fail "a missing manifest isn't fixed by set-version.sh"
refused EVENT=workflow_dispatch VERSION=1.2.0+b
refused EVENT=workflow_dispatch # no VERSION
refused EVENT=push              # merging or tagging releases nothing
echo "plan.test.sh: ok"
