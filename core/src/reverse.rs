//! Reverse SOCKS5: foreign -> Iran through the existing tunnel.
//!
//! A tunnel is initiated by whoever sends the SYN; the wire protocol is symmetric, so the foreign (server)
//! side can open one towards the Iran (client) side with the same `TunnelManager::open_tunnel` the client
//! uses.  Nothing about the packets, timing or close logic changes:
//!
//! * foreign side: a SOCKS5 server (CONNECT only).  Each CONNECT opens a tunnel and sends the usual
//!   `CONNECT host:port` meta message.
//! * Iran side: a SYN arriving from the server is accepted, the meta message is checked against the
//!   `reverse_allow` list and dialed.  The first message back is a status (`OK` or `ERR:<why>`), which the
//!   foreign side turns into the proper SOCKS5 reply code; after it the stream is a plain byte pipe.
//!
//! Off by default: the foreign side needs `reverse_socks_listen`, the Iran side `reverse_allow`.

use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{bail, Context, Result};
use bytes::Bytes;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::Semaphore;

use crate::config::Config;
use crate::packet::ShadowPacket;
use crate::tunnel::{TunnelManager, DRAIN_TIMEOUT};

const NEGOTIATION_TIMEOUT: Duration = Duration::from_secs(15);
const TUNNEL_TIMEOUT: Duration = Duration::from_secs(15);
const DIAL_TIMEOUT: Duration = Duration::from_secs(10);
/// How long the foreign side waits for the Iran side's verdict (tunnel round trip + dial).
const STATUS_TIMEOUT: Duration = Duration::from_secs(30);
const MAX_CONCURRENT: usize = 256;

/// Concurrent reverse tunnels the Iran side will serve (a SYN beyond it is simply not accepted).
static IRAN_SLOTS: Semaphore = Semaphore::const_new(MAX_CONCURRENT);

const SOCKS_VER: u8 = 0x05;
const NO_AUTH: u8 = 0x00;
const USER_PASS: u8 = 0x02;
const NO_ACCEPTABLE: u8 = 0xFF;
const REP_SUCCESS: u8 = 0x00;
const REP_GENERAL_FAIL: u8 = 0x01;
const REP_NOT_ALLOWED: u8 = 0x02;
const REP_HOST_UNREACHABLE: u8 = 0x04;
const REP_REFUSED: u8 = 0x05;
const REP_CMD_UNSUPPORTED: u8 = 0x07;
const REP_ATYP_UNSUPPORTED: u8 = 0x08;

// ── allowlist ────────────────────────────────────────────────────────────────

fn host_eq(a: &str, b: &str) -> bool {
    match (a.parse::<IpAddr>(), b.parse::<IpAddr>()) {
        (Ok(x), Ok(y)) => x == y,
        _ => a.eq_ignore_ascii_case(b),
    }
}

/// How a destination matched the allowlist.
#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum Allow {
    /// Not listed: refused.
    No,
    /// Listed exactly (`host:port`): the operator named it, any address is fine (e.g. Iran's own 127.0.0.1:8000).
    Exact,
    /// Matched only through a wildcard (`*`, `*:port`, `host:*`): public addresses only.
    Wild,
}

/// Entries: `host:port` (names compare case-insensitively), or with a wildcard: `*` (everything), `*:port`, `host:*`.
pub fn allow_kind(allow: &[String], host: &str, port: u16) -> Allow {
    let mut kind = Allow::No;
    for e in allow {
        let e = e.trim();
        if e == "*" || e == "*:*" { kind = Allow::Wild; continue; }
        let Some((h, p)) = e.rsplit_once(':') else { continue };
        let (h, p) = (h.trim(), p.trim());
        let port_ok = if p == "*" { true } else { p.parse::<u16>().map_or(false, |p| p == port) };
        let host_ok = if h == "*" { true } else { host_eq(h, host) };
        if port_ok && host_ok {
            if p != "*" && h != "*" { return Allow::Exact; }
            kind = Allow::Wild;
        }
    }
    kind
}

/// Is `host:port` allowed at all?  An empty list allows nothing.
pub fn is_allowed(allow: &[String], host: &str, port: u16) -> bool { allow_kind(allow, host, port) != Allow::No }

/// A globally routable address: not loopback, private, link-local, CGNAT, multicast, documentation, benchmarking
/// or reserved.  A wildcard entry may only reach these.
pub fn is_public_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(a) => {
            let o = a.octets();
            !(a.is_loopback() || a.is_private() || a.is_link_local() || a.is_broadcast() || a.is_unspecified() || a.is_multicast()
                || o[0] == 0 || (o[0] == 100 && (64..128).contains(&o[1]))          // 100.64/10 CGNAT
                || (o[0] == 192 && o[1] == 0 && (o[2] == 0 || o[2] == 2))            // 192.0.0/24, 192.0.2/24
                || (o[0] == 198 && (o[1] == 18 || o[1] == 19))                       // 198.18/15 benchmarking
                || (o[0] == 198 && o[1] == 51 && o[2] == 100) || (o[0] == 203 && o[1] == 0 && o[2] == 113)   // documentation
                || o[0] >= 240)                                                      // reserved
        }
        IpAddr::V6(a) => {
            if let Some(v4) = a.to_ipv4_mapped() { return is_public_ip(IpAddr::V4(v4)); }
            let seg = a.segments();
            // Only globally routable unicast (2000::/3), excluding Teredo (2001::/32),
            // benchmarking (2001:2::/48), ORCHID (2001:10::/28, 2001:20::/28),
            // documentation (2001:db8::/32), and 6to4 (2002::/16). This automatically
            // blocks loopback, unspecified, multicast, ULA, link-local, site-local,
            // IPv4-compatible (::/96), and NAT64 (64:ff9b::/96, 64:ff9b:1::/48).
            let global_unicast = (seg[0] & 0xe000) == 0x2000;
            let special = (seg[0] == 0x2001 && (seg[1] == 0x0000 || seg[1] == 0x0002 || seg[1] == 0x0db8
                || (seg[1] & 0xfff0) == 0x0010 || (seg[1] & 0xfff0) == 0x0020))
                || seg[0] == 0x2002;
            global_unicast && !special
        }
    }
}

/// Resolve `host` (on this, the Iran, side) and keep only public addresses; Err when none is left.
pub async fn resolve_public(host: &str, port: u16) -> Result<Vec<SocketAddr>> {
    let all: Vec<SocketAddr> = tokio::time::timeout(DIAL_TIMEOUT, tokio::net::lookup_host((host, port)))
        .await
        .map_err(|_| anyhow::anyhow!("resolve {} timed out", host))?
        .with_context(|| format!("resolve {}", host))?
        .collect();
    let ok: Vec<SocketAddr> = all.into_iter().filter(|a| is_public_ip(a.ip())).collect();
    if ok.is_empty() { bail!("{} resolves only to private / loopback addresses", host); }
    Ok(ok)
}

fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    let mut d = (a.len() ^ b.len()) as u8;
    for i in 0..a.len().max(b.len()) {
        d |= a.get(i).copied().unwrap_or(0) ^ b.get(i).copied().unwrap_or(1);
    }
    d == 0
}

/// A host name or IPv4 literal that is safe to put in the `CONNECT host:port` meta message.
fn valid_host(h: &str) -> bool {
    !h.is_empty() && h.len() <= 253 && h.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'.' || c == b'-' || c == b'_')
}

// ── foreign side: the SOCKS5 server ──────────────────────────────────────────

/// Bind `reverse_socks_listen`.
pub async fn bind_reverse_socks(cfg: &Config) -> Result<TcpListener> {
    let addr: SocketAddr = cfg.reverse_socks_listen.trim().parse().context("reverse_socks_listen must look like 127.0.0.1:1081")?;
    TcpListener::bind(addr).await.with_context(|| format!("bind reverse SOCKS5 on {}", addr))
}

/// Bind and serve.  Never returns unless binding fails.
pub async fn run_reverse_socks(cfg: Arc<Config>, manager: TunnelManager) -> Result<()> {
    let l = bind_reverse_socks(&cfg).await?;
    log::info!("reverse SOCKS5 (foreign -> Iran) listening on {}", l.local_addr()?);
    serve_reverse_socks(l, cfg, manager).await;
    Ok(())
}

pub async fn serve_reverse_socks(listener: TcpListener, cfg: Arc<Config>, manager: TunnelManager) {
    let slots = Arc::new(Semaphore::new(MAX_CONCURRENT));
    loop {
        let (stream, peer) = match listener.accept().await {
            Ok(v) => v,
            Err(e) => { log::warn!("reverse SOCKS5 accept failed: {} - retrying", e); tokio::time::sleep(Duration::from_millis(100)).await; continue }
        };
        let Ok(permit) = slots.clone().try_acquire_owned() else { continue };    // over the limit: drop the connection
        let (mgr, cfg2) = (manager.clone(), cfg.clone());
        tokio::spawn(async move {
            if let Err(e) = handle_socks_client(stream, mgr, cfg2).await { log::debug!("reverse SOCKS5 [{}]: {}", peer, e); }
            drop(permit);
        });
    }
}

async fn reply(s: &mut TcpStream, rep: u8) -> Result<()> {
    s.write_all(&[SOCKS_VER, rep, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
    Ok(())
}

async fn negotiate_socks_target(s: &mut TcpStream, cfg: &Config) -> Result<(String, u16)> {
    // 1. method negotiation (+ username/password when configured)
    let mut head = [0u8; 2];
    s.read_exact(&mut head).await?;
    if head[0] != SOCKS_VER { bail!("not SOCKS5 (version byte {})", head[0]); }
    let mut methods = vec![0u8; head[1] as usize];
    s.read_exact(&mut methods).await?;
    let need_auth = !cfg.reverse_socks_user.is_empty();
    let want = if need_auth { USER_PASS } else { NO_AUTH };
    if !methods.contains(&want) {
        s.write_all(&[SOCKS_VER, NO_ACCEPTABLE]).await?;
        bail!("client offered no acceptable authentication method");
    }
    s.write_all(&[SOCKS_VER, want]).await?;
    if need_auth {
        let mut v = [0u8; 2];
        s.read_exact(&mut v).await?;
        let mut user = vec![0u8; v[1] as usize];
        s.read_exact(&mut user).await?;
        let mut pl = [0u8; 1];
        s.read_exact(&mut pl).await?;
        let mut pass = vec![0u8; pl[0] as usize];
        s.read_exact(&mut pass).await?;
        let ok = (v[0] == 1) & ct_eq(&user, cfg.reverse_socks_user.as_bytes()) & ct_eq(&pass, cfg.reverse_socks_pass.as_bytes());
        s.write_all(&[1, if ok { 0 } else { 1 }]).await?;
        if !ok { bail!("authentication failed"); }
    }
    // 2. request: CONNECT only
    let mut req = [0u8; 4];
    s.read_exact(&mut req).await?;
    if req[0] != SOCKS_VER { bail!("bad version in request"); }
    if req[1] != 0x01 { reply(s, REP_CMD_UNSUPPORTED).await?; bail!("only CONNECT is supported (command {})", req[1]); }
    let host = match req[3] {
        0x01 => { let mut a = [0u8; 4]; s.read_exact(&mut a).await?; Ipv4Addr::from(a).to_string() }
        0x03 => { let mut l = [0u8; 1]; s.read_exact(&mut l).await?; let mut h = vec![0u8; l[0] as usize]; s.read_exact(&mut h).await?; String::from_utf8_lossy(&h).into_owned() }
        _ => { reply(s, REP_ATYP_UNSUPPORTED).await?; bail!("unsupported address type {}", req[3]); }
    };
    let mut pb = [0u8; 2];
    s.read_exact(&mut pb).await?;
    let port = u16::from_be_bytes(pb);
    if !valid_host(&host) || port == 0 { reply(s, REP_GENERAL_FAIL).await?; bail!("invalid destination"); }
    Ok((host, port))
}

async fn handle_socks_client(mut s: TcpStream, manager: TunnelManager, cfg: Arc<Config>) -> Result<()> {
    let (host, port) = tokio::time::timeout(NEGOTIATION_TIMEOUT, negotiate_socks_target(&mut s, &cfg))
        .await
        .map_err(|_| anyhow::anyhow!("reverse SOCKS5 handshake timed out"))??;
    log::info!("reverse SOCKS5 CONNECT -> {}:{} (dialed from the Iran side)", host, port);

    // 3. a tunnel towards the Iran side; its verdict becomes the SOCKS5 reply
    let (id, mut app_rx, net_tx) = manager.open_tunnel().await.context("open tunnel")?;
    if !manager.wait_established(id, TUNNEL_TIMEOUT).await {
        manager.close_tunnel(id).await;
        reply(&mut s, REP_HOST_UNREACHABLE).await?;
        bail!("tunnel {} handshake timed out (is the Iran side up and reverse_allow set?)", id);
    }
    if net_tx.send(Bytes::from(format!("CONNECT {}:{}", host, port))).await.is_err() {
        manager.close_tunnel(id).await;
        bail!("tunnel closed before the CONNECT message");
    }
    let status = match tokio::time::timeout(STATUS_TIMEOUT, app_rx.recv()).await {
        Ok(Some(m)) => m,
        _ => { manager.close_tunnel(id).await; reply(&mut s, REP_HOST_UNREACHABLE).await?; bail!("no verdict from the Iran side"); }
    };
    let code = match &status[..] {
        b"OK" => REP_SUCCESS,
        b"ERR:denied" => REP_NOT_ALLOWED,
        b"ERR:refused" => REP_REFUSED,
        b"ERR:unreachable" | b"ERR:timeout" => REP_HOST_UNREACHABLE,
        _ => REP_GENERAL_FAIL,
    };
    reply(&mut s, code).await?;
    if code != REP_SUCCESS {
        manager.close_tunnel(id).await;
        bail!("the Iran side refused: {}", String::from_utf8_lossy(&status));
    }

    // 4. byte pipe
    pipe(s, manager, id, app_rx, net_tx, cfg.mtu, "foreign").await;
    Ok(())
}

/// Copy both ways until either side ends; deliver what the local side sent before closing (as the client does).
async fn pipe(s: TcpStream, manager: TunnelManager, id: u32, mut app_rx: tokio::sync::mpsc::Receiver<Bytes>, net_tx: tokio::sync::mpsc::Sender<Bytes>, mtu: usize, side: &'static str) {
    let (mut r, mut w) = s.into_split();
    let (up, down) = (Arc::new(AtomicU64::new(0)), Arc::new(AtomicU64::new(0)));
    let (up2, down2) = (up.clone(), down.clone());
    let a_to_t = tokio::spawn(async move {
        let mut buf = vec![0u8; mtu];
        loop {
            match r.read(&mut buf).await {
                Ok(0) | Err(_) => break,
                Ok(n) => { up2.fetch_add(n as u64, Relaxed); if net_tx.send(Bytes::copy_from_slice(&buf[..n])).await.is_err() { break } }
            }
        }
    });
    let t_to_a = tokio::spawn(async move {
        while let Some(d) = app_rx.recv().await { if w.write_all(&d).await.is_err() { break } down2.fetch_add(d.len() as u64, Relaxed); }
    });
    let local_done = tokio::select! { _ = a_to_t => true, _ = t_to_a => false };
    if local_done { manager.drain(id, DRAIN_TIMEOUT).await; }
    manager.close_tunnel(id).await;
    // the counters show at a glance which direction carried data (the "nothing comes back" case)
    log::info!("reverse tunnel {} closed ({} side): {} B read from the local socket, {} B delivered to it", id, side, up.load(Relaxed), down.load(Relaxed));
}

// ── Iran side: serve a tunnel the foreign side opened ────────────────────────

/// Send a verdict, let it be delivered (acknowledged) before the FIN, then close: a FIN that overtakes the
/// verdict would make the foreign side see "no answer" instead of the real reason.
async fn refuse(manager: &TunnelManager, id: u32, net_tx: tokio::sync::mpsc::Sender<Bytes>, why: &'static [u8]) {
    let _ = net_tx.send(Bytes::from_static(why)).await;
    drop(net_tx); // signal EOF to send_task so drain() returns as soon as the verdict is ACKed
    manager.drain(id, Duration::from_secs(5)).await;
    manager.close_tunnel(id).await;
}

/// Handle a SYN from the foreign side: accept it, check the destination against `reverse_allow`, dial, report,
/// pipe.  Anything not listed is refused without being dialed.
pub async fn serve_reverse_tunnel(syn: ShadowPacket, src_ip: Ipv4Addr, manager: TunnelManager, cfg: Arc<Config>) -> Result<()> {
    let Ok(_permit) = IRAN_SLOTS.try_acquire() else { return Ok(()) };      // over the limit: leave the SYN unanswered
    let (id, mut app_rx, net_tx) = manager.accept_syn(syn, src_ip).await.context("accept_syn")?;
    let meta = match tokio::time::timeout(NEGOTIATION_TIMEOUT, app_rx.recv()).await {
        Ok(Some(m)) => m,
        _ => { manager.close_tunnel(id).await; bail!("no CONNECT message on reverse tunnel {}", id); }
    };
    let meta = String::from_utf8_lossy(&meta).into_owned();
    let parsed = meta.strip_prefix("CONNECT ").and_then(|r| r.rsplit_once(':')).and_then(|(h, p)| p.trim().parse::<u16>().ok().map(|p| (h.to_string(), p)));
    let Some((host, port)) = parsed else { refuse(&manager, id, net_tx, b"ERR:denied").await; bail!("bad CONNECT message") };
    let kind = allow_kind(&cfg.reverse_allow, &host, port);
    if !valid_host(&host) || port == 0 || kind == Allow::No {
        log::warn!("reverse tunnel {}: destination {}:{} is not in reverse_allow - refused", id, host, port);
        refuse(&manager, id, net_tx, b"ERR:denied").await;
        return Ok(());
    }
    // a destination matched only by a wildcard may resolve to public addresses only (never Iran's own network)
    let target: Vec<SocketAddr> = if kind == Allow::Wild {
        match resolve_public(&host, port).await {
            Ok(v) => v,
            Err(e) => { log::warn!("reverse tunnel {}: {}:{} refused: {}", id, host, port, e); refuse(&manager, id, net_tx, b"ERR:denied").await; return Ok(()); }
        }
    } else {
        match tokio::time::timeout(DIAL_TIMEOUT, tokio::net::lookup_host((host.as_str(), port))).await {
            Ok(Ok(v)) => v.collect(),
            Ok(Err(e)) => { log::info!("reverse tunnel {}: cannot resolve {}: {}", id, host, e); refuse(&manager, id, net_tx, b"ERR:unreachable").await; return Ok(()); }
            Err(_) => { log::info!("reverse tunnel {}: resolve {} timed out", id, host); refuse(&manager, id, net_tx, b"ERR:timeout").await; return Ok(()); }
        }
    };
    let tcp = match tokio::time::timeout(DIAL_TIMEOUT, TcpStream::connect(&target[..])).await {
        Ok(Ok(s)) => s,
        Ok(Err(e)) => {
            let why: &'static [u8] = if e.kind() == std::io::ErrorKind::ConnectionRefused { b"ERR:refused" } else { b"ERR:unreachable" };
            log::info!("reverse tunnel {}: {}:{} could not be dialed: {}", id, host, port, e);
            refuse(&manager, id, net_tx, why).await;
            return Ok(());
        }
        Err(_) => { refuse(&manager, id, net_tx, b"ERR:timeout").await; return Ok(()); }
    };
    if net_tx.send(Bytes::from_static(b"OK")).await.is_err() { manager.close_tunnel(id).await; return Ok(()); }
    log::info!("reverse tunnel {} -> {}:{}", id, host, port);
    pipe(tcp, manager, id, app_rx, net_tx, cfg.mtu, "iran").await;
    Ok(())
}
