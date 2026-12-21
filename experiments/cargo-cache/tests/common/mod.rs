//! A tiny generated cargo workspace and a way to build it three ways: from nothing, from a restore of
//! what earlier builds saved, and from a kept target directory. Real cargo, real rustc: what is
//! being tested is exactly cargo's reading of the files this tool leaves behind.
#![allow(dead_code)]

use std::collections::{BTreeMap, HashMap};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, SystemTime};

use ucache::engine::{self, Opts};
use ucache::index::{Scope, Signer, Trust};
use ucache::inputs::{Ctx, FileHasher, Leave, Packages, Salt};
use ucache::store::DirStore;

/// A scratch directory that is removed when it goes out of scope, a panic included.
pub struct Dir(pub PathBuf);

impl Dir {
    pub fn new(tag: &str) -> Dir {
        static N: AtomicUsize = AtomicUsize::new(0);
        let p = std::env::temp_dir().join(format!("ucache-test-{}-{}-{}", std::process::id(), tag, N.fetch_add(1, Ordering::Relaxed)));
        fs::create_dir_all(&p).unwrap();
        Dir(p)
    }
}

impl Drop for Dir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// The toolchains to run under: the layout of cargo's build directory changed in 1.100.
pub fn toolchains() -> Vec<String> {
    std::env::var("UCACHE_TEST_TOOLCHAINS").unwrap_or_else(|_| "1.100.1".into()).split(',').map(str::to_string).collect()
}

pub fn runs() -> u32 {
    std::env::var("UCACHE_TEST_RUNS").ok().and_then(|s| s.parse().ok()).unwrap_or(10)
}

/// A fake signing seed, so that the tests need no secret.
pub const TEST_SEED: &str = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f";

#[derive(Clone, Debug)]
pub struct World {
    /// Library crates c0 .. c{n-1}, a chain; `app` uses the last.
    pub n: usize,
    pub consts: Vec<u32>,
    pub data: u8,
    /// Read by `option_env!` in c0.
    pub compile_env: Option<u8>,
    /// Read by c1's build script, which declares it with `rerun-if-env-changed`.
    pub script_env: Option<u8>,
    /// Read by c2's build script, which declares no input for it (only `rerun-if-changed=build.rs`,
    /// unless `c2_no_rerun`: then it declares nothing at all).
    pub undeclared_env: Option<u8>,
    pub c2_no_rerun: bool,
    pub extra_feature: bool,
    pub flag: bool,
}

impl World {
    pub fn new(n: usize) -> World {
        World {
            n,
            consts: vec![1; n],
            data: 1,
            compile_env: None,
            script_env: None,
            undeclared_env: None,
            c2_no_rerun: false,
            extra_feature: false,
            flag: false,
        }
    }

    pub fn files(&self) -> BTreeMap<String, String> {
        let mut f = BTreeMap::new();
        let members: Vec<String> = (0..self.n).map(|i| format!("\"c{i}\"")).chain(["\"app\"".to_string()]).collect();
        f.insert("Cargo.toml".into(), format!("[workspace]\nmembers = [{}]\nresolver = \"3\"\n", members.join(", ")));
        for i in 0..self.n {
            let dep = if i > 0 { format!("c{} = {{ path = \"../c{}\" }}\n", i - 1, i - 1) } else { String::new() };
            let feat = if i > 0 { format!("extra = [\"c{}/extra\"]", i - 1) } else { "extra = []".to_string() };
            let build = if i == 1 || i == 2 { "build = \"build.rs\"\n" } else { "" };
            f.insert(
                format!("c{i}/Cargo.toml"),
                format!("[package]\nname = \"c{i}\"\nversion = \"0.1.0\"\nedition = \"2024\"\n{build}\n[features]\n{feat}\n\n[dependencies]\n{dep}"),
            );
            let mut src = String::from("#![allow(unexpected_cfgs)]\n");
            if i == 1 {
                src.push_str("include!(concat!(env!(\"OUT_DIR\"), \"/gen.rs\"));\n");
            }
            src.push_str(&format!("pub fn value() -> String {{\n    let mut s = String::from(\"c{i}:{}\");\n", self.consts[i]));
            src.push_str("    #[cfg(feature = \"extra\")]\n    s.push_str(\"+extra\");\n    #[cfg(uc_flag)]\n    s.push_str(\"+flag\");\n");
            if i == 0 {
                src.push_str("    s.push_str(&format!(\"|env={:?}|data={}\", option_env!(\"UC_COMPILE_VAR\"), include_str!(\"../data.txt\").trim()));\n");
            }
            if i == 1 {
                src.push_str("    s.push_str(&format!(\"|gen={}\", GEN));\n");
            }
            if i == 2 {
                src.push_str("    s.push_str(&format!(\"|c2={}\", env!(\"UC_C2\")));\n");
            }
            if i > 0 {
                src.push_str(&format!("    s.push_str(&format!(\"[{{}}]\", c{}::value()));\n", i - 1));
            }
            src.push_str("    s\n}\n");
            f.insert(format!("c{i}/src/lib.rs"), src);
            if i == 0 || i == 1 {
                f.insert(format!("c{i}/data.txt"), format!("data-{}\n", self.data));
            }
            if i == 1 {
                f.insert(
                    format!("c{i}/build.rs"),
                    "fn main() {\n    println!(\"cargo:rerun-if-changed=data.txt\");\n    println!(\"cargo:rerun-if-env-changed=UC_SCRIPT_VAR\");\n    let data = std::fs::read_to_string(\"data.txt\").unwrap();\n    let v = std::env::var(\"UC_SCRIPT_VAR\").unwrap_or_default();\n    let out = std::env::var(\"OUT_DIR\").unwrap();\n    std::fs::write(format!(\"{out}/gen.rs\"), format!(\"pub const GEN: &str = {:?};\", format!(\"{}/{}\", data.trim(), v))).unwrap();\n}\n".into(),
                );
            }
            if i == 2 {
                // Reads an environment variable and says nothing about it.
                let rerun = if self.c2_no_rerun { "" } else { "    println!(\"cargo:rerun-if-changed=build.rs\");\n" };
                f.insert(
                    format!("c{i}/build.rs"),
                    format!("fn main() {{\n{rerun}    let v = std::env::var(\"UC_UNDECLARED\").unwrap_or_default();\n    println!(\"cargo:rustc-env=UC_C2={{v}}\");\n}}\n"),
                );
            }
        }
        let last = self.n - 1;
        let feat = if self.extra_feature { ", features = [\"extra\"]" } else { "" };
        f.insert(
            "app/Cargo.toml".into(),
            format!("[package]\nname = \"app\"\nversion = \"0.1.0\"\nedition = \"2024\"\n\n[dependencies]\nc{last} = {{ path = \"../c{last}\"{feat} }}\n"),
        );
        f.insert(
            "app/src/main.rs".into(),
            format!("fn main() {{\n    println!(\"{{}}\", c{last}::value());\n}}\n\n#[cfg(test)]\nmod t {{\n    #[test]\n    fn prints() {{\n        println!(\"TEST:{{}}\", c{last}::value());\n    }}\n}}\n"),
        );
        f
    }

    /// The environment the build runs in.
    pub fn env(&self) -> HashMap<String, String> {
        let mut e = HashMap::new();
        if let Some(v) = self.compile_env {
            e.insert("UC_COMPILE_VAR".into(), format!("v{v}"));
        }
        if let Some(v) = self.script_env {
            e.insert("UC_SCRIPT_VAR".into(), format!("v{v}"));
        }
        if let Some(v) = self.undeclared_env {
            e.insert("UC_UNDECLARED".into(), format!("v{v}"));
        }
        if self.flag {
            e.insert("RUSTFLAGS".into(), "--cfg uc_flag".into());
        }
        e
    }
}

/// What one build of a world leaves to compare: what the program prints, what the tests print, and
/// every unit's fingerprint files (but their times).
#[derive(Debug, PartialEq, Eq)]
pub struct Observed {
    pub run: String,
    pub test: String,
    pub fingerprints: BTreeMap<String, BTreeMap<String, Vec<u8>>>,
}

pub struct Harness {
    pub dir: Dir,
    pub toolchain: String,
    pub leave: Leave,
    pub salt_extra: Vec<String>,
    signer: Signer,
}

impl Harness {
    pub fn new(toolchain: &str, leave: Leave) -> Harness {
        Harness {
            dir: Dir::new("h"),
            toolchain: toolchain.into(),
            leave,
            salt_extra: Vec::new(),
            signer: Signer::from_seed_hex(TEST_SEED).unwrap(),
        }
    }

    pub fn ws(&self) -> PathBuf {
        self.dir.0.join("ws")
    }

    pub fn target(&self) -> PathBuf {
        self.dir.0.join("target")
    }

    pub fn store_dir(&self) -> PathBuf {
        self.dir.0.join("store")
    }

    pub fn store(&self) -> DirStore {
        DirStore::new(self.store_dir())
    }

    pub fn signer(&self) -> &Signer {
        &self.signer
    }

    pub fn trust(&self) -> Trust {
        Trust(vec![self.signer.public_hex()])
    }

    /// Writes the world's files into a fresh `ws/`: every file has the time of now, as after a checkout.
    pub fn checkout(&self, w: &World) {
        let ws = self.ws();
        let _ = fs::remove_dir_all(&ws);
        for (path, text) in w.files() {
            let p = ws.join(path);
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(p, text).unwrap();
        }
        fs::write(ws.join("rust-toolchain.toml"), format!("[toolchain]\nchannel = \"{}\"\nprofile = \"minimal\"\n", self.toolchain))
            .unwrap();
    }

    /// The environment cargo runs in: the host's, without what changes a build, and the world's.
    pub fn cargo_env(&self, env: &HashMap<String, String>) -> HashMap<String, String> {
        let mut full: HashMap<String, String> = std::env::vars().collect();
        for k in [
            "CARGO_TARGET_DIR",
            "RUSTFLAGS",
            "CARGO_ENCODED_RUSTFLAGS",
            "UC_COMPILE_VAR",
            "UC_SCRIPT_VAR",
            "UC_UNDECLARED",
            "RUSTC_WRAPPER",
            "RUSTUP_TOOLCHAIN",
        ] {
            full.remove(k);
        }
        full.insert("CARGO_TARGET_DIR".into(), self.target().to_string_lossy().into_owned());
        full.insert("CARGO_INCREMENTAL".into(), "0".into());
        full.insert("CARGO_TERM_COLOR".into(), "never".into());
        full.extend(env.clone());
        full
    }

    pub fn cargo(&self, env: &HashMap<String, String>, args: &[&str]) -> (bool, String, String) {
        let mut c = Command::new("cargo");
        c.current_dir(self.ws()).args(args).env_clear().envs(self.cargo_env(env));
        let out = c.output().expect("cargo runs");
        (out.status.success(), String::from_utf8_lossy(&out.stdout).into_owned(), String::from_utf8_lossy(&out.stderr).into_owned())
    }

    pub fn ctx(&self, env: &HashMap<String, String>) -> Ctx {
        let (ok, out, err) = self.cargo(env, &["metadata", "--format-version", "1", "--offline"]);
        assert!(ok, "cargo metadata: {err}");
        let full = self.cargo_env(env);
        let cargo_home = PathBuf::from(std::env::var("HOME").unwrap_or_default()).join(".cargo");
        Ctx {
            env: full.clone(),
            root: fs::canonicalize(self.target()).unwrap(),
            pkgs: Packages::from_metadata(&out).expect("metadata"),
            salt: Salt::from_env(&full, &self.salt_extra),
            cargo_home,
            hasher: FileHasher::default(),
            leave: self.leave,
        }
    }

    /// Builds the world and the tests and looks at what came out.
    pub fn observe(&self, env: &HashMap<String, String>) -> Result<Observed, String> {
        let (ok, _, err) = self.cargo(env, &["build", "-q", "--offline"]);
        if !ok {
            return Err(format!("build failed: {err}"));
        }
        let (ok, run, err) = self.cargo(env, &["run", "-q", "--offline"]);
        if !ok {
            return Err(format!("run failed: {err}"));
        }
        let (ok, test, err) = self.cargo(env, &["test", "-q", "--offline", "-p", "app", "--", "--nocapture", "--test-threads=1"]);
        if !ok {
            return Err(format!("test failed: {err}"));
        }
        let test = test.lines().filter(|l| l.starts_with("TEST:")).collect::<Vec<_>>().join("\n");
        Ok(Observed { run, test, fingerprints: self.fingerprints() })
    }

    /// Every unit's fingerprint files, except those that only hold a time or a warning.
    pub fn fingerprints(&self) -> BTreeMap<String, BTreeMap<String, Vec<u8>>> {
        let root = self.target();
        let mut all = BTreeMap::new();
        for u in ucache::layout::scan(&root).unwrap() {
            let mut files = BTreeMap::new();
            if let Ok(rd) = fs::read_dir(root.join(&u.fp_dir)) {
                for e in rd.flatten() {
                    let n = e.file_name().to_string_lossy().into_owned();
                    if n.ends_with(".timestamp") || n.starts_with("output-") {
                        continue;
                    }
                    files.insert(n, fs::read(e.path()).unwrap_or_default());
                }
            }
            all.insert(u.key, files);
        }
        all
    }

    pub fn wipe_target(&self) {
        let _ = fs::remove_dir_all(self.target());
        fs::create_dir_all(self.target()).unwrap();
    }

    /// The reference: nothing cached, the same files, the same environment.
    pub fn clean_build(&self, env: &HashMap<String, String>) -> Result<Observed, String> {
        self.wipe_target();
        self.observe(env)
    }

    /// A build as a new runner does it: a restore into an empty target directory, a build, a save.
    /// The restore is of the scope `main`, and the save too (what a push to the default branch does).
    pub fn cached_build(&self, env: &HashMap<String, String>, job: &str) -> Result<(Observed, engine::RestoreReport), String> {
        self.wipe_target();
        let ctx = self.ctx(env);
        let store = self.store();
        let opts = Opts { threads: 4, level: 1, job: job.into() };
        let report = engine::restore(&ctx, &store, &Scope::named("main"), &self.trust(), &opts).map_err(|e| format!("restore: {e}"))?;
        let seen = self.observe(env)?;
        engine::save(&ctx, &store, &Scope::named("main"), &self.trust(), Some(&self.signer), None, &opts)
            .map_err(|e| format!("save: {e}"))?;
        Ok((seen, report))
    }
}

pub fn set_mtime(path: &Path, t: SystemTime) {
    let f = fs::OpenOptions::new().write(true).open(path).unwrap();
    f.set_modified(t).unwrap();
}

pub fn ancient() -> SystemTime {
    SystemTime::UNIX_EPOCH + Duration::from_secs(1_000_000_000)
}

pub fn far_future() -> SystemTime {
    SystemTime::now() + Duration::from_secs(10 * 365 * 86400)
}
