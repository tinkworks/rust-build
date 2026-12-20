//! Finds the build units in a target directory.
//!
//! A unit is what cargo builds as one step: a library, a binary, a test binary, a build script, or
//! the run of one. Two layouts exist. Rust 1.100 and later (v2) keep a unit in one directory,
//! `<profile>/build/<pkg>/<id>/{fingerprint,out,run}`. Earlier releases (v1) spread it over
//! `<profile>/.fingerprint/<pkg>-<id>/`, `<profile>/deps/*-<id>.*` and `<profile>/build/<pkg>-<id>/`.
//! In both, `<id>` is cargo's own hash of the package, features, profile, target, compiler, flags and
//! the ids of the unit's dependencies (`unit_id` in cargo's `compilation_files.rs`), so one id names
//! one way of building one unit.

use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub enum Kind {
    Lib,
    Bin,
    Test,
    BuildScript,
    BuildScriptRun,
    Example,
    Other,
}

impl Kind {
    fn from_fingerprint_name(name: &str) -> Kind {
        if name.starts_with("run-build-script") {
            Kind::BuildScriptRun
        } else if name.starts_with("build-script") {
            Kind::BuildScript
        } else if name.starts_with("test-") {
            Kind::Test
        } else if name.starts_with("bin-") {
            Kind::Bin
        } else if name.starts_with("lib-") {
            Kind::Lib
        } else if name.starts_with("example-") {
            Kind::Example
        } else {
            Kind::Other
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Layout {
    V1,
    V2,
}

#[derive(Clone, Debug)]
pub struct Unit {
    /// `<profile>/<pkg>/<id>`, relative to the target directory: the unit's name in the store.
    pub key: String,
    /// The profile directory, relative to the target directory (`ci`, `x86_64-unknown-linux-gnu/ci`).
    pub profile: String,
    pub pkg: String,
    pub id: String,
    pub kind: Kind,
    pub layout: Layout,
    /// Regular files, relative to the target directory.
    pub files: Vec<PathBuf>,
    /// Empty directories, relative to the target directory (`out/` of a build script that wrote nothing).
    pub dirs: Vec<PathBuf>,
    /// The directory with cargo's fingerprint files for this unit, relative to the target directory.
    pub fp_dir: PathBuf,
    pub fp_name: Option<String>,
    pub fp_hash: Option<u64>,
    pub bytes: u64,
    /// Why this unit can't be stored: a symlink, a missing fingerprint, an unfinished build.
    pub skip: Option<String>,
}

/// One directory entry of a unit, collected without following symlinks.
struct Walk {
    files: Vec<PathBuf>,
    dirs: Vec<PathBuf>,
    odd: Option<String>,
}

fn walk(root: &Path, rel: &Path, out: &mut Walk) -> io::Result<()> {
    let abs = root.join(rel);
    let mut empty = true;
    for entry in fs::read_dir(&abs)? {
        let entry = entry?;
        empty = false;
        let child = rel.join(entry.file_name());
        let ty = entry.file_type()?;
        if ty.is_dir() {
            walk(root, &child, out)?;
        } else if ty.is_file() {
            out.files.push(child);
        } else {
            out.odd = Some(format!("not a regular file: {}", child.display()));
        }
    }
    if empty {
        out.dirs.push(rel.to_path_buf());
    }
    Ok(())
}

/// Splits `serde-0123456789abcdef` or `libserde-0123456789abcdef.rlib` into the name and the id.
pub fn split_id(name: &str) -> Option<(&str, &str)> {
    let stem = name.split('.').next()?;
    let (head, id) = stem.rsplit_once('-')?;
    (id.len() == 16 && id.bytes().all(|b| b.is_ascii_hexdigit())).then_some((head, id))
}

pub fn scan(root: &Path) -> io::Result<Vec<Unit>> {
    let mut units = Vec::new();
    for profile in profile_dirs(root)? {
        let abs = root.join(&profile);
        if abs.join(".fingerprint").is_dir() {
            scan_v1(root, &profile, &mut units)?;
        } else {
            scan_v2(root, &profile, &mut units)?;
        }
    }
    units.sort_by(|a, b| a.key.cmp(&b.key));
    Ok(units)
}

/// Directories with a `build/` in them, at the top of the target directory or one level down
/// (`--target <triple>` puts the profile under the triple).
fn profile_dirs(root: &Path) -> io::Result<Vec<PathBuf>> {
    let mut found = Vec::new();
    for entry in fs::read_dir(root)? {
        let entry = entry?;
        if !entry.file_type()?.is_dir() {
            continue;
        }
        let name = PathBuf::from(entry.file_name());
        if root.join(&name).join("build").is_dir() {
            found.push(name);
            continue;
        }
        let Ok(inner) = fs::read_dir(root.join(&name)) else { continue };
        for sub in inner.flatten() {
            if sub.file_type().is_ok_and(|t| t.is_dir()) {
                let rel = name.join(sub.file_name());
                if root.join(&rel).join("build").is_dir() {
                    found.push(rel);
                }
            }
        }
    }
    found.sort();
    Ok(found)
}

fn finish(root: &Path, mut unit: Unit, w: Walk) -> Unit {
    unit.files = w.files;
    unit.dirs = w.dirs;
    unit.bytes = unit
        .files
        .iter()
        .filter_map(|f| fs::symlink_metadata(root.join(f)).ok())
        .map(|m| m.len())
        .sum();
    if unit.skip.is_none() {
        unit.skip = w.odd;
    }
    let (name, hash) = fingerprint_hash(&root.join(&unit.fp_dir));
    unit.kind = name.as_deref().map_or(Kind::Other, Kind::from_fingerprint_name);
    unit.fp_name = name;
    unit.fp_hash = hash;
    if unit.fp_hash.is_none() && unit.skip.is_none() {
        unit.skip = Some("no fingerprint hash: the unit did not finish".into());
    }
    unit
}

/// The unit's fingerprint hash is the one file of its fingerprint directory with no extension and
/// no `dep-`/`output-`/`invoked` prefix, a 16-digit hex number: the bytes of a `u64`, least significant first.
pub fn fingerprint_hash(fp_dir: &Path) -> (Option<String>, Option<u64>) {
    let Ok(rd) = fs::read_dir(fp_dir) else { return (None, None) };
    for entry in rd.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.ends_with(".json")
            || name.ends_with(".timestamp")
            || name.starts_with("dep-")
            || name.starts_with("output-")
        {
            continue;
        }
        let Ok(text) = fs::read_to_string(entry.path()) else { continue };
        let text = text.trim();
        if text.len() == 16 {
            // Cargo writes the hash's bytes in little-endian order (`to_hex` in `util/mod.rs`).
            if let Ok(be) = u64::from_str_radix(text, 16) {
                return (Some(name), Some(be.swap_bytes()));
            }
        }
    }
    (None, None)
}

fn blank(profile: &Path, pkg: &str, id: &str, layout: Layout, fp_dir: PathBuf) -> Unit {
    Unit {
        key: format!("{}/{}/{}", profile.display(), pkg, id),
        profile: profile.display().to_string(),
        pkg: pkg.to_string(),
        id: id.to_string(),
        kind: Kind::Other,
        layout,
        files: Vec::new(),
        dirs: Vec::new(),
        fp_dir,
        fp_name: None,
        fp_hash: None,
        bytes: 0,
        skip: None,
    }
}

fn scan_v2(root: &Path, profile: &Path, units: &mut Vec<Unit>) -> io::Result<()> {
    let build = profile.join("build");
    for pkg in fs::read_dir(root.join(&build))? {
        let pkg = pkg?;
        if !pkg.file_type()?.is_dir() {
            continue;
        }
        let pkg_name = pkg.file_name().to_string_lossy().into_owned();
        for id in fs::read_dir(pkg.path())? {
            let id = id?;
            let id_name = id.file_name().to_string_lossy().into_owned();
            if !id.file_type()?.is_dir() || id_name.len() != 16 {
                continue;
            }
            let rel = build.join(&pkg_name).join(&id_name);
            let unit = blank(profile, &pkg_name, &id_name, Layout::V2, rel.join("fingerprint"));
            let mut w = Walk { files: Vec::new(), dirs: Vec::new(), odd: None };
            walk(root, &rel, &mut w)?;
            units.push(finish(root, unit, w));
        }
    }
    Ok(())
}

fn scan_v1(root: &Path, profile: &Path, units: &mut Vec<Unit>) -> io::Result<()> {
    // Every file or directory of the profile with a unit id in its name, grouped by id.
    let mut by_id: BTreeMap<String, Vec<PathBuf>> = BTreeMap::new();
    let mut pkg_of: BTreeMap<String, String> = BTreeMap::new();
    for sub in [".fingerprint", "build", "deps", "examples"] {
        let Ok(rd) = fs::read_dir(root.join(profile).join(sub)) else { continue };
        for entry in rd.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            let Some((head, id)) = split_id(&name) else { continue };
            if sub != "deps" && sub != "examples" {
                pkg_of.entry(id.to_string()).or_insert_with(|| head.to_string());
            }
            by_id.entry(id.to_string()).or_default().push(profile.join(sub).join(&name));
        }
    }
    for (id, paths) in by_id {
        // `deps/` holds libraries for the ids of units whose fingerprint directory is gone: stale.
        let Some(pkg) = pkg_of.get(&id) else { continue };
        let fp_dir = profile.join(".fingerprint").join(format!("{pkg}-{id}"));
        let unit = blank(profile, pkg, &id, Layout::V1, fp_dir);
        let mut w = Walk { files: Vec::new(), dirs: Vec::new(), odd: None };
        for rel in paths {
            let meta = fs::symlink_metadata(root.join(&rel))?;
            if meta.is_dir() {
                walk(root, &rel, &mut w)?;
            } else if meta.is_file() {
                w.files.push(rel);
            } else {
                w.odd = Some(format!("not a regular file: {}", rel.display()));
            }
        }
        w.files.sort();
        units.push(finish(root, unit, w));
    }
    Ok(())
}

/// Sizes of `incremental/` per profile (rustc's own state, not a unit).
pub fn incremental_bytes(root: &Path, profile: &str) -> u64 {
    dir_bytes(&root.join(profile).join("incremental"))
}

pub fn dir_bytes(dir: &Path) -> u64 {
    let mut seen = std::collections::HashSet::new();
    dir_bytes_inner(dir, &mut seen)
}

pub fn dir_bytes_inner(dir: &Path, seen: &mut std::collections::HashSet<(u64, u64)>) -> u64 {
    let Ok(rd) = fs::read_dir(dir) else { return 0 };
    let mut total = 0;
    for entry in rd.flatten() {
        let Ok(meta) = fs::symlink_metadata(entry.path()) else { continue };
        if meta.is_dir() {
            total += dir_bytes_inner(&entry.path(), seen);
        } else if meta.is_file() && seen.insert((meta.dev(), meta.ino())) {
            total += meta.len();
        }
    }
    total
}
