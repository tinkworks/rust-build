#!/usr/bin/env bash
# The rules `unsafe` and `links` of repo-rules.toml, run by the pinned repo-rules on a scratch
# repository: each rule is cut out of the real file, so this tests the configuration (the pattern,
# the files it reads, the boundary lints), and plants one violation at a time. The binary is
# downloaded once (scripts/ci/pinned-binary.sh; REPO_RULES_DIR keeps it elsewhere).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

bin=$(cd "$here/.." && PINNED_DIR=${REPO_RULES_DIR:-} scripts/ci/pinned-binary.sh tinkworks/repo-rules)
[[ "$bin" == /* ]] || bin=$(cd "$here/.." && pwd)/$bin
rules=$here/../repo-rules.toml

# rule <id> <allow>: the rule from the real file, with its `allow` list replaced.
rule() {
  awk -v id="$1" -v allow="$2" '
    /^\[\[/ { if (keep) printf "%s", block; block = ""; keep = 0; skip = 0 }
    skip { if ($0 == "]") skip = 0; next }
    $0 ~ "^id = \"" id "\"$" { keep = 1 }
    /^allow = \[$/ && keep { if (allow != "") { skip = 1; block = block allow "\n"; next } }
    { block = block $0 "\n" }
    END { if (keep) printf "%s", block }
  ' "$rules"
}
[[ -n "$(rule unsafe '')" && -n "$(rule links '')" ]] || fail "repo-rules.toml has no rule \`unsafe\` or \`links\`"

only=(--rule unsafe --rule links)
repo=$tmp/repo
mkdir -p "$repo"
cd "$repo"
git init -q
manifest() {
  mkdir -p crates/edge/src
  cat >crates/edge/Cargo.toml <<'TOML'
[lints.rust]
unsafe_op_in_unsafe_fn = "deny"

[lints.clippy]
undocumented_unsafe_blocks = "forbid"
multiple_unsafe_ops_per_block = { level = "deny", priority = 1 }
TOML
}
code() { printf '#![expect(unsafe_code)]\n%s\n' "$1" >crates/edge/src/lib.rs; }
allow() {
  local out=$1 list=$2
  { rule unsafe "allow = [$list]"; echo; rule links ''; } >"$out"
}
edge='{ files = "crates/edge/**", why = "test" }'
run() { git add -A; "$bin" check "${only[@]}" 2>&1; }
ok() {
  local out
  out=$(run) || fail "$1: failed: $out"
}
# bad <name> <text the output must have>
bad() {
  local out
  if out=$(run); then fail "$1: passed, expected: $2"; fi
  grep -qF -- "$2" <<<"$out" || fail "$1: expected: $2; got: $out"
}
reset() {
  git rm -rqf --cached . 2>/dev/null || true
  find . -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
  manifest
  printf '# Readme\n' >README.md
  code 'fn f() { unsafe { g() } }'
  allow repo-rules.toml "$edge"
}

reset
ok "a crate with every lint"

# The boundary lints: each one missing, at the wrong level, in a table rustc never sees, or below
# the priority of a lint group.
for lint in rust::unsafe_op_in_unsafe_fn clippy::undocumented_unsafe_blocks clippy::multiple_unsafe_ops_per_block; do
  name=${lint#*::}
  reset
  grep -v "^$name" crates/edge/Cargo.toml >without
  mv without crates/edge/Cargo.toml
  bad "no $name" "must set $name"
  printf '\n[package.metadata]\n%s = "deny"\n' "$name" >>crates/edge/Cargo.toml
  bad "$name in metadata" "must set $name"
  reset
  sed -i.bak "s/^$name = .*/$name = \"warn\"/" crates/edge/Cargo.toml
  bad "$name = warn" "must set $name"
done
reset
sed -i.bak 's/priority = 1/priority = -1/' crates/edge/Cargo.toml
bad "a priority a lint group overrides" "must set multiple_unsafe_ops_per_block"
printf '[lints]\nworkspace = true\n' >crates/edge/Cargo.toml
bad "workspace lints" "must set undocumented_unsafe_blocks"
reset
printf '[package]\nname = "edge"\n' >crates/edge/Cargo.toml
bad "no lints" "must set"

# The list: a crate that is gone, wider than a crate, or part of one.
reset
code ''
bad "an opt-out alone" "uses no \`unsafe\`"
code 'fn f() {}'
bad "no unsafe at all" "uses no \`unsafe\`"
reset
for files in 'crates/gone/**' 'crates/*/**' 'crates/edge/src/**' 'crates/edge/lib.rs' '**'; do
  allow repo-rules.toml "$edge, { files = \"$files\", why = \"test\" }"
  bad "allow $files" "$files"
done

# No boundary crate: the empty list the strip of the example leaves, or none at all.
reset
rm -rf crates
mkdir -p crates/safe/src
echo 'fn f() {}' >crates/safe/src/lib.rs
allow repo-rules.toml ''
ok "an empty allow list"
{ rule unsafe 'allow = []'; echo; rule links ''; } | awk '$0 == "allow = []" { next } { print }' >repo-rules.toml
ok "no allow list"
rm -rf crates

# Outside the list: a block, a function, an attribute, a manifest opt-out, in a crate that is not listed.
reset
mkdir -p crates/other/src
for text in 'fn f() { unsafe { g() } }' 'unsafe fn f() {}' '#![allow(unsafe_code)]' 'unsafe impl Send for T {}'; do
  printf '%s\n' "$text" >crates/other/src/lib.rs
  bad "outside: $text" "crates/other/src/lib.rs:1"
done
rm crates/other/src/lib.rs
printf '[lints.rust]\nunsafe_code = "allow"\n' >crates/other/Cargo.toml
bad "opt-out outside" "crates/other/Cargo.toml:2"
printf '[lints.rust]\nunsafe_code = "forbid"\n' >crates/other/Cargo.toml
ok "forbid outside"
rm -rf crates/other

# The rule must read Rust and manifests, and match the opt-out, or a crate could slip in unseen.
reset
for cut in 's|, "\*\*/Cargo.toml"||' 's/|\\bunsafe_code\\b//'; do
  { rule unsafe "allow = [$edge]" | sed "$cut"; echo; rule links ''; } >repo-rules.toml
  cmp -s repo-rules.toml <(allow /dev/stdout "$edge") && fail "the cut $cut changed nothing"
  if run >/dev/null; then fail "a rule weakened by $cut passed"; fi
done

# Markdown links: the file, the anchor, a fragment of the changelog, and what is not read.
reset
rm -rf crates
rule links '' >repo-rules.toml
only=(--rule links)
mkdir -p docs changelog.d
cat >docs/guide.md <<'MD'
# Guide

## Build loop

## Build loop

<a id="row-b1"></a>

## Setup (`docs/`)

Usage notes
-----------

# C#

## Closed ##
MD
cat >README.md <<'MD'
# Readme

Good: [guide](docs/guide.md), [anchor](docs/guide.md#build-loop), [second](docs/guide.md#build-loop-1),
[explicit](docs/guide.md#row-b1), [dir](docs/), [self](#readme), [root](/docs/guide.md),
[code](docs/guide.md#setup-docs) [setext](docs/guide.md#usage-notes) [sharp](docs/guide.md#c) [closed](docs/guide.md#closed),
[site](https://example.com/missing), ![img](docs/guide.md "title"), `[code](missing.md)`.

```
[fenced](missing.md)
```

[ref]: docs/guide.md#build-loop
Bad: [file](docs/missing.md) and [anchor](docs/guide.md#nope).
MD
printf -- '- Docs: [guide](docs/guide.md).\n' >changelog.d/x.added.md
printf -- '[up](../README.md)\n' >changelog.d/README.md
out=$(run) && fail "broken links passed"
[[ "$(grep -c '\[links\]' <<<"$out")" == 2 ]] || fail "expected two broken links: $out"
grep -qF 'README.md:13: [links] docs/missing.md: no such file' <<<"$out" || fail "the missing file: $out"
grep -qF 'README.md:13: [links] docs/guide.md#nope: no heading #nope in docs/guide.md' <<<"$out" || fail "the missing heading: $out"
sed -i.bak '/^Bad:/d' README.md
ok "good links, a fragment from the root and the changelog README from its directory"

echo "repo-rules-config.test.sh: ok"
