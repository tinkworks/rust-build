//! The gate's steps in the root manifest (`[workspace.metadata.one-unit.prepush]`) against what CI runs.

use crate::reads;
use std::collections::BTreeSet;

/// Checks of CI's `static` job that run only there, each with the reason.
const CI_ONLY: &[&str] = &[
    "tla", // needs Java and a pinned tla2tools.jar; only when a spec changed (scripts/verify.sh)
];

/// The checks of the `static` job that the step `lint-scripts` runs under other names.
const LINT_SCRIPTS: &[&str] = &["actionlint", "scripts", "shellcheck", "typos", "zizmor"];

/// Steps whose commands another job runs, or that main checks.
const OTHER_JOBS: &[&str] = &[
    "clippy",
    "clippy-all-features",
    "desktop-clippy", // strip:desktop
    "desktop-test",   // strip:desktop
    "doc",
    "release-tests",
    "test",
    "types", // strip:web
    "web",   // strip:web
];

/// A step only `--all` runs names this instead of a check.
const ONLY_WITH_ALL: &str = "only-with-all";

#[derive(Debug, Default)]
struct Step {
    name: String,
    run: String,
    checks: Vec<String>,
}

/// The steps of a manifest, which writes one key a line and one check a line.
fn steps(manifest: &str) -> Vec<Step> {
    let mut out: Vec<Step> = Vec::new();
    let (mut inside, mut in_checks) = (false, false);
    for line in manifest.lines().map(str::trim) {
        if line.starts_with('[') {
            inside = line == "[[workspace.metadata.one-unit.prepush.step]]";
            if inside {
                out.push(Step::default());
            }
            continue;
        }
        let Some(step) = out.last_mut().filter(|_| inside) else { continue };
        if in_checks {
            in_checks = !line.starts_with(']');
            step.checks.extend(reads::literal(line).map(|(s, _)| s));
        } else if line == "checks = [" {
            in_checks = true;
        } else if let Some((key, value)) = line.split_once(" = ") {
            let text = value.get(1..value.len().saturating_sub(1)).unwrap_or_default().to_owned();
            match key {
                "name" => step.name = text,
                "run" => step.run = text,
                _ => {}
            }
        }
    }
    out
}

/// The names in the `static` job's `checks=('NAME=...`, `checks+=(NAME=...` and `for check in NAMES; do`.
fn static_checks(workflow: &str) -> BTreeSet<String> {
    let job = workflow.lines().skip_while(|l| *l != "  static:").skip(1);
    let mut out = BTreeSet::new();
    for line in job.take_while(|l| !l.starts_with("  ") || l.starts_with("   ") || l.starts_with("  #")) {
        if let Some((_, names)) = line.split_once("for check in ") {
            out.extend(names.trim_end_matches("; do").split_whitespace().map(str::to_owned));
        }
        let added = line.split_once("checks=(").or_else(|| line.split_once("checks+=("));
        if let Some((name, _)) = added.and_then(|(_, rest)| rest.trim_start_matches(['\'', '"']).split_once('='))
            && !name.starts_with('$')
        {
            out.insert(name.to_owned());
        }
    }
    out
}

fn read(path: &str) -> String {
    let dir = std::env::var_os("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR");
    let path = std::path::Path::new(&dir).join("../..").join(path);
    std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()))
}

fn ours() -> Vec<Step> {
    let steps = steps(&read("Cargo.toml"));
    assert!(steps.iter().any(|s| s.name == "fmt"), "no steps found: {steps:?}");
    steps
}

/// A check added to the gate or to CI's `static` job alone fails here.
#[test]
fn the_gate_runs_what_the_static_job_runs() {
    let ci = static_checks(&read(".github/workflows/ci.yml"));
    assert!(ci.contains("fmt") && ci.contains("typos"), "the static job's checks: {ci:?}");
    let mut gate: BTreeSet<String> = CI_ONLY.iter().map(|s| (*s).to_owned()).collect();
    for step in ours() {
        if step.name == "lint-scripts" {
            gate.extend(LINT_SCRIPTS.iter().map(|s| (*s).to_owned()));
        } else if !OTHER_JOBS.contains(&step.name.as_str()) {
            gate.insert(step.name);
        }
    }
    assert_eq!(gate, ci, "left: Cargo.toml's prepush steps (and CI_ONLY); right: the static job's checks");
}

/// one-unit never runs a step whose check the table doesn't have, except with `--all`: a misspelled
/// one would drop the step without a word.
#[test]
fn every_step_names_checks_that_exist() {
    let table = read("ci-verdict.toml");
    for step in ours() {
        for check in &step.checks {
            let known = check == ONLY_WITH_ALL || table.lines().any(|l| l == format!("[check.{check}]"));
            assert!(known, "step {}: ci-verdict.toml has no check {check:?}", step.name);
        }
    }
}

/// git runs the hook with `GIT_DIR` set, and one-unit passes it on: a test's `git init` or `git commit`
/// in a scratch directory would write to this repository.
#[test]
fn a_step_that_runs_tests_clears_the_hooks_git_variables() {
    let runs_tests = |run: &str| ["cargo test", "nextest run", "make ", "lint.sh"].iter().any(|t| run.contains(t));
    let steps = ours();
    assert!(steps.iter().any(|s| s.name == "test" && runs_tests(&s.run)), "{steps:?}");
    for step in steps.iter().filter(|s| runs_tests(&s.run)) {
        assert!(step.run.starts_with("unset $(git rev-parse --local-env-vars); "), "{} keeps GIT_DIR: {}", step.name, step.run);
    }
}

/// The release-script tests run in `release-tests` or not at all, and both steps take CI's own filter.
#[test]
fn the_test_steps_take_cis_release_filter() {
    let steps = ours();
    let run = |name: &str| steps.iter().find(|s| s.name == name).map_or_default(|s| s.run.as_str());
    assert!(run("test").contains(r#"-E "$(scripts/ci/release-filter.sh)""#), "{}", run("test"));
    assert!(run("release-tests").contains(r#"-E "not ($(scripts/ci/release-filter.sh))""#), "{}", run("release-tests"));
}

#[test]
fn steps_and_static_checks_are_read_from_their_tables() {
    let manifest = "[a]\nname = \"no\"\n[[workspace.metadata.one-unit.prepush.step]]\nname = \"x\"\nrun = 'a \"b\"'\nchecks = [\n    \"p\", # note\n    \"q\",\n]\nquick = true\n[b]\nname = \"no\"\n";
    let got = steps(manifest);
    assert_eq!(got.len(), 1);
    assert_eq!((got[0].name.as_str(), got[0].run.as_str()), ("x", "a \"b\""));
    assert_eq!(got[0].checks, ["p", "q"]);
    let workflow = "jobs:\n  static:\n    steps:\n          checks=('a=x y')\n          checks+=(b=c)\n  # note\n          for check in d e; do\n            checks+=(\"$check=z\")\n  lint:\n          checks+=(f=g)\n";
    assert_eq!(static_checks(workflow).into_iter().collect::<Vec<_>>(), ["a", "b", "d", "e"]);
}
