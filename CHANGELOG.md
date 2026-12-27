# Changelog

User-visible changes, in the [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) format.
Don't edit this file: add a fragment in [changelog.d/](changelog.d/README.md).
The pull request after each release (`scripts/release/green.sh bump`) folds the released fragments and
anything under `## [Unreleased]` into the release's heading.

## [Unreleased]

## [0.1.0] - 2026-12-16

### Added

- Property and model tests with tear (`tear-pbt`): tunnel path codec, pagination cursors and page
  walks, allowlist rules against a reference, retry delays, token tampering, and models of the
  circuit breaker and rate limiter under a fake clock. PR CI runs them at a fixed seed; a nightly
  workflow and `make props` at a random seed with 50,000 cases.
- Lint baseline: clippy `pedantic` with named, reasoned allows; `#[allow]` without a reason is
  denied (use `#[expect(.., reason = "..")]`); rustdoc lints, and CI builds the docs with
  `-D warnings`; `clippy.toml` disallows `std::thread::sleep` and `Command::new` without a
  reasoned `expect`.
- CI `features` job: every feature of every crate checked on its own (cargo-hack); `deny` job
  also fails on unused dependencies (cargo-shear).
- MSRV policy (docs/development.md#msrv): `rust-version` follows the pinned toolchain, and a test
  fails when `rust-version`, the toolchain and `clippy.toml`'s `msrv` disagree.
- nextest test groups for the heavy e2e tests; `scripts/ci/flaky.sh` warns on any test that
  passed only on retry, should a retry ever be configured (CI's profile has none).
- Daily `Audit` workflow: RustSec advisories against the root and desktop lockfiles and
  `bun audit` for web/, reported in one issue that closes itself when clean.
- Dependabot covers web/ (bun), desktop/ (cargo) and `rust-toolchain.toml`, each with an explicit
  cooldown.
- CONTRIBUTING.md, issue forms (bug, feature; security reports go to SECURITY.md) and a PR
  template.
- `scripts/lint.sh` (`make lint-scripts`, CI job `scripts`): actionlint, shellcheck, typos
  (US English) and zizmor over workflows, scripts and docs.
- Data-layer tests run on the in-memory fakes by default and, with `RB_TEST_DATABASE_URL` set,
  on a throwaway database each (`rb_db::testdb`). CI's `integration` job runs them on every
  supported Postgres major (15, 16, 17, 18).
- `docker-compose.yml` at the repository root (Postgres 17, Valkey 8, an OpenTelemetry collector
  and the API), the stack `rb devup` drives; `rb devup env` matches its ports and credentials.
  The README lists every `rb` command.
- `rb mcp`: an MCP server over stdio with one tool per capability-table method. Tool annotations
  come from each method's safety class, and results carry the full JSON as text (plus
  `structuredContent` on protocol revision 2025-06-18).
- `cargo binstall` metadata on `rb`: `cargo binstall --git https://github.com/kaeawc/rust-build rb`
  installs the prebuilt release binary for Linux, macOS or Windows instead of compiling it.
- Table walk (e2e test): every capability-table method is called through HTTP `/api/call`,
  `rb mcp` and `rb call`, and judged against `apps/rb/tests/table-walk/baseline.json`. A new
  method that needs parameters and has no entry in `fixtures.json` fails it as a gap. Each run
  writes `report.json` and `report.md` to `target/tmp/table-walk/<commit>/`.
- Background jobs metrics: with `rb serve --jobs`, `/metrics` reports jobs enqueued, completed,
  failed and discarded by kind, run time by kind, and jobs by state.
- The Postgres job store is tested against the same contract as the in-memory one (concurrent
  claims, uniqueness, retries, rescue, periodic jobs, LISTEN wakeups, transactional enqueue) in
  the CI `integration` job.
- `make stress` and a weekly `stress` workflow run the tests on an overloaded host on purpose
  (one-process libtest at 16 × cores threads and nextest at 4 × cores, under a CPU and fork
  burner), so load flakes show up there first. `docs/timing-tests.md` has the rules for tests
  that use real threads, sockets or processes.
- `rb_core::wait::until` / `until_blocking`: wait for a condition with a deadline measured by a
  `Clock`, failing with the name of what was awaited.
- CI `semver` job: once a crate is on crates.io, a PR that breaks its public API fails
  (`cargo semver-checks`). Label the PR `breaking-change` for an intended break.
- `scripts/cli-start.sh` times `rb` start-up against the process floor, and
  [docs/development.md](docs/development.md#cli-cold-start) says how to tell whether clap's
  command tree is worth a fast path. Today it isn't ([P1–P4](docs/benchmarks.md#cli-start-up)).
- `scripts/cloud-env-setup.sh` sets up a fresh Linux VM, container or cloud agent: system
  libraries, the pinned toolchain and every tool at CI's version (ci/tools.txt; downloaded
  tarballs checked against ci/tools.sha256), then warms the cargo caches. Safe to re-run;
  `.devcontainer/` runs it.
- Formal checks, aimed narrowly (docs/verification.md): a TLA+ spec of the job queue's claim,
  rescue and finish protocol, loom model tests for `rb loadgen`'s request budget, and a Kani proof
  of the tunnel path's percent-escape decoding. Each runs as a step of an existing CI job only when
  its files change, and in full every night; `scripts/verify.sh` runs them locally.
- Fuzz targets for the tunnel path, allowlist, token and cursor parsers, run nightly by the
  `Fuzz` workflow (docs/fuzzing.md).
- `scripts/template/init.py --license fsl|mit|apache|dual` picks a new project's license; every
  manifest, license file, the README, CONTRIBUTING and the release metadata follow it.
- Low-disk mode for small VMs and cloud agents: `RB_LOW_DISK=1` (or under 20 GB free or 8 GB of
  RAM) builds without incremental output or debuginfo, caps build jobs by RAM, prunes
  `target/*/incremental`, and fails early with "N GB free, need M" instead of a full disk
  mid-link. `scripts/check.sh` runs the gates in it, and `scripts/cloud-env-setup.sh` switches it
  on for the VM it sets up.
- The pre-push gate can sign what it checked: `scripts/prepush.sh --attest` runs the checks in a
  clean worktree of HEAD and stores a signed `(tree key, checks, tools, result)` statement at
  `refs/attest/<sha>`. PR CI's new `attest` job verifies it against the signer allowlist in
  `ci/attest-signers.txt` (docs/attest.md).
- `scripts/profile-op.sh`: where an operation's time goes. It seeds `rb serve` with production-sized
  state, times the operation (median, p90), samples the server with `perf` and splits the samples
  into categories (kernel, hyper, routing, store, …) from `scripts/profile/categories.tsv`
  ([O1–O7](docs/benchmarks.md#where-an-operations-time-goes)).
- Releases check their one-time setup first: a crate that was never on crates.io fails the
  `verify` job in seconds (a warning on the release PR's dry run) instead of the publish job
  after every build. `scripts/release/first-publish.sh` does the first publish and prints each
  crate's trusted-publisher page; `scripts/release/setup-github.sh` creates the environments.
- `scripts/template/strip.py --drop <components>` strips the template down to what a project
  needs: the desktop app, the web UI, the TLS tunnel, the fuzz targets or the unsafe-boundary
  example go, along with every workspace entry, feature, subcommand, test, CI job, Makefile target
  and doc section that refers to them. `--dry-run` shows what would change, `--check` verifies
  nothing is left, and a second run changes nothing (docs/strip.md).
- Template setup: `scripts/template/init.py --name <prefix> --bin <binary> --repo <owner/name>`
  renames the crates, binary, environment variables, metrics, image, tap and links in one idempotent
  run, and [docs/template.md](docs/template.md) lists the settings, secrets and optional parts to
  delete. A `Template` workflow checks that a renamed copy still builds and passes its tests.
- Template updates: a project made with `scripts/template/init.py` records where it came from in
  `.template.toml`, and `scripts/template/update.sh` lists the template's later changes to the
  shared build, CI and script files, then applies them renamed to the project (`--patch | git
  apply --reject`).
- Issue triage: `.github/labels.tsv` defines state labels (`needs-decision`, `needs-evidence`,
  `needs-plan`, `likely-done`, `blocked`) and the labels workflows read; `scripts/repo/labels.sh`
  creates or updates them. [docs/triage.md](docs/triage.md) says when to use each and how to link
  issues with GitHub's sub-issue and blocked-by relationships; the bug form asks for a done-when.

### Changed

- License: `MIT OR Apache-2.0` (was MIT), with `LICENSE-MIT` and `LICENSE-APACHE` in every crate
  and release archive.
- Every CI tool is pinned in `ci/tools.txt`, read by CI, `make tools` and `scripts/lint.sh`;
  `make tools` no longer pipes a script from cargo-binstall's `main` branch into bash.
- CI: main's runs are coalesced instead of cancelled (one run covers every merge since the last
  finished run, and its summary lists them); any job of `ci`, `web` or `miri` runs alone at any
  commit through "Run workflow" or `scripts/ci/dispatch.sh` (docs/ci.md). Docs- and web-only PRs
  skip the Rust steps with every check green; a final `ci` job is the one check to require;
  `merge_group` is supported; caches no longer save on failure or from dispatched runs.
- CI's nextest profile no longer retries failed tests: a retry hid tests that fail under load.
  The tunnel tests now fail by name when connections stay open, instead of returning after a
  fixed number of polls.
- `rb tunnel`: a stream path whose escape has a sign (`%+F`) is rejected instead of decoded.
- Jobs still running when the shutdown grace period ends are put back as available with that
  attempt refunded, instead of staying `running` until the hourly rescue.
- The desktop app reads the traffic table through the capability table
  (`POST /api/call/admin.traffic`) instead of its own REST route.
- `rb cert` on Windows now prints a warning that it could not restrict access to `key.pem`, where
  it used to skip that step silently.
- `--key` and `--client-key` log a warning when the private key file is readable by group or
  others (like ssh); on hosts without file modes they stay quiet.
- Releases go through a PR: `make release VERSION=X.Y.Z` opens it, and merging it builds,
  publishes and only then tags `vX.Y.Z`. A release that fails partway finishes with "Re-run failed
  jobs".
- The release PR runs the whole release build as a dry run (every target built, packaged and
  smoke-tested from its archive), so a broken target fails before the merge, not after the tag.
  Other PRs that touch only `Cargo.toml` skip the release workflow in seconds.
- Changelog entries are fragments in `changelog.d/` (one file per change), folded into
  CHANGELOG.md by `release.sh`; a `Changelog` check asks every PR that changes shipped code for
  one, or for the `no-changelog` label or a `No changelog: <reason>` line.
- Clippy rejects `Instant::now`, `SystemTime::now` and `tokio::time::sleep` without a reasoned `expect`. A project made
  from the template gets the rule with its next update, and has to change its own calls (docs/development.md, Lints).
- Desktop: `cargo test` and the CI desktop job (`ci` profile) build dependencies at
  `opt-level = 0`; `cargo build`/`run` keep opt-level 2. A clean desktop test build takes 75 s
  instead of 264 s on a 4-vCPU VM ([B6](docs/benchmarks.md#build-loop)); the tests themselves run
  0.16 s slower ([B7](docs/benchmarks.md#build-loop)).
- Dev builds use 16 codegen units for the workspace's own crates instead of 256: an edit in
  `rb-core` rebuilds the tests faster ([B8](docs/benchmarks.md#build-loop)).
  `scripts/bench-variants.sh` compares build settings that way: a fresh target dir per variant,
  alternated rounds, medians and the host's load.
- Checkouts use LF line endings on every host, Windows included (`.gitattributes`), and an
  `.editorconfig` matches the formatters.
- The project is now licensed under FSL-1.1-ALv2 (the Functional Source License; each release becomes Apache-2.0 after two years) instead of MIT OR Apache-2.0.
- The in-memory user store finds a page's cursor by binary search instead of scanning to it: a
  page near the end of 500,000 users went from 0.92 ms to 0.13 ms
  ([O5, O6](docs/benchmarks.md#where-an-operations-time-goes)).
- `rb-db`'s migrations moved from `sql/migrations` to `crates/rb-db/migrations`, inside the crate,
  so `rb-db` can be packaged for crates.io.
- A published `rb-web` serves the web UI: the release copies `web/dist` into the crate's
  gitignored `dist/` before packaging. The release refuses to package or publish with modified
  or untracked files, and passes `--allow-dirty` only for that ignored copy.
- A tool made from the template releases by dispatch only: the `Release` workflow tags the newest `main` commit
  whose own CI run passed, as it is, even while `main` is red at its tip, holds a lock (`release-in-progress`) so
  one release runs at a time, and opens a pull request that moves `main` to the next version. Merging a version
  change no longer releases anything. A tool needs the App's secrets (`GH_APP_ID`, `GH_APP_PRIVATE_KEY`) and its
  `ci.yml`'s new `scope` job before `releases.py add` copies the new files (the new-tool skill's `RELEASING.md`).
- A tool's `Release` workflow asks release-plan 0.4.0 what to do instead of deciding in shell: `lock` about a
  lock another run left, and before a failed job deletes its own; `pick` which commit to release; `bump` main's
  next version; and in `ci.yml`, `scope` whether the bump pull request only moves versions, which replaces
  `scripts/bump-scope.py`. Release tags are annotated with the run that made them (`release: run <id>`). A tool
  needs release-plan 0.4.0 pinned before `releases.py add` copies the new files.
- Builds with Rust 1.100.1; the crates' minimum supported Rust version (`rust-version`) is now
  1.100.
- `rb-db` without its `postgres` or `valkey` feature no longer pulls in `tokio`, `tracing` or
  `rb-tls`, and `rb-jobs` and `rb-server` depend on `rb-db` only with `postgres`.

### Fixed

- Circuit breaker: a half-open probe whose call was cancelled (a timeout, a dropped request) kept
  the probe slot forever, so the breaker rejected every later call.
- Rate limiter: a negative rate drained the bucket below zero; it now never refills.
- Tunnel allowlist: an exact IPv4 rule now allows its IPv4-mapped IPv6 form (`::ffff:a.b.c.d`), as
  the equivalent `/32` rule already did.
- Retry backoff, rate-limit waits and `parse_duration` no longer panic on delays past
  `Duration`'s range (a job with many attempts, a tiny or NaN rate); they cap at `max_delay`,
  saturate, or return `None`.
- Background jobs: a job whose worker died on its last attempt is discarded by the hourly rescue
  instead of being run again past `max_attempts`, so a job that crashes its worker every time no
  longer retries forever.
- A job retried or snoozed for longer than about 272 years (`Duration::MAX`, meaning "never") is
  scheduled that far out on every store: the in-memory store panicked, the Postgres store
  failed the update, and on Windows the in-memory store would have run it at once.
- The container image's license label and the Homebrew formula say `FSL-1.1-ALv2`, as the
  crates do (they said `MIT`).
- `rb_core::ratelimit::Bucket::wait_time` returns `Duration::MAX` (never) for more tokens than the
  burst or for a bucket that doesn't refill, instead of a short or zero wait that kept a
  sleep-and-retry caller looping.
- Tunnel: a connection aborted at the shutdown drain timeout is counted closed, so the `active`
  connections gauge returns to zero after shutdown instead of keeping the aborted ones.
- The TLS tunnel server no longer counts a multiplexed client that hangs up after its last stream as
  a failed connection.
- A tunnel stream path whose host decodes with a bracket (`/tcp/%5Bz/67`) is refused instead of
  naming a different host than the one it encodes.
