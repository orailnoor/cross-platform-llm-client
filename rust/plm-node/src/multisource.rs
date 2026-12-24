//! Native Rust **multi-source parallel chunked download**.
//!
//! Mirrors the Dart `MultiSourceDownloader`: split a file into aligned
//! chunks; fetch each chunk from one of several identical sources; cap
//! per-source concurrency; retry a failed chunk on a *different* source;
//! verify whole-file SHA-256 at the end; assemble atomically.
//!
//! Sources: local `file://`, `http(s)://` (Range). Same content key
//! (SHA-256 + size) as the rest of `plm-node`.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use sha2::{Digest, Sha256};
use tokio::io::AsyncWriteExt;
use tokio::sync::{Mutex, Semaphore};
use tokio::task::JoinSet;


pub const DEFAULT_CHUNK_SIZE: u64 = 4 * 1024 * 1024;

#[derive(Clone, Debug)]
pub enum Source {
    Local(PathBuf),
    Http(String),
}

impl Source {
    fn id(&self) -> String {
        match self {
            Source::Local(p) => format!("file://{}", p.display()),
            Source::Http(u) => u.clone(),
        }
    }
}

#[derive(Debug)]
pub enum MultiSourceError {
    NoSources,
    SizeMismatch { source: String, got: u64, want: u64 },
    ChunkFailed { index: u64, attempts: u32, last: String },
    Sha256Mismatch { got: String, want: String },
    Io(std::io::Error),
    Http(String),
}

impl std::fmt::Display for MultiSourceError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{self:?}")
    }
}
impl std::error::Error for MultiSourceError {}
impl From<std::io::Error> for MultiSourceError {
    fn from(e: std::io::Error) -> Self {
        MultiSourceError::Io(e)
    }
}

async fn source_size(src: &Source, client: &reqwest::Client) -> Result<u64, MultiSourceError> {
    match src {
        Source::Local(p) => Ok(std::fs::metadata(p)?.len()),
        Source::Http(u) => {
            // HEAD then Content-Length; fall back to full GET length.
            if let Ok(resp) = client.head(u).send().await {
                if let Some(len) = resp.content_length() {
                    return Ok(len);
                }
            }
            let resp = client.get(u).send().await.map_err(|e| MultiSourceError::Http(e.to_string()))?;
            Ok(resp.content_length().unwrap_or(0))
        }
    }
}

async fn read_chunk(
    src: &Source,
    offset: u64,
    length: u64,
    client: &reqwest::Client,
) -> Result<Vec<u8>, MultiSourceError> {
    match src {
        Source::Local(p) => {
            use std::io::{Read, Seek, SeekFrom};
            let mut f = std::fs::File::open(p)?;
            f.seek(SeekFrom::Start(offset))?;
            let mut buf = vec![0u8; length as usize];
            let n = f.read(&mut buf)?;
            if n as u64 != length {
                return Err(MultiSourceError::Http(format!("short read {n}!={length}")));
            }
            Ok(buf)
        }
        Source::Http(u) => {
            let end = offset + length - 1;
            let resp = client
                .get(u)
                .header(reqwest::header::RANGE, format!("bytes={offset}-{end}"))
                .send()
                .await
                .map_err(|e| MultiSourceError::Http(e.to_string()))?;
            let status = resp.status();
            let body = resp.bytes().await.map_err(|e| MultiSourceError::Http(e.to_string()))?;
            if status == reqwest::StatusCode::PARTIAL_CONTENT {
                if body.len() as u64 != length {
                    return Err(MultiSourceError::Http(format!("range short {}!={length}", body.len())));
                }
                Ok(body.to_vec())
            } else if status.is_success() {
                // server ignored Range → slice
                if (body.len() as u64) < offset + length {
                    return Err(MultiSourceError::Http("full body too short".into()));
                }
                Ok(body[offset as usize..(offset + length) as usize].to_vec())
            } else {
                Err(MultiSourceError::Http(format!("HTTP {status}")))
            }
        }
    }
}

/// Download `total_size` bytes from `sources` (all identical content) into `target`.
/// Returns whole-file SHA-256 hex.
pub async fn download(
    sources: Vec<Source>,
    total_size: u64,
    target: &Path,
    chunk_size: u64,
    expected_sha256: Option<&str>,
    max_attempts_per_chunk: u32,
    per_source_concurrency: usize,
) -> Result<String, MultiSourceError> {
    if sources.is_empty() {
        return Err(MultiSourceError::NoSources);
    }
    let chunk_size = if chunk_size == 0 { DEFAULT_CHUNK_SIZE } else { chunk_size };
    let n_chunks = total_size.div_ceil(chunk_size);

    let client = reqwest::Client::new();

    // honesty: all sources same total size
    for s in &sources {
        let sz = source_size(s, &client).await?;
        if sz != total_size {
            return Err(MultiSourceError::SizeMismatch { source: s.id(), got: sz, want: total_size });
        }
    }

    let tmp = target.with_extension("part");
    {
        let mut f = tokio::fs::File::create(&tmp).await?;
        f.set_len(total_size).await?;
        f.flush().await?;
    }
    let out = Arc::new(Mutex::new(tokio::fs::OpenOptions::new().write(true).open(&tmp).await?));
    let sources = Arc::new(sources);
    let n_sources = sources.len();
    let sems: Arc<Vec<Arc<Semaphore>>> =
        Arc::new(sources.iter().map(|_| Arc::new(Semaphore::new(per_source_concurrency.max(1)))).collect());
    let max_attempts = max_attempts_per_chunk.max(1);

    // one task per chunk; per-source concurrency + retry-on-another-source inside
    let mut set: JoinSet<Result<(), MultiSourceError>> = JoinSet::new();
    for index in 0..n_chunks {
        let sources = sources.clone();
        let sems = sems.clone();
        let out = out.clone();
        let client = client.clone();
        let offset = index * chunk_size;
        let length = chunk_size.min(total_size - offset);

        set.spawn(async move {
            let mut attempt: u32 = 0;
            let mut src_pos = (index as usize) % n_sources;
            loop {
                // prefer a source with a free permit
                let mut chosen = src_pos;
                for off in 0..n_sources {
                    let cand = (src_pos + off) % n_sources;
                    if sems[cand].available_permits() > 0 {
                        chosen = cand;
                        break;
                    }
                }
                let permit = match sems[chosen].clone().acquire_owned().await {
                    Ok(p) => p,
                    Err(_) => return Err(MultiSourceError::Http("semaphore closed".into())),
                };
                let src = sources[chosen].clone();
                let r = read_chunk(&src, offset, length, &client).await;
                drop(permit);
                match r {
                    Ok(data) => {
                        let mut guard = out.lock().await;
                        use tokio::io::AsyncSeekExt;
                        let _ = guard.seek(std::io::SeekFrom::Start(offset)).await;
                        guard.write_all(&data).await.map_err(MultiSourceError::Io)?;
                        return Ok(());
                    }
                    Err(e) => {
                        attempt += 1;
                        src_pos = (chosen + 1) % n_sources; // try a different source
                        if attempt >= max_attempts {
                            return Err(MultiSourceError::ChunkFailed { index, attempts: attempt, last: e.to_string() });
                        }
                    }
                }
            }
        });
    }

    while let Some(joined) = set.join_next().await {
        match joined {
            Ok(Ok(())) => {}
            Ok(Err(e)) => {
                let _ = tokio::fs::remove_file(&tmp).await;
                return Err(e);
            }
            Err(e) => {
                let _ = tokio::fs::remove_file(&tmp).await;
                return Err(MultiSourceError::Http(format!("task join: {e}")));
            }
        }
    }

    { let mut guard = out.lock().await; let _ = guard.flush().await; }
    drop(out);

    // verify whole-file SHA-256 (one read pass)
    let bytes = tokio::fs::read(&tmp).await?;
    let mut h = Sha256::new();
    h.update(&bytes);
    let actual = hex(&h.finalize());
    if let Some(want) = expected_sha256 {
        if actual.to_lowercase() != want.to_lowercase() {
            let _ = tokio::fs::remove_file(&tmp).await;
            return Err(MultiSourceError::Sha256Mismatch { got: actual, want: want.to_string() });
        }
    }

    if tokio::fs::metadata(target).await.is_ok() { let _ = tokio::fs::remove_file(target).await; }
    tokio::fs::rename(&tmp, target).await?;
    Ok(actual)
}

fn hex(bytes: &[u8]) -> String {
    let mut s = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        s.push_str(&format!("{b:02x}"));
    }
    s
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn multi_source_two_local_copies() {
        let dir = std::env::temp_dir().join(format!("plm-ms-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let data: Vec<u8> = (0..200_000u32).map(|i| (i % 251) as u8).collect();
        let a = dir.join("a.bin");
        let b = dir.join("b.bin");
        std::fs::write(&a, &data).unwrap();
        std::fs::write(&b, &data).unwrap();
        let target = dir.join("out.bin");

        // expected sha256
        let mut h = Sha256::new();
        h.update(&data);
        let expect = hex(&h.finalize());

        let got = download(
            vec![Source::Local(a), Source::Local(b)],
            data.len() as u64,
            &target,
            32768,
            Some(&expect),
            3,
            2,
        )
        .await
        .unwrap();

        assert_eq!(got, expect);
        assert_eq!(std::fs::read(&target).unwrap(), data);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn rejects_size_mismatch() {
        let dir = std::env::temp_dir().join(format!("plm-ms2-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let a = dir.join("a"); let b = dir.join("b");
        std::fs::write(&a, b"hello").unwrap();
        std::fs::write(&b, b"hell").unwrap();
        let r = download(vec![Source::Local(a), Source::Local(b)], 5, &dir.join("o"), 2, None, 1, 1).await;
        assert!(matches!(r, Err(MultiSourceError::SizeMismatch { .. })));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
