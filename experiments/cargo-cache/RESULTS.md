# Cargo cache spike: results and recommendation (#325)

**Machine** for every local number: 4 vCPU Intel Xeon @ 2.20 GHz, 8 GB RAM (3.9 GB for the first
runs), ext4 on a virtual disk, Linux 6.1, a shared VM; **dates** 2026-12-20 and 2026-12-21. mek at
`7f9d26b`, simee at `c9192f6`, `ci` profile and the flags of their workflows. Every record is a JSON line
in [bench/results](bench/results) with its machine, date and command; `bench/bench.py` reproduces
them (`bench/run_project.sh`). CI numbers come from the runs' own logs (GitHub-hosted runners),
and say so.

## Answer

| Against today's archive (median, same machine) | mek `rust` job | simee `linux` job | simee `lint` job |
| --- | ---: | ---: | ---: |
| restore | 6.2 s → 5.9–7.1 s | 14.5 s → 9.0 s | 3.6 s → 2.0 s |
| rebuild after the restore, nothing changed | 187 s → 12 s | 255 s → 1 s | 334 s → 50 s¹ |
| …after a one-line change in a leaf crate | 182 s → 15 s | 249 s → 30 s | 347 s → 50 s¹ |
| …after a one-line change in a widely used crate | 184 s → 171 s | 239 s → 218 s | 316 s → 240 s |
| …after a dependency bump (mek, `rustls`, `libc`) | 208 → 186 s, 335 → 315 s | | |
| 10 commits in a row, median build | 136 s → 71 s | | 148 s → 121 s (clippy only) |
| stored after 10 commits | 361 MB → 1,557 MB² | | 93 MB → 206 MB |

¹ `cargo doc` units (55 of them) are not stored yet and are most of the 50 s.
² The index keeps the 6 newest entries of every unit; the newest entry of each unit alone is 725 MB.

**Recommendation: build it, in `ci-setup`, with `verify` offered to mek; do not make a tool of its own.**
Details at the end. In one line each: restoring per unit costs what the archive costs, and removes the
rebuild of the workspace's own crates that the archive can't avoid; a change in a crate that much of the
workspace uses still rebuilds what cargo rebuilds; the bytes stored grow 2–4×.

## 1. The premise: simee's 100 s is the Android build tool's cache, not cargo's

The issue's last row, "simee, CI, ondevice-android, cache restore, 100 s", is not a cargo cache. That
job's `actions/cache/restore` restores the Android build tool's repository cache (`~/.cache/…-repo`) (the Maven jars,
Kotlin, the JDK): **5.8 GB** at about 150 MB/s, 60–74 s in 2 of the 3 runs I read (ids 50621656781,
50617843857; the third hit nothing). Nothing in a cargo cache can change it.

What cargo's restore costs in the same workflow (`ci-setup` log lines, run 50623277116, 2026-12-20):

| job | deps entry | restore |
| --- | ---: | ---: |
| simee `linux` | 736 MB | 15.7 s |
| simee `linux-tls-off` | 736 MB | 14.1 s |
| simee `mac-cross-lint` | 579 MB | 13.8 s |
| simee `windows-cross-lint` | 147 MB | 6.6 s |
| simee `linux-lint` | 176 MB | 2.4 s |
| mek `rust` (runs 156205557692, 156195613898) | 594 MB | 10.6 s, 5.0 s |

and what runs **after** it. simee `linux`: `cargo nextest` compiled 24 workspace units for 1 m 33 s,
then 54 s of tests. mek `rust`: 21 compiled and 55 checked units, 8.6 s + 14 s + 20.5 s + 38.5 s
of builds (82 s), 99 s in the other run. The restore is not the long step; the rebuild of the
workspace's own crates after it is. I went on with the task, because the cache design question stands,
and measured that. The thing to beat is the rebuild, not the 100 s.

## 2. Where the time goes

### The target directory, by part (the jobs' commands, `ci` profile)

mek `rust` (clippy; clippy `--all-features`; `cargo doc`; `nextest --no-run`), cold 541 s:

| Part | units | size | share |
|---|---:|---:|---:|
| dependencies | 756 | 1,579 MB | 64% |
| test binaries | 65 | 444 MB | 18% |
| workspace crates | 76 | 338 MB | 14% |
| doc output, uplifted copies | | 60 MB | 2% |
| build scripts of dependencies | 64 | 30 MB | 1% |
| incremental | | 0 (the `ci` profile turns it off) | |

simee `linux` (`nextest --no-run`, openh264 and the codecs on), cold 456 s, 2,941 MB: test binaries
1,418 MB (48%), dependencies 745 MB (25%), workspace crates 726 MB (25%), build scripts 49 MB.
simee `lint` (clippy, doc), cold 351 s, 670 MB: dependencies 212 MB, workspace crates 106 MB, build
scripts 45 MB, the rest `target/doc`.

### Pack, upload, download, unpack

| | mek `rust` | simee `linux` |
| --- | --- | --- |
| today's archive after the job's trim | 392 MB zstd of 1,620 MB | 666 MB of 2,941 MB |
| trim (`cargo clean --workspace`, or `ci-setup prune`) | 0.5 s | 0.5 s |
| pack (`tar \| zstd -T0 -3`, here) | 3.2 s | 6.5 s |
| unpack (here, local disk) | 6.2 s (median of 3) | 11–14 s |
| upload (CI, `ci-setup-save`, simee run 50617843857) | | 10 s |
| download + unpack (CI, `ci-setup`) | 5.0–10.6 s | 15.7 s |
| `ucache save`, every unit | 590 MB, 961 units, 6.7 s | 647 MB, 341 units, 10.3 s |
| `ucache restore` (local disk, 8 threads) | 7.1 s; 5.9 s with 16 threads | 9.0 s |

Local unpack and restore are bound by the disk's write speed (about 300 MB/s here), so the 50% more
bytes of `ucache` (workspace units and test binaries are in) cost about the same time. GitHub's cache
service delivers a big entry at about 150 MB/s (that entry's progress lines); there is no way here
to put 900 requests through it, so the store is a directory with a **network emulation** (a wait per
request, a rate per connection; labeled, not measured on the service):

| mek restore, 961 entries | median of 3 |
| --- | ---: |
| local disk, 8 threads | 7.1 s |
| 25 ms + 400 Mbit/s per connection, 16 threads | 6.8 s |
| 200 ms + 400 Mbit/s per connection, 16 threads | 15.6 s |
| 200 ms + 400 Mbit/s per connection, 64 threads | 7.7 s |

With a store that answers in tens of milliseconds, per-unit entries restore as fast as the archive. A
service that takes 200 ms a request needs many connections, or packs of units (below).

### What cargo rebuilds after a restore, and why (`CARGO_LOG=cargo::compiler::fingerprint=info`)

- **Today's archive, workspace crates cleaned first** (mek: `cargo clean --workspace`): 20 units of
  `no fingerprint on disk`, then everything built on them. 95 units rebuilt, 292 s.
- **Today's archive with the workspace crates left in** (mek, a full target in the archive): rebuilt
  anyway, 95 units: **7 `StaleItem`** (a source file is newer than the unit's dep-info: the checkout is
  newer than the archive), **16 `StaleDepFingerprint`** and **2 `StaleDependency`** (a dependency was
  rebuilt, so it is newer), **20 `PrecalculatedComponentsChanged`** (a build script that declares no
  input: cargo's fingerprint holds the package's newest file time).
- simee `linux` after the archive (which `ci-setup prune` leaves with its workspace units): 37 units,
  26 `StaleDepFingerprint`, 12 `StaleItem`, 1 `PrecalculatedComponentsChanged`. simee `lint`: 160 units,
  55 of them `PrecalculatedComponentsChanged`.
- After `ucache restore`: mek 20 units (all `cargo doc`: not stored), simee `linux` 0, simee `lint` 55 (doc).

## 3. The prototype

[README.md](README.md): the layout, the key, how restored files are made fresh and why that cannot mark
a changed file as fresh, the trust model, the limits. [RESEARCH.md](RESEARCH.md): what was read and the
options compared. In one paragraph: one entry per cargo unit (cargo 1.100's directory per unit; the
older layout grouped by id), keyed by the unit's own cargo id plus the content of every file it read
(dep-info, `rerun-if-changed`, `Cargo.toml`), the environment it read, the keys of what it was built
against and a salt of variables tools read silently. A restore recomputes each key against the checkout,
restores only entries that match, and then gives every restored file one time (now), which for a stable
cargo means: no restored source newer than its output, no unit newer than its dependencies, and
anything built or edited later newer than all of it. Entries by a pull request are never read by main or
another pull request; the main scope is signed.

Two things the spike found that the design did not expect, both of which made the first measurements
worse until fixed: a build script with no `rerun-if-*` makes cargo put the package's newest file time
in its fingerprint, so such a package is never fresh on a new checkout (55 workspace units in simee, 20
in mek), and the restore now dates the package's files back to the saved time once their content is
verified; and a file of a package that is a symlink (`LICENSE`) is dated by what it points to.

## 4. Comparison, one machine

Strategies: **archive** = what the jobs do today (tar+zstd of the target, workspace units cleaned or
pruned as their workflows do); **ucache** = this prototype; **sccache** = `RUSTC_WRAPPER`, local disk
cache, restored as an archive of its directory; **kept** = the same checkout and target directory
as they were after the cold build (a warm slot, mek#405), with `CARGO_INCREMENTAL=0` as the profile
says. The edit is applied after the restore, to a fresh checkout; a *probe* function is added at the top
of one file (a leaf crate; `mek-core` / `sim-core`, used by 13 / 27 workspace crates), private for
`body`, `pub` for `api`. Each cell: restore s / rebuild s (all the job's commands) / units cargo compiled.
The mek matrix recorded 0% CPU steal in every cell (not recorded for the simee runs).

### mek `rust`

| edit | archive | ucache | sccache | kept |
|---|---|---|---|---|
| none | 7.7 / 187 / 95 | 6.8 / 12 / 20 | 1.3 / 386 / 847 | 0 / 3 / 0 |
| leaf, body | 6.0 / 182 / 95 | 6.2 / 15 / 23 | 1.2 / 379 / 847 | 0 / 7 / 4 |
| `mek-core`, body | 7.2 / 184 / 95 | 6.4 / 171 / 77 | 1.3 / 384 / 847 | 0 / 177 / 71 |
| `mek-core`, api | 7.1 / 180 / 95 | 6.8 / 172 / 77 | 1.3 / 386 / 847 | 0 / 174 / 71 |
| bump `rustls` | 6.4 / 208 / 104 | 6.1 / 186 / 77 | 1.1 / 394 / 847 | 0 / 189 / 69 |
| bump `libc` | 6.0 / 335 / 254 | 7.3 / 315 / 237 | 1.4 / 416 / 847 | 0 / 323 / 231 |

### simee `linux`

| edit | archive | ucache | sccache | kept |
|---|---|---|---|---|
| none | 14.5 / 255 / 37 | 9.0 / 1 / 0 | 1.2 / 240 / 238 | 0 / 1 / 0 |
| leaf (`apps/simee`), body | 12.8 / 249 / 37 | 9.0 / 30 / 1 | 1.1 / 225 / 238 | 0 / 31 / 1 |
| `sim-core`, body | 11.9 / 239 / 37 | 9.2 / 218 / 24 | 1.0 / 228 / 238 | 0 / 215 / 24 |
| `sim-core`, api | 11.3 / 233 / 37 | 9.0 / 210 / 24 | 0.9 / 222 / 238 | 0 / 208 / 24 |

### simee `lint` (clippy, doc)

| edit | archive | ucache | sccache | kept |
|---|---|---|---|---|
| none | 3.6 / 334 / 160 | 2.0 / 50 / 55 | 0.6 / 316 / 346 | 0 / 2 / 0 |
| leaf (`sim-aap`), body | 3.3 / 347 / 160 | 2.2 / 50 / 56 | 0.4 / 306 / 346 | 0 / 4 / 2 |
| `sim-core`, body | 3.5 / 316 / 160 | 1.7 / 240 / 106 | 0.4 / 310 / 346 | 0 / 227 / 78 |
| `sim-core`, api | 3.0 / 303 / 160 | 1.8 / 211 / 106 | 0.6 / 286 / 346 | 0 / 253 / 78 |

(simee `lint` ran in a session with other timing than the mek and `linux` ones; each row is
internally adjacent, the table is not comparable across jobs.)

Reading them:

- **No change, or a change in a leaf**: the rebuild goes (88–99%), to within 10 s of a kept
  directory, with a restore that costs what the archive's does.
- **A change in a crate many others use**: cargo has no early cutoff (a rebuilt crate makes all its
  dependents stale), and neither has the key (their key holds the crate's key). 5–8% saved. A kept
  directory saves no more.
- **sccache** is slower than the archive here: it can't cache build scripts, binaries, test binaries,
  proc-macros or clippy's runs of workspace crates, and cargo still runs a rustc wrapper for every one of
  the 847 units (mek: 0 hits of 787 cacheable on the cold run, 184 not cacheable).
- The simee `lint` figure for ucache is mostly the 55 `cargo doc` units (not stored yet).

### 10 commits in a row (the last 10 Rust-touching commits of main, one after another)

Each strategy restores, builds and saves as main's job would; the first row of each is the cold start.
mek `rust` jobs' clippy and test-build; simee `lint`'s clippy.

| mek, build s | archive | ucache | sccache | kept |
|---|---:|---:|---:|---:|
| median of commits 1–10 | 136 | 71 | 97 | 73 |
| median restore s | 7.4 | 5.4 | 1.5 | 0 |

| simee lint clippy, build s | archive | ucache | sccache | kept |
|---|---:|---:|---:|---:|
| median of commits 1–10 | 148 | 121 | 145 | 119 |
| median restore s | 1.3 | 1.7 | 0.4 | 0 |

Per commit, mek: archive 133–173 s every time (the workspace's own units, always); ucache 62–124 s
(62–80 s on commits that touch a leaf, 102–124 s when a widely used crate changes); simee's commits
mostly change `sim-core`, hence 120–132 s on 6 of 10, 48–57 s on 3 and 1 s on one that changed nothing
the job builds.

| stored after the 10 commits | archive | ucache | sccache | kept |
|---|---:|---:|---:|---:|
| mek, bytes written in total | 1,414 MB (4 saves) | 1,554 MB | 4,881 MB | 0 |
| mek, live at the end | 361 MB | 1,557 MB (725 MB with one entry per unit) | 511 MB | 3,175 MB (the target dir) |
| simee lint, written / live | 93 MB / 93 MB | 202 MB / 206 MB | 671 MB / 61 MB | 0 / 311 MB |

The archive only changes when the lock file, a manifest or the toolchain does (its key); a unit store
writes what changed in the workspace's own units on every commit of main, and keeps the last 6 entries
of each unit (`KEEP_PER_UNIT`).

## 5. Correctness first

`cargo test` in this folder runs real cargo and rustc on generated workspaces (`tests/`), on both
layouts (`UCACHE_TEST_TOOLCHAINS=1.100.1,1.99.1`).

- **Property, `tear-pbt`** (`a_cached_build_equals_a_clean_one`, 40 runs per toolchain, passes): a
  chain of 2–3 crates with a data file read by `include_str!` and by a build script, a feature, RUSTFLAGS,
  an `option_env!` variable and a build-script variable, a build script that declares nothing, and 1–4
  random edits among: change a constant, the data, a feature, RUSTFLAGS, either variable, a file set to
  a time long past or far in the future with the same content, an *edit whose file is dated long ago*,
  and a store damaged first (blobs deleted, blobs garbled, the index garbled). After each, a restore, a
  build, the tests and a save, as a new runner would, and again from nothing: **the program's output, the
  tests' output and every unit's fingerprint files must agree.**
- **A deliberately missing input is caught** (`a_key_without_file_contents_is_caught`): with file
  contents out of the key the same property fails (a changed source is restored as fresh, because cargo
  compares times and the restore made them equal). With the **salt** out of the key, the undeclared-env
  scenario fails again. **Removing the keys of the units a unit was built against does *not* give a wrong
  build** (`dependency_keys_save_work_but_cargo_is_the_second_line`): cargo's own dependency-time check
  covers it, so those keys only decide what is worth restoring; the same for the variables of dep-info
  (cargo compares those itself).
- **A missing or damaged entry is a rebuild, never an error or a wrong answer** (blob deleted, garbled,
  half, a well-formed one with a path outside the unit, a blob swapped for another): `restore` returns
  Ok, nothing is written outside the target, the build equals a clean one.
- **Stale taken as fresh**: shown in stock cargo (`a_backdated_edit_in_a_kept_target_...`: an edit whose
  file is dated before the last build is not rebuilt) and closed by `verify`.
- **A fresh restore is fresh**: cargo runs rustc 0 times after a full restore (also with an example, a
  symlinked file and a build script that declares nothing).
- **Trust**: nothing a pull request wrote is read by `main` or another pull request even when poisoned
  (`entries_written_by_a_pull_request_are_...`); a `main` index that is unsigned, signed with an unknown
  key, altered after signing, or read by a reader that trusts no key is passed over
  (`main_refuses_an_index_that_...`).

Known limits, by test: an environment variable that a build script reads and says nothing about is
invisible to cargo, so to this tool (`an_undeclared_environment_read_is_a_known_gap...`: the answer is
the salt, `--env-salt`); a proc macro that reads files untracked, the same. A restore needs the same
absolute checkout path (dep-info holds absolute paths).

## 6. Recommendation

**Build it. Put it in `ci-setup`. Offer `verify` to mek. Don't make a new tool.**

- **Why build:** on a hosted runner the restore costs the same, and what follows it drops from the
  whole workspace's rebuild to the units a change reaches: −88% to −99% with no change or a change in a
  leaf, −48% on the median of 10 real mek commits (136 s → 71 s), −18% on simee's lint (a workspace where
  most commits touch `sim-core`), and within 10 s of a kept directory, on a runner that has none. A
  change in a widely used crate saves 5–8%, which nothing here (a kept directory included) improves:
  that needs an early cutoff, which cargo doesn't have.
- **Why in `ci-setup`:** it already holds what the real thing needs and a new tool would copy: the
  client of GitHub's cache service (the token only an action has), the key rules, the `prune` of what a
  job no longer uses, the pinned-binary release path. A unit store is `ci-setup units save|restore`
  next to the archive, behind a flag, per job, so that a job can compare. It doesn't belong in mek
  (mek schedules and runs jobs; it needn't know cargo's file formats), but mek's warm slots
  (#405) and incremental builds (#409) need the one small part that is cargo-specific and local:
  `ucache verify`, content-checking a kept target (which closes a hole stock cargo has, shown by a test).
- **What has to be decided with a real service before it ships**, and the spike could not measure:
  1. **Requests.** 961 entries is 961 requests; GitHub's service with ~200 ms a request restored in
     15.6 s with 16 connections (emulated), 7.7 s with 64. Pack the units a run adds into one object
     (git's idea; units by the run that saved them, compacted from time to time): a restore then reads the
     packs that hold what it needs. If a service can't be made to restore in the archive's time +3 s, stop.
  2. **Bytes.** 2–4× the archive on disk (the 6 entries per unit; test binaries are 48% of simee
     `linux`). Keep only the newest 1–2 per unit and make test binaries opt in.
  3. **Doc units** are not stored (they are 55 of simee `lint`'s remaining 50 s).
  4. **The signing key** for `main`'s index: a secret of main's job only, the public key checked in.
- **Stop if** the measured restore on the real service exceeds the archive's by more than 3 s after
  packing, or the stored bytes are more than 4× the archive's on a month of main.

## 7. Not covered

Windows and macOS (Unix-only prototype: `ucache` uses hard links and `std::os::unix`); a real GitHub
cache backend (the store is a directory, with an emulated network); `incremental/` (CI profiles turn it
off; a slot's incremental state is mek#409's); relocation to another checkout path; `cargo doc` units;
cross-compiled targets other than by directory name; repeated runs of each cell (one run per cell; the
host's speed varied by up to 40% between sessions, which is why every table compares strategies run
back to back, and why the mek matrix was run a second time after the first had its ucache rows measured
against an incomplete store); a Cargo.lock-based narrowing of what to restore (the plan is the job's last
set of units).
