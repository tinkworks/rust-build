//! Puts the commit in `rb --version` (`rb 0.1.1 (7e4d46d5c1d8)`): `main` carries the next version
//! before that version is released, so the number alone doesn't say what a binary was built from.
//! Optimized builds only: a debug build would relink on every commit.

use std::path::{Path, PathBuf};

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-env-changed=RB_COMMIT");
    let manifest = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    // A build without `.git` (the image) says which commit it is.
    let given = std::env::var("RB_COMMIT").ok().filter(|c| !c.is_empty());
    // `release` for every profile that inherits it, `dist` included.
    let commit = if given.is_none() && std::env::var("PROFILE").is_ok_and(|p| p == "release") {
        if let Some(log) = head_file(&manifest) {
            println!("cargo:rerun-if-changed={}", log.display());
        }
        head(&manifest)
    } else {
        given
    };
    if let Some(commit) = commit {
        let short = short(&commit).unwrap_or_else(|| panic!("RB_COMMIT is not a full commit SHA: {commit:?}"));
        println!("cargo:rustc-env=RB_VERSION={} ({short})", std::env::var("CARGO_PKG_VERSION").expect("CARGO_PKG_VERSION"));
    }
}

/// The first 12 digits of a full commit SHA.
pub(crate) fn short(commit: &str) -> Option<&str> {
    let full = matches!(commit.len(), 40 | 64) && commit.bytes().all(|b| b.is_ascii_hexdigit());
    if full { commit.get(..12) } else { None }
}

/// The checkout's commit. None when git doesn't track this crate, such as a crates.io source
/// unpacked under a home directory that is itself a repository.
pub(crate) fn head(manifest: &Path) -> Option<String> {
    git(manifest, &["ls-files", "--error-unmatch", "Cargo.toml"])?;
    git(manifest, &["rev-parse", "HEAD"])
}

/// A file that changes whenever HEAD moves. Only one that exists: Cargo takes a missing path as
/// always changed.
pub(crate) fn head_file(manifest: &Path) -> Option<PathBuf> {
    ["logs/HEAD", "HEAD"].iter().find_map(|name| {
        let path = manifest.join(git(manifest, &["rev-parse", "--git-path", name])?);
        path.is_file().then_some(path)
    })
}

#[expect(clippy::disallowed_methods, reason = "a build script, not the program: git knows the commit")]
fn git(dir: &Path, args: &[&str]) -> Option<String> {
    let out = std::process::Command::new("git").args(args).current_dir(dir).output().ok()?;
    out.status.success().then(|| String::from_utf8_lossy(&out.stdout).trim().to_owned())
}
