//! Reverse SOCKS5 (foreign -> Iran) over the real `TunnelManager` ARQ, back to back in one process.
//! The foreign side runs the SOCKS5 server and opens the tunnels; the Iran side accepts them, checks its
//! allowlist and dials.  Only the raw sockets are replaced by channels.

use std::net::{Ipv4Addr, SocketAddr};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::SeqCst};
use std::sync::Arc;
use std::time::Duration;

use bytes::Bytes;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

use crate::config::Config;
use crate::packet::{derive_key, ShadowPacket};
use crate::raw_socket::{OutPacket, RawSender};
use crate::reverse::{bind_reverse_socks, is_allowed, serve_reverse_socks, serve_reverse_tunnel};
use crate::tunnel::{PeerAddr, TunnelManager};

const KEY: &str = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";

fn cfg(is_server: bool, extra: &str) -> Arc<Config> {
    let toml = format!(
        r#"
real_ip = "10.0.0.{a}"
peer_real_ip = "10.0.0.{b}"
spoofed_ip = "8.8.8.{a}"
peer_spoofed_ip = "8.8.8.{b}"
data_port = 40001
icmp_id = 4242
pre_shared_key = "{KEY}"
interface = "lo"
socks5_port = 1080
{extra}
"#,
        a = if is_server { 2 } else { 1 },
        b = if is_server { 1 } else { 2 },
    );
    Arc::new(toml::from_str(&toml).expect("config"))
}

fn peer(is_server: bool) -> PeerAddr {
    PeerAddr {
        local_spoof: Ipv4Addr::new(8, 8, 8, if is_server { 2 } else { 1 }),
        peer_real:   Ipv4Addr::new(10, 0, 0, if is_server { 1 } else { 2 }),
        data_port:   40001,
        icmp_id:     4242,
        is_server,
    }
}

fn pattern(n: usize, salt: u8) -> Vec<u8> {
    (0..n).map(|i| (((i as u64).wrapping_mul(2654435761) >> 13) as u8) ^ salt).collect()
}

/// A TCP echo server; counts accepted connections.
async fn echo() -> (SocketAddr, Arc<AtomicU64>) {
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    let n = Arc::new(AtomicU64::new(0));
    let n2 = n.clone();
    tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = l.accept().await else { return };
            n2.fetch_add(1, SeqCst);
            tokio::spawn(async move {
                let mut buf = vec![0u8; 16 * 1024];
                loop {
                    match s.read(&mut buf).await {
                        Ok(0) | Err(_) => return,
                        Ok(k) => { if s.write_all(&buf[..k]).await.is_err() { return } }
                    }
                }
            });
        }
    });
    (addr, n)
}

struct Rig { socks: SocketAddr, cut: Arc<AtomicBool>, client: TunnelManager, server: TunnelManager }

async fn rig(server_extra: &str, client_extra: &str) -> Rig {
    let (c_tx, mut c_rx) = RawSender::test_channel();
    let (s_tx, mut s_rx) = RawSender::test_channel();
    let (scfg, ccfg) = (cfg(true, server_extra), cfg(false, client_extra));
    let client = TunnelManager::new(c_tx, peer(false), ccfg.clone());
    let server = TunnelManager::new(s_tx, peer(true), scfg.clone());
    let key = derive_key(KEY);
    let cut = Arc::new(AtomicBool::new(false));
    // client -> server
    {
        let (srv, cut, key) = (server.clone(), cut.clone(), key.clone());
        tokio::spawn(async move {
            while let Some(out) = c_rx.recv().await {
                if cut.load(SeqCst) { continue; }
                let payload = match out { OutPacket::Udp { payload, .. } | OutPacket::Icmp { payload, .. } | OutPacket::IcmpReply { payload, .. } => payload };
                let Ok(pkt) = ShadowPacket::decode_authenticated(payload, &key) else { continue };
                let _ = srv.handle_incoming(Ipv4Addr::new(8, 8, 8, 1), pkt).await;
            }
        });
    }
    // server -> client; a SYN from the server is a reverse tunnel for the Iran side to serve
    {
        let (cli, cut, key, ccfg) = (client.clone(), cut.clone(), key.clone(), ccfg.clone());
        tokio::spawn(async move {
            while let Some(out) = s_rx.recv().await {
                if cut.load(SeqCst) { continue; }
                let payload = match out { OutPacket::Udp { payload, .. } | OutPacket::Icmp { payload, .. } | OutPacket::IcmpReply { payload, .. } => payload };
                let Ok(pkt) = ShadowPacket::decode_authenticated(payload, &key) else { continue };
                if let Ok(Some((syn, ip))) = cli.handle_incoming(Ipv4Addr::new(8, 8, 8, 2), pkt).await {
                    let (m, c) = (cli.clone(), ccfg.clone());
                    tokio::spawn(async move { let _ = serve_reverse_tunnel(syn, ip, m, c).await; });
                }
            }
        });
    }
    for m in [client.clone(), server.clone()] {
        tokio::spawn(async move { let mut iv = tokio::time::interval(Duration::from_millis(100)); loop { iv.tick().await; let _ = m.tick().await; } });
    }
    let l = bind_reverse_socks(&scfg).await.expect("bind reverse socks");
    let socks = l.local_addr().unwrap();
    tokio::spawn(serve_reverse_socks(l, scfg, server.clone()));
    Rig { socks, cut, client, server }
}

/// Minimal SOCKS5 client; Err(code) is the SOCKS reply code (or 0xFF/0xFE for auth failures).
async fn socks_connect(addr: SocketAddr, host: &str, port: u16, auth: Option<(&str, &str)>) -> Result<TcpStream, u8> {
    let mut s = TcpStream::connect(addr).await.map_err(|_| 0xFDu8)?;
    s.write_all(if auth.is_some() { &[5, 2, 0, 2][..] } else { &[5, 1, 0][..] }).await.map_err(|_| 0xFDu8)?;
    let mut r = [0u8; 2];
    s.read_exact(&mut r).await.map_err(|_| 0xFDu8)?;
    if r[1] == 0xFF { return Err(0xFF); }
    if r[1] == 2 {
        let (u, p) = auth.ok_or(0xFEu8)?;
        let mut m = vec![1u8, u.len() as u8];
        m.extend_from_slice(u.as_bytes());
        m.push(p.len() as u8);
        m.extend_from_slice(p.as_bytes());
        s.write_all(&m).await.map_err(|_| 0xFDu8)?;
        let mut a = [0u8; 2];
        s.read_exact(&mut a).await.map_err(|_| 0xFEu8)?;
        if a[1] != 0 { return Err(0xFE); }
    }
    let mut q = vec![5u8, 1, 0, 3, host.len() as u8];
    q.extend_from_slice(host.as_bytes());
    q.extend_from_slice(&port.to_be_bytes());
    s.write_all(&q).await.map_err(|_| 0xFDu8)?;
    let mut h = [0u8; 10];
    s.read_exact(&mut h).await.map_err(|_| 0xFDu8)?;
    if h[1] != 0 { return Err(h[1]); }
    Ok(s)
}

async fn roundtrip(s: TcpStream, data: Vec<u8>, secs: u64) -> Vec<u8> {
    let (mut r, mut w) = s.into_split();
    let d2 = data.clone();
    let wr = tokio::spawn(async move { let _ = w.write_all(&d2).await; w });
    let mut got = Vec::with_capacity(data.len());
    let mut buf = vec![0u8; 32 * 1024];
    let end = tokio::time::Instant::now() + Duration::from_secs(secs);
    while got.len() < data.len() && tokio::time::Instant::now() < end {
        match tokio::time::timeout(Duration::from_millis(500), r.read(&mut buf)).await {
            Ok(Ok(0)) | Ok(Err(_)) => break,
            Ok(Ok(n)) => got.extend_from_slice(&buf[..n]),
            Err(_) => {}
        }
    }
    let _ = wr.await;
    got
}

fn allow(a: SocketAddr) -> String { format!("reverse_allow = [\"{}\"]", a) }
const LISTEN: &str = "reverse_socks_listen = \"127.0.0.1:0\"";

// ── tests ────────────────────────────────────────────────────────────────────

#[test]
fn allowlist_matching() {
    let a = vec!["127.0.0.1:8000".to_string(), "Panel.Example.com:443".to_string()];
    assert!(is_allowed(&a, "127.0.0.1", 8000));
    assert!(is_allowed(&a, "panel.example.com", 443));
    assert!(!is_allowed(&a, "127.0.0.1", 8001));
    assert!(!is_allowed(&a, "127.0.0.2", 8000));
    assert!(!is_allowed(&a, "evil.com", 443));
    assert!(!is_allowed(&[], "127.0.0.1", 8000), "an empty list allows nothing");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn socks_handshake_without_auth_and_with_auth() {
    let (e, _) = echo().await;
    let r = rig(LISTEN, &allow(e)).await;
    let s = socks_connect(r.socks, "127.0.0.1", e.port(), None).await.expect("no-auth CONNECT");
    assert_eq!(roundtrip(s, b"hello".to_vec(), 10).await, b"hello");
    // credentials configured: no-auth is refused, a wrong password too, the right one works
    let r2 = rig(&format!("{LISTEN}\nreverse_socks_user = \"bob\"\nreverse_socks_pass = \"s3cret\""), &allow(e)).await;
    assert_eq!(socks_connect(r2.socks, "127.0.0.1", e.port(), None).await.unwrap_err(), 0xFF);
    assert_eq!(socks_connect(r2.socks, "127.0.0.1", e.port(), Some(("bob", "wrong"))).await.unwrap_err(), 0xFE);
    let s = socks_connect(r2.socks, "127.0.0.1", e.port(), Some(("bob", "s3cret"))).await.expect("authenticated");
    assert_eq!(roundtrip(s, b"hi".to_vec(), 10).await, b"hi");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn destinations_outside_the_allowlist_are_rejected_and_never_dialed() {
    let (e, _) = echo().await;
    let (other, other_hits) = echo().await;                       // reachable, but not in the allowlist
    let r = rig(LISTEN, &allow(e)).await;
    let err = socks_connect(r.socks, "127.0.0.1", other.port(), None).await.unwrap_err();
    assert_eq!(err, 0x02, "connection not allowed by ruleset");
    let err = socks_connect(r.socks, "203.0.113.9", 80, None).await.unwrap_err();
    assert_eq!(err, 0x02);
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(other_hits.load(SeqCst), 0, "the Iran side must not dial a destination that is not listed");
    // an empty allowlist (feature half-configured) rejects everything
    let r2 = rig(LISTEN, "").await;
    assert_eq!(socks_connect(r2.socks, "127.0.0.1", e.port(), None).await.unwrap_err(), 0x02);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_closed_destination_gives_connection_refused() {
    let dead = { let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap(); l.local_addr().unwrap() };
    let r = rig(LISTEN, &allow(dead)).await;
    assert_eq!(socks_connect(r.socks, "127.0.0.1", dead.port(), None).await.unwrap_err(), 0x05);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn large_transfer_is_byte_exact() {
    let (e, _) = echo().await;
    let r = rig(LISTEN, &allow(e)).await;
    let s = socks_connect(r.socks, "127.0.0.1", e.port(), None).await.unwrap();
    let data = pattern(3_000_000, 0x5A);
    let got = roundtrip(s, data.clone(), 60).await;
    assert_eq!(got.len(), data.len());
    assert!(got == data, "bytes differ");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn concurrent_connections_do_not_mix() {
    let (e, hits) = echo().await;
    let r = rig(LISTEN, &allow(e)).await;
    let mut jobs = Vec::new();
    for i in 0..20u8 {
        let socks = r.socks;
        jobs.push(tokio::spawn(async move {
            let s = socks_connect(socks, "127.0.0.1", e.port(), None).await.expect("connect");
            let d = pattern(100_000 + i as usize * 1000, i);
            roundtrip(s, d.clone(), 60).await == d
        }));
    }
    for j in jobs { assert!(j.await.unwrap(), "a stream got wrong bytes"); }
    assert_eq!(hits.load(SeqCst), 20);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_short_blackout_mid_stream_is_repaired_by_the_arq() {
    let (e, _) = echo().await;
    let r = rig(LISTEN, &allow(e)).await;
    let s = socks_connect(r.socks, "127.0.0.1", e.port(), None).await.unwrap();
    let data = pattern(1_000_000, 0x33);
    let cut = r.cut.clone();
    tokio::spawn(async move { tokio::time::sleep(Duration::from_millis(150)).await; cut.store(true, SeqCst); tokio::time::sleep(Duration::from_millis(1200)).await; cut.store(false, SeqCst); });
    let got = roundtrip(s, data.clone(), 60).await;
    assert!(got == data, "a 1.2 s tunnel outage must not corrupt or lose data (got {} of {})", got.len(), data.len());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_dropped_tunnel_ends_the_stream_cleanly_and_new_connections_work_after_it() {
    let (e, hits) = echo().await;
    // give up quickly so the test does not wait for the default retry schedule
    let extra = "max_retries = 1\nrto_min_ms = 20";
    let r = rig(&format!("{LISTEN}\n{extra}"), &format!("{}\n{extra}", allow(e))).await;
    let mut s = socks_connect(r.socks, "127.0.0.1", e.port(), None).await.unwrap();
    s.write_all(&pattern(4000, 1)).await.unwrap();
    r.cut.store(true, SeqCst);                                  // the tunnel dies for good (for this session)
    let _ = s.write_all(&pattern(200_000, 2)).await;
    let mut buf = vec![0u8; 1 << 16];
    let end = tokio::time::Instant::now() + Duration::from_secs(30);
    let mut closed = false;
    while tokio::time::Instant::now() < end {
        match tokio::time::timeout(Duration::from_millis(500), s.read(&mut buf)).await {
            Ok(Ok(0)) | Ok(Err(_)) => { closed = true; break; }
            Ok(Ok(_)) => {}
            Err(_) => {}
        }
    }
    assert!(closed, "the SOCKS client must see the stream end, not hang");
    r.cut.store(false, SeqCst);                                 // the path is back: a NEW connection works
    let s2 = socks_connect(r.socks, "127.0.0.1", e.port(), None).await.expect("reconnect");
    assert_eq!(roundtrip(s2, b"again".to_vec(), 15).await, b"again");
    assert!(hits.load(SeqCst) >= 2);
    let _ = (&r.client, &r.server);
}

/// Every connection must give its concurrency slot back (SOCKS server and Iran side both cap at 256): more
/// sequential connections than slots only work if nothing leaks.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn slots_are_released_so_many_sequential_connections_keep_working() {
    let (e, hits) = echo().await;
    let r = rig(LISTEN, &allow(e)).await;
    for batch in 0..28u8 {
        let mut jobs = Vec::new();
        for i in 0..10u8 {
            let socks = r.socks;
            jobs.push(tokio::spawn(async move {
                let s = socks_connect(socks, "127.0.0.1", e.port(), None).await.expect("connect");
                let d = vec![batch ^ i; 300];
                roundtrip(s, d.clone(), 30).await == d
            }));
        }
        for j in jobs { assert!(j.await.unwrap()); }
    }
    assert_eq!(hits.load(SeqCst), 280);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_local_client_that_goes_away_closes_the_dialed_connection() {
    let (e, _) = echo().await;
    // a destination that reports when its connection ends
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let dest = l.local_addr().unwrap();
    let ended = Arc::new(AtomicBool::new(false));
    let e2 = ended.clone();
    tokio::spawn(async move {
        let (mut s, _) = l.accept().await.unwrap();
        let mut b = [0u8; 64];
        loop { match s.read(&mut b).await { Ok(0) | Err(_) => { e2.store(true, SeqCst); return } Ok(_) => {} } }
    });
    let r = rig(LISTEN, &format!("reverse_allow = [\"{}\", \"{}\"]", e, dest)).await;
    let mut s = socks_connect(r.socks, "127.0.0.1", dest.port(), None).await.unwrap();
    s.write_all(b"x").await.unwrap();
    drop(s);
    let t = tokio::time::Instant::now();
    while !ended.load(SeqCst) && t.elapsed() < Duration::from_secs(20) { tokio::time::sleep(Duration::from_millis(100)).await; }
    assert!(ended.load(SeqCst), "the Iran side must close the dialed socket when the foreign client leaves");
    let _ = Bytes::new();
}

// ── wildcard entries: an exit in Iran for public destinations, never for Iran's own network ──

#[test]
fn wildcard_patterns() {
    let all = vec!["*".to_string()];
    assert!(is_allowed(&all, "anything.example", 443) && is_allowed(&all, "8.8.8.8", 1));
    let p443 = vec!["*:443".to_string()];
    assert!(is_allowed(&p443, "a.example", 443) && !is_allowed(&p443, "a.example", 80));
    let host = vec!["site.example:*".to_string()];
    assert!(is_allowed(&host, "SITE.example", 8080) && !is_allowed(&host, "other.example", 8080));
    assert!(!is_allowed(&["*:*x".to_string()], "a", 1), "garbage never matches");
}

#[test]
fn only_public_addresses_count_as_public() {
    use crate::reverse::is_public_ip;
    for ok in ["93.184.216.34", "8.8.8.8", "2606:4700:4700::1111"] {
        assert!(is_public_ip(ok.parse().unwrap()), "{ok} should be public");
    }
    for bad in ["127.0.0.1", "10.1.2.3", "172.16.0.9", "192.168.1.1", "169.254.1.1", "100.64.0.1", "0.0.0.0", "224.0.0.1",
                "255.255.255.255", "192.0.2.1", "198.18.0.1", "::1", "fe80::1", "fd00::1", "::", "::ffff:127.0.0.1", "::ffff:10.0.0.1"] {
        assert!(!is_public_ip(bad.parse().unwrap()), "{bad} must not be public");
    }
}

#[tokio::test]
async fn resolve_public_filters_what_a_name_points_to() {
    use crate::reverse::resolve_public;
    assert_eq!(resolve_public("93.184.216.34", 80).await.unwrap().len(), 1);
    assert!(resolve_public("127.0.0.1", 80).await.is_err());
    assert!(resolve_public("localhost", 80).await.is_err(), "a name that points at loopback is refused too");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_wildcard_never_reaches_loopback_or_private_ranges_but_an_explicit_entry_does() {
    let (e, hits) = echo().await;
    let r = rig(LISTEN, "reverse_allow = [\"*\"]").await;
    for (h, p) in [("127.0.0.1", e.port()), ("localhost", e.port()), ("10.1.2.3", 80), ("192.168.1.1", 80)] {
        assert_eq!(socks_connect(r.socks, h, p, None).await.unwrap_err(), 0x02, "{h}");
    }
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert_eq!(hits.load(SeqCst), 0, "the wildcard must not open Iran's own network");
    // listing the destination explicitly (next to the wildcard) is the operator's decision and works
    let r2 = rig(LISTEN, &format!("reverse_allow = [\"*\", \"{}\"]", e)).await;
    let s = socks_connect(r2.socks, "127.0.0.1", e.port(), None).await.expect("explicit entry");
    assert_eq!(roundtrip(s, b"ok".to_vec(), 10).await, b"ok");
}
