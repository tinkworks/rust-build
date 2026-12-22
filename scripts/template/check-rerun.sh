#!/usr/bin/env bash
# A release that is run again, and builds its archives again, changes nothing people download, and the tap
# gets the checksums of what they download. Runs release.yml's jobs `release`, `attest-sbom`, `formula`
# and `homebrew` on made-up archives, with a stand-in for GitHub (releases, attestations, artifacts) in a
# folder and a tap that is a local one. Only the pinned release-plan is fetched, once. check.sh runs this.
#
#   scripts/template/check-rerun.sh [folder]     folder: another checkout with a release.yml like this one's
#
# It checks the files as they are in the folder, committed or not. Needs ruby, as the release does.
set -euo pipefail

root=$(cd "${1:-$(dirname "$0")/../..}" && pwd)
export PINNED_DIR="${PINNED_DIR:-$root/target/tools}"
work=$(mktemp -d "${TMPDIR:-/tmp}/template-rerun.XXXXXX")
trap 'rm -rf "${work:?}"' EXIT
export GIT_CONFIG_GLOBAL="$work/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name template-check
git config --global user.email template-check@example.invalid
git config --global init.defaultBranch main
git config --global maintenance.auto false
git config --global gc.auto 0

die() { echo "check-rerun: $case: $*" >&2; [[ ! -f "$work/log" ]] || sed 's/^/  | /' "$work/log" >&2; exit 1; }
sum() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }
case=setup

# Stand-ins. GitHub's side is in $hub: release/{state,files}, attested ("sha256 predicate commit" lines), artifacts/.
mkdir "$work/bin"
command -v sha256sum >/dev/null || printf '#!/bin/sh\nexec shasum -a 256 "$@"\n' >"$work/bin/sha256sum"
cat >"$work/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
sum() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }
rel="$hub/release" what="$1 $2"
no() { echo "$*" >&2; exit 1; }
echo "$*" >>"$hub/calls"
shift 2
case "$what" in
  "api --paginate")
    # The list of releases, drafts too: `true` or `false` for each of this tag.
    [[ "$1" == "repos/"*"/releases?per_page=100" && "$2 $3" == "--jq "*"env.TAG) | .draft" ]] || no "stand-in gh: api $*"
    [[ ! -e "$hub/down" ]] || no "gh: Bad Gateway (HTTP 502)"
    [[ -e "$rel/state" ]] || exit 0
    if [[ "$(cat "$rel/state")" == draft ]]; then echo true; else echo false; fi
    if [[ -e "$hub/two" ]]; then echo true; fi
    # Another run publishes right after the first look.
    if [[ -e "$hub/race" ]]; then echo published >"$rel/state"; fi
    ;;
  "release create" | "release upload")
    if [[ "$what" == *create ]]; then
      [[ ! -e "$rel/state" && "$*" == *--draft* ]] || no "stand-in gh: a second release, or not a draft"
      mkdir -p "$rel/files" && echo draft >"$rel/state"
    fi
    for arg in "$@"; do if [[ "$arg" == dist/* ]]; then cp "$arg" "$rel/files/"; fi; done
    ;;
  "release edit") [[ "$*" == *--draft=false* ]] && echo published >"$rel/state" ;;
  "release download")
    [[ "$2" == --dir && $# == 3 ]] || no "stand-in gh: release download $*"
    mkdir -p "$3" && cp "$rel/files/"* "$3/"
    ;;
  "attestation verify")
    commit=
    if [[ $# != 3 ]]; then
      [[ "$4" == --source-digest && "$6 $7" == "--signer-workflow $GH_REPO/.github/workflows/release.yml" ]] || no "stand-in gh: $what $*"
      commit=$5
    fi
    grep -q "^$(sum "$1" | cut -d' ' -f1) provenance $commit" "$hub/attested" || no "no attestation for $1"
    ;;
  "api repos/"*) echo "$SHA" ;;
  *) no "stand-in gh: $what $*" ;;
esac
GH
chmod +x "$work"/bin/*
export PATH="$work/bin:$PATH"

# job NAME [KEY=VALUE...]: the steps of a job of release.yml, in a new checkout, as GitHub runs them: each
# `if`, `env` and output counts. KEY=VALUE is the matrix. An expression or action it doesn't know fails.
cat >"$work/job.rb" <<'RUBY'
require "yaml"
require "fileutils"
work, hub, name, *matrix = ARGV
flow = YAML.load_file("#{work}/project/.github/workflows/release.yml")
job = flow.fetch("jobs").fetch(name)
temp = "#{work}/temp"
known = {
  "github.token" => "github", "github.repository" => ENV.fetch("GITHUB_REPOSITORY"),
  "secrets.HOMEBREW_TAP_TOKEN" => "tap", "runner.temp" => temp,
  "fromJSON(needs.verify.outputs.retention)" => "7",
  "needs.verify.outputs.tag" => "v1.2.3", "needs.verify.outputs.version" => "1.2.3",
  "needs.verify.outputs.sha" => `git rev-parse HEAD`.chomp, "needs.verify.outputs.prerelease" => "false",
}
matrix.each { |kv| k, v = kv.split("=", 2); known["matrix.#{k}"] = v }
outputs = {}
value = lambda do |expr|
  expr = expr.strip
  if (m = expr.match(/\Asteps\.([\w-]+)\.outputs\.([\w-]+)\z/))
    outputs.fetch(m[1], {}).fetch(m[2], "")
  else
    known.fetch(expr) { abort "job #{name}: an expression this check doesn't know: #{expr}" }
  end
end
fill = ->(text) { text.to_s.gsub(/\$\{\{(.*?)\}\}/) { value.($1) } }
env = (flow["env"] || {}).merge(job["env"] || {}).transform_values(&fill)
added = "#{temp}/env"
File.write(added, "")

job.fetch("steps").each_with_index do |step, i|
  if step["if"]
    m = step["if"].match(/\A(\S+) (==|!=) '([^']*)'\z/) or abort "job #{name}: an `if` this check doesn't know: #{step["if"]}"
    next unless (value.(m[1]) == m[3]) == (m[2] == "==")
  end
  with = (step["with"] || {}).transform_values(&fill)
  case step["uses"].to_s[/\A[^@]*/]
  when "actions/checkout" then next
  when "actions/download-artifact"
    from = "#{hub}/artifacts/#{with.fetch("name")}"
    abort "no artifact #{with["name"]}" unless File.directory?(from)
    FileUtils.mkdir_p(with.fetch("path"))
    FileUtils.cp_r("#{from}/.", with["path"])
  when "actions/upload-artifact"
    to = "#{hub}/artifacts/#{with.fetch("name")}"
    abort "the artifact #{with["name"]} exists" if File.exist?(to) && with["overwrite"] != "true"
    FileUtils.rm_rf(to)
    FileUtils.cp_r(with.fetch("path").chomp("/"), to)
  when "actions/attest"
    kind = with["sbom-path"] ? "sbom" : "provenance"
    sums = with["subject-checksums"] ? File.read(with["subject-checksums"]) : IO.popen(["sha256sum", with.fetch("subject-path")], &:read)
    abort "no subject" if sums.empty?
    abort "no SBOM" if with["sbom-path"] && !File.file?(with["sbom-path"])
    File.open("#{hub}/attested", "a") { |f| sums.each_line { |l| f.puts "#{l.split.first} #{kind} #{known["needs.verify.outputs.sha"]}" } }
  when ""
    out = "#{temp}/output"
    File.write(out, "")
    File.write("#{temp}/step.sh", step.fetch("run"))
    more = File.readlines(added, chomp: true).to_h { |l| l.split("=", 2) }
    vars = env.merge(more, (step["env"] || {}).transform_values(&fill),
      "RUNNER_TEMP" => temp, "GITHUB_OUTPUT" => out, "GITHUB_ENV" => added, "GITHUB_STEP_SUMMARY" => "#{temp}/summary")
    system(vars, "bash", "-e", "#{temp}/step.sh") or abort "job #{name}: the step `#{step["name"] || i}` failed"
    outputs[step["id"]] = File.readlines(out, chomp: true).to_h { |l| l.split("=", 2) } if step["id"]
  else abort "job #{name}: an action this check doesn't know: #{step["uses"]}"
  end
end
RUBY
job() {
  rm -rf "$work/checkout" "$work/temp"
  git clone -q "$work/project" "$work/checkout" && mkdir "$work/temp"
  (cd "$work/checkout" && ruby "$work/job.rb" "$work" "$hub" "$@") >"$work/log" 2>&1
}
must() { job "$@" || die "the job $1 failed"; }
fails() { if job "$@"; then die "the job $1 passed"; fi; }

export GITHUB_REPOSITORY=example/acme
mkdir "$work/project"
(cd "$root" && git ls-files -z --cached --others --exclude-standard -- .github scripts ci CHANGELOG.md changelog.d Cargo.toml |
  xargs -0 tar -cf - ) | tar -xf - -C "$work/project"
cd "$work/project"
git init -q && git add -A && git commit -qm project
flow=.github/workflows/release.yml
bin=$(sed -n 's/.* --binary \([^ ]*\) .*/\1/p' "$flow" | sort -u)
[[ "$bin" =~ ^[a-z0-9-]+$ ]] || die "can't read the binary's name in release.yml: '$bin'"
# Every address of a tap leads to the local one.
owners=$(sed -n 's|.*https://github.com/\(.*\)/homebrew-tap.git.*|\1|p' "$flow" | sort -u)
[[ "$owners" =~ ^[A-Za-z0-9-]+$ ]] || die "can't read the tap's owner in release.yml: '$owners'"
git config --global "url.file://$work/tap.git.insteadOf" "https://github.com/$owners/homebrew-tap.git"

# A GitHub with no release, and a tap with only a check.
fresh() {
  case=$1
  rm -rf "$work/log" "$work/tap" "$work/tap.git" "$work/hub"
  export hub="$work/hub"
  mkdir -p "$hub/artifacts" "$work/tap/scripts" "$work/tap/Formula"
  : >"$hub/attested"
  echo ':' >"$work/tap/scripts/check.sh"
  : >"$work/tap/Formula/.keep"
  (cd "$work/tap" && git init -q && git add -A && git commit -qm tap)
  git clone -q --bare "$work/tap" "$work/tap.git"
}
# What the jobs before `release` leave: archives with $1 in the binary, so another $1 has other checksums.
build() {
  local dir="$hub/artifacts/release-dist" stage="$work/stage" target name
  rm -rf "$dir" "$stage" && mkdir -p "$dir"
  for target in {aarch64,x86_64}-{apple-darwin,unknown-linux-gnu,unknown-linux-musl} x86_64-pc-windows-msvc; do
    name="$bin-1.2.3-$target"
    mkdir -p "$stage/$name" && echo "$1 $target" >"$stage/$name/$bin" && echo readme >"$stage/$name/README.md"
    if [[ $target == *windows* ]]; then echo "$1 $target" >"$dir/$name.zip"; else tar -czf "$dir/$name.tar.gz" -C "$stage" "$name"; fi
    echo "{\"build\": \"$1\"}" >"$dir/$name.cdx.json"
  done
  (cd "$dir" && sum -- * | sort -k2 >"$work/SHA256SUMS" && mv "$work/SHA256SUMS" SHA256SUMS)
  cp "$dir/SHA256SUMS" "$work/built"
}
after() { must attest-sbom target=x86_64-unknown-linux-musl ext=tar.gz && must formula && must homebrew; }
calls() { grep -c "$1" "$hub/calls" || true; }

# The published files are those of the sums $1, and so is everything that names a checksum.
published_is() {
  local files="$hub/release/files" formula shas sha linux
  [[ "$(cat "$hub/release/state")" == published ]] || die "nothing is published"
  cmp -s "$1" "$files/SHA256SUMS" || die "other files are published"
  (cd "$files" && sum -c SHA256SUMS >/dev/null) || die "the published files don't match their SHA256SUMS"
  formula=$(git -C "$work/tap.git" show "HEAD:Formula/acme.rb" 2>/dev/null || git -C "$work/tap.git" show "HEAD:Formula/$bin.rb") || die "no formula in the tap"
  shas=$(sed -n 's/^ *sha256 "\(.*\)"$/\1/p' <<<"$formula")
  [[ -n "$shas" ]] || die "the formula has no checksum"
  for sha in $shas; do
    grep -q "^$sha  .*\.tar\.gz$" "$files/SHA256SUMS" || die "the tap has the checksum $sha, which no published archive has"
  done
  while read -r sha _; do
    grep -q "^$sha  " "$files/SHA256SUMS" || die "$sha is attested, and no published file has it"
  done <"$hub/attested"
  linux=$(awk -v f="$bin-1.2.3-x86_64-unknown-linux-musl.tar.gz" '$2 == f { print $1 }' "$files/SHA256SUMS")
  grep -q "^$linux sbom " "$hub/attested" || die "the published archive has no SBOM attestation"
}
warns() { grep -q "::warning::v1.2.3 is already published, with other files" "$work/log"; }

fresh "a first release"
build one
must release
if grep -q "::warning::" "$work/log"; then die "a warning"; fi
after
published_is "$work/built"
cp "$work/built" "$work/one"

case="the jobs after the release, again"
after
published_is "$work/one"

case="all jobs again, the same archives"
build one
cp "$hub/release/files/"* "$hub/artifacts/release-dist/"
must release
if warns; then die "a warning, and nothing differs"; fi
after
published_is "$work/one"

# The first run published and got no further.
fresh "all jobs again, other archives"
build one
must release
cp "$work/built" "$work/one"
build two
if cmp -s "$work/built" "$work/one"; then die "the two builds are the same, so this shows nothing"; fi
must release
warned=0
if warns; then warned=1; fi
after
published_is "$work/one"
((warned)) || die "no warning"
cut -d' ' -f1 "$work/one" | sort >"$work/want"
sed -n 's/ provenance .*//p' "$hub/attested" | sort | cmp -s "$work/want" - || die "the second run claims to have built what it didn't"
[[ $(calls "^release create") == 1 && $(calls "^release upload") == 0 && $(calls "^release edit") == 1 ]] || die "the release was written to again"

fresh "all jobs again, over a draft"
build one
mkdir -p "$hub/release/files"
echo draft >"$hub/release/state"
cp "$hub/artifacts/release-dist/"* "$hub/release/files/"
build two
must release
after
published_is "$work/built"

# From here on `release` must fail, and leave nothing for the jobs after it.
refuses() {
  fails release
  grep -q "::error::.*$1" "$work/log" || die "no error with '$1'"
  [[ ! -e "$hub/artifacts/published-dist" ]] || die "the jobs after it got files"
}
fresh "GitHub doesn't say whether there is a release"
build one
: >"$hub/down"
refuses "can't tell whether v1.2.3 is published: gh: Bad Gateway (HTTP 502)"
[[ ! -e "$hub/release" && ! -s "$hub/attested" ]] || die "something was made"

# publish_one: a published release, and a second build. The artifact of the first run is out of the way.
publish_one() { build one && must release && rm -rf "$hub/artifacts/published-dist" && build two; }
fresh "a published archive was damaged"
publish_one
echo other >>"$hub/release/files/$bin-1.2.3-aarch64-apple-darwin.tar.gz"
refuses "don't match their own SHA256SUMS"

fresh "a published archive was replaced, with its checksum"
publish_one
swapped="$bin-1.2.3-aarch64-apple-darwin.tar.gz"
echo other >>"$hub/release/files/$swapped"
(cd "$hub/release/files" && rm SHA256SUMS && sum -- * >"$work/SHA256SUMS" && mv "$work/SHA256SUMS" SHA256SUMS)
refuses "built the published $swapped from"

case="the same, on a last line without a newline"
sums="$hub/release/files/SHA256SUMS"
{ grep -v "  $swapped$" "$sums"; printf %s "$(grep "  $swapped$" "$sums")"; } >"$work/SHA256SUMS"
mv "$work/SHA256SUMS" "$sums"
refuses "built the published $swapped from"

case="the same, and not in SHA256SUMS"
grep -v "  $swapped$" "$sums" >"$work/SHA256SUMS"
mv "$work/SHA256SUMS" "$sums"
must release
[[ ! -e "$hub/artifacts/published-dist/$swapped" ]] || die "a file nobody checked got further"
fails attest-sbom target=aarch64-apple-darwin ext=tar.gz

fresh "the published files are another commit's"
publish_one
sed 's/ provenance .*/ provenance 1111111111111111111111111111111111111111/' "$hub/attested" >"$work/attested"
mv "$work/attested" "$hub/attested"
refuses "can't confirm that release.yml built the published"

fresh "two drafts"
build one
mkdir -p "$hub/release/files"
echo draft >"$hub/release/state"
: >"$hub/two"
refuses "more than one draft"

fresh "published by another run in between"
build one
mkdir -p "$hub/release/files"
echo draft >"$hub/release/state"
: >"$hub/race"
refuses "was published while this job ran"
[[ -z "$(ls "$hub/release/files")" ]] || die "the published files were written over"

echo "check-rerun: ok ($bin)"
