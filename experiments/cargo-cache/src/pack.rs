//! The container of one unit: its files and empty directories, then zstd. A blob is addressed by the
//! hash of the container before compression, so two commits that produce the same unit store it once.

use std::collections::HashMap;
use std::fs;
use std::io::{self, Write};
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Component, Path, PathBuf};

use crate::inputs::Hash;
use crate::layout::{Layout, Unit};

const MAGIC: &[u8; 4] = b"UCP1";

#[derive(Debug)]
pub enum Record {
    File { path: PathBuf, exec: bool, data: Vec<u8> },
    Dir { path: PathBuf },
    Hardlink { path: PathBuf, to: PathBuf },
}

impl Record {
    pub fn path(&self) -> &Path {
        match self {
            Record::File { path, .. } | Record::Dir { path } | Record::Hardlink { path, .. } => path,
        }
    }
}

/// Reads a unit's files (they are small next to the rustc run that made them, and the compressor
/// wants them in one buffer anyway).
pub fn read_unit(root: &Path, unit: &Unit) -> io::Result<Vec<Record>> {
    let mut out = Vec::new();
    let mut links: HashMap<(u64, u64), PathBuf> = HashMap::new();
    for rel in &unit.files {
        let abs = root.join(rel);
        let meta = fs::symlink_metadata(&abs)?;
        if meta.nlink() > 1 {
            if let Some(first) = links.get(&(meta.dev(), meta.ino())) {
                out.push(Record::Hardlink { path: rel.clone(), to: first.clone() });
                continue;
            }
            links.insert((meta.dev(), meta.ino()), rel.clone());
        }
        out.push(Record::File { path: rel.clone(), exec: meta.permissions().mode() & 0o111 != 0, data: fs::read(&abs)? });
    }
    for rel in &unit.dirs {
        out.push(Record::Dir { path: rel.clone() });
    }
    Ok(out)
}

pub fn encode(records: &[Record]) -> Vec<u8> {
    let mut b = Vec::new();
    b.extend_from_slice(MAGIC);
    b.extend_from_slice(&(records.len() as u32).to_le_bytes());
    for r in records {
        let path = r.path().to_string_lossy();
        match r {
            Record::File { exec, data, .. } => {
                b.push(0);
                b.push(u8::from(*exec));
                put_bytes(&mut b, path.as_bytes());
                b.extend_from_slice(&(data.len() as u64).to_le_bytes());
                b.extend_from_slice(data);
            }
            Record::Dir { .. } => {
                b.push(1);
                b.push(0);
                put_bytes(&mut b, path.as_bytes());
            }
            Record::Hardlink { to, .. } => {
                b.push(2);
                b.push(0);
                put_bytes(&mut b, path.as_bytes());
                put_bytes(&mut b, to.to_string_lossy().as_bytes());
            }
        }
    }
    b
}

fn put_bytes(b: &mut Vec<u8>, s: &[u8]) {
    b.extend_from_slice(&(s.len() as u32).to_le_bytes());
    b.extend_from_slice(s);
}

pub fn address(raw: &[u8]) -> Hash {
    *blake3::hash(raw).as_bytes()
}

pub fn compress(raw: &[u8], level: i32) -> io::Result<Vec<u8>> {
    let mut e = zstd::stream::write::Encoder::new(Vec::new(), level)?;
    e.write_all(raw)?;
    e.finish()
}

pub fn decompress(stored: &[u8], limit: u64) -> io::Result<Vec<u8>> {
    use std::io::Read;
    let mut d = zstd::stream::read::Decoder::new(stored)?.take(limit.saturating_add(1));
    let mut out = Vec::new();
    d.read_to_end(&mut out)?;
    if out.len() as u64 > limit {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "larger than recorded"));
    }
    Ok(out)
}

pub fn decode(raw: &[u8]) -> Option<Vec<Record>> {
    let mut cur = raw;
    if take(&mut cur, 4)? != MAGIC {
        return None;
    }
    let n = u32::from_le_bytes(take(&mut cur, 4)?.try_into().ok()?) as usize;
    let mut out = Vec::new();
    for _ in 0..n {
        let kind = take(&mut cur, 1)?[0];
        let exec = take(&mut cur, 1)?[0] != 0;
        let path = PathBuf::from(take_str(&mut cur)?);
        out.push(match kind {
            0 => {
                let len = u64::from_le_bytes(take(&mut cur, 8)?.try_into().ok()?);
                let data = take(&mut cur, usize::try_from(len).ok()?)?.to_vec();
                Record::File { path, exec, data }
            }
            1 => Record::Dir { path },
            2 => Record::Hardlink { path, to: PathBuf::from(take_str(&mut cur)?) },
            _ => return None,
        });
    }
    cur.is_empty().then_some(out)
}

fn take<'a>(cur: &mut &'a [u8], n: usize) -> Option<&'a [u8]> {
    let head = cur.get(..n)?;
    *cur = &cur[n..];
    Some(head)
}

fn take_str(cur: &mut &[u8]) -> Option<String> {
    let n = u32::from_le_bytes(take(cur, 4)?.try_into().ok()?) as usize;
    String::from_utf8(take(cur, n)?.to_vec()).ok()
}

/// A path from the store is written only if it stays inside the unit's own places in the target
/// directory: nothing absolute, no `..`, and the unit's name in it. A blob that says otherwise is
/// damaged (or hostile) and counts as missing.
pub fn belongs(unit_key: &str, layout: Layout, rel: &Path) -> bool {
    if !rel.components().all(|c| matches!(c, Component::Normal(_))) {
        return false;
    }
    let mut parts = unit_key.rsplitn(3, '/');
    let (Some(id), Some(pkg), Some(profile)) = (parts.next(), parts.next(), parts.next()) else { return false };
    let s = rel.to_string_lossy();
    match layout {
        Layout::V2 => s.starts_with(&format!("{profile}/build/{pkg}/{id}/")) || s == format!("{profile}/build/{pkg}/{id}"),
        Layout::V1 => {
            let Some(rest) = s.strip_prefix(&format!("{profile}/")) else { return false };
            let (dir, name) = rest.split_once('/').unwrap_or((rest, ""));
            match dir {
                ".fingerprint" | "build" => {
                    let first = name.split('/').next().unwrap_or("");
                    first == format!("{pkg}-{id}")
                }
                "deps" | "examples" => {
                    let file = name.split('/').next().unwrap_or("");
                    !name.contains('/') && crate::layout::split_id(file).is_some_and(|(_, i)| i == id)
                }
                _ => false,
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip() {
        let rs = vec![
            Record::File { path: "a/b".into(), exec: true, data: b"hello".to_vec() },
            Record::Dir { path: "a/c".into() },
            Record::Hardlink { path: "a/d".into(), to: "a/b".into() },
        ];
        let raw = encode(&rs);
        let back = decode(&raw).unwrap();
        assert_eq!(back.len(), 3);
        assert!(decode(&raw[..raw.len() - 1]).is_none());
    }

    #[test]
    fn paths_must_stay_in_the_unit() {
        let k = "ci/serde/0123456789abcdef";
        let ok = Path::new("ci/build/serde/0123456789abcdef/out/x.rs");
        assert!(belongs(k, Layout::V2, ok));
        assert!(!belongs(k, Layout::V2, Path::new("ci/build/serde/0123456789abcdef/../../evil")));
        assert!(!belongs(k, Layout::V2, Path::new("/etc/passwd")));
        assert!(!belongs(k, Layout::V2, Path::new("ci/build/other/0123456789abcdef/out/x")));
        assert!(belongs(k, Layout::V1, Path::new("ci/deps/libserde-0123456789abcdef.rlib")));
        assert!(!belongs(k, Layout::V1, Path::new("ci/deps/libserde-ffffffffffffffff.rlib")));
        assert!(!belongs(k, Layout::V1, Path::new("ci/deps/sub/libserde-0123456789abcdef.rlib")));
    }
}
