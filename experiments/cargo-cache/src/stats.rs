//! Where the bytes of a target directory are: dependencies, the workspace's crates, build scripts,
//! test binaries, incremental state, and the rest.

use std::collections::{BTreeMap, HashSet};
use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::Path;

use serde::Serialize;

use crate::inputs::Packages;
use crate::layout::{self, Kind, Layout, Unit};

#[derive(Debug, Default, Serialize, Clone)]
pub struct Part {
    pub units: usize,
    pub files: usize,
    pub bytes: u64,
}

#[derive(Debug, Default, Serialize)]
pub struct Stats {
    pub layout: String,
    pub total_bytes: u64,
    pub parts: BTreeMap<String, Part>,
}

pub fn class(u: &Unit, pkgs: &Packages) -> &'static str {
    let member = pkgs.is_member(&u.pkg);
    match (u.kind, member) {
        (Kind::BuildScript | Kind::BuildScriptRun, false) => "build scripts: dependencies",
        (Kind::BuildScript | Kind::BuildScriptRun, true) => "build scripts: workspace",
        (Kind::Test, _) => "test binaries",
        (Kind::Lib, false) | (Kind::Bin, false) => "dependencies",
        (Kind::Lib, true) | (Kind::Bin, true) | (Kind::Example, _) => "workspace crates",
        (Kind::Other, _) => "other units",
    }
}

pub fn compute(root: &Path, units: &[Unit], pkgs: &Packages) -> Stats {
    let mut seen: HashSet<(u64, u64)> = HashSet::new();
    let mut s = Stats::default();
    let mut v1 = false;
    for u in units {
        v1 |= u.layout == Layout::V1;
        let part = s.parts.entry(class(u, pkgs).to_string()).or_default();
        part.units += 1;
        for f in &u.files {
            if let Ok(m) = fs::symlink_metadata(root.join(f)) {
                if seen.insert((m.dev(), m.ino())) {
                    part.bytes += m.len();
                    part.files += 1;
                }
            }
        }
    }
    s.layout = if v1 { "v1 (.fingerprint, deps, build)".into() } else { "v2 (build/<pkg>/<id>)".into() };
    let mut profiles: Vec<String> = units.iter().map(|u| u.profile.clone()).collect();
    profiles.sort();
    profiles.dedup();
    let mut inc = 0;
    for p in &profiles {
        inc += layout::dir_bytes_inner(&root.join(p).join("incremental"), &mut seen);
    }
    s.parts.insert("incremental".into(), Part { units: 0, files: 0, bytes: inc });
    let rest = layout::dir_bytes_inner(root, &mut seen);
    s.parts.insert("everything else (uplifted copies, doc, nextest, tmp)".into(), Part { units: 0, files: 0, bytes: rest });
    s.total_bytes = s.parts.values().map(|p| p.bytes).sum();
    s
}
