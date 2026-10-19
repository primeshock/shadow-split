//! Split-mode (SOCKS5 uplink) tests: a real localhost TCP uplink, an in-process
//! mock SOCKS5 proxy, and the real `TunnelManager` ARQ on both ends.  The
//! spoofed downlink is replaced by a channel with optional loss / reordering.

use std::net::{Ipv4Addr, SocketAddr};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::SeqCst};
use std::sync::Arc;
use std::time::{Duration, Instant};

use bytes::Bytes;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{broadcast, mpsc};

use crate::config::Config;
use crate::packet::{derive_key, ShadowPacket};
use crate::raw_socket::{OutPacket, RawSender};
use crate::socks5_client::{connect_via, UplinkError};
use crate::tunnel::{PeerAddr, TunnelManager};
use crate::uplink::{self, UplinkClientOpts, UplinkServerStats, UplinkStats};

const KEY: &str = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";
const BAD_KEY: &str = "ffeeddccbbaa99887766554433221100ffeeddccbbaa99887766554433221100";

fn pattern(n: usize) -> Vec<u8> {
    (0..n).map(|i| ((i as u64).wrapping_mul(2654435761) >> 13) as u8).collect()
}

fn cfg(is_server: bool) -> Arc<Config> {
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

// ── mock SOCKS5 proxy ────────────────────────────────────────────────────────

struct MockProxy {
    addr:     SocketAddr,
    stall:    Arc<AtomicBool>,
    #[allow(dead_code)]
    accepted: Arc<AtomicU64>,
    kill:     broadcast::Sender<()>,
}

impl MockProxy {
    async fn start(auth: Option<(&'static str, &'static str)>) -> Self {
        let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = l.local_addr().unwrap();
        let stall = Arc::new(AtomicBool::new(false));
        let accepted = Arc::new(AtomicU64::new(0));
        let (kill, _) = broadcast::channel(4);
        let (st, ac, kl) = (stall.clone(), accepted.clone(), kill.clone());
        tokio::spawn(async move {
            loop {
                let Ok((s, _)) = l.accept().await else { return };
                ac.fetch_add(1, SeqCst);
                tokio::spawn(proxy_conn(s, auth, st.clone(), kl.subscribe()));
            }
        });
        Self { addr, stall, accepted, kill }
    }
    fn kill_all(&self) { let _ = self.kill.send(()); }
}

async fn proxy_conn(c: TcpStream, auth: Option<(&'static str, &'static str)>, stall: Arc<AtomicBool>, mut kill: broadcast::Receiver<()>) {
    let _ = proxy_conn_inner(c, auth, stall, &mut kill).await;
}

async fn proxy_conn_inner(mut c: TcpStream, auth: Option<(&'static str, &'static str)>, stall: Arc<AtomicBool>, kill: &mut broadcast::Receiver<()>) -> std::io::Result<()> {
    let mut g = [0u8; 2];
    c.read_exact(&mut g).await?;
    let mut m = vec![0u8; g[1] as usize];
    c.read_exact(&mut m).await?;
    if let Some((u, p)) = auth {
        if !m.contains(&2) { c.write_all(&[5, 0xFF]).await?; return Ok(()); }
        c.write_all(&[5, 2]).await?;
        let mut h = [0u8; 2];
        c.read_exact(&mut h).await?;
        let mut ub = vec![0u8; h[1] as usize];
        c.read_exact(&mut ub).await?;
        let mut pl = [0u8; 1];
        c.read_exact(&mut pl).await?;
        let mut pb = vec![0u8; pl[0] as usize];
        c.read_exact(&mut pb).await?;
        if ub != u.as_bytes() || pb != p.as_bytes() { c.write_all(&[1, 1]).await?; return Ok(()); }
        c.write_all(&[1, 0]).await?;
    } else {
        c.write_all(&[5, 0]).await?;
    }
    let mut r = [0u8; 4];
    c.read_exact(&mut r).await?;
    let host = match r[3] {
        1 => { let mut a = [0u8; 4]; c.read_exact(&mut a).await?; Ipv4Addr::from(a).to_string() }
        3 => { let mut l = [0u8; 1]; c.read_exact(&mut l).await?; let mut n = vec![0u8; l[0] as usize]; c.read_exact(&mut n).await?; String::from_utf8_lossy(&n).into_owned() }
        _ => return Ok(()),
    };
    let mut pt = [0u8; 2];
    c.read_exact(&mut pt).await?;
    let port = u16::from_be_bytes(pt);
    let t = match TcpStream::connect((host.as_str(), port)).await {
        Ok(t) => t,
        Err(_) => { c.write_all(&[5, 5, 0, 1, 0, 0, 0, 0, 0, 0]).await?; return Ok(()); }
    };
    c.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).await?;
    let (mut cr, mut cw) = c.into_split();
    let (mut tr, mut tw) = t.into_split();
    let mut a = tokio::spawn(async move {
        let mut buf = vec![0u8; 16384];
        loop {
            while stall.load(SeqCst) { tokio::time::sleep(Duration::from_millis(10)).await; }
            match cr.read(&mut buf).await { Ok(0) | Err(_) => break, Ok(n) => if tw.write_all(&buf[..n]).await.is_err() { break } }
        }
    });
    let mut b = tokio::spawn(async move { let _ = tokio::io::copy(&mut tr, &mut cw).await; });
    tokio::select! { _ = kill.recv() => {}, _ = &mut a => {}, _ = &mut b => {} }
    a.abort();
    b.abort();
    Ok(())
}

// ── rig: client manager --uplink--> server manager, spoofed downlink in-process

struct Rig {
    client:  TunnelManager,
    server:  TunnelManager,
    ustats:  Arc<UplinkStats>,
    sstats:  Arc<UplinkServerStats>,
    proxy:   Option<MockProxy>,
    acc_rx:  mpsc::Receiver<(u32, mpsc::Receiver<Bytes>, mpsc::Sender<Bytes>)>,
    raw:     RawSender,
}

struct RigOpts { conns: usize, loss_permille: u64, reorder_permille: u64, via_proxy: bool, client_key: &'static str, dead_after_ms: u64 }
impl Default for RigOpts {
    fn default() -> Self { Self { conns: 2, loss_permille: 0, reorder_permille: 0, via_proxy: true, client_key: KEY, dead_after_ms: 6000 } }
}

async fn rig(o: RigOpts) -> Rig {
    let key = derive_key(KEY);
    // server side: uplink listener -> dispatcher -> manager
    let (s_tx, mut s_rx) = RawSender::test_channel();
    let server = TunnelManager::new(s_tx, peer(true), cfg(true));
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let uport = l.local_addr().unwrap().port();
    let sstats = Arc::new(UplinkServerStats::default());
    let (up_tx, mut up_rx) = mpsc::channel::<(Ipv4Addr, ShadowPacket)>(1024);
    tokio::spawn(uplink::serve_uplink(l, key.clone(), Ipv4Addr::new(10, 0, 0, 1), up_tx, sstats.clone()));
    let (acc_tx, acc_rx) = mpsc::channel(64);
    let srv = server.clone();
    tokio::spawn(async move {
        while let Some((src, pkt)) = up_rx.recv().await {
            if let Ok(Some((syn, ip))) = srv.handle_incoming(src, pkt).await {
                if let Ok(t) = srv.accept_syn(syn, ip).await { let _ = acc_tx.send(t).await; }
            }
        }
    });
    // client side: uplink mux as the sender
    let proxy = if o.via_proxy { Some(MockProxy::start(None).await) } else { None };
    let mut opts = UplinkClientOpts::new(
        proxy.as_ref().map(|p| p.addr.to_string()).unwrap_or_default(),
        "127.0.0.1".into(), uport, o.conns, derive_key(o.client_key));
    opts.dead_after = Duration::from_millis(o.dead_after_ms);
    opts.ping_every = Duration::from_millis((o.dead_after_ms / 3).max(100));
    let (raw, ustats) = uplink::spawn_client(opts);
    let client = TunnelManager::new(raw.clone(), peer(false), cfg(false));
    // spoofed downlink: server -> client with loss / reordering
    let (c2, k2) = (client.clone(), key.clone());
    let (loss, reorder) = (o.loss_permille, o.reorder_permille);
    tokio::spawn(async move {
        let mut rng = 0x1234_5678_9abc_def0u64;
        let mut next = move || { rng = rng.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407); (rng >> 33) % 1000 };
        while let Some(out) = s_rx.recv().await {
            let payload = match out { OutPacket::Udp { payload, .. } | OutPacket::Icmp { payload, .. } | OutPacket::IcmpReply { payload, .. } => payload };
            if next() < loss { continue; }
            let Ok(pkt) = ShadowPacket::decode_authenticated(payload, &k2) else { continue };
            let c3 = c2.clone();
            if next() < reorder {
                tokio::spawn(async move { tokio::time::sleep(Duration::from_millis(5 + next_small())).await; let _ = c3.handle_incoming(Ipv4Addr::new(8, 8, 8, 2), pkt).await; });
            } else {
                let _ = c3.handle_incoming(Ipv4Addr::new(8, 8, 8, 2), pkt).await;
            }
        }
    });
    for m in [client.clone(), server.clone()] {
        tokio::spawn(async move { let mut iv = tokio::time::interval(Duration::from_millis(100)); loop { iv.tick().await; let _ = m.tick().await; } });
    }
    Rig { client, server, ustats, sstats, proxy, acc_rx, raw }
}

fn next_small() -> u64 { rand::random::<u64>() % 20 }

async fn wait_connected(r: &Rig, n: u32) {
    let t = Instant::now();
    while r.ustats.connected.load(SeqCst) < n && t.elapsed() < Duration::from_secs(10) { tokio::time::sleep(Duration::from_millis(20)).await; }
    assert!(r.ustats.connected.load(SeqCst) >= n, "uplink connections did not come up");
}

async fn collect(rx: &mut mpsc::Receiver<Bytes>, total: usize, secs: u64) -> Vec<u8> {
    let mut got = Vec::with_capacity(total);
    let end = Instant::now() + Duration::from_secs(secs);
    while got.len() < total && Instant::now() < end {
        if let Ok(Some(b)) = tokio::time::timeout(Duration::from_millis(300), rx.recv()).await { got.extend_from_slice(&b); }
    }
    got
}

async fn send_all(tx: mpsc::Sender<Bytes>, data: Vec<u8>) {
    for c in data.chunks(16 * 1024) { if tx.send(Bytes::copy_from_slice(c)).await.is_err() { break; } }
}

// ── tests ────────────────────────────────────────────────────────────────────

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn download_is_byte_exact_with_downlink_loss_and_reorder() {
    let mut r = rig(RigOpts { loss_permille: 50, reorder_permille: 100, ..Default::default() }).await;
    wait_connected(&r, 2).await;
    let (id, mut app_rx, _net_tx) = r.client.open_tunnel().await.unwrap();
    assert!(r.client.wait_established(id, Duration::from_secs(10)).await, "handshake over the uplink");
    let (_sid, _s_app, s_net) = r.acc_rx.recv().await.unwrap();
    let data = pattern(300_000);
    tokio::spawn(send_all(s_net, data.clone()));
    let got = collect(&mut app_rx, data.len(), 40).await;
    assert_eq!(got.len(), data.len());
    assert!(got == data, "bytes differ");
    assert!(r.ustats.bytes_proxy.load(SeqCst) > 0);
    let _ = (&r.server, &r.raw);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn upload_is_byte_exact_with_and_without_proxy() {
    for via_proxy in [true, false] {
        let mut r = rig(RigOpts { via_proxy, ..Default::default() }).await;
        wait_connected(&r, 2).await;
        let (id, _app_rx, net_tx) = r.client.open_tunnel().await.unwrap();
        assert!(r.client.wait_established(id, Duration::from_secs(10)).await);
        let (_sid, mut s_app, _s_net) = r.acc_rx.recv().await.unwrap();
        let data = pattern(200_000);
        tokio::spawn(send_all(net_tx, data.clone()));
        let got = collect(&mut s_app, data.len(), 30).await;
        assert!(got == data, "upload differs (via_proxy={})", via_proxy);
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn uplink_cut_mid_transfer_reconnects_and_finishes() {
    let mut r = rig(RigOpts::default()).await;
    wait_connected(&r, 2).await;
    let (id, _app_rx, net_tx) = r.client.open_tunnel().await.unwrap();
    assert!(r.client.wait_established(id, Duration::from_secs(10)).await);
    let (_sid, mut s_app, _s_net) = r.acc_rx.recv().await.unwrap();
    let data = pattern(400_000);
    tokio::spawn(send_all(net_tx, data.clone()));
    tokio::time::sleep(Duration::from_millis(80)).await;
    r.proxy.as_ref().unwrap().kill_all();
    let got = collect(&mut s_app, data.len(), 40).await;
    assert!(got == data, "transfer must survive a cut uplink (got {} of {})", got.len(), data.len());
    assert!(r.ustats.reconnects.load(SeqCst) >= 1, "a reconnect must be counted");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn wrong_psk_is_rejected() {
    let r = rig(RigOpts { client_key: BAD_KEY, ..Default::default() }).await;
    tokio::time::sleep(Duration::from_millis(1500)).await;
    assert_eq!(r.ustats.connected.load(SeqCst), 0, "a client with the wrong key must not get a connection");
    assert!(r.sstats.auth_failed.load(SeqCst) >= 1);
    assert_eq!(r.sstats.frames_rx.load(SeqCst), 0);
    let (id, _a, _n) = r.client.open_tunnel().await.unwrap();
    assert!(!r.client.wait_established(id, Duration::from_millis(800)).await);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn replayed_hello_cannot_authenticate() {
    let key = derive_key(KEY);
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = l.local_addr().unwrap();
    let sstats = Arc::new(UplinkServerStats::default());
    let (up_tx, mut up_rx) = mpsc::channel(16);
    tokio::spawn(uplink::serve_uplink(l, key.clone(), Ipv4Addr::new(10, 0, 0, 1), up_tx, sstats.clone()));
    let cn = [7u8; 16];
    let hello = uplink::hello_bytes(&key, &cn);
    // first (legitimate-looking) attempt: take the challenge, answer correctly
    let mut a = TcpStream::connect(addr).await.unwrap();
    a.write_all(&hello).await.unwrap();
    let mut ch1 = [0u8; 48];
    a.read_exact(&mut ch1).await.unwrap();
    let proof1 = uplink::proof_tag(&key, &ch1[..16], &cn);
    // an eavesdropper replays the identical HELLO on a new connection ...
    let mut b = TcpStream::connect(addr).await.unwrap();
    b.write_all(&hello).await.unwrap();
    let mut ch2 = [0u8; 48];
    b.read_exact(&mut ch2).await.unwrap();
    assert_ne!(ch1[..16], ch2[..16], "the server nonce must be fresh per connection");
    // ... and replays the old proof: it must fail
    b.write_all(&proof1).await.unwrap();
    let mut buf = [0u8; 1];
    let r = tokio::time::timeout(Duration::from_secs(3), b.read(&mut buf)).await.expect("server must close");
    assert!(matches!(r, Ok(0) | Err(_)), "replayed proof must not be acknowledged");
    assert!(sstats.auth_failed.load(SeqCst) >= 1);
    // the genuine connection still completes
    a.write_all(&proof1).await.unwrap();
    a.read_exact(&mut buf).await.unwrap();
    assert_eq!(buf[0], 1);
    drop(up_rx.try_recv());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn proxy_errors_are_precise() {
    // proxy port closed
    let dead = { let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap(); l.local_addr().unwrap() };
    let e = connect_via(&dead.to_string(), None, "127.0.0.1", 9, Duration::from_secs(3)).await.unwrap_err();
    assert!(matches!(e, UplinkError::ProxyUnreachable(_)), "{e}");
    // proxy wants credentials
    let p = MockProxy::start(Some(("user", "pass"))).await;
    let e = connect_via(&p.addr.to_string(), Some(("user", "WRONG")), "127.0.0.1", 9, Duration::from_secs(3)).await.unwrap_err();
    assert!(matches!(e, UplinkError::ProxyAuthFailed), "{e}");
    let e = connect_via(&p.addr.to_string(), None, "127.0.0.1", 9, Duration::from_secs(3)).await.unwrap_err();
    assert!(matches!(e, UplinkError::ProxyAuthFailed), "{e}");
    // right credentials, but the server port is closed
    let e = connect_via(&p.addr.to_string(), Some(("user", "pass")), "127.0.0.1", dead.port(), Duration::from_secs(3)).await.unwrap_err();
    assert!(matches!(e, UplinkError::ServerPortClosed), "{e}");
    // right credentials, open port
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = l.local_addr().unwrap().port();
    tokio::spawn(async move { let _ = l.accept().await; tokio::time::sleep(Duration::from_secs(2)).await; });
    connect_via(&p.addr.to_string(), Some(("user", "pass")), "127.0.0.1", port, Duration::from_secs(3)).await.expect("connect through proxy");
    // a proxy that accepts but never answers
    let silent = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let sa = silent.local_addr().unwrap();
    tokio::spawn(async move { let (_s, _) = silent.accept().await.unwrap(); tokio::time::sleep(Duration::from_secs(5)).await; });
    let e = connect_via(&sa.to_string(), None, "127.0.0.1", 9, Duration::from_millis(400)).await.unwrap_err();
    assert!(matches!(e, UplinkError::ProxyTimeout), "{e}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn proxy_down_backs_off_and_never_blocks_senders() {
    let dead = { let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap(); l.local_addr().unwrap() };
    let opts = UplinkClientOpts::new(dead.to_string(), "127.0.0.1".into(), 9, 2, derive_key(KEY));
    let (raw, st) = uplink::spawn_client(opts);
    let t = Instant::now();
    for i in 0..20_000u32 {
        let mut b = vec![0u8; 100];
        b[6..10].copy_from_slice(&i.to_be_bytes());
        raw.send(OutPacket::Udp { src_ip: Ipv4Addr::LOCALHOST, dst_ip: Ipv4Addr::LOCALHOST, src_port: 1, dst_port: 1, payload: Bytes::from(b) }).await.unwrap();
    }
    assert!(t.elapsed() < Duration::from_secs(5), "senders must not block while the proxy is down");
    tokio::time::sleep(Duration::from_millis(2200)).await;
    let n = st.connect_failures.load(SeqCst);
    assert!((2..=14).contains(&n), "exponential backoff expected, got {} attempts in ~2.2 s", n);
    assert_eq!(st.connected.load(SeqCst), 0);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn stalled_stream_drops_instead_of_growing_and_recovers() {
    let r = rig(RigOpts { conns: 1, dead_after_ms: 1500, ..Default::default() }).await;
    wait_connected(&r, 1).await;
    r.proxy.as_ref().unwrap().stall.store(true, SeqCst);
    let t = Instant::now();
    for i in 0..60_000u32 {
        let mut b = vec![0u8; 1400];
        b[6..10].copy_from_slice(&i.to_be_bytes());
        r.raw.send(OutPacket::Udp { src_ip: Ipv4Addr::LOCALHOST, dst_ip: Ipv4Addr::LOCALHOST, src_port: 1, dst_port: 1, payload: Bytes::from(b) }).await.unwrap();
    }
    assert!(t.elapsed() < Duration::from_secs(20), "a stalled proxy must not block the senders");
    assert!(r.ustats.dropped.load(SeqCst) > 0, "excess frames must be dropped (ARQ resends), not queued without bound");
    // the stall is noticed within seconds and the connection is rebuilt
    r.proxy.as_ref().unwrap().stall.store(false, SeqCst);
    let t = Instant::now();
    while r.ustats.reconnects.load(SeqCst) < 1 && t.elapsed() < Duration::from_secs(10) { tokio::time::sleep(Duration::from_millis(50)).await; }
    assert!(r.ustats.reconnects.load(SeqCst) >= 1, "dead stream must be detected in seconds");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn many_tunnels_spread_over_the_connections() {
    let mut r = rig(RigOpts { conns: 3, ..Default::default() }).await;
    wait_connected(&r, 3).await;
    let mut jobs = Vec::new();
    for _ in 0..24 {
        let (id, _app_rx, net_tx) = r.client.open_tunnel().await.unwrap();
        assert!(r.client.wait_established(id, Duration::from_secs(10)).await);
        let (sid, mut s_app, _s_net) = r.acc_rx.recv().await.unwrap();
        let data = pattern(20_000 + (id as usize % 1000));
        let d2 = data.clone();
        tokio::spawn(send_all(net_tx, data));
        jobs.push(tokio::spawn(async move { let got = collect(&mut s_app, d2.len(), 30).await; got == d2 }));
        let _ = sid;
    }
    for j in jobs { assert!(j.await.unwrap(), "a tunnel delivered wrong bytes"); }
    for (i, c) in r.ustats.conn_frames.iter().enumerate() {
        assert!(c.load(SeqCst) > 0, "connection {} was never used", i);
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn socks5_client_works_against_a_real_python_socks5_server() {
    let script = concat!(env!("CARGO_MANIFEST_DIR"), "/testdata/socks5_stub.py");
    let Ok(mut child) = std::process::Command::new("python3").args(["-I", script]).stdout(std::process::Stdio::piped()).spawn() else {
        eprintln!("python3 not available: skipping");
        return;
    };
    let mut line = String::new();
    {
        use std::io::BufRead;
        std::io::BufReader::new(child.stdout.take().unwrap()).read_line(&mut line).unwrap();
    }
    let pport: u16 = line.trim().parse().expect("stub prints its port");
    let echo = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let eport = echo.local_addr().unwrap().port();
    tokio::spawn(async move { let (mut s, _) = echo.accept().await.unwrap(); let mut b = [0u8; 5]; s.read_exact(&mut b).await.unwrap(); s.write_all(&b).await.unwrap(); });
    let mut s = connect_via(&format!("127.0.0.1:{pport}"), None, "127.0.0.1", eport, Duration::from_secs(5)).await.expect("connect via python socks5");
    s.write_all(b"hello").await.unwrap();
    let mut b = [0u8; 5];
    s.read_exact(&mut b).await.unwrap();
    assert_eq!(&b, b"hello");
    // domain-name target
    let e = connect_via(&format!("127.0.0.1:{pport}"), None, "localhost", 1, Duration::from_secs(5)).await.unwrap_err();
    assert!(matches!(e, UplinkError::ServerPortClosed), "{e}");
    let _ = child.kill();
}
