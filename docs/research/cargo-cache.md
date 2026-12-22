# A per-unit cache for cargo's build directory (ucache spike)

Research date: 2026-12-20 to 2026-12-22. Toolchain: cargo 1.100.1. Status: spike, not built. Part
of #325. The code, its tests, its bench harness and every raw record are on the branch
[`spike/cargo-cache`](https://github.com/tinkworks/rust-build/tree/spike/cargo-cache), commit
`9dd7d1d94dde9ca9abab6e6cdc17f85bc63d8c38` (`experiments/cargo-cache/`, with `RESULTS.md` and
`bench/results/*.jsonl`). It isn't on `main`, because new repositories copy the template.

## Result

**Worth a second step only if the key is closed first.** `ucache` stores one entry per cargo
unit, keyed by the content of what the unit read, and restores the ones whose key matches the
checkout. It is fast. But in five small packages a restore gave an old program as if it were
fresh, so it doesn't yet show that it's safe. The spike's own conclusion, "build it, in
`ci-setup`", is withdrawn.

## What was measured

One machine: 4 vCPU Intel Xeon @ 2.20 GHz, 8 GB RAM, ext4 on a virtual disk, Linux 6.1, a shared
VM, on 2026-12-20 and 2026-12-21. The jobs' own commands and `ci` profile, mek at `7f9d26b` and
simee at `c9192f6`. Tool: the spike's `bench/bench.py`. "Archive" is what the jobs do today
(tar+zstd of `target/`).

| Median, archive → ucache | mek `rust` | simee `linux` | simee `lint` |
|---|---:|---:|---:|
| restore | 6.2 s → 5.9–7.1 s | 14.5 s → 9.0 s | 3.6 s → 2.0 s |
| rebuild after restore, no change | 187 s → 12 s | 255 s → 1 s | 334 s → 50 s |
| one-line change in a leaf crate | 182 s → 15 s | 249 s → 30 s | 347 s → 50 s |
| one-line change in a widely used crate | 184 s → 171 s | 239 s → 218 s | 316 s → 240 s |
| 10 real commits of main, median build | 136 s → 71 s | | 148 s → 121 s (clippy) |
| stored after 10 commits | 361 MB → 1,557 MB | | 93 MB → 206 MB |

How far these numbers go:

- **One run per cell.** The comparison matrix ran each cell once, back to back per row; the host's
  speed varied up to 40% between sessions. The large differences (no change, a leaf change, the
  10-commit medians) stand. The differences in the "widely used crate" row (7%, 9% and 24%) are
  within that noise, so they show nothing.
- **No real cache service.** The store was a local folder, with an emulated network (a wait per
  request, a rate per connection). "Restores as fast as today's archive" holds for a local disk.
  At an emulated 200 ms a request, mek's 961 entries took 15.6 s with 16 connections and 7.7 s
  with 64.
- **simee's 100 s "cache restore" is the Android build's (Bazel's) repository cache**, 5.8 GB at
  about 150 MB/s, not cargo's. Cargo's restore in those jobs is 2–16 s. The slow step is the
  80–100 s spent compiling the workspace's own crates after it, and that is what ucache removes.
- sccache was slower than the archive in every cell (mek, no change: 386 s against 187 s).

## Five cases in which a restore was wrong

An independent review found these with cargo 1.100.1 on arm64 macOS on 2026-12-22. Each case:
build, `ucache save`, a fresh checkout with the change, `ucache restore`, `cargo build`. Cargo
called every unit fresh and compiled nothing.

| Case | After the restore | Clean build | Without ucache |
|---|---|---|---|
| A. A source edited after the build and before `save` | old | new | cargo on the same target folder: new |
| B. `rerun-if-changed=templates`, and a file in `templates/target/` changed | old | new | cargo on the same target folder: new |
| C. `rerun-if-changed=proto`, and a file behind a symlinked folder in it changed | old | new | cargo on the same target folder: new |
| D. A proc macro that reads a file without telling rustc | old | new | target restored as an archive on a new checkout: new |
| E. The repository's linker script changed | old link | new link | target restored as an archive on a new checkout: new link |

**Repeated on Linux,** all five, on 2026-12-22: x86_64, Linux 6.1, cargo 1.100.1, `ucache` built
from `spike/cargo-cache`. The store was in scope `pr-1`. The "fresh checkout" recreated the
workspace at the same path, with new file times and the committed `Cargo.lock`. In each case the
restore put back every unit, cargo compiled 0 units, and the program printed the old value (E:
the old value of a symbol the linker script sets). A clean build gave the new value. Without
ucache, an archive restored on a new checkout gave the new value in all five. Cargo on the same
target folder, with only the one file changed, gave the new value for A–C and the old one for D
and E, because cargo can't see those reads either.

A sixth case, not a stale result (from the review; not repeated here): restored into another
`--target-dir`, a program looks for its `OUT_DIR` in the old folder.

### Why each happens

- **A:** `save` records a file's content at save time, not the content the build read.
- **B, C:** a folder's hash skips any `target` or `.git` at any depth, and hashes a symlink to a
  folder as `unreadable` without following it.
- **D, E:** a file that a proc macro or the linker reads without declaring it isn't in the key.
  Today's jobs rebuild the workspace's own crates on every run, and that rebuild hides undeclared
  inputs. Restoring those crates as fresh would make D and E a step back from today.

### Inputs missing from the key

The runner image, the system's libraries, the versions of the C compiler and linker, and the
target folder's path. `ci-setup` already has `ImageOS` in its key for this reason. Reads that build
scripts don't declare are missing too. The spike's `--env-salt` covers environment variables only.

## The limits of the trust model

Only the `main` scope is signed. The scope comes from `GITHUB_REF`, so an entry written for `pr-2`
is run by any restore for `refs/pull/2/merge`. An entry written for a tag is run by a push of that
tag, which means by a release. GitHub's cache service keeps refs apart. A bucket of our own
wouldn't. Release and tag builds would have to read only `main`, or nothing.

## What a second step would need first

1. Refuse to store a unit whose source is newer than its dep-info or its build script's output
   (closes A).
2. Close B and C: no skipping of `target`/`.git` below the package root, and follow or refuse
   symlinked folders.
3. Put the missing inputs above in the key, and decide what to do with undeclared reads (D, E):
   keep rebuilding the workspace's own crates, or check them with a clean build.
4. The trust rule for releases and tags.
5. A real cache service, measured: requests per restore, packing, stored bytes.
6. The smaller faults: a damaged blob is never repaired, and when two saves run at once, the later
   one drops the other's entries.

Not fixed in the spike. Whether to take that step isn't decided.
