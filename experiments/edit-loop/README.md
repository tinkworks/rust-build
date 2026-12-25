# The Rust edit loop: where the time goes and what shortens it

Question (#325, "Frontend"): after an edit in `sim-core`, rebuilding the test binaries takes about
a minute. Where does it go, and what would make it much faster?

All numbers outside the rerun section: one 4 vCPU VM (Intel Xeon @ 2.20 GHz, 7.8 GB RAM, Linux 6.1), rustc and cargo 1.100.1,
2026-12-20, simee at `c9192f6`, `cargo test --workspace --no-run`, nothing else running. "Edit" is a
string literal changed inside a function body of `crates/sim-core/src/already.rs`, a new value every
run. Medians of 5 runs unless the table says otherwise. The host drifts between sittings: the same
baseline measured 88.1 s (A: 5 runs, `cargo test --workspace --no-run`) and 102.8 s (A′: an earlier
sitting, 4 runs, `cargo nextest run --workspace --no-run`, another command): the drift is **up to 17%**, and that includes the difference between the two
commands. Rule used: a variant counts as measured only if it beats **both** baselines by more than
17%. Only G does (−35% against A, −44% against A′). Which sitting G, E, F, B and C ran in wasn't
recorded; only D′ and A′ are known to share one. In that one, merging the tests gave −19.0% (83.3 s
against 102.8 s, ranges not touching); in the other sitting (D against A) about 0%. The gain did
not repeat, so D is unproven, and so are E, F and C until rerun alternated with the baseline in one
sitting. Every run is in [`results/runs.txt`](results/runs.txt). This VM is about 1.5× slower than
the one behind the 61 s of #324 (clean build 599 s here), so compare shares and ratios, not seconds.

## Rerun, alternated in one sitting (2026-12-25)

This section replaces the "unproven" verdicts below. `alternate.sh` rebuilds every variant once per
round in a rotating order, so the host's drift falls on all of them; each is compared with the
baseline of the same round. Same simee commit and settings, another 4 vCPU VM (2.30 GHz, 15 GB RAM),
7 rounds; every run is in [`results/alternated.txt`](results/alternated.txt), and the rows are J18 to
J21 in [benchmarks.md](../../docs/benchmarks.md#compiler-backend).

| Variant | Edit in `sim-core` (median) | Paired difference (range) | Test binaries | Verdict |
| --- | --- | --- | --- | --- |
| Baseline | 52.6 s | | 136, 5.9 GB | |
| Merged tests | 45.4 s | **−11.6%** (−15.2 to −5.6) | 81, 3.7 GB | faster in all 7 rounds |
| `unpacked` | 51.0 s | −2.5% (−3.4 to +0.9) | 136, 4.5 GB, and 1.3 GB of `.dwo` | no gain worth having |
| Merged and `unpacked` | 44.8 s | −13.9% (−23.3 to −7.2) | 81, 2.8 GB, and 1.3 GB of `.dwo` | the merge's gain |
| `debug = 0` (its own sitting, baseline 50.9 s) | 45.6 s | **−9.7%** (−13.8 to −8.4) | 136, 2.2 GB | faster in all 7 rounds; backtraces lose `file:line` |

**What a merge costs: an edit in a test file** (a new `#[test]` in one file, 7 rounds):

| File edited | One binary per file | Merged |
| --- | --- | --- |
| `simee-prototype`, 28 files, `opt-level` 2 | 2.2 s | 8.4 s |
| `simee-rtc`, 5 files | 0.58 s | 0.83 s |
| `apps/simee`, 13 files | 7.0 s | 4.5 s |
| `apps/simee`, with the fix below | **0.98 s** | 2.2 s |

**A build script without `rerun-if-changed`.** `apps/simee` was slow split because its `build.rs`
prints no `cargo:rerun-if-changed`, so cargo reruns it when *any* file of the package changes, and
then rebuilds the crate and all its test binaries. One line,
`println!("cargo:rerun-if-changed=build.rs");`, takes a test edit there from 7.0 s to 0.98 s. The
template's own build scripts already have it.

**`.dwo` files and the CI cache.** Only workspace crates have them (`profile.dev.package."*"` sets
`debug = false`), and simee's CI builds its tests with `--cargo-profile ci`, which sets `debug = false` for
all: a `simee-prototype` build with that profile and `unpacked` wrote none. So its cache would not
grow. The cost is local: 21,850 files, 1.3 GB.

## Result of the first runs (2026-12-20)

| Idea | Edit in `sim-core` (median, range) | vs baseline | Verdict |
| --- | --- | --- | --- |
| Baseline | 88.1 s (86.3–98.4); 168 executables, 7.0 GB | | |
| `debug = 0` + merged tests + no examples (G) | **57.4 s** (54.5–67.1); 84 executables, 1.55 GB | **−35%** | beyond the drift (−44% against A′); costs backtrace lines, see below |
| `debug = 0` (E) | 74.9 s (74.1–81.3); clean 536 s | −15% | **unproven** (within the drift of up to 17%); backtraces lose `file:line` |
| `split-debuginfo = "unpacked"` (F) | 78.5 s (68.5–83.4); clean 489 s vs 599 s (n=1) | −11% | **unproven** (within the drift); **keeps `file:line` in backtraces** |
| Merged tests + no examples (C) | 78.8 s (76.6–80.7); 84 executables | −10% **for both together** | **unproven** (within the drift) |
| Merged tests alone (D) | 87.7 s (81.0–94.7); 83.3 s in an earlier sitting | 0 to −19% (two sittings) | unproven |
| No examples alone (B) | 92.4 s (78.5–100.1) | 0 | no effect alone |
| Skip dependents when the interface is unchanged | not possible on stable | ceiling about −54% (computed) | stopped, see below |
| Parallel frontend on 8+ cores | not measured: this VM has 4 vCPUs | | |

G (−35%) is more than E and C together would give (0.85 × 0.90 is −23%). That may be drift or
an interaction (with `debug = 0` each link is cheap, and merging removes links); the data here can't
tell which.

## 1. Where the time goes

`phases-wrapper.sh` (a `RUSTC_WORKSPACE_WRAPPER` that adds `-Ztime-passes` with `RUSTC_BOOTSTRAP=1`
only inside its own process, so cargo's fingerprints don't change) recorded all 121 rustc runs of one
`sim-core` edit (115 s with the wrapper, 113 s of cargo wall time); `phases-summary.py` adds up the
top-level passes (`results/phases-sim-core-body-edit.txt`). The numbers are rustc's own seconds,
summed over processes (398 s on 4 cores):

| Phase | Seconds | Share |
| --- | --- | --- |
| Linking the 95 test binaries, examples and bins | 129 | 32.5% |
| Incremental cache writes (dep graph, query results) | 61 | 15.4% |
| MIR and monomorphization | 54 | 13.6% |
| Type checking (with coherence and the misc checks) | 43 | 10.7% |
| Macro expansion | 40 | 10.0% |
| Parsing, lints, setup (the rest of each run's total) | 33 | 8.2% |
| Name resolution | 12 | 3.0% |
| LLVM passes and object code | 14 | 3.4% |
| Borrow checking | 5 | 1.3% |
| LLVM IR generation | 4 | 1.1% |
| Linking the rlibs | 3 | 0.8% |

By crate: `simee-core` 67 s (lib 20 s, its unit-test binary 47 s), `simee-api` 55 s, `simee` 23 s,
`simee-emu-vmm` 22 s, the 8 next ones 6 to 15 s each. Metadata encoding doesn't show as a pass of its
own in this version's output. Waiting on another crate: cargo's timing report shows 21 s of the 113 s
with only 2 rustc processes running (`simee-core` and its test unit while every dependent waits for
the 20 s lib), 91 s with all 4 busy. After the first 20 s the build is limited by CPU, so any work
taken out of the table above comes straight off the wall time. The 29 examples cost 32 s of the 408 s
of unit time cargo reports, the 38 integration tests 71 s. The per-crate split and these two
figures come from cargo's timing report and the phase log of that run; they are not in `results/`.

This matches the 36% link share of #324 (32.5% here, 95 links against 96). What #324 didn't show:
the incremental cache writes are the second largest item, and LLVM is only 3%.

Two things I got wrong first, worth knowing: a host `~/.cargo/config.toml` beats the manifest's
`[profile]`. This VM's was in "low-disk mode" (`incremental = false`, `jobs = 2`, `debug = 0`), which
made my first edit numbers 7 minutes (88 s is right: about 5× too high). `env.sh` sets the settings simee's manifest asks for. And a
`#!/bin/sh` wrapper silently loses `CARGO_BIN_EXE_<name>` for a binary with a hyphen in its name
(dash drops variables whose names aren't valid shell identifiers), which breaks `env!` in tests
with a misleading error; the wrapper is `bash`.

## 2. Fewer links

`merge-tests.py` moves each crate's `tests/*.rs` into `tests/it/` with a `tests/it/main.rs` of `mod`
lines. On Linux that merged 11 crates (those with two or more files; 55 fewer executables: 168 to 113); with the examples skipped, 84 (4.0 GB against 7.0 GB). Edit loop: merging and skipping examples
together measured −10% (C). Each alone is within the drift (D, B), so −10% is the figure for both
together, not for each, and it is unproven in one sitting.

What it costs, found by doing it in a scratch clone:

- **Process isolation:** under nextest none: it runs every test in its own process, merged or not.
  Plain `cargo test` runs the tests of a binary as threads of one process, so a test that sets an
  environment variable, a global or the current directory now meets the others'.
- **Binary ids and filters:** nextest refuses to start when a filterset names a binary id that no
  longer exists. `.config/nextest.toml` names two (`simee::cli_android`, `simee-encode::openh264`);
  `scripts/ci-scope.py` builds `binary_id(=…)` terms from test file names; `scripts/mcp-evals.sh`
  and `scripts/mediamtx-fetch.sh` use `--test evals` / `--test mediamtx`; the nightly tear workflow
  passes `--test`. All of them need the new names.
- **Source edits:** 8 files needed a hand edit (`mod common;` in 5 `simee-rtc` tests needs
  `#[path]`; `include_str!("../testdata/…")` in 2 `simee-prototype` tests; `mod synthetic;` in
  `simee-encode`). `camera_e2e` includes a support file by `#[path]` that expects to be a crate root,
  and `apps/emu` has an explicit `[[test]]`; both stayed separate.
- **Rebuild of a test edit:** one merged binary recompiles every test file of the crate when any
  one changes: up to 4 times slower (see the rerun above).
- **Skipping examples** (`--lib --bins --tests`) is safe only if no test runs an example binary;
  not checked in simee. No effect alone (B, within the drift); C's −10% is for the merge and this together.

## 3. Less work per edit

**What exists.** Cargo decides by the *inputs* of a unit: when a dependency is rebuilt, every
dependent is rebuilt ("early cutoff" is [cargo#17439], "relink, don't rebuild" is [cargo#14604]).
rustc's side is `-Zpublic-api-hash` ([rust#156940], a draft, tracked in [rust#158844]). It is needed
because the metadata of a crate embeds the hash, length and line table of every source file, so even
a comment changes it, and because rustc records the crate hash (SVH) of every dependency it was built
against. Nothing on stable.

**Why a wrapper can't do it on stable.** `svh-probe.sh` builds `a` (a lib), `b` (a lib using `a`) and
`c` (a bin using both), then edits only a function body in `a`, rebuilds `a` alone (as cargo would
overwrite the same file) and builds `c` against the new `a` and the *old* `b`, which is what skipping
`b` does:

```
rebuild, same source      : c links against the new a and the old b: OK (3)
body edit (f returns 2)    : c refuses: error[E0460]: found possibly newer version of crate `a` which `b` depends on
comment appended           : c refuses: error[E0460]: found possibly newer version of crate `a` which `b` depends on
```

Any change to `a` changes its SVH, so a dependent compiled against the old one is rejected by rustc
itself. A wrapper would have to relink the dependent's old object files instead of recompiling it,
and that is wrong exactly where the task says: generic instantiations, `#[inline]` functions and
consts of `sim-core` are compiled into the dependent, so its object files hold the old bodies. Whether
a dependent can see a change is what `-Zpublic-api-hash` is being written to answer inside rustc; a
wrapper outside it can't know. So I stopped here and kept no skipping wrapper (no tear test either,
as there is nothing to compare against a clean build).

**The ceiling.** If a dependent only had to be relinked, the edit would cost the 20 s lib of
`sim-core` plus the 129 s of linking spread over 4 cores: about 52 s against 113 s, so **about
−54%**, computed from the phase table, not measured. Splitting `sim-core` into an interface crate and
an implementation crate would buy the same ceiling and more (an edit to a body in the implementation
crate would not touch dependents of the interface), but only for code that moves behind a trait or a
function pointer; I made no prototype of it.

## 4. Parallel frontend on a larger machine

Not measured: this VM has 4 vCPUs (`nproc`), the threshold was 8. #321 found no gain at 4.

## 5. Recommendation, in order of gain

For simee, from the alternated rerun:

1. **Add `rerun-if-changed` to `apps/simee/build.rs`**: a test edit there 7.0 s → 0.98 s, no cost.
2. **`debug = 0` as a local opt-in** (`cargo --config`): −9.7% on a core edit, 5.9 → 2.2 GB of test
   binaries, for a loop that doesn't read backtraces.
3. **Merge integration tests where core edits are more common than test edits**: −11.6% on a core
   edit for all 11 crates, but an edit in a merged test file costs more (0.58 → 0.83 s in a small
   crate, 2.2 → 8.4 s in `simee-prototype`), with the follow-ups above (nextest ids, `ci-scope.py`,
   two scripts). simee's `main` merged `simee-prototype` since: 27 of the 55 binaries this removes, so
   less than −11.6% is left there; the rest wasn't measured alone.
4. **Leave `split-debuginfo` as it is**: `unpacked` gives −2.5% and 1.3 GB of extra files. The −11%
   of the first runs was the host's drift.
5. **Wait for `-Zpublic-api-hash` and cargo's early cutoff** (ceiling about −54%); revisit when
   [rust#158844] lands on stable. Don't build a wrapper.

Not measured: the parallel frontend on 8+ cores, and simee's own CI times.

For the template: nothing measured here applies directly: I didn't run these on the template, whose
link share is small (#324). The one general rule to add: a host `~/.cargo/config.toml` overrides the
manifest, so a benchmark script should set its own settings (`env.sh`).

## Files

- `edit-bench.sh`: apply an edit (`noop`, `body`, `comment`, `iface`) and time the rebuild, n times.
- `alternate.sh`: the same edit in several variants, alternated round by round (the rerun above).
- `env.sh`: the settings simee's manifest asks for, whatever the host config says.
- `phases-wrapper.sh`, `phases-summary.py`: the phase breakdown above.
- `merge-tests.py`: the scratch test merge. `exe-size.sh`: count and size of the built executables.
- `svh-probe.sh`: the E0460 probe.
- `results/`: raw runs and the phase table.

Sources: [cargo#17439], [cargo#14604], [rust#156940], [rust#158844], the Cargo team's
[rebuild early cut off](https://hackmd.io/@rust-cargo-team/Sk1XPublGe) notes, and `docs/compiler-backend.md` of #324.

[cargo#17439]: https://github.com/rust-lang/cargo/issues/17439
[cargo#14604]: https://github.com/rust-lang/cargo/issues/14604
[rust#156940]: https://github.com/rust-lang/rust/pull/156940
[rust#158844]: https://github.com/rust-lang/rust/issues/158844
