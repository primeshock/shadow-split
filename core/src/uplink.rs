//! Split-mode uplink: the Iran side sends everything over authenticated TCP
//! (usually through a local SOCKS5 proxy) instead of forging packets; the
//! abroad side keeps sending its forged-source downlink unchanged.
//!
//! Wire: after a mutual challenge-response handshake keyed by the PSK, the
//! stream carries frames `[u16 len][ShadowPacket bytes (already HMAC'd)]`.
//! `len == 0` is a keepalive (client ping / server pong).  The stream is only
//! a datagram carrier: ARQ above it repairs anything a cut or a drop loses.
//!
//! Handshake (all HMAC-SHA256 under the PSK-derived key, 5 s budget):
//!   C -> S  "SSU1" | cn(16) | HMAC("hello" | "SSU1" | cn)
//!   S -> C  sn(16) | HMAC("chal" | cn | sn)            (server proves the key)
//!   C -> S  HMAC("proof" | sn | cn)                    (client proves the key)
//!   S -> C  0x01
//! A replayed HELLO gets a fresh `sn`, so a recorded proof is useless.

use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering::{Relaxed, SeqCst}};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::{anyhow, bail, Result};
use bytes::Bytes;
use hmac::{Hmac, Mac};
use sha2::Sha256;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, Semaphore};

use crate::config::Config;
use crate::packet::{PacketAuth, ShadowPacket};
use crate::raw_socket::{OutPacket, RawSender};
use crate::socks5_client::{connect_direct, connect_via, UplinkError};

type HmacSha256 = Hmac<Sha256>;

const MAGIC: &[u8; 4] = b"SSU1";
const NONCE: usize = 16;
const TAG: usize = 32;
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(5);
/// Per-connection queue towards the proxy.  Bounded: when it is full the frame
/// is dropped (counted) and ARQ resends it, so memory never grows.
const CONN_QUEUE: usize = 512;
const SERVER_IDLE: Duration = Duration::from_secs(30);
const MAX_UNAUTH: usize = 32;
const FAIL_LIMIT: u32 = 8;
const FAIL_WINDOW: Duration = Duration::from_secs(60);

// ── primitives ───────────────────────────────────────────────────────────────

fn mac(key: &[u8], parts: &[&[u8]]) -> HmacSha256 {
    let mut m = HmacSha256::new_from_slice(key).expect("HMAC accepts any key length");
    for p in parts { m.update(p); }
    m
}
fn tag(key: &[u8], parts: &[&[u8]]) -> [u8; TAG] {
    let mut t = [0u8; TAG];
    t.copy_from_slice(&mac(key, parts).finalize().into_bytes());
    t
}
/// Constant-time check.
fn verify(key: &[u8], parts: &[&[u8]], t: &[u8]) -> bool { mac(key, parts).verify_slice(t).is_ok() }

/// The client HELLO message (exposed for tests).
pub fn hello_bytes(key: &[u8], cn: &[u8; NONCE]) -> Vec<u8> {
    let mut v = Vec::with_capacity(4 + NONCE + TAG);
    v.extend_from_slice(MAGIC);
    v.extend_from_slice(cn);
    v.extend_from_slice(&tag(key, &[b"hello", MAGIC, cn]));
    v
}
/// The client proof for a given server nonce (exposed for tests).
pub fn proof_tag(key: &[u8], sn: &[u8], cn: &[u8]) -> [u8; TAG] { tag(key, &[b"proof", sn, cn]) }

pub async fn read_frame<R: AsyncRead + Unpin>(r: &mut R) -> std::io::Result<Bytes> {
    let mut l = [0u8; 2];
    r.read_exact(&mut l).await?;
    let n = u16::from_be_bytes(l) as usize;
    let mut b = vec![0u8; n];
    r.read_exact(&mut b).await?;
    Ok(Bytes::from(b))
}

pub async fn write_frame<W: AsyncWrite + Unpin>(w: &mut W, data: &[u8]) -> std::io::Result<()> {
    let mut v = Vec::with_capacity(2 + data.len());
    v.extend_from_slice(&(data.len() as u16).to_be_bytes());
    v.extend_from_slice(data);
    w.write_all(&v).await
}

/// Client side of the handshake.
pub async fn client_handshake<S: AsyncRead + AsyncWrite + Unpin>(s: &mut S, key: &[u8]) -> Result<(), UplinkError> {
    let run = async {
        let cn: [u8; NONCE] = rand::random();
        s.write_all(&hello_bytes(key, &cn)).await.map_err(|e| UplinkError::HandshakeFailed(e.to_string()))?;
        let mut ch = [0u8; NONCE + TAG];
        s.read_exact(&mut ch).await.map_err(|_| UplinkError::HandshakeFailed(
            "the server closed the connection during the handshake (wrong pre_shared_key, or not a Shadow Split uplink port)".into()))?;
        let (sn, t) = ch.split_at(NONCE);
        if !verify(key, &[b"chal", &cn, sn], t) {
            return Err(UplinkError::HandshakeFailed("the server did not prove knowledge of the pre_shared_key".into()));
        }
        s.write_all(&proof_tag(key, sn, &cn)).await.map_err(|e| UplinkError::HandshakeFailed(e.to_string()))?;
        let mut ok = [0u8; 1];
        s.read_exact(&mut ok).await.map_err(|_| UplinkError::HandshakeFailed("the server rejected the proof".into()))?;
        if ok[0] != 1 { return Err(UplinkError::HandshakeFailed("unexpected server reply".into())); }
        Ok(())
    };
    tokio::time::timeout(HANDSHAKE_TIMEOUT, run).await.map_err(|_| UplinkError::HandshakeTimeout)?
}

/// Server side of the handshake.  On a wrong key nothing is sent back.
pub async fn server_handshake<S: AsyncRead + AsyncWrite + Unpin>(s: &mut S, key: &[u8]) -> Result<()> {
    let run = async {
        let mut h = [0u8; 4 + NONCE + TAG];
        s.read_exact(&mut h).await?;
        if &h[..4] != MAGIC { bail!("bad magic"); }
        let cn = &h[4..4 + NONCE];
        if !verify(key, &[b"hello", MAGIC, cn], &h[4 + NONCE..]) { bail!("bad HELLO tag"); }
        let sn: [u8; NONCE] = rand::random();
        let mut ch = Vec::with_capacity(NONCE + TAG);
        ch.extend_from_slice(&sn);
        ch.extend_from_slice(&tag(key, &[b"chal", cn, &sn]));
        s.write_all(&ch).await?;
        let mut p = [0u8; TAG];
        s.read_exact(&mut p).await?;
        if !verify(key, &[b"proof", &sn, cn], &p) { bail!("bad proof"); }
        s.write_all(&[1]).await?;
        Ok(())
    };
    tokio::time::timeout(HANDSHAKE_TIMEOUT, run).await.map_err(|_| anyhow!("handshake timeout"))?
}

// ── client ───────────────────────────────────────────────────────────────────

/// Counters for the stats line / panel.
pub struct UplinkStats {
    /// Bytes written to the proxy stream (frames incl. 2-byte length prefix;
    /// TCP/proxy overhead not included).
    pub bytes_proxy: AtomicU64,
    pub frames: AtomicU64,
    pub reconnects: AtomicU64,
    pub connect_failures: AtomicU64,
    /// Frames dropped because the stream was down or its queue full.
    pub dropped: AtomicU64,
    /// Last keepalive round trip in ms (0 = none yet).
    pub rtt_ms: AtomicU64,
    /// Number of connections currently up.
    pub connected: AtomicU32,
    pub conn_frames: Vec<AtomicU64>,
    /// ACK frames replaced by a newer cumulative ACK before being sent.
    pub acks_coalesced: AtomicU64,
    /// Writes to the proxy (frames/batches = average batch size).
    pub batches: AtomicU64,
    /// Wire bytes of spoofed packets received on the downlink (fed by the client binary).
    pub downlink_bytes_spoof: AtomicU64,
}

impl UplinkStats {
    fn new(conns: usize) -> Self {
        Self {
            bytes_proxy: AtomicU64::new(0), frames: AtomicU64::new(0), reconnects: AtomicU64::new(0),
            connect_failures: AtomicU64::new(0), dropped: AtomicU64::new(0), rtt_ms: AtomicU64::new(0),
            connected: AtomicU32::new(0), conn_frames: (0..conns).map(|_| AtomicU64::new(0)).collect(),
            acks_coalesced: AtomicU64::new(0), batches: AtomicU64::new(0), downlink_bytes_spoof: AtomicU64::new(0),
        }
    }

    /// Proxy bytes as a percentage of the spoofed downlink bytes.
    pub fn proxy_share_pct(&self) -> f64 {
        let d = self.downlink_bytes_spoof.load(SeqCst);
        if d == 0 { 0.0 } else { self.bytes_proxy.load(SeqCst) as f64 * 100.0 / d as f64 }
    }

    /// One-line JSON for the panel (no secrets).
    pub fn to_json(&self) -> String {
        format!(
            "{{\"uplink_connected\":{},\"uplink_bytes_proxy\":{},\"uplink_frames\":{},\"uplink_reconnects\":{},\"uplink_connect_failures\":{},\"uplink_dropped\":{},\"uplink_rtt_ms\":{},\"acks_coalesced\":{},\"uplink_batches\":{},\"downlink_bytes_spoof\":{},\"proxy_share_pct\":{:.2}}}",
            self.connected.load(SeqCst), self.bytes_proxy.load(SeqCst), self.frames.load(SeqCst), self.reconnects.load(SeqCst),
            self.connect_failures.load(SeqCst), self.dropped.load(SeqCst), self.rtt_ms.load(SeqCst), self.acks_coalesced.load(SeqCst), self.batches.load(SeqCst),
            self.downlink_bytes_spoof.load(SeqCst), self.proxy_share_pct())
    }
}

#[derive(Clone)]
pub struct UplinkClientOpts {
    /// `host:port` of the SOCKS5 proxy; empty = plain TCP.
    pub proxy: String,
    pub user: String,
    pub pass: String,
    /// The abroad server's uplink listener.
    pub host: String,
    pub port: u16,
    pub conns: usize,
    pub key: Vec<u8>,
    pub connect_timeout: Duration,
    pub ping_every: Duration,
    /// No keepalive reply / blocked write for this long = dead stream.
    pub dead_after: Duration,
    /// Coalescing window for data/other frames (flushed earlier at ~1400 B; SYN/FIN at once).
    pub batch: Duration,
    /// How long a pending cumulative ACK may wait for a newer one.
    pub ack_delay: Duration,
    /// ACK coalescing: up to this many consecutive ACKs of a tunnel collapse into
    /// one frame (1 = off).  The sender's window grows per ACK received, so a
    /// high value saves proxy bytes but slows slow-start; see the README table.
    pub ack_every: u32,
}

impl UplinkClientOpts {
    pub fn new(proxy: String, host: String, port: u16, conns: usize, key: Vec<u8>) -> Self {
        Self { proxy, user: String::new(), pass: String::new(), host, port, conns: conns.max(1), key,
               connect_timeout: Duration::from_secs(10), ping_every: Duration::from_secs(2), dead_after: Duration::from_secs(7),
               batch: Duration::from_millis(5), ack_delay: Duration::from_millis(10), ack_every: 1 }
    }
    pub fn from_config(cfg: &Config) -> Self {
        let mut o = Self::new(cfg.uplink_proxy.trim().to_string(), cfg.peer_real_ip.to_string(), cfg.uplink_port,
                              cfg.uplink_conns, crate::packet::derive_key(&cfg.pre_shared_key));
        o.user = cfg.uplink_proxy_user.clone();
        o.pass = cfg.uplink_proxy_pass.clone();
        o.ack_every = cfg.uplink_ack_every;
        o
    }
}

/// One connect + handshake attempt (also used by the panel's "Test uplink").
pub async fn open_conn(o: &UplinkClientOpts) -> Result<TcpStream, UplinkError> {
    let mut s = if o.proxy.is_empty() {
        connect_direct(&o.host, o.port, o.connect_timeout).await?
    } else {
        let auth = if o.user.is_empty() { None } else { Some((o.user.as_str(), o.pass.as_str())) };
        connect_via(&o.proxy, auth, &o.host, o.port, o.connect_timeout).await?
    };
    client_handshake(&mut s, &o.key).await?;
    Ok(s)
}

/// Start the uplink: returns the sender the client `TunnelManager` uses in
/// place of the raw-socket sender, plus the counters.  Needs a tokio runtime.
pub fn spawn_client(opts: UplinkClientOpts) -> (RawSender, Arc<UplinkStats>) {
    let n = opts.conns.max(1);
    let stats = Arc::new(UplinkStats::new(n));
    let opts = Arc::new(opts);
    let live: Arc<Vec<AtomicBool>> = Arc::new((0..n).map(|_| AtomicBool::new(false)).collect());
    let mut queues = Vec::with_capacity(n);
    for i in 0..n {
        let (tx, rx) = mpsc::channel::<Bytes>(CONN_QUEUE);
        queues.push(tx);
        tokio::spawn(conn_task(i, opts.clone(), rx, stats.clone(), live.clone()));
    }
    let (tx, mut rx) = mpsc::channel::<OutPacket>(8192);
    let st = stats.clone();
    tokio::spawn(async move {
        while let Some(p) = rx.recv().await {
            let payload = match p {
                OutPacket::Udp { payload, .. } | OutPacket::Icmp { payload, .. } | OutPacket::IcmpReply { payload, .. } => payload,
            };
            if payload.len() < 10 || payload.len() > u16::MAX as usize { st.dropped.fetch_add(1, Relaxed); continue; }
            // ShadowPacket header: magic(4) version(1) kind(1) tunnel_id(4)...
            let id = u32::from_be_bytes([payload[6], payload[7], payload[8], payload[9]]) as usize;
            let mut slot = id % n;
            // Fail over to another live uplink connection when this tunnel's preferred
            // connection is temporarily down/reconnecting, avoiding unnecessary blackouts.
            if n > 1 && !live[slot].load(Relaxed) {
                for off in 1..n {
                    let cand = (slot + off) % n;
                    if live[cand].load(Relaxed) {
                        slot = cand;
                        break;
                    }
                }
            }
            if queues[slot].try_send(payload).is_err() { st.dropped.fetch_add(1, Relaxed); }
        }
    });
    (RawSender::from_channel(tx), stats)
}

async fn conn_task(idx: usize, o: Arc<UplinkClientOpts>, mut rx: mpsc::Receiver<Bytes>, st: Arc<UplinkStats>, live: Arc<Vec<AtomicBool>>) {
    let mut backoff = Duration::from_millis(200);
    loop {
        match open_conn(&o).await {
            Ok(stream) => {
                log::info!("uplink[{}] connected via {}", idx, if o.proxy.is_empty() { "direct TCP" } else { "SOCKS5 proxy" });
                live[idx].store(true, SeqCst);
                st.connected.fetch_add(1, SeqCst);
                backoff = Duration::from_millis(200);
                let end = run_conn(idx, stream, &o, &mut rx, &st).await;
                live[idx].store(false, SeqCst);
                st.connected.fetch_sub(1, SeqCst);
                match end {
                    Ok(()) => return, // senders gone: shutting down
                    Err(e) => { st.reconnects.fetch_add(1, Relaxed); log::warn!("uplink[{}] lost: {}", idx, e); }
                }
            }
            Err(e) => {
                st.connect_failures.fetch_add(1, Relaxed);
                log::warn!("uplink[{}] cannot connect: {} (retry in {} ms)", idx, e, backoff.as_millis());
            }
        }
        let jitter = Duration::from_millis(rand::random::<u64>() % (backoff.as_millis() as u64 / 4 + 1));
        if !drain_for(&mut rx, backoff + jitter, &st).await { return; }
        backoff = (backoff * 2).min(Duration::from_secs(10));
    }
}

/// While the stream is down, frames are dropped (ARQ resends them) so the
/// queue neither fills nor delivers stale data after the reconnect.
async fn drain_for(rx: &mut mpsc::Receiver<Bytes>, d: Duration, st: &UplinkStats) -> bool {
    let end = tokio::time::sleep(d);
    tokio::pin!(end);
    loop {
        tokio::select! {
            _ = &mut end => return true,
            f = rx.recv() => match f { Some(_) => { st.dropped.fetch_add(1, SeqCst); } None => return false },
        }
    }
}

/// Batch under construction for one connection: frames are appended, a newer
/// cumulative ACK replaces an older unsent one of the same tunnel, and the whole
/// batch goes out in a single write.
#[derive(Default)]
struct Batch {
    buf: Vec<u8>,
    frames: u64,
    /// tunnel id -> (offset of its pending ACK frame, its ack number, ACKs folded into it)
    acks: HashMap<u32, (usize, u32, u32)>,
    deadline: Option<Instant>,
}

enum Class { Urgent, Ack, Normal }

fn classify(p: &[u8]) -> Class {
    // ShadowPacket: magic(4) version(1) kind(1) ... ; kinds: 1 Ack, 3 Syn, 4 SynAck, 5 Fin
    match p.get(5) { Some(1) => Class::Ack, Some(3) | Some(4) | Some(5) => Class::Urgent, _ => Class::Normal }
}

impl Batch {
    /// Add one frame; returns true when the batch must be flushed right now.
    fn add(&mut self, f: &Bytes, o: &UplinkClientOpts, st: &UplinkStats) -> bool {
        let class = classify(f);
        let now = Instant::now();
        let mut delay = o.batch;
        if let Class::Ack = class {
            if f.len() >= 18 {
                // tunnel_id at 6..10, ack at 14..18 (seq 10..14)
                let tid = u32::from_be_bytes([f[6], f[7], f[8], f[9]]);
                let ack = u32::from_be_bytes([f[14], f[15], f[16], f[17]]);
                if o.ack_every > 1 {
                    if let Some(&(off, old, folded)) = self.acks.get(&tid) {
                        let newer = (ack.wrapping_sub(old) as i32) > 0; // a duplicate ACK must stay: it is a loss signal
                        if newer && folded < o.ack_every && self.buf.len() >= off + 2 + f.len() && self.buf[off..off + 2] == (f.len() as u16).to_be_bytes() {
                            self.buf[off + 2..off + 2 + f.len()].copy_from_slice(f);
                            let next_folded = folded + 1;
                            self.acks.insert(tid, (off, ack, next_folded));
                            st.acks_coalesced.fetch_add(1, Relaxed);
                            return next_folded >= o.ack_every;
                        }
                    }
                    self.acks.insert(tid, (self.buf.len(), ack, 1));
                    delay = o.ack_delay;
                }
            }
        }
        self.buf.extend_from_slice(&(f.len() as u16).to_be_bytes());
        self.buf.extend_from_slice(f);
        self.frames += 1;
        let due = now + delay;
        self.deadline = Some(self.deadline.map_or(due, |d| d.min(due)));
        matches!(class, Class::Urgent) || self.buf.len() >= 1400
    }
    fn swap_into(&mut self, dst: &mut Vec<u8>) -> u64 {
        self.deadline = None;
        self.acks.clear();
        dst.clear();
        std::mem::swap(&mut self.buf, dst);
        std::mem::take(&mut self.frames)
    }
}

async fn run_conn(idx: usize, stream: TcpStream, o: &UplinkClientOpts, rx: &mut mpsc::Receiver<Bytes>, st: &Arc<UplinkStats>) -> Result<()> {
    let (rd, mut wr) = stream.into_split();
    let mut rd = BufReader::with_capacity(64 * 1024, rd);
    let born = Instant::now();
    let last_rx = Arc::new(AtomicU64::new(0)); // ms since `born` of the last frame from the server
    let ping_sent: Arc<Mutex<Option<Instant>>> = Arc::new(Mutex::new(None));
    let (lr, ps, st2) = (last_rx.clone(), ping_sent.clone(), st.clone());
    let mut reader = tokio::spawn(async move {
        loop {
            match read_frame(&mut rd).await {
                Ok(f) => {
                    lr.store(born.elapsed().as_millis() as u64, SeqCst);
                    if f.is_empty() {
                        if let Some(t) = ps.lock().unwrap().take() { st2.rtt_ms.store(t.elapsed().as_millis().max(1) as u64, SeqCst); }
                    }
                }
                Err(e) => return e,
            }
        }
    });
    let mut tick = tokio::time::interval(o.ping_every);
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut batch = Batch { buf: Vec::with_capacity(16 * 1024), ..Batch::default() };
    let mut write_buf: Vec<u8> = Vec::with_capacity(16 * 1024);
    let idle = Instant::now() + Duration::from_secs(3600);
    loop {
        let mut flush;
        tokio::select! {
            f = rx.recv() => {
                let Some(f) = f else { reader.abort(); return Ok(()) };
                flush = batch.add(&f, o, st);
                // Greedily coalesce immediately-queued frames up to 16 KiB to cut TCP write syscalls.
                while batch.buf.len() < 16 * 1024 {
                    match rx.try_recv() {
                        Ok(more) => { if batch.add(&more, o, st) { flush = true; } }
                        Err(_) => break,
                    }
                }
            }
            _ = tokio::time::sleep_until(batch.deadline.unwrap_or(idle).into()), if batch.deadline.is_some() => { flush = true; }
            _ = tick.tick() => {
                let silent = (born.elapsed().as_millis() as u64).saturating_sub(last_rx.load(SeqCst));
                if silent > o.dead_after.as_millis() as u64 { reader.abort(); bail!("no keepalive reply for {} ms", silent); }
                ping_sent.lock().unwrap().get_or_insert_with(Instant::now);
                batch.buf.extend_from_slice(&[0, 0]); // keepalive frame
                flush = true;
            }
            e = &mut reader => {
                let e = e.map(|e| e.to_string()).unwrap_or_else(|e| e.to_string());
                bail!("stream closed: {}", e);
            }
        }
        if flush && !batch.buf.is_empty() {
            let frames = batch.swap_into(&mut write_buf);
            match tokio::time::timeout(o.dead_after, wr.write_all(&write_buf)).await {
                Err(_) => { reader.abort(); bail!("write stalled for {} ms", o.dead_after.as_millis()); }
                Ok(Err(e)) => { reader.abort(); bail!("write failed: {}", e); }
                Ok(Ok(())) => {
                    st.bytes_proxy.fetch_add(write_buf.len() as u64, Relaxed);
                    st.frames.fetch_add(frames, Relaxed);
                    st.batches.fetch_add(1, Relaxed);
                    st.conn_frames[idx].fetch_add(frames, Relaxed);
                }
            }
        }
    }
}

// ── server ───────────────────────────────────────────────────────────────────

#[derive(Default)]
pub struct UplinkServerStats {
    pub accepted: AtomicU64,
    pub auth_failed: AtomicU64,
    pub rejected: AtomicU64,
    pub frames_rx: AtomicU64,
    pub bytes_rx: AtomicU64,
    pub bad_frames: AtomicU64,
    /// Authenticated uplink connections open right now.
    pub active: AtomicU32,
}

/// Per-source failure limiter: too many failed handshakes in a window and the
/// source is refused before any work is done.
#[derive(Default)]
struct FailLimiter(Mutex<HashMap<IpAddr, (u32, Instant)>>);

impl FailLimiter {
    fn blocked(&self, ip: IpAddr) -> bool {
        let mut m = self.0.lock().unwrap();
        match m.get(&ip) {
            Some((n, since)) if since.elapsed() < FAIL_WINDOW => *n >= FAIL_LIMIT,
            Some(_) => { m.remove(&ip); false }
            None => false,
        }
    }
    fn fail(&self, ip: IpAddr) {
        let mut m = self.0.lock().unwrap();
        if m.len() >= 4096 {
            m.retain(|_, (_, t)| t.elapsed() < FAIL_WINDOW);
            if m.len() >= 4096 {
                let drop_keys: Vec<IpAddr> = m.keys().copied().filter(|k| *k != ip).take(m.len() - 4095).collect();
                for k in drop_keys { m.remove(&k); }
            }
        }
        let e = m.entry(ip).or_insert((0, Instant::now()));
        if e.1.elapsed() >= FAIL_WINDOW { *e = (0, Instant::now()); }
        e.0 += 1;
    }
}

/// Accept uplink connections and feed authenticated frames to `tx` as
/// `(peer_real_ip, packet)`.  The stream's own source address (a proxy exit)
/// is deliberately never used: the downlink always goes to the configured
/// peer, and authentication here is the handshake plus the packet HMAC.
pub async fn serve_uplink(listener: TcpListener, key: Vec<u8>, peer_ip: Ipv4Addr, tx: mpsc::Sender<(Ipv4Addr, ShadowPacket)>, stats: Arc<UplinkServerStats>) {
    let auth = Arc::new(PacketAuth::new(&key));
    let key = Arc::new(key);
    let unauth = Arc::new(Semaphore::new(MAX_UNAUTH));
    let limiter = Arc::new(FailLimiter::default());
    loop {
        let (sock, addr) = match listener.accept().await {
            Ok(v) => v,
            Err(e) => { log::warn!("uplink accept: {}", e); tokio::time::sleep(Duration::from_millis(200)).await; continue; }
        };
        if limiter.blocked(addr.ip()) { stats.rejected.fetch_add(1, Relaxed); continue; }
        let Ok(permit) = unauth.clone().try_acquire_owned() else { stats.rejected.fetch_add(1, Relaxed); continue };
        stats.accepted.fetch_add(1, Relaxed);
        let (key, auth, tx, stats, limiter) = (key.clone(), auth.clone(), tx.clone(), stats.clone(), limiter.clone());
        tokio::spawn(async move {
            let mut s = sock;
            let _ = s.set_nodelay(true);
            if let Err(e) = server_handshake(&mut s, &key).await {
                stats.auth_failed.fetch_add(1, Relaxed);
                limiter.fail(addr.ip());
                log::debug!("uplink handshake from {} failed: {}", addr.ip(), e);
                return;
            }
            drop(permit);
            stats.active.fetch_add(1, SeqCst);
            serve_conn(s, &auth, peer_ip, &tx, &stats).await;
            stats.active.fetch_sub(1, SeqCst);
        });
    }
}

async fn serve_conn(s: TcpStream, auth: &PacketAuth, peer_ip: Ipv4Addr, tx: &mpsc::Sender<(Ipv4Addr, ShadowPacket)>, st: &UplinkServerStats) {
    let (rd, mut wr) = s.into_split();
    let mut rd = BufReader::with_capacity(64 * 1024, rd);
    let mut bad_run = 0u32;
    loop {
        let f = match tokio::time::timeout(SERVER_IDLE, read_frame(&mut rd)).await {
            Ok(Ok(f)) => f,
            _ => return,
        };
        if f.is_empty() {
            if tokio::time::timeout(Duration::from_secs(10), wr.write_all(&[0u8, 0u8])).await.ok().and_then(|r| r.ok()).is_none() { return; }
            continue;
        }
        st.bytes_rx.fetch_add(f.len() as u64 + 2, Relaxed);
        match ShadowPacket::decode_authenticated_with(f, auth) {
            Ok(pkt) => {
                bad_run = 0;
                st.frames_rx.fetch_add(1, Relaxed);
                if tx.send((peer_ip, pkt)).await.is_err() { return; }
            }
            Err(_) => {
                st.bad_frames.fetch_add(1, Relaxed);
                bad_run += 1;
                if bad_run >= 16 { return; }
            }
        }
    }
}

impl UplinkServerStats {
    /// One-line JSON for the panel (no secrets).
    pub fn to_json(&self) -> String {
        format!(
            "{{\"uplink_active\":{},\"uplink_accepted\":{},\"uplink_auth_failed\":{},\"uplink_rejected\":{},\"uplink_frames_rx\":{},\"uplink_bytes_rx\":{},\"uplink_bad_frames\":{}}}",
            self.active.load(SeqCst), self.accepted.load(SeqCst), self.auth_failed.load(SeqCst), self.rejected.load(SeqCst),
            self.frames_rx.load(SeqCst), self.bytes_rx.load(SeqCst), self.bad_frames.load(SeqCst))
    }
}

/// Write `json` next to the core stats file as `<stats>.<suffix>.json` (atomic
/// rename); a no-op without SHADOW_STATS_FILE.  Failures never affect the tunnel.
pub fn write_side_file(suffix: &str, json: &str) {
    let Some(base) = crate::stats::stats_file_path() else { return };
    let base = base.strip_suffix(".json").unwrap_or(&base).to_string();
    let path = format!("{base}.{suffix}.json");
    let tmp = format!("{path}.tmp");
    if std::fs::write(&tmp, json).and_then(|_| std::fs::rename(&tmp, &path)).is_err() {
        log::debug!("could not write {}", path);
    }
}
