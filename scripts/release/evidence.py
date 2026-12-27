#!/usr/bin/env python3
"""Which main commits are green on every workflow a release waits for (ci/release-evidence.txt).

    evidence.py --tip SHA --commits FILE [--require SHA] [--wait-minutes N] [--poll-seconds N]

Writes main's first-parent commits to FILE, the tip first, one a line as `release-plan pick` reads
them: `<sha> <unix time> <status>`. The status is success only when every workflow passed. Only
runs on main at exactly that commit count, by their latest attempt: a run started by hand, or a
later commit's green run, says nothing about this one, and a cancelled run is no evidence.

The push's run decides. On a busy main it is often cancelled while pending; then a scheduled run of
an `always` workflow at that commit counts instead (docs/ci.md, "The hourly sample").

It waits up to --wait-minutes for the tip's own runs. Env: GITHUB_REPOSITORY, and gh's token.
Exit 2: it can't read a fact. It never guesses one.
"""

import argparse
import json
import os
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
# How many commits `pick` can choose from. Its own limits decide how far back it may go.
LISTED = 100
# GitHub starts a push's runs a moment after the push: until then a missing run isn't an answer.
START_SECONDS = 300
# The first of these that a workflow has is the commit's status.
WORST_FIRST = ["failure", "cancelled", "none", "pending", "success"]
DECIDED = ("failure", "success")


def workflows(text):
    """The workflows that count, as {file: "always" | "paths"}."""
    found = {}
    for line in text.splitlines():
        words = line.split("#")[0].split()
        if not words:
            continue
        if len(words) != 2 or words[1] not in ("always", "paths", "no"):
            sys.exit(f"evidence.py: ci/release-evidence.txt: can't read {line!r}")
        if words[1] != "no":
            found[words[0]] = words[1]
    if not found:
        sys.exit("evidence.py: ci/release-evidence.txt names no workflow that counts")
    return found


def verdict(run):
    if run["status"] != "completed":
        return "pending"
    conclusion = run["conclusion"]
    if conclusion in ("success", "cancelled"):
        return conclusion
    return "none" if conclusion in ("skipped", "neutral") else "failure"


def statuses(shas, kinds, runs):
    """Each commit's {workflow: status}. `shas` is newest first, `runs` {workflow: {sha: status}}."""
    result = [{} for _ in shas]
    for name, kind in kinds.items():
        last = "none"
        for i in range(len(shas) - 1, -1, -1):
            own = runs[name].get(shas[i])
            if kind == "always":
                last = own or "none"
            elif own:
                last = own
            result[i][name] = last
    return result


def overall(status):
    return next(s for s in WORST_FIRST if s in status.values())


def output(*command):
    done = subprocess.run(command, capture_output=True, text=True, check=False)
    if done.returncode:
        print(f"evidence.py: {' '.join(command[:3])}: {done.stderr.strip()}", file=sys.stderr)
        sys.exit(2)
    return done.stdout


def list_runs(name, event):
    """[(sha, status)], newest first."""
    path = f"repos/{os.environ['GITHUB_REPOSITORY']}/actions/workflows/{name}/runs"
    page = json.loads(output("gh", "api", f"{path}?branch=main&event={event}&per_page=100"))
    return [(run["head_sha"], verdict(run)) for run in page["workflow_runs"]]


def read_runs(name, kind):
    runs = {}
    # Newest first: a second run at the same commit is older.
    for sha, status in list_runs(name, "push"):
        runs.setdefault(sha, status)
    # With a path filter, no run means nothing to check: a nightly run (Miri's) must not decide there.
    if kind != "always":
        return runs
    samples = {}
    # A quiet main is sampled again and again: the newest finished run counts, not one still going.
    for sha, status in list_runs(name, "schedule"):
        if sha not in samples or (samples[sha] not in DECIDED and status in DECIDED):
            samples[sha] = status
    for sha, status in samples.items():
        if runs.get(sha, "none") in ("none", "cancelled"):
            runs[sha] = status
    return runs


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--tip", required=True)
    parser.add_argument("--commits", required=True)
    parser.add_argument("--require", default="")
    parser.add_argument("--wait-minutes", type=float, default=0)
    parser.add_argument("--poll-seconds", type=float, default=60)
    args = parser.parse_args()

    kinds = workflows((ROOT / "ci/release-evidence.txt").read_text())
    log = output("git", "-C", str(ROOT), "log", "--first-parent", "--format=%H %ct", args.tip)
    commits = [line.split() for line in log.splitlines()]
    shas = [sha for sha, _ in commits]

    start = time.monotonic()
    while True:
        each = statuses(shas, kinds, {name: read_runs(name, kind) for name, kind in kinds.items()})
        tip, waited = overall(each[0]), time.monotonic() - start
        starting = tip == "none" and waited < START_SECONDS
        if not (tip == "pending" or starting) or waited >= args.wait_minutes * 60:
            break
        print(f"the tip's runs aren't done: {each[0]}", file=sys.stderr, flush=True)
        time.sleep(args.poll_seconds)

    listed = max(LISTED, shas.index(args.require) + 1 if args.require in shas else 0)
    lines = []
    for (sha, when), status in list(zip(commits, each, strict=True))[:listed]:
        lines.append(f"{sha} {when} {overall(status)}\n")
    Path(args.commits).write_text("".join(lines))
    # What stood in the way, down to the first green commit.
    for sha, status in zip(shas[:listed], each[:listed], strict=True):
        print(f"{sha[:12]} {overall(status)}: " + ", ".join(f"{k} {v}" for k, v in status.items()))
        if overall(status) == "success":
            break


if __name__ == "__main__":
    main()
