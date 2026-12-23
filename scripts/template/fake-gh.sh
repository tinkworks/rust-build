#!/usr/bin/env bash
# A stand-in for `gh`, for check-rerun.sh and check-tool-release.sh: only the calls that release workflows make;
# any other one fails. GitHub's side is in $hub:
#   releases/<id>/{json,files/}   a release or a draft, and its files
#   tags/<tag>                    the commit a tag is on
#   attested                      lines "sha256 predicate commit"
#   down                          if it's there, GitHub answers nothing but errors
#   lost                          if it's there, the answer to the next publishing gets lost
#   race                          if it's there, another run publishes the draft it names after the first look
#   images/<tag>                  the digest an image's tag is on (check-rerun.sh)
# Real answers, so the workflow's own jq filters run. As gh 2.108.0 does it: `release view` says "not found" of an
# error, `release create` takes no draft that is there and, without --draft, publishes its own one last and deletes
# that one if publishing seems to fail.
set -euo pipefail
: "${hub:?}"
sum() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }
no() { echo "$*" >&2; exit 1; }
unknown() { no "stand-in gh: $what $*"; }
set_() { jq "$2" "$hub/releases/$1/json" >"$hub/json" && mv "$hub/json" "$hub/releases/$1/json"; }
# The ids of the releases of the tag $1 for which $2 holds, oldest first.
ids() {
  local dir
  for dir in "$hub"/releases/*/; do
    [[ -e "$dir/json" ]] || continue
    dir=${dir%/}
    if T=$1 jq -e "select(.tag_name == env.T) | $2" "$dir/json" >/dev/null; then echo "${dir##*/}"; fi
  done
}
# Publishes the draft $1 of the tag $2: GitHub takes one release for a tag, and an existing tag as it is.
publish() {
  [[ -z "$(ids "$2" '.draft | not')" ]] || no "HTTP 422: Validation Failed: tag_name already_exists"
  mkdir -p "$hub/tags"
  [[ -e "$hub/tags/$2" ]] || jq -r .target_commitish "$hub/releases/$1/json" >"$hub/tags/$2"
  set_ "$1" '.draft = false'
  if [[ -e "$hub/lost" ]]; then rm "$hub/lost"; no "gh: Bad Gateway (HTTP 502)"; fi
}
# What `gh release upload` and `edit` write to: a published release before a draft.
of_tag() { { ids "$1" '.draft | not'; ids "$1" .draft; } | head -n 1; }

what="$1 ${2:-}"
echo "$*" >>"$hub/calls"
mkdir -p "$hub/releases"
if [[ -e "$hub/down" && "$1" != attestation ]]; then
  [[ "$what" != "release view" ]] || no "release not found"
  no "gh: Bad Gateway (HTTP 502)"
fi
if [[ "$1" == api ]]; then
  shift
  jq=(cat) path='' method=GET fields=()
  while (($#)); do
    case "$1" in
      --paginate) shift ;;
      -H) [[ "$2" == "Accept: application/octet-stream" ]] || unknown "$@"; shift 2 ;;
      -X) method=$2; shift 2 ;;
      -F | -f) fields+=("$2"); shift 2 ;;
      --jq) jq=(jq -r "$2"); shift 2 ;;
      repos/*) path=${1#"repos/$GITHUB_REPOSITORY/"}; shift ;;
      *) unknown "$@" ;;
    esac
  done
  if [[ "$method $path" =~ ^PATCH\ releases/([0-9]+)$ && " ${fields[*]-} " == *" draft=false "* ]]; then
    id=${BASH_REMATCH[1]}
    # Without a tag in the call the draft loses its tag. So says gh's `release edit`; `release create` relies on the
    # opposite, so GitHub itself may be kinder than this.
    export T="untagged-$id"
    for field in "${fields[@]}"; do
      case "$field" in
        draft=false) ;;
        make_latest=true | make_latest=false) set_ "$id" ".latest = ${field#*=}" ;;
        tag_name=?*) T=${field#*=} ;;
        *) unknown "$field" ;;
      esac
    done
    set_ "$id" '.tag_name = env.T'
    publish "$id" "$T"
    "${jq[@]}" "$hub/releases/$id/json"
    exit 0
  fi
  [[ $method == GET && ${#fields[@]} == 0 ]] || unknown "$method $path"
  case "$path" in
    "releases?per_page=100")
      find "$hub/releases" -name json -exec cat {} + | jq -s . | "${jq[@]}"
      if [[ -s "$hub/race" ]]; then publish "$(cat "$hub/race")" "$TAG"; rm "$hub/race"; fi
      ;;
    releases/tags/*)
      id=$(ids "${path##*/}" '.draft | not')
      [[ -n "$id" ]] || no "gh: Not Found (HTTP 404)"
      # An asset's id: the release's, a dot and the file's place.
      (cd "$hub/releases/$id/files" && printf '%s\n' * | jq -R . | jq -s --arg id "$id" \
        '{assets: [to_entries[] | {id: "\($id).\(.key)", name: .value}]}') | "${jq[@]}"
      ;;
    releases/assets/*)
      id=${path##*/}
      files=("$hub/releases/${id%.*}/files"/*)
      cat "${files[${id#*.}]}"
      ;;
    git/matching-refs/tags/*)
      for tag in "$hub/tags/${path##*/}"*; do
        if [[ -e "$tag" ]]; then jq -n --arg r "refs/tags/${tag##*/}" '{ref: $r}'; fi
      done | jq -s . | "${jq[@]}"
      ;;
    commits/*)
      [[ -e "$hub/tags/${path##*/}" ]] || no "gh: No commit found for SHA: ${path##*/} (HTTP 422)"
      jq -n --arg s "$(cat "$hub/tags/${path##*/}")" '{sha: $s}' | "${jq[@]}"
      ;;
    compare/*) echo '{"commits": []}' | "${jq[@]}" ;;
    *) unknown "$path" ;;
  esac
  exit 0
fi

shift 2
if [[ "$what" == "attestation verify" ]]; then
  commit=
  if [[ $# != 3 ]]; then
    [[ "$4" == --source-digest && "$6 $7" == "--signer-workflow $GITHUB_REPOSITORY/.github/workflows/release.yml" ]] || unknown "$@"
    commit=$5
  fi
  if [[ "$1" == oci://* ]]; then
    digest=sha256:${1##*:}
    [[ "$1" == *@sha256:* ]] || digest=$(cat "$hub/images/${1##*:}")
    grep -q "^${digest#sha256:} image $commit" "$hub/attested" || no "no attestation for $1"
    exit 0
  fi
  grep -q "^$(sum "$1" | cut -d' ' -f1) provenance $commit" "$hub/attested" || no "no attestation for $1"
  exit 0
fi
[[ "$1" != -* ]] || unknown "$@"
tag=$1 draft=false pre=false latest=true target=main files=()
shift
while (($#)); do
  case "$1" in
    dist/*) files+=("$1"); shift ;;
    --draft) draft=true; shift ;;
    --draft=false) draft=publish; shift ;;
    --prerelease) pre=true; shift ;;
    --latest) latest=true; shift ;;
    --latest=false) latest=false; shift ;;
    --target) target=$2; shift 2 ;;
    --verify-tag) [[ -e "$hub/tags/$tag" ]] || no "tag $tag doesn't exist in the repo"; shift ;;
    --clobber | --generate-notes) shift ;;
    --repo | --title | --notes | --notes-file | --json | --jq | --dir) if [[ "$1" == --dir ]]; then dir=$2; fi; shift 2 ;;
    *) unknown "$@" ;;
  esac
done
case "$what" in
  "release create")
    [[ $draft == true || -z "$(ids "$tag" '.draft | not')" ]] || no "a release with the same tag name already exists: $tag"
    id=100
    while [[ -e "$hub/releases/$id" ]]; do id=$((id + 1)); done
    mkdir -p "$hub/releases/$id/files"
    jq -n --arg t "$tag" --arg c "$target" --argjson p $pre --argjson l $latest --argjson i $id \
      '{id: $i, html_url: "https://example.invalid/\($i)", tag_name: $t, target_commitish: $c, draft: true, prerelease: $p, latest: $l}' >"$hub/releases/$id/json"
    cp "${files[@]}" "$hub/releases/$id/files/"
    if [[ $draft == false ]] && ! (publish "$id" "$tag"); then rm -r "$hub/releases/$id"; exit 1; fi
    echo "https://example.invalid/$id"
    ;;
  "release view" | "release upload" | "release edit" | "release download")
    id=$(of_tag "$tag")
    # gh asks for a published release and for a draft at once, and takes the first answer: here the wrong one.
    if [[ "$what" == *download ]]; then id=$({ ids "$tag" .draft; ids "$tag" '.draft | not'; } | head -n 1); fi
    [[ -n "$id" ]] || no "release not found"
    if [[ "$what" == *upload ]]; then cp "${files[@]}" "$hub/releases/$id/files/"; fi
    if [[ "$what" == *download ]]; then mkdir -p "$dir" && cp "$hub/releases/$id/files/"* "$dir/"; fi
    if [[ "$what" == *edit && $draft == publish ]]; then set_ "$id" ".latest = $latest"; publish "$id" "$tag"; fi
    ;;
  *) unknown "$@" ;;
esac
