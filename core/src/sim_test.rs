//! In-process protocol simulation: a client and a server `TunnelManager`
//! connected back to back through channels (real framing, real HMAC, real ARQ
//! and congestion control; only the raw sockets are replaced).  It measures
//! what the wire actually carries, which the interface counters of a relay
//! host cannot tell you: for every byte one side DOWNLOADS, how many bytes does
//! it have to send back UPSTREAM (acknowledgements, retransmission requests)?

use std::net::Ipv4Addr;
use std::sync::atomic::{AtomicU64, Ordering::SeqCst};
use std::sync::Arc;
use std::time::{Duration, Instant};

use bytes::Bytes;
use tokio::sync::mpsc;

use crate::config::Config;
use crate::packet::{derive_key, ShadowPacket};
use crate::raw_socket::{OutPacket, RawSender};
use crate::tunnel::{PeerAddr, TunnelManager};

const KEY: &str = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";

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

/// Wire size of an outgoing packet: IP header + UDP/ICMP header + payload.
fn wire_len(p: &OutPacket) -> u64 {
    match p {
        OutPacket::Udp { payload, .. } => 20 + 8 + payload.len() as u64,
        OutPacket::Icmp { payload, .. } | OutPacket::IcmpReply { payload, .. } => 20 + 8 + payload.len() as u64,
    }
}

fn payload_of(p: &OutPacket) -> &Bytes {
    match p {
        OutPacket::Udp { payload, .. } | OutPacket::Icmp { payload, .. } | OutPacket::IcmpReply { payload, .. } => payload,
    }
}

/// Deterministic pseudo-random numbers so a run is reproducible.
struct Lcg(u64);
impl Lcg {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        self.0 >> 33
    }
    fn permille(&mut self) -> u64 { self.next() % 1000 }
}

#[derive(Default)]
struct Counters {
    data_pkts: AtomicU64,
    data_bytes: AtomicU64,
    ctl_pkts: AtomicU64,
    ctl_bytes: AtomicU64,
    dropped: AtomicU64,
}

pub struct Net {
    pub loss_permille: u64,
    pub reorder_permille: u64,
    pub delay_ms: u64,
}

pub struct Outcome {
    pub delivered: usize,
    pub elapsed: Duration,
    /// wire bytes server -> client / client -> server
    pub down_wire: u64,
    pub up_wire: u64,
    pub up_ctl_pkts: u64,
    pub down_data_pkts: u64,
    pub dropped: u64,
}

impl Outcome {
    /// Upstream (client -> server) bytes sent per downloaded payload byte.
    pub fn up_per_down(&self) -> f64 { self.up_wire as f64 / self.delivered.max(1) as f64 }
}

/// Server -> client transfer of `total` bytes. Returns what the wire carried.
pub async fn download(total: usize, net: Net) -> Outcome {
    let (c_tx, mut c_rx) = RawSender::test_channel();
    let (s_tx, mut s_rx) = RawSender::test_channel();
    let client = TunnelManager::new(c_tx, peer(false), cfg(false));
    let server = TunnelManager::new(s_tx, peer(true), cfg(true));
    let key = derive_key(KEY);

    let up = Arc::new(Counters::default());     // client -> server
    let down = Arc::new(Counters::default());   // server -> client
    let (acc_tx, mut acc_rx) = mpsc::channel(4);

    // Housekeeping ticks, as the binaries run them.
    for m in [client.clone(), server.clone()] {
        tokio::spawn(async move {
            let mut iv = tokio::time::interval(Duration::from_millis(100));
            loop { iv.tick().await; let _ = m.tick().await; }
        });
    }

    // One wire per direction.
    let key2 = key.clone();
    let spawn_wire = move |mut rx: mpsc::Receiver<OutPacket>, to: TunnelManager, ctr: Arc<Counters>, to_is_server: bool, seed: u64, net: Net,
                      acc: Option<mpsc::Sender<(u32, mpsc::Receiver<Bytes>, mpsc::Sender<Bytes>)>>| {
        let key = key2.clone();
        let (line, mut line_rx) = mpsc::unbounded_channel::<(Instant, std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>>)>();
        tokio::spawn(async move {
            while let Some((at, fut)) = line_rx.recv().await {
                let now = Instant::now();
                if at > now { tokio::time::sleep(at - now).await; }
                fut.await;
            }
        });
        tokio::spawn(async move {
            let mut rng = Lcg(seed);
            while let Some(out) = rx.recv().await {
                let len = wire_len(&out);
                let is_data = matches!(out, OutPacket::Udp { .. });
                if is_data { ctr.data_pkts.fetch_add(1, SeqCst); ctr.data_bytes.fetch_add(len, SeqCst); }
                else { ctr.ctl_pkts.fetch_add(1, SeqCst); ctr.ctl_bytes.fetch_add(len, SeqCst); }
                if rng.permille() < net.loss_permille { ctr.dropped.fetch_add(1, SeqCst); continue; }
                let pkt = match ShadowPacket::decode_authenticated(payload_of(&out).clone(), &key) { Ok(p) => p, Err(_) => continue };
                let src = Ipv4Addr::new(8, 8, 8, if to_is_server { 1 } else { 2 });
                let to2 = to.clone();
                let acc2 = acc.clone();
                let mut delay = net.delay_ms;
                if rng.permille() < net.reorder_permille { delay += 5 + rng.next() % 25; }
                let deliver = async move {
                    if let Ok(Some((syn, src_ip))) = to2.handle_incoming(src, pkt).await {
                        if let Ok(t) = to2.accept_syn(syn, src_ip).await {
                            if let Some(a) = acc2 { let _ = a.send(t).await; }
                        }
                    }
                };
                if delay == 0 { deliver.await; }
                else if net.reorder_permille == 0 {
                    // A real path keeps packets in order: queue them on a FIFO
                    // delay line (spawning one sleeping task per packet would
                    // reorder them through scheduler jitter and hand the
                    // congestion controller phantom losses).
                    let _ = line.send((Instant::now() + Duration::from_millis(delay), Box::pin(deliver)));
                } else {
                    tokio::spawn(async move { tokio::time::sleep(Duration::from_millis(delay)).await; deliver.await; });
                }
            }
        });
    };
    let n2 = Net { loss_permille: net.loss_permille, reorder_permille: net.reorder_permille, delay_ms: net.delay_ms };
    let n1 = Net { loss_permille: net.loss_permille, reorder_permille: net.reorder_permille, delay_ms: net.delay_ms };
    spawn_wire(c_rx_take(&mut c_rx), server.clone(), up.clone(), true, 7, n1, Some(acc_tx));
    spawn_wire(s_rx_take(&mut s_rx), client.clone(), down.clone(), false, 11, n2, None);

    // Client opens the tunnel; the server side is accepted by the wire.
    let (_cid, mut app_rx, _net_tx) = client.open_tunnel().await.expect("open");
    assert!(client.wait_established(_cid, Duration::from_secs(5)).await, "handshake");
    let (sid, _s_app_rx, s_net_tx) = acc_rx.recv().await.expect("server accepted");
    let _ = sid;

    let started = Instant::now();
    let sender = tokio::spawn(async move {
        let chunk = Bytes::from(vec![0xABu8; 16 * 1024]);
        let mut left = total;
        while left > 0 {
            let n = left.min(chunk.len());
            if s_net_tx.send(chunk.slice(..n)).await.is_err() { break; }
            left -= n;
        }
    });
    let mut got = 0usize;
    let deadline = Instant::now() + Duration::from_secs(40);
    while got < total && Instant::now() < deadline {
        match tokio::time::timeout(Duration::from_millis(500), app_rx.recv()).await {
            Ok(Some(b)) => got += b.len(),
            Ok(None) => break,
            Err(_) => {}
        }
    }
    let elapsed = started.elapsed();
    sender.abort();
    Outcome {
        delivered: got,
        elapsed,
        down_wire: down.data_bytes.load(SeqCst) + down.ctl_bytes.load(SeqCst),
        up_wire: up.data_bytes.load(SeqCst) + up.ctl_bytes.load(SeqCst),
        up_ctl_pkts: up.ctl_pkts.load(SeqCst),
        down_data_pkts: down.data_pkts.load(SeqCst),
        dropped: up.dropped.load(SeqCst) + down.dropped.load(SeqCst),
    }
}

// `mpsc::Receiver` cannot be cloned; these helpers move the receiver out.
fn c_rx_take(r: &mut mpsc::Receiver<OutPacket>) -> mpsc::Receiver<OutPacket> {
    let (_t, empty) = mpsc::channel(1);
    std::mem::replace(r, empty)
}
fn s_rx_take(r: &mut mpsc::Receiver<OutPacket>) -> mpsc::Receiver<OutPacket> {
    let (_t, empty) = mpsc::channel(1);
    std::mem::replace(r, empty)
}

fn report(label: &str, o: &Outcome) {
    println!(
        "SIM {:<22} delivered {:>8} B in {:>5.2}s | server->client wire {:>9} B ({} data pkts) | client->server wire {:>8} B ({} ctl pkts) | upstream per downloaded byte {:.4} | dropped {}",
        label, o.delivered, o.elapsed.as_secs_f64(), o.down_wire, o.down_data_pkts, o.up_wire, o.up_ctl_pkts, o.up_per_down(), o.dropped
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn upstream_overhead_baseline() {
    let total = 4 * 1024 * 1024;
    let clean = download(total, Net { loss_permille: 0, reorder_permille: 0, delay_ms: 0 }).await;
    report("clean link", &clean);
    assert_eq!(clean.delivered, total, "clean link must deliver everything");

    let lossy = download(total, Net { loss_permille: 20, reorder_permille: 0, delay_ms: 0 }).await;
    report("2% loss", &lossy);
    assert_eq!(lossy.delivered, total, "2% loss must still deliver everything");

    let reord = download(total, Net { loss_permille: 0, reorder_permille: 100, delay_ms: 0 }).await;
    report("10% reordering", &reord);
    assert_eq!(reord.delivered, total, "reordering must still deliver everything");
}

/// A clean link must not make the receiver of a download send much upstream:
/// one acknowledgement per data packet is ~4.6% of the downloaded bytes.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn clean_link_upstream_overhead_is_small() {
    let total = 2 * 1024 * 1024;
    let o = download(total, Net { loss_permille: 0, reorder_permille: 0, delay_ms: 0 }).await;
    report("clean", &o);
    assert_eq!(o.delivered, total);
    assert!(o.up_per_down() < 0.06, "upstream overhead {:.3} per downloaded byte", o.up_per_down());
}

/// Regression: at 2% loss the stream used to die (a lost packet exhausted its
/// retry budget through a NACK storm) and, once fixed, crawled because the RTO
/// only ever grew. It must now finish, quickly, without wasteful duplicates.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn two_percent_loss_completes_without_a_retransmit_storm() {
    let total = 4 * 1024 * 1024;
    let clean = download(total, Net { loss_permille: 0, reorder_permille: 0, delay_ms: 0 }).await;
    let o = download(total, Net { loss_permille: 20, reorder_permille: 0, delay_ms: 0 }).await;
    report("2% loss", &o);
    assert_eq!(o.delivered, total, "the transfer must complete");
    assert!(o.elapsed < Duration::from_secs(8), "took {:?}", o.elapsed);
    // Each lost packet should cost about one extra copy, not a burst of them.
    let extra = o.down_data_pkts as f64 / clean.down_data_pkts as f64;
    assert!(extra < 1.12, "{:.2}x data packets for 2% loss", extra);
    assert!(o.up_per_down() < 0.07, "upstream {:.3}", o.up_per_down());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn heavy_loss_and_reordering_still_complete() {
    let total = 2 * 1024 * 1024;
    let o = download(total, Net { loss_permille: 50, reorder_permille: 150, delay_ms: 0 }).await;
    report("5% loss+reorder", &o);
    assert_eq!(o.delivered, total, "5% loss with reordering must still complete");
}

/// With real latency (a 50 ms one-way path, like Iran <-> abroad) the RTO has to
/// follow the RTT instead of blowing up.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn long_path_with_loss_completes() {
    let total = 1024 * 1024;
    let clean = download(total, Net { loss_permille: 0, reorder_permille: 0, delay_ms: 40 }).await;
    report("40ms clean", &clean);
    assert_eq!(clean.delivered, total);
    // ~760 data packets are needed; a healthy sender sends hardly any extra.
    assert!(clean.down_data_pkts < 800, "{} data packets for 760 needed", clean.down_data_pkts);
    assert!(clean.elapsed < Duration::from_secs(4), "took {:?}", clean.elapsed);
    assert!(clean.up_per_down() < 0.06);

    let o = download(total, Net { loss_permille: 20, reorder_permille: 0, delay_ms: 40 }).await;
    report("40ms + 2% loss", &o);
    assert_eq!(o.delivered, total);
    assert!(o.elapsed < Duration::from_secs(20), "took {:?}", o.elapsed);
    assert!(o.down_data_pkts < 840, "{} data packets: a retransmit storm", o.down_data_pkts);
    assert!(o.up_per_down() < 0.06, "upstream {:.3}", o.up_per_down());
}

/// Two sessions share one tunnel manager (and therefore one packet-receive
/// loop). Session A's application stops reading. Session B must be unaffected.
/// Returns (bytes B received while A was stalled, bytes B received in total).
async fn two_sessions_one_stalled(total_b: usize) -> (usize, usize) {
    let (c_tx, mut c_rx) = RawSender::test_channel();
    let (s_tx, mut s_rx) = RawSender::test_channel();
    let client = TunnelManager::new(c_tx, peer(false), cfg(false));
    let server = TunnelManager::new(s_tx, peer(true), cfg(true));
    let key = derive_key(KEY);
    let (acc_tx, mut acc_rx) = mpsc::channel(8);

    for m in [client.clone(), server.clone()] {
        tokio::spawn(async move {
            let mut iv = tokio::time::interval(Duration::from_millis(100));
            loop { iv.tick().await; let _ = m.tick().await; }
        });
    }
    // Strict in-order delivery, like the real receive loop: ONE task awaits
    // handle_incoming for every packet of every session.
    for (mut rx, to, to_is_server, acc) in [
        (c_rx_take(&mut c_rx), server.clone(), true, Some(acc_tx)),
        (s_rx_take(&mut s_rx), client.clone(), false, None),
    ] {
        let key = key.clone();
        tokio::spawn(async move {
            while let Some(out) = rx.recv().await {
                let pkt = match ShadowPacket::decode_authenticated(payload_of(&out).clone(), &key) { Ok(p) => p, Err(_) => continue };
                let src = Ipv4Addr::new(8, 8, 8, if to_is_server { 1 } else { 2 });
                if let Ok(Some((syn, src_ip))) = to.handle_incoming(src, pkt).await {
                    if let Ok(t) = to.accept_syn(syn, src_ip).await {
                        if let Some(a) = &acc { let _ = a.send(t).await; }
                    }
                }
            }
        });
    }

    // Session A: its reader never reads.
    let (a_id, a_rx, _a_net) = client.open_tunnel().await.unwrap();
    assert!(client.wait_established(a_id, Duration::from_secs(5)).await);
    let (_sa, _sa_rx, sa_net) = acc_rx.recv().await.unwrap();
    let _stalled_reader = a_rx;                       // held, never drained
    tokio::spawn(async move {                          // server floods A
        let chunk = Bytes::from(vec![1u8; 16 * 1024]);
        for _ in 0..4000 { if sa_net.send(chunk.clone()).await.is_err() { break; } }
    });
    tokio::time::sleep(Duration::from_millis(1500)).await;   // let A's backlog fill

    // Session B: a normal download that must still flow.
    let (b_id, mut b_rx, _b_net) = client.open_tunnel().await.unwrap();
    let ok = client.wait_established(b_id, Duration::from_secs(5)).await;
    if !ok { return (0, total_b); }        // could not even open a new session
    let (_sb, _sb_rx, sb_net) = acc_rx.recv().await.unwrap();
    tokio::spawn(async move {
        let chunk = Bytes::from(vec![2u8; 16 * 1024]);
        let mut left = total_b;
        while left > 0 { let n = left.min(chunk.len()); if sb_net.send(chunk.slice(..n)).await.is_err() { break; } left -= n; }
    });
    let mut got = 0usize;
    let deadline = Instant::now() + Duration::from_secs(6);
    while got < total_b && Instant::now() < deadline {
        if let Ok(Some(b)) = tokio::time::timeout(Duration::from_millis(300), b_rx.recv()).await { got += b.len(); }
    }
    (got, total_b)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn one_stalled_reader_must_not_freeze_other_sessions() {
    let (got, total) = two_sessions_one_stalled(256 * 1024).await;
    println!("SIM stalled-reader isolation: session B received {} of {} bytes while session A's app was stalled", got, total);
    assert_eq!(got, total, "a stalled application froze every other session");
}

/// Byte-exact, in-order delivery under loss + reordering, and a clean EOF at the
/// end (the forwarder task must deliver everything queued before closing).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn data_arrives_byte_exact_in_order_and_ends_with_eof() {
    let (c_tx, mut c_rx) = RawSender::test_channel();
    let (s_tx, mut s_rx) = RawSender::test_channel();
    let client = TunnelManager::new(c_tx, peer(false), cfg(false));
    let server = TunnelManager::new(s_tx, peer(true), cfg(true));
    let key = derive_key(KEY);
    let (acc_tx, mut acc_rx) = mpsc::channel(4);
    for m in [client.clone(), server.clone()] {
        tokio::spawn(async move {
            let mut iv = tokio::time::interval(Duration::from_millis(100));
            loop { iv.tick().await; let _ = m.tick().await; }
        });
    }
    for (mut rx, to, to_is_server, acc, seed) in [
        (c_rx_take(&mut c_rx), server.clone(), true, Some(acc_tx), 3u64),
        (s_rx_take(&mut s_rx), client.clone(), false, None, 5u64),
    ] {
        let key = key.clone();
        tokio::spawn(async move {
            let mut rng = Lcg(seed);
            while let Some(out) = rx.recv().await {
                if rng.permille() < 30 { continue; }                       // 3% loss
                let pkt = match ShadowPacket::decode_authenticated(payload_of(&out).clone(), &key) { Ok(p) => p, Err(_) => continue };
                let src = Ipv4Addr::new(8, 8, 8, if to_is_server { 1 } else { 2 });
                let to2 = to.clone();
                let acc2 = acc.clone();
                let extra = if rng.permille() < 100 { 3 + rng.next() % 12 } else { 0 };   // 10% reordered
                tokio::spawn(async move {
                    if extra > 0 { tokio::time::sleep(Duration::from_millis(extra)).await; }
                    if let Ok(Some((syn, src_ip))) = to2.handle_incoming(src, pkt).await {
                        if let Ok(t) = to2.accept_syn(syn, src_ip).await {
                            if let Some(a) = acc2 { let _ = a.send(t).await; }
                        }
                    }
                });
            }
        });
    }

    let (cid, mut app_rx, _net) = client.open_tunnel().await.unwrap();
    assert!(client.wait_established(cid, Duration::from_secs(10)).await);
    let (sid, _srx, s_net) = acc_rx.recv().await.unwrap();

    let total = 600_000usize;
    let pattern: Vec<u8> = (0..total).map(|i| ((i * 31 + i / 251) % 256) as u8).collect();
    let expect = pattern.clone();
    let srv = server.clone();
    tokio::spawn(async move {
        for chunk in pattern.chunks(7_001) {                // odd size: forces re-fragmentation
            if s_net.send(Bytes::copy_from_slice(chunk)).await.is_err() { return; }
        }
        drop(s_net);   // like the real relay: its sender ends with the target's EOF
        let t0 = Instant::now();
        srv.drain(sid, crate::tunnel::DRAIN_TIMEOUT).await; // finished first: drain, then FIN
        println!("SIM drain took {:?}", t0.elapsed());
        srv.close_tunnel(sid).await;
    });

    let mut got: Vec<u8> = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(60);
    let mut eof = false;
    while Instant::now() < deadline {
        match tokio::time::timeout(Duration::from_secs(25), app_rx.recv()).await {
            Ok(Some(b)) => got.extend_from_slice(&b),
            Ok(None) => { eof = true; break; }
            Err(_) => break,
        }
    }
    println!("SIM byte-exact test: received {} of {} bytes, eof={}", got.len(), expect.len(), eof);
    assert_eq!(got.len(), expect.len(), "length mismatch (eof={})", eof);
    assert!(got == expect, "payload corrupted or reordered");
    assert!(eof, "stream did not end with EOF after the last byte");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn drain_returns_promptly_once_everything_is_acknowledged() {
    let (c_tx, mut c_rx) = RawSender::test_channel();
    let (s_tx, mut s_rx) = RawSender::test_channel();
    let client = TunnelManager::new(c_tx, peer(false), cfg(false));
    let server = TunnelManager::new(s_tx, peer(true), cfg(true));
    let key = derive_key(KEY);
    let (acc_tx, mut acc_rx) = mpsc::channel(4);
    for m in [client.clone(), server.clone()] {
        tokio::spawn(async move { let mut iv = tokio::time::interval(Duration::from_millis(100)); loop { iv.tick().await; let _ = m.tick().await; } });
    }
    for (mut rx, to, to_is_server, acc) in [
        (c_rx_take(&mut c_rx), server.clone(), true, Some(acc_tx)),
        (s_rx_take(&mut s_rx), client.clone(), false, None),
    ] {
        let key = key.clone();
        tokio::spawn(async move {
            while let Some(out) = rx.recv().await {
                let pkt = match ShadowPacket::decode_authenticated(payload_of(&out).clone(), &key) { Ok(p) => p, Err(_) => continue };
                let src = Ipv4Addr::new(8, 8, 8, if to_is_server { 1 } else { 2 });
                if let Ok(Some((syn, src_ip))) = to.handle_incoming(src, pkt).await {
                    if let Ok(t) = to.accept_syn(syn, src_ip).await { if let Some(a) = &acc { let _ = a.send(t).await; } }
                }
            }
        });
    }
    let (cid, mut app_rx, _net) = client.open_tunnel().await.unwrap();
    assert!(client.wait_established(cid, Duration::from_secs(10)).await);
    let (sid, _srx, s_net) = acc_rx.recv().await.unwrap();
    for _ in 0..40 { s_net.send(Bytes::from(vec![9u8; 7_000])).await.unwrap(); }
    drop(s_net);                                    // the application finished writing
    let mut got = 0;
    while got < 280_000 {
        match tokio::time::timeout(Duration::from_secs(5), app_rx.recv()).await { Ok(Some(b)) => got += b.len(), _ => break }
    }
    assert_eq!(got, 280_000);
    let t0 = Instant::now();
    server.drain(sid, crate::tunnel::DRAIN_TIMEOUT).await;
    println!("SIM drain after everything was delivered took {:?}", t0.elapsed());
    assert!(t0.elapsed() < Duration::from_secs(2), "drain waited {:?} although all data was acknowledged", t0.elapsed());
}

/// When the very last ACK of a transfer is lost there is no later packet to
/// repair it. The sender must still notice (its RTO re-sends the last packet,
/// eliciting a fresh ACK) and drain must finish in about one RTO, not hang
/// until the 15 s drain timeout.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn drain_recovers_when_the_final_ack_is_lost() {
    let (c_tx, mut c_rx) = RawSender::test_channel();
    let (s_tx, mut s_rx) = RawSender::test_channel();
    let client = TunnelManager::new(c_tx, peer(false), cfg(false));
    let server = TunnelManager::new(s_tx, peer(true), cfg(true));
    let key = derive_key(KEY);
    let (acc_tx, mut acc_rx) = mpsc::channel(4);
    for m in [client.clone(), server.clone()] {
        tokio::spawn(async move { let mut iv = tokio::time::interval(Duration::from_millis(100)); loop { iv.tick().await; let _ = m.tick().await; } });
    }
    let eat_acks = Arc::new(AtomicU64::new(0));
    for (mut rx, to, to_is_server, acc) in [
        (c_rx_take(&mut c_rx), server.clone(), true, Some(acc_tx)),
        (s_rx_take(&mut s_rx), client.clone(), false, None),
    ] {
        let key = key.clone();
        let eat = eat_acks.clone();
        tokio::spawn(async move {
            while let Some(out) = rx.recv().await {
                let pkt = match ShadowPacket::decode_authenticated(payload_of(&out).clone(), &key) { Ok(p) => p, Err(_) => continue };
                // client -> server: swallow ACKs while the test says so
                if to_is_server && pkt.kind == crate::packet::PacketKind::Ack && eat.load(SeqCst) == 1 { continue; }
                let src = Ipv4Addr::new(8, 8, 8, if to_is_server { 1 } else { 2 });
                if let Ok(Some((syn, src_ip))) = to.handle_incoming(src, pkt).await {
                    if let Ok(t) = to.accept_syn(syn, src_ip).await { if let Some(a) = &acc { let _ = a.send(t).await; } }
                }
            }
        });
    }
    let (cid, mut app_rx, _net) = client.open_tunnel().await.unwrap();
    assert!(client.wait_established(cid, Duration::from_secs(10)).await);
    let (sid, _srx, s_net) = acc_rx.recv().await.unwrap();
    eat_acks.store(1, SeqCst);                                   // every ACK from now on is lost...
    for _ in 0..5 { s_net.send(Bytes::from(vec![7u8; 1_000])).await.unwrap(); }
    drop(s_net);
    let mut got = 0;
    while got < 5_000 { match tokio::time::timeout(Duration::from_secs(5), app_rx.recv()).await { Ok(Some(b)) => got += b.len(), _ => break } }
    assert_eq!(got, 5_000, "data itself must still arrive");
    tokio::time::sleep(Duration::from_millis(300)).await;
    eat_acks.store(0, SeqCst);                                   // ...until the path recovers
    let t0 = Instant::now();
    server.drain(sid, crate::tunnel::DRAIN_TIMEOUT).await;
    println!("SIM drain after losing every ACK took {:?}", t0.elapsed());
    assert!(t0.elapsed() < Duration::from_secs(5), "drain took {:?}", t0.elapsed());
}

/// A FIN is one unacknowledged ICMP packet. If it is lost, the other side must
/// not keep its application hanging for the 90 s dead-peer timeout.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_lost_fin_still_ends_the_session_promptly() {
    let (c_tx, mut c_rx) = RawSender::test_channel();
    let (s_tx, mut s_rx) = RawSender::test_channel();
    let client = TunnelManager::new(c_tx, peer(false), cfg(false));
    let server = TunnelManager::new(s_tx, peer(true), cfg(true));
    let key = derive_key(KEY);
    let (acc_tx, mut acc_rx) = mpsc::channel(4);
    for m in [client.clone(), server.clone()] {
        tokio::spawn(async move { let mut iv = tokio::time::interval(Duration::from_millis(100)); loop { iv.tick().await; let _ = m.tick().await; } });
    }
    let fins_seen = Arc::new(AtomicU64::new(0));
    for (mut rx, to, to_is_server, acc) in [
        (c_rx_take(&mut c_rx), server.clone(), true, Some(acc_tx)),
        (s_rx_take(&mut s_rx), client.clone(), false, None),
    ] {
        let key = key.clone();
        let fins = fins_seen.clone();
        tokio::spawn(async move {
            while let Some(out) = rx.recv().await {
                let pkt = match ShadowPacket::decode_authenticated(payload_of(&out).clone(), &key) { Ok(p) => p, Err(_) => continue };
                if !to_is_server && pkt.kind == crate::packet::PacketKind::Fin {
                    // the network eats the FIRST FIN heading to the client
                    if fins.fetch_add(1, SeqCst) == 0 { continue; }
                }
                let src = Ipv4Addr::new(8, 8, 8, if to_is_server { 1 } else { 2 });
                if let Ok(Some((syn, src_ip))) = to.handle_incoming(src, pkt).await {
                    if let Ok(t) = to.accept_syn(syn, src_ip).await { if let Some(a) = &acc { let _ = a.send(t).await; } }
                }
            }
        });
    }
    let (cid, mut app_rx, _net) = client.open_tunnel().await.unwrap();
    assert!(client.wait_established(cid, Duration::from_secs(10)).await);
    let (sid, _srx, s_net) = acc_rx.recv().await.unwrap();
    s_net.send(Bytes::from_static(b"bye")).await.unwrap();
    assert_eq!(app_rx.recv().await.unwrap().as_ref(), b"bye");
    drop(s_net);
    server.close_tunnel(sid).await;                       // the one and only FIN is lost
    let t0 = Instant::now();
    let r = tokio::time::timeout(Duration::from_secs(8), app_rx.recv()).await;
    println!("SIM lost-FIN: client saw {:?} after {:?}", r.as_ref().map(|o| o.is_none()), t0.elapsed());
    assert!(matches!(r, Ok(None)), "the client's application was left hanging after a lost FIN");
}

/// Wire harness for handshake tests: drops the first `drop_syn` SYNs
/// (client -> server) and the first `drop_synack` SYN-ACKs (server -> client).
async fn handshake_with_losses(drop_syn: u64, drop_synack: u64) -> (bool, Duration, usize) {
    let (c_tx, mut c_rx) = RawSender::test_channel();
    let (s_tx, mut s_rx) = RawSender::test_channel();
    let client = TunnelManager::new(c_tx, peer(false), cfg(false));
    let server = TunnelManager::new(s_tx, peer(true), cfg(true));
    let key = derive_key(KEY);
    let (acc_tx, mut acc_rx) = mpsc::channel(8);
    for m in [client.clone(), server.clone()] {
        tokio::spawn(async move { let mut iv = tokio::time::interval(Duration::from_millis(100)); loop { iv.tick().await; let _ = m.tick().await; } });
    }
    let syns = Arc::new(AtomicU64::new(0));
    let synacks = Arc::new(AtomicU64::new(0));
    for (mut rx, to, to_is_server, acc) in [
        (c_rx_take(&mut c_rx), server.clone(), true, Some(acc_tx)),
        (s_rx_take(&mut s_rx), client.clone(), false, None),
    ] {
        let key = key.clone();
        let (syns, synacks) = (syns.clone(), synacks.clone());
        tokio::spawn(async move {
            while let Some(out) = rx.recv().await {
                let pkt = match ShadowPacket::decode_authenticated(payload_of(&out).clone(), &key) { Ok(p) => p, Err(_) => continue };
                if to_is_server && pkt.kind == crate::packet::PacketKind::Syn && syns.fetch_add(1, SeqCst) < drop_syn { continue; }
                if !to_is_server && pkt.kind == crate::packet::PacketKind::SynAck && synacks.fetch_add(1, SeqCst) < drop_synack { continue; }
                let src = Ipv4Addr::new(8, 8, 8, if to_is_server { 1 } else { 2 });
                if let Ok(Some((syn, src_ip))) = to.handle_incoming(src, pkt).await {
                    if let Ok(t) = to.accept_syn(syn, src_ip).await { if let Some(a) = &acc { let _ = a.send(t).await; } }
                }
            }
        });
    }
    let t0 = Instant::now();
    let (cid, _app_rx, _net) = client.open_tunnel().await.unwrap();
    let ok = client.wait_established(cid, Duration::from_secs(6)).await;
    // let any duplicate SYN/SYN-ACK settle, then count what the server created
    tokio::time::sleep(Duration::from_millis(400)).await;
    let mut accepted = 0;
    while let Ok(_t) = acc_rx.try_recv() { accepted += 1; }
    (ok, t0.elapsed(), accepted)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_lost_syn_is_retransmitted() {
    let (ok, took, accepted) = handshake_with_losses(1, 0).await;
    println!("SIM first SYN lost: established={} after {:?}, server sessions={}", ok, took, accepted);
    assert!(ok, "a single lost SYN must not fail the connection");
    assert_eq!(accepted, 1, "the retransmitted SYN must not create a second session");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_lost_syn_ack_is_resent_without_duplicating_the_session() {
    let (ok, took, accepted) = handshake_with_losses(0, 1).await;
    println!("SIM first SYN-ACK lost: established={} after {:?}, server sessions={}", ok, took, accepted);
    assert!(ok, "a lost SYN-ACK must not fail the connection");
    assert_eq!(accepted, 1, "the duplicate SYN must re-send the SYN-ACK, not open another session");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn the_handshake_without_loss_is_unchanged() {
    let (ok, took, accepted) = handshake_with_losses(0, 0).await;
    println!("SIM clean handshake: established={} after {:?}, server sessions={}", ok, took, accepted);
    assert!(ok && accepted == 1 && took < Duration::from_secs(1));
}
