#!/usr/bin/env python3
"""Benchmarks for the cargo cache spike: one machine, real builds, the CI jobs' own commands.

  bench.py setup  <project>                      clone, fetch crates, build the tools
  bench.py cold   <project> <job>                cold build; where the bytes are; pack with every strategy
  bench.py matrix <project> <job> [--strategies a,b] [--edits x,y]
                                                 restore + one edit + rebuild, per strategy
  bench.py why    <project> <job> <strategy>     what cargo rebuilds after a restore, and why
  bench.py history <project> <job> [--commits N] 10 commits in a row, per strategy: time and stored bytes

Every record is one JSON line in results/<project>-<job>.jsonl: the machine, the date, the command.
Paths come from $BENCH_ROOT (default ~/ucache-bench); tools from $UCACHE and $CI_SETUP.
Stdlib only.
"""
import json
import os
import re
import shutil
import statistics
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = Path(os.environ.get("BENCH_ROOT", str(Path.home() / "ucache-bench")))
UCACHE = os.environ.get("UCACHE", str(HERE.parent / "target" / "release" / "ucache"))
CI_SETUP = os.environ.get("CI_SETUP", "ci-setup")
RESULTS = HERE / "results"
PROJECTS = json.loads((HERE / "projects.json").read_text())
COMPILE = re.compile(r"^\s+(Compiling|Checking|Documenting) (\S+) v(\S+)")


def machine():
    cpu = next((l.split(":", 1)[1].strip() for l in open("/proc/cpuinfo") if l.startswith("model name")), "?")
    mem = next((int(l.split()[1]) // 1024 for l in open("/proc/meminfo") if l.startswith("MemTotal")), 0)
    return f"{os.cpu_count()} vCPU {cpu}, {mem} MB RAM, {os.uname().sysname} {os.uname().release}"


def cpu_times():
    """Jiffies of the host's cpu line: user+nice+system, idle, steal (time the hypervisor gave to others)."""
    f = open("/proc/stat").readline().split()[1:]
    v = [int(x) for x in f]
    return {"busy": v[0] + v[1] + v[2], "idle": v[3] + v[4], "steal": v[7] if len(v) > 7 else 0}


def sh(cmd, cwd=None, env=None, log=None):
    """Runs a shell command, returns seconds, exit status and its output; the output goes to `log` too."""
    full = dict(os.environ)
    full.update(env or {})
    if "CARGO_TARGET_DIR" not in (env or {}):
        full.pop("CARGO_TARGET_DIR", None)
    t0 = time.monotonic()
    p = subprocess.run(["bash", "-c", cmd], cwd=cwd, env=full, capture_output=True, text=True)
    secs = time.monotonic() - t0
    out = p.stdout + p.stderr
    if log:
        Path(log).parent.mkdir(parents=True, exist_ok=True)
        Path(log).write_text(f"$ {cmd}\n{out}")
    return {"secs": secs, "rc": p.returncode, "out": out}


def must(cmd, **kw):
    r = sh(cmd, **kw)
    if r["rc"] != 0:
        raise SystemExit(f"failed ({r['rc']}): {cmd}\n{r['out'][-3000:]}")
    return r


def du(path):
    r = sh(f"du -sk --apparent-size {path} | cut -f1")
    return int(r["out"].strip() or 0) * 1024


class Project:
    def __init__(self, name):
        self.name = name
        self.c = PROJECTS[name]
        self.work = ROOT / "work" / name
        self.mirror = ROOT / "git" / f"{name}.git"
        self.env = dict(self.c["env"])
        self.members = None

    def checkout(self, sha=None):
        sha = sha or self.c["base"]
        shutil.rmtree(self.work, ignore_errors=True)
        self.work.parent.mkdir(parents=True, exist_ok=True)
        must(f"git clone -q --no-hardlinks --no-checkout {self.mirror} {self.work} && git -C {self.work} checkout -q {sha}")

    def cargo_env(self, target, extra=None):
        e = dict(self.env)
        e["CARGO_TARGET_DIR"] = str(target)
        e["CARGO_TERM_COLOR"] = "never"
        e.update(extra or {})
        return e

    def fetch(self):
        must("cargo fetch --locked", cwd=self.work, env=self.env)

    def member_names(self):
        if self.members is None:
            r = must("cargo metadata --format-version 1 --no-deps --locked", cwd=self.work, env=self.env)
            self.members = {p["name"] for p in json.loads(r["out"].split("\n", 1)[0] if r["out"].startswith("{") else r["out"][r["out"].index("{"):])["packages"]}
        return self.members

    def run_job(self, job, target, extra_env=None, label="", messages=False, logdir=None):
        """The job's commands in order, in one target directory; per command: seconds, units compiled."""
        out = []
        members = self.member_names()
        for i, c in enumerate(self.c["jobs"][job]):
            cmd = c["cmd"]
            env = self.cargo_env(target, dict(c.get("env", {}), **(extra_env or {})))
            log = (logdir or ROOT / "logs") / f"{self.name}-{job}-{label}-{c['name']}.log"
            c0 = cpu_times()
            r = sh(cmd, cwd=self.work, env=env, log=log)
            c1 = cpu_times()
            total = sum(c1.values()) - sum(c0.values())
            steal = round(100 * (c1["steal"] - c0["steal"]) / total, 1) if total else 0.0
            compiled = [m.group(2) for l in r["out"].splitlines() if (m := COMPILE.match(l))]
            out.append({
                "name": c["name"], "secs": round(r["secs"], 2), "rc": r["rc"],
                "steal_pct": steal, "units": len(compiled), "workspace_units": sum(1 for n in compiled if n in members),
                "log": str(log),
            })
            if r["rc"] != 0:
                print(f"  !! {c['name']} failed ({r['rc']}); see {log}", file=sys.stderr)
        return out

    def edit(self, kind, n=1, job=None):
        """Apply an edit to the checkout. `leaf` and `central` append a function to a crate's root file."""
        if kind == "none":
            return
        if kind.startswith("bump:"):
            crate, ver = kind[5:].split("=")
            must(f"cargo update --locked -p {crate} --precise {ver} 2>&1 || cargo update -p {crate} --precise {ver}", cwd=self.work, env=self.env)
            self.fetch()
            return
        which, shape = kind.split("-")
        path = self.work / self.c.get("edits", {}).get(job, self.c)[which]
        probe = f"ucache_probe_{n}"
        if shape == "body":
            text = f'#[expect(dead_code, reason = "benchmark probe")]\nfn {probe}() -> u32 {{\n    {n}\n}}\n\n'
        else:
            text = f"/// Benchmark probe.\n#[must_use]\npub const fn {probe}() -> u32 {{\n    {n}\n}}\n\n"
        # After the file's leading inner attributes and `//!` docs, so that no item follows a test module.
        lines = path.read_text().splitlines(keepends=True)
        at = 0
        while at < len(lines) and (lines[at].startswith(("//!", "#![")) or not lines[at].strip()):
            at += 1
        lines.insert(at, text)
        path.write_text("".join(lines))


# ---------------------------------------------------------------- strategies


class Archive:
    """What the jobs do today: one tar.zst of the target directory, the workspace's own units left out."""
    name = "archive"

    def __init__(self, p, job):
        self.p, self.job = p, job
        self.file = ROOT / "archives" / f"{p.name}-{job}.tzst"

    def trim(self, target):
        c = self.p.c
        if "trim_today" in c:
            cmd = c["trim_today"].format(target=target)
            must(cmd, cwd=self.p.work, env=self.p.cargo_env(target))
        else:
            # simee: the job's commands again as JSON, then `ci-setup prune`, as its workflow does.
            msgs = []
            for i, cc in enumerate(c["jobs"][self.job]):
                cmd = cc["cmd"].replace("cargo nextest run", "cargo test").replace(" --cargo-profile ci --no-run", " --profile ci --no-run")
                if " -- " in cmd:
                    cmd = cmd.replace(" -- ", " --message-format=json -- ", 1)
                else:
                    cmd += " --message-format=json"
                f = ROOT / "logs" / f"{self.p.name}-{self.job}-prune-{i}.json"
                r = sh(f"{cmd} > {f}", cwd=self.p.work, env=self.p.cargo_env(target, cc.get("env")))
                msgs.append(str(f))
            must(f"{CI_SETUP} prune --profile-dir {target}/{c['profile']} {' '.join(msgs)}", cwd=self.p.work, env=self.p.cargo_env(target))

    def save(self, target):
        self.file.parent.mkdir(parents=True, exist_ok=True)
        self.file.unlink(missing_ok=True)
        r = must(f"tar -C {target} -cf - . | zstd -q -T0 -3 -o {self.file}")
        return {"secs": r["secs"], "bytes": self.file.stat().st_size, "raw_bytes": du(target)}

    def restore(self, target):
        shutil.rmtree(target, ignore_errors=True)
        target.mkdir(parents=True)
        r = must(f"zstd -dc -T0 {self.file} | tar -x -C {target}")
        return {"secs": r["secs"]}

    def env(self):
        return {}


class Ucache:
    name = "ucache"

    def __init__(self, p, job, net=None):
        self.p, self.job = p, job
        self.store = ROOT / "stores" / f"{p.name}-{job}"
        self.net = net or ""

    def args(self, target):
        return f"--target-dir {target} --manifest-dir {self.p.work} --store {self.store} --scope local --job {self.job} --json"

    def save(self, target, extra=""):
        self.store.parent.mkdir(parents=True, exist_ok=True)
        r = must(f"{UCACHE} save {self.args(target)} {extra}", cwd=self.p.work, env=self.p.env)
        rep = json.loads(r["out"][r["out"].index("{"):])
        return {"secs": r["secs"], "report": rep, "bytes": rep["new_blob_bytes"]}

    def restore(self, target):
        shutil.rmtree(target, ignore_errors=True)
        target.mkdir(parents=True)
        r = must(f"{UCACHE} restore {self.args(target)} {self.net}", cwd=self.p.work, env=self.p.env)
        rep = json.loads(r["out"][r["out"].index("{"):])
        return {"secs": r["secs"], "report": rep}

    def env(self):
        return {}


class Sccache:
    name = "sccache"

    def __init__(self, p, job):
        self.p, self.job = p, job
        self.dir = ROOT / "sccache" / f"{p.name}-{job}"
        self.file = ROOT / "archives" / f"{p.name}-{job}-sccache.tzst"

    def env(self):
        return {"RUSTC_WRAPPER": "sccache", "SCCACHE_DIR": str(self.dir), "SCCACHE_CACHE_SIZE": "30G", "SCCACHE_IDLE_TIMEOUT": "0"}

    def start(self):
        sh("sccache --stop-server", env=self.env())
        must("sccache --start-server", env=self.env())
        sh("sccache --zero-stats", env=self.env())

    def stats(self):
        r = sh("sccache --show-stats --stats-format json", env=self.env())
        try:
            s = json.loads(r["out"][r["out"].index("{"):])["stats"]
        except Exception:
            return {}
        hits = sum(s.get("cache_hits", {}).get("counts", {}).values())
        miss = sum(s.get("cache_misses", {}).get("counts", {}).values())
        return {"hits": hits, "misses": miss, "not_cacheable": s.get("requests_not_cacheable", 0), "unsupported": s.get("requests_not_compile", 0)}

    def save_archive(self):
        """The sccache directory as one archive, how a job without sccache's own cloud backends keeps it."""
        sh("sccache --stop-server", env=self.env())
        self.file.parent.mkdir(parents=True, exist_ok=True)
        self.file.unlink(missing_ok=True)
        r = must(f"tar -C {self.dir} -cf - . | zstd -q -T0 -3 -o {self.file}")
        return {"secs": r["secs"], "bytes": self.file.stat().st_size, "raw_bytes": du(self.dir)}

    def restore_archive(self):
        sh("sccache --stop-server", env=self.env())
        shutil.rmtree(self.dir, ignore_errors=True)
        self.dir.mkdir(parents=True)
        r = must(f"zstd -dc -T0 {self.file} | tar -x -C {self.dir}")
        return {"secs": r["secs"]}


def record(project, job, rec):
    RESULTS.mkdir(exist_ok=True)
    rec = dict(rec, project=project, job=job, machine=machine(), date=time.strftime("%Y-%m-%d"))
    with open(RESULTS / f"{project}-{job}.jsonl", "a") as f:
        f.write(json.dumps(rec) + "\n")
    return rec


def build_tools():
    must("cargo build --release", cwd=HERE.parent, env={"CARGO_TARGET_DIR": str(Path(UCACHE).parent.parent)})


# ---------------------------------------------------------------- commands


def cmd_setup(name):
    p = Project(name)
    ROOT.mkdir(parents=True, exist_ok=True)
    if not p.mirror.exists():
        must(f"git clone -q --bare --depth 80 {p.c['repo']} {p.mirror}")
    p.checkout()
    p.fetch()
    print(f"{name}: checkout at {p.c['base']}")


def cmd_cold(name, job):
    p = Project(name)
    target = ROOT / "target" / f"{name}-{job}-cold"
    shutil.rmtree(target, ignore_errors=True)
    p.checkout()
    p.fetch()
    cmds = p.run_job(job, target, label="cold")
    cold_secs = sum(c["secs"] for c in cmds)
    stats = json.loads(must(f"{UCACHE} stats --json --target-dir {target} --manifest-dir {p.work}", cwd=p.work, env=p.env)["out"])
    rec = {"scenario": "cold", "cmds": cmds, "secs": round(cold_secs, 1), "target_bytes": du(target), "parts": stats["parts"], "layout": stats["layout"]}
    # ucache first: it keeps the workspace's units too.
    uc = Ucache(p, job)
    shutil.rmtree(uc.store, ignore_errors=True)
    rec["ucache_save"] = uc.save(target)
    # the archive of today trims the target as the job does, so it goes last.
    ar = Archive(p, job)
    t0 = time.monotonic()
    ar.trim(target)
    rec["archive_trim_secs"] = round(time.monotonic() - t0, 1)
    rec["archive_save"] = ar.save(target)
    print(json.dumps(record(name, job, rec))[:2000])


def apply_strategy_restore(p, job, strategy, target):
    if strategy == "archive-full":
        # The archive as it would be if the job did not clean the workspace's own units first.
        full = ROOT / "archives" / f"{p.name}-{job}-full.tzst"
        if not full.exists():
            must(f"tar -C {ROOT}/kept/{p.name}-{job}/target -cf - . | zstd -q -T0 -3 -o {full}")
        shutil.rmtree(target, ignore_errors=True)
        target.mkdir(parents=True)
        return {"secs": must(f"zstd -dc -T0 {full} | tar -x -C {target}")["secs"]}
    if strategy == "archive":
        return Archive(p, job).restore(target)
    if strategy == "ucache":
        return Ucache(p, job).restore(target)
    shutil.rmtree(target, ignore_errors=True)
    target.mkdir(parents=True)
    return {"secs": 0.0}


def cmd_matrix(name, job, strategies, edits, repeat=1):
    p = Project(name)
    for edit in edits:
        for strategy in strategies:
            for rep in range(repeat):
                target = ROOT / "target" / f"{name}-{job}-run"
                shutil.rmtree(target, ignore_errors=True)
                if strategy == "kept":
                    # A warm slot: the cold build's checkout and target, as they were, then the edit.
                    shutil.rmtree(p.work, ignore_errors=True)
                    must(f"cp -a {ROOT}/kept/{name}-{job}/work {p.work} && cp -a {ROOT}/kept/{name}-{job}/target {target}")
                    restore = {"secs": 0.0}
                    extra = {}
                else:
                    p.checkout()
                    extra = {}
                    if strategy == "sccache":
                        sc = Sccache(p, job)
                        restore = sc.restore_archive()
                        sc.start()
                        extra = sc.env()
                    else:
                        restore = apply_strategy_restore(p, job, strategy, target)
                p.edit(edit, n=rep + 1, job=job)
                p.fetch()
                cmds = p.run_job(job, target, extra_env=extra, label=f"{strategy}-{edit}")
                rec = {"scenario": "matrix", "strategy": strategy, "edit": edit, "restore": restore, "cmds": cmds,
                       "build_secs": round(sum(c["secs"] for c in cmds), 1),
                       "units": sum(c["units"] for c in cmds), "workspace_units": sum(c["workspace_units"] for c in cmds)}
                if strategy == "sccache":
                    rec["sccache"] = Sccache(p, job).stats()
                if strategy == "ucache":
                    rec["restore"] = {k: v for k, v in restore.items()}
                print(json.dumps(record(name, job, rec))[:600])
                shutil.rmtree(target, ignore_errors=True)  # the disk is small: keep one run's target at a time


def cmd_keep(name, job):
    """Snapshot the cold build as a warm slot would keep it."""
    p = Project(name)
    target = ROOT / "target" / f"{name}-{job}-keep"
    shutil.rmtree(target, ignore_errors=True)
    p.checkout()
    p.fetch()
    cmds = p.run_job(job, target, label="keep")
    dest = ROOT / "kept" / f"{name}-{job}"
    shutil.rmtree(dest, ignore_errors=True)
    dest.mkdir(parents=True)
    must(f"cp -a {p.work} {dest}/work && mv {target} {dest}/target")
    print(f"kept {dest}: cold {sum(c['secs'] for c in cmds):.1f}s")


def cmd_sccache_cold(name, job):
    p = Project(name)
    sc = Sccache(p, job)
    shutil.rmtree(sc.dir, ignore_errors=True)
    target = ROOT / "target" / f"{name}-{job}-sccache"
    shutil.rmtree(target, ignore_errors=True)
    p.checkout()
    p.fetch()
    sc.start()
    cmds = p.run_job(job, target, extra_env=sc.env(), label="sccache-cold")
    stats = sc.stats()
    arch = sc.save_archive()
    rec = {"scenario": "sccache-cold", "cmds": cmds, "secs": round(sum(c["secs"] for c in cmds), 1), "sccache": stats, "archive": arch}
    print(json.dumps(record(name, job, rec))[:800])


REASON = re.compile(r"dirty: (\w+)(?:\((\w+))?")
ERROR = re.compile(r"fingerprint error for (\S+) v")
DIRTY = re.compile(r"fingerprint dirty for (\S+) v")


def cmd_why(name, job, strategy):
    """After a restore and no edit: which units cargo rebuilds, and the reason it gives."""
    p = Project(name)
    target = ROOT / "target" / f"{name}-{job}-why"
    p.checkout()
    p.fetch()
    restore = apply_strategy_restore(p, job, strategy, target)
    env = {"CARGO_LOG": "cargo::compiler::fingerprint=info,cargo::core::compiler::fingerprint=info"}
    cmds = p.run_job(job, target, extra_env=env, label=f"why-{strategy}")
    reasons = {}
    members = p.member_names()
    for c in cmds:
        cur = None
        for line in open(c["log"], errors="replace"):
            m = ERROR.search(line)
            if m:
                who = "workspace" if m.group(1) in members else "dependency"
                reasons.setdefault(f"{who}: no fingerprint on disk", set()).add(m.group(1))
                cur = None
                continue
            m = DIRTY.search(line)
            if m:
                cur = m.group(1)
                continue
            m = REASON.search(line)
            if m and cur:
                kind = m.group(1) + (f"/{m.group(2)}" if m.group(2) else "")
                who = "workspace" if cur in members else "dependency"
                key = f"{who}: {kind}"
                reasons.setdefault(key, set()).add(cur)
                cur = None
    rec = {"scenario": "why", "strategy": strategy, "restore": restore, "cmds": cmds,
           "reasons": {k: len(v) for k, v in sorted(reasons.items())},
           "examples": {k: sorted(v)[:4] for k, v in sorted(reasons.items())}}
    print(json.dumps(record(name, job, rec))[:1500])


def rust_commits(p, n):
    """The last n commits (oldest first) of the mirror's first-parent history that touch Rust or Cargo files, up to the base."""
    out = must(f"git -C {p.mirror} log --first-parent --format=%H -n 400 {p.c['base']} -- '*.rs' 'Cargo.toml' 'Cargo.lock'")["out"].split()
    return list(reversed(out[:n]))


def dep_key(p):
    """What ci-setup's deps key hashes: the toolchain file, Cargo.lock, every Cargo.toml and .cargo/config.toml."""
    import hashlib
    h = hashlib.sha256()
    files = sorted(
        str(f.relative_to(p.work))
        for pat in ("Cargo.lock", "rust-toolchain.toml", "**/Cargo.toml", ".cargo/config.toml", "**/.cargo/config.toml")
        for f in p.work.glob(pat) if "target" not in f.parts and ".git" not in f.parts
    )
    for f in sorted(set(files)):
        h.update(f.encode())
        h.update((p.work / f).read_bytes())
    return h.hexdigest()[:16]


def only(p, job, names):
    if names:
        p.c["jobs"][job] = [c for c in p.c["jobs"][job] if c["name"] in names]


def cmd_history(name, job, n, names, strategies):
    """n commits in a row, as a main branch would see them: per strategy, the restore, the build, the save, the bytes."""
    p = Project(name)
    only(p, job, names)
    commits = rust_commits(p, n + 1)
    first, rest = commits[0], commits[1:]
    subj = lambda c: must(f"git -C {p.mirror} log -1 --format=%s {c}")["out"].strip()[:90]
    state = {}
    # Every strategy starts from a build of the first commit, saved the way its own CI would.
    tdir = lambda s: ROOT / "target" / f"{name}-{job}-hist-{s}"
    for s in strategies:
        shutil.rmtree(tdir(s), ignore_errors=True)
    uc, ar, sc = Ucache(p, job), Archive(p, job), Sccache(p, job)
    if "ucache" in strategies:
        shutil.rmtree(uc.store, ignore_errors=True)
    if "sccache" in strategies:
        shutil.rmtree(sc.dir, ignore_errors=True)
    prev_key = None
    written = {s: 0 for s in strategies}
    live = {s: 0 for s in strategies}
    kept_p = None
    for i, c in enumerate([first] + rest):
        rec = {"scenario": "history", "step": i, "commit": c[:8], "subject": subj(c), "strategies": {}}
        for s in strategies:
            r = {}
            if s == "kept":
                # The slot keeps one checkout and one target; the next commit is checked out over it.
                if i == 0:
                    p.checkout(c)
                else:
                    must(f"git -C {p.work} fetch -q {p.mirror} {c} && git -C {p.work} checkout -q {c}")
                p.fetch()
                cmds = p.run_job(job, tdir(s), label=f"hist-{s}-{i}")
            else:
                p.checkout(c)
                p.fetch()
                extra = {}
                if i == 0:
                    shutil.rmtree(tdir(s), ignore_errors=True)
                    r["restore"] = {"secs": 0.0}
                elif s == "archive":
                    r["restore"] = ar.restore(tdir(s))
                elif s == "ucache":
                    r["restore"] = uc.restore(tdir(s))
                elif s == "sccache":
                    r["restore"] = sc.restore_archive()
                if s == "sccache":
                    sc.start()
                    extra = sc.env()
                cmds = p.run_job(job, tdir(s), extra_env=extra, label=f"hist-{s}-{i}")
                if s == "archive":
                    key = dep_key(p)
                    if key != prev_key:
                        ar.trim(tdir(s))
                        r["save"] = ar.save(tdir(s))
                        written[s] += r["save"]["bytes"]
                        live[s] = r["save"]["bytes"]
                        prev_key = key
                    else:
                        r["save"] = {"secs": 0.0, "bytes": 0, "skipped": "key unchanged"}
                elif s == "ucache":
                    r["save"] = uc.save(tdir(s))
                    written[s] += r["save"]["bytes"]
                    live[s] = du(uc.store)
                elif s == "sccache":
                    r["save"] = sc.save_archive()
                    r["sccache"] = sc.stats() if False else {}
                    written[s] += r["save"]["bytes"]
                    live[s] = r["save"]["bytes"]
            r["build_secs"] = round(sum(x["secs"] for x in cmds), 1)
            r["units"] = sum(x["units"] for x in cmds)
            r["workspace_units"] = sum(x["workspace_units"] for x in cmds)
            r["failed"] = [x["name"] for x in cmds if x["rc"] != 0]
            if s == "kept":
                live[s] = du(tdir(s))
            r["written_total"] = written[s]
            r["live"] = live[s]
            rec["strategies"][s] = r
        print(json.dumps(record(name, job, rec))[:400])
    gc = sh(f"{UCACHE} gc --store {uc.store} --keep 2 --json")
    print("ucache gc:", gc["out"][:200], "live after gc:", du(uc.store))


def cmd_restore_times(name, job, reps=3):
    """Restore time alone, repeated: the archive, and the store as a disk and as a network."""
    p = Project(name)
    p.checkout()
    target = ROOT / "target" / f"{name}-{job}-rt"
    variants = [
        ("archive (tar + zstd -T0)", lambda: Archive(p, job).restore(target)),
        ("ucache, local disk, 8 threads", lambda: Ucache(p, job).restore(target)),
        ("ucache, 16 threads", lambda: Ucache(p, job, "--threads 16").restore(target)),
        ("ucache, 25 ms + 400 Mbit/s per connection, 16 threads", lambda: Ucache(p, job, "--threads 16 --sim-latency-ms 25 --sim-mbps 400").restore(target)),
        ("ucache, 200 ms + 400 Mbit/s per connection, 16 threads", lambda: Ucache(p, job, "--threads 16 --sim-latency-ms 200 --sim-mbps 400").restore(target)),
        ("ucache, 200 ms + 400 Mbit/s per connection, 64 threads", lambda: Ucache(p, job, "--threads 64 --sim-latency-ms 200 --sim-mbps 400").restore(target)),
    ]
    for label, fn in variants:
        secs = []
        extra = {}
        for _ in range(reps):
            r = fn()
            secs.append(round(r["secs"], 2))
            extra = r.get("report", {})
        rec = {"scenario": "restore-times", "variant": label, "secs": secs, "median": statistics.median(secs),
               "restored": extra.get("restored"), "bytes": extra.get("bytes")}
        print(json.dumps(record(name, job, rec)))
    rm = lambda: shutil.rmtree(target, ignore_errors=True)
    rm()


def main(argv):
    if len(argv) < 3 and argv[1:2] != ["help"]:
        print(__doc__)
        return 2
    cmd, name = argv[1], argv[2]
    job = argv[3] if len(argv) > 3 else None
    opts = dict(a.split("=", 1) for a in argv if a.startswith("--") and "=" in a)
    if cmd == "setup":
        cmd_setup(name)
    elif cmd == "cold":
        cmd_cold(name, job)
    elif cmd == "keep":
        cmd_keep(name, job)
    elif cmd == "sccache-cold":
        cmd_sccache_cold(name, job)
    elif cmd == "matrix":
        cmd_matrix(name, job, opts.get("--strategies", "archive,ucache,sccache,kept").split(","),
                   opts.get("--edits", "none,leaf-body,central-body,central-api").split(","), int(opts.get("--repeat", 1)))
    elif cmd == "history":
        cmd_history(name, job, int(opts.get("--commits", 10)), [x for x in opts.get("--cmds", "").split(",") if x],
                    opts.get("--strategies", "archive,ucache,sccache,kept").split(","))
    elif cmd == "restore-times":
        cmd_restore_times(name, job)
    elif cmd == "why":
        cmd_why(name, job, argv[4])
    else:
        print(__doc__)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
