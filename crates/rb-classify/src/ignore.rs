//! The root manifest's `[workspace.metadata.one-unit] ignore` list against the reads the audit knows.
//!
//! `one-unit affected` skips a changed file that the list covers, unless a crate names it in its
//! `[package.metadata.one-unit] reads`. So a file that a test reads and the list covers has to be in
//! the `reads` of that test's crate, or a change that breaks the test passes.

use crate::reads::{self, Input, Read};
use std::path::Path;

/// The strings of the list `key` in the manifest's table `[table]`; empty when there is none. Reads
/// one item a line, as the manifests write them.
fn list(manifest: &str, table: &str, key: &str) -> Vec<String> {
    let (header, open) = (format!("[{table}]"), format!("{key} = ["));
    manifest
        .lines()
        .map(str::trim)
        .skip_while(|l| *l != header)
        .skip(1)
        .take_while(|l| !l.starts_with('['))
        .skip_while(|l| *l != open)
        .skip(1)
        .take_while(|l| !l.starts_with(']'))
        .filter_map(|l| reads::literal(l).map(|(s, _)| s))
        .collect()
}

/// Whether `entries` names `path` or a directory above it.
fn covers(entries: &[String], path: &str) -> bool {
    entries.iter().any(|e| path.strip_prefix(e.as_str()).is_some_and(|rest| rest.is_empty() || rest.starts_with('/')))
}

/// Every `(reader, path)` that `ignore` hides from the crate that reads it. `crates` holds each
/// crate's directory with its `reads`, from the root. A declared read doesn't say whose it is, so any
/// crate's `reads` will do for it.
fn hidden(ignore: &[String], crates: &[(String, Vec<String>)], all: &[Read], tracked: &[String], accepted: &[String]) -> Vec<String> {
    let mut out = Vec::new();
    for read in all {
        let reader = (read.source != reads::DECLARED).then(|| reads::crate_of(&read.source, tracked));
        for path in reads::covered(&read.input, tracked) {
            let named = crates.iter().any(|(dir, r)| reader.is_none_or(|c| c == dir) && covers(r, &path));
            if covers(ignore, &path) && !named && !reads::is_accepted(&path, accepted) {
                out.push(format!("{}:{} reads {path}", read.source, read.line));
            }
        }
    }
    out
}

fn checkout() -> std::path::PathBuf {
    let dir = std::env::var_os("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR");
    std::path::absolute(Path::new(&dir).join("../..")).expect("an absolute root")
}

const NONE: [String; 0] = [];

/// A failure names an entry to drop from the root `Cargo.toml`, or a path to add to the `reads` of
/// the crate that reads it.
#[test]
fn the_ignore_list_exists_and_hides_no_read() {
    let root = checkout();
    let tracked = crate::git::tracked(&root).unwrap_or_else(|e| panic!("{e}"));
    let text = |path: &str| std::fs::read_to_string(root.join(path)).unwrap_or_else(|e| panic!("{path}: {e}"));
    let ignore = list(&text("Cargo.toml"), "workspace.metadata.one-unit", "ignore");
    assert!(covers(&ignore, "docs/ci.md"), "the list was read: {ignore:?}");
    let gone: Vec<&String> = ignore.iter().filter(|e| !tracked.iter().any(|t| covers(std::slice::from_ref(e), t))).collect();
    assert!(gone.is_empty(), "one-unit answers 125 to every change while these don't exist: {gone:?}");

    let crates: Vec<(String, Vec<String>)> = tracked
        .iter()
        .filter_map(|t| t.strip_suffix("/Cargo.toml"))
        .map(|dir| {
            let entries = list(&text(&format!("{dir}/Cargo.toml")), "package.metadata.one-unit", "reads");
            (dir.to_owned(), entries.iter().filter_map(|e| reads::join(dir, e)).collect())
        })
        .collect();
    let (all, _) = crate::audit_checkout(&root).unwrap_or_else(|e| panic!("{e}"));
    let accepted = reads::accepted(&text(reads::DECLARED));
    let found = hidden(&ignore, &crates, &all, &tracked, &accepted);
    assert!(found.is_empty(), "ignored, and not in the reader's `reads`:\n{}", found.join("\n"));
}

#[test]
fn a_read_below_an_ignored_directory_must_be_in_its_crates_reads() {
    let s = |v: &[&str]| v.iter().map(|x| (*x).to_owned()).collect::<Vec<String>>();
    let tracked = s(&["crates/a/Cargo.toml", "crates/a/src/lib.rs", "crates/b/Cargo.toml", "docs/x.md"]);
    let read = |source: &str| Read { source: source.to_owned(), line: 7, input: Input::Path("docs/x.md".to_owned()) };
    let scanned = [read("crates/a/src/lib.rs")];
    let check = |ignore: &[&str], crates: &[(&str, &[&str])], all: &[Read], accepted: &[&str]| {
        let crates: Vec<_> = crates.iter().map(|(d, r)| ((*d).to_owned(), s(r))).collect();
        hidden(&s(ignore), &crates, all, &tracked, &s(accepted))
    };
    let found = ["crates/a/src/lib.rs:7 reads docs/x.md"];
    assert_eq!(check(&["docs"], &[], &scanned, &[]), found);
    assert_eq!(check(&["docs"], &[("crates/b", &["docs/x.md"])], &scanned, &[]), found, "another crate's reads");
    assert_eq!(check(&["docs"], &[("crates/a", &["docs/x.md"])], &scanned, &[]), NONE);
    assert_eq!(check(&["doc", "docs/x"], &[], &scanned, &[]), NONE, "whole names only");
    assert_eq!(check(&["docs"], &[], &scanned, &["docs/x.md"]), NONE, "accepted in ci/runtime-reads.txt");
    let declared = [read(reads::DECLARED)];
    assert_eq!(check(&["docs"], &[], &declared, &[]).len(), 1);
    assert_eq!(check(&["docs"], &[("crates/b", &["docs"])], &declared, &[]), NONE, "a declared read is any crate's");
}

#[test]
fn list_reads_one_table_and_skips_comments() {
    let manifest = "[a]\nignore = [\n    \"no\",\n]\n[b.c]\n# why\nignore = [\n    # note\n    \"x\", # strip:web\n    \"y/z\",\n]\nother = [\n    \"no\",\n]\n";
    assert_eq!(list(manifest, "b.c", "ignore"), ["x", "y/z"]);
    assert_eq!(list(manifest, "b.c", "reads"), NONE);
    assert_eq!(list(manifest, "c", "ignore"), NONE);
}
