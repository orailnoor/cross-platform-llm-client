//! `plm-node` — standalone PrivateLM node server (Rust).
//!
//! Speaks the same `/v1` protocol as the in-app Dart mesh control plane, so
//! it can run on any PC **and on NAS systems** (no Flutter needed):
//!   GET  /v1/node                 identity + metrics
//!   GET  /v1/metrics              live system metrics
//!   GET  /v1/tasks                (placeholder; wire to inference later)
//!   GET  /v1/locks                list resource locks
//!   POST /v1/locks                acquire {resource,kind,mode,holderNodeId,...}
//!   DELETE /v1/locks/:id          release
//!   POST /v1/locks/:id/renew      renew TTL
//!   GET  /v1/storage/roots        exported shares
//!   GET  /v1/storage/read?root=&path=   file bytes **with HTTP Range**
//!   GET  /v1/storage/manifest?root=&path=   SHA-256 + per-chunk manifest
//!
//! Run: `plm-node --port 50061 --share name=/path --node-name pve`
//! NOTE: no auth yet — bind to a trusted LAN/Tailscale only. (See plan.)

use std::path::PathBuf;
use std::sync::Arc;

use axum::{
    body::Body,
    extract::{Path as AxumPath, Query, State},
    http::{header, HeaderMap, HeaderValue, StatusCode},
    response::{IntoResponse, Response},
    routing::{delete, get, post},
    Json, Router,
};
use serde::Deserialize;
use serde_json::json;
use sysinfo::System;

use plm_node::{resolve_in_share, sha256_hex, plan_chunks, FileManifest, LockMode, LockStore, ChunkInfo, DEFAULT_CHUNK_SIZE};

#[derive(Clone)]
struct AppState {
    node_id: String,
    node_name: String,
    shares: Vec<(String, PathBuf)>,
    locks: Arc<LockStore>,
    token: Option<String>,
    writable: bool,
}

#[tokio::main]
async fn main() {
    let args: Vec<String> = std::env::args().collect();

    // subcommands
    match args.get(1).map(|s| s.as_str()) {
        #[cfg(unix)]
        Some("mount") => {
            // plm-node mount <share-root> <mountpoint>
            let root = args.get(2).expect("share-root").clone();
            let mnt = args.get(3).expect("mountpoint").clone();
            std::fs::create_dir_all(&mnt).ok();
            let writable = args.iter().any(|a| a == "--writable");
            println!("mounting {root} at {mnt} ({} FUSE)", if writable { "read-write" } else { "read-only" });
            if writable {
                plm_node::fusefs::mount_read_write(std::path::Path::new(&root), std::path::Path::new(&mnt)).expect("mount");
            } else {
                plm_node::fusefs::mount_read_only(std::path::Path::new(&root), std::path::Path::new(&mnt)).expect("mount");
            }
            return;
        }
        Some("sync-bidir") => {
            // plm-node sync-bidir <src> <dst> [newer-wins|keep-both|src-wins|dst-wins]
            let src = args.get(2).expect("src").clone();
            let dst = args.get(3).expect("dst").clone();
            let policy = match args.get(4).map(|s| s.as_str()) {
                Some("keep-both") => plm_node::sync::ConflictPolicy::KeepBoth,
                Some("src-wins") => plm_node::sync::ConflictPolicy::SrcWins,
                Some("dst-wins") => plm_node::sync::ConflictPolicy::DstWins,
                _ => plm_node::sync::ConflictPolicy::NewerWins,
            };
            let r = plm_node::sync::sync_bidirectional(std::path::Path::new(&src), std::path::Path::new(&dst), policy).expect("sync");
            println!("{}", serde_json::to_string_pretty(&serde_json::json!({
                "copied_src_to_dst": r.copied_src_to_dst, "copied_dst_to_src": r.copied_dst_to_src,
                "unchanged": r.unchanged, "conflicts_resolved": r.conflicts_resolved, "kept_both": r.kept_both,
            })).unwrap());
            return;
        }
        Some("sync") => {
            // plm-node sync <src> <dst> [--no-dedup]
            let src = args.get(2).expect("src").clone();
            let dst = args.get(3).expect("dst").clone();
            let dedup = !args.iter().any(|a| a == "--no-dedup");
            let report = plm_node::sync::sync_tree(std::path::Path::new(&src), std::path::Path::new(&dst), dedup).expect("sync");
            println!("{}", serde_json::to_string_pretty(&serde_json::json!({
                "copied": report.copied, "hardlinked": report.hardlinked, "unchanged": report.unchanged,
                "deleted": report.deleted, "dirs_created": report.dirs_created, "bytes_copied": report.bytes_copied,
            })).unwrap());
            return;
        }
        Some("download") => {
            // plm-node download --sources a,b,http://… --size N --out x [--sha256 h] [--chunk-size N]
            let mut sources: Vec<plm_node::multisource::Source> = vec![];
            let mut size: u64 = 0; let mut out = String::new(); let mut sha: Option<String> = None; let mut chunk = plm_node::multisource::DEFAULT_CHUNK_SIZE;
            let mut i = 2;
            while i < args.len() {
                match args[i].as_str() {
                    "--sources" => { for s in args.get(i+1).map(|s| s.split(',').collect::<Vec<_>>()).unwrap_or_default() {
                        sources.push(if s.starts_with("http://") || s.starts_with("https://") { plm_node::multisource::Source::Http(s.to_string()) } else { plm_node::multisource::Source::Local(std::path::PathBuf::from(s.strip_prefix("file://").unwrap_or(s))) });
                    } i += 1; }
                    "--size" => { size = args.get(i+1).and_then(|s| s.parse().ok()).unwrap_or(0); i += 1; }
                    "--out" => { out = args.get(i+1).cloned().unwrap_or_default(); i += 1; }
                    "--sha256" => { sha = args.get(i+1).cloned(); i += 1; }
                    "--chunk-size" => { chunk = args.get(i+1).and_then(|s| s.parse().ok()).unwrap_or(chunk); i += 1; }
                    _ => {}
                }
                i += 1;
            }
            let got = plm_node::multisource::download(sources, size, std::path::Path::new(&out), chunk, sha.as_deref(), 3, 4).await.expect("download");
            println!("{}", serde_json::json!({"sha256": got, "out": out}));
            return;
        }
        _ => {}
    }
    let mut port: u16 = 50061;
    let mut node_name = hostname();
    let mut shares: Vec<(String, PathBuf)> = vec![];
    let mut token: Option<String> = None;
    let mut writable = false;
    let mut mtls_ca: Option<PathBuf> = None;
    let mut mtls_cert: Option<PathBuf> = None;
    let mut mtls_key: Option<PathBuf> = None;
    let mut lock_file: Option<PathBuf> = None;

    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--port" => {
                if let Some(v) = args.get(i + 1) {
                    port = v.parse().unwrap_or(50061);
                    i += 1;
                }
            }
            "--node-name" => {
                if let Some(v) = args.get(i + 1) {
                    node_name = v.clone();
                    i += 1;
                }
            }
            "--token" => { token = args.get(i + 1).cloned(); i += 1; }
            "--mtls-ca" => { mtls_ca = args.get(i + 1).map(PathBuf::from); i += 1; }
            "--mtls-cert" => { mtls_cert = args.get(i + 1).map(PathBuf::from); i += 1; }
            "--mtls-key" => { mtls_key = args.get(i + 1).map(PathBuf::from); i += 1; }
            "--writable" => { writable = true; }
            "--lock-file" => { lock_file = args.get(i + 1).map(PathBuf::from); i += 1; }
            "--share" => {
                if let Some(v) = args.get(i + 1) {
                    if let Some((name, path)) = v.split_once('=') {
                        shares.push((name.to_string(), PathBuf::from(path)));
                    }
                    i += 1;
                }
            }
            _ => {}
        }
        i += 1;
    }

    let state = AppState {
        node_id: uuid::Uuid::new_v4().to_string(),
        node_name,
        shares,
        locks: Arc::new(LockStore::new()),
        token: token.clone(),
        writable,
    };
    if let Some(p) = &lock_file { state.locks.set_persist_path(p.clone()); }

    let app = Router::new()
        .route("/v1/node", get(node))
        .route("/v1/metrics", get(metrics))
        .route("/v1/tasks", get(tasks))
        .route("/v1/locks", get(list_locks).post(acquire_lock))
        .route("/v1/locks/{id}", delete(release_lock))
        .route("/v1/locks/{id}/renew", post(renew_lock))
        .route("/v1/storage/roots", get(storage_roots))
        .route("/v1/storage/read", get(storage_read))
        .route("/v1/storage/manifest", get(storage_manifest))
        .route("/dav/{*path}", axum::routing::any(webdav_route))
        .route("/v1/health", get(|| async { axum::Json(serde_json::json!({"ok": true})) }))
        .layer(axum::middleware::from_fn_with_state(state.clone(), auth))
        .with_state(state);

    let addr = format!("0.0.0.0:{port}");
    // mTLS if a CA + server cert + key are provided
    if let (Some(ca), Some(cert), Some(key)) = (mtls_ca, mtls_cert, mtls_key) {
        let ca = std::fs::read(ca).expect("read mtls-ca");
        let cert = std::fs::read(cert).expect("read mtls-cert");
        let key = std::fs::read(key).expect("read mtls-key");
        let cfg = plm_node::mtls::mtls_server_config(&ca, &cert, &key).expect("mtls config");
        println!("plm-node listening on https://{addr} (mutual TLS; client cert required)");
        plm_node::mtls::serve_mtls(app, &addr, cfg).await.expect("serve mtls");
        return;
    }
    println!("plm-node listening on http://{addr}");
    let listener = tokio::net::TcpListener::bind(&addr).await.expect("bind");
    axum::serve(listener, app).await.expect("serve");
}

fn hostname() -> String {
    System::host_name().unwrap_or_else(|| "plm-node".to_string())
}

async fn node(State(s): State<AppState>) -> Json<serde_json::Value> {
    Json(json!({
        "id": s.node_id, "name": s.node_name, "kind": "pc",
        "metrics": collect_metrics(),
        "shares": s.shares.iter().map(|(n, p)| json!({"name": n, "path": p})).collect::<Vec<_>>(),
    }))
}

async fn metrics(State(s): State<AppState>) -> Json<serde_json::Value> {
    Json(json!({ "nodeId": s.node_id, "name": s.node_name, "metrics": collect_metrics() }))
}

fn collect_metrics() -> serde_json::Value {
    let mut sys = System::new_all();
    sys.refresh_all();
    let total = sys.total_memory() / (1024 * 1024);
    let free = sys.available_memory() / (1024 * 1024);
    let used = sys.used_memory() / (1024 * 1024);
    json!({
        "cpu": { "cores": sys.cpus().len(), "usagePct": sys.global_cpu_usage(), "model": sys.cpus().first().map(|c| c.brand().to_string()) },
        "ram": { "totalMb": total, "freeMb": free, "usedMb": used },
        "uptimeMs": System::uptime() * 1000,
        "loadAvg1": System::load_average().one,
    })
}

async fn tasks() -> Json<serde_json::Value> {
    Json(json!({ "tasks": [] })) // wire to inference later
}

async fn list_locks(State(s): State<AppState>) -> Json<serde_json::Value> {
    Json(json!({ "locks": s.locks.list(None) }))
}

#[derive(Deserialize)]
struct AcquireReq {
    resource: String,
    #[serde(default = "default_kind")]
    kind: String,
    #[serde(default = "default_mode")]
    mode: String,
    #[serde(default)]
    holder_node_id: Option<String>,
    #[serde(default)]
    holder_task_id: Option<String>,
    #[serde(default)]
    amount: Option<u64>,
    #[serde(default)]
    purpose: Option<String>,
    #[serde(default = "default_ttl")]
    ttl_ms: u64,
}
fn default_kind() -> String { "other".into() }
fn default_mode() -> String { "exclusive".into() }
fn default_ttl() -> u64 { 30_000 }

async fn acquire_lock(State(s): State<AppState>, Json(req): Json<AcquireReq>) -> Response {
    let mode = match req.mode.as_str() {
        "shared" => LockMode::Shared,
        _ => LockMode::Exclusive,
    };
    let holder = req.holder_node_id.unwrap_or_else(|| s.node_id.clone());
    match s.locks.acquire(
        &req.resource, &req.kind, &holder, req.holder_task_id, mode,
        req.amount, req.purpose, req.ttl_ms,
    ) {
        Ok(l) => (StatusCode::OK, Json(json!(l))).into_response(),
        Err(e) => (StatusCode::CONFLICT, Json(json!({"error": e.0, "conflict": true}))).into_response(),
    }
}

async fn release_lock(State(s): State<AppState>, AxumPath(id): AxumPath<String>) -> Json<serde_json::Value> {
    Json(json!({ "ok": s.locks.release(&id) }))
}

async fn renew_lock(State(s): State<AppState>, AxumPath(id): AxumPath<String>) -> Response {
    match s.locks.renew(&id, 30_000) {
        Some(l) => (StatusCode::OK, Json(json!(l))).into_response(),
        None => (StatusCode::NOT_FOUND, Json(json!({"error": "unknown or expired"}))).into_response(),
    }
}

async fn storage_roots(State(s): State<AppState>) -> Json<serde_json::Value> {
    Json(json!({ "name": s.node_name, "shares": s.shares.iter().map(|(n, p)| json!({"name": n, "path": p})).collect::<Vec<_>>() }))
}

#[derive(Deserialize)]
struct StorageQuery {
    root: String,
    path: String,
    #[serde(default)]
    chunk_size: Option<usize>,
}


async fn storage_read(
    State(s): State<AppState>,
    Query(q): Query<StorageQuery>,
    headers: HeaderMap,
) -> Response {
    let Some(file) = resolve_in_share(&s.shares, &q.root, &q.path) else {
        return (StatusCode::NOT_FOUND, "not found").into_response();
    };
    let Ok(bytes) = tokio::fs::read(&file).await else {
        return (StatusCode::NOT_FOUND, "not found").into_response();
    };
    let len = bytes.len() as u64;

    // HTTP Range: bytes=start-end | bytes=start- | bytes=-suffix
    let mut start = 0u64;
    let mut end = len.saturating_sub(1);
    let mut partial = false;
    if let Some(rh) = headers.get(header::RANGE).and_then(|v| v.to_str().ok()) {
        if let Some(spec) = rh.strip_prefix("bytes=") {
            let first = spec.split(',').next().unwrap_or("").trim();
            if let Some((a, b)) = first.split_once('-') {
                if a.is_empty() {
                    let n: u64 = b.parse().unwrap_or(0);
                    start = len.saturating_sub(n);
                    end = len.saturating_sub(1);
                } else {
                    start = a.parse().unwrap_or(0);
                    end = if b.is_empty() { len.saturating_sub(1) } else { b.parse().unwrap_or(end).min(len.saturating_sub(1)) };
                }
                if start > end || start >= len {
                    let mut resp = (StatusCode::RANGE_NOT_SATISFIABLE, "range").into_response();
                    resp.headers_mut().insert(header::CONTENT_RANGE, HeaderValue::from_str(&format!("bytes */{len}")).unwrap());
                    return resp;
                }
                partial = true;
            }
        }
    }

    let slice = &bytes[start as usize..=(end as usize).min(bytes.len().saturating_sub(1))];
    let mut resp = Response::new(Body::from(slice.to_vec()));
    let h = resp.headers_mut();
    h.insert(header::CONTENT_TYPE, HeaderValue::from_static("application/octet-stream"));
    h.insert(header::ACCEPT_RANGES, HeaderValue::from_static("bytes"));
    h.insert(header::CONTENT_LENGTH, HeaderValue::from(slice.len()));
    if partial {
        h.insert(header::CONTENT_RANGE, HeaderValue::from_str(&format!("bytes {start}-{end}/{len}")).unwrap());
        *resp.status_mut() = StatusCode::PARTIAL_CONTENT;
    }
    resp
}

async fn storage_manifest(State(s): State<AppState>, Query(q): Query<StorageQuery>) -> Response {
    let Some(file) = resolve_in_share(&s.shares, &q.root, &q.path) else {
        return (StatusCode::NOT_FOUND, "not found").into_response();
    };
    let Ok(bytes) = tokio::fs::read(&file).await else {
        return (StatusCode::NOT_FOUND, "not found").into_response();
    };
    let chunk_size = q.chunk_size.unwrap_or(DEFAULT_CHUNK_SIZE);
    let name = file.file_name().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
    let mut chunks = plan_chunks(bytes.len() as u64, chunk_size);
    let mut infos: Vec<ChunkInfo> = Vec::with_capacity(chunks.len());
    for mut c in chunks.drain(..) {
        let lo = c.offset as usize;
        let hi = (c.offset + c.length) as usize;
        c.sha256 = Some(sha256_hex(&bytes[lo..hi.min(bytes.len())]));
        infos.push(c);
    }
    let manifest = FileManifest {
        name,
        size: bytes.len() as u64,
        sha256: sha256_hex(&bytes),
        chunk_size: chunk_size as u64,
        chunks: infos,
    };
    (StatusCode::OK, Json(json!(manifest))).into_response()
}


async fn auth(State(s): State<AppState>, req: axum::extract::Request, next: axum::middleware::Next) -> axum::response::Response {
    // /v1/health is public
    if req.uri().path() == "/v1/health" {
        return next.run(req).await;
    }
    let Some(expected) = s.token.clone() else { return next.run(req).await; };
    let ok = req.headers()
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .map(|t| t == expected)
        .or_else(|| req.headers().get("X-PLM-Token").and_then(|v| v.to_str().ok()).map(|t| t == expected))
        .unwrap_or(false);
    if ok { next.run(req).await } else { (StatusCode::UNAUTHORIZED, "unauthorized").into_response() }
}

async fn webdav_route(State(s): State<AppState>, req: axum::extract::Request) -> axum::response::Response {
    let st = plm_node::webdav::WebDavState {
        shares: s.shares.clone(),
        writable: s.writable,
        locks: s.locks.clone(),
        node_id: s.node_id.clone(),
    };
    // rebuild a Request pieces
    let (parts, body) = req.into_parts();
    let method = parts.method.clone();
    let uri = parts.uri.clone();
    let headers = parts.headers.clone();
    plm_node::webdav::webdav(
        axum::extract::State(st), method, uri, headers, body,
    ).await
}
