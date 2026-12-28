# Using this repository as a template

A new project starts as a copy of this tree that still builds and passes its tests, then gets
renamed in one command. The template has no `{{placeholders}}`: it stays a working project, and the
`Template` workflow checks on every change that the rename still works.

For a small command-line tool, use the `new-tool` skill (`.claude/skills/new-tool/SKILL.md`) in place
of the steps below: it runs these scripts, then cuts the result down to one crate.

## 1. Create the repository

"Use this template" on GitHub, or:

```bash
gh repo create you/acme-tools --private --template tinkworks/rust-build --clone
```

## 2. Rename

```bash
scripts/template/init.py --name acme --bin acme --repo you/acme-tools --license fsl --dry-run
scripts/template/init.py --name acme --bin acme --repo you/acme-tools --license fsl
```

- `--name` is the crate prefix: `rb-core` → `acme-core`, `rb_core::` → `acme_core::`, `RB_*`
  environment variables → `ACME_*`, the `rb_` metric names → `acme_`.
- `--bin` is the CLI, its package and its release archives (`rb serve` → `acme serve`, `apps/rb` →
  `apps/acme`, `rb-1.2.3-<target>.tar.gz` → `acme-1.2.3-<target>.tar.gz`); it defaults to `--name`.
- `--repo` replaces `tinkworks/rust-build` everywhere: the GHCR image, the Homebrew tap and formula
  (`you/homebrew-tap`), `CODEOWNERS`, `SECURITY.md`'s advisory link, the README title, the desktop
  bundle id (`com.you.`).
- `--license` is the project's license, decided now: changing it after outside contributions needs
  every contributor's consent. The template is `fsl` (`FSL-1.1-ALv2`, the Functional Source
  License: source-available, no competing service for two years, then Apache-2.0); left out, a
  generated project keeps it, with `LICENSE-FSL.md` and the copyright line
  `Copyright 2026 Jason Pearson`, so edit that line if the project has another licensor. `dual`
  (`MIT OR Apache-2.0`), `mit` or `apache` need their `LICENSE-*` files added first; each sets that
  license in every manifest, removes the other `LICENSE-*` files and each crate's link to them, and
  rewrites the README's License section and CONTRIBUTING's line. The release reads it from
  `Cargo.toml` for the image labels (`release-plan license`) and the Homebrew formula
  (`release-plan brew`); an e2e test fails if the files disagree.

It refuses a dirty tree, so `git diff` shows exactly what it did, and it records where the project
came from in `.template.toml` (step 7). It rewrites every tracked text
file, moves the renamed paths, re-locks the workspace members in each `Cargo.lock` (nothing else
is updated), runs rustfmt, and lists anything that still names the template (`--strict` makes that
an error). A second run changes nothing. Links to other repositories it can't know about
(`kaeawc/golang-build`, the waaagh action) stay and aren't listed.

Then check and commit:

```bash
cargo lint && cargo t
git add -A && git commit -m "Rename from the template"
```

## 3. Delete what you won't use

`scripts/template/strip.py --drop <components>` removes the optional parts (the desktop app,
the web UI, the TLS tunnel, fuzzing, the `unsafe` boundary example) and everything that refers
to them; `--list` names them and [docs/strip.md](strip.md) says what each removes. Run it on a
clean tree, then `cargo c && cargo t` and commit. The server's database and job parts can't be
stripped yet: delete `crates/rb-jobs` or `crates/rb-db` by hand if you must, and `cargo c` names
what still refers to them.

`app-broker.yml`, `ci-tick.yml` and `travel-sweep.yml` only work with the waaagh GitHub App (secrets `GH_APP_ID`,
`GH_APP_PRIVATE_KEY`); delete all three unless you install it. If you do, first add an environment called
`app-broker` that only the branch `main` can use, without reviewers or custom protection rules, and put the two
secrets there: `app-broker.yml` and `ci-refresh.yml` read them in it. GitHub silently creates a missing
environment, without any rule, when a workflow that names it first runs.

## 4. Delete the template's own files

- `scripts/template/check.sh`, `scripts/template/check-brew.sh`, `scripts/template/check-rerun.sh` with
  `scripts/template/fake-gh.sh`, and `.github/workflows/template.yml`: they check the template itself, and all
  but `check-rerun.sh` fail in a renamed tree. Keep `scripts/template/init.py` and `update.sh`,
  `.template.toml` and this file: they bring in later template changes (step 7).
- `.claude/skills/new-tool/`, `scripts/template/new-tool-check.sh`, `scripts/template/check-tool-release.sh` and
  `scripts/template/check-tool-tap.sh`: they make new tools from the template itself, and check them.
- `.claude/skills/dogfood/`: the template's own improvement loop.
- `CHANGELOG.md`: keep the header, empty `## [Unreleased]`; delete the fragments in
  `changelog.d/` (keep its `README.md`).
- `docs/research/`: the template's design notes. Delete it, or keep what you want to cite.
- `docs/benchmarks.md`: every row is a measurement of the template on its machines. Delete the
  rows (keep the format notes), then measure your own; the README quotes rows by id, so update
  or drop those sentences with them (`cargo t` checks that the README's row links resolve).
- The README: replace the introduction and "Mapping from golang-build".

Then fit `ignore` in the root `Cargo.toml` (`[workspace.metadata.one-unit]`) to what is left: the files
outside every crate that `one-unit affected` may skip. `update.sh` brings it to a project made before it
was there.

- Drop the entries you don't have: one-unit answers 125 ("can't tell") to every change while one is missing.
- Add your own, but no file a test reads. Below an ignored directory, name such a file in
  `[package.metadata.one-unit] reads` of the crate whose test reads it; so too `README.md` or
  `AGENTS.md`, which then run that crate's tests in place of a 125. `cargo t -p <name>-classify` fails when an
  entry is missing or hides a read it knows of (from the sources and `ci/runtime-reads.txt`). A project
  made before that check copies `crates/rb-classify/src/ignore.rs` too: `update.sh` doesn't carry it.
- A change to ignored files alone is still 125: there is no crate to check. Run nothing then, as
  `scripts/prepush.sh --quick` does. [How many merges get an answer](benchmarks.md#what-a-changed-crates-check-can-answer).

## 5. Repository settings

The README's "Repository security" section lists what the template's own repository has on. On
the new one:

- **Branch rules** for `main`: require the `ci` check, squash merges only, no deletion or force
  push. Tag rules: tags immutable.
- **Actions:** allow GitHub-owned actions plus `Swatinem/rust-cache`,
  `taiki-e/install-action`, `tinkworks/ci-setup` and `tinkworks/ci-verdict` (the workflows pin them
  by SHA); workflow token read-only; require approval for outside contributors' runs.
- **Security:** secret scanning with push protection, Dependabot alerts and security updates,
  private vulnerability reporting.
- **Interaction limit** (collaborators only): `interaction-limits.yml` renews it monthly with an
  `INTERACTION_LIMITS_TOKEN` secret (a fine-grained token with Administration: write). Without the
  secret its scheduled run fails; delete the workflow if you don't want the limit.
- **Labels:** `scripts/repo/labels.sh` creates the triage labels ([docs/triage.md](triage.md)) and
  the two the workflows read, `no-changelog` and `breaking-change`.

## 6. Releases

The README's "Releases" section, in order: `scripts/release/setup-github.sh` for the `release`,
`crates-io` and `app-broker` environments, a GitHub App and its key, the `HOMEBREW_TAP_TOKEN` secret (or the `HOMEBREW_TAP=false`
variable), and the first crates.io publish if a crate opts in. For the tap, set `FORMULA_DESC` in
`release.yml`: it is the formula's description, and `init.py` leaves the template's there. The
formula is named after the repository, in lower case; on Linux it installs the musl build. If the tap
has a `scripts/check.sh`, the release runs it with `names` in a job without the token, and pushes
nothing if it fails; tinkworks' tap wants a row with the same description in its README first, and
refuses a formula whose binary has another name than the repository. The tap has to be public: the
release clones it without a token. An older release that is run again leaves a newer formula in the
tap alone, with a warning.
Then `make release`.

## 7. Updating from the template

A copy from a template keeps no link to the template's history, so fixes to the shared plumbing
(build profiles, lints, CI, scripts, the test kit) would otherwise never reach the project.
`.template.toml` records the template, your names, and the template's tree at the copy:

```bash
scripts/template/update.sh                          # template commits you haven't taken, one line each
scripts/template/update.sh --patch | git apply --reject   # their diff, with your names
scripts/template/update.sh --mark                   # after committing: record them as taken
```

The first run adds a `template` remote, finds the template commit whose tree matches the copy and
records it in `.template.toml`; commit that. The list covers only the paths a derived project
shares with the template (`paths` in `update.sh`): build and lint config, `repo-rules.toml`, `.github`, `ci/`,
`scripts/`, `rb-testkit` and the development docs. Each template commit there says in its subject
what changed, so the list reads as the changes to consider. `--patch` renames the diff with the
same rules as `init.py` (the template's own files in `scripts/template/` keep its names, as
`init.py` left them); `git apply --reject` applies what fits and leaves a `.rej` file for each
hunk where your copy has moved on (a 3-way `-3` can't work: the patch's blob ids are the
template's, its text is renamed). Take what
fits, skip the rest, and `--mark` either way so the next list starts after it. In a project with
`app-broker.yml`, `--patch` refuses changes that name the environment `app-broker` until it exists for
`main` only (step 3); it asks with `gh`. An `update.sh` from before that check doesn't: look first.

## Transferring the repository

A transfer or rename (to an organization, say) leaves every hard-coded `owner/name` pointing at the
old one. GitHub redirects most web links, but not all git clients follow the redirect, and
identity checks compare the name exactly, so they turn off without failing. Replace the old
`owner/name` everywhere (`git grep -n old-owner/old-name`), which covers:

- `.github/home-repository`: the self-hosted runner gate ([ci.md](ci.md#self-hosted-runners)).
  Until it's updated, Hosts runs on hosted runners and warns on every run.
- `Cargo.toml`'s `repository` (and `homepage`, if set): crates.io and docs.rs link to it.
- The README's badges, clone URLs and install commands; `SECURITY.md`'s advisory link; `CODEOWNERS`.
- `release.yml`'s `IMAGE` (`ghcr.io/owner/name`) and the Homebrew tap (`owner/homebrew-tap`):
  existing users' `brew` and `docker pull` keep the old names until they switch.
- `.template.toml`'s `repo`.

Outside the tree: crates.io trusted publishers name the repository, so re-add them under the new
name (`release-plan init first-publish` prints the values); redo the environments and secrets if
the repository was recreated rather than moved (step 5, step 6).

