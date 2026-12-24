//! Reproducible micro- and macro-benchmarks for the Shadow Split core.
//!
//! Run in release mode:
//!   cargo test --manifest-path core/Cargo.toml --release --offline -- --ignored --nocapture perf_bench

use std::net::Ipv4Addr;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::Arc;
use std::time::{Duration, Instant};

use bytes::Bytes;
use tokio::sync::mpsc;

use crate::arq::SrArq;
use crate::config::Config;
use crate::packet::{derive_key, ShadowPacket};
use crate::raw_socket::{OutPacket, RawSender};
use crate::tunnel::{PeerAddr, TunnelManager};

const KEY: &str = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";

fn bench_cfg(is_server: bool, extra: &str) -> Arc<Config> {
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

fn bench_peer(is_server: bool) -> PeerAddr {
    PeerAddr {
        local_spoof: Ipv4Addr::new(8, 8, 8, if is_server { 2 } else { 1 }),
        peer_real: Ipv4Addr::new(10, 0, 0, if is_server { 1 } else { 2 }),
        data_port: 40001,
        icmp_id: 4242,
        is_server,
    }
}

#[test]
#[ignore]
fn perf_bench_micro_packet_crypto_and_builders() {
    let key = derive_key(KEY);
    let payload = Bytes::from(vec![0x5Au8; 1380]);
    let pkt = ShadowPacket::new_data(0x11223344, 1, 1, 128, payload.clone());

    // 1. Authenticated encode + decode round-trip (cached PacketAuth — real hot path)
    let auth = crate::packet::PacketAuth::new(&key);
    let iters = 100_000usize;
    let t0 = Instant::now();
    let mut acc = 0usize;
    for i in 0..iters {
        let mut p = pkt.clone();
        p.seq = i as u32;
        let wire = p.encode_authenticated_with(&auth);
        let dec = ShadowPacket::decode_authenticated_with(wire, &auth).unwrap();
        acc = acc.wrapping_add(dec.payload.len());
    }
    let dt = t0.elapsed();
    let mbps = (iters as f64 * 1380.0 * 8.0) / dt.as_secs_f64() / 1e6;
    println!(
        "BENCH packet_auth_roundtrip: {} pkts in {:.3}s | {:.1} ns/pkt | {:.1} Mbps (acc={})",
        iters,
        dt.as_secs_f64(),
        dt.as_nanos() as f64 / iters as f64,
        mbps,
        acc
    );

    // 2. Raw IPv4/UDP + IPv4/ICMP packet build (zero-alloc scratch buffer — real hot path)
    let wire_sample = pkt.encode_authenticated_with(&auth);
    let src = Ipv4Addr::new(8, 8, 8, 1);
    let dst = Ipv4Addr::new(10, 0, 0, 2);
    let mut scratch = [0u8; 2048];
    let t1 = Instant::now();
    let mut bacc = 0usize;
    for i in 0..iters {
        let n = crate::raw_socket::build_udp_packet_into(&mut scratch, i as u16, src, dst, 40001, 40001, &wire_sample).unwrap();
        bacc = bacc.wrapping_add(n ^ (scratch[26] as usize));
    }
    let dt1 = t1.elapsed();
    println!(
        "BENCH build_udp_packet:      {} pkts in {:.3}s | {:.1} ns/pkt | {:.2} Mpps (acc={})",
        iters,
        dt1.as_secs_f64(),
        dt1.as_nanos() as f64 / iters as f64,
        iters as f64 / dt1.as_secs_f64() / 1e6,
        bacc
    );

    let ctrl_sample = ShadowPacket::new_ack(1, 100, 128).encode_authenticated_with(&auth);
    let t2 = Instant::now();
    let mut iacc = 0usize;
    for i in 0..iters {
        let n = crate::raw_socket::build_icmp_echo_into(&mut scratch, i as u16, src, dst, 4242, i as u16, &ctrl_sample, false).unwrap();
        iacc = iacc.wrapping_add(n ^ (scratch[22] as usize));
    }
    let dt2 = t2.elapsed();
    println!(
        "BENCH build_icmp_echo:       {} pkts in {:.3}s | {:.1} ns/pkt | {:.2} Mpps (acc={})",
        iters,
        dt2.as_secs_f64(),
        dt2.as_nanos() as f64 / iters as f64,
        iters as f64 / dt2.as_secs_f64() / 1e6,
        iacc
    );

    // 3. ARQ enqueue + zero-alloc ACK + receive
    let mut sender_arq = SrArq::new(0, 0);
    let mut recv_arq = SrArq::new(0, 0);
    let ops = 200_000usize;
    let t3 = Instant::now();
    let mut delivered = 0usize;
    let mut seq = 0u32;
    while (seq as usize) < ops {
        for _ in 0..32 {
            let mut p = ShadowPacket::new_data(1, 0, 0, 128, payload.clone());
            sender_arq.enqueue(&mut p);
            let (d, _, _) = recv_arq.receive(p);
            delivered += d.len();
            seq = seq.wrapping_add(1);
        }
        let acked = sender_arq.process_ack_count(recv_arq.recv_base());
        assert_eq!(acked, 32);
    }
    let dt3 = t3.elapsed();
    println!(
        "BENCH arq_window_cycle:      {} ops  in {:.3}s | {:.1} ns/op  | {:.2} Mops/s (delivered={})",
        ops,
        dt3.as_secs_f64(),
        dt3.as_nanos() as f64 / ops as f64,
        ops as f64 / dt3.as_secs_f64() / 1e6,
        delivered
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
#[ignore]
async fn perf_bench_macro_tunnel_throughput() {
    use crate::sim_test::{download, Net};

    let cases = [
        ("0ms clean 16MB",      16 * 1024 * 1024, Net { loss_permille: 0,  reorder_permille: 0, delay_ms: 0  }),
        ("40ms clean 4MB",       4 * 1024 * 1024, Net { loss_permille: 0,  reorder_permille: 0, delay_ms: 40 }),
        ("80ms clean 4MB",       4 * 1024 * 1024, Net { loss_permille: 0,  reorder_permille: 0, delay_ms: 80 }),
        ("40ms + 2% loss 2MB",   2 * 1024 * 1024, Net { loss_permille: 20, reorder_permille: 0, delay_ms: 40 }),
    ];

    for (name, bytes, net) in cases {
        let o = download(bytes, net).await;
        assert_eq!(o.delivered, bytes, "{name} incomplete");
        let mbps = (o.delivered as f64 * 8.0) / o.elapsed.as_secs_f64() / 1e6;
        println!(
            "BENCH tunnel {:<20}: {:>7.2} Mbps | {:.3}s | data_pkts={} ctl_pkts={} up/down={:.4} retx={}",
            name,
            mbps,
            o.elapsed.as_secs_f64(),
            o.down_data_pkts,
            o.up_ctl_pkts,
            o.up_per_down(),
            o.tx.retransmits()
        );
    }

    // Concurrent 16 streams @ 40ms one-way (80ms RTT)
    let streams = 16usize;
    let per_stream = 256 * 1024usize;
    let total = streams * per_stream;
    let (c_tx, c_rx) = RawSender::test_channel();
    let (s_tx, s_rx) = RawSender::test_channel();
    let client = TunnelManager::new(c_tx, bench_peer(false), bench_cfg(false, ""));
    let server = TunnelManager::new(s_tx, bench_peer(true), bench_cfg(true, ""));
    let key = derive_key(KEY);
    let (acc_tx, mut acc_rx) = mpsc::channel(32);

    for m in [client.clone(), server.clone()] {
        tokio::spawn(async move {
            let mut iv = tokio::time::interval(Duration::from_millis(25));
            loop {
                iv.tick().await;
                let _ = m.tick().await;
            }
        });
    }

    let wire_pkts = Arc::new(AtomicU64::new(0));
    for (mut rx, to, is_srv, acc) in [
        (c_rx, server.clone(), true, Some(acc_tx)),
        (s_rx, client.clone(), false, None),
    ] {
        let key = key.clone();
        let wp = wire_pkts.clone();
        let (line_tx, mut line_rx) = mpsc::unbounded_channel::<(Instant, ShadowPacket, Ipv4Addr)>();
        let to2 = to.clone();
        let acc2 = acc.clone();
        tokio::spawn(async move {
            while let Some((at, pkt, src)) = line_rx.recv().await {
                let now = Instant::now();
                if at > now {
                    tokio::time::sleep(at - now).await;
                }
                if let Ok(Some((syn, src_ip))) = to2.handle_incoming(src, pkt).await {
                    if let Ok(t) = to2.accept_syn(syn, src_ip).await {
                        if let Some(a) = &acc2 {
                            let _ = a.send(t).await;
                        }
                    }
                }
            }
        });
        tokio::spawn(async move {
            while let Some(out) = rx.recv().await {
                wp.fetch_add(1, Relaxed);
                let payload = match out {
                    OutPacket::Udp { payload, .. }
                    | OutPacket::Icmp { payload, .. }
                    | OutPacket::IcmpReply { payload, .. } => payload,
                };
                if let Ok(pkt) = ShadowPacket::decode_authenticated(payload, &key) {
                    let src = Ipv4Addr::new(8, 8, 8, if is_srv { 1 } else { 2 });
                    let _ = line_tx.send((Instant::now() + Duration::from_millis(40), pkt, src));
                }
            }
        });
    }

    // Server acceptor pushes `per_stream` bytes per accepted tunnel
    tokio::spawn(async move {
        let chunk = Bytes::from(vec![0xCDu8; 32 * 1024]);
        while let Some((_sid, _srx, stx)) = acc_rx.recv().await {
            let chunk = chunk.clone();
            tokio::spawn(async move {
                let mut left = per_stream;
                while left > 0 {
                    let n = left.min(chunk.len());
                    if stx.send(chunk.slice(..n)).await.is_err() {
                        break;
                    }
                    left -= n;
                }
            });
        }
    });

    let t0 = Instant::now();
    let mut joins = Vec::new();
    for _ in 0..streams {
        let c = client.clone();
        joins.push(tokio::spawn(async move {
            let (id, mut rx, _tx) = c.open_tunnel().await.unwrap();
            assert!(c.wait_established(id, Duration::from_secs(5)).await);
            let mut got = 0usize;
            while got < per_stream {
                let b = tokio::time::timeout(Duration::from_secs(20), rx.recv())
                    .await
                    .expect("stream timeout")
                    .expect("stream closed");
                got += b.len();
            }
            c.close_tunnel(id).await;
            got
        }));
    }
    let mut sum = 0usize;
    for j in joins {
        sum += j.await.unwrap();
    }
    let dt = t0.elapsed();
    assert_eq!(sum, total);
    let mbps = (sum as f64 * 8.0) / dt.as_secs_f64() / 1e6;
    println!(
        "BENCH concurrent_16x256KB_40ms: {:>7.2} Mbps | {:.3}s | total={} B | wire_pkts={}",
        mbps,
        dt.as_secs_f64(),
        sum,
        wire_pkts.load(Relaxed)
    );
}
