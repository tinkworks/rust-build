//! `ucache`: save, restore and verify cargo's build directory by build unit.

use std::collections::HashSet;
use std::path::PathBuf;
use std::process::ExitCode;
use std::time::Duration;

use ucache::engine::{self, Graph, Opts};
use ucache::index::{Scope, Signer, Trust};
use ucache::inputs::{Ctx, FileHasher, Leave, Packages, Salt};
use ucache::store::{DirStore, Sim, Store};
use ucache::{layout, stats};

const USAGE: &str = "\
usage: ucache <command> [options]

commands:
  stats     where the bytes of the target directory are
  save      store the units that are new
  restore   put back the units that are valid for this checkout
  verify    drop the fingerprints of units whose inputs changed since they were saved or restored
  gc        delete what no recent index names
  keygen    print a signing key (hex seed) and its public key

options:
  --target-dir <dir>     the target directory (default: CARGO_TARGET_DIR or ./target)
  --manifest-dir <dir>   where cargo metadata runs (default: .)
  --store <dir>          the store (a directory standing in for a bucket)
  --job <name>           the job: its plan lists the units to restore
  --scope <name>         override the scope the CI environment gives
  --default-branch <b>   (default: main)
  --used <file>          cargo --message-format=json output of the job's commands; repeatable
  --env-salt <A,B>       more environment variables that go into every key
  --trust <hex>          a public key whose main index is believed; repeatable
  --sign-key-env <VAR>   the variable that holds the signing seed (hex)
  --threads <n>  --level <zstd level>
  --sim-latency-ms <n>  --sim-mbps <n>   make the store behave like a network (per connection)
  --dry-run  --json
";

struct Args {
    cmd: String,
    kv: Vec<(String, String)>,
    flags: HashSet<String>,
}

impl Args {
    fn parse() -> Option<Args> {
        let mut it = std::env::args().skip(1);
        let cmd = it.next()?;
        let mut kv = Vec::new();
        let mut flags = HashSet::new();
        let rest: Vec<String> = it.collect();
        let mut i = 0;
        while i < rest.len() {
            let a = &rest[i];
            let name = a.strip_prefix("--")?.to_string();
            if matches!(name.as_str(), "dry-run" | "json") {
                flags.insert(name);
                i += 1;
            } else {
                kv.push((name, rest.get(i + 1)?.clone()));
                i += 2;
            }
        }
        Some(Args { cmd, kv, flags })
    }

    fn get(&self, k: &str) -> Option<&str> {
        self.kv.iter().rev().find(|(n, _)| n == k).map(|(_, v)| v.as_str())
    }

    fn all(&self, k: &str) -> Vec<&str> {
        self.kv.iter().filter(|(n, _)| n == k).map(|(_, v)| v.as_str()).collect()
    }
}

fn main() -> ExitCode {
    let Some(args) = Args::parse() else {
        eprint!("{USAGE}");
        return ExitCode::from(2);
    };
    match run(&args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("ucache: {e}");
            ExitCode::FAILURE
        }
    }
}

fn context(a: &Args) -> Result<Ctx, String> {
    let root = PathBuf::from(
        a.get("target-dir")
            .map(str::to_string)
            .or_else(|| std::env::var("CARGO_TARGET_DIR").ok())
            .unwrap_or_else(|| "target".into()),
    );
    let root = std::fs::canonicalize(&root).map_err(|e| format!("{}: {e}", root.display()))?;
    let dir = a.get("manifest-dir").unwrap_or(".");
    let meta = cargo_metadata(dir)?;
    let pkgs = Packages::from_metadata(&meta).ok_or("cargo metadata output not understood")?;
    let env: std::collections::HashMap<String, String> = std::env::vars().collect();
    let extra: Vec<String> = a.all("env-salt").iter().flat_map(|s| s.split(',').map(str::to_string)).collect();
    let cargo_home = std::env::var("CARGO_HOME").map(PathBuf::from).unwrap_or_else(|_| {
        PathBuf::from(std::env::var("HOME").unwrap_or_default()).join(".cargo")
    });
    let salt = Salt::from_env(&env, &extra);
    Ok(Ctx { env, root, pkgs, salt, cargo_home, hasher: FileHasher::default(), leave: Leave::Nothing })
}

fn cargo_metadata(dir: &str) -> Result<String, String> {
    for extra in [["--offline"], ["--frozen"]] {
        let out = std::process::Command::new("cargo")
            .args(["metadata", "--format-version", "1", "--locked", "--all-features"])
            .args(extra)
            .current_dir(dir)
            .output()
            .map_err(|e| format!("cargo metadata: {e}"))?;
        if out.status.success() {
            return String::from_utf8(out.stdout).map_err(|e| e.to_string());
        }
    }
    let out = std::process::Command::new("cargo")
        .args(["metadata", "--format-version", "1", "--locked", "--all-features"])
        .current_dir(dir)
        .output()
        .map_err(|e| format!("cargo metadata: {e}"))?;
    if !out.status.success() {
        return Err(format!("cargo metadata: {}", String::from_utf8_lossy(&out.stderr)));
    }
    String::from_utf8(out.stdout).map_err(|e| e.to_string())
}

fn store(a: &Args) -> Result<DirStore, String> {
    let dir = a.get("store").ok_or("--store is needed")?;
    let sim = Sim {
        latency: Duration::from_millis(a.get("sim-latency-ms").and_then(|s| s.parse().ok()).unwrap_or(0)),
        bytes_per_sec: a.get("sim-mbps").and_then(|s| s.parse::<u64>().ok()).unwrap_or(0) * 1_000_000 / 8,
    };
    Ok(DirStore::new(dir).with_sim(sim))
}

fn scope(a: &Args) -> Scope {
    match a.get("scope") {
        Some(s) => Scope::named(s),
        None => Scope::from_env(&|k| std::env::var(k).ok(), a.get("default-branch").unwrap_or("main")),
    }
}

fn trust(a: &Args) -> Trust {
    Trust(a.all("trust").iter().map(|s| s.to_string()).collect())
}

fn opts(a: &Args) -> Opts {
    Opts {
        threads: a.get("threads").and_then(|s| s.parse().ok()).unwrap_or(0),
        level: a.get("level").and_then(|s| s.parse().ok()).unwrap_or(3),
        job: a.get("job").unwrap_or("").to_string(),
    }
}

fn emit<T: serde::Serialize>(a: &Args, report: &T) {
    if a.flags.contains("json") {
        println!("{}", serde_json::to_string_pretty(report).unwrap_or_default());
    } else {
        eprintln!("{}", serde_json::to_string(report).unwrap_or_default());
    }
}

fn run(a: &Args) -> Result<(), String> {
    match a.cmd.as_str() {
        "keygen" => {
            let rng = ring::rand::SystemRandom::new();
            let mut seed = [0u8; 32];
            ring::rand::SecureRandom::fill(&rng, &mut seed).map_err(|_| "no randomness")?;
            let seed_hex = ucache::inputs::hex(&seed);
            let signer = Signer::from_seed_hex(&seed_hex).ok_or("bad seed")?;
            println!("seed {seed_hex}\npublic {}", signer.public_hex());
            Ok(())
        }
        "stats" => {
            let ctx = context(a)?;
            let units = layout::scan(&ctx.root).map_err(|e| e.to_string())?;
            let s = stats::compute(&ctx.root, &units, &ctx.pkgs);
            if a.flags.contains("json") {
                println!("{}", serde_json::to_string_pretty(&s).unwrap_or_default());
            } else {
                println!("layout: {}\ntotal: {:.1} MB", s.layout, s.total_bytes as f64 / 1e6);
                for (k, p) in &s.parts {
                    println!("{:<56} {:>6} units {:>8} files {:>9.1} MB", k, p.units, p.files, p.bytes as f64 / 1e6);
                }
            }
            Ok(())
        }
        "save" => {
            let ctx = context(a)?;
            let st = store(a)?;
            let sc = scope(a);
            let signer = match a.get("sign-key-env") {
                Some(var) => {
                    let seed = std::env::var(var).map_err(|_| format!("{var} is not set"))?;
                    Some(Signer::from_seed_hex(&seed).ok_or("bad signing seed")?)
                }
                None => None,
            };
            let used = a.all("used");
            let used_set = if used.is_empty() {
                None
            } else {
                let graph = Graph::load(&ctx, opts(a).threads.max(1)).map_err(|e| e.to_string())?;
                let messages: Vec<String> = used.iter().map(|p| std::fs::read_to_string(p).unwrap_or_default()).collect();
                Some(engine::used_closure(&graph, &messages))
            };
            let r = engine::save(&ctx, &st, &sc, &trust(a), signer.as_ref(), used_set.as_ref(), &opts(a)).map_err(|e| e.to_string())?;
            emit(a, &r);
            Ok(())
        }
        "restore" => {
            let ctx = context(a)?;
            let st = store(a)?;
            let r = engine::restore(&ctx, &st, &scope(a), &trust(a), &opts(a)).map_err(|e| e.to_string())?;
            emit(a, &r);
            Ok(())
        }
        "verify" => {
            let ctx = context(a)?;
            let r = engine::verify(&ctx, &opts(a), a.flags.contains("dry-run")).map_err(|e| e.to_string())?;
            emit(a, &r);
            Ok(())
        }
        "gc" => {
            let st = store(a)?;
            let keep: usize = a.get("keep").and_then(|s| s.parse().ok()).unwrap_or(2);
            let r = gc(&st, keep, &trust(a)).map_err(|e| e.to_string())?;
            emit(a, &r);
            Ok(())
        }
        _ => {
            eprint!("{USAGE}");
            Err("unknown command".into())
        }
    }
}

#[derive(serde::Serialize)]
struct GcReport {
    kept_blobs: usize,
    deleted_blobs: usize,
    deleted_indexes: usize,
}

/// Keeps the newest `keep` indexes of every scope and the blobs they name.
fn gc(store: &DirStore, keep: usize, trust: &Trust) -> std::io::Result<GcReport> {
    let mut live: HashSet<String> = HashSet::new();
    let mut deleted_indexes = 0;
    for scope_dir in store.list("idx/")? {
        let names = store.list(&format!("{scope_dir}/"))?;
        let cut = names.len().saturating_sub(keep);
        for old in &names[..cut] {
            store.delete(old)?;
            deleted_indexes += 1;
        }
        let scope = scope_dir.trim_start_matches("idx/").to_string();
        for name in &names[cut..] {
            let Some(bytes) = store.get(name)? else { continue };
            let _ = scope;
            if let Some(i) = ucache::index::read_raw(&bytes, trust) {
                live.extend(i.blobs().map(str::to_string));
            }
        }
    }
    let mut deleted = 0;
    let mut kept = 0;
    for b in store.list("blobs/")? {
        if live.contains(b.trim_start_matches("blobs/")) {
            kept += 1;
        } else {
            store.delete(&b)?;
            deleted += 1;
        }
    }
    Ok(GcReport { kept_blobs: kept, deleted_blobs: deleted, deleted_indexes })
}
