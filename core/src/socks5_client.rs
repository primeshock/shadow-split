//! Minimal SOCKS5 *client* (RFC 1928 CONNECT, RFC 1929 user/password) used by
//! the split-mode uplink to reach the abroad server through a local proxy
//! (e.g. Xray at 127.0.0.1:10808).  Not to be confused with `socks5.rs`, the
//! SOCKS5 *server* that feeds the tunnel.

use std::fmt;
use std::net::Ipv4Addr;
use std::time::Duration;

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

/// Why an uplink connection attempt failed.  `step()` is a stable machine
/// name the panel maps to a plain-language message.
#[derive(Debug)]
pub enum UplinkError {
    /// TCP connect to the proxy itself failed.
    ProxyUnreachable(String),
    /// The proxy did not answer in time.
    ProxyTimeout,
    /// The proxy rejected our credentials (or wants some we did not offer).
    ProxyAuthFailed,
    /// The proxy refused the CONNECT with another reply code.
    ProxyRejected(u8),
    /// The proxy (or the OS, without a proxy) reports the server port closed.
    ServerPortClosed,
    /// Malformed SOCKS5 traffic.
    Protocol(String),
    /// The Shadow Split handshake with the server failed.
    HandshakeFailed(String),
    /// The server did not complete the handshake in time.
    HandshakeTimeout,
    /// Any other I/O failure.
    Io(String),
}

impl UplinkError {
    pub fn step(&self) -> &'static str {
        match self {
            Self::ProxyUnreachable(_) => "proxy_unreachable",
            Self::ProxyTimeout => "proxy_timeout",
            Self::ProxyAuthFailed => "proxy_auth",
            Self::ProxyRejected(_) => "proxy_rejected",
            Self::ServerPortClosed => "server_port_closed",
            Self::Protocol(_) => "proxy_protocol",
            Self::HandshakeFailed(_) => "handshake_failed",
            Self::HandshakeTimeout => "handshake_timeout",
            Self::Io(_) => "io",
        }
    }
}

impl fmt::Display for UplinkError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::ProxyUnreachable(e) => write!(f, "proxy unreachable: {e}"),
            Self::ProxyTimeout => write!(f, "proxy did not answer in time"),
            Self::ProxyAuthFailed => write!(f, "proxy authentication failed"),
            Self::ProxyRejected(c) => write!(f, "proxy refused the connection (SOCKS5 reply {c})"),
            Self::ServerPortClosed => write!(f, "server port closed (connection refused)"),
            Self::Protocol(e) => write!(f, "proxy protocol error: {e}"),
            Self::HandshakeFailed(e) => write!(f, "handshake failed: {e}"),
            Self::HandshakeTimeout => write!(f, "handshake timed out"),
            Self::Io(e) => write!(f, "i/o error: {e}"),
        }
    }
}

impl std::error::Error for UplinkError {}

fn io(e: std::io::Error) -> UplinkError {
    match e.kind() {
        std::io::ErrorKind::ConnectionRefused => UplinkError::ServerPortClosed,
        _ => UplinkError::Io(e.to_string()),
    }
}

/// Plain TCP connect (empty proxy setting).
pub async fn connect_direct(host: &str, port: u16, timeout: Duration) -> Result<TcpStream, UplinkError> {
    match tokio::time::timeout(timeout, TcpStream::connect((host, port))).await {
        Err(_) => Err(UplinkError::ProxyTimeout),
        Ok(Err(e)) => Err(io(e)),
        Ok(Ok(s)) => { let _ = s.set_nodelay(true); Ok(s) }
    }
}

/// CONNECT to `host:port` (IPv4 literal or domain name) through the SOCKS5
/// proxy at `proxy` (`host:port`).  `timeout` bounds the whole exchange.
pub async fn connect_via(proxy: &str, auth: Option<(&str, &str)>, host: &str, port: u16, timeout: Duration) -> Result<TcpStream, UplinkError> {
    tokio::time::timeout(timeout, connect_via_inner(proxy, auth, host, port))
        .await
        .map_err(|_| UplinkError::ProxyTimeout)?
}

async fn connect_via_inner(proxy: &str, auth: Option<(&str, &str)>, host: &str, port: u16) -> Result<TcpStream, UplinkError> {
    let mut s = TcpStream::connect(proxy).await.map_err(|e| UplinkError::ProxyUnreachable(e.to_string()))?;
    let _ = s.set_nodelay(true);
    let proto = |e: std::io::Error| UplinkError::Protocol(e.to_string());

    // greeting
    if auth.is_some() { s.write_all(&[5, 2, 0, 2]).await } else { s.write_all(&[5, 1, 0]).await }.map_err(proto)?;
    let mut r = [0u8; 2];
    s.read_exact(&mut r).await.map_err(proto)?;
    if r[0] != 5 { return Err(UplinkError::Protocol(format!("not a SOCKS5 proxy (version byte {})", r[0]))); }
    match r[1] {
        0 => {}
        2 => {
            let Some((u, p)) = auth else { return Err(UplinkError::ProxyAuthFailed) };
            if u.len() > 255 || p.len() > 255 { return Err(UplinkError::ProxyAuthFailed); }
            let mut m = vec![1u8, u.len() as u8];
            m.extend_from_slice(u.as_bytes());
            m.push(p.len() as u8);
            m.extend_from_slice(p.as_bytes());
            s.write_all(&m).await.map_err(proto)?;
            let mut a = [0u8; 2];
            s.read_exact(&mut a).await.map_err(proto)?;
            if a[1] != 0 { return Err(UplinkError::ProxyAuthFailed); }
        }
        0xFF => return Err(UplinkError::ProxyAuthFailed),
        m => return Err(UplinkError::Protocol(format!("unsupported auth method {m}"))),
    }

    // request
    let mut q = vec![5u8, 1, 0];
    if let Ok(ip) = host.parse::<Ipv4Addr>() {
        q.push(1);
        q.extend_from_slice(&ip.octets());
    } else {
        if host.is_empty() || host.len() > 255 { return Err(UplinkError::Protocol("bad target host".into())); }
        q.push(3);
        q.push(host.len() as u8);
        q.extend_from_slice(host.as_bytes());
    }
    q.extend_from_slice(&port.to_be_bytes());
    s.write_all(&q).await.map_err(proto)?;

    let mut h = [0u8; 4];
    s.read_exact(&mut h).await.map_err(proto)?;
    if h[0] != 5 { return Err(UplinkError::Protocol("bad reply version".into())); }
    match h[1] {
        0 => {}
        5 => return Err(UplinkError::ServerPortClosed),
        c => return Err(UplinkError::ProxyRejected(c)),
    }
    let skip = match h[3] {
        1 => 4 + 2,
        4 => 16 + 2,
        3 => { let mut l = [0u8; 1]; s.read_exact(&mut l).await.map_err(proto)?; l[0] as usize + 2 }
        a => return Err(UplinkError::Protocol(format!("bad address type {a}"))),
    };
    let mut junk = vec![0u8; skip];
    s.read_exact(&mut junk).await.map_err(proto)?;
    Ok(s)
}
