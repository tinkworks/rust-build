# Compiler backend, frontend and linker speedups

What each one buys on a large workspace, measured, so the template doesn't carry a setting nobody
checked. Tracked in [#315](https://github.com/tinkworks/rust-build/issues/315). Every number is a
row of [benchmarks.md](benchmarks.md#compiler-backend) (J1 to J17), taken on `hive-4`, a 4 vCPU
VM; the text quotes the rows by id and the tables carry the numbers that matter.

The testbed is [simee](https://github.com/auto-mobile-oss/simee) at `4e5dbd7`: about 885k lines in
53 packages and 134 test binaries, pinned to stable 1.99.1. This template's own workspace is small
(17 test binaries), so a setting that matters there needs a bigger win than one that matters on
simee. simee's macOS-only crates gate themselves out on Linux, so this is the Linux build.

## What to do

| Option | Result on simee | Stable? | Verdict |
| --- | --- | --- | --- |
| Skip `cargo c` before `cargo lint` | Template: after an edit 3.37 s → 1.83 s, clean 47.5 s → 42.9 s (J15) | yes | **Applied** (AGENTS.md, `bump.sh`, `docs/template.md`) |
| Newer stable toolchain, 1.99.1 → 1.100.1 | Core edit 73.4 s → 61.3 s; clean 394.9 s → 416.0 s (J2, J6) | yes | The template already pins 1.100.1 or later (`rust-toolchain.toml`). For simee: [issue](https://github.com/auto-mobile-oss/simee/issues/4581) |
| One integration-test binary per crate | 28 binaries → 1: edit loop 4.95 s → 3.65 s, clean 69.0 s → 58.6 s, `target/debug` 1,436 → 697 MB (J16) | yes | The template already keeps one (`apps/rb/tests/e2e.rs`). For simee: [pull request](https://github.com/auto-mobile-oss/simee/pull/4595) |
| wild linker | Core edit 72.4 s → 67.1 s, leaf edit 11.5 s → 9.5 s (J3); the template 4.27 s → 4.12 s (J4) | yes | Not applied: inside the spread on the template. For simee: [issue](https://github.com/auto-mobile-oss/simee/issues/4581) |
| mold 3.0.0 | Slower than rust-lld on simee (78.2 s against 72.4 s, J3); the same on the template, through clang (4.53 s against 4.64 s, ranges overlap, J4) | yes | No |
| `lto = "off"` in dev | No change (J5) | yes | No |
| Cranelift backend | Clean test build −17% alternated with LLVM (306.6 s against 368.8 s), −24% not alternated (302.5 s against 395.5 s); 250.9 s everywhere, not alternated; editing no faster; tests run 14% slower; 20 tests fail without a fallback (J9 to J11) | nightly | [Owner decision](https://github.com/tinkworks/rust-build/issues/321) |
| Nightly rustc, any flags | Core edit 73.4 s → 54.7 s, but stable 1.100.1 gets 61.3 s of that (J6, J7) | nightly | Owner decision |
| `-Zthreads` (parallel frontend) | No win on 4 vCPUs; clean 9% slower at 4 threads (J8) | nightly | No, on a 4-core machine |
| `-Zshare-generics=y` | Clean −6% when alternated with the control, edits unchanged (J12) | nightly | Within the host's drift: unproven |
| `hint-mostly-unused` on every dependency | Slower: clean +5%, core edit +11% (J13) | nightly | No |

## Method

Following [#31](https://github.com/tinkworks/rust-build/issues/31) and
[`scripts/bench-variants.sh`](../scripts/bench-variants.sh): a fresh `CARGO_TARGET_DIR` per
variant, deleted after the timing (one simee test build is 14 to 17 GB), a warm-up before each
incremental timing, a median of 3 or more, the host's load recorded. `scripts/bench-build.sh` is
that routine for one variant: clean builds, then a no-op, a leaf edit and a core edit. The
variants can't run interleaved because of the disk, so each sitting ends by repeating the first
variant and the clean builds of the main contenders were alternated once more (J9, J12). The
repeats differ by up to 10% (J2 against J3's second rust-lld run), which is why a result under
10% is called unproven. `scripts/profile-summary.py` sums `-Zself-profile` output.

A host's `~/.cargo/config.toml` beats the manifest's `[profile]`, so a machine in low-disk mode
(incremental off, no debuginfo; `scripts/cloud-env-setup.sh` writes it) used to time another build
without saying so. Both scripts now set what the workspace's `Cargo.toml` asks for through
[`scripts/bench-env.py`](../scripts/bench-env.py) and record it. Package overrides, linkers, rustflags
and a rustc wrapper in the host's config still apply: look there first when a number seems off.

`hive-4`'s load average is not a clean figure: most of it is the previous variant's own build
finishing. Nothing else ran on the VM. It was resized from 4 GiB to 16 GiB of memory between my
first and second look; every timed run had 16 GiB.

Nightly-only measurements use a nightly installed beside the pinned toolchain (`cargo +nightly`);
nothing in simee's or this template's toolchain files changed. Nightly 1.103 turns the parallel
frontend on with 2 threads by default, so every nightly variant sets `-Zthreads=1` unless it is
the thing measured.

## Where the time goes (J1)

A clean test build is two thirds LLVM (optimization, code generation, object emission), 30%
frontend (type checking, borrow checking, macro expansion) and 3% linking. The crates that dominate
are `simee-core`, `simee-prototype`, `simee-api` and `simee-body`; the last two of those and
`simee-prototype` build at `opt-level` 2, which is why LLVM weighs so much there.

An edit to `sim-core`, the file nearly everything depends on, is a different build: 2% LLVM, 62%
frontend and 36% linking, because dev builds with `opt-level = 0` have little to optimize and 96
binaries relink. The 96 links sum to 95 s, a median of 0.7 s each and 7.8 s for `simee-api`'s unit
tests. So back-end speedups (Cranelift) help the clean build and a linker helps the edit loop.

## Cranelift

`rustc_codegen_cranelift` (nightly: `cargo +nightly -Zcodegen-backend`, `codegen-backend =
"cranelift"` in a profile) replaces LLVM's code generation. On simee:

- Every crate on Cranelift: the whole workspace builds with no error. A clean test build takes
  250.9 s against 395.5 s for the same nightly with LLVM (J10, J7): −37%, from builds that weren't
  alternated, so the host's drift is in it.
- The tests don't all pass: **20 of 12,695** fail. Most are tests of a panic (`a_panicking_*`,
  `a_call_that_panics_*`, a poisoned lock, a decoder that panics, a panic unwinding past a child
  process); two in the `emu` binary are about a forced exit. A panic that is caught in LLVM-built
  code aborts the process (`SIGABRT`) or fails the test under Cranelift, so unwinding is the gap.
- `[profile.dev.package.X] codegen-backend = "llvm"` fixes it per package. The 11 packages whose
  tests failed (`simee-api`, `simee-api-core`, `simee-api-stream`, `simee-android`, `simee-body`,
  `simee-camera`, `simee-core`, `simee-emu`, `simee-mcp`, `simee-netshape`, `simee-recording`) go
  back to LLVM, and then **all 12,695 tests pass**. The clean build is then 17%
  under LLVM: 306.6 s against 368.8 s, the means of two builds each, alternated (J9). The medians of
  the builds that weren't alternated, 302.5 s and 395.5 s, say 24%. Two of the three heaviest crates, `simee-core` and `simee-api`, are in that list,
  which is why the fallback gives back a third of the gain.
- Editing is not faster: a core edit is 55.6 s with the fallback and 52.9 s everywhere, against
  54.7 s for LLVM (J7, J9, J10), because that build is the frontend and the links.
- Cranelift's code is slower: running the tests takes 211.9 s against 185.7 s (J11, one run each).
- Stable cargo can't read the setting: `codegen-backend` in a manifest or in `.cargo/config.toml`'s
  profile makes cargo 1.100.1 refuse to build. A separate file works and leaves stable alone:
  `cargo +nightly --config clif.toml build`, where `clif.toml` holds `[unstable] codegen-backend =
  true`, `[profile.dev] codegen-backend = "cranelift"` and the per-package `llvm` entries (checked on a
  two-package project, then not on simee).

The 20 failing tests are a ready conformance list for any Cranelift backend that wants to be a
drop-in. tinkworks/brrrlift is the owner's own Cranelift backend (exploration in
tinkworks/mek#359), public; this study didn't touch it. The
clean-build and unwinding numbers above are the bar it starts from: 17% on a mixed workspace with
the fallback, up to 37% without it (not alternated), and the unwinding tests as the first correctness target.

The cost and the decision are in the [owner decision](https://github.com/tinkworks/rust-build/issues/321).

### What failed or was missing with upstream `rustc_codegen_cranelift` on simee

For tinkworks/brrrlift (exploration: tinkworks/mek#359). Upstream here is the nightly's
`rustc-codegen-cranelift-preview` component, 1.103.0-nightly (2026-12-18), on x86_64 Linux.

- **Compile failures: none.** `cargo build --workspace --all-targets --keep-going` built all 53
  packages with default features (the whole dependency tree, build scripts and proc macros
  included, which cargo builds for the host with LLVM regardless; the C builds such as
  `aws-lc-sys` use `cc`). No ICE, no unsupported-intrinsic or SIMD error: the SIMD users in the
  tree (`simdutf8`, `multiversion`, `encoding_rs`, `crc32fast`, `zlib-rs`) compiled. Not built:
  `--all-features`, and the `feature` combinations simee's CI uses beyond the default.
- **Run-time failures: 20 of 12,695 tests**, listed below, all in packages whose tests catch or
  survive a panic or check a forced exit. Panic unwinding is the gap; nothing else differed.
- **Inline assembly:** the one `asm!` user in the workspace, `emu-hvf/src/ffi.rs`, is macOS
  aarch64 code that Linux doesn't build, so it is untested. Same for the hypervisor crates and
  everything gated `#![cfg(target_os = "macos")]`.
- **aarch64 and macOS:** not measured at all. Upstream's component on this nightly lists only
  x86_64 Linux as installed here; whether `aarch64-apple-darwin` has the component, and how its
  Mach-O output and unwinding behave, needs a Mac.
- **Stable availability: none.** `rustup component list --toolchain 1.100.1` has no Cranelift
  component, and stable cargo refuses `codegen-backend` in a manifest or a profile of
  `.cargo/config.toml` (see above). It takes `cargo +nightly`, `[unstable] codegen-backend = true`
  (or `CARGO_UNSTABLE_CODEGEN_BACKEND=true` under nextest, which calls cargo itself and drops
  `-Zcodegen-backend`) and a profile key.
- **Incremental and debuginfo:** incremental builds worked (the core-edit rows); the dev profile's
  `line-tables-only` debuginfo built, but whether the resulting backtraces and line tables are
  right was not checked.
- **Opt-level:** ignored by Cranelift, so simee's per-package `opt-level` overrides (the hot-path
  crates at 2 or 3) run unoptimized-quality code in a Cranelift build; the tests that passed did
  so inside their time budgets, and the whole test run was 14% slower (J11).

The 20 failing tests (package, test): `simee-android` `logcat::tests::a_panic_unwinding_kills_the_child`;
`simee-api` `device_queue::tests::a_panicking_call_releases_its_ticket`,
`journal::tests::the_revert_flag_clears_when_a_revert_panics`,
`scene_record::tests::a_panicking_take_clears_its_slot`; `simee-api-core`
`params::tests::bytes_go_beside_the_result_only_while_a_caller_takes_them`,
`progress::tests::an_interruptible_job_returns_its_result_or_is_let_go_of_at_once_and_undoes_it`;
`simee-api-stream` three `a_panicking_turn_*` / `a_turns_thread_that_dies_twice_*` tests;
`simee-body` `body::tests::a_module_that_sizes_another_way_opts_out_of_the_dpi_check`;
`simee-camera` `movie::tests::a_decoder_that_panics_fails_the_frame_instead_of_the_thread`;
`simee-core` `boot_watch::tests::a_call_that_panics_is_lost_not_a_timeout`,
`boot_watch::tests::an_abandoned_call_that_panics_later_is_no_longer_counted`,
`scratch::tests::a_panicking_test_still_removes_it`,
`worker::tests::a_panicked_job_is_an_error_and_resets_its_workers_state`; `simee-emu` (the `emu`
binary) two tests about a forced exit and a stopped machine flushing logs;
`simee-mcp` `tasks::tests::a_tool_error_is_a_completed_task_and_a_panic_a_failed_one`;
`simee-netshape` `proxy::tests::a_poisoned_outbox_fails_the_device_side`; `simee-recording`
`recording::store::tests::a_panicking_writer_releases_the_lock_and_writes_nothing`. Eleven were
`SIGABRT`s; the rest were plain failures, one with a leaked child process.

## Parallel frontend (J8)

`-Zthreads=N` (on by default at 2 threads on nightly since 2026-11-16) did not help here: on 4
vCPUs cargo already compiles several crates at once, and extra frontend threads compete with them
for the cores. A clean test build takes 395.5 s with one thread, 409.9 s with two and 431.4 s with
four; the core edit 54.7, 58.3 and 58.2 s. The announcement expects scaling to stop at about 8
threads and memory use to grow with the thread count
([Rust blog](https://blog.rust-lang.org/2026/11/16/enabling-parallel-frontend-on-nightly/)). A
machine with idle cores while one big crate compiles might gain; this one doesn't. Not measured:
`-Zthreads` on an 8 or 16 core host, or on the single long crate with nothing else running.

## Linkers (J3, J4)

Linking is 36% of the CPU time of a `sim-core` edit (J1), so this is the item with a lever on
editing. rust-lld is the default on x86_64 Linux. mold and wild are called through clang, the default through gcc:

| Linker | simee core edit | simee leaf edit | template `rb-core` edit |
| --- | --- | --- | --- |
| rust-lld (default) | 72.4 s | 11.5 s | 4.27 s |
| mold 3.0.0 | 78.2 s | 11.0 s | 4.53 s |
| wild 0.11.0 | 67.1 s | 9.5 s | 4.12 s |

wild is 7% under rust-lld on the core edit and 18% on the leaf edit; mold, which uses every core
for one link, is slower when cargo links several binaries at once on 4 cores. wild's ranges overlap
rust-lld's at the top (65.6–69.6 against 69.4–78.2 s), so it's a likely gain on simee and nothing
measurable on the template. The clean builds don't differ beyond the drift. Whether linking
dominates the test binaries: it is a third of an edit's CPU time and the binaries are many and
small (median 0.7 s). `.cargo/config.toml` keeps its note and gains wild's row.

## Fewer test binaries (J16)

Each `tests/*.rs` file is its own crate and its own link. Merging `simee-prototype`'s 28 into one
(`tests/it.rs` with `#[path]` modules, `autotests = false`): the build after an edit is 26% faster
(4.95 s → 3.65 s), a clean build 15% (69.0 s → 58.6 s) and `target/debug` half the size (1,436 →
697 MB). It costs nothing at run time (nextest runs a process per test). Through simee's quiet-host gate (`scripts/bench/build-times.sh --only inc-prototype`), the whole workspace's test build after the same edit goes from 34.3 s to 30.6 s (medians of 6 and 3; the ranges overlap), because five crates rebuild and the test binaries are a small part of it. simee has 78 integration test files in 13
crates; what merging all of them is worth on the core edit (96 links, 95 CPU seconds, J1) is not
measured. This template already has the rule (AGENTS.md: one integration binary,
`apps/rb/tests/e2e.rs`).

## Share-generics, hint-mostly-unused, build overrides, LTO (J5, J12, J13)

- `-Zshare-generics` (its default depends on a crate's `opt-level`) set for every crate took the clean build from 358.1 and 379.4 s to 336.2 and 360.5 s when alternated (J12): a
  6% gain, the same size as the drift, so unproven. It needs nightly either way.
- `hint-mostly-unused` (nightly, [cargo docs](https://doc.rust-lang.org/nightly/cargo/reference/unstable.html))
  on every dependency made things slower: clean +5%, core edit +11% (J13). Dependencies simee
  uses mostly (serde, tokio, clap) are the wrong place for it; it is meant for huge crates of which
  a binary uses a few items (platform bindings). Not tried on one named crate.
- `[profile.dev.build-override] opt-level`: already 0 in simee and in this template, which is the
  cheapest setting; nothing to measure.
- `lto = "off"` for dev builds: no change (J5). The profile does list thin-local LTO passes
  (`LLVM_thinlto`, in the optimized crates), but turning them off moved nothing measurable.

## The frontend cost in simee's code (J17)

`cargo llvm-lines` says `simee-core` is 2.15M lines of LLVM IR in 71,340 function copies and
`simee-api` 1.50M lines in 44,070. The largest single function is 0.2% of `simee-core`: the cost
is volume, not one hot generic. 55% of `simee-core`'s IR is instances of `core`, `alloc` and
`std` generics, 18% serde code. `-Zmacro-stats` agrees: 250 `derive(Deserialize)` expansions
produce 64,488 lines (3.8 MB of tokens) in `simee-core`, and `simee-api` expands `json!` 11,135
times into 47,563 lines. What would shrink them is cutting derives (serde's `Deserialize` on
types never read from JSON), replacing many `json!` literals with typed structs, and splitting
the two crates, which simee's `sim-core` split epic is already doing. I didn't change simee's
code, so the size of those wins is not measured.

## The check path (J14, J15)

cargo already starts a crate's dependents when its metadata (`.rmeta`) is ready (pipelining), so
there is nothing to switch on. `cargo check` and `cargo clippy` don't share work, though: clippy
rebuilds every crate's metadata with its own driver. On simee, `check` then `clippy` in one target
directory costs 127.4 s + 104.7 s, almost twice the clippy alone (132.0 s), and `check` after
`clippy` redoes 96.3 s of work. After a core edit it is 21.7 s for check and 32.3 s for clippy.

`cargo lint` (clippy, `-D warnings`) reports everything `cargo c` does, so the "after any change"
line `cargo c && cargo lint && cargo t` paid for the same compile twice. The template's gate is now
`cargo lint && cargo t`; `cargo c` stays the fast inner-loop alias (J15: after an edit
3.37 s for both against 1.83 s for lint alone, and clean 47.5 s against 42.9 s).

## Toolchain version alone (J6, J7)

A newer compiler is a win before any flag. On the core edit: stable 1.99.1 73.4 s, stable 1.100.1
61.3 s (−16%), nightly 1.103 54.7 s (−25%). Clean builds went the other way: 394.9 s, 416.0 s and
395.5 s. 1.100.1's slower clean build is likely real but small: it ran 408–417 s against 371–401 s for
1.99.1 across three sittings, and 1.99.1 took 383.5 and 393.3 s in the alternated round, so
at most 5% beyond what the host drifted. About two thirds of the nightly's gain on the core edit
(12.1 of 18.7 s) is already in the stable release.

## What needs a Mac

Not measured here (Linux only): macOS's linker (the earlier work found ld-prime unbeaten, #31),
`split-debuginfo` there, the Cranelift backend on macOS (its aarch64 Apple support, and the
hypervisor crates' inline assembly, which Linux doesn't build), wild (Linux only), and how
`simee-apple-tooling`, `simee-coresim` and the other crates `#![cfg(target_os = "macos")]` change
every figure above. A GUI workspace of its own was not measured.

## Not done

- Applied to the template: only the `cargo lint && cargo t` gate. Its toolchain, profile, linker
  and test layout already match what the study found best on stable.
- simee: the `simee-prototype` test merge is a pull request
  ([auto-mobile-oss/simee#4595](https://github.com/auto-mobile-oss/simee/pull/4595), with its row in
  simee's `docs/benchmarks.md`: the gate-passing run through `scripts/bench/build-times.sh`). The
  bump to 1.100.1 and wild are an issue with these rows
  ([#4581](https://github.com/auto-mobile-oss/simee/issues/4581)), not made: the bump touches the
  toolchain pins of simee and its other build systems, and wild's gain is inside the drift. Merging simee's
  other test binaries is not started.

## Sources

- [Rust blog, 2026-11-16: the parallel frontend on nightly](https://blog.rust-lang.org/2026/11/16/enabling-parallel-frontend-on-nightly/): 2 threads by default, scaling expectations, memory.
- [Rust project goals 2026: improve rustc_codegen_cranelift performance](https://goals.rust-lang.org/2026/improve-cg_clif-performance.html) and [Fast Builds](https://goals.rust-lang.org/2026/roadmap-fast-builds.html): the Cranelift and wild plans, the reported 5 to 30% range which this study's 17% is inside.
- [Cargo unstable features](https://doc.rust-lang.org/nightly/cargo/reference/unstable.html): `codegen-backend` and `hint-mostly-unused`.
- [#31](https://github.com/tinkworks/rust-build/issues/31): the measurement method this follows.
