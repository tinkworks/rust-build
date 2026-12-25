#!/usr/bin/env bash
# Tests for update.sh --patch: a patch whose workflows name the environment app-broker is given to a project with the
# App only when its environment lets in the branch main and nothing else. The template and the project are made up, and
# gh is a stub, so no network. Also that a long history is no trouble. Run: bash scripts/template/update.test.sh (scripts/lint.sh `scripts` does).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

failures=0
fail() {
  echo "FAIL: $*" >&2
  failures=$((failures + 1))
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/rb-test-update.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
export GIT_CONFIG_GLOBAL="$tmp/gitconfig" GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid \
  GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
git config --global init.defaultBranch main

# GitHub: answers with the JSON in $tmp/answer, through the caller's own filter, and then with the exit code in $tmp/code.
mkdir "$tmp/bin"
cat >"$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >>"$tmp/calls"
[[ $# == 4 && "$1" == api && "$3" == --jq ]] || { echo "stand-in gh: $*" >&2; exit 2; }
jq -r "$4" "$tmp/answer"
exit "$(cat "$tmp/code")"
GH
chmod +x "$tmp/bin/gh"
export tmp PATH="$tmp/bin:$PATH"

# The template: a commit that the project started from, one that changes a workflow, and one that names the environment.
template="$tmp/template"
mkdir -p "$template/scripts/template" "$template/.github/workflows"
git init -q "$template"
cp "$here/update.sh" "$here/init.py" "$template/scripts/template/"
broker=.github/workflows/app-broker.yml green=.github/workflows/green.yml
printf 'name: app-broker\njobs:\n  broker:\n    runs-on: x\n' >"$template/$broker"
printf 'name: green\njobs:\n  mark:\n    runs-on: x\n' >"$template/$green"
commit() { git -C "$template" add -A && git -C "$template" commit -qm "$1"; }
commit start
start="$(git -C "$template" rev-parse HEAD)"
echo '    timeout-minutes: 5' >>"$template/$green"
commit "a time limit"
git -C "$template" branch before
printf '    environment:\n      name: app-broker # main only\n' >>"$template/$green"
commit "the environment"

project="$tmp/project"
git clone -q "$template" "$project"
cd "$project"
git remote remove origin
git checkout -q --detach "$start"
printf 'template = "o/template"\nname = "acme"\nbin = "ac"\nrepo = "o/acme"\ncommit = "%s"\n' "$start" >.template.toml

# patch REF: the patch up to the template's REF in $out, what it says in $tmp/err and what gh was asked in $tmp/calls.
patch() {
  : >"$tmp/calls"
  code=0
  out="$(TEMPLATE_URL="$template" TEMPLATE_REF="$1" scripts/template/update.sh --patch 2>"$tmp/err")" || code=$?
}
# answer CODE [type:name...]: the environment's deployment branch policies, and how gh ends.
answer() {
  echo "$1" >"$tmp/code"
  shift
  jq -n '{branch_policies: [$ARGS.positional[] | split(":") | {type: .[0], name: .[1]}]}' --args "$@" >"$tmp/answer"
}
given() { # given WHAT LINE: there is a patch, with this line
  if [[ $code != 0 ]] || ! grep -qxF -- "$2" <<<"$out"; then fail "$1: no patch with '$2': exit $code, $out $(cat "$tmp/err")"; fi
}
refused() { # refused WHAT: no patch, and why
  patch main
  [[ $code == 1 && -z "$out" ]] || fail "$1: exit $code, $out"
  grep -q '^update: no patch: .* o/acme has none that only the branch main can use$' "$tmp/err" || fail "$1: says $(cat "$tmp/err")"
}

answer 0 branch:main
patch main
given "for main only" "+      name: app-broker # main only"
[[ "$(cut -d' ' -f1,2 "$tmp/calls")" == "api repos/o/acme/environments/app-broker/deployment-branch-policies" ]] ||
  fail "for main only: asked $(cat "$tmp/calls")"

answer 0
refused "an environment without a rule"
answer 0 branch:main branch:dev
refused "another branch too"
answer 0 branch:dev
refused "another branch"
answer 0 tag:main
refused "a tag"
answer 1
refused "no such environment, or gh can't read it"
answer 1 branch:main
refused "gh fails after an answer"

# Nothing to ask: the patch doesn't name the environment, or the project doesn't have the App.
answer 1
patch before
given "without the environment" "+    timeout-minutes: 5"
[[ ! -s "$tmp/calls" ]] || fail "without the environment: asked $(cat "$tmp/calls")"
rm "$broker"
patch main
given "without the App" "+      name: app-broker # main only"
[[ ! -s "$tmp/calls" ]] || fail "without the App: asked $(cat "$tmp/calls")"

# With color.ui=always no line of the diff starts with `+`, so the environment wasn't seen and nothing was asked.
git checkout -q -- "$broker"
git config --global color.ui always
answer 0
refused "with color.ui=always"
answer 0 branch:main
patch main
given "with color.ui=always, for main only" "+      name: app-broker # main only"
git config --global --unset color.ui

# The commit to start from is the newest one, and the history is longer than a pipe holds.
for ((i = 1; i <= 2000; i++)); do
  printf 'commit refs/heads/long\nmark :%d\ncommitter t <t@example.invalid> %d +0000\ndata 0\n' "$i" "$i"
  ((i == 1)) || printf 'from :%d\n' "$((i - 1))"
  printf 'M 100644 inline n\ndata %d\n%s\n' "${#i}" "$i"
done | git -C "$template" fast-import --quiet
sed "s/^commit = .*/tree = \"$(git -C "$template" rev-parse 'long^{tree}')\"/" .template.toml >"$tmp/toml"
mv "$tmp/toml" .template.toml
patch long
[[ $code == 0 ]] || fail "a long history: exit $code, says '$(cat "$tmp/err")'"
grep -qx "commit = \"$(git -C "$template" rev-parse long)\"" .template.toml || fail "a long history: $(cat .template.toml)"

[[ $failures == 0 ]] || exit 1
echo "update.test.sh: ok"
