#!/usr/bin/env bash
# A release that is run again, and builds its archives again, changes nothing people download, and the tap
# gets the checksums of what they download. A draft's files are published on their own commit only. The image tag
# `X.Y.Z` stays on its image, and `latest` and `X.Y` move only forward. Runs release.yml's jobs `release`, `attest-sbom`, `ghcr`,
# `formula` and `homebrew` on made-up archives, with stand-ins for docker, the registry and GitHub (fake-gh.sh; releases,
# tags, attestations, artifacts) in a folder and a tap that is a local one. Only the pinned release-plan is
# fetched, once. check.sh runs this.
#
#   scripts/template/check-rerun.sh [folder]     folder: another checkout with a release.yml like this one's
#
# It checks the files as they are in the folder, committed or not. Needs jq, and ruby, as the release does.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "${1:-$here/../..}" && pwd)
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

# Stand-ins. GitHub's side is in $hub: what fake-gh.sh says, artifacts/, and the registry's: images/<tag>, the digest
# a tag is on, and manifests/<digest>. The registry answers 503 for what is named in registry-down.
mkdir "$work/bin"
command -v sha256sum >/dev/null || printf '#!/bin/sh\nexec shasum -a 256 "$@"\n' >"$work/bin/sha256sum"
cp "$here/fake-gh.sh" "$work/bin/gh"
cat >"$work/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  "login ghcr.io "*) cat >/dev/null ;;
  "buildx imagetools create "*)
    shift 3
    tags=() from=() notes='{}'
    while (($#)); do
      case "$1" in
        -t) tags+=("${2##*:}"); shift 2 ;;
        --annotation) notes=$(N=${2#index:} jq '. + {(env.N | split("=")[0]): (env.N | sub("^[^=]*="; ""))}' <<<"$notes"); shift 2 ;;
        *@sha256:*) from+=("$hub/manifests/${1#*@}"); shift ;;
        *) echo "stand-in docker: $*" >&2; exit 1 ;;
      esac
    done
    # As buildx does it: one index without annotations is copied, else one index of what all of them list.
    if ((${#from[@]} == 1)) && [[ "$notes" == '{}' ]]; then
      cp "${from[0]}" "$hub/new"
    else
      jq -s --argjson n "$notes" '{manifests: map(.manifests[]), annotations: $n}' "${from[@]}" >"$hub/new"
    fi
    digest="sha256:$(sha256sum "$hub/new" | cut -d' ' -f1)"
    mv "$hub/new" "$hub/manifests/$digest"
    for tag in "${tags[@]}"; do echo "$digest" >"$hub/images/$tag"; done
    ;;
  "buildx imagetools inspect "*" --format {{json .Manifest}}") jq -n --arg d "$(cat "$hub/images/${4##*:}")" '{digest: $d}' ;;
  *) echo "stand-in docker: $*" >&2; exit 1 ;;
esac
DOCKER
real_curl=$(command -v curl)
export real_curl
cat >"$work/bin/curl" <<'CURL'
#!/usr/bin/env bash
set -euo pipefail
url=${!#} out=
case "$url" in
  "https://ghcr.io/token?service=ghcr.io&scope=repository:"*:pull)
    [[ " $* " == *" -u someone:github "* ]] || { echo "stand-in curl: not logged in" >&2; exit 22; }
    echo '{"token": "registry"}'
    ;;
  https://ghcr.io/v2/*/manifests/*)
    while (($#)); do if [[ "$1" == -o ]]; then out=$2; fi; if [[ "$1" == -H ]]; then sent+=" $2"; fi; shift; done
    [[ "$sent" == *"Authorization: Bearer registry"* && "$sent" == *vnd.oci.image.index.v1+json* ]] || { echo "stand-in curl:$sent" >&2; exit 1; }
    name=${url##*/}
    if grep -qxF "$name" "$hub/registry-down" 2>/dev/null; then echo '{}' >"$out"; printf 503; exit 0; fi
    if [[ -e "$hub/images/$name" ]]; then name=$(cat "$hub/images/$name"); fi
    if [[ -e "$hub/manifests/$name" ]]; then cp "$hub/manifests/$name" "$out"; printf 200; else echo '{}' >"$out"; printf 404; fi
    ;;
  https://ghcr.io/*) echo "stand-in curl: $url" >&2; exit 1 ;;
  *) exec "$real_curl" "$@" ;;
esac
CURL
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
  "needs.verify.outputs.tag" => "v#{ENV.fetch("v")}", "needs.verify.outputs.version" => ENV.fetch("v"),
  "needs.verify.outputs.lock" => "", "needs.verify.outputs.tip" => ENV.fetch("GITHUB_SHA"), "inputs.override" => "",
  "needs.verify.outputs.sha" => `git rev-parse HEAD`.chomp, "needs.verify.outputs.license" => "MIT",
  "needs.verify.outputs.prerelease" => ENV.fetch("v").include?("-").to_s, "env.IMAGE" => flow.fetch("env")["IMAGE"],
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
    abort "not merged" if with["pattern"] && with["merge-multiple"] != "true"
    from = Dir["#{hub}/artifacts/#{with["pattern"] || with.fetch("name")}"]
    abort "no artifact #{with["pattern"] || with["name"]}" if from.empty?
    FileUtils.mkdir_p(with.fetch("path"))
    from.each { |f| FileUtils.cp_r("#{f}/.", with["path"]) }
  when "actions/upload-artifact"
    to = "#{hub}/artifacts/#{with.fetch("name")}"
    abort "the artifact #{with["name"]} exists" if File.exist?(to) && with["overwrite"] != "true"
    FileUtils.rm_rf(to)
    FileUtils.cp_r(with.fetch("path").chomp("/"), to)
  when "actions/attest"
    if with["subject-name"] # the image
      digest = with.fetch("subject-digest")[/\Asha256:(\h{64})\z/, 1] or abort "no digest"
      File.open("#{hub}/attested", "a") { |f| f.puts "#{digest} image #{ENV.fetch("GITHUB_SHA")}" }
      next
    end
    kind = with["sbom-path"] ? "sbom" : "provenance"
    sums = with["subject-checksums"] ? File.read(with["subject-checksums"]) : IO.popen(["sha256sum", with.fetch("subject-path")], &:read)
    abort "no subject" if sums.empty?
    abort "no SBOM" if with["sbom-path"] && !File.file?(with["sbom-path"])
    File.open("#{hub}/attested", "a") { |f| sums.each_line { |l| f.puts "#{l.split.first} #{kind} #{ENV.fetch("GITHUB_SHA")}" } }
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
  # The commit the run started from, which attestations name: main's tip, here the released commit itself.
  GITHUB_SHA=$(git -C "$work/checkout" rev-parse HEAD)
  export GITHUB_SHA
  (cd "$work/checkout" && ruby "$work/job.rb" "$work" "$hub" "$@") >"$work/log" 2>&1
}
must() { job "$@" || die "the job $1 failed"; }
fails() { if job "$@"; then die "the job $1 passed"; fi; }

export GITHUB_REPOSITORY=example/acme GITHUB_ACTOR=someone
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

# A GitHub with no release, and a tap with only a check. The version is $v.
fresh() {
  case=$1
  export v=1.2.3
  rm -rf "$work/log" "$work/tap" "$work/tap.git" "$work/hub"
  export hub="$work/hub"
  mkdir -p "$hub/artifacts" "$hub/releases" "$hub/tags" "$hub/images" "$hub/manifests" "$work/tap/scripts" "$work/tap/Formula"
  : >"$hub/attested"
  echo ':' >"$work/tap/scripts/check.sh"
  : >"$work/tap/Formula/.keep"
  (cd "$work/tap" && git init -q && git add -A && git commit -qm tap)
  git clone -q --bare "$work/tap" "$work/tap.git"
}
# What the jobs before `release` leave: the tag, and archives with $1 in the binary, so another $1 has other checksums.
build() {
  find "$hub/releases" -name json -exec cat {} + | jq -se 'any(.tag_name == "v" + env.v and (.draft | not))' >/dev/null ||
    git rev-parse HEAD >"$hub/tags/v$v"
  local dir="$hub/artifacts/release-dist" stage="$work/stage" target name
  rm -rf "$dir" "$stage" && mkdir -p "$dir"
  for target in {aarch64,x86_64}-{apple-darwin,unknown-linux-gnu,unknown-linux-musl} x86_64-pc-windows-msvc; do
    name="$bin-$v-$target"
    mkdir -p "$stage/$name" && echo "$1 $target" >"$stage/$name/$bin" && echo readme >"$stage/$name/README.md"
    if [[ $target == *windows* ]]; then echo "$1 $target" >"$dir/$name.zip"; else tar -czf "$dir/$name.tar.gz" -C "$stage" "$name"; fi
    echo "{\"build\": \"$1\"}" >"$dir/$name.cdx.json"
  done
  (cd "$dir" && sum -- * | sort -k2 >"$work/SHA256SUMS" && mv "$work/SHA256SUMS" SHA256SUMS)
  cp "$dir/SHA256SUMS" "$work/built"
}
# has ID TAG draft|pre|stable: GitHub has this release, on HEAD, with no files.
has() {
  local commit
  commit=$(git rev-parse HEAD)
  mkdir -p "$hub/releases/$1/files"
  jq -n --arg t "$2" --arg s "$3" --arg c "$commit" \
    '{tag_name: $t, target_commitish: $c, draft: ($s == "draft"), prerelease: ($s == "pre")}' >"$hub/releases/$1/json"
  [[ $3 == draft ]] || echo "$commit" >"$hub/tags/$2"
}
# The published release of $v: the field $1 of it, or its folder.
published() {
  local json
  for json in "$hub"/releases/*/json; do
    if [[ -e "$json" ]] && jq -e 'select(.tag_name == "v" + env.v) | .draft == false' "$json" >/dev/null; then
      if [[ -n "${1:-}" ]]; then jq -r "$1" "$json"; else dirname "$json"; fi
      return
    fi
  done
  die "nothing is published"
}
after() { must attest-sbom target=x86_64-unknown-linux-musl ext=tar.gz && must formula && must homebrew; }

# The published files are those of the sums $1, and so is everything that names a checksum.
published_is() {
  local files all formula shas sha linux
  files=$(published)/files
  cmp -s "$1" "$files/SHA256SUMS" || die "other files are published"
  (cd "$files" && sum -c SHA256SUMS >/dev/null) || die "the published files don't match their SHA256SUMS"
  all=("$files"/*)
  [[ "${#all[@]}" == $(($(grep -c . "$1") + 1)) ]] || die "a file is published that SHA256SUMS doesn't list"
  [[ "$(cat "$hub/tags/v$v")" == "$(git rev-parse HEAD)" ]] || die "the tag isn't on the commit that built the files"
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
cp "$(published)/files/"* "$hub/artifacts/release-dist/"
must release
if warns; then die "a warning, and nothing differs"; fi
after
published_is "$work/one"

# The first run published and got no further.
fresh "all jobs again, other archives"
build one
must release
cp "$work/built" "$work/one"
cp -R "$(published)" "$work/first"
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
diff -r "$work/first" "$(published)" >/dev/null || die "the release was written to again"
[[ "$(ls "$hub/releases")" == 100 ]] || die "another release was made"

case="the same, with a draft of the tag left over"
has 90 v1.2.3 draft
cp "$hub/artifacts/release-dist/"* "$hub/releases/90/files/"
rm -r "$hub/artifacts/published-dist"
must release
after
published_is "$work/one"

fresh "over drafts that another commit's runs left"
build one
for id in 90 91; do
  has "$id" v1.2.3 draft
  cp "$hub/artifacts/release-dist/"* "$hub/releases/$id/files/"
  echo old >"$hub/releases/$id/files/$bin-1.2.3-left-over.tar.gz"
done
cp -R "$hub/releases" "$work/drafts"
git commit -q --allow-empty -m "the next commit"
build two
must release
draft_warning=0
if grep -q "::warning::there is still a draft of v1.2.3" "$work/log"; then draft_warning=1; fi
after
published_is "$work/built"
((draft_warning)) || die "no warning"
for id in 90 91; do diff -r "$work/drafts/$id" "$hub/releases/$id" >/dev/null || die "the draft $id was written to"; done
cp "$work/built" "$work/two"
build three
must release
after
published_is "$work/two"

fresh "published, and GitHub's answer got lost"
build one
: >"$hub/lost"
fails release
cp "$work/built" "$work/one"
build two
must release
after
published_is "$work/one"

case="GitHub's Latest"
[[ "$(published .latest)" == true ]] || die "the newest release isn't Latest"
fresh "GitHub's Latest, after a newer release"
has 90 v1.10.0 stable
build one
must release
[[ "$(published .latest)" == false ]] || die "Latest went back"
fresh "GitHub's Latest, after a newer pre-release"
has 90 v2.0.0-rc.1 pre
has 91 v2.0.0 draft
has 92 v3.0.0 pre
build one
must release
[[ "$(published .latest)" == true ]] || die "a pre-release or a draft counted"
fresh "a pre-release"
export v=2.0.0-rc.1
build one
must release
[[ "$(published '"\(.prerelease) \(.latest)"')" == "true false" ]] || die "it is published as a stable release, or as Latest"

# images VERSION [BUILD]: what the job `docker` leaves for this version: another BUILD has other digests.
images() {
  export v=$1
  local arch digest
  rm -rf "$hub"/artifacts/digest-*
  for arch in amd64 arm64; do
    mkdir -p "$hub/artifacts/digest-$arch"
    jq -n --arg d "sha256:$v-$arch-${2:-one}" '{manifests: [{digest: $d}, {digest: ($d + "-provenance")}]}' >"$work/manifest"
    digest="sha256:$(sum "$work/manifest" | cut -d' ' -f1)"
    mv "$work/manifest" "$hub/manifests/$digest"
    echo "$digest" >"$hub/artifacts/digest-$arch/$arch"
  done
}
# moved TAG...: these tags are on an image of $v now, all on the same one, and no others.
moved() {
  local on='' tag of='' digest
  for tag in "$hub"/images/*; do
    [[ -e "$tag" ]] || continue
    digest=$(cat "$tag")
    jq -e '.annotations["org.opencontainers.image.version"] == env.v' "$hub/manifests/$digest" >/dev/null || continue
    [[ "${of:=$digest}" == "$digest" ]] || die "$v has two images"
    on+="${tag##*/} "
  done
  [[ "$on" == "${*:+$* }" ]] || die "on the image of $v are: $on"
}
fresh "image tags of a first release"
has 1 v1.2.3 stable
images 1.2.3
must ghcr
moved 1.2 1.2.3 latest
case="image tags of a newer patch, 10 after 3"
has 2 v1.2.10 stable
images 1.2.10
must ghcr
moved 1.2 1.2.10 latest
case="image tags of an older release that is run again"
images 1.2.3
must ghcr
moved 1.2.3
grep -q "::warning::1.2.10 is published: the image tag latest isn't moved to 1.2.3" "$work/log" || die "no warning"
case="image tags of a newer minor"
has 3 v1.20.0 stable
images 1.20.0
must ghcr
moved 1.20 1.20.0 latest
case="image tags of a patch of an older minor"
has 4 v1.2.11 stable
images 1.2.11
must ghcr
moved 1.2 1.2.11
case="image tags of a pre-release"
has 5 v2.0.0-rc.1 pre
images 2.0.0-rc.1
must ghcr
moved 2.0.0-rc.1
case="image tags after a pre-release, a draft and a tag that is no version"
has 6 v3.0.0 pre
has 7 v3.0.1 draft
has 8 nightly stable
has 9 v1.20.1 stable
images 1.20.1
must ghcr
moved 1.20 1.20.1 latest
case="image tags when GitHub doesn't answer"
has 10 v1.20.2 stable
images 1.20.2
: >"$hub/down"
fails ghcr
grep -q "::error::can't tell which version is the newest.*Bad Gateway" "$work/log" || die "no error"
moved
rm "$hub/down"
case="image tags when the list of releases lacks this one"
rm -r "$hub/releases/10"
fails ghcr
grep -q "::error::v1.20.2 isn't among the published" "$work/log" || die "no error"
moved

# image_is DIGEST BUILD N: 1.2.3 is on this image, made of this build, and it is attested N times for this commit.
image_is() {
  [[ "$(cat "$hub/images/1.2.3")" == "$1" ]] || die "1.2.3 is on another image"
  jq -e --arg b "$2" '[.manifests[].digest | contains("-" + $b)] | length == 4 and all' "$hub/manifests/$1" >/dev/null ||
    die "the image isn't build $2"
  [[ "$(grep -c "^${1#sha256:} image $(git rev-parse HEAD)$" "$hub/attested")" == "$3" ]] || die "the image isn't attested $3 times"
}
fresh "the image, all jobs again"
has 1 v1.2.3 stable
images 1.2.3 one
must ghcr
first=$(cat "$hub/images/1.2.3")
image_is "$first" one 1
images 1.2.3 two
must ghcr
grep -q "::warning::the image 1.2.3 is there already ($first)" "$work/log" || die "no warning"
moved 1.2 1.2.3 latest
image_is "$first" one 1
[[ "$(grep -c " image " "$hub/attested")" == 1 ]] || die "the second build is attested"
case="the same, and the run before stopped before latest"
rm "$hub/images/latest" "$hub/images/1.2"
must ghcr
moved 1.2 1.2.3 latest
image_is "$first" one 1
case="the same, and this run's digests are gone"
rm -r "$hub"/artifacts/digest-*
mkdir -p "$hub/artifacts/digest-none"
must ghcr
image_is "$first" one 1
case="the same, after a newer release"
has 2 v1.2.4 stable
images 1.2.4
must ghcr
images 1.2.3 two
must ghcr
moved 1.2.3
image_is "$first" one 1

fresh "the image, and the run before stopped before attesting it"
has 1 v1.2.3 stable
images 1.2.3 one
must ghcr
first=$(cat "$hub/images/1.2.3")
: >"$hub/attested"
must ghcr
image_is "$first" one 1
if grep -q "::warning::" "$work/log"; then die "a warning"; fi

# keeps ERROR: `ghcr` fails with it, and writes nothing to the registry and no attestation.
keeps() {
  rm -rf "$work/before" && mkdir "$work/before" && cp -R "$hub/images" "$hub/manifests" "$hub/attested" "$work/before/"
  fails ghcr
  grep -q "::error::.*$1" "$work/log" || die "no error with '$1'"
  local what
  for what in images manifests attested; do diff -r "$work/before/$what" "$hub/$what" >/dev/null || die "$what changed"; done
}
case="another build's image that nobody attested"
: >"$hub/attested"
images 1.2.3 two
keeps "can't be shown to come from release.yml"
case="the same, and that version of the package was deleted"
cp -R "$hub/images" "$work/images"
rm "$hub/images/1.2.3"
must ghcr
image_is "$(cat "$hub/images/1.2.3")" two 1
rm -r "$hub/images" && mv "$work/images" "$hub/images"
case="another build's image, attested for another commit"
echo "${first#sha256:} image 1111111111111111111111111111111111111111" >"$hub/attested"
keeps "can't be shown to come from release.yml"
case="the image is of another commit"
echo "${first#sha256:} image $(git rev-parse HEAD)" >"$hub/attested"
git commit -q --allow-empty -m "the next commit"
keeps "is there already, from [0-9a-f]*, not from the released commit"
case="the tag X.Y.Z is on something that names no commit"
echo '{"config": {}}' >"$hub/manifests/sha256:plain"
echo sha256:plain >"$hub/images/1.2.3"
keeps "is there already, from an unknown commit"
case="the registry doesn't say whether the image is there"
echo 1.2.3 >"$hub/registry-down"
keeps "can't tell whether the image 1.2.3 is there (HTTP 503)"
fresh "the registry doesn't give this run's own image"
has 1 v1.2.3 stable
images 1.2.3 one
must ghcr
cat "$hub/artifacts/digest-arm64/arm64" >"$hub/registry-down"
keeps "can't read the image this run built (HTTP 503)"

fresh "the image, and only one architecture's digest is there"
has 1 v1.2.3 stable
images 1.2.3 one
mv "$hub/artifacts/digest-arm64" "$work/arm64"
keeps "the digest of the arm64 image is missing"
mv "$hub/artifacts/digest-amd64" "$work/amd64"
mv "$work/arm64" "$hub/artifacts/digest-arm64"
keeps "the digest of the amd64 image is missing"
case="the same, and the other one was built again"
mv "$work/amd64" "$hub/artifacts/digest-amd64"
must ghcr
moved 1.2 1.2.3 latest
image_is "$(cat "$hub/images/1.2.3")" one 1
case="the digests are there for as long as a job can be rerun"
ruby -ryaml -e 'up = YAML.load_file(ARGV[0])["jobs"]["docker"]["steps"].map { |s| s["with"] || {} }.select { |w| w["name"].to_s.start_with?("digest-") }
  exit up.size == 1 && up[0]["retention-days"].to_i >= 30 && up[0]["overwrite"] == true' "$flow" || die "they expire, or a rerun can't replace them"

fresh "a pre-release's image, all jobs again"
has 1 v2.0.0-rc.1 pre
images 2.0.0-rc.1 one
must ghcr
first=$(cat "$hub/images/2.0.0-rc.1")
images 2.0.0-rc.1 two
must ghcr
moved 2.0.0-rc.1
[[ "$(cat "$hub/images/2.0.0-rc.1")" == "$first" ]] || die "it is on another image"

case="one run at a time publishes and moves tags"
for name in release ghcr; do
  ruby -ryaml -e 'c = YAML.load_file(ARGV[0])["jobs"][ARGV[1]]["concurrency"]
    exit c.is_a?(Hash) && c["group"].is_a?(String) && !c["group"].include?("${{") && !c["cancel-in-progress"]' "$flow" "$name" ||
    die "the job $name has no concurrency group that every run shares"
done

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
[[ -z "$(ls "$hub/releases")" && ! -s "$hub/attested" ]] || die "something was made"

# publish_one: a published release, and a second build. The artifact of the first run is out of the way.
publish_one() { build one && must release && rm -rf "$hub/artifacts/published-dist" && build two; }
fresh "a published archive was damaged"
publish_one
echo other >>"$(published)/files/$bin-1.2.3-aarch64-apple-darwin.tar.gz"
refuses "don't match their own SHA256SUMS"

fresh "a published archive was replaced, with its checksum"
publish_one
swapped="$bin-1.2.3-aarch64-apple-darwin.tar.gz"
echo other >>"$(published)/files/$swapped"
(cd "$(published)/files" && rm SHA256SUMS && sum -- * >"$work/SHA256SUMS" && mv "$work/SHA256SUMS" SHA256SUMS)
refuses "built the published $swapped in a run from"

case="the same, on a last line without a newline"
sums="$(published)/files/SHA256SUMS"
{ grep -v "  $swapped$" "$sums"; printf %s "$(grep "  $swapped$" "$sums")"; } >"$work/SHA256SUMS"
mv "$work/SHA256SUMS" "$sums"
refuses "built the published $swapped in a run from"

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

fresh "the published files are this commit's, and the tag isn't"
publish_one
echo 1111111111111111111111111111111111111111 >"$hub/tags/v1.2.3"
refuses "v1.2.3 is published on 1111111111111111111111111111111111111111, not"

fresh "there is no tag"
build one
rm "$hub/tags/v1.2.3"
refuses "there is no tag v1.2.3"
[[ -z "$(ls "$hub/releases")" ]] || die "something was published"

fresh "the tag is there already, on another commit"
build one
echo 1111111111111111111111111111111111111111 >"$hub/tags/v1.2.3"
refuses "v1.2.3 points at 1111111111111111111111111111111111111111, not"
[[ -z "$(ls "$hub/releases")" ]] || die "something was published"

fresh "published by another run in between"
build one
has 90 v1.2.3 draft
echo 90 >"$hub/race"
refuses "was published while this job ran"
[[ -z "$(ls "$(published)/files")" ]] || die "the published files were written over"

echo "check-rerun: ok ($bin)"
