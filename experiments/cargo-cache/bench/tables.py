#!/usr/bin/env python3
"""Turns results/*.jsonl into the tables of RESULTS.md.  tables.py <project> <job>"""
import json
import statistics
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent


def load(project, job):
    return [json.loads(l) for l in (HERE / "results" / f"{project}-{job}.jsonl").read_text().splitlines()]


def mb(b):
    return f"{b / 1e6:,.0f} MB"


def composition(rows):
    cold = [r for r in rows if r["scenario"] == "cold"][-1]
    print(f"Cold build, {cold['secs']:.0f} s in total ({cold['date']}, {cold['machine']}); target directory {mb(cold['target_bytes'])}\n")
    print("| Command | s | units built | workspace units |\n|---|---:|---:|---:|")
    for c in cold["cmds"]:
        print(f"| `{c['name']}` | {c['secs']:.0f} | {c['units']} | {c['workspace_units']} |")
    print("\n| Part of the target directory | units | size | share |\n|---|---:|---:|---:|")
    total = sum(p["bytes"] for p in cold["parts"].values())
    for k, p in sorted(cold["parts"].items(), key=lambda kv: -kv[1]["bytes"]):
        print(f"| {k} | {p['units'] or ''} | {mb(p['bytes'])} | {100 * p['bytes'] / total:.0f}% |")
    u, a = cold["ucache_save"], cold["archive_save"]
    print(f"\nToday's archive after the job's trim: {mb(a['bytes'])} compressed ({mb(a['raw_bytes'])} raw), packed in {a['secs']:.1f} s "
          f"(trim {cold['archive_trim_secs']} s).")
    print(f"ucache save, every unit: {mb(u['bytes'])} stored from {mb(u['report']['raw_bytes'])} raw, {u['report']['saved']} units, {u['secs']:.1f} s.")


def matrix(rows):
    ms = [r for r in rows if r["scenario"] == "matrix"]
    edits = []
    for r in ms:
        if r["edit"] not in edits:
            edits.append(r["edit"])
    strategies = ["archive", "ucache", "sccache", "kept"]
    print("| edit | " + " | ".join(f"{s}: restore s / rebuild s / units" for s in strategies) + " |")
    print("|---|" + "---|" * len(strategies))
    for e in edits:
        cells = []
        for s in strategies:
            rs = [r for r in ms if r["edit"] == e and r["strategy"] == s]
            if not rs:
                cells.append("")
                continue
            restore = statistics.median(r["restore"]["secs"] for r in rs)
            build = statistics.median(r["build_secs"] for r in rs)
            units = statistics.median(r["units"] for r in rs)
            cells.append(f"{restore:.1f} / {build:.0f} / {units:.0f}")
        print(f"| {e} | " + " | ".join(cells) + " |")


def restore_times(rows):
    rs = [r for r in rows if r["scenario"] == "restore-times"]
    print("| restore | median s | runs |\n|---|---:|---|")
    for r in rs:
        print(f"| {r['variant']} | {r['median']:.1f} | {r['secs']} |")


def why(rows):
    for r in rows:
        if r["scenario"] == "why":
            print(f"- `{r['strategy']}`: restore {r['restore']['secs']:.1f} s; rebuilt "
                  f"{sum(c['units'] for c in r['cmds'])} units in {sum(c['secs'] for c in r['cmds']):.0f} s; reasons {r['reasons']}")


def history(rows):
    merged = {}
    for r in rows:
        if r["scenario"] == "history":
            m = merged.setdefault(r["step"], dict(r, strategies={}))
            m["strategies"].update(r["strategies"])
    hs = [merged[k] for k in sorted(merged)]
    if not hs:
        return
    strategies = [s for s in ("archive", "ucache", "sccache", "kept") if s in hs[-1]["strategies"]]
    print("| # | commit | " + " | ".join(f"{s} build s" for s in strategies) + " |")
    print("|---|---|" + "---:|" * len(strategies))
    for r in hs:
        print(f"| {r['step']} | {r['commit']} | " + " | ".join(f"{r['strategies'][s]['build_secs']:.0f}" for s in strategies) + " |")
    last = hs[-1]["strategies"]
    print("\n| strategy | median restore s | median build s | written in total | live at the end |\n|---|---:|---:|---:|---:|")
    for s in strategies:
        rest = [r["strategies"][s].get("restore", {}).get("secs", 0) for r in hs[1:]]
        build = [r["strategies"][s]["build_secs"] for r in hs[1:]]
        print(f"| {s} | {statistics.median(rest):.1f} | {statistics.median(build):.0f} | {mb(last[s]['written_total'])} | {mb(last[s]['live'])} |")


if __name__ == "__main__":
    rows = load(sys.argv[1], sys.argv[2])
    for f in (composition, restore_times, matrix, why, history):
        print(f"\n### {f.__name__}\n")
        try:
            f(rows)
        except (IndexError, KeyError) as e:
            print(f"(missing: {e!r})")
