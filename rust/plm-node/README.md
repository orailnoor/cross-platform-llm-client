# plm-node (Rust)

Standalone **PrivateLM node server**. Speaks the same `/v1` protocol as the
in-app Dart mesh control plane, with no Flutter needed — runs on any PC and
on NAS systems (Synology / QNAP / any Linux box; container or static binary).

## Build & test

```bash
cargo test
cargo build --release   # target/release/plm-node
```

## Run

```bash
plm-node \
  --port 50061 \
  --node-name synology \
  --share steam=/volume1/steam \
  --share backup=/volume1/backup
```

On a NAS, point `--share` at a real directory (or a mounted SMB/NFS share).
You don't need the Flutter app on the NAS.

## API

| Method | Path | What |
|---|---|---|
| GET | `/v1/node` | identity + live metrics + shares |
| GET | `/v1/metrics` | CPU / RAM / uptime / load |
| GET | `/v1/tasks` | running tasks (placeholder) |
| GET | `/v1/locks` | list resource locks |
| POST | `/v1/locks` | acquire `{resource,kind,mode,holderNodeId,holderTaskId,amount,purpose,ttl_ms}` |
| DELETE | `/v1/locks/:id` | release |
| POST | `/v1/locks/:id/renew` | renew TTL |
| GET | `/v1/storage/roots` | exported shares |
| GET | `/v1/storage/read?root=&path=` | file bytes **with HTTP Range** (`bytes=a-b`, `bytes=a-`, `bytes=-n`) |
| GET | `/v1/storage/manifest?root=&path=&chunk_size=` | **SHA-256** whole + per-chunk manifest |

## Status / honesty

- **Read-only** storage; path-sandboxed to share roots (`..` cannot escape).
- **No authentication yet** — bind to a trusted LAN / Tailscale. (See the
  restructure plan; add token/mTLS before exposing beyond a trusted network.)
- Content key is **SHA-256**, matching the Dart `SharedStorageService`.
- **Multi-source parallel download** currently lives in the Dart layer
  (`MultiSourceDownloader`); this server provides Range + manifest so any
  client can drive it. A native Rust scheduler is the next step.
- Inference stays **llama.cpp** (`plm_bridge` / llama.cpp `rpc-server`,
  port 50052); `plm-node` does not reimplement it.


## Phase B/C additions

**WebDAV (Nextcloud-style mount, read+write):** mount `/dav/<share>/<path>`.
`OPTIONS, PROPFIND, HEAD, GET, PUT, MKCOL, DELETE, MOVE, COPY, LOCK, UNLOCK`.
Enable writes with `--writable` (default read-only). WebDAV `LOCK`/`UNLOCK`
map to advisory `file:` locks. Mount with `davfs2`, Nautilus, Windows,
macOS, or a mobile WebDAV app.

**FUSE (read-only mount):** `plm-node mount <share-root> <mountpoint>`
(`fusermount3`, `/dev/fuse`). Lazy inode map, sandboxed. (Writable path =
WebDAV.)

**Native multi-source scheduler:** `multisource::download(...)` (Rust +
`reqwest`, per-source semaphore, retry-on-another-source, whole-file
SHA-256, atomic rename). CLI:
`plm-node download --sources a,b,http://… --size N --out x [--sha256 h] [--chunk-size N]`.

**Sync + dedup:** `sync::sync_tree(src, dst, dedup)` one-way mirror +
**hardlink dedup**; CLI `plm-node sync <src> <dst> [--no-dedup]`.
**Bidirectional** `sync::sync_bidirectional(src, dst, policy)` with `ConflictPolicy::{NewerWins,KeepBoth,SrcWins,DstWins}` (keep-both writes `name.conflict.N` on both sides; never self-copy-truncate); CLI `plm-node sync-bidir`.

**Auth:** `--token SECRET` ... **mTLS** `mtls::{mtls_server_config, mtls_client_config, serve_mtls, TlsListener}` (rustls, requires client cert signed by CA; rcgen-tested + in-memory handshake + **`axum::serve` over TLS**). CLI `--mtls-ca/--mtls-cert/--mtls-key`. ... `--token SECRET` → `Authorization: Bearer` or `X-PLM-Token`
(`/v1/health` public). Optional; **mTLS** (config + `axum::serve` TLS); real CA issuance still needed. Still trusted-network only.

**Lock persistence:** `--lock-file path.json` (and `LockStore::set_persist_path`);
locks survive restarts; advisory, not OS-enforced.

**NAS:** run `plm-node` on the NAS (no Flutter); `--share name=/volume1/...`.
NAS disks are read from `df`. Vendor APIs (Synology DSM / QNAP QTS) need
NAS admin credentials + an agent/adapter decision — not wired.
