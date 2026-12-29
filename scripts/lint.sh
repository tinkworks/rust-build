#!/usr/bin/env bash
# Lint everything that isn't Rust or the web UI: workflows, shell scripts, spelling, workflow
# security, plus the scripts' own tests (relative links in the Markdown are the rule `links` of
# repo-rules.toml). Seconds, no build. CI runs `--require`; locally a
# missing tool prints "skipped" (install them with `make tools`; versions in ci/tools.txt).
#
#   scripts/lint.sh [--require] [actionlint|shellcheck|typos|zizmor|scripts]...
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

require=false
if [[ "${1:-}" == --require ]]; then
  require=true
  shift
fi
checks=("$@")
[[ ${#checks[@]} -gt 0 ]] || checks=(actionlint shellcheck typos zizmor scripts)

failed=()
run() {
  local name=$1 bin=$2
  shift 2
  if ! command -v "$bin" >/dev/null; then
    if $require; then
      echo "$name: $bin not installed" >&2
      failed+=("$name")
    else
      echo "$name: skipped ($bin not installed)"
    fi
    return
  fi
  if "$@"; then echo "$name: ok"; else failed+=("$name"); fi
}

for c in "${checks[@]}"; do
  case "$c" in
    # actionlint also runs shellcheck over every `run:` block when shellcheck is on PATH.
    actionlint) run actionlint actionlint actionlint ;;
    # A few files per process, one process per core. Every process also gets the scripts that a
    # `# shellcheck source=` line names, since shellcheck follows `source` only to a file it was given.
    # Not -x: that follows any file, also one no check reads.
    shellcheck)
      sourced=()
      while IFS= read -r f; do sourced+=("$f"); done < <(
        git grep -hE '^[[:space:]]*# shellcheck source=' -- '*.sh' | sed 's/.*source=//' | grep '\.sh$' | sort -u)
      run shellcheck shellcheck bash -c \
        'git ls-files -z "*.sh" | xargs -0 -n 8 -P "$(getconf _NPROCESSORS_ONLN)" shellcheck "$@"' - ${sourced[@]+"${sourced[@]}"}
      ;;
    typos) run typos typos typos ;;
    # Medium and above fail. Offline: the online audits need read access to every action's
    # repository, which a private action (e.g. tinkworks/waaagh) denies to a workflow token.
    zizmor) run zizmor zizmor zizmor --offline --quiet --min-severity medium .github/workflows ;;
    # All at once: each works in a temporary directory of its own.
    scripts)
      tests=()
      for t in scripts/*.test.sh scripts/*/*.test.sh; do tests+=("${t#scripts/}=$t"); done
      # No binary (exit 1, 2 or 3 of pinned-binary.sh, which says why) fails the check: nothing ran.
      if one_unit=$(scripts/ci/pinned-binary.sh tinkworks/one-unit); then
        run scripts bash env -u GITHUB_ACTIONS "$one_unit" run --parallel "${tests[@]}"
      else
        failed+=(scripts)
      fi
      ;;
    *)
      echo "unknown check: $c" >&2
      exit 2
      ;;
  esac
done

if [[ ${#failed[@]} -gt 0 ]]; then
  echo "failed: ${failed[*]}" >&2
  exit 1
fi
