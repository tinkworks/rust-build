#!/usr/bin/env bash
# Per-commit evidence on a busy main (#299): the hourly sample no push can cancel, and
# newest-green.sh. Offline: reads the workflow files, and `gh` is a stub with saved answers.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
wf=$(cd "$here/../../.github/workflows" && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
fail=0
bad() {
  echo "FAIL: $*" >&2
  fail=1
}

# 1. ci.yml samples main on a schedule, and only pushes, pull requests and the queue share a group.
grep -qE '^  schedule:' "$wf/ci.yml" || bad "ci.yml has no schedule: a busy main gets no sampled run"
own=$(sed -nE "s/^  group: ci-\\$\{\{ contains\(fromJSON\('(\[[^]]*\])'\), github\.event_name\) && github\.run_id \|\| github\.ref \}\}$/\1/p" "$wf/ci.yml")
[[ "$(jq -c sort <<<"${own:-null}" 2>/dev/null)" == '["repository_dispatch","schedule","workflow_dispatch"]' ]] ||
  bad "ci.yml: the events whose runs get a group of their own are ${own:-unreadable}: a push could cancel a sample"
grep -qxF "  cancel-in-progress: \${{ github.event_name == 'pull_request' }}" "$wf/ci.yml" ||
  bad "ci.yml cancels more than a pull request's superseded runs"

# 2. The title newest-green.sh looks for is the one ci-dispatch.yml gives its runs.
grep -qxF "run-name: CI \${{ inputs.jobs || github.event.client_payload.jobs || 'all' }} at \${{ inputs.ref || github.event.client_payload.ref || github.ref_name }}" \
  "$wf/ci-dispatch.yml" || bad "ci-dispatch.yml's run-name changed: newest-green.sh finds earlier dispatches by it"

# 3. newest-green.sh, by case.
culprit=$(printf 'c%.0s' {1..40})
parent=$(printf 'a%.0s' {1..40})
mkdir "$scratch/bin"
cat >"$scratch/bin/gh" <<'STUB'
#!/usr/bin/env bash
# gh api [-X POST] <path> [--jq filter] [-f k=v]...: answers from $ANSWERS/<kind>.json, logs a POST.
set -euo pipefail
shift
filter=. post=false path="" fields=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -X) post=true; shift 2 ;;
    --jq) filter=$2; shift 2 ;;
    -f) fields+=" $2"; shift 2 ;;
    *) path=$1; shift ;;
  esac
done
if $post; then echo "$path$fields" >>"$ANSWERS/posted"; exit 0; fi
case "$path" in
  repos/o/r/compare/*...main) kind=compare ;;
  repos/o/r/commits/*) kind=commit ;;
  repos/o/r/actions/workflows/ci.yml/runs\?*head_sha="$PARENT"*) kind=runs ;;
  repos/o/r/actions/workflows/ci-dispatch.yml/runs\?*) kind=dispatched ;;
  *) echo "gh stub: unexpected $path" >&2; exit 1 ;;
esac
jq -r "$filter" "$ANSWERS/$kind.json"
STUB
chmod +x "$scratch/bin/gh"

reset() {
  rm -f "$scratch/posted"
  echo '{"status":"ahead"}' >"$scratch/compare.json"
  echo "{\"parents\":[{\"sha\":\"$parent\"}]}" >"$scratch/commit.json"
  echo '{"workflow_runs":[]}' | tee "$scratch/runs.json" >"$scratch/dispatched.json"
  printf 'report\n<!-- explain-red verdict: CI culprit %s -->\n' "$culprit" >"$scratch/report.md"
}
# case_ <name> <exit status> <dispatched: yes|no> <text in the output>
case_() {
  local name=$1 want=$2 dispatched=$3 text=$4 out status=0 posted=""
  out=$(PATH="$scratch/bin:$PATH" ANSWERS="$scratch" PARENT="$parent" GH_REPO=o/r "$here/newest-green.sh" "$scratch/report.md" 2>&1) || status=$?
  [[ "$status" == "$want" ]] || bad "$name: exit $status, not $want: $out"
  [[ "$out" == *"$text"* ]] || bad "$name: no \"$text\" in: $out"
  [[ ! -f "$scratch/posted" ]] || posted=$(cat "$scratch/posted")
  if [[ "$dispatched" == yes ]]; then
    [[ "$posted" == "repos/o/r/dispatches event_type=ci client_payload[jobs]=all client_payload[ref]=$parent" ]] ||
      bad "$name: dispatched [$posted]"
  elif [[ -n "$posted" ]]; then
    bad "$name: dispatched [$posted], wanted nothing"
  fi
}

reset
case_ culprit 0 yes "the commit before ccccccccc"
reset
echo '{"workflow_runs":[{"event":"pull_request","html_url":"u1"}]}' >"$scratch/runs.json"
case_ "only a pull request's run passed there" 0 yes "running all of CI"
for event in push schedule; do
  reset
  echo "{\"workflow_runs\":[{\"event\":\"$event\",\"html_url\":\"u1\"}]}" >"$scratch/runs.json"
  case_ "a $event run passed there" 0 no "already passed at aaaaaaaaa"
done
for conclusion in null '"failure"' '"success"'; do
  reset
  echo "{\"workflow_runs\":[{\"display_title\":\"CI all at $parent\",\"conclusion\":$conclusion,\"html_url\":\"u2\"}]}" >"$scratch/dispatched.json"
  case_ "dispatched before ($conclusion)" 0 no "already dispatched at aaaaaaaaa"
done
reset
echo "{\"workflow_runs\":[{\"display_title\":\"CI all at $parent\",\"conclusion\":\"cancelled\"},{\"display_title\":\"CI test at $parent\",\"conclusion\":\"success\"}]}" >"$scratch/dispatched.json"
case_ "only a cancelled dispatch and a subset" 0 yes "running all of CI"
reset
echo '{"status":"diverged"}' >"$scratch/compare.json"
case_ "a commit that isn't on main" 1 no "isn't on main"
reset
echo '{"parents":[]}' >"$scratch/commit.json"
case_ "the first commit" 0 no "is the first commit"
for verdict in "CI flaky $culprit" "CI outside $culprit" "Hosts culprit $culprit" "CI culprit abc" "CI culprit $culprit; x"; do
  reset
  printf '<!-- explain-red verdict: %s -->\n' "$verdict" >"$scratch/report.md"
  case_ "verdict [$verdict]" 0 no "nothing to run"
done
reset
echo '**explain-red failed**: it stopped' >"$scratch/report.md"
case_ "no verdict" 0 no "no verdict"

[[ $fail == 0 ]] && echo "newest-green: ok"
exit $fail
