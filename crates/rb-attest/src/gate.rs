//! `rb-attest gate`: runs the pre-push gate (`one-unit prepush`) on a clean worktree of a commit,
//! signs what it checked and keeps the attestation in `refs/attest/<commit>` (docs/attest.md).

use std::io::{BufRead as _, BufReader, Write as _};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use crate::{Statement, git, sign, tools_hash, tree_key};

/// What to run and with which key.
#[derive(Debug, Clone)]
pub struct Gate<'a> {
    /// The one-unit binary.
    pub one_unit: &'a Path,
    /// A PKCS#8 Ed25519 key.
    pub key: &'a [u8],
    /// The remote that gets the ref when the checks pass.
    pub publish: Option<&'a str>,
}

/// What the gate did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Outcome {
    pub commit: String,
    /// The steps that ran, in order; empty when there was nothing to check, and then nothing is signed.
    pub checks: Vec<String>,
    pub pass: bool,
}

/// The step a line of one-unit's says it ran, passed or failed: `one-unit: clippy ok 12.3s`. A step
/// that was skipped, or that couldn't tell, is none.
fn ran(line: &str) -> Option<&str> {
    let mut words = line.strip_prefix("one-unit: ")?.split(' ');
    let (name, result, took) = (words.next()?, words.next()?, words.next()?);
    let timed = took.ends_with('s') && took.starts_with(|c: char| c.is_ascii_digit());
    (words.next().is_none() && timed && matches!(result, "ok" | "FAILED")).then_some(name)
}

/// Runs the gate for `repo`'s HEAD. The worktree is under the git directory and keeps its `target/`, so
/// later runs build little, and it has nothing uncommitted, untracked or ignored of the checkout.
#[expect(clippy::disallowed_methods, reason = "one gate per push, from a CLI")]
pub fn run(repo: &Path, gate: &Gate<'_>) -> Result<Outcome, String> {
    let one_unit = std::path::absolute(gate.one_unit).map_err(|e| format!("{}: {e}", gate.one_unit.display()))?;
    let commit = git::output(repo, &["rev-parse", "HEAD"], None)?;
    let worktree = clean_worktree(repo, &commit)?;
    eprintln!("rb-attest: attesting {commit} in {}", worktree.display());

    let mut cmd = Command::new(&one_unit);
    git::clear_env(&mut cmd);
    let mut child = cmd
        .arg("prepush")
        .current_dir(&worktree)
        .stdin(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("{}: {e}", one_unit.display()))?;
    let mut checks = Vec::new();
    if let Some(stderr) = child.stderr.take() {
        // Bytes, not lines of text: a failing step's output can be anything.
        for line in BufReader::new(stderr).split(b'\n') {
            let line = line.map_err(|e| format!("one-unit's output: {e}"))?;
            let line = String::from_utf8_lossy(&line);
            eprintln!("{line}");
            checks.extend(ran(&line).map(str::to_owned));
        }
    }
    let status = child.wait().map_err(|e| format!("one-unit: {e}"))?;
    let pass = match status.code() {
        Some(0) => true,
        Some(1) => false,
        // It says why: no steps, a manifest it can't read. Nothing was checked for sure.
        _ => return Err(format!("one-unit prepush gave no answer ({status}): nothing is signed")),
    };
    if checks.is_empty() {
        return Ok(Outcome { commit, checks, pass });
    }

    let entries = git::ls_tree(repo, &commit).map_err(|e| e.to_string())?;
    let statement = Statement { key: tree_key(&entries), checks: checks.clone(), tools: tools_hash(&entries), pass };
    let attestation = sign(gate.key, statement).map_err(|e| e.to_string())?;
    store(repo, &commit, &attestation.render())?;
    if let Some(remote) = gate.publish.filter(|_| pass) {
        if remote.starts_with('-') {
            return Err(format!("{remote:?} is not a remote"));
        }
        let name = format!("refs/attest/{commit}");
        git::output(repo, &["push", "-q", "--no-verify", remote, &format!("{name}:{name}")], None)?;
    }
    Ok(Outcome { commit, checks, pass })
}

/// The gate's own worktree, at `commit`.
fn clean_worktree(repo: &Path, commit: &str) -> Result<PathBuf, String> {
    let common = git::output(repo, &["rev-parse", "--path-format=absolute", "--git-common-dir"], None)?;
    let worktree = Path::new(&common).join("rb-attest/worktree");
    if worktree.join(".git").exists() {
        git::output(&worktree, &["checkout", "-q", "--force", "--detach", commit], None)?;
        git::output(&worktree, &["clean", "-q", "-f", "-d", "-x", "-e", "/target"], None)?;
    } else {
        let path = worktree.to_str().ok_or("the git directory's path is not UTF-8")?;
        git::output(repo, &["worktree", "add", "-q", "--detach", path, commit], None)?;
    }
    Ok(worktree)
}

/// Keeps `text` as `refs/attest/<commit>`: a commit without a parent whose tree holds one file,
/// `attestation`. Read one back with `git show refs/attest/<commit>:attestation`.
fn store(repo: &Path, commit: &str, text: &str) -> Result<(), String> {
    let blob = git::output(repo, &["hash-object", "-w", "--stdin"], Some(text))?;
    let tree = git::output(repo, &["mktree"], Some(&format!("100644 blob {blob}\tattestation\n")))?;
    let identity = ["-c", "user.name=rb-attest", "-c", "user.email=rb-attest@localhost"];
    let message = format!("rb-attest {commit}");
    let made = git::output(repo, &[&identity[..], &["commit-tree", "--no-gpg-sign", &tree, "-m", &message]].concat(), None)?;
    git::output(repo, &["update-ref", &format!("refs/attest/{commit}"), &made], None)?;
    Ok(())
}

/// Writes `text` to a child's stdin and closes it.
pub(crate) fn feed(child: &mut std::process::Child, text: &str) -> std::io::Result<()> {
    child.stdin.take().map_or(Ok(()), |mut stdin| stdin.write_all(text.as_bytes()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_step_that_ran_is_a_check() {
        assert_eq!(ran("one-unit: clippy ok 12.3s"), Some("clippy"));
        assert_eq!(ran("one-unit: fmt-desktop FAILED 2m05s"), Some("fmt-desktop"));
        for line in [
            "one-unit: deny skipped (cargo-deny isn't installed: make tools)",
            "one-unit: test skipped (affected passed)",
            "one-unit: affected can't tell (exit 125) 0.3s",
            "one-unit: clippy ... start",
            "one-unit: passed: 1 steps: fmt (0.10 s)",
            "one-unit: clippy ok",
            "one-unit: clippy ok 1.2s more",
            "clippy ok 12.3s",
            "",
        ] {
            assert_eq!(ran(line), None, "{line}");
        }
    }

    /// A repository with one commit and an untracked file, and a stand-in for one-unit that runs `script`.
    #[cfg(unix)]
    fn setup(name: &str, script: &str) -> (rb_testkit::Scratch, PathBuf, PathBuf) {
        use std::os::unix::fs::PermissionsExt as _;
        let dir = rb_testkit::Scratch::new(name);
        let repo = dir.path().join("repo");
        std::fs::create_dir(&repo).expect("mkdir");
        let git = |args: &[&str]| git::output(&repo, args, None).expect("git");
        git(&["init", "-q"]);
        std::fs::write(repo.join("main.rs"), "fn main() {}\n").expect("write");
        git(&["add", "-A"]);
        git(&["-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-q", "--no-gpg-sign", "-m", "one"]);
        std::fs::write(repo.join("untracked.rs"), "dirty\n").expect("write");
        let fake = dir.path().join("one-unit");
        std::fs::write(&fake, format!("#!/bin/sh\n[ \"$*\" = prepush ] || exit 2\n{script}\n")).expect("write");
        std::fs::set_permissions(&fake, std::fs::Permissions::from_mode(0o755)).expect("chmod");
        (dir, repo, fake)
    }

    /// The gate runs in a clean worktree of HEAD, without the caller's uncommitted files, and the steps
    /// that ran are signed and published; a second run reuses the worktree and drops what the first left.
    #[test]
    #[cfg(unix)]
    fn the_steps_that_ran_on_a_clean_worktree_are_signed() {
        let script = "[ -e main.rs ] && [ ! -e untracked.rs ] && [ ! -e left ] || exit 9\necho x > left\necho 'one-unit: fmt ok 0.4s' >&2\necho 'one-unit: deny skipped (no)' >&2\necho 'one-unit: test ok 2.0s' >&2";
        let (dir, repo, fake) = setup("attest-gate", script);
        let remote = dir.path().join("remote.git");
        let remote = remote.to_str().expect("utf-8");
        git::output(&repo, &["init", "-q", "--bare", remote], None).expect("remote");
        let key = crate::generate().expect("key");
        let gate = Gate { one_unit: &fake, key: &key, publish: Some(remote) };
        for _ in 0..2 {
            let done = run(&repo, &gate).expect("the gate");
            assert_eq!((done.checks.join(","), done.pass), ("fmt,test".to_owned(), true));
            let stored = git::output(Path::new(remote), &["show", &format!("refs/attest/{}:attestation", done.commit)], None);
            let att = crate::Attestation::parse(&format!("{}\n", stored.expect("published"))).expect("an attestation");
            let entries = git::ls_tree(&repo, "HEAD").expect("tree");
            let signers = crate::Signers::parse(&format!("{} t\n", crate::hex(&crate::public_key(&key).expect("key")))).expect("signers");
            let required = ["fmt".to_owned(), "test".to_owned()];
            crate::verify(&att, &tree_key(&entries), &tools_hash(&entries), &signers, &required).expect("verifies");
        }
    }

    #[test]
    #[cfg(unix)]
    fn a_failure_is_signed_as_one_and_never_published() {
        let (dir, repo, fake) = setup("attest-gate-fail", "echo 'one-unit: fmt FAILED 0.4s' >&2\nexit 1");
        let remote = dir.path().join("no-such-remote");
        let key = crate::generate().expect("key");
        let done = run(&repo, &Gate { one_unit: &fake, key: &key, publish: remote.to_str() }).expect("the gate");
        assert!(!done.pass);
        let stored = git::output(&repo, &["show", &format!("refs/attest/{}:attestation", done.commit)], None).expect("stored");
        assert!(stored.contains("\nresult fail\n"), "{stored}");
    }

    #[test]
    #[cfg(unix)]
    fn without_an_answer_or_a_check_nothing_is_signed() {
        let key = crate::generate().expect("key");
        for (name, script, answered) in [("attest-gate-125", "exit 125", false), ("attest-gate-none", "exit 0", true)] {
            let (_dir, repo, fake) = setup(name, script);
            let done = run(&repo, &Gate { one_unit: &fake, key: &key, publish: None });
            assert_eq!(done.is_ok_and(|d| d.checks.is_empty()), answered, "{script}");
            assert_eq!(git::output(&repo, &["for-each-ref", "refs/attest"], None).as_deref(), Ok(""), "{script}");
        }
    }
}
