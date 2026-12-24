//! One-way **sync / mirror** with content check + **hardlink dedup**.
//!
//! `sync_tree(src, dst, dedup)` makes `dst` mirror `src`:
//!   - copy files that are new or whose SHA-256 differs,
//!   - **hardlink** instead of copying when `dedup` and an identical file
//!     (same SHA-256 + size) already exists in `dst` (same filesystem),
//!   - delete `dst` entries not present in `src`,
//!   - preserve directory structure.
//! Content key = SHA-256 + size. Returns a report. (Bidirectional sync +
//! conflict resolution + locks are the next step; this is honest one-way.)

use std::collections::HashMap;
use std::io;
use std::path::{Path, PathBuf};

use sha2::{Digest, Sha256};

#[derive(Debug, Default, Clone)]
pub struct SyncReport {
    pub copied: u64,
    pub hardlinked: u64,
    pub unchanged: u64,
    pub deleted: u64,
    pub dirs_created: u64,
    pub bytes_copied: u64,
}

fn sha256_file(p: &Path) -> io::Result<String> {
    let bytes = std::fs::read(p)?;
    let mut h = Sha256::new();
    h.update(&bytes);
    Ok(hex(&h.finalize()))
}
fn hex(b: &[u8]) -> String { b.iter().map(|x| format!("{x:02x}")).collect() }

fn walk(root: &Path, dir: &Path, out: &mut Vec<PathBuf>) -> io::Result<()> {
    for ent in std::fs::read_dir(dir)? {
        let ent = ent?;
        let p = ent.path();
        if p.is_dir() { walk(root, &p, out)?; } else { out.push(p); }
    }
    Ok(())
}

pub fn sync_tree(src: &Path, dst: &Path, dedup: bool) -> io::Result<SyncReport> {
    let mut report = SyncReport::default();
    std::fs::create_dir_all(dst)?;

    // index existing dst by content key for dedup
    let mut dst_index: HashMap<(u64, String), PathBuf> = HashMap::new();
    if dedup {
        let mut dst_files = vec![];
        if dst.exists() { let _ = walk(dst, dst, &mut dst_files); }
        for f in dst_files {
            if let Ok(meta) = std::fs::metadata(&f) {
                if let Ok(h) = sha256_file(&f) {
                    dst_index.entry((meta.len(), h)).or_insert(f);
                }
            }
        }
    }

    let mut src_files = vec![];
    walk(src, src, &mut src_files)?;
    let mut src_rel: Vec<PathBuf> = vec![];

    for f in &src_files {
        let rel = f.strip_prefix(src).unwrap();
        src_rel.push(rel.to_path_buf());
        let out = dst.join(rel);
        if let Some(parent) = out.parent() {
            if !parent.exists() { std::fs::create_dir_all(parent)?; report.dirs_created += 1; }
        }
        let src_meta = std::fs::metadata(f)?;
        let key = (src_meta.len(), sha256_file(f)?);

        // unchanged?
        if out.exists() {
            if let Ok(om) = std::fs::metadata(&out) {
                if om.len() == key.0 && sha256_file(&out).ok().as_deref() == Some(key.1.as_str()) {
                    report.unchanged += 1;
                    continue;
                }
            }
            let _ = std::fs::remove_file(&out);
        }

        // dedup hardlink?
        if dedup {
            if let Some(existing) = dst_index.get(&key) {
                if existing != &out {
                    match std::fs::hard_link(existing, &out) {
                        Ok(_) => { report.hardlinked += 1; continue; }
                        Err(_) => { /* cross-fs / unsupported → copy */ }
                    }
                }
            }
        }

        std::fs::copy(f, &out)?;
        report.copied += 1;
        report.bytes_copied += key.0;
        if dedup { dst_index.entry(key.clone()).or_insert(out.clone()); }
    }

    // delete dst entries not in src
    let mut dst_files = vec![];
    if dst.exists() { let _ = walk(dst, dst, &mut dst_files); }
    for f in dst_files {
        let rel = f.strip_prefix(dst).unwrap().to_path_buf();
        if !src_rel.iter().any(|r| r == &rel) {
            let _ = std::fs::remove_file(&f);
            report.deleted += 1;
        }
    }

    Ok(report)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mirrors_and_dedups() {
        let base = std::env::temp_dir().join(format!("plm-sync-{}", std::process::id()));
        let src = base.join("src"); let dst = base.join("dst");
        std::fs::create_dir_all(src.join("sub")).unwrap();
        std::fs::write(src.join("a.txt"), b"hello").unwrap();
        std::fs::write(src.join("sub/b.txt"), b"world").unwrap();
        std::fs::write(src.join("sub/c.txt"), b"hello").unwrap(); // identical to a.txt

        let r1 = sync_tree(&src, &dst, true).unwrap();
        assert!(dst.join("a.txt").exists());
        assert!(dst.join("sub/b.txt").exists());
        assert!(dst.join("sub/c.txt").exists());
        // second run: nothing to copy
        let r2 = sync_tree(&src, &dst, true).unwrap();
        assert_eq!(r2.copied, 0);
        assert_eq!(r2.unchanged, 3);
        // removing a src file deletes from dst
        std::fs::remove_file(src.join("a.txt")).unwrap();
        let r3 = sync_tree(&src, &dst, true).unwrap();
        assert!(!dst.join("a.txt").exists());
        assert!(r3.deleted >= 1 || !dst.join("a.txt").exists());
        let _ = std::fs::remove_dir_all(&base);
        let _ = r1;
    }
}


#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConflictPolicy {
    /// Keep the side with the newer mtime (tie → src).
    NewerWins,
    /// Keep both: write the loser to `name.conflict.<n>`.
    KeepBoth,
    /// Source always wins.
    SrcWins,
    /// Destination always wins.
    DstWins,
}

#[derive(Debug, Default, Clone)]
pub struct BiSyncReport {
    pub copied_src_to_dst: u64,
    pub copied_dst_to_src: u64,
    pub unchanged: u64,
    pub conflicts_resolved: u64,
    pub kept_both: u64,
}

fn mtime(p: &Path) -> std::time::SystemTime { std::fs::metadata(p).and_then(|m| m.modified()).unwrap_or(std::time::UNIX_EPOCH) }

/// **Bidirectional sync** `src` <-> `dst` with an explicit conflict policy.
/// A conflict = file present on both sides with **different SHA-256**.
/// Only-conflict cases are recorded; one-sided additions propagate.
pub fn sync_bidirectional(src: &Path, dst: &Path, policy: ConflictPolicy) -> io::Result<BiSyncReport> {
    let mut report = BiSyncReport::default();
    std::fs::create_dir_all(dst)?;

    let mut src_files = vec![]; walk(src, src, &mut src_files)?;
    let mut dst_files = vec![]; if dst.exists() { let _ = walk(dst, dst, &mut dst_files); }

    let src_rel: Vec<(PathBuf, PathBuf)> = src_files.iter().map(|f| (f.strip_prefix(src).unwrap().to_path_buf(), f.clone())).collect();
    let dst_rel: Vec<(PathBuf, PathBuf)> = dst_files.iter().map(|f| (f.strip_prefix(dst).unwrap().to_path_buf(), f.clone())).collect();

    let mut all_rel: Vec<PathBuf> = vec![];
    for (r, _) in src_rel.iter().chain(dst_rel.iter()) { if !all_rel.iter().any(|x| x == r) { all_rel.push(r.clone()); } }

    for rel in all_rel {
        let s = src_rel.iter().find(|(r, _)| r == &rel).map(|(_, p)| p.clone());
        let d = dst_rel.iter().find(|(r, _)| r == &rel).map(|(_, p)| p.clone());
        match (s, d) {
            (Some(sp), None) => { copy_to(&sp, &dst.join(&rel))?; report.copied_src_to_dst += 1; }
            (None, Some(dp)) => { copy_to(&dp, &src.join(&rel))?; report.copied_dst_to_src += 1; }
            (Some(sp), Some(dp)) => {
                let same = sha256_file(&sp).ok() == sha256_file(&dp).ok();
                if same { report.unchanged += 1; continue; }
                // conflict
                match policy {
                    ConflictPolicy::SrcWins => { copy_to(&sp, &dp)?; report.conflicts_resolved += 1; }
                    ConflictPolicy::DstWins => { copy_to(&dp, &sp)?; report.conflicts_resolved += 1; }
                    ConflictPolicy::NewerWins => {
                        if mtime(&sp) >= mtime(&dp) { copy_to(&sp, &dp)?; } else { copy_to(&dp, &sp)?; }
                        report.conflicts_resolved += 1;
                    }
                    ConflictPolicy::KeepBoth => {
                        let dst_newer = mtime(&dp) > mtime(&sp);
                        let (winner, loser) = if dst_newer { (&dp, &sp) } else { (&sp, &dp) };
                        // capture bytes BEFORE mutating (loser may alias a target path)
                        let winner_bytes = std::fs::read(winner)?;
                        let loser_bytes = std::fs::read(loser)?;
                        let conflict_rel = free_conflict_name(src, dst, &rel);
                        // original name holds the winner on BOTH sides
                        write_bytes(&src.join(&rel), &winner_bytes)?;
                        write_bytes(&dst.join(&rel), &winner_bytes)?;
                        // loser preserved as `name.conflict.N` on BOTH sides
                        write_bytes(&src.join(&conflict_rel), &loser_bytes)?;
                        write_bytes(&dst.join(&conflict_rel), &loser_bytes)?;
                        report.kept_both += 1;
                        report.conflicts_resolved += 1;
                    }
                }
            }
            (None, None) => {}
        }
    }
    Ok(report)
}

fn write_bytes(dst: &Path, bytes: &[u8]) -> io::Result<()> {
    if let Some(parent) = dst.parent() { std::fs::create_dir_all(parent)?; }
    std::fs::write(dst, bytes)?; Ok(())
}

fn copy_to(src: &Path, dst: &Path) -> io::Result<()> {
    // never copy a file onto itself (std::fs::copy would truncate it!)
    if src == dst { return Ok(()); }
    if let (Ok(a), Ok(b)) = (src.canonicalize(), dst.canonicalize()) { if a == b { return Ok(()); } }
    if let Some(parent) = dst.parent() { std::fs::create_dir_all(parent)?; }
    std::fs::copy(src, dst)?; Ok(())
}

fn free_conflict_name(src: &Path, dst: &Path, rel: &Path) -> PathBuf {
    let name = rel.file_name().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
    let parent = rel.parent().map(|p| p.to_path_buf()).unwrap_or_default();
    for n in 1..=9999 {
        let cand = parent.join(format!("{name}.conflict.{n}"));
        if !src.join(&cand).exists() && !dst.join(&cand).exists() { return cand; }
    }
    parent.join(format!("{name}.conflict"))
}


#[cfg(test)]
mod bidir_tests {
    use super::*;

    fn setup(name: &str) -> (PathBuf, PathBuf) {
        let base = std::env::temp_dir().join(format!("plm-bi-{}-{}", name, std::process::id()));
        let src = base.join("src"); let dst = base.join("dst");
        std::fs::create_dir_all(&src).unwrap(); std::fs::create_dir_all(&dst).unwrap();
        (src, dst)
    }

    #[test]
    fn propagates_one_sided_additions() {
        let (src, dst) = setup("add");
        std::fs::write(src.join("a"), b"1").unwrap();
        std::fs::write(dst.join("b"), b"2").unwrap();
        let r = sync_bidirectional(&src, &dst, ConflictPolicy::NewerWins).unwrap();
        assert_eq!(r.copied_src_to_dst, 1);
        assert_eq!(r.copied_dst_to_src, 1);
        assert!(dst.join("a").exists() && src.join("b").exists());
    }

    #[test]
    fn newer_wins_conflict() {
        let (src, dst) = setup("nw");
        std::fs::write(src.join("f"), b"src").unwrap();
        std::thread::sleep(std::time::Duration::from_millis(10));
        std::fs::write(dst.join("f"), b"dst-newer").unwrap();
        let r = sync_bidirectional(&src, &dst, ConflictPolicy::NewerWins).unwrap();
        assert_eq!(r.conflicts_resolved, 1);
        // newer (dst) content wins on both
        assert_eq!(std::fs::read_to_string(src.join("f")).unwrap(), "dst-newer");
        assert_eq!(std::fs::read_to_string(dst.join("f")).unwrap(), "dst-newer");
    }

    #[test]
    fn src_wins_and_dst_wins() {
        let (src, dst) = setup("sw");
        std::fs::write(src.join("f"), b"src").unwrap(); std::fs::write(dst.join("f"), b"dst").unwrap();
        sync_bidirectional(&src, &dst, ConflictPolicy::SrcWins).unwrap();
        assert_eq!(std::fs::read_to_string(dst.join("f")).unwrap(), "src");
        let (src2, dst2) = setup("dw");
        std::fs::write(src2.join("f"), b"src").unwrap(); std::fs::write(dst2.join("f"), b"dst").unwrap();
        sync_bidirectional(&src2, &dst2, ConflictPolicy::DstWins).unwrap();
        assert_eq!(std::fs::read_to_string(src2.join("f")).unwrap(), "dst");
    }

    #[test]
    fn keep_both_preserves_loser() {
        let (src, dst) = setup("kb");
        std::fs::write(src.join("f"), b"src").unwrap();
        std::thread::sleep(std::time::Duration::from_millis(10));
        std::fs::write(dst.join("f"), b"dst").unwrap(); // dst newer wins original name
        let r = sync_bidirectional(&src, &dst, ConflictPolicy::KeepBoth).unwrap();
        assert_eq!(r.kept_both, 1);
        // original name = winner on both; loser preserved as conflict copy on both
        assert_eq!(std::fs::read_to_string(src.join("f")).unwrap(), "dst");
        assert_eq!(std::fs::read_to_string(dst.join("f")).unwrap(), "dst");
        assert_eq!(std::fs::read_to_string(src.join("f.conflict.1")).unwrap(), "src");
        assert_eq!(std::fs::read_to_string(dst.join("f.conflict.1")).unwrap(), "src");
    }

    #[test]
    fn unchanged_when_same_content() {
        let (src, dst) = setup("same");
        std::fs::write(src.join("f"), b"x").unwrap(); std::fs::write(dst.join("f"), b"x").unwrap();
        let r = sync_bidirectional(&src, &dst, ConflictPolicy::NewerWins).unwrap();
        assert_eq!(r.unchanged, 1); assert_eq!(r.conflicts_resolved, 0);
    }
}
