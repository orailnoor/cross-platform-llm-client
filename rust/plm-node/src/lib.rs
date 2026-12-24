//! `plm-node` core: resource-lock lease store + content-addressed chunking.
//! Pure logic, no I/O — `cargo test`. Mirrors the Dart `LockStore` /
//! `FileManifest` semantics so both runtimes speak the same `/v1` protocol.

use std::collections::HashMap;
use std::sync::Mutex;
use std::path::{Component, Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

pub fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

// ── Resource locks ──────────────────────────────────────────────────────

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LockMode {
    Shared,
    Exclusive,
}

#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub struct LockHolder {
    pub node_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub task_id: Option<String>,
}

#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub struct ResourceLock {
    pub lock_id: String,
    pub resource: String,
    pub kind: String,
    pub holder: LockHolder,
    pub mode: LockMode,
    pub acquired_at_ms: u64,
    pub expires_at_ms: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub amount: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub purpose: Option<String>,
}

#[derive(Debug, PartialEq, Eq)]
pub struct LockConflict(pub String);

#[derive(Default)]
pub struct LockStore {
    inner: Mutex<Inner>,
}

#[derive(Default)]
struct Inner {
    by_id: HashMap<String, ResourceLock>,
    seq: u64,
    persist_path: Option<std::path::PathBuf>,
}

impl LockStore {
    pub fn new() -> Self {
        Self::default()
    }

    /// Snapshot all live locks.
    pub fn snapshot(&self) -> Vec<ResourceLock> {
        let mut inner = self.inner.lock().unwrap();
        Self::sweep(&mut inner);
        let mut v: Vec<_> = inner.by_id.values().cloned().collect();
        v.sort_by(|a, b| a.lock_id.cmp(&b.lock_id));
        v
    }

    /// Persist snapshot to a JSON file (atomic-ish). Locks survive restarts.
    pub fn save_to_file(&self, path: &std::path::Path) -> std::io::Result<()> {
        let json = serde_json::to_vec_pretty(&self.snapshot()).unwrap_or_default();
        let tmp = path.with_extension("tmp");
        std::fs::write(&tmp, json)?;
        std::fs::rename(tmp, path)?;
        Ok(())
    }

    /// Load locks from a JSON file; expired entries are dropped.
    pub fn load_from_file(path: &std::path::Path) -> std::io::Result<Self> {
        let store = Self::new();
        if let Ok(bytes) = std::fs::read(path) {
            if let Ok(locks) = serde_json::from_slice::<Vec<ResourceLock>>(&bytes) {
                let now = now_ms();
                let mut inner = store.inner.lock().unwrap();
                for l in locks.into_iter().filter(|l| l.expires_at_ms > now) {
                    inner.by_id.insert(l.lock_id.clone(), l);
                }
            }
        }
        Ok(store)
    }

    /// Publicly sweep expired leases; returns count removed. (Lease reaper.)
    pub fn reap_expired(&self) -> usize {
        let mut inner = self.inner.lock().unwrap();
        let before = inner.by_id.len();
        Self::sweep(&mut inner);
        let after = inner.by_id.len();
        let removed = before - after;
        if removed > 0 { Self::persist(&inner); }
        removed
    }

    fn sweep(inner: &mut Inner) {
        let now = now_ms();
        inner.by_id.retain(|_, l| l.expires_at_ms > now);
    }

    fn persist(inner: &Inner) {
        if let Some(p) = &inner.persist_path {
            let mut v: Vec<_> = inner.by_id.values().cloned().collect();
            v.sort_by(|a, b| a.lock_id.cmp(&b.lock_id));
            let json = serde_json::to_vec_pretty(&v).unwrap_or_default();
            let tmp = p.with_extension("tmp");
            if std::fs::write(&tmp, json).is_ok() { let _ = std::fs::rename(tmp, p); }
        }
    }

    /// Persist locks to `path` on every change. Restores immediately if set.
    pub fn set_persist_path(&self, path: std::path::PathBuf) {
        let mut inner = self.inner.lock().unwrap();
        if let Ok(bytes) = std::fs::read(&path) {
            if let Ok(locks) = serde_json::from_slice::<Vec<ResourceLock>>(&bytes) {
                let now = now_ms();
                for l in locks.into_iter().filter(|l| l.expires_at_ms > now) {
                    inner.by_id.insert(l.lock_id.clone(), l);
                }
            }
        }
        inner.persist_path = Some(path);
        Self::persist(&inner);
    }

    pub fn list(&self, resource: Option<&str>) -> Vec<ResourceLock> {
        let mut inner = self.inner.lock().unwrap();
        Self::sweep(&mut inner);
        let mut v: Vec<_> = inner
            .by_id
            .values()
            .filter(|l| resource.map(|r| l.resource == r).unwrap_or(true))
            .cloned()
            .collect();
        v.sort_by(|a, b| a.lock_id.cmp(&b.lock_id));
        v
    }

    #[allow(clippy::too_many_arguments)]
    pub fn acquire(
        &self,
        resource: &str,
        kind: &str,
        holder_node_id: &str,
        holder_task_id: Option<String>,
        mode: LockMode,
        amount: Option<u64>,
        purpose: Option<String>,
        ttl_ms: u64,
    ) -> Result<ResourceLock, LockConflict> {
        let mut inner = self.inner.lock().unwrap();
        Self::sweep(&mut inner);

        let conflict = inner.by_id.values().any(|l| {
            if l.resource != resource {
                return false;
            }
            let same_holder =
                l.holder.node_id == holder_node_id && l.holder.task_id == holder_task_id;
            if same_holder {
                return false;
            }
            mode == LockMode::Exclusive || l.mode == LockMode::Exclusive
        });
        if conflict {
            return Err(LockConflict(format!("{resource} already held")));
        }

        // drop same-holder re-entrant lease
        inner.by_id.retain(|_, l| {
            !(l.resource == resource
                && l.holder.node_id == holder_node_id
                && l.holder.task_id == holder_task_id)
        });

        inner.seq += 1;
        let now = now_ms();
        let lock = ResourceLock {
            lock_id: format!("lock-{}-{now}", inner.seq),
            resource: resource.to_string(),
            kind: kind.to_string(),
            holder: LockHolder {
                node_id: holder_node_id.to_string(),
                task_id: holder_task_id,
            },
            mode,
            acquired_at_ms: now,
            expires_at_ms: now + ttl_ms,
            amount,
            purpose,
        };
        inner.by_id.insert(lock.lock_id.clone(), lock.clone());
        Self::persist(&inner);
        Ok(lock)
    }

    pub fn release(&self, lock_id: &str) -> bool {
        let mut inner = self.inner.lock().unwrap();
        let ok = inner.by_id.remove(lock_id).is_some();
        Self::persist(&inner);
        ok
    }

    pub fn renew(&self, lock_id: &str, ttl_ms: u64) -> Option<ResourceLock> {
        let mut inner = self.inner.lock().unwrap();
        Self::sweep(&mut inner);
        let l = inner.by_id.get_mut(lock_id)?;
        l.expires_at_ms = now_ms() + ttl_ms;
        let out = l.clone();
        Self::persist(&inner);
        Some(out)
    }
}

pub mod multisource;
pub mod webdav;
pub mod sync;
pub mod mtls;
#[cfg(unix)]
pub mod enforced;
#[cfg(unix)]
pub mod fusefs;

// ── Content-addressed chunking (SHA-256) ───────────────────────────────────

pub const DEFAULT_CHUNK_SIZE: usize = 4 * 1024 * 1024;

#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub struct ChunkInfo {
    pub offset: u64,
    pub length: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
}

#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub struct FileManifest {
    pub name: String,
    pub size: u64,
    pub sha256: String,
    pub chunk_size: u64,
    pub chunks: Vec<ChunkInfo>,
}

pub fn plan_chunks(size: u64, chunk_size: usize) -> Vec<ChunkInfo> {
    if size == 0 {
        return vec![];
    }
    let cs = if chunk_size == 0 {
        DEFAULT_CHUNK_SIZE
    } else {
        chunk_size
    } as u64;
    let mut out = Vec::new();
    let mut off = 0u64;
    while off < size {
        let len = (size - off).min(cs);
        out.push(ChunkInfo {
            offset: off,
            length: len,
            sha256: None,
        });
        off += len;
    }
    out
}

pub fn sha256_hex(data: &[u8]) -> String {
    use sha2::{Digest, Sha256};
    let mut h = Sha256::new();
    h.update(data);
    hex_encode(&h.finalize())
}

fn hex_encode(bytes: &[u8]) -> String {
    let mut s = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        s.push_str(&format!("{b:02x}"));
    }
    s
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lock_exclusive_blocks() {
        let s = LockStore::new();
        s.acquire("gpu:0", "gpu", "a", None, LockMode::Exclusive, None, None, 30_000)
            .unwrap();
        assert!(s
            .acquire("gpu:0", "gpu", "b", None, LockMode::Exclusive, None, None, 30_000)
            .is_err());
    }

    #[test]
    fn lock_shared_ok_exclusive_after_shared_blocked() {
        let s = LockStore::new();
        s.acquire("f", "file", "a", None, LockMode::Shared, None, None, 30_000).unwrap();
        s.acquire("f", "file", "b", None, LockMode::Shared, None, None, 30_000).unwrap();
        assert!(s.acquire("f", "file", "c", None, LockMode::Exclusive, None, None, 30_000).is_err());
        assert_eq!(s.list(Some("f")).len(), 2);
    }

    #[test]
    fn lock_reentrant_and_release() {
        let s = LockStore::new();
        s.acquire("r", "other", "n", Some("t".into()), LockMode::Exclusive, None, None, 30_000).unwrap();
        s.acquire("r", "other", "n", Some("t".into()), LockMode::Exclusive, None, None, 30_000).unwrap();
        assert_eq!(s.list(Some("r")).len(), 1);
        let id = s.list(Some("r"))[0].lock_id.clone();
        assert!(s.release(&id));
        assert!(s.list(Some("r")).is_empty());
    }

    #[test]
    fn chunks_aligned() {
        let c = plan_chunks(10, 4);
        assert_eq!(c.len(), 3);
        assert_eq!((c[0].offset, c[0].length), (0, 4));
        assert_eq!((c[2].offset, c[2].length), (8, 2));
        assert!(plan_chunks(0, 4).is_empty());
    }

    #[test]
    fn sha256_known() {
        assert_eq!(sha256_hex(b""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
    }
}
/// Path sandbox: resolve inside share root, collapse `..`, forbid escape.
pub fn resolve_in_share(shares: &[(String, PathBuf)], root: &str, rel: &str) -> Option<PathBuf> {
    let base = shares.iter().find(|(n, _)| n == root).map(|(_, p)| p)?.canonicalize().ok()?;
    let mut out = base.clone();
    for comp in Path::new(rel).components() {
        match comp {
            Component::Normal(c) => out.push(c),
            Component::CurDir => {}
            Component::ParentDir => { out.pop(); }
            _ => return None,
        }
    }
    if !out.starts_with(&base) { return None; }
    Some(out)
}
