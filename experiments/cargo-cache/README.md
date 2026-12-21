# ucache: a per-unit cache of cargo's build directory (spike for #325)

Throwaway prototype and measurement harness. Its own cargo workspace (the template's `Cargo.lock`,
`deny.toml` and CI are untouched); not built by CI. Results and the recommendation are in
[RESULTS.md](RESULTS.md); how it was measured is in [bench/](bench/).

```bash
cd experiments/cargo-cache
cargo build --release
cargo test                                   # scenarios + tear properties, real cargo on generated workspaces
UCACHE_TEST_RUNS=40 UCACHE_TEST_TOOLCHAINS=1.100.1,1.99.1 cargo test   # both build-dir layouts
```

## What it does

A cargo *unit* (a library, a binary, a test binary, a build script, the run of one) is the thing cargo
builds as one step. `ucache` saves and restores one entry per unit instead of one archive per job:

| Command | What it does |
| --- | --- |
| `save` | Scans the target directory, computes each unit's key, stores the units the store doesn't have (zstd, parallel), writes a new index. |
| `restore` | Reads the index, keeps the entries whose key is valid for *this checkout*, downloads and unpacks them in parallel, dates them. |
| `verify` | For a target directory that is kept between jobs: removes the fingerprint of every unit whose inputs changed since it was saved or restored, and of what was built against it. |
| `stats` | Where the bytes are: dependencies, workspace crates, build scripts, test binaries, incremental, the rest. |
| `gc` | Deletes blobs no recent index names. |

Cargo 1.100 (stable) keeps a unit in one directory, `build/<pkg>/<id>/{fingerprint,out,run}`; the
manifest says the layout is meant to be "treated directly like a single unit for locking and caching".
Earlier releases spread a unit over `.fingerprint/`, `deps/` and `build/`; `ucache` groups those by the
id in their names. Both layouts are tested.

## The key

`<id>` in a unit's name is cargo's own hash of the package, its features, the profile, the target, the
compiler, RUSTFLAGS (unless it remaps paths) and the ids of the unit's dependencies
(`compute_metadata`, cargo `src/compiler/build_runner/compilation_files.rs`). It does *not* hold
anything that is read at build time. The key of an entry adds that:

| Input | Where it comes from | Why it is in |
| --- | --- | --- |
| the unit's name | the directory name | everything in `<id>` above |
| content of every file the unit read | rustc's dep-info for a compile unit; the `rerun-if-changed` list of a build script's run; `Cargo.toml` of a path package | cargo compares *times* for these; the key compares *content* |
| the environment variables it read | dep-info (`env!`, `option_env!`), `rerun-if-env-changed` | selection; cargo checks these itself too |
| keys of the units it was built against | the fingerprint JSON | selection; cargo's dependency-time check is the second line |
| a salt of variables tools read without saying so (`CC`, `CFLAGS`, `RUSTFLAGS`, …, `--env-salt`) | the environment | the one case neither cargo nor the key can see otherwise |
| the workspace's absolute path | `cargo metadata` | dep-info holds absolute paths (clippy reads `clippy.toml`) |

Files under cargo's registry and git directories are treated as immutable, as cargo does
(`find_stale_file` skips them); files in the target directory (a build script's `OUT_DIR`) stand for
the unit that wrote them, whose key is in this one's.

A unit that cannot be keyed is *not stored*, never stored wrongly: a symlink in the unit, a unit built
against one of those, an unreadable record, a package that `cargo metadata` names twice.

### A build script that declares nothing

Cargo puts the package's newest file time into the fingerprint of the run of a build script with no
`rerun-if-*`: `Precalculated("<secs>.<nanos>s (<newest file>)")`, and every dependent's fingerprint
holds that hash. No restored copy could match it on a fresh checkout, so such a package, and
everything built on it, rebuilt every time (55 workspace units in simee's lint job, 20 in mek's). The entry keeps
the string and the content of *every file of the package*; a restore, after it has checked all of them,
dates the package's files back so cargo computes the same string: the newest file gets the saved time,
the others a second before it (only files newer than that are touched). One changed file is a changed
key, and then nothing is dated and the script runs, as cargo's rule says it should.

## Making restored files fresh to a stable cargo

Stable cargo decides freshness with times (`-Zchecksum-freshness` is nightly-only, and keeps times for
build-script inputs even there; checked in cargo's `unstable.md` at 6467ce4, 2026-12-20). For a unit
cargo compares: each source file's time against the unit's `dep-info` file (`source > dep-info` is
stale); the unit's `invoked.timestamp` against its dependencies' (`dependency > unit` is stale); a
build script's `rerun-if-changed` paths against its `stdout`.

`restore` checks the key of an entry against the checkout, which makes the *content* of everything the
unit read equal to what it was built from. Only then are the entry's files written, and every file
written by one restore gets one time: the moment after writing. That time is

* not earlier than any source file of a restored unit, because a unit with a source dated later than
  the moment the restore began is not restored (cargo would call it stale anyway);
* equal for all restored units, so no unit is "older than its dependency";
* earlier than anything built or edited afterwards, so a later edit or rebuild still marks the unit and
  what is built on it stale.

**It cannot mark a changed file as fresh**, because a time is only written to a unit whose key was just
recomputed from the files as they are. A changed file changes the key, the entry is not used, no
fingerprint exists for the unit, and cargo builds it. What the key cannot see (an undeclared read of the
environment or the file system by a build script, a proc macro that reads files) it cannot see in cargo
either; the salt is the tool for the first.

For a *kept* target directory the same hazard exists in stock cargo: an edit whose file is dated before
the last build is taken as fresh. `verify` closes it with the same content keys.

## Trust: what a pull request writes, main never reads

* A run derives its scope from the CI's own environment (`GITHUB_EVENT_NAME`, `GITHUB_REF`), not from
  files of the checkout: only a push to the default branch writes `main`; any other event writes
  `pr-<n>` or `ref-<ref>`.
* `main` reads `main`. A pull request reads `main` and itself. Nothing reads another pull request's scope.
* A `main` index is believed only if it carries an Ed25519 signature by a key the *reader* trusts (the
  public key is checked in; the private key is a secret of main's job only). An unsigned, forged or
  altered index is passed over for the one before it, and then for a rebuild.
* Blobs are named by their hash; the hash comes from a believed index and is checked when read. A
  swapped blob, a short one, or one that names a path outside the unit is a miss.
* Defense at the store is still needed (a pull request's credential must not be able to write under
  `main/`; with GitHub's cache service the platform's ref scoping does that). The signature is what keeps
  a mistake there from becoming a poisoned `main`.

Tests: `entries_written_by_a_pull_request_are_never_read_by_main_or_another_pull_request`,
`main_refuses_an_index_that_is_unsigned_forged_or_altered`, `a_blob_swapped_for_another_is_refused`,
`a_missing_or_damaged_entry_is_a_rebuild_never_an_error`.

## Correctness tests (`tests/`, crate `tear-pbt`)

`tests/correctness.rs` draws a small workspace and a sequence of edits (constants, a data file that a
build script and `include_str!` read, a Cargo feature, RUSTFLAGS, an `option_env!` and a build-script
variable, a build script that declares nothing, a file set to a time long past or in the future, an edit
whose file is then dated long ago) and, with a damaged store drawn in, builds after each edit as a new
runner would (restore, build, save) and again from nothing. The program's output, the tests' output and
every unit's fingerprint files must agree. It passes 40 runs on each of 1.100.1 (one directory per
unit) and 1.99.1 (the old layout).

Mutations: `a_key_without_file_contents_is_caught` removes the content of files from the key and the
same property fails. `dependency_keys_save_work_but_cargo_is_the_second_line` shows that removing the
dependency keys does *not* give a wrong build, because cargo's own dependency-time check catches it;
`an_undeclared_environment_read_is_a_known_gap_and_the_salt_closes_it` shows the one gap and that
removing the salt reopens it.

## Limits of the prototype

Unix only (hard links, `std::os::unix`); a Windows build would follow the repository's rule (logic
everywhere, a stub for the glue). The store is a directory standing in for a bucket (`--sim-latency-ms`
and `--sim-mbps` make it behave like a network); there is no GitHub cache backend. `incremental/` is not
stored (rustc's incremental state is keyed by its own session hashes; CI profiles turn it off). Doc units
are not stored. A checkout at another absolute path restores nothing useful (the workspace path is in
every key, and dep-info holds absolute paths).
