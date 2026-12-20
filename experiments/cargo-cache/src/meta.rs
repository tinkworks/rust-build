//! Reads cargo's own records of what a unit depends on: the fingerprint JSON (the units it was built
//! against, the build script's `rerun-if-*` lists) and the dep-info file (every source file and
//! environment variable rustc read). Both are private to cargo and versioned; a record that doesn't
//! parse makes the unit uncacheable, never wrong.

use std::fs;
use std::path::Path;

use serde_json::Value;

use crate::layout::Unit;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PathType {
    PackageRoot,
    BuildRoot,
    WorkspaceRoot,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DepInfo {
    pub files: Vec<(PathType, String)>,
    pub env: Vec<(String, Option<String>)>,
}

/// Cargo's `EncodedDepInfo` (`fingerprint/dep_info.rs`), version 1.
pub fn parse_dep_info(bytes: &[u8]) -> Option<DepInfo> {
    let mut cur = bytes;
    let _size = take_u32(&mut cur)?;
    if take_u8(&mut cur)? != 0xff {
        return None;
    }
    if take_u8(&mut cur)? != 1 {
        return None;
    }
    let nfiles = take_u32(&mut cur)? as usize;
    let mut files = Vec::new();
    for _ in 0..nfiles {
        let ty = match take_u8(&mut cur)? {
            0 => PathType::PackageRoot,
            1 => PathType::BuildRoot,
            2 => PathType::WorkspaceRoot,
            _ => return None,
        };
        let path = String::from_utf8(take_bytes(&mut cur)?.to_vec()).ok()?;
        if take_u8(&mut cur)? != 0 {
            // A checksum follows: its length and the algorithm's string.
            take_u64(&mut cur)?;
            take_bytes(&mut cur)?;
        }
        files.push((ty, path));
    }
    let nenv = take_u32(&mut cur)? as usize;
    let mut env = Vec::new();
    for _ in 0..nenv {
        let key = String::from_utf8(take_bytes(&mut cur)?.to_vec()).ok()?;
        let val = match take_u8(&mut cur)? {
            0 => None,
            1 => Some(String::from_utf8(take_bytes(&mut cur)?.to_vec()).ok()?),
            _ => return None,
        };
        env.push((key, val));
    }
    Some(DepInfo { files, env })
}

fn take_u8(cur: &mut &[u8]) -> Option<u8> {
    let (head, rest) = cur.split_first()?;
    *cur = rest;
    Some(*head)
}

fn take_u32(cur: &mut &[u8]) -> Option<u32> {
    let head = cur.get(..4)?;
    *cur = &cur[4..];
    Some(u32::from_le_bytes(head.try_into().ok()?))
}

fn take_u64(cur: &mut &[u8]) -> Option<u64> {
    let head = cur.get(..8)?;
    *cur = &cur[8..];
    Some(u64::from_le_bytes(head.try_into().ok()?))
}

fn take_bytes<'a>(cur: &mut &'a [u8]) -> Option<&'a [u8]> {
    let n = take_u32(cur)? as usize;
    let head = cur.get(..n)?;
    *cur = &cur[n..];
    Some(head)
}

/// One `local` entry of a fingerprint JSON.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Local {
    CheckDepInfo { dep_info: String },
    RerunIfChanged { output: String, paths: Vec<String> },
    RerunIfEnvChanged { var: String, val: Option<String> },
    /// Cargo's own string: the newest file time of the package and the file's name.
    Precalculated(String),
}

#[derive(Clone, Debug)]
pub struct Fingerprint {
    /// The fingerprint hashes of the units this one was built against.
    pub deps: Vec<u64>,
    pub local: Vec<Local>,
}

pub fn parse_fingerprint(text: &str) -> Option<Fingerprint> {
    let v: Value = serde_json::from_str(text).ok()?;
    let deps = v
        .get("deps")?
        .as_array()?
        .iter()
        .map(|d| d.get(3)?.as_u64())
        .collect::<Option<Vec<_>>>()?;
    let mut local = Vec::new();
    for l in v.get("local")?.as_array()? {
        let (tag, body) = l.as_object()?.iter().next()?;
        local.push(match tag.as_str() {
            "CheckDepInfo" => Local::CheckDepInfo { dep_info: body.get("dep_info")?.as_str()?.to_string() },
            "RerunIfChanged" => Local::RerunIfChanged {
                output: body.get("output")?.as_str()?.to_string(),
                paths: body
                    .get("paths")?
                    .as_array()?
                    .iter()
                    .map(|p| p.as_str().map(str::to_string))
                    .collect::<Option<Vec<_>>>()?,
            },
            "RerunIfEnvChanged" => Local::RerunIfEnvChanged {
                var: body.get("var")?.as_str()?.to_string(),
                val: body.get("val").and_then(|x| x.as_str()).map(str::to_string),
            },
            "Precalculated" => Local::Precalculated(body.as_str()?.to_string()),
            _ => return None,
        });
    }
    Some(Fingerprint { deps, local })
}

/// Reads the fingerprint JSON of a unit: the one `*.json` file of its fingerprint directory.
pub fn read_fingerprint(root: &Path, unit: &Unit) -> Option<Fingerprint> {
    let dir = root.join(&unit.fp_dir);
    let name = format!("{}.json", unit.fp_name.as_ref()?);
    parse_fingerprint(&fs::read_to_string(dir.join(name)).ok()?)
}

/// Reads the dep-info of a compile unit: the `dep-*` file of its fingerprint directory.
pub fn read_dep_info(root: &Path, unit: &Unit) -> Option<DepInfo> {
    let name = format!("dep-{}", unit.fp_name.as_ref()?);
    parse_dep_info(&fs::read(root.join(&unit.fp_dir).join(name)).ok()?)
}
