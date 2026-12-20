//! Where blobs and indexes live. `DirStore` is a directory, which stands in for a bucket or for
//! GitHub's cache service: all it needs from the real thing is get, put-if-absent and list.
//!
//! `Sim` makes the directory behave like a network: each request waits a fixed latency, then its
//! bytes at a per-connection rate. Real waits are what a benchmark of a network needs; nothing in the
//! tests uses it.

use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

pub trait Store: Send + Sync {
    fn get(&self, name: &str) -> io::Result<Option<Vec<u8>>>;
    /// Writes `data` under `name` unless the name exists. Names are written once.
    fn put(&self, name: &str, data: &[u8]) -> io::Result<()>;
    fn exists(&self, name: &str) -> io::Result<bool>;
    /// Names that start with `prefix`.
    fn list(&self, prefix: &str) -> io::Result<Vec<String>>;
    fn delete(&self, name: &str) -> io::Result<()>;
}

#[derive(Clone, Copy, Debug, Default)]
pub struct Sim {
    pub latency: Duration,
    /// Bytes per second of one connection; 0 is unlimited.
    pub bytes_per_sec: u64,
}

impl Sim {
    fn wait(&self, bytes: usize) {
        let mut d = self.latency;
        if self.bytes_per_sec > 0 {
            d += Duration::from_secs_f64(bytes as f64 / self.bytes_per_sec as f64);
        }
        if !d.is_zero() {
            std::thread::sleep(d);
        }
    }
}

pub struct DirStore {
    dir: PathBuf,
    sim: Sim,
    pub requests: AtomicU64,
    pub bytes_in: AtomicU64,
    pub bytes_out: AtomicU64,
}

impl DirStore {
    pub fn new(dir: impl Into<PathBuf>) -> DirStore {
        DirStore {
            dir: dir.into(),
            sim: Sim::default(),
            requests: AtomicU64::new(0),
            bytes_in: AtomicU64::new(0),
            bytes_out: AtomicU64::new(0),
        }
    }

    pub fn with_sim(mut self, sim: Sim) -> DirStore {
        self.sim = sim;
        self
    }

    pub fn dir(&self) -> &Path {
        &self.dir
    }

    fn path(&self, name: &str) -> io::Result<PathBuf> {
        // Names are ours, but the store is the one place a damaged name could write outside it.
        if name.split('/').any(|p| p.is_empty() || p == ".." || p == ".") || name.starts_with('/') {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "bad store name"));
        }
        Ok(self.dir.join(name))
    }
}

impl Store for DirStore {
    fn get(&self, name: &str) -> io::Result<Option<Vec<u8>>> {
        self.requests.fetch_add(1, Ordering::Relaxed);
        match fs::read(self.path(name)?) {
            Ok(b) => {
                self.sim.wait(b.len());
                self.bytes_out.fetch_add(b.len() as u64, Ordering::Relaxed);
                Ok(Some(b))
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                self.sim.wait(0);
                Ok(None)
            }
            Err(e) => Err(e),
        }
    }

    fn put(&self, name: &str, data: &[u8]) -> io::Result<()> {
        self.requests.fetch_add(1, Ordering::Relaxed);
        let path = self.path(name)?;
        if path.exists() {
            return Ok(());
        }
        self.sim.wait(data.len());
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let tmp = path.with_extension(format!("tmp{}", std::process::id()));
        fs::write(&tmp, data)?;
        fs::rename(&tmp, &path)?;
        self.bytes_in.fetch_add(data.len() as u64, Ordering::Relaxed);
        Ok(())
    }

    fn exists(&self, name: &str) -> io::Result<bool> {
        self.requests.fetch_add(1, Ordering::Relaxed);
        self.sim.wait(0);
        Ok(self.path(name)?.exists())
    }

    fn list(&self, prefix: &str) -> io::Result<Vec<String>> {
        self.requests.fetch_add(1, Ordering::Relaxed);
        self.sim.wait(0);
        let (dir, stem) = match prefix.rsplit_once('/') {
            Some((d, s)) => (self.dir.join(d), s),
            None => (self.dir.clone(), prefix),
        };
        let base = prefix.rsplit_once('/').map(|x| format!("{}/", x.0)).unwrap_or_default();
        let mut out = Vec::new();
        let Ok(rd) = fs::read_dir(&dir) else { return Ok(out) };
        for e in rd.flatten() {
            let n = e.file_name().to_string_lossy().into_owned();
            if n.starts_with(stem) && !n.contains(".tmp") {
                out.push(format!("{base}{n}"));
            }
        }
        out.sort();
        Ok(out)
    }

    fn delete(&self, name: &str) -> io::Result<()> {
        match fs::remove_file(self.path(name)?) {
            Err(e) if e.kind() != io::ErrorKind::NotFound => Err(e),
            _ => Ok(()),
        }
    }
}

/// Total bytes of a store directory (what the cache service bills as the entry's size).
pub fn dir_size(dir: &Path) -> u64 {
    crate::layout::dir_bytes(dir)
}
