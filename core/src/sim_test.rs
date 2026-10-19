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

fn cfg(is_server: bool) -> Arc<Config> { cfg_x(is_server, "") }

/// `extra` is appended to the TOML, so a test can switch a tuning knob on.
fn cfg_x(is_server: bool, extra: &str) -> Arc<Config> {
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

/// Extra impairments for the noise matrix (all off by default, so every
/// existing test behaves exactly as before).
#[derive(Clone, Copy, Default)]
pub struct Noise {
    /// extra one-way delay, uniform in 0..=jitter_ms, packet order preserved
    pub jitter_ms: u64,
    /// Gilbert burst loss: per-packet chance (permille) to enter / leave a
    /// total-loss state (0 = off)
    pub burst_enter_permille: u64,
    pub burst_exit_permille: u64,
    /// ICMP (control path) rate cap in packets/second; excess is dropped (0 = off)
    pub icmp_pps: u64,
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
    /// per-message one-way latency (ping workload only)
    pub lat: Vec<Duration>,
    /// the receiving (client) side's counters over the run
    pub rx: crate::stats::Snapshot,
    /// the sending (server) side's counters
    pub tx: crate::stats::Snapshot,
}

impl Outcome {
    /// Upstream (client -> server) bytes sent per downloaded payload byte.
    pub fn up_per_down(&self) -> f64 { self.up_wire as f64 / self.delivered.max(1) as f64 }
}

/// Server -> client transfer of `total` bytes. Returns what the wire carried.
pub async fn download(total: usize, net: Net) -> Outcome {
    download_noisy(total, net, Noise::default()).await
}

pub async fn download_noisy(total: usize, net: Net, noise: Noise) -> Outcome {
    run(Work::Bulk(total), net, noise, "").await
}

/// Like [`download_noisy`] with extra config lines (tuning knobs) on both ends.
pub async fn download_cfg(total: usize, net: Net, noise: Noise, extra: &str) -> Outcome {
    run(Work::Bulk(total), net, noise, extra).await
}

/// `n` small messages of `size` bytes, one every `every_ms`, server -> client; the
/// outcome carries each message's one-way latency.
pub async fn pings_noisy(n: usize, size: usize, every_ms: u64, net: Net, noise: Noise) -> Outcome {
    run(Work::Pings { n, size, every_ms }, net, noise, "").await
}

#[derive(Clone, Copy)]
enum Work { Bulk(usize), Pings { n: usize, size: usize, every_ms: u64 } }

async fn run(work: Work, net: Net, noise: Noise, extra: &str) -> Outcome {
    let (c_tx, mut c_rx) = RawSender::test_channel();
    let (s_tx, mut s_rx) = RawSender::test_channel();
    let client = TunnelManager::new(c_tx, peer(false), cfg_x(false, extra));
    let server = TunnelManager::new(s_tx, peer(true), cfg_x(true, extra));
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
        let noise = noise;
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
            let (mut in_burst, mut last_at) = (false, Instant::now());
            let (mut tokens, mut refilled) = (noise.icmp_pps as f64, Instant::now());
            while let Some(out) = rx.recv().await {
                let len = wire_len(&out);
                let is_data = matches!(out, OutPacket::Udp { .. });
                if is_data { ctr.data_pkts.fetch_add(1, SeqCst); ctr.data_bytes.fetch_add(len, SeqCst); }
                else { ctr.ctl_pkts.fetch_add(1, SeqCst); ctr.ctl_bytes.fetch_add(len, SeqCst); }
                if noise.burst_enter_permille > 0 {
                    in_burst = if in_burst { rng.permille() >= noise.burst_exit_permille } else { rng.permille() < noise.burst_enter_permille };
                    if in_burst { ctr.dropped.fetch_add(1, SeqCst); continue; }
                }
                if noise.icmp_pps > 0 && !is_data {
                    let now = Instant::now();
                    tokens = (tokens + now.duration_since(refilled).as_secs_f64() * noise.icmp_pps as f64).min(noise.icmp_pps as f64);
                    refilled = now;
                    if tokens < 1.0 { ctr.dropped.fetch_add(1, SeqCst); continue; }
                    tokens -= 1.0;
                }
                if rng.permille() < net.loss_permille { ctr.dropped.fetch_add(1, SeqCst); continue; }
                let pkt = match ShadowPacket::decode_authenticated(payload_of(&out).clone(), &key) { Ok(p) => p, Err(_) => continue };
                let src = Ipv4Addr::new(8, 8, 8, if to_is_server { 1 } else { 2 });
                let to2 = to.clone();
                let acc2 = acc.clone();
                let mut delay = net.delay_ms;
                if noise.jitter_ms > 0 { delay += rng.next() % (noise.jitter_ms + 1); }
                if rng.permille() < net.reorder_permille { delay += 5 + rng.next() % 25; }
                let deliver = async move {
                    if let Ok(Some((syn, src_ip))) = to2.handle_incoming(src, pkt).await {
                        if let Ok(t) = to2.accept_syn(syn, src_ip).await {
                            if let Some(a) = acc2 { let _ = a.send(t).await; }
                        }
                    }
                };
                if delay == 0 && noise.jitter_ms == 0 { deliver.await; }
                else if net.reorder_permille == 0 {
                    // A real path keeps packets in order: queue them on a FIFO
                    // delay line (spawning one sleeping task per packet would
                    // reorder them through scheduler jitter and hand the
                    // congestion controller phantom losses).
                    last_at = last_at.max(Instant::now() + Duration::from_millis(delay));   // jitter must not reorder
                    let _ = line.send((last_at, Box::pin(deliver)));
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
    let (total, sender) = match work {
        Work::Bulk(total) => (total, tokio::spawn(async move {
            let chunk = Bytes::from(vec![0xABu8; 16 * 1024]);
            let mut left = total;
            while left > 0 {
                let n = left.min(chunk.len());
                if s_net_tx.send(chunk.slice(..n)).await.is_err() { break; }
                left -= n;
            }
        })),
        Work::Pings { n, size, every_ms } => (n * size, tokio::spawn(async move {
            for _ in 0..n {
                let mut m = vec![0u8; size];
                m[..8].copy_from_slice(&(started.elapsed().as_micros() as u64).to_le_bytes());
                if s_net_tx.send(Bytes::from(m)).await.is_err() { break; }
                tokio::time::sleep(Duration::from_millis(every_ms)).await;
            }
        })),
    };
    let mut got = 0usize;
    let mut lat = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(40);
    while got < total && Instant::now() < deadline {
        match tokio::time::timeout(Duration::from_millis(500), app_rx.recv()).await {
            Ok(Some(b)) => {
                got += b.len();
                if let Work::Pings { size, .. } = work {
                    if b.len() == size {
                        let sent = u64::from_le_bytes(b[..8].try_into().unwrap());
                        lat.push(started.elapsed().saturating_sub(Duration::from_micros(sent)));
                    }
                }
            }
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
        lat,
        rx: client.take_stats(),
        tx: server.take_stats(),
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


// ---------------------------------------------------------------------------
// Noise matrix: baseline numbers for loss / jitter / reordering / bursts / ICMP
// throttling.  Not part of the normal run (it takes about a minute); run with
//   cargo test --release noise_matrix -- --ignored --nocapture
// It only measures; the assertions are loose sanity checks, so it can be used to
// compare a change against the numbers printed before it.
// ---------------------------------------------------------------------------
struct Scn { name: &'static str, net: Net, noise: Noise }

fn scenarios() -> Vec<Scn> {
    let n = |l, r, d| Net { loss_permille: l, reorder_permille: r, delay_ms: d };
    let z = Noise::default();
    vec![
        Scn { name: "clean 40ms",            net: n(0, 0, 40),    noise: z },
        Scn { name: "2% loss 40ms",          net: n(20, 0, 40),   noise: z },
        Scn { name: "5% loss 40ms",          net: n(50, 0, 40),   noise: z },
        Scn { name: "jitter +-30ms",         net: n(0, 0, 40),    noise: Noise { jitter_ms: 30, ..z } },
        Scn { name: "10% reorder 40ms",      net: n(0, 100, 40),  noise: z },
        Scn { name: "reorder+2% loss",       net: n(20, 100, 40), noise: z },
        Scn { name: "bursts (~1% avg)",      net: n(0, 0, 40),    noise: Noise { burst_enter_permille: 6, burst_exit_permille: 500, ..z } },
        Scn { name: "ICMP cap 200 pps",      net: n(0, 0, 40),    noise: Noise { icmp_pps: 200, ..z } },
        Scn { name: "ICMP cap 100 pps+1%",   net: n(10, 0, 40),   noise: Noise { icmp_pps: 100, ..z } },
    ]
}

fn pct(v: &mut Vec<Duration>, q: f64) -> f64 {
    if v.is_empty() { return f64::NAN; }
    v.sort();
    v[((v.len() - 1) as f64 * q) as usize].as_secs_f64() * 1000.0
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn noise_matrix() {
    let total = 2 * 1024 * 1024;
    let reps = 3usize;
    let clean = download(total, Net { loss_permille: 0, reorder_permille: 0, delay_ms: 40 }).await;
    println!("MATRIX scenario              | goodput MB/s | done s | extra data pkts | upstream/byte | dropped | ping p50 / p95 / max ms (idle link, 120 msgs)");
    for sc in scenarios() {
        let (mut secs, mut extra, mut ups, mut drops, mut done) = (vec![], vec![], vec![], vec![], 0usize);
        for _ in 0..reps {
            let o = download_noisy(total, Net { ..sc.net }, sc.noise).await;
            if o.delivered == total { done += 1; }
            secs.push(o.elapsed.as_secs_f64());
            extra.push(100.0 * (o.down_data_pkts as f64 / clean.down_data_pkts as f64 - 1.0));
            ups.push(o.up_per_down()); drops.push(o.dropped as f64);
        }
        let med = |v: &mut Vec<f64>| { v.sort_by(|a, b| a.partial_cmp(b).unwrap()); v[v.len() / 2] };
        let (s, e, u, d) = (med(&mut secs), med(&mut extra), med(&mut ups), med(&mut drops));
        let mut p = pings_noisy(120, 200, 50, Net { ..sc.net }, sc.noise).await.lat;
        let (p50, p95, max) = (pct(&mut p, 0.5), pct(&mut p, 0.95), pct(&mut p, 1.0));
        println!("MATRIX {:<24} | {:>12.2} | {:>6.2} | {:>14.1}% | {:>13.4} | {:>7.0} | {:>6.0} / {:>6.0} / {:>6.0}   (completed {}/{})",
                 sc.name, total as f64 / s / 1e6, s, e, u, d, p50, p95, max, done, reps);
    }
}

// ---------------------------------------------------------------------------
// Tuning knobs that make the sender/receiver tolerate network noise.  They are
// OFF by default (the historical behaviour); each test compares a run with the
// knob against a run without it on the same impaired path.
// ---------------------------------------------------------------------------
fn extra_pct(o: &Outcome, clean: &Outcome) -> f64 {
    100.0 * (o.down_data_pkts as f64 / clean.down_data_pkts as f64 - 1.0)
}

/// A gentler window decrease on duplicate ACKs must never cost throughput or reliability on a lossy
/// path (it only ever keeps MORE window than the default), and the default is untouched.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn gentler_loss_decrease_is_never_worse_on_a_lossy_path() {
    let total = 1024 * 1024;
    let net = || Net { loss_permille: 20, reorder_permille: 0, delay_ms: 40 };
    let base = download_cfg(total, net(), Noise::default(), "").await;
    let soft = download_cfg(total, net(), Noise::default(), "loss_decrease_pct = 70").await;
    report("2% loss (default 50)", &base);
    report("2% loss (decrease 70)", &soft);
    println!("SIM loss_decrease: time {:.2}s -> {:.2}s, data pkts {} -> {}",
             base.elapsed.as_secs_f64(), soft.elapsed.as_secs_f64(), base.down_data_pkts, soft.down_data_pkts);
    assert_eq!(base.delivered, total);
    assert_eq!(soft.delivered, total);
    assert!(soft.elapsed.as_secs_f64() < base.elapsed.as_secs_f64() * 1.15, "{:?} vs {:?}", soft.elapsed, base.elapsed);
}

/// A: packets that merely arrive out of order are not lost.  Without a tolerance
/// the receiver NACKs the gap at once (a spurious retransmission) and the sender
/// counts the duplicate ACKs as congestion.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn reorder_tolerance_stops_reordering_from_looking_like_loss() {
    let total = 1024 * 1024;
    let net = || Net { loss_permille: 0, reorder_permille: 100, delay_ms: 40 };
    let clean = download(total, Net { loss_permille: 0, reorder_permille: 0, delay_ms: 40 }).await;
    let base = download_cfg(total, net(), Noise::default(), "").await;
    let tol = download_cfg(total, net(), Noise::default(), "reorder_tolerance_ms = 40").await;
    report("10% reorder (off)", &base);
    report("10% reorder (tol 40)", &tol);
    println!("SIM reorder: extra data pkts {:.1}% -> {:.1}%, time {:.2}s -> {:.2}s",
             extra_pct(&base, &clean), extra_pct(&tol, &clean), base.elapsed.as_secs_f64(), tol.elapsed.as_secs_f64());
    assert_eq!(tol.delivered, total);
    assert!(extra_pct(&tol, &clean) < 5.0, "still {:.1}% spurious data packets", extra_pct(&tol, &clean));
    assert!(tol.elapsed.as_secs_f64() < base.elapsed.as_secs_f64() * 0.6, "{:?} vs {:?}", tol.elapsed, base.elapsed);
}

/// A must not hurt real loss: a lost packet is still recovered promptly.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn reorder_tolerance_keeps_recovering_real_loss() {
    let total = 1024 * 1024;
    let net = || Net { loss_permille: 20, reorder_permille: 0, delay_ms: 40 };
    let base = download_cfg(total, net(), Noise::default(), "").await;
    let tol = download_cfg(total, net(), Noise::default(), "reorder_tolerance_ms = 40").await;
    report("2% loss (off)", &base);
    report("2% loss (tol 40)", &tol);
    assert_eq!(tol.delivered, total);
    assert!(tol.elapsed.as_secs_f64() < base.elapsed.as_secs_f64() * 1.25 + 0.5, "{:?} vs {:?}", tol.elapsed, base.elapsed);
}

/// Tolerance sweep on reordering and on real loss (manual: cargo test --release
/// reorder_tolerance_sweep -- --ignored --nocapture).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn reorder_tolerance_sweep() {
    let total = 1024 * 1024;
    let clean = download(total, Net { loss_permille: 0, reorder_permille: 0, delay_ms: 40 }).await;
    for (label, l, r) in [("10% reorder", 0, 100), ("2% loss", 20, 0), ("reorder+2% loss", 20, 100)] {
        for tol in [0u64, 10, 20, 40, 80] {
            let extra = if tol == 0 { String::new() } else { format!("reorder_tolerance_ms = {tol}") };
            let mut t = vec![];
            let mut e = 0.0;
            for _ in 0..3 {
                let o = download_cfg(total, Net { loss_permille: l, reorder_permille: r, delay_ms: 40 }, Noise::default(), &extra).await;
                t.push(o.elapsed.as_secs_f64()); e = extra_pct(&o, &clean);
            }
            t.sort_by(|a, b| a.partial_cmp(b).unwrap());
            println!("SWEEP {:<16} tol {:>3} ms: median {:>5.2}s (min {:.2} max {:.2}) extra pkts {:.1}%", label, tol, t[1], t[0], t[2], e);
        }
    }
}


/// Manual calibration of the path signals the panel's agent classifies on
/// (cargo test --release signal_table -- --ignored --nocapture).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn signal_table() {
    let total = 1024 * 1024;
    println!("SIG scenario (tol)          | rx_data  dup  ooo  absorbed | sender: sent retx_to retx_nack rtt_samples");
    for sc in scenarios() {
        for tol in [0u64, 40] {
            let extra = if tol == 0 { String::new() } else { format!("reorder_tolerance_ms = {tol}") };
            let o = download_cfg(total, Net { ..sc.net }, sc.noise, &extra).await;
            println!("SIG {:<20} {:>3} | {:>7} {:>4} {:>4} {:>8} | {:>16} {:>6} {:>8} {:>11}  ({:.1}s)",
                     sc.name, tol, o.rx.rx_data, o.rx.dup_rx, o.rx.ooo_rx, o.rx.absorbed,
                     o.tx.data_sent, o.tx.retx_timeout, o.tx.retx_nack, o.tx.rtt_samples, o.elapsed.as_secs_f64());
        }
    }
}
