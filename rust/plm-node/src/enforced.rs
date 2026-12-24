//! **OS-enforced lock layer** on top of the advisory [`crate::LockStore`].
//!
//! Two mechanisms, honestly scoped:
//!  1. **`flock`** (Unix `LOCK_EX`/`LOCK_SH`, non-blocking + blocking): real
//!     kernel mutual exclusion between *separate open file descriptions*,
//!     including separate processes. RAII [`FileLock`] releases on drop.
//!  2. **Lease reaper**: [`crate::LockStore::reap_expired`] +
//!     [`start_reaper`] drop expired advisory leases periodically.
//!
//! Note: `flock` enforces against processes that take it; it does not stop a
//! process that never calls it. Advisory `LockStore` leases + `flock` + reaper
//! = cooperative app locking with OS backing where it matters (files).

#![cfg(unix)]

use std::io;
use std::os::fd::AsRawFd;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use crate::LockStore;

pub const LOCK_SH: i32 = 1;
pub const LOCK_EX: i32 = 2;
pub const LOCK_NB: i32 = 4;
pub const LOCK_UN: i32 = 8;

/// RAII `flock`. Unlocks on drop.
pub struct FileLock {
    file: std::fs::File,
    locked: bool,
}

fn flock(fd: i32, op: i32) -> io::Result<()> {
    let rc = unsafe { libc::flock(fd, op) };
    if rc == 0 { Ok(()) } else { Err(io::Error::last_os_error()) }
}

impl FileLock {
    fn open_lock_file(path: &Path) -> io::Result<std::fs::File> {
        if let Some(parent) = path.parent() { let _ = std::fs::create_dir_all(parent); }
        std::fs::OpenOptions::new().read(true).write(true).create(true).open(path)
    }

    /// Non-blocking exclusive `flock`. `Err(WouldBlock)` if already locked.
    pub fn try_lock_exclusive(path: &Path) -> io::Result<FileLock> {
        let file = Self::open_lock_file(path)?;
        flock(file.as_raw_fd(), LOCK_EX | LOCK_NB)?;
        Ok(FileLock { file, locked: true })
    }

    /// Non-blocking shared `flock`. Multiple shared holders allowed; exclusive blocked.
    pub fn try_lock_shared(path: &Path) -> io::Result<FileLock> {
        let file = Self::open_lock_file(path)?;
        flock(file.as_raw_fd(), LOCK_SH | LOCK_NB)?;
        Ok(FileLock { file, locked: true })
    }

    /// Blocking exclusive `flock`.
    pub fn lock_exclusive(path: &Path) -> io::Result<FileLock> {
        let file = Self::open_lock_file(path)?;
        flock(file.as_raw_fd(), LOCK_EX)?;
        Ok(FileLock { file, locked: true })
    }

    /// Blocking shared `flock`.
    pub fn lock_shared(path: &Path) -> io::Result<FileLock> {
        let file = Self::open_lock_file(path)?;
        flock(file.as_raw_fd(), LOCK_SH)?;
        Ok(FileLock { file, locked: true })
    }

    /// Explicit unlock (also happens on drop).
    pub fn unlock(&mut self) -> io::Result<()> {
        if self.locked {
            flock(self.file.as_raw_fd(), LOCK_UN)?;
            self.locked = false;
        }
        Ok(())
    }
}

impl Drop for FileLock {
    fn drop(&mut self) { let _ = self.unlock(); }
}

/// Spawn a **lease reaper** task that sweeps expired advisory locks every `interval`.
pub fn start_reaper(store: Arc<LockStore>, interval: Duration) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let mut tick = tokio::time::interval(interval);
        loop {
            tick.tick().await;
            store.reap_expired();
        }
    })
}

/// Sanitize a resource string into a safe lock-file name.
pub fn resource_to_lockfile(lock_dir: &Path, resource: &str) -> std::path::PathBuf {
    let safe: String = resource.chars().map(|c| if c.is_ascii_alphanumeric() || c == '.' || c == '-' { c } else { '_' }).collect();
    lock_dir.join(format!("{safe}.lock"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(name: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!("plm-flock-{}-{}", name, std::process::id()));
        d
    }

    #[test]
    fn exclusive_blocks_second_holder_then_releases() {
        let p = tmp("excl");
        let a = FileLock::try_lock_exclusive(&p).unwrap();
        // second separate open → blocked
        assert!(FileLock::try_lock_exclusive(&p).is_err());
        drop(a);
        // after release, can lock again
        let _b = FileLock::try_lock_exclusive(&p).unwrap();
    }

    #[test]
    fn shared_allows_multiple_but_blocks_exclusive() {
        let p = tmp("sh");
        let s1 = FileLock::try_lock_shared(&p).unwrap();
        let s2 = FileLock::try_lock_shared(&p).unwrap(); // shared+shared ok
        assert!(FileLock::try_lock_exclusive(&p).is_err()); // exclusive blocked
        drop(s1); drop(s2);
        let _e = FileLock::try_lock_exclusive(&p).unwrap();
    }

    #[test]
    fn resource_to_lockfile_sanitizes() {
        let p = resource_to_lockfile(Path::new("/tmp/locks"), "file:/share/steam app");
        assert!(p.to_string_lossy().starts_with("/tmp/locks/file__share_steam_app.lock"));
    }

    #[tokio::test]
    async fn reaper_sweeps_expired_advisory() {
        let store = Arc::new(LockStore::new());
        // acquire with 1ms ttl
        store.acquire("r", "other", "n", None, crate::LockMode::Exclusive, None, None, 1).unwrap();
        assert_eq!(store.list(None).len(), 1);
        tokio::time::sleep(Duration::from_millis(20)).await;
        let swept = store.reap_expired();
        assert!(swept >= 1);
        assert_eq!(store.list(None).len(), 0);
    }
}
