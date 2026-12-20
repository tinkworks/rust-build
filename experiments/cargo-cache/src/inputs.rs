//! What a unit's output depends on, and the key that says whether it still does.
//!
//! The key of a unit covers, in this order: the unit's name (which already carries cargo's hash of
//! the package, features, profile, target, compiler, flags and dependencies' names), the content of
//! every file the unit read (rustc's dep-info for a compile unit, the build script's
//! `rerun-if-changed` list for its run), the environment variables it read, the keys of the units it
//! was built against, and a salt of environment variables that tools commonly read without telling
//! cargo. Nothing here uses a modification time.

use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use serde::{Deserialize, Serialize};

use crate::layout::{Kind, Unit};
use crate::meta::{self, DepInfo, Fingerprint, Local, PathType};

pub type Hash = [u8; 32];

pub fn hex(h: &[u8]) -> String {
    h.iter().map(|b| format!("{b:02x}")).collect()
}

pub fn unhex(s: &str) -> Option<Hash> {
    if s.len() != 64 {
        return None;
    }
    let mut out = [0u8; 32];
    for (i, o) in out.iter_mut().enumerate() {
        *o = u8::from_str_radix(s.get(2 * i..2 * i + 2)?, 16).ok()?;
    }
    Some(out)
}

#[derive(Clone, Debug)]
pub struct Pkg {
    pub name: String,
    pub root: PathBuf,
    pub is_path: bool,
    pub is_member: bool,
}

/// What `cargo metadata` says about the packages: which are ours (path sources) and where they live.
#[derive(Clone, Debug, Default)]
pub struct Packages {
    pub workspace_root: PathBuf,
    pub by_name: HashMap<String, Vec<Pkg>>,
}

impl Packages {
    pub fn from_metadata(json: &str) -> Option<Packages> {
        let v: serde_json::Value = serde_json::from_str(json).ok()?;
        let members: Vec<&str> = v.get("workspace_members")?.as_array()?.iter().filter_map(|m| m.as_str()).collect();
        let mut by_name: HashMap<String, Vec<Pkg>> = HashMap::new();
        for p in v.get("packages")?.as_array()? {
            let name = p.get("name")?.as_str()?.to_string();
            let manifest = PathBuf::from(p.get("manifest_path")?.as_str()?);
            let id = p.get("id")?.as_str()?;
            by_name.entry(name.clone()).or_default().push(Pkg {
                name,
                root: manifest.parent()?.to_path_buf(),
                is_path: p.get("source").is_none_or(|s| s.is_null()),
                is_member: members.contains(&id),
            });
        }
        Some(Packages { workspace_root: PathBuf::from(v.get("workspace_root")?.as_str()?), by_name })
    }

    /// The one package this name stands for; `None` when there is none or two (versions) of it.
    pub fn one(&self, name: &str) -> Option<&Pkg> {
        match self.by_name.get(name)?.as_slice() {
            [only] => Some(only),
            _ => None,
        }
    }

    pub fn is_member(&self, name: &str) -> bool {
        self.by_name.get(name).is_some_and(|v| v.iter().any(|p| p.is_member))
    }
}

/// How a file named by cargo is found.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub struct FileRef {
    /// `pkg:`, `ws:`, `build:` or `abs:` and the path after it: no machine's directory in it but the
    /// workspace's, which is the same on one runner image.
    pub name: String,
    pub hash: FileHash,
}

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub enum FileHash {
    /// Content hash (a tree's hash for a directory).
    Content(String),
    /// Under cargo's registry or git checkouts: cargo itself treats these as immutable, and the
    /// unit's name carries the version.
    Immutable,
    /// A file in the target directory: the output of a unit this one was built against, whose key
    /// is in this one's.
    Derived,
    /// Not there when it was saved.
    Missing,
}

/// Memoised content hashes. The same file is read by every unit of its package.
#[derive(Default)]
pub struct FileHasher {
    memo: Mutex<HashMap<PathBuf, FileHash>>,
}

impl FileHasher {
    pub fn hash(&self, path: &Path) -> FileHash {
        if let Some(h) = self.memo.lock().unwrap().get(path) {
            return h.clone();
        }
        let h = hash_path(path);
        self.memo.lock().unwrap().insert(path.to_path_buf(), h.clone());
        h
    }
}

fn hash_path(path: &Path) -> FileHash {
    let Ok(meta) = fs::metadata(path) else { return FileHash::Missing };
    if meta.is_dir() {
        let mut h = blake3::Hasher::new();
        h.update(b"tree");
        hash_tree(path, Path::new(""), &mut h);
        FileHash::Content(hex(h.finalize().as_bytes()))
    } else {
        match hash_file(path) {
            Some(h) => FileHash::Content(hex(&h)),
            None => FileHash::Missing,
        }
    }
}

pub fn hash_file(path: &Path) -> Option<Hash> {
    let mut f = fs::File::open(path).ok()?;
    let mut h = blake3::Hasher::new();
    let mut buf = vec![0u8; 1 << 16];
    loop {
        let n = f.read(&mut buf).ok()?;
        if n == 0 {
            break;
        }
        h.update(&buf[..n]);
    }
    Some(*h.finalize().as_bytes())
}

/// Every file of a package, relative to its root, except `target/` and `.git/`.
pub fn package_files(root: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    fn walk(dir: &Path, rel: &Path, out: &mut Vec<PathBuf>) {
        let Ok(rd) = fs::read_dir(dir) else { return };
        let mut entries: Vec<_> = rd.flatten().collect();
        entries.sort_by_key(|e| e.file_name());
        for e in entries {
            let name = e.file_name();
            if name == "target" || name == ".git" {
                continue;
            }
            let Ok(ty) = e.file_type() else { continue };
            let child = rel.join(&name);
            if ty.is_dir() {
                walk(&e.path(), &child, out);
            } else if ty.is_file() || (ty.is_symlink() && fs::metadata(e.path()).is_ok_and(|m| m.is_file())) {
                // A symlink to a file counts: cargo reads the time of what it points at.
                out.push(child);
            }
        }
    }
    walk(root, Path::new(""), &mut out);
    out
}

/// A directory's hash covers every file's name and content, not the modification times, and leaves
/// out what is never an input: `target/` and `.git/`.
fn hash_tree(dir: &Path, rel: &Path, h: &mut blake3::Hasher) {
    let Ok(rd) = fs::read_dir(dir) else { return };
    let mut entries: Vec<_> = rd.flatten().collect();
    entries.sort_by_key(|e| e.file_name());
    for e in entries {
        let name = e.file_name();
        if name == "target" || name == ".git" {
            continue;
        }
        let child = rel.join(&name);
        let Ok(ty) = e.file_type() else { continue };
        let path = e.path();
        if ty.is_dir() {
            hash_tree(&path, &child, h);
        } else {
            h.update(child.to_string_lossy().as_bytes());
            h.update(&[0]);
            match hash_file(&path) {
                Some(fh) => h.update(&fh),
                None => h.update(b"unreadable"),
            };
        }
    }
}

/// The environment variables whose values go into every key, because compilers and build scripts
/// read them and rarely say so. A job adds its own with `--env-salt`.
pub const DEFAULT_SALT: &[&str] = &[
    "AR",
    "CARGO_ENCODED_RUSTFLAGS",
    "CARGO_BUILD_RUSTFLAGS",
    "CC",
    "CFLAGS",
    "CXX",
    "CXXFLAGS",
    "LDFLAGS",
    "RUSTC",
    "RUSTC_WRAPPER",
    "RUSTC_WORKSPACE_WRAPPER",
    "RUSTDOCFLAGS",
    "RUSTFLAGS",
];

#[derive(Clone, Debug, Default)]
pub struct Salt(pub BTreeMap<String, Option<String>>);

impl Salt {
    /// The salt names are the defaults and `extra`; their values are read from `env` (the
    /// environment cargo runs in).
    pub fn from_env(env: &HashMap<String, String>, extra: &[String]) -> Salt {
        let mut m = BTreeMap::new();
        for v in DEFAULT_SALT.iter().map(|s| s.to_string()).chain(extra.iter().cloned()) {
            let val = env.get(&v).cloned();
            m.insert(v, val);
        }
        Salt(m)
    }
}

/// Which inputs the key leaves out. Only the tests use anything but `Nothing`: they show that a key
/// with a missing input gives a wrong build, and that the key as shipped doesn't.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Leave {
    #[default]
    Nothing,
    /// File contents (leaves cargo to compare modification times, which `restore` has made equal).
    FileContents,
    /// The keys of the units this one was built against.
    DepKeys,
    /// The environment variables the unit read.
    Env,
    /// The salt.
    Salt,
}

pub struct Ctx {
    /// The environment cargo runs in. The tool reads variables from here, never from its own
    /// process, so a test can give two builds two environments.
    pub env: HashMap<String, String>,
    pub root: PathBuf,
    pub pkgs: Packages,
    pub salt: Salt,
    pub cargo_home: PathBuf,
    pub hasher: FileHasher,
    pub leave: Leave,
}

impl Ctx {
    pub fn immutable(&self, path: &Path) -> bool {
        ["registry", "git"].iter().any(|d| path.starts_with(self.cargo_home.join(d)))
    }
}

/// What the unit read, as saved next to its output.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Manifest {
    pub files: Vec<FileRef>,
    pub env: Vec<(String, Option<String>)>,
    /// Names of the units this one was built against.
    pub deps: Vec<String>,
    /// For the run of a build script that declares no input: cargo's fingerprint then holds the
    /// package's newest file time as `<secs>.<nanos>s (<file>)`. A restore dates the package's files
    /// back to it (their content is what was saved), so that cargo computes the same string.
    #[serde(default)]
    pub restamp: Option<String>,
}

/// Why a unit can't be stored.
#[derive(Clone, Debug)]
pub struct Skip(pub String);

fn skip<T>(why: impl Into<String>) -> Result<T, Skip> {
    Err(Skip(why.into()))
}

/// Resolves a path of the dep-info or `rerun-if-changed` list to the name it is stored under and the
/// file on disk. `None` for the file: the package is only ever a registry or git one, whose files
/// are immutable (cargo's own rule) and need no hashing.
fn resolve(ctx: &Ctx, unit: &Unit, ty: Option<PathType>, path: &str) -> Result<(String, Option<PathBuf>), Skip> {
    let p = Path::new(path);
    if p.is_absolute() {
        if let Ok(rel) = p.strip_prefix(&ctx.cargo_home) {
            return Ok((format!("cargo:{}", rel.display()), Some(p.to_path_buf())));
        }
        if let Ok(rel) = p.strip_prefix(&ctx.pkgs.workspace_root) {
            return Ok((format!("ws:{}", rel.display()), Some(p.to_path_buf())));
        }
        return Ok((format!("abs:{path}"), Some(p.to_path_buf())));
    }
    match ty {
        Some(PathType::BuildRoot) => Ok((format!("build:{path}"), Some(ctx.root.join(p)))),
        Some(PathType::WorkspaceRoot) => Ok((format!("ws:{path}"), Some(ctx.pkgs.workspace_root.join(p)))),
        _ => match ctx.pkgs.by_name.get(&unit.pkg).map(Vec::as_slice) {
            Some([only]) if only.is_path => Ok((format!("pkg:{path}"), Some(only.root.join(p)))),
            Some(all) if !all.is_empty() && all.iter().all(|p| !p.is_path) => Ok((format!("pkg:{path}"), None)),
            _ => skip(format!("package {} is not one package of the metadata", unit.pkg)),
        },
    }
}

fn file_ref(ctx: &Ctx, name: String, abs: Option<&Path>) -> FileRef {
    let hash = match abs {
        _ if name.starts_with("build:") => FileHash::Derived,
        Some(a) if !ctx.immutable(a) => ctx.hasher.hash(a),
        _ => FileHash::Immutable,
    };
    FileRef { name, hash }
}

/// The unit's manifest: the files and variables it read, and the units it was built against.
pub fn manifest(
    ctx: &Ctx,
    unit: &Unit,
    fp: &Fingerprint,
    by_hash: &HashMap<u64, String>,
) -> Result<Manifest, Skip> {
    let mut deps = Vec::new();
    for h in &fp.deps {
        match by_hash.get(h) {
            Some(k) => deps.push(k.clone()),
            None => return skip("a unit it was built against is not in the target directory"),
        }
    }
    deps.sort();
    deps.dedup();
    let mut files: Vec<FileRef> = Vec::new();
    let mut env: Vec<(String, Option<String>)> = Vec::new();
    let path_pkg = ctx.pkgs.one(&unit.pkg).filter(|p| p.is_path);
    let mut restamp = None;
    match unit.kind {
        Kind::BuildScriptRun => {
            let mut declared = false;
            for l in &fp.local {
                match l {
                    Local::RerunIfChanged { paths, .. } => {
                        declared = true;
                        for p in paths {
                            let (name, abs) = resolve(ctx, unit, None, p)?;
                            files.push(file_ref(ctx, name, abs.as_deref()));
                        }
                    }
                    Local::RerunIfEnvChanged { var, val } => {
                        declared = true;
                        env.push((var.clone(), val.clone()));
                    }
                    Local::Precalculated(stamp) => {
                        // Cargo puts the package's newest file time into the fingerprint of a build
                        // script that declares nothing. Every file of the package is an input then
                        // (that is what cargo's rule means), and a restore sets the times back.
                        if let Some(pkg) = path_pkg {
                            for rel in package_files(&pkg.root) {
                                let name = format!("pkg:{}", rel.display());
                                files.push(file_ref(ctx, name, Some(&pkg.root.join(&rel))));
                            }
                            restamp = Some(stamp.clone());
                        }
                    }
                    Local::CheckDepInfo { .. } => return skip("unexpected local fingerprint"),
                }
            }
            let _ = declared;
        }
        Kind::Other => return skip("not a unit this tool knows"),
        _ => {
            let Some(info) = meta::read_dep_info(&ctx.root, unit) else {
                return skip("no readable dep-info");
            };
            let DepInfo { files: fs, env: es } = info;
            for (ty, p) in fs {
                let (name, abs) = resolve(ctx, unit, Some(ty), &p)?;
                files.push(file_ref(ctx, name, abs.as_deref()));
            }
            env = es;
        }
    }
    if let Some(pkg) = path_pkg {
        // CARGO_PKG_* come from the manifest, and nothing else says so.
        let manifest = pkg.root.join("Cargo.toml");
        files.push(file_ref(ctx, "pkg:Cargo.toml".into(), Some(&manifest)));
    }
    files.sort();
    files.dedup();
    env.sort();
    env.dedup();
    Ok(Manifest { files, env, deps, restamp })
}

/// The file a recorded name stands for today.
fn locate(ctx: &Ctx, pkg: &str, name: &str) -> Option<PathBuf> {
    let (base, rest) = name.split_once(':')?;
    Some(match base {
        "ws" => ctx.pkgs.workspace_root.join(rest),
        "build" => ctx.root.join(rest),
        "cargo" => ctx.cargo_home.join(rest),
        "abs" => PathBuf::from(rest),
        "pkg" => ctx.pkgs.one(pkg)?.root.join(rest),
        _ => return None,
    })
}

/// The content hash of each file of the manifest as the checkout has it now.
pub fn current_files(ctx: &Ctx, pkg: &str, m: &Manifest) -> Vec<FileRef> {
    m.files
        .iter()
        .map(|f| {
            let hash = match (&f.hash, locate(ctx, pkg, &f.name)) {
                (FileHash::Immutable, _) => FileHash::Immutable,
                (FileHash::Derived, _) => FileHash::Derived,
                (_, Some(p)) => ctx.hasher.hash(&p),
                (_, None) => FileHash::Missing,
            };
            FileRef { name: f.name.clone(), hash }
        })
        .collect()
}

/// The key of a unit under a manifest, with the keys of its dependencies already known. The files are
/// hashed here, from the checkout as it is: at save time that is what the build just read, at
/// restore time what it is about to read.
pub fn key(ctx: &Ctx, unit: &Unit, m: &Manifest, dep_keys: &BTreeMap<String, String>) -> Hash {
    let mut h = blake3::Hasher::new_derive_key("ucache unit key v1");
    let mut field = |tag: &str, s: &str| {
        h.update(tag.as_bytes());
        h.update(&(s.len() as u64).to_le_bytes());
        h.update(s.as_bytes());
    };
    field("unit", &unit.key);
    for f in current_files(ctx, &unit.pkg, m) {
        match ctx.leave {
            Leave::FileContents => field("file", &f.name),
            _ => field("file", &format!("{}={:?}", f.name, f.hash)),
        }
    }
    if ctx.leave != Leave::Env {
        for (k, _) in &m.env {
            field("env", &format!("{}={:?}", k, ctx.env.get(k)));
        }
    }
    if ctx.leave != Leave::DepKeys {
        for (dep, k) in dep_keys {
            field("dep", &format!("{dep}={k}"));
        }
    }
    if ctx.leave != Leave::Salt {
        for (k, v) in &ctx.salt.0 {
            field("salt", &format!("{k}={v:?}"));
        }
    }
    field("ws", &ctx.pkgs.workspace_root.to_string_lossy());
    *h.finalize().as_bytes()
}
