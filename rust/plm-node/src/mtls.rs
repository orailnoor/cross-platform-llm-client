//! **mTLS scaffold** for `plm-node`.
//!
//! `rustls` server config that **requires client certificates** signed by a
//! trusted CA, plus a matching client config. PEM in; nothing hardcoded.
//! No user credentials needed to construct/verify — tests generate a CA +
//! server + client cert in memory (`rcgen`).
//!
//! Wiring to `axum::serve` over `tokio-rustls` is the next step; this module
//! is the verified config builder + an in-memory handshake test.

use std::io::BufReader;
use std::sync::Arc;

use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::server::WebPkiClientVerifier;
use rustls::{RootCertStore, ServerConfig};

#[derive(Debug)]
pub enum MtlsError {
    Pem(String),
    NoCert,
    NoKey,
    Rustls(String),
}

impl std::fmt::Display for MtlsError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result { write!(f, "{self:?}") }
}
impl std::error::Error for MtlsError {}

fn certs_from_pem(pem: &[u8]) -> Result<Vec<CertificateDer<'static>>, MtlsError> {
    let mut r = BufReader::new(pem);
    rustls_pemfile::certs(&mut r).collect::<Result<Vec<_>, _>>().map_err(|e| MtlsError::Pem(e.to_string()))
}

fn key_from_pem(pem: &[u8]) -> Result<PrivateKeyDer<'static>, MtlsError> {
    let mut r = BufReader::new(pem);
    rustls_pemfile::private_key(&mut r).map_err(|e| MtlsError::Pem(e.to_string()))?.ok_or(MtlsError::NoKey)
}

/// Ensure a rustls `CryptoProvider` is installed (ring). Idempotent.
pub fn ensure_crypto_provider() {
    let _ = rustls::crypto::ring::default_provider().install_default();
}

fn roots_from_pem(pem: &[u8]) -> Result<RootCertStore, MtlsError> {
    let mut roots = RootCertStore::empty();
    for c in certs_from_pem(pem)? {
        roots.add(c).map_err(|e| MtlsError::Rustls(e.to_string()))?;
    }
    Ok(roots)
}

/// Build a `rustls::ServerConfig` that **requires** a client certificate
/// chaining to `client_ca_pem`. Server identity from `cert_pem`/`key_pem`.
pub fn mtls_server_config(client_ca_pem: &[u8], cert_pem: &[u8], key_pem: &[u8]) -> Result<ServerConfig, MtlsError> {
    ensure_crypto_provider();
    let client_roots = Arc::new(roots_from_pem(client_ca_pem)?);
    let verifier = WebPkiClientVerifier::builder(client_roots).build().map_err(|e| MtlsError::Rustls(e.to_string()))?;
    let certs = certs_from_pem(cert_pem)?;
    if certs.is_empty() { return Err(MtlsError::NoCert); }
    let key = key_from_pem(key_pem)?;
    let cfg = ServerConfig::builder()
        .with_client_cert_verifier(verifier)
        .with_single_cert(certs, key)
        .map_err(|e| MtlsError::Rustls(e.to_string()))?;
    Ok(cfg)
}

/// Build a `rustls::ClientConfig` trusting `server_ca_pem`, presenting
/// `cert_pem`/`key_pem` as the client certificate.
pub fn mtls_client_config(server_ca_pem: &[u8], cert_pem: &[u8], key_pem: &[u8]) -> Result<rustls::ClientConfig, MtlsError> {
    ensure_crypto_provider();
    let roots = roots_from_pem(server_ca_pem)?;
    let certs = certs_from_pem(cert_pem)?;
    if certs.is_empty() { return Err(MtlsError::NoCert); }
    let key = key_from_pem(key_pem)?;
    let cfg = rustls::ClientConfig::builder()
        .with_root_certificates(roots)
        .with_client_auth_cert(certs, key)
        .map_err(|e| MtlsError::Rustls(e.to_string()))?;
    Ok(cfg)
}

#[cfg(test)]
mod tests {
    use super::*;
    use rcgen::{BasicConstraints, CertificateParams, IsCa, KeyPair, KeyUsagePurpose};

    struct Pki { ca_pem: String, server_pem: String, server_key: String, client_pem: String, client_key: String, }

    fn gen() -> Pki {
        // CA
        let mut ca_params = CertificateParams::new(vec!["plm-test-ca".into()]).unwrap();
        ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        ca_params.key_usages = vec![KeyUsagePurpose::KeyCertSign, KeyUsagePurpose::CrlSign];
        let ca_key = KeyPair::generate().unwrap();
        let ca = ca_params.self_signed(&ca_key).unwrap();
        let ca_pem = ca.pem();

        // server
        let server_key = KeyPair::generate().unwrap();
        let server_params = CertificateParams::new(vec!["localhost".into()]).unwrap();
        let server = server_params.signed_by(&server_key, &ca, &ca_key).unwrap();
        // client
        let client_key = KeyPair::generate().unwrap();
        let client_params = CertificateParams::new(vec!["plm-client".into()]).unwrap();
        let client = client_params.signed_by(&client_key, &ca, &ca_key).unwrap();

        Pki {
            ca_pem,
            server_pem: server.pem(),
            server_key: server_key.serialize_pem(),
            client_pem: client.pem(),
            client_key: client_key.serialize_pem(),
        }
    }

    #[test]
    fn builds_mtls_configs_from_generated_pem() {
        let pki = gen();
        let srv = mtls_server_config(pki.ca_pem.as_bytes(), pki.server_pem.as_bytes(), pki.server_key.as_bytes()).unwrap();
        assert!(srv.alpn_protocols.is_empty());
        let _cli = mtls_client_config(pki.ca_pem.as_bytes(), pki.client_pem.as_bytes(), pki.client_key.as_bytes()).unwrap();
    }

    #[test]
    fn rejects_garbage_pem() {
        assert!(mtls_server_config(b"not pem", b"x", b"y").is_err());
        let pki = gen();
        assert!(mtls_server_config(pki.ca_pem.as_bytes(), b"junk", pki.server_key.as_bytes()).is_err());
    }

    #[tokio::test]
    async fn in_memory_mtls_handshake_requires_client_cert() {
        use tokio::io::duplex;
        use rustls::pki_types::ServerName;
        use tokio_rustls::{TlsAcceptor, TlsConnector};

        let pki = gen();
        let server_cfg = Arc::new(mtls_server_config(pki.ca_pem.as_bytes(), pki.server_pem.as_bytes(), pki.server_key.as_bytes()).unwrap());
        let client_cfg = Arc::new(mtls_client_config(pki.ca_pem.as_bytes(), pki.client_pem.as_bytes(), pki.client_key.as_bytes()).unwrap());

        let (c, s) = duplex(8192);
        let acceptor = TlsAcceptor::from(server_cfg.clone());
        let connector = TlsConnector::from(client_cfg.clone());
        let server_name = ServerName::try_from("localhost").unwrap();

        let server = tokio::spawn(async move { acceptor.accept(s).await });
        let client_fut = connector.connect(server_name, c);

        let (client_res, server_res) = tokio::join!(client_fut, server);
        // with a valid client cert, both sides complete
        assert!(client_res.is_ok(), "client handshake failed: {:?}", client_res.err());
        assert!(server_res.unwrap().is_ok(), "server handshake failed");
    }

    #[tokio::test]
    async fn handshake_fails_without_client_cert() {
        use tokio::io::duplex;
        use rustls::pki_types::ServerName;
        use tokio_rustls::{TlsAcceptor, TlsConnector};

        let pki = gen();
        let server_cfg = Arc::new(mtls_server_config(pki.ca_pem.as_bytes(), pki.server_pem.as_bytes(), pki.server_key.as_bytes()).unwrap());
        // client WITHOUT client auth
        ensure_crypto_provider();
        let roots = roots_from_pem(pki.ca_pem.as_bytes()).unwrap();
        let client_cfg = Arc::new(rustls::ClientConfig::builder().with_root_certificates(roots).with_no_client_auth());

        let (c, s) = duplex(8192);
        let acceptor = TlsAcceptor::from(server_cfg.clone());
        let connector = TlsConnector::from(client_cfg.clone());
        let server_name = ServerName::try_from("localhost").unwrap();

        let server = tokio::spawn(async move { acceptor.accept(s).await });
        let client_fut = connector.connect(server_name, c);
        let (client_res, server_res) = tokio::join!(client_fut, server);

        // server must reject (no client cert); at least one side errors
        let server_ok = server_res.map(|r| r.is_ok()).unwrap_or(false);
        assert!(!server_ok || client_res.is_err(), "mTLS should require client cert");
    }
}


// ── Wire mTLS into axum::serve ──────────────────────────────────────────

/// A `tokio::net::TcpListener` that performs TLS accept (requiring client
/// certs per `ServerConfig`) and yields `tokio_rustls` streams to `axum`.
pub struct TlsListener {
    inner: tokio::net::TcpListener,
    acceptor: tokio_rustls::TlsAcceptor,
}

impl TlsListener {
    pub async fn bind(addr: &str, config: ServerConfig) -> std::io::Result<Self> {
        let inner = tokio::net::TcpListener::bind(addr).await?;
        Ok(Self { inner, acceptor: tokio_rustls::TlsAcceptor::from(std::sync::Arc::new(config)) })
    }
}

impl axum::serve::Listener for TlsListener {
    type Io = tokio_rustls::server::TlsStream<tokio::net::TcpStream>;
    type Addr = std::net::SocketAddr;

    async fn accept(&mut self) -> (Self::Io, Self::Addr) {
        loop {
            match self.inner.accept().await {
                Ok((stream, addr)) => {
                    match self.acceptor.accept(stream).await {
                        Ok(tls) => return (tls, addr),
                        Err(_) => { /* TLS handshake failed (e.g. no client cert) → try next */ continue; }
                    }
                }
                Err(_) => { tokio::task::yield_now().await; continue; }
            }
        }
    }

    fn local_addr(&self) -> std::io::Result<Self::Addr> { self.inner.local_addr() }
}

/// Serve an `axum::Router` over **mutual TLS**. `addr` e.g. "0.0.0.0:50443".
pub async fn serve_mtls(app: axum::Router, addr: &str, config: ServerConfig) -> std::io::Result<()> {
    let listener = TlsListener::bind(addr, config).await?;
    axum::serve(listener, app.into_make_service()).await
}

#[cfg(test)]
mod wired_tests {
    use super::*;
    use rcgen::{BasicConstraints, CertificateParams, IsCa, KeyPair, KeyUsagePurpose};
    use rustls::pki_types::ServerName;
    use std::io::{BufRead, BufReader, Write};

    fn pki() -> (String, String, String, String, String) {
        let mut ca_params = CertificateParams::new(vec!["ca".into()]).unwrap();
        ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        ca_params.key_usages = vec![KeyUsagePurpose::KeyCertSign, KeyUsagePurpose::CrlSign];
        let ca_key = KeyPair::generate().unwrap();
        let ca = ca_params.self_signed(&ca_key).unwrap();
        let server_key = KeyPair::generate().unwrap();
        let server = CertificateParams::new(vec!["localhost".into()]).unwrap().signed_by(&server_key, &ca, &ca_key).unwrap();
        let client_key = KeyPair::generate().unwrap();
        let client = CertificateParams::new(vec!["c".into()]).unwrap().signed_by(&client_key, &ca, &ca_key).unwrap();
        (ca.pem(), server.pem(), server_key.serialize_pem(), client.pem(), client_key.serialize_pem())
    }

    #[tokio::test]
    async fn axum_over_mtls_serves_with_client_cert_and_rejects_without() {
        let (ca, server_cert, server_key, client_cert, client_key) = pki();
        let server_cfg = mtls_server_config(ca.as_bytes(), server_cert.as_bytes(), server_key.as_bytes()).unwrap();
        let app = axum::Router::new().route("/v1/health", axum::routing::get(|| async { "ok" }));

        let listener = TlsListener::bind("127.0.0.1:0", server_cfg).await.unwrap();
        let addr = axum::serve::Listener::local_addr(&listener).unwrap();
        tokio::spawn(async move { let _ = axum::serve(listener, app.into_make_service()).await; });

        // ── with client cert: HTTP 200 ──
        let client_cfg = std::sync::Arc::new(mtls_client_config(ca.as_bytes(), client_cert.as_bytes(), client_key.as_bytes()).unwrap());
        let connector = tokio_rustls::TlsConnector::from(client_cfg);
        let tcp = tokio::net::TcpStream::connect(addr).await.unwrap();
        let sni = ServerName::try_from("localhost").unwrap();
        let mut tls = connector.connect(sni, tcp).await.unwrap();
        tokio::io::AsyncWriteExt::write_all(&mut tls, b"GET /v1/health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n").await.unwrap();
        let mut buf = Vec::new();
        tokio::io::AsyncReadExt::read_to_end(&mut tls, &mut buf).await.unwrap();
        let text = String::from_utf8_lossy(&buf);
        assert!(text.starts_with("HTTP/1.1 200"), "with cert: {text}");
        assert!(text.contains("ok"), "body: {text}");

        // ── without client cert: handshake fails ──
        ensure_crypto_provider();
        let roots = { let mut r = rustls::RootCertStore::empty(); for c in rustls_pemfile::certs(&mut BufReader::new(ca.as_bytes())).collect::<Result<Vec<_>,_>>().unwrap() { r.add(c).unwrap(); } r };
        let noauth = std::sync::Arc::new(rustls::ClientConfig::builder().with_root_certificates(roots).with_no_client_auth());
        let connector2 = tokio_rustls::TlsConnector::from(noauth);
        let tcp2 = tokio::net::TcpStream::connect(addr).await.unwrap();
        let sni2 = ServerName::try_from("localhost").unwrap();
        // rustls may let the client finish its side; the server must then reject
        // and never serve HTTP. Accept either a handshake error or no 200.
        match connector2.connect(sni2, tcp2).await {
            Err(_) => { /* rejected at handshake */ }
            Ok(mut s) => {
                let _ = tokio::io::AsyncWriteExt::write_all(&mut s, b"GET /v1/health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n").await;
                let mut b = Vec::new();
                let _ = tokio::io::AsyncReadExt::read_to_end(&mut s, &mut b).await;
                let text = String::from_utf8_lossy(&b);
                assert!(!text.starts_with("HTTP/1.1 200"), "mTLS served a client without cert: {text}");
            }
        }
    }
}
