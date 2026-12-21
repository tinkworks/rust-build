# Research behind the design (read 2026-12-20)

What was read, what was taken from it, and the options that were compared.

## Cargo's own rules (source at rust-lang/cargo `6467ce4`, 2026-12-20)

- **Freshness is by time.** `src/compiler/fingerprint/mod.rs`: `check_filesystem` and `find_stale_item`.
  A unit's reference time is its `invoked.timestamp` (and the `dep-info` file for sources); a source
  newer than `dep-info` is stale, a dependency whose time is newer than the unit's is stale. Build
  script inputs (`rerun-if-changed`) are compared with the script's `stdout`. Files under
  `$CARGO_HOME/{registry,git}` are skipped as immutable (`find_stale_file`).
- **`-Zchecksum-freshness` is still nightly** (`doc/book/src/reference/unstable.md`, tracking issue
  rust-lang/cargo#14136), and says "files ingested by build script will continue to use mtimes".
- **A build script with no `rerun-if-*` puts the package's newest file time into its fingerprint**
  (`LocalFingerprint::Precalculated`, `path.rs` `fingerprint`, which the source calls "somewhat buggy").
- **The unit id** (`compute_metadata` in `build_runner/compilation_files.rs`) hashes the package id
  (relative to the workspace root), features, profile, target, rustc version, the dependencies' ids and
  RUSTFLAGS. It holds no source content, no environment variable and no build script output.
- **Rust 1.100 stabilized the new build-dir layout** (`unstable.md`, "build-dir-new-layout"): one
  directory per unit, `build/<pkg>/<id>/{out,fingerprint,run}`, documented as a unit "so that we can
  treat this directly like a single unit for locking and caching". That is what makes a per-unit cache
  small; the old layout needs a grouping by id.
- **Dep-info** (`fingerprint/dep_info.rs`) lists every file and environment variable rustc read; it
  is the list of inputs, and the same file holds checksums when `-Zchecksum-freshness` is on.

## Prior art

| Tool | What it does | What was taken, what was left |
| --- | --- | --- |
| [Swatinem/rust-cache](https://github.com/Swatinem/rust-cache) | One archive of `target` and the registry per job; leaves out workspace crates (`cache-workspace-crates: false`) because "cargo decides freshness by mtime, and a fresh checkout always looks newer". | The same finding, as the reason workspace crates are left out today. |
| [mozilla/sccache](https://github.com/mozilla/sccache/blob/main/docs/Rust.md) | Caches one rustc invocation by hashing its inputs; local disk or a bucket. Only `rlib`/`staticlib` outputs; no bin, dylib, cdylib or proc-macro (unless opted in), no incremental, absolute paths must match. | Measured beside it. It does not restore a target directory, so cargo still runs every unit, and it can't cache what makes a build slow to finish (build scripts, links). |
| ccache's manifest mode, remote-execution build systems' actions | Two levels: a cheap lookup key, then a manifest of the files the previous run read, verified by content. | The shape of `ucache`: the unit name is the lookup, dep-info and the fingerprint are the manifest. |
| [ci-setup](https://github.com/tinkworks/ci-setup) | The GitHub cache service as one archive per job, keyed by the lock file, manifests and toolchain; `prune` trims what a job no longer uses. | The service client and key rules it already has are what a per-unit store would use. |
| mek [#405](https://github.com/tinkworks/mek/issues/405), [#409](https://github.com/tinkworks/mek/issues/409) | A warm slot's target directory, copied by reflink per job; incremental where the target is kept. | `ucache verify` is the content check that a kept directory needs. |

## Options compared

1. **One archive per job (today).** Restore is fast (5–15 s for 0.2–0.7 GB on a hosted runner), but a
   fresh checkout makes every workspace crate newer than its saved output, so the workspace's own units
   are left out and rebuilt every run (measured: 20 of mek's, 55 of simee's units).
2. **sccache.** Content-addressed, per rustc call. Measured slower than (1) on these workspaces: a lot of
   the time is in units it can't cache.
3. **A kept target directory.** The fastest rebuild; needs a machine that keeps it (a slot), and keeps
   stale units and cargo's time-based freshness.
4. **Per-unit entries by content (chosen).** One entry per cargo unit, a key from content, dated for
   cargo after the content is verified. Costs: more bytes stored per commit and, on a service with a
   high per-request latency, more requests.
5. **Make cargo use checksums (`-Zchecksum-freshness`).** Nightly only; build-script inputs stay on
   times; doesn't save or restore anything by itself.
