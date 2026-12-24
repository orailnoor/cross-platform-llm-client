//! Minimal **read-only FUSE** filesystem exposing a share root.
//! `plm-node mount <share-root> <mountpoint>`. Requires `fusermount3` and
//! `/dev/fuse`. Lazily maps paths to inodes. (WebDAV is the writable path.)

#![cfg(unix)]

use std::collections::HashMap;
use std::ffi::OsStr;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, UNIX_EPOCH};

use fuser::{FileAttr, FileType, Filesystem, MountOption, ReplyAttr, ReplyCreate, ReplyData, ReplyDirectory, ReplyEmpty, ReplyEntry, ReplyWrite, Request, TimeOrNow};

const TTL: Duration = Duration::from_secs(1);

pub struct PlmFuse {
    root: PathBuf,
    inner: Mutex<Inner>,
    writable: bool,
}

struct Inner {
    ino_to_path: HashMap<u64, PathBuf>,
    path_to_ino: HashMap<PathBuf, u64>,
    next_ino: u64,
}

impl PlmFuse {
    pub fn new(root: PathBuf) -> Self {
        let root = root.canonicalize().unwrap_or(root);
        let mut ino_to_path = HashMap::new();
        let mut path_to_ino = HashMap::new();
        ino_to_path.insert(1, root.clone());
        path_to_ino.insert(root.clone(), 1);
        Self { root, inner: Mutex::new(Inner { ino_to_path, path_to_ino, next_ino: 2 }), writable: false }
    }

    pub fn new_writable(root: PathBuf) -> Self { let mut s = Self::new(root); s.writable = true; s }

    fn under_root(&self, p: &Path) -> bool { p.starts_with(&self.root) }


    fn path_of(&self, ino: u64) -> Option<PathBuf> {
        self.inner.lock().unwrap().ino_to_path.get(&ino).cloned()
    }

    fn ino_of(&self, path: &Path) -> u64 {
        let mut g = self.inner.lock().unwrap();
        if let Some(i) = g.path_to_ino.get(path) { return *i; }
        let ino = g.next_ino;
        g.next_ino += 1;
        g.ino_to_path.insert(ino, path.to_path_buf());
        g.path_to_ino.insert(path.to_path_buf(), ino);
        ino
    }
}

fn attr_for(path: &Path, ino: u64) -> Option<FileAttr> {
    let m = std::fs::metadata(path).ok()?;
    let kind = if m.is_dir() { FileType::Directory } else if m.file_type().is_symlink() { FileType::Symlink } else { FileType::RegularFile };
    let atime = m.atime().max(0) as u64;
    let mtime = m.mtime().max(0) as u64;
    let ctime = m.ctime().max(0) as u64;
    Some(FileAttr {
        ino,
        size: m.len(),
        blocks: m.blocks(),
        atime: UNIX_EPOCH + Duration::from_secs(atime),
        mtime: UNIX_EPOCH + Duration::from_secs(mtime),
        ctime: UNIX_EPOCH + Duration::from_secs(ctime),
        crtime: UNIX_EPOCH + Duration::from_secs(ctime),
        kind,
        perm: (m.mode() & 0o777) as u16,
        nlink: m.nlink() as u32,
        uid: m.uid(),
        gid: m.gid(),
        rdev: 0,
        blksize: 4096,
        flags: 0,
    })
}

impl Filesystem for PlmFuse {
    fn lookup(&mut self, _req: &Request, parent: u64, name: &OsStr, reply: ReplyEntry) {
        let Some(parent_path) = self.path_of(parent) else { reply.error(libc::ENOENT); return; };
        let child = parent_path.join(name);
        // sandbox
        if !child.starts_with(&self.root) { reply.error(libc::EACCES); return; }
        if !child.exists() { reply.error(libc::ENOENT); return; }
        let ino = self.ino_of(&child);
        match attr_for(&child, ino) {
            Some(a) => reply.entry(&TTL, &a, 0),
            None => reply.error(libc::ENOENT),
        }
    }

    fn getattr(&mut self, _req: &Request, ino: u64, _fh: Option<u64>, reply: ReplyAttr) {
        let Some(p) = self.path_of(ino) else { reply.error(libc::ENOENT); return; };
        match attr_for(&p, ino) { Some(a) => reply.attr(&TTL, &a), None => reply.error(libc::ENOENT) }
    }

    fn read(&mut self, _req: &Request, ino: u64, _fh: u64, offset: i64, size: u32, _flags: i32, _lock_owner: Option<u64>, reply: ReplyData) {
        let Some(p) = self.path_of(ino) else { reply.error(libc::ENOENT); return; };
        match std::fs::read(&p) {
            Ok(bytes) => {
                let off = (offset.max(0) as usize).min(bytes.len());
                let end = (off + size as usize).min(bytes.len());
                reply.data(&bytes[off..end]);
            }
            Err(_) => reply.error(libc::EIO),
        }
    }

    fn readdir(&mut self, _req: &Request, ino: u64, _fh: u64, offset: i64, mut reply: ReplyDirectory) {
        let Some(dir) = self.path_of(ino) else { reply.error(libc::ENOENT); return; };
        let mut entries: Vec<(u64, FileType, String)> = vec![
            (ino, FileType::Directory, ".".into()),
            (1, FileType::Directory, "..".into()),
        ];
        if let Ok(rd) = std::fs::read_dir(&dir) {
            for ent in rd.flatten() {
                let name = ent.file_name().to_string_lossy().to_string();
                let p = ent.path();
                let kind = ent.file_type().map(|t| if t.is_dir() { FileType::Directory } else { FileType::RegularFile }).unwrap_or(FileType::RegularFile);
                let child_ino = self.ino_of(&p);
                entries.push((child_ino, kind, name));
            }
        }
        for (i, (eino, kind, name)) in entries.into_iter().enumerate().skip(offset as usize) {
            // `name` is bytes-safe for ASCII; FUSE wants OsStr bytes
            if reply.add(eino, (i + 1) as i64, kind, OsStr::from_bytes(name.as_bytes())) { break; }
        }
        reply.ok();
    }

    // ── writable ops (gated by self.writable) ──────────────────────────

    fn setattr(&mut self, _req: &Request, ino: u64, mode: Option<u32>, _uid: Option<u32>, _gid: Option<u32>, size: Option<u64>, _atime: Option<TimeOrNow>, _mtime: Option<TimeOrNow>, _ctime: Option<std::time::SystemTime>, _fh: Option<u64>, _crtime: Option<std::time::SystemTime>, _chgtime: Option<std::time::SystemTime>, _bkuptime: Option<std::time::SystemTime>, _flags: Option<u32>, reply: ReplyAttr) {
        let Some(p) = self.path_of(ino) else { reply.error(libc::ENOENT); return; };
        if let Some(sz) = size {
            if self.guard_writable().is_err() { reply.error(libc::EROFS); return; }
            if let Ok(f) = std::fs::OpenOptions::new().write(true).create(true).open(&p) { let _ = f.set_len(sz); }
        }
        if let Some(m) = mode {
            if self.guard_writable().is_err() { reply.error(libc::EROFS); return; }
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&p, std::fs::Permissions::from_mode(m));
        }
        match attr_for(&p, ino) { Some(a) => reply.attr(&TTL, &a), None => reply.error(libc::ENOENT) }
    }

    fn create(&mut self, _req: &Request, parent: u64, name: &OsStr, _mode: u32, _umask: u32, _flags: i32, reply: ReplyCreate) {
        if self.guard_writable().is_err() { reply.error(libc::EROFS); return; }
        let Some(pp) = self.path_of(parent) else { reply.error(libc::ENOENT); return; };
        let child = pp.join(name);
        if !self.under_root(&child) { reply.error(libc::EACCES); return; }
        match std::fs::OpenOptions::new().write(true).create(true).truncate(true).open(&child) {
            Ok(_) => { let ino = self.ino_of(&child); if let Some(a) = attr_for(&child, ino) { reply.created(&TTL, &a, 0, 0, 0); } else { reply.error(libc::EIO); } }
            Err(_) => reply.error(libc::EIO),
        }
    }

    fn mknod(&mut self, _req: &Request, parent: u64, name: &OsStr, _mode: u32, _umask: u32, _rdev: u32, reply: ReplyEntry) {
        if self.guard_writable().is_err() { reply.error(libc::EROFS); return; }
        let Some(pp) = self.path_of(parent) else { reply.error(libc::ENOENT); return; };
        let child = pp.join(name);
        if !self.under_root(&child) { reply.error(libc::EACCES); return; }
        match std::fs::File::create(&child) {
            Ok(_) => { let ino = self.ino_of(&child); if let Some(a) = attr_for(&child, ino) { reply.entry(&TTL, &a, 0); } else { reply.error(libc::EIO); } }
            Err(_) => reply.error(libc::EIO),
        }
    }

    fn mkdir(&mut self, _req: &Request, parent: u64, name: &OsStr, _mode: u32, _umask: u32, reply: ReplyEntry) {
        if self.guard_writable().is_err() { reply.error(libc::EROFS); return; }
        let Some(pp) = self.path_of(parent) else { reply.error(libc::ENOENT); return; };
        let child = pp.join(name);
        if !self.under_root(&child) { reply.error(libc::EACCES); return; }
        match std::fs::create_dir(&child) {
            Ok(_) => { let ino = self.ino_of(&child); if let Some(a) = attr_for(&child, ino) { reply.entry(&TTL, &a, 0); } else { reply.error(libc::EIO); } }
            Err(_) => reply.error(libc::EEXIST),
        }
    }

    fn unlink(&mut self, _req: &Request, parent: u64, name: &OsStr, reply: ReplyEmpty) {
        if self.guard_writable().is_err() { reply.error(libc::EROFS); return; }
        let Some(pp) = self.path_of(parent) else { reply.error(libc::ENOENT); return; };
        match std::fs::remove_file(pp.join(name)) { Ok(_) => reply.ok(), Err(_) => reply.error(libc::ENOENT) }
    }

    fn rmdir(&mut self, _req: &Request, parent: u64, name: &OsStr, reply: ReplyEmpty) {
        if self.guard_writable().is_err() { reply.error(libc::EROFS); return; }
        let Some(pp) = self.path_of(parent) else { reply.error(libc::ENOENT); return; };
        match std::fs::remove_dir(pp.join(name)) { Ok(_) => reply.ok(), Err(_) => reply.error(libc::ENOTEMPTY) }
    }

    fn rename(&mut self, _req: &Request, parent: u64, name: &OsStr, newparent: u64, newname: &OsStr, _flags: u32, reply: ReplyEmpty) {
        if self.guard_writable().is_err() { reply.error(libc::EROFS); return; }
        let (Some(pp), Some(np)) = (self.path_of(parent), self.path_of(newparent)) else { reply.error(libc::ENOENT); return; };
        let from = pp.join(name); let to = np.join(newname);
        if !self.under_root(&to) { reply.error(libc::EACCES); return; }
        match std::fs::rename(&from, &to) {
            Ok(_) => {
                let mut g = self.inner.lock().unwrap();
                let ino = g.path_to_ino.remove(&from);
                if let Some(ino) = ino { g.ino_to_path.insert(ino, to.clone()); g.path_to_ino.insert(to, ino); }
                reply.ok();
            }
            Err(_) => reply.error(libc::EIO),
        }
    }

    fn write(&mut self, _req: &Request, ino: u64, _fh: u64, offset: i64, data: &[u8], _write_flags: u32, _flags: i32, _lock_owner: Option<u64>, reply: ReplyWrite) {
        if self.guard_writable().is_err() { reply.error(libc::EROFS); return; }
        let Some(p) = self.path_of(ino) else { reply.error(libc::ENOENT); return; };
        use std::io::{Seek, SeekFrom, Write};
        match std::fs::OpenOptions::new().write(true).open(&p) {
            Ok(mut f) => {
                let _ = f.seek(SeekFrom::Start(offset.max(0) as u64));
                match f.write_all(data) { Ok(_) => reply.written(data.len() as u32), Err(_) => reply.error(libc::EIO) }
            }
            Err(_) => reply.error(libc::EIO),
        }
    }

    fn flush(&mut self, _req: &Request, _ino: u64, _fh: u64, _lock_owner: u64, reply: ReplyEmpty) { reply.ok(); }
    fn fsync(&mut self, _req: &Request, _ino: u64, _fh: u64, _datasync: bool, reply: ReplyEmpty) { reply.ok(); }
    fn open(&mut self, _req: &Request, ino: u64, flags: i32, reply: fuser::ReplyOpen) {
        if self.writable && (flags & libc::O_TRUNC) != 0 {
            if let Some(p) = self.path_of(ino) { if let Ok(f) = std::fs::OpenOptions::new().write(true).open(&p) { let _ = f.set_len(0); } }
        }
        reply.opened(0, 0);
    }
}

pub fn mount_read_only(root: &Path, mountpoint: &Path) -> std::io::Result<()> {
    let fs = PlmFuse::new(root.to_path_buf());
    let opts = vec![MountOption::RO, MountOption::FSName("plm-node".into())];
    fuser::mount2(fs, mountpoint, &opts)
}


// ── Writable FUSE ────────────────────────────────────────────────────────
impl PlmFuse {
    fn guard_writable(&self) -> Result<(), i32> { if self.writable { Ok(()) } else { Err(libc::EROFS) } }
}

impl PlmFuse {
    // helper invoked from trait impls below (kept separate for clarity)
}

// Writable ops are implemented in a second `impl Filesystem`-style block via
// free functions called from the trait impl in `WritableFuse`.


pub fn mount_read_write(root: &Path, mountpoint: &Path) -> std::io::Result<()> {
    let fs = PlmFuse::new_writable(root.to_path_buf());
    let opts = vec![MountOption::FSName("plm-node".into())];
    fuser::mount2(fs, mountpoint, &opts)
}
