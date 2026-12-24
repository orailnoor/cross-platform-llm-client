//! Minimal **WebDAV** server (read + write + locks) so any client can mount
//! `plm-node` like a Nextcloud share (davfs2, Nautilus, Windows, macOS,
//! mobile WebDAV apps). Mount root: `/dav/<share>/<path>`.
//!
//! Implements: OPTIONS, PROPFIND, HEAD, GET, PUT, MKCOL, DELETE, MOVE,
//! COPY, LOCK, UNLOCK. Advisory `file:` locks via `LockStore`. Honest
//! subset — no properties DB, no versioning, no encryption at rest.

use std::path::PathBuf;

use axum::{
    body::Body,
    extract::State,
    http::{header, HeaderMap, Method, StatusCode, Uri},
    response::{IntoResponse, Response},
};
use crate::{resolve_in_share, LockMode};

#[derive(Clone)]
pub struct WebDavState {
    pub shares: Vec<(String, PathBuf)>,
    pub writable: bool,
    pub locks: std::sync::Arc<crate::LockStore>,
    pub node_id: String,
}

fn xml_escape(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;").replace('"', "&quot;")
}

/// Split `/dav/<root>/<rel...>` → (root, rel).
fn split_dav_path(p: &str) -> Option<(String, String)> {
    let p = p.strip_prefix("/dav")?;
    let p = p.trim_start_matches('/');
    let mut it = p.splitn(2, '/');
    let root = it.next().unwrap_or("").to_string();
    let rel = it.next().unwrap_or("").to_string();
    if root.is_empty() { return None; }
    Some((root, percent_decode(&rel)))
}

fn percent_decode(s: &str) -> String {
    // minimal %XX decode
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            let h = u8::from_str_radix(&s[i + 1..i + 3], 16).unwrap_or(b'%');
            out.push(h);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).to_string()
}

fn resolve(st: &WebDavState, root: &str, rel: &str) -> Option<PathBuf> {
    resolve_in_share(&st.shares, root, rel)
}

pub async fn webdav(State(st): State<WebDavState>, method: Method, uri: Uri, headers: HeaderMap, body: Body) -> Response {
    let raw_path = uri.path().to_string();
    let Some((root, rel)) = split_dav_path(&raw_path) else {
        return (StatusCode::NOT_FOUND, "unknown share").into_response();
    };
    let Some(target) = resolve(&st, &root, &rel) else {
        return (StatusCode::NOT_FOUND, "not found").into_response();
    };

    let href = format!("/dav/{}/{}", root, rel.trim_matches('/'));

    match method.as_str() {
        "OPTIONS" => Response::builder()
            .status(StatusCode::OK)
            .header("DAV", "1, 2")
            .header("Allow", "OPTIONS, PROPFIND, HEAD, GET, PUT, MKCOL, DELETE, MOVE, COPY, LOCK, UNLOCK")
            .header("MS-Author-Via", "DAV")
            .body(Body::empty()).unwrap(),

        "PROPFIND" => propfind(&st, &target, &href, &headers).await,

        "HEAD" => match head(&target).await {
            Some((len, is_dir, modified)) => Response::builder()
                .status(StatusCode::OK)
                .header(header::CONTENT_LENGTH, if is_dir { 0 } else { len })
                .header(header::LAST_MODIFIED, modified)
                .body(Body::empty()).unwrap(),
            None => (StatusCode::NOT_FOUND, "").into_response(),
        },

        "GET" => {
            if target.is_dir() { return (StatusCode::BAD_REQUEST, "is dir").into_response(); }
            match tokio::fs::read(&target).await {
                Ok(b) => Response::builder().status(StatusCode::OK)
                    .header(header::CONTENT_TYPE, "application/octet-stream")
                    .header(header::CONTENT_LENGTH, b.len())
                    .body(Body::from(b)).unwrap(),
                Err(_) => (StatusCode::NOT_FOUND, "").into_response(),
            }
        }

        "PUT" => {
            if !st.writable { return (StatusCode::FORBIDDEN, "read-only").into_response(); }
            let bytes = axum::body::to_bytes(body, usize::MAX).await.unwrap_or_default();
            if let Some(parent) = target.parent() { let _ = tokio::fs::create_dir_all(parent).await; }
            match tokio::fs::write(&target, &bytes).await {
                Ok(_) => (StatusCode::CREATED, "").into_response(),
                Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, format!("{e}")).into_response(),
            }
        }

        "MKCOL" => {
            if !st.writable { return (StatusCode::FORBIDDEN, "read-only").into_response(); }
            match tokio::fs::create_dir(&target).await {
                Ok(_) => (StatusCode::CREATED, "").into_response(),
                Err(_) => (StatusCode::METHOD_NOT_ALLOWED, "").into_response(),
            }
        }

        "DELETE" => {
            if !st.writable { return (StatusCode::FORBIDDEN, "read-only").into_response(); }
            let r = if target.is_dir() { tokio::fs::remove_dir_all(&target).await } else { tokio::fs::remove_file(&target).await };
            match r { Ok(_) => (StatusCode::NO_CONTENT, "").into_response(), Err(_) => (StatusCode::NOT_FOUND, "").into_response() }
        }

        "MOVE" => {
            if !st.writable { return (StatusCode::FORBIDDEN, "read-only").into_response(); }
            let Some(dest) = dest_path(&st, &root, &headers) else { return (StatusCode::BAD_REQUEST, "bad dest").into_response(); };
            match tokio::fs::rename(&target, &dest).await { Ok(_) => (StatusCode::CREATED, "").into_response(), Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, format!("{e}")).into_response() }
        }

        "COPY" => {
            if !st.writable { return (StatusCode::FORBIDDEN, "read-only").into_response(); }
            let Some(dest) = dest_path(&st, &root, &headers) else { return (StatusCode::BAD_REQUEST, "bad dest").into_response(); };
            match tokio::fs::copy(&target, &dest).await { Ok(_) => (StatusCode::CREATED, "").into_response(), Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, format!("{e}")).into_response() }
        }

        "LOCK" => {
            // advisory lock on file:<path>
            let resource = format!("file:{}", target.display());
            let lock = st.locks.acquire(&resource, "file", &st.node_id, None, LockMode::Exclusive, None, Some("webdav".into()), 600_000);
            match lock {
                Ok(l) => {
                    let token = format!("opaquelocktoken:{}", l.lock_id);
                    let xml = format!(
                        "<?xml version=\"1.0\" encoding=\"utf-8\"?>\
<D:prop xmlns:D=\"DAV:\"><D:lockdiscovery><D:activelock>\
<D:locktype><D:write/></D:locktype><D:lockscope><D:exclusive/></D:lockscope>\
<D:depth>0</D:depth><D:timeout>Second-600</D:timeout>\
<D:locktoken><D:href>{}</D:href></D:locktoken>\
</D:activelock></D:lockdiscovery></D:prop>", xml_escape(&token));
                    Response::builder().status(StatusCode::OK)
                        .header(header::CONTENT_TYPE, "application/xml; charset=utf-8")
                        .header("Lock-Token", format!("<{token}>"))
                        .body(Body::from(xml)).unwrap()
                }
                Err(_) => (StatusCode::LOCKED, "locked").into_response(),
            }
        }

        "UNLOCK" => {
            if let Some(tok) = headers.get("Lock-Token").and_then(|v| v.to_str().ok()) {
                let id = tok.trim_matches(|c| c == '<' || c == '>').strip_prefix("opaquelocktoken:").unwrap_or(tok.trim_matches(|c| c == '<' || c == '>'));
                st.locks.release(id);
            }
            (StatusCode::NO_CONTENT, "").into_response()
        }

        _ => (StatusCode::METHOD_NOT_ALLOWED, "").into_response(),
    }
}

fn dest_path(st: &WebDavState, root: &str, headers: &HeaderMap) -> Option<PathBuf> {
    let dest = headers.get("Destination").and_then(|v| v.to_str().ok())?;
    // dest is a URI; take path part
    let path = dest.split("://").nth(1).map(|s| s.splitn(2, '/').nth(1).map(|x| format!("/{x}")).unwrap_or_default()).unwrap_or_else(|| dest.to_string());
    let (droot, drel) = split_dav_path(&path)?;
    let droot = if droot.is_empty() { root.to_string() } else { droot };
    resolve(st, &droot, &drel)
}

async fn head(target: &PathBuf) -> Option<(u64, bool, String)> {
    let meta = tokio::fs::metadata(target).await.ok()?;
    let is_dir = meta.is_dir();
    let len = if is_dir { 0 } else { meta.len() };
    let modified = meta.modified().ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_secs().to_string()).unwrap_or_default();
    Some((len, is_dir, modified))
}

async fn propfind(st: &WebDavState, target: &PathBuf, href: &str, headers: &HeaderMap) -> Response {
    let depth = headers.get("Depth").and_then(|v| v.to_str().ok()).unwrap_or("1");
    let mut entries: Vec<(String, bool, u64, String)> = vec![]; // (href,is_dir,len,name)

    if let Some((len, is_dir, _)) = head(target).await {
        let name = target.file_name().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
        entries.push((href.to_string(), is_dir, len, name));
    } else {
        return (StatusCode::NOT_FOUND, "").into_response();
    }

    if target.is_dir() && depth != "0" {
        if let Ok(mut rd) = tokio::fs::read_dir(target).await {
            while let Ok(Some(ent)) = rd.next_entry().await {
                let name = ent.file_name().to_string_lossy().to_string();
                let child_href = format!("{}/{}", href.trim_end_matches('/'), xml_escape(&name));
                let is_dir = ent.file_type().await.map(|t| t.is_dir()).unwrap_or(false);
                let len = ent.metadata().await.map(|m| m.len()).unwrap_or(0);
                entries.push((child_href, is_dir, len, name));
            }
        }
    }

    let _ = st;
    let mut body = String::from("<?xml version=\"1.0\" encoding=\"utf-8\"?><D:multistatus xmlns:D=\"DAV:\">");
    for (href, is_dir, len, name) in entries {
        let display = if name.is_empty() { href.clone() } else { name };
        body.push_str(&format!(
            "<D:response><D:href>{}</D:href><D:propstat><D:prop>\
<D:displayname>{}</D:displayname>\
<D:resourcetype>{}</D:resourcetype>\
<D:getcontentlength>{}</D:getcontentlength>\
</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>",
            xml_escape(&href),
            xml_escape(&display),
            if is_dir { "<D:collection/>" } else { "" },
            len,
        ));
    }
    body.push_str("</D:multistatus>");

    Response::builder().status(207)
        .header(header::CONTENT_TYPE, "application/xml; charset=utf-8")
        .body(Body::from(body)).unwrap()
}
