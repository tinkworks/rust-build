//! save, restore, verify and stats: the four things the tool does with a target directory.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime};

use serde::Serialize;

use crate::index::{self, EntryRec, Scope, Signer, Trust};
use crate::inputs::{self, Ctx, Hash, Manifest, Skip, hex, unhex};
use crate::layout::{self, Kind, Unit};
use crate::meta;
use crate::pack::{self, Record};
use crate::par;
use crate::store::Store;

pub struct Graph {
    pub units: Vec<Unit>,
    pub by_key: HashMap<String, usize>,
    pub manifests: Vec<Result<Manifest, Skip>>,
}

impl Graph {
    /// Scans the target directory and reads what cargo recorded for each unit.
    pub fn load(ctx: &Ctx, threads: usize) -> io::Result<Graph> {
        let units = layout::scan(&ctx.root)?;
        let by_key: HashMap<String, usize> = units.iter().enumerate().map(|(i, u)| (u.key.clone(), i)).collect();
        let mut by_hash: HashMap<u64, String> = HashMap::new();
        for u in &units {
            if u.skip.is_none() {
                if let Some(h) = u.fp_hash {
                    by_hash.insert(h, u.key.clone());
                }
            }
        }
        let manifests = par::map(&units, threads, |u| -> Result<Manifest, Skip> {
            if let Some(why) = &u.skip {
                return Err(Skip(why.clone()));
            }
            let Some(fp) = meta::read_fingerprint(&ctx.root, u) else {
                return Err(Skip("no readable fingerprint".into()));
            };
            inputs::manifest(ctx, u, &fp, &by_hash)
        });
        Ok(Graph { units, by_key, manifests })
    }

    /// Keys of every unit that has one, dependencies first. A unit whose dependency has no key has none.
    pub fn keys(&self, ctx: &Ctx) -> Vec<Result<Hash, Skip>> {
        let mut memo: Vec<Option<Result<Hash, Skip>>> = (0..self.units.len()).map(|_| None).collect();
        for i in 0..self.units.len() {
            self.key_of(ctx, i, &mut memo, &mut HashSet::new());
        }
        memo.into_iter().map(|m| m.unwrap_or_else(|| Err(Skip("cycle".into())))).collect()
    }

    fn key_of(&self, ctx: &Ctx, i: usize, memo: &mut Vec<Option<Result<Hash, Skip>>>, open: &mut HashSet<usize>) -> bool {
        if memo[i].is_some() {
            return memo[i].as_ref().is_some_and(Result::is_ok);
        }
        if !open.insert(i) {
            return false;
        }
        let result = match &self.manifests[i] {
            Err(s) => Err(Skip(s.0.clone())),
            Ok(m) => {
                let mut dep_keys = BTreeMap::new();
                let mut missing = None;
                for d in &m.deps {
                    match self.by_key.get(d) {
                        Some(&j) if self.key_of(ctx, j, memo, open) => {
                            if let Some(Ok(k)) = &memo[j] {
                                dep_keys.insert(d.clone(), hex(k));
                            }
                        }
                        _ => missing = Some(d.clone()),
                    }
                }
                match missing {
                    Some(d) => Err(Skip(format!("a unit it was built against has no key: {d}"))),
                    None => Ok(inputs::key(ctx, &self.units[i], m, &dep_keys)),
                }
            }
        };
        open.remove(&i);
        let ok = result.is_ok();
        memo[i] = Some(result);
        ok
    }
}

/// The units a job used, from the JSON messages of its cargo commands (`--message-format=json`, all
/// units fresh), and everything those were built against.
pub fn used_closure(graph: &Graph, messages: &[String]) -> HashSet<String> {
    let mut ids: HashSet<&str> = HashSet::new();
    for m in messages {
        for tok in m.split(|c: char| !c.is_ascii_hexdigit()) {
            if tok.len() == 16 {
                ids.insert(tok);
            }
        }
    }
    let mut out: HashSet<String> = HashSet::new();
    let mut stack: Vec<usize> = graph.units.iter().enumerate().filter(|(_, u)| ids.contains(u.id.as_str())).map(|(i, _)| i).collect();
    while let Some(i) = stack.pop() {
        if !out.insert(graph.units[i].key.clone()) {
            continue;
        }
        if let Ok(m) = &graph.manifests[i] {
            stack.extend(m.deps.iter().filter_map(|d| graph.by_key.get(d)).copied());
        }
    }
    out
}

#[derive(Clone, Debug, Default)]
pub struct Opts {
    pub threads: usize,
    pub level: i32,
    pub job: String,
}

#[derive(Debug, Default, Serialize)]
pub struct SaveReport {
    pub units: usize,
    pub used: usize,
    pub already: usize,
    pub saved: usize,
    pub skipped: BTreeMap<String, usize>,
    pub raw_bytes: u64,
    pub new_blob_bytes: u64,
    pub secs: f64,
}

fn threads(o: &Opts) -> usize {
    if o.threads == 0 { 8 } else { o.threads }
}

pub fn save(
    ctx: &Ctx,
    store: &dyn Store,
    scope: &Scope,
    trust: &Trust,
    signer: Option<&Signer>,
    used: Option<&HashSet<String>>,
    opts: &Opts,
) -> io::Result<SaveReport> {
    let t0 = Instant::now();
    let graph = Graph::load(ctx, threads(opts))?;
    let keys = graph.keys(ctx);
    let view = index::read_view(store, scope, trust)?;
    let mut base = index::read_latest(store, &scope.write, trust)?.0.unwrap_or_default();
    let mut report = SaveReport { units: graph.units.len(), ..SaveReport::default() };
    let mut todo: Vec<usize> = Vec::new();
    let mut plan: Vec<String> = Vec::new();
    for (i, u) in graph.units.iter().enumerate() {
        if used.is_some_and(|s| !s.contains(&u.key)) {
            continue;
        }
        report.used += 1;
        match &keys[i] {
            Err(s) => *report.skipped.entry(s.0.split(':').next().unwrap_or("").to_string()).or_default() += 1,
            Ok(k) => {
                plan.push(u.key.clone());
                if view.has(&u.key, &hex(k)) {
                    report.already += 1;
                    // An entry of main's that this scope doesn't hold is read from main: nothing to add.
                } else {
                    todo.push(i);
                }
            }
        }
    }
    let packed = par::map(&todo, threads(opts), |&i| -> io::Result<(usize, EntryRec, Vec<u8>)> {
        let u = &graph.units[i];
        let records = pack::read_unit(&ctx.root, u)?;
        let raw = pack::encode(&records);
        let blob = hex(&pack::address(&raw));
        let stored = pack::compress(&raw, opts.level)?;
        let Ok(manifest) = graph.manifests[i].clone() else { return Err(io::Error::other("manifest")) };
        let Ok(key) = &keys[i] else { return Err(io::Error::other("key")) };
        let rec = EntryRec {
            key: hex(key),
            blob,
            raw: raw.len() as u64,
            stored: stored.len() as u64,
            kind: u.kind,
            layout: u.layout.into(),
            manifest,
        };
        Ok((i, rec, stored))
    });
    let uploads = par::map(&packed, threads(opts), |r| -> io::Result<u64> {
        let (_, rec, stored) = r.as_ref().map_err(|e| io::Error::new(e.kind(), e.to_string()))?;
        let name = format!("blobs/{}", rec.blob);
        if store.exists(&name)? {
            return Ok(0);
        }
        store.put(&name, stored)?;
        Ok(stored.len() as u64)
    });
    for (r, up) in packed.into_iter().zip(uploads) {
        // A unit that changed under us or won't read is skipped, never an error for the job.
        let (Ok((i, rec, _)), Ok(bytes)) = (r, up) else {
            *report.skipped.entry("unreadable".into()).or_default() += 1;
            continue;
        };
        report.raw_bytes += rec.raw;
        report.new_blob_bytes += bytes;
        report.saved += 1;
        base.add(&graph.units[i].key, rec);
    }
    if !opts.job.is_empty() {
        base.plans.insert(opts.job.clone(), plan.clone());
    }
    if report.saved > 0 || !opts.job.is_empty() {
        index::write_index(store, &scope.write, &base, signer)?;
    }
    write_state(ctx, &graph, &keys, None)?;
    report.secs = t0.elapsed().as_secs_f64();
    Ok(report)
}

#[derive(Debug, Default, Serialize)]
pub struct RestoreReport {
    pub candidates: usize,
    pub wanted: usize,
    pub restored: usize,
    pub rejected_changed: usize,
    pub rejected_no_entry: usize,
    pub damaged: usize,
    pub bytes: u64,
    pub files: usize,
    pub refused_indexes: usize,
    pub secs: f64,
    pub stamp_secs: u64,
    /// Why units were not restored, a few of them (`--why` prints all).
    pub why: Vec<String>,
}

pub fn restore(ctx: &Ctx, store: &dyn Store, scope: &Scope, trust: &Trust, opts: &Opts) -> io::Result<RestoreReport> {
    let t0 = Instant::now();
    let mut report = RestoreReport::default();
    let view = index::read_view(store, scope, trust)?;
    report.refused_indexes = view.refused.iter().map(|(_, r)| r.len()).sum();
    // What to look at: the job's plan, or every unit the view has an entry for.
    let wanted: Vec<String> = match view.plan(&opts.job) {
        Some(p) if !opts.job.is_empty() => p.clone(),
        _ => {
            let mut all: Vec<String> = view.scopes.iter().flat_map(|(_, i)| i.entries.keys().cloned()).collect();
            all.sort();
            all.dedup();
            all
        }
    };
    report.wanted = wanted.len();
    report.candidates = wanted.iter().map(|u| view.candidates(u).len()).sum();
    let deadline = SystemTime::now();
    let mut chosen: HashMap<String, Option<&EntryRec>> = HashMap::new();
    for u in &wanted {
        choose(ctx, &view, u, deadline, &mut chosen, &mut HashSet::new());
    }
    let mut picked: Vec<(&String, &EntryRec)> = Vec::new();
    for u in &wanted {
        match chosen.get(u) {
            Some(Some(e)) => picked.push((u, e)),
            _ => {
                if view.candidates(u).is_empty() {
                    report.rejected_no_entry += 1;
                } else {
                    report.rejected_changed += 1;
                    if report.why.len() < 400 {
                        report.why.push(format!("{u}: {}", why(ctx, &view, u, &chosen)));
                    }
                }
            }
        }
    }
    let results = par::map(&picked, threads(opts), |&(unit, e)| fetch(store, unit, e));
    let mut written: Vec<(String, Vec<PathBuf>, &EntryRec)> = Vec::new();
    for (&(unit, e), r) in picked.iter().zip(results) {
        match r {
            Some(records) => match write_unit(&ctx.root, unit, e, &records) {
                Ok(paths) => {
                    report.files += paths.len();
                    report.bytes += e.raw;
                    report.restored += 1;
                    written.push((unit.clone(), paths, e));
                }
                Err(_) => report.damaged += 1,
            },
            None => report.damaged += 1,
        }
    }
    // Every restored file gets one time: now, which is no earlier than any source a restored unit
    // read (a unit with a source dated later was left out above). Cargo's comparisons (`source >
    // dep-info`, `dependency > unit`) then come out fresh, and none of the restored units is newer
    // than another. A file edited after this has a later time, and the content check has already left
    // out every unit whose content differs.
    let stamp = SystemTime::now();
    for (_, paths, _) in &written {
        for p in paths {
            let _ = set_mtime(&ctx.root.join(p), stamp);
        }
    }
    report.stamp_secs = stamp.duration_since(SystemTime::UNIX_EPOCH).map_or(0, |d| d.as_secs());
    for (unit, _, e) in &written {
        if let Some(stamp) = &e.manifest.restamp {
            let pkg = parse_unit_key(unit).map(|p| p.1).unwrap_or_default();
            let _ = restamp_package(ctx, &pkg, stamp);
        }
    }
    let state: BTreeMap<String, String> = written.iter().map(|(u, _, e)| (u.clone(), e.key.clone())).collect();
    merge_state(&ctx.root, &state)?;
    report.secs = t0.elapsed().as_secs_f64();
    Ok(report)
}

/// The entry of `unit` that is valid for the checkout as it is, if any: its key, recomputed from the
/// files and variables it recorded and the keys of the entries chosen for its dependencies, is the
/// key it was saved under.
fn choose<'a>(
    ctx: &Ctx,
    view: &'a index::View,
    unit: &str,
    deadline: SystemTime,
    chosen: &mut HashMap<String, Option<&'a EntryRec>>,
    open: &mut HashSet<String>,
) -> Option<&'a EntryRec> {
    if let Some(c) = chosen.get(unit) {
        return *c;
    }
    if !open.insert(unit.to_string()) {
        return None;
    }
    let mut found = None;
    'cand: for e in view.candidates(unit) {
        let mut dep_keys = BTreeMap::new();
        for d in &e.manifest.deps {
            match choose(ctx, view, d, deadline, chosen, open) {
                Some(de) => {
                    dep_keys.insert(d.clone(), de.key.clone());
                }
                None => continue 'cand,
            }
        }
        let Some(parsed) = parse_unit_key(unit) else { continue };
        let u = Unit { key: unit.to_string(), pkg: parsed.1.clone(), id: parsed.2, ..stub_unit() };
        if hex(&inputs::key(ctx, &u, &e.manifest, &dep_keys)) != e.key {
            continue;
        }
        // A source file dated after the moment this restore began is "newer" than any file written
        // now, which is how cargo reads it too: such a unit is built, not restored.
        if newest_source(ctx, &parsed.1, &e.manifest).is_some_and(|t| t > deadline) {
            continue;
        }
        found = Some(e);
        break;
    }
    open.remove(unit);
    chosen.insert(unit.to_string(), found);
    found
}

/// What differs between the newest candidate of a unit and the checkout.
fn why(ctx: &Ctx, view: &index::View, unit: &str, chosen: &HashMap<String, Option<&EntryRec>>) -> String {
    let Some(e) = view.candidates(unit).first().copied() else { return "no entry".into() };
    let pkg = parse_unit_key(unit).map(|p| p.1).unwrap_or_default();
    let mut out = Vec::new();
    for (was, now) in e.manifest.files.iter().zip(inputs::current_files(ctx, &pkg, &e.manifest)) {
        if was.hash != now.hash {
            out.push(format!("file {}", was.name));
        }
    }
    for (k, v) in &e.manifest.env {
        let now = ctx.env.get(k).cloned();
        if *v != now {
            out.push(format!("env {k}: {v:?} -> {now:?}"));
        }
    }
    for d in &e.manifest.deps {
        if chosen.get(d).is_none_or(|c| c.is_none()) {
            out.push(format!("dep {d}"));
        }
    }
    if out.is_empty() {
        out.push("key differs (salt, workspace path or dependency keys)".into());
    }
    out.join("; ")
}

fn parse_unit_key(key: &str) -> Option<(String, String, String)> {
    let mut parts = key.rsplitn(3, '/');
    let id = parts.next()?.to_string();
    let pkg = parts.next()?.to_string();
    let profile = parts.next()?.to_string();
    Some((profile, pkg, id))
}

fn stub_unit() -> Unit {
    Unit {
        key: String::new(),
        profile: String::new(),
        pkg: String::new(),
        id: String::new(),
        kind: Kind::Other,
        layout: layout::Layout::V2,
        files: Vec::new(),
        dirs: Vec::new(),
        fp_dir: PathBuf::new(),
        fp_name: None,
        fp_hash: None,
        bytes: 0,
        skip: None,
    }
}

/// Downloads, checks and decodes an entry. `None` for anything wrong with it: absent, a different
/// hash than the index says, not a container, a path outside the unit.
fn fetch(store: &dyn Store, unit: &str, e: &EntryRec) -> Option<Vec<Record>> {
    let stored = store.get(&format!("blobs/{}", e.blob)).ok()??;
    let raw = pack::decompress(&stored, e.raw).ok()?;
    if hex(&pack::address(&raw)) != e.blob {
        return None;
    }
    let records = pack::decode(&raw)?;
    let layout: layout::Layout = e.layout.into();
    let ok = records.iter().all(|r| {
        pack::belongs(unit, layout, r.path())
            && match r {
                Record::Hardlink { to, .. } => pack::belongs(unit, layout, to),
                _ => true,
            }
    });
    ok.then_some(records)
}

/// Writes a unit's files. On an error the files already written are removed: a unit is there whole
/// or not at all.
fn write_unit(root: &Path, unit: &str, e: &EntryRec, records: &[Record]) -> io::Result<Vec<PathBuf>> {
    let _ = (unit, e);
    let mut written: Vec<PathBuf> = Vec::new();
    let result = (|| -> io::Result<()> {
        for r in records {
            let abs = root.join(r.path());
            match r {
                Record::Dir { path } => fs::create_dir_all(root.join(path))?,
                Record::File { path, exec, data } => {
                    if let Some(p) = abs.parent() {
                        fs::create_dir_all(p)?;
                    }
                    let _ = fs::remove_file(&abs);
                    fs::write(&abs, data)?;
                    if *exec {
                        use std::os::unix::fs::PermissionsExt;
                        fs::set_permissions(&abs, fs::Permissions::from_mode(0o755))?;
                    }
                    written.push(path.clone());
                }
                Record::Hardlink { path, to } => {
                    if let Some(p) = abs.parent() {
                        fs::create_dir_all(p)?;
                    }
                    let _ = fs::remove_file(&abs);
                    fs::hard_link(root.join(to), &abs)?;
                    written.push(path.clone());
                }
            }
        }
        Ok(())
    })();
    match result {
        Ok(()) => Ok(written),
        Err(e) => {
            for p in &written {
                let _ = fs::remove_file(root.join(p));
            }
            Err(e)
        }
    }
}

fn newest_source(ctx: &Ctx, pkg: &str, m: &Manifest) -> Option<SystemTime> {
    m.files
        .iter()
        .filter(|f| !matches!(f.hash, inputs::FileHash::Immutable | inputs::FileHash::Derived))
        .filter_map(|f| locate_mtime(ctx, pkg, &f.name))
        .max()
}

fn locate_mtime(ctx: &Ctx, pkg: &str, name: &str) -> Option<SystemTime> {
    let (base, rest) = name.split_once(':')?;
    let p = match base {
        "ws" => ctx.pkgs.workspace_root.join(rest),
        "build" => ctx.root.join(rest),
        "abs" => PathBuf::from(rest),
        "pkg" => ctx.pkgs.one(pkg)?.root.join(rest),
        _ => return None,
    };
    newest(&p)
}

/// The newest modification time of a file, or of anything below a directory (what cargo compares for
/// a `rerun-if-changed` directory).
fn newest(p: &Path) -> Option<SystemTime> {
    let meta = fs::metadata(p).ok()?;
    let mut t = meta.modified().ok()?;
    if meta.is_dir() {
        for e in fs::read_dir(p).ok()?.flatten() {
            if e.file_name() == "target" || e.file_name() == ".git" {
                continue;
            }
            if let Some(c) = newest(&e.path()) {
                t = t.max(c);
            }
        }
    }
    Some(t)
}

pub fn set_mtime(path: &Path, t: SystemTime) -> io::Result<()> {
    let f = fs::OpenOptions::new().write(true).open(path)?;
    f.set_modified(t)
}

/// Dates a package's files back so that cargo's fingerprint of a build script with no declared input
/// (`<secs>.<nanos>s (<newest file>)`) comes out as it was saved. Only files newer than that moment are
/// touched, the newest one gets exactly the saved time and the others a second before it. It is done
/// to a package whose every file has the content it had when the string was made.
fn restamp_package(ctx: &Ctx, pkg: &str, stamp: &str) -> Option<()> {
    let (time, rest) = stamp.split_once("s (")?;
    let newest = rest.strip_suffix(')')?;
    let (secs, nanos) = time.split_once('.')?;
    let at = SystemTime::UNIX_EPOCH + Duration::new(secs.parse().ok()?, nanos.parse().ok()?);
    let before = at.checked_sub(Duration::from_secs(1))?;
    let root = &ctx.pkgs.one(pkg)?.root;
    for rel in inputs::package_files(root) {
        let path = root.join(&rel);
        let want = if rel == Path::new(newest) { at } else { before };
        let have = fs::metadata(&path).and_then(|m| m.modified()).ok()?;
        if rel == Path::new(newest) || have > want {
            set_mtime(&path, want).ok()?;
        }
    }
    Some(())
}

const STATE: &str = ".ucache-state.json";

fn merge_state(root: &Path, add: &BTreeMap<String, String>) -> io::Result<()> {
    let mut cur: BTreeMap<String, String> = fs::read(root.join(STATE))
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_default();
    cur.extend(add.iter().map(|(k, v)| (k.clone(), v.clone())));
    fs::write(root.join(STATE), serde_json::to_vec(&cur).map_err(io::Error::other)?)
}

/// Records the key of every unit now in the directory, for `verify` later.
fn write_state(ctx: &Ctx, graph: &Graph, keys: &[Result<Hash, Skip>], _only: Option<&HashSet<String>>) -> io::Result<()> {
    let mut state = BTreeMap::new();
    for (u, k) in graph.units.iter().zip(keys) {
        if let Ok(k) = k {
            state.insert(u.key.clone(), hex(k));
        }
    }
    fs::write(ctx.root.join(STATE), serde_json::to_vec(&state).map_err(io::Error::other)?)
}

#[derive(Debug, Default, Serialize)]
pub struct VerifyReport {
    pub checked: usize,
    pub changed: Vec<String>,
    pub invalidated: Vec<String>,
}

/// For a target directory that is kept between builds: a unit whose key now isn't the key recorded
/// when it was saved or restored has had an input change that cargo's modification times may not
/// show (a file set to an older time, a checkout that keeps times). Its fingerprint is removed, and
/// those of every unit built against it, so cargo builds them.
pub fn verify(ctx: &Ctx, opts: &Opts, dry_run: bool) -> io::Result<VerifyReport> {
    let graph = Graph::load(ctx, threads(opts))?;
    let keys = graph.keys(ctx);
    let recorded: BTreeMap<String, String> =
        fs::read(ctx.root.join(STATE)).ok().and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default();
    let mut report = VerifyReport::default();
    let mut bad: HashSet<String> = HashSet::new();
    for (u, k) in graph.units.iter().zip(&keys) {
        let Some(old) = recorded.get(&u.key) else { continue };
        report.checked += 1;
        match k {
            Ok(k) if hex(k) == *old => {}
            _ => {
                bad.insert(u.key.clone());
                report.changed.push(u.key.clone());
            }
        }
    }
    // Everything built against a changed unit, transitively.
    let mut grew = true;
    while grew {
        grew = false;
        for (u, m) in graph.units.iter().zip(&graph.manifests) {
            if bad.contains(&u.key) {
                continue;
            }
            if let Ok(m) = m {
                if m.deps.iter().any(|d| bad.contains(d)) {
                    bad.insert(u.key.clone());
                    grew = true;
                }
            }
        }
    }
    let mut names: Vec<&String> = bad.iter().collect();
    names.sort();
    for name in names {
        let Some(&i) = graph.by_key.get(name) else { continue };
        let u = &graph.units[i];
        report.invalidated.push(name.clone());
        if !dry_run {
            let _ = fs::remove_dir_all(ctx.root.join(&u.fp_dir));
        }
    }
    Ok(report)
}

/// Seconds as a duration for reports.
pub fn secs(d: Duration) -> f64 {
    d.as_secs_f64()
}

pub fn parse_keys(s: &str) -> Option<Hash> {
    unhex(s)
}
