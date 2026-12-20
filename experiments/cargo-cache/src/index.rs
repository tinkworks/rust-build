//! Scopes, indexes and who is believed.
//!
//! An index maps a unit's name to the entries saved for it (key, blob, what the unit read). Each
//! scope has a series of indexes, newest last. Only the scope `main` is read by everyone, and only a
//! signed `main` index is believed: a store that a pull request could write into (a bucket with a
//! wide credential, a cache service with a wrong scope) still can't make `main`, or another pull
//! request, run an object file the pull request chose. Blobs are named by their hash, and a reader
//! takes a blob's hash from an index it believes.

use std::collections::BTreeMap;
use std::io;

use ring::signature::{Ed25519KeyPair, KeyPair, UnparsedPublicKey, ED25519};
use serde::{Deserialize, Serialize};

use crate::inputs::{Manifest, hex};
use crate::layout::{Kind, Layout};
use crate::store::Store;

pub const MAIN: &str = "main";
const KEEP_PER_UNIT: usize = 6;

/// Who is running, which decides what may be written and read. Derived from the CI's own
/// environment, never from a file of the checkout.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Scope {
    pub write: String,
    pub read: Vec<String>,
}

impl Scope {
    pub fn named(name: &str) -> Scope {
        if name == MAIN {
            Scope { write: MAIN.into(), read: vec![MAIN.into()] }
        } else {
            Scope { write: name.into(), read: vec![MAIN.into(), name.into()] }
        }
    }

    /// `push` to the default branch writes `main`; every other event writes a scope of its own
    /// (`pr-<n>`, or the ref) and reads `main` and itself.
    pub fn from_env(get: &dyn Fn(&str) -> Option<String>, default_branch: &str) -> Scope {
        let event = get("GITHUB_EVENT_NAME");
        let git_ref = get("GITHUB_REF").unwrap_or_default();
        match event.as_deref() {
            None => Scope::named("local"),
            Some("push") if git_ref == format!("refs/heads/{default_branch}") => Scope::named(MAIN),
            _ => {
                let name = match git_ref.strip_prefix("refs/pull/") {
                    Some(rest) => format!("pr-{}", rest.split('/').next().unwrap_or("0")),
                    None => format!("ref-{}", sanitize(&git_ref)),
                };
                Scope::named(&name)
            }
        }
    }

    pub fn can_write_main(&self) -> bool {
        self.write == MAIN
    }
}

fn sanitize(s: &str) -> String {
    s.chars().map(|c| if c.is_ascii_alphanumeric() || c == '-' { c } else { '_' }).collect()
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct EntryRec {
    /// The key (hex), which the restoring side recomputes.
    pub key: String,
    /// The blob (hex of the raw container's hash).
    pub blob: String,
    pub raw: u64,
    pub stored: u64,
    pub kind: Kind,
    pub layout: LayoutRec,
    pub manifest: Manifest,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum LayoutRec {
    V1,
    V2,
}

impl From<Layout> for LayoutRec {
    fn from(l: Layout) -> Self {
        match l {
            Layout::V1 => LayoutRec::V1,
            Layout::V2 => LayoutRec::V2,
        }
    }
}

impl From<LayoutRec> for Layout {
    fn from(l: LayoutRec) -> Self {
        match l {
            LayoutRec::V1 => Layout::V1,
            LayoutRec::V2 => Layout::V2,
        }
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct Index {
    pub entries: BTreeMap<String, Vec<EntryRec>>,
    /// What each job's cargo commands used: the units to restore for it.
    pub plans: BTreeMap<String, Vec<String>>,
}

impl Index {
    pub fn has(&self, unit: &str, key: &str) -> bool {
        self.entries.get(unit).is_some_and(|v| v.iter().any(|e| e.key == key))
    }

    /// Newest entry first; an entry already there is moved to the front.
    pub fn add(&mut self, unit: &str, e: EntryRec) {
        let v = self.entries.entry(unit.to_string()).or_default();
        v.retain(|x| x.key != e.key);
        v.insert(0, e);
        v.truncate(KEEP_PER_UNIT);
    }

    pub fn blobs(&self) -> impl Iterator<Item = &str> {
        self.entries.values().flatten().map(|e| e.blob.as_str())
    }
}

/// The signed envelope an index is stored in.
#[derive(Serialize, Deserialize)]
struct Envelope {
    /// The compressed index, hex.
    body: String,
    /// A signature of the body's bytes, hex; empty when unsigned.
    sig: String,
    /// The public key that signed, hex.
    signer: String,
}

pub struct Signer(Ed25519KeyPair);

impl Signer {
    pub fn from_seed_hex(seed: &str) -> Option<Signer> {
        let bytes = unhex_vec(seed.trim())?;
        Ed25519KeyPair::from_seed_unchecked(&bytes).ok().map(Signer)
    }

    pub fn public_hex(&self) -> String {
        hex(self.0.public_key().as_ref())
    }
}

/// The keys whose `main` indexes are believed. Empty: every `main` index is refused, so a reader
/// without a key falls back to building.
#[derive(Clone, Debug, Default)]
pub struct Trust(pub Vec<String>);

fn unhex_vec(s: &str) -> Option<Vec<u8>> {
    if s.len() % 2 != 0 {
        return None;
    }
    (0..s.len() / 2).map(|i| u8::from_str_radix(s.get(2 * i..2 * i + 2)?, 16).ok()).collect()
}

fn seq_name(scope: &str) -> String {
    let ms = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis());
    format!("idx/{scope}/{ms:020}-{:08x}.json", std::process::id())
}

/// Writes a new index of the scope. `main` needs a signer.
pub fn write_index(store: &dyn Store, scope: &str, index: &Index, signer: Option<&Signer>) -> io::Result<String> {
    if scope == MAIN && signer.is_none() {
        return Err(io::Error::new(io::ErrorKind::PermissionDenied, "the main scope is written with a signing key"));
    }
    let json = serde_json::to_vec(index).map_err(io::Error::other)?;
    let body = crate::pack::compress(&json, 9)?;
    let (sig, signer_hex) = match signer {
        Some(s) => (hex(s.0.sign(&body).as_ref()), s.public_hex()),
        None => (String::new(), String::new()),
    };
    let env = Envelope { body: hex(&body), sig, signer: signer_hex };
    let name = seq_name(scope);
    store.put(&name, &serde_json::to_vec(&env).map_err(io::Error::other)?)?;
    Ok(name)
}

#[derive(Debug, PartialEq, Eq)]
pub enum Refused {
    Unsigned,
    UnknownSigner,
    BadSignature,
    Damaged,
}

fn open(bytes: &[u8], need_signature: bool, trust: &Trust) -> Result<Index, Refused> {
    let env: Envelope = serde_json::from_slice(bytes).map_err(|_| Refused::Damaged)?;
    let body = unhex_vec(&env.body).ok_or(Refused::Damaged)?;
    if need_signature {
        if env.sig.is_empty() {
            return Err(Refused::Unsigned);
        }
        if !trust.0.iter().any(|t| *t == env.signer) {
            return Err(Refused::UnknownSigner);
        }
        let key = unhex_vec(&env.signer).ok_or(Refused::Damaged)?;
        let sig = unhex_vec(&env.sig).ok_or(Refused::Damaged)?;
        UnparsedPublicKey::new(&ED25519, key).verify(&body, &sig).map_err(|_| Refused::BadSignature)?;
    }
    let json = crate::pack::decompress(&body, 1 << 30).map_err(|_| Refused::Damaged)?;
    serde_json::from_slice(&json).map_err(|_| Refused::Damaged)
}

/// The newest index of a scope that is believed. A newer one that isn't (unsigned, forged, damaged)
/// is passed over for the one before it: an attacker who can write can only lose the cache.
pub fn read_latest(store: &dyn Store, scope: &str, trust: &Trust) -> io::Result<(Option<Index>, Vec<Refused>)> {
    let names = store.list(&format!("idx/{scope}/"))?;
    let mut refused = Vec::new();
    for name in names.iter().rev() {
        let Some(bytes) = store.get(name)? else { continue };
        match open(&bytes, scope == MAIN, trust) {
            Ok(i) => return Ok((Some(i), refused)),
            Err(r) => refused.push(r),
        }
    }
    Ok((None, refused))
}

/// What a restore sees: the believed index of each scope it reads, the writer's own first.
pub struct View {
    pub scopes: Vec<(String, Index)>,
    pub refused: Vec<(String, Vec<Refused>)>,
}

pub fn read_view(store: &dyn Store, scope: &Scope, trust: &Trust) -> io::Result<View> {
    let mut order: Vec<&String> = scope.read.iter().collect();
    // Own scope first: a pull request's own entry for a unit is the newer one.
    order.sort_by_key(|s| **s != scope.write);
    let mut view = View { scopes: Vec::new(), refused: Vec::new() };
    for s in order {
        let (idx, refused) = read_latest(store, s, trust)?;
        if !refused.is_empty() {
            view.refused.push((s.clone(), refused));
        }
        if let Some(i) = idx {
            view.scopes.push((s.clone(), i));
        }
    }
    Ok(view)
}

impl View {
    pub fn candidates(&self, unit: &str) -> Vec<&EntryRec> {
        self.scopes.iter().filter_map(|(_, i)| i.entries.get(unit)).flatten().collect()
    }

    pub fn has(&self, unit: &str, key: &str) -> bool {
        self.scopes.iter().any(|(_, i)| i.has(unit, key))
    }

    pub fn plan(&self, job: &str) -> Option<&Vec<String>> {
        self.scopes.iter().find_map(|(_, i)| i.plans.get(job))
    }
}

/// An index for garbage collection, which only wants the blobs it names.
pub fn read_raw(bytes: &[u8], trust: &Trust) -> Option<Index> {
    open(bytes, false, trust).ok()
}
