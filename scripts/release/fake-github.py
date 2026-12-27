#!/usr/bin/env python3
"""A stand-in for `gh`, for green.test.sh: the calls that green.sh, evidence.py and release-plan make; any
other one fails. The repository is a real bare one, $HUB/origin.git, so a commit, tag or tree made here is
one git can read. The rest is JSON in $HUB:

  runs.json     {workflow file: [run, ...]}, newest first
  run-<id>.json  the run that a lock names
  pulls.json    [{"number", "head", "title", "labels"}]
  calls         every call's arguments, one a line, for what green.sh asks but never reads
"""

import json
import os
import re
import subprocess
import sys
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

hub = Path(os.environ["HUB"])
args = sys.argv[1:]
with (hub / "calls").open("a") as calls:
    calls.write(" ".join(args).replace("\n", " ") + "\n")


def no(message):
    sys.exit(f"gh: {message}")


def git(*command, data=None):
    env = os.environ | {
        "GIT_DIR": str(hub / "origin.git"),
        **{f"GIT_{who}_{what}": value for who in ("AUTHOR", "COMMITTER") for what, value in (("NAME", "gh"), ("EMAIL", "gh@example.invalid"))},
    }
    env.pop("GIT_INDEX_FILE", None)
    done = subprocess.run(["git", *command], input=data, capture_output=True, text=True, env=env, check=False)
    if done.returncode:
        no(done.stderr)
    return done.stdout.strip()


def load(name, default):
    path = hub / name
    return json.loads(path.read_text()) if path.exists() else default


if args[:2] == ["run", "rerun"]:
    sys.exit(0)
if args[:1] != ["api"]:
    no(f"unknown call {args}")

method, path, jq, fields, body = None, None, None, {}, None
rest = args[1:]
while rest:
    word = rest.pop(0)
    if word in ("-X", "--method"):
        method = rest.pop(0)
    elif word in ("-f", "-F"):
        key, value = rest.pop(0).split("=", 1)
        fields[key] = value
    elif word == "--jq":
        jq = rest.pop(0)
    elif word == "--input":
        rest.pop(0)
        body = json.load(sys.stdin)
    elif word == "--paginate":
        pass
    elif word in ("-H", "--header"):
        rest.pop(0)
    elif word.startswith("-"):
        no(f"unknown option {word}")
    else:
        path = word
method = method or ("POST" if fields or body else "GET")
body = body or fields
repository = f"repos/{os.environ['GITHUB_REPOSITORY']}"
url = urlsplit(path)
query = {key: values[0] for key, values in parse_qs(url.query).items()}
call = f"{method} {url.path.removeprefix(repository).lstrip('/')}"


def ref_object(name):
    sha = git("rev-parse", name)
    return {"ref": name, "object": {"sha": sha, "type": git("cat-file", "-t", sha)}}


def commit_json(sha):
    message = git("log", "-1", "--format=%B", sha)
    parents = git("log", "-1", "--format=%P", sha).split()
    return {"sha": sha, "message": message, "tree": {"sha": git("rev-parse", f"{sha}^{{tree}}")}, "parents": [{"sha": p} for p in parents]}


if call == "GET ":
    answer = {"node_id": "R_1"}
elif found := re.fullmatch(r"GET git/matching-refs/(.+)", call):
    names = git("for-each-ref", "--format=%(refname)").split()
    answer = [ref_object(name) for name in names if name.startswith(f"refs/{found[1]}")]
elif found := re.fullmatch(r"GET git/commits/(\w+)", call):
    answer = commit_json(found[1])
elif found := re.fullmatch(r"GET git/tags/(\w+)", call):
    head, message = git("cat-file", "tag", found[1]).split("\n\n", 1)
    answer = {"message": message, "object": {"sha": head.split()[1], "type": "commit"}}
elif found := re.fullmatch(r"GET contents/(.+)", call):
    print(git("show", f"{query['ref']}:{found[1]}"))
    sys.exit(0)
elif found := re.fullmatch(r"GET actions/workflows/([\w.-]+)/runs", call):
    if query["event"] not in ("push", "schedule") or query["branch"] != "main":
        no("only main's push and scheduled runs count")
    runs = [run for run in load("runs.json", {}).get(found[1], []) if run["event"] == query["event"]]
    answer = {"workflow_runs": [run for run in runs if query.get("head_sha", run["head_sha"]) == run["head_sha"]]}
elif found := re.fullmatch(r"GET actions/runs/(\d+)", call):
    answer = load(f"run-{found[1]}.json", None) or no("Not Found (HTTP 404)")
elif re.fullmatch(r"GET actions/runs/\d+/jobs", call):
    answer = {"jobs": [{"name": "bump", "id": 77}]}
elif call == "POST git/trees":
    os.environ["GIT_INDEX_FILE"] = str(hub / "index")
    index = {"GIT_INDEX_FILE": str(hub / "index"), "GIT_DIR": str(hub / "origin.git")}
    lines = git("ls-tree", "-r", body["base_tree"]).splitlines()
    files = {line.split("\t")[1]: line.split("\t")[0].split() for line in lines}
    for entry in body["tree"]:
        if "sha" in entry and entry["sha"] is None:
            del files[entry["path"]]
        else:
            files[entry["path"]] = [entry["mode"], "blob", git("hash-object", "-w", "--stdin", data=entry["content"])]
    listed = "".join(f"{mode} {sha}\t{name}\n" for name, (mode, _, sha) in files.items())
    done = subprocess.run(["git", "update-index", "--index-info"], input=listed, text=True, env=os.environ | index, check=True)
    tree = subprocess.run(["git", "write-tree"], capture_output=True, text=True, env=os.environ | index, check=True)
    (hub / "index").unlink()
    answer = {"sha": tree.stdout.strip()}
elif call == "POST git/commits":
    parents = [word for parent in body["parents"] for word in ("-p", parent)]
    answer = {"sha": git("commit-tree", *parents, "-m", body["message"], body["tree"])}
elif call == "POST git/tags":
    tag = f"object {body['object']}\ntype commit\ntag {body['tag']}\ntagger gh <gh@example.invalid> 1767225600 +0000\n\n{body['message']}\n"
    answer = {"sha": git("mktag", data=tag)}
elif call == "POST git/refs":
    if git("for-each-ref", body["ref"]):
        no("Reference already exists (HTTP 422)")
    git("update-ref", body["ref"], body["sha"])
    answer = {}
elif found := re.fullmatch(r"PATCH git/(refs/heads/.+)", call):
    git("update-ref", found[1], body["sha"])
    answer = {}
elif call == "POST graphql" or path == "graphql":
    name = re.search(r'name: "([^"]+)"', body["query"])[1]
    git("update-ref", "-d", name, body["before"])
    answer = {}
elif call == "GET pulls":
    answer = [pull for pull in load("pulls.json", []) if query["head"].endswith(f":{pull['head']}")]
elif call == "POST pulls":
    pulls = load("pulls.json", [])
    answer = {"number": 100 + len(pulls), "head": body["head"], "title": body["title"], "labels": []}
    (hub / "pulls.json").write_text(json.dumps([*pulls, answer]))
elif found := re.fullmatch(r"(PATCH pulls|POST issues)/(\d+)(/labels)?", call):
    pulls = load("pulls.json", [])
    pull = next(pull for pull in pulls if pull["number"] == int(found[2]))
    if found[3]:
        pull["labels"].append(body["labels[]"])
    else:
        pull["title"] = body["title"]
    (hub / "pulls.json").write_text(json.dumps(pulls))
    answer = pull
else:
    no(f"unknown call {call}")

text = json.dumps(answer)
if jq is not None:
    text = subprocess.run(["jq", "-r", jq], input=text, capture_output=True, text=True, check=True).stdout.rstrip("\n")
if text:
    print(text)
