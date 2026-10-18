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
