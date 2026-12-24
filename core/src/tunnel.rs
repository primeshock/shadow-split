//! Tunnel state machine and manager.
//!
//! A [`Tunnel`] represents a single logical bidirectional stream between client
//! and server.  It owns an [`SrArq`] and a [`CongestionControl`] instance.
//!
//! [`TunnelManager`] multiplexes/demultiplexes packets across all active tunnels
//! (keyed by `tunnel_id`), drives ARQ/CC, and provides the async interface used
//! by both the client (SOCKS5) and server (TCP proxy) code.

use std::net::Ipv4Addr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{bail, Result};
use bytes::Bytes;
use dashmap::DashMap;
use tokio::sync::{mpsc, Mutex, Notify};

use crate::arq::{SrArq, MAX_WINDOW};
use crate::congestion::CongestionControl;
use crate::config::{Config, Tuning};
use crate::packet::{PacketAuth, PacketKind, ShadowPacket};
use crate::raw_socket::{OutPacket, RawSender};
use crate::stats::Stats;

const HEARTBEAT_IDLE_TIMEOUT: Duration = Duration::from_secs(5);
const HEARTBEAT_MIN_INTERVAL: Duration = Duration::from_secs(2);
/// An Established tunnel that has received nothing (not even heartbeat
/// acks, sent every ~2s while idle) for this long has a dead peer.
const DEAD_PEER_TIMEOUT: Duration = Duration::from_secs(90);
/// A client tunnel still waiting for its SYN-ACK after this long never will.
const SYN_TIMEOUT: Duration = Duration::from_secs(30);
/// Upper bound on how long a closing tunnel waits for its queued data to be
/// sent and acknowledged before sending FIN.
pub const DRAIN_TIMEOUT: Duration = Duration::from_secs(15);
/// Per-tunnel backlog (in packets, ~5.6 MB at the default MTU) between the
/// shared packet-receive loop and a session's application.  A session whose
/// application stops reading overflows ITS OWN backlog and is closed; it can no
/// longer stall the receive loop - and with it every other session.
const APP_BACKLOG: usize = 4096;

// ── Tunnel state ──────────────────────────────────────────────────────────────

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TunnelState {
    SynSent,
    SynReceived,
    Established,
    Closing,
    Closed,
}

/// Internal state for a single tunnel.
struct Tunnel {
    id:          u32,
    state:       TunnelState,
    arq:         SrArq,
    cc:          CongestionControl,
    /// Deliver received application data to the owner of this tunnel.
    app_tx:      mpsc::Sender<Bytes>,
    last_active: Instant,
    last_heartbeat_sent: Instant,
    /// Start of the current timeout "episode", so one stall backs the RTO off
    /// once instead of on every 100 ms tick.
    last_backoff: Option<Instant>,
    /// Notified whenever the send window opens (ACK received / window update).
    window_notify: Arc<Notify>,
    /// Notified when the tunnel transitions to Established.
    established_notify: Arc<Notify>,
    /// Notified when `send_done` flips true, `in_flight` reaches 0, or the tunnel closes.
    drain_notify: Arc<Notify>,
    /// Set once this tunnel's send task has drained its queue and exited.
    send_done: Arc<AtomicBool>,
    /// Server side: the (peer SYN seq, our SYN-ACK seq) answered with, so a
    /// retransmitted SYN gets the SAME SYN-ACK again instead of a new session.
    syn_ack: Option<(u32, u32)>,
    /// Client side: when the initial SYN was transmitted (cleared if SYN is
    /// retransmitted, per Karn's rule), for calibrating SRTT/RTO on RTT #0.
    syn_sent_at: Option<Instant>,
    /// A task is releasing held-back NACKs for this tunnel (reorder tolerance).
    gap_timer: bool,
}

impl Tunnel {
    fn new(
        id:           u32,
        state:        TunnelState,
        init_seq:     u32,
        init_recv:    u32,
        app_tx:       mpsc::Sender<Bytes>,
        initial_cwnd: f64,
        tuning:       Tuning,
    ) -> Self {
        let mut arq = SrArq::new(init_seq, init_recv);
        arq.set_max_retries(tuning.max_retries);
        let mut cc = CongestionControl::new(initial_cwnd);
        cc.set_rto_min_ms(tuning.rto_min_ms as f64);
        arq.set_reorder_tolerance(Duration::from_millis(tuning.reorder_tolerance_ms));
        cc.set_reorder_tolerance(Duration::from_millis(tuning.reorder_tolerance_ms));
        cc.set_loss_decrease(tuning.loss_decrease_pct as f64 / 100.0);
        Self {
            id,
            state,
            arq,
            cc,
            app_tx,
            last_active: Instant::now(),
            last_heartbeat_sent: Instant::now(),
            last_backoff: None,
            window_notify:      Arc::new(Notify::new()),
            established_notify: Arc::new(Notify::new()),
            drain_notify:       Arc::new(Notify::new()),
            send_done:          Arc::new(AtomicBool::new(false)),
            syn_ack:            None,
            syn_sent_at:        if state == TunnelState::SynSent { Some(Instant::now()) } else { None },
            gap_timer:          false,
        }
    }

    fn touch(&mut self) { self.last_active = Instant::now(); }

    fn is_idle(&self, timeout: Duration) -> bool {
        Instant::now().duration_since(self.last_active) > timeout
    }

    #[inline]
    fn available_window(&self) -> u32 {
        let cap = self.arq.send_window().min(self.cc.effective_window());
        cap.saturating_sub(self.arq.in_flight())
    }

    fn record_rtt(&mut self, rtt_ms: f64) {
        self.cc.on_ack(Some(rtt_ms));
        self.arq.update_rto(self.cc.rtt.rto);
    }

    fn on_loss(&mut self) {
        // tick() runs every 100 ms and an overdue packet stays overdue until
        // its retransmission is acknowledged, so without this guard the RTO
        // doubled on every tick (200 ms -> seconds within half a second) and,
        // with no RTT samples to bring it back down, stayed there.
        if let Some(t) = self.last_backoff {
            if t.elapsed() < self.arq.rto {
                return;
            }
        }
        self.last_backoff = Some(Instant::now());
        self.cc.on_timeout();
        self.arq.update_rto(self.cc.rtt.rto);
    }

    fn apply_syn_ack(&mut self, syn_ack: &ShadowPacket) -> bool {
        if self.state != TunnelState::SynSent {
            return false;
        }
        // Peer SYN consumes one sequence number, so peer DATA starts at seq+1.
        self.arq.set_recv_base(syn_ack.seq.wrapping_add(1));
        self.arq.set_send_window(syn_ack.window as u32);
        if let Some(sent_at) = self.syn_sent_at.take() {
            let rtt_ms = sent_at.elapsed().as_secs_f64() * 1000.0;
            self.cc.rtt.update(rtt_ms);
            self.arq.update_rto(self.cc.rtt.rto);
        }
        self.state = TunnelState::Established;
        true
    }

    fn make_data_packet(&mut self, payload: Bytes) -> ShadowPacket {
        const UNASSIGNED_SEQ: u32 = u32::MAX;
        let ack    = self.arq.recv_base();
        let window = self.arq.recv_window() as u16;
        let mut pkt = ShadowPacket::new_data(self.id, UNASSIGNED_SEQ, ack, window, payload);
        let _seq = self.arq.enqueue(&mut pkt); // assigns sequence and buffers retransmit copy
        pkt
    }
}

/// Create the channel pair for one session's received data.
///
/// Direct bounded channel (`APP_BACKLOG` slots): the receive loop writes via
/// non-blocking `try_send` so a stalled application overflows only its own
/// backlog, with zero extra forwarder task or channel hop per packet.
#[inline]
fn app_channel() -> (mpsc::Sender<Bytes>, mpsc::Receiver<Bytes>) {
    mpsc::channel::<Bytes>(APP_BACKLOG)
}

// ── Remote addressing ─────────────────────────────────────────────────────────

/// The addressing information needed to build spoofed outgoing packets.
#[derive(Debug, Clone)]
pub struct PeerAddr {
    /// Source IP we spoof on outgoing packets.
    pub local_spoof: Ipv4Addr,
    /// Destination IP of the peer (their real address).
    pub peer_real:   Ipv4Addr,
    /// UDP destination port for the data channel.
    pub data_port:   u16,
    /// ICMP echo identifier for the control channel.
    pub icmp_id:     u16,
    /// Whether this endpoint is running in server mode.
    pub is_server:   bool,
}

// ── TunnelManager ─────────────────────────────────────────────────────────────

/// Inner state shared through an `Arc`.
struct Inner {
    tunnels:               DashMap<u32, Arc<Mutex<Tunnel>>>,
    /// Per-tunnel Notify fired when the tunnel reaches Established state.
    established_notifiers: DashMap<u32, Arc<Notify>>,
    sender:  RawSender,
    addr:    PeerAddr,
    cfg:     Arc<Config>,
    /// Precomputed HMAC-SHA256 state derived once from `cfg.pre_shared_key`.
    auth:    PacketAuth,
    /// ARQ/congestion robustness knobs.  Behind a lock so a config reload
    /// (SIGHUP) can change them without restarting the process.
    tuning:  std::sync::RwLock<Tuning>,
    /// Interval counters reported by `spawn_stats_reporter`.
    stats:   Stats,
}

/// Manages all active tunnels.  Cheaply cloneable (`Arc` inside).
#[derive(Clone)]
pub struct TunnelManager(Arc<Inner>);

impl TunnelManager {
    pub fn new(sender: RawSender, addr: PeerAddr, cfg: Arc<Config>) -> Self {
        let auth = PacketAuth::from_psk(&cfg.pre_shared_key);
        let tuning = cfg.tuning();
        Self(Arc::new(Inner {
            tunnels:               DashMap::new(),
            established_notifiers: DashMap::new(),
            sender,
            addr,
            cfg,
            auth,
            tuning: std::sync::RwLock::new(tuning),
            stats:  Stats::default(),
        }))
    }

    // ── Tunnel lifecycle ──────────────────────────────────────────────────────

    /// Open a new client-side tunnel.
    ///
    /// Returns:
    /// - `app_rx`  – receive application data delivered from the peer
    /// - `net_tx`  – send application data into the tunnel
    pub async fn open_tunnel(&self) -> Result<(u32, mpsc::Receiver<Bytes>, mpsc::Sender<Bytes>)> {
        let msb: u32 = if self.0.addr.is_server { 0x8000_0000 } else { 0 };
        let id: u32 = loop {
            let cand = (rand::random::<u32>() & 0x7fff_ffff) | msb;
            if !self.0.tunnels.contains_key(&cand) { break cand; }
        };
        let syn_seq: u32 = rand::random();

        let (app_tx, app_rx) = app_channel();
        let (net_tx, net_rx) = mpsc::channel::<Bytes>(1024);

        let tunnel = Tunnel::new(
            id,
            TunnelState::SynSent,
            syn_seq.wrapping_add(1),  // SYN consumes syn_seq, first DATA is syn_seq+1
            0,
            app_tx,
            self.0.cfg.initial_cwnd,
            self.current_tuning(),
        );
        // Grab the notifiers before inserting (to avoid re-locking).
        let window_notify      = tunnel.window_notify.clone();
        let established_notify = tunnel.established_notify.clone();
        let drain_notify       = tunnel.drain_notify.clone();
        let send_done          = tunnel.send_done.clone();
        self.0.established_notifiers.insert(id, established_notify);
        self.0.tunnels.insert(id, Arc::new(Mutex::new(tunnel)));

        // Send the initial SYN on the control channel before spawning the send task.
        let syn = ShadowPacket::new_syn(id, syn_seq);
        if let Err(e) = self.tx_control(syn.clone()).await {
            self.0.tunnels.remove(&id);
            self.0.established_notifiers.remove(&id);
            return Err(e);
        }

        // Spawn a task that forwards application data to the raw socket.
        self.spawn_send_task(id, net_rx, window_notify, drain_notify, send_done);

        // The SYN (and the SYN-ACK) travel as a single ICMP packet with no
        // retransmission: one lost packet failed the whole connection after a
        // 15 s wait. Re-send the SYN with exponential backoff until the tunnel
        // is established or has gone away.
        {
            let this = self.clone();
            tokio::spawn(async move {
                for wait_ms in [1000u64, 2000, 4000] {
                    tokio::time::sleep(Duration::from_millis(wait_ms)).await;
                    let pending = match this.0.tunnels.get(&id).map(|t| t.clone()) {
                        Some(t) => {
                            let mut g = t.lock().await;
                            if g.state == TunnelState::SynSent {
                                g.syn_sent_at = None; // Karn's rule: retransmitted SYN RTT is ambiguous
                                true
                            } else {
                                false
                            }
                        }
                        None => false,
                    };
                    if !pending { return; }
                    log::debug!("tunnel {} SYN retransmit", id);
                    if this.tx_control(syn.clone()).await.is_err() { return; }
                }
            });
        }

        log::info!("tunnel {} opened (SYN sent)", id);
        Ok((id, app_rx, net_tx))
    }

    /// Accept an incoming SYN packet (server side) and create a tunnel.
    ///
    /// Returns the same triple as `open_tunnel`.
    pub async fn accept_syn(
        &self,
        syn:    ShadowPacket,
        src_ip: Ipv4Addr,
    ) -> Result<(u32, mpsc::Receiver<Bytes>, mpsc::Sender<Bytes>)> {
        let id = syn.tunnel_id;

        // Reject duplicate tunnels.
        if self.0.tunnels.contains_key(&id) {
            bail!("duplicate tunnel id {}", id);
        }

        let our_seq: u32 = rand::random();
        let (app_tx, app_rx) = app_channel();
        let (net_tx, net_rx) = mpsc::channel::<Bytes>(1024);

        let mut tunnel = Tunnel::new(
            id,
            TunnelState::SynReceived,
            our_seq.wrapping_add(1), // SYN-ACK consumes our_seq; first DATA must be seq+1
            syn.seq.wrapping_add(1),
            app_tx,
            self.0.cfg.initial_cwnd,
            self.current_tuning(),
        );
        // Server transitions to Established immediately after SYN-ACK.
        tunnel.state = TunnelState::Established;
        tunnel.syn_ack = Some((syn.seq, our_seq));
        let window_notify = tunnel.window_notify.clone();
        let drain_notify  = tunnel.drain_notify.clone();
        let send_done     = tunnel.send_done.clone();
        self.0.tunnels.insert(id, Arc::new(Mutex::new(tunnel)));

        self.spawn_send_task(id, net_rx, window_notify, drain_notify, send_done);

        let syn_ack = ShadowPacket::new_syn_ack(id, syn.seq, our_seq);
        self.tx_control(syn_ack).await?;

        log::info!("tunnel {} accepted from {}", id, src_ip);
        Ok((id, app_rx, net_tx))
    }

    /// Close a tunnel and notify the peer.
    pub async fn close_tunnel(&self, id: u32) {
        if let Some((_, t)) = self.0.tunnels.remove(&id) {
            let mut t = t.lock().await;
            t.state = TunnelState::Closed;
            // Wake send/drain/handshake waiters immediately.
            t.window_notify.notify_one();
            t.drain_notify.notify_waiters();
            t.established_notify.notify_one();
        }
        self.0.established_notifiers.remove(&id);

        // A FIN is one unacknowledged control packet; losing it left the other
        // side's application hanging until its dead-peer timeout. Send it now
        // and repeat it a couple of times in the background (cheap, and a FIN
        // for a tunnel the peer has already removed is ignored there).
        let fin = ShadowPacket::new_fin(id);
        let _ = self.tx_control(fin.clone()).await;
        let this = self.clone();
        tokio::spawn(async move {
            for wait_ms in [150u64, 400, 1000] {
                tokio::time::sleep(Duration::from_millis(wait_ms)).await;
                let _ = this.tx_control(fin.clone()).await;
            }
        });
    }

    /// Wait (up to `timeout`) until everything the local side queued for this
    /// tunnel has been sent AND acknowledged by the peer. Event-driven via
    /// `drain_notify` (zero 50 ms polling latency).
    pub async fn drain(&self, id: u32, timeout: Duration) {
        let deadline = tokio::time::Instant::now() + timeout;
        loop {
            let Some(tunnel) = self.0.tunnels.get(&id).map(|t| t.clone()) else { return; };
            let (done, notify) = {
                let t = tunnel.lock().await;
                let done = t.state != TunnelState::Established
                    || (t.send_done.load(Ordering::SeqCst) && t.arq.in_flight() == 0);
                (done, t.drain_notify.clone())
            };
            if done {
                return;
            }
            let fut = notify.notified();
            tokio::pin!(fut);
            // Register waiter before re-checking to close any lost-wakeup window.
            fut.as_mut().enable();
            let done2 = {
                let t = tunnel.lock().await;
                t.state != TunnelState::Established
                    || (t.send_done.load(Ordering::SeqCst) && t.arq.in_flight() == 0)
            };
            if done2 {
                return;
            }
            if tokio::time::timeout_at(deadline, fut).await.is_err() {
                return;
            }
        }
    }

    // ── Incoming packet handler ───────────────────────────────────────────────

    /// Route an incoming packet to the appropriate tunnel.
    ///
    /// Returns `Some((tunnel_id, src_ip))` when a SYN is received (server should
    /// call `accept_syn` for that packet).  Returns `None` for all other types.
    pub async fn handle_incoming(
        &self,
        src_ip: Ipv4Addr,
        pkt:    ShadowPacket,
    ) -> Result<Option<(ShadowPacket, Ipv4Addr)>> {
        // RawReceiver only delivers packets that authenticated with our key,
        // so every packet here is proof the peer is alive.
        self.0.stats.add_rx_pkt();

        // SYN packets are not handled internally – hand them back to the caller,
        // unless it is a RETRANSMITTED SYN for a session we already created:
        // then our SYN-ACK was lost, so answer with the same one again (and
        // never open a second session for it).
        if pkt.kind == PacketKind::Syn {
            if let Some(existing) = self.0.tunnels.get(&pkt.tunnel_id).map(|t| t.clone()) {
                let again = existing.lock().await.syn_ack;
                if let Some((peer_seq, our_seq)) = again {
                    if peer_seq == pkt.seq {
                        let _ = self.tx_control(ShadowPacket::new_syn_ack(pkt.tunnel_id, peer_seq, our_seq)).await;
                    }
                }
                return Ok(None);
            }
            return Ok(Some((pkt, src_ip)));
        }

        let tunnel = match self.0.tunnels.get(&pkt.tunnel_id) {
            Some(t) => t.clone(),
            None => {
                log::trace!("received packet for unknown tunnel {} from {}", pkt.tunnel_id, src_ip);
                return Ok(None);
            }
        };

        let mut t = tunnel.lock().await;

        t.touch();

        match pkt.kind {
            PacketKind::Syn => unreachable!(), // handled above

            PacketKind::SynAck => {
                if t.apply_syn_ack(&pkt) {
                    log::info!("tunnel {} established", pkt.tunnel_id);
                    let tid    = t.id;
                    let notify = t.established_notify.clone();
                    let wnotify = t.window_notify.clone();
                    let ack = ShadowPacket::new_ack(tid, pkt.seq.wrapping_add(1), MAX_WINDOW as u16);
                    drop(t);
                    // Wake the task waiting for establishment.  Use
                    // `notify_one`, not `notify_waiters`: the SYN-ACK can be
                    // processed in the window between `open_tunnel` returning
                    // and `wait_established` actually awaiting `notified()`.
                    // `notify_waiters` only wakes already-registered waiters and
                    // drops the signal if none exist, so the waiter would then
                    // block until its timeout even though the tunnel is already
                    // established.  `notify_one` stores a permit in that case,
                    // so the subsequent `notified()` returns immediately.
                    notify.notify_one();
                    // Window may now be available.
                    wnotify.notify_one();
                    self.tx_control(ack).await?;
                }
            }

            PacketKind::Ack => {
                let acked = t.arq.process_ack_count(pkt.ack);
                t.arq.set_send_window(pkt.window as u32);
                if acked == 0 {
                    t.cc.on_duplicate_ack();
                } else if let Some(rtt) = t.arq.take_rtt_sample() {
                    // A measured round trip: updates srtt/rttvar and recomputes
                    // the RTO (also undoing any earlier backoff).
                    t.cc.on_ack_packets(acked, Some(rtt));
                    let rto = t.cc.rtt.rto;
                    t.arq.update_rto(rto);
                    self.0.stats.add_rtt_sample();
                } else {
                    t.cc.on_ack_packets(acked, None);
                }
                // Notify the send task that window space may have opened.
                t.window_notify.notify_one();
                if t.arq.in_flight() == 0 {
                    t.drain_notify.notify_waiters();
                }
            }

            PacketKind::Nack => {
                if let Some(retransmit) = t.arq.process_nack(pkt.seq) {
                    drop(t);
                    self.0.stats.add_retx_nack(1);
                    self.tx_data(retransmit).await?;
                    return Ok(None);
                }
            }

            PacketKind::Data => {
                if t.state != TunnelState::Established {
                    return Ok(None);
                }
                // Honour piggybacked cumulative ACK & window carried on Data packets
                // during bidirectional flows (skipped in O(1) on unidirectional downloads).
                if pkt.window > 0 {
                    t.arq.set_send_window(pkt.window as u32);
                }
                if t.arq.in_flight() > 0 && pkt.ack != t.arq.send_base() {
                    let piggy_acked = t.arq.process_ack_count(pkt.ack);
                    if piggy_acked > 0 {
                        if let Some(rtt) = t.arq.take_rtt_sample() {
                            t.cc.on_ack_packets(piggy_acked, Some(rtt));
                            let rto = t.cc.rtt.rto;
                            t.arq.update_rto(rto);
                            self.0.stats.add_rtt_sample();
                        } else {
                            t.cc.on_ack_packets(piggy_acked, None);
                        }
                        t.window_notify.notify_one();
                        if t.arq.in_flight() == 0 {
                            t.drain_notify.notify_waiters();
                        }
                    }
                }

                let tid = t.id;
                let (deliverable, ack_num, nacks) = t.arq.receive(pkt);
                self.0.stats.add_rx_events(t.arq.take_rx_events());

                let mut close_session: Option<&'static str> = None;
                for payload in deliverable {
                    self.0.stats.add_bytes_rx(payload.len() as u64);
                    // Non-blocking try_send while still holding `t` preserves strict
                    // in-order delivery even if handle_incoming is invoked concurrently.
                    match t.app_tx.try_send(payload) {
                        Ok(()) => {}
                        Err(mpsc::error::TrySendError::Full(_)) => {
                            close_session = Some("backlog full");
                            break;
                        }
                        Err(mpsc::error::TrySendError::Closed(_)) => {
                            close_session = Some("closed");
                            break;
                        }
                    }
                }

                let window = t.arq.recv_window() as u16;
                let tol = t.arq.reorder_tolerance();
                let start_gap_timer = close_session.is_none() && !tol.is_zero() && t.arq.buffered() > 0 && !t.gap_timer;
                if start_gap_timer { t.gap_timer = true; }
                drop(t);

                if let Some(reason) = close_session {
                    if reason == "backlog full" {
                        log::info!("tunnel {} closed: its application stopped reading (backlog full)", tid);
                    }
                    self.close_tunnel(tid).await;
                    return Ok(None);
                }
                if start_gap_timer {
                    let this = self.clone();
                    tokio::spawn(async move { this.release_held_nacks(tid, tol).await; });
                }

                self.tx_control(ShadowPacket::new_ack(tid, ack_num, window)).await?;
                for missing in nacks {
                    self.tx_control(ShadowPacket::new_nack(tid, missing)).await?;
                }
            }

            PacketKind::Fin => {
                t.state = TunnelState::Closed;
                t.established_notify.notify_one();
                t.window_notify.notify_one();
                t.drain_notify.notify_waiters();
                drop(t);
                // Remove immediately so `app_tx` drops (delivering prompt EOF
                // after all buffered bytes are read) without waiting for tick().
                self.0.tunnels.remove(&pkt.tunnel_id);
                self.0.established_notifiers.remove(&pkt.tunnel_id);
                log::info!("tunnel {} closed by peer", pkt.tunnel_id);
            }

            PacketKind::Heartbeat => {
                let tid  = t.id;
                let hb_ack = ShadowPacket {
                    kind:      PacketKind::HeartbeatAck,
                    tunnel_id: tid,
                    seq:       pkt.seq,
                    ack:       0,
                    window:    0,
                    payload:   pkt.payload,
                };
                drop(t);
                self.tx_control(hb_ack).await?;
            }

            PacketKind::HeartbeatAck => {
                // Measure RTT from the timestamp embedded in the payload.
                if pkt.payload.len() >= 8 {
                    let sent_ms = u64::from_be_bytes(
                        pkt.payload[..8].try_into().unwrap_or([0u8; 8]),
                    ) as f64;
                    let now_ms = std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .unwrap_or_default()
                        .as_millis() as f64;
                    let rtt = (now_ms - sent_ms).max(0.0);
                    t.record_rtt(rtt);
                    self.0.stats.add_rtt_sample();
                    log::debug!("tunnel {} RTT {:.1} ms", pkt.tunnel_id, rtt);
                }
            }
        }

        Ok(None)
    }

    // ── Periodic tick ─────────────────────────────────────────────────────────

    /// Drive retransmissions and send heartbeats.  Call every ~100 ms.
    pub async fn tick(&self) -> Result<()> {
        let (expired_pkts, heartbeats, stale): (Vec<_>, Vec<_>, Vec<_>) = {
            let mut exp   = Vec::new();
            let mut hbs   = Vec::new();
            let mut dead  = Vec::new();
            let mut stale = Vec::new();
            let now = Instant::now();

            let tunnels: Vec<(u32, Arc<Mutex<Tunnel>>)> = self
                .0
                .tunnels
                .iter()
                .map(|entry| (*entry.key(), entry.value().clone()))
                .collect();

            for (id, tunnel) in tunnels {
                let mut t = tunnel.lock().await;

                if t.state == TunnelState::Closed {
                    dead.push((id, t.window_notify.clone()));
                    continue;
                }
                // Sessions that can never make progress again: a SYN nobody
                // answered, or a peer that has gone silent (not even heartbeat
                // acks).  Close them so the apps get EOF and the session counts
                // stay truthful instead of leaking forever.
                if t.state == TunnelState::SynSent && t.is_idle(SYN_TIMEOUT) {
                    stale.push((id, "no SYN-ACK from the peer"));
                    continue;
                }
                if t.state == TunnelState::Established && t.is_idle(DEAD_PEER_TIMEOUT) {
                    stale.push((id, "peer silent"));
                    continue;
                }
                let timed_out = t.arq.take_timed_out();
                if !timed_out.is_empty() {
                    t.on_loss();
                    self.0.stats.add_retx_timeout(timed_out.len() as u64);
                    exp.extend(timed_out);
                }
                let gave_up = t.arq.take_gave_up();
                if gave_up > 0 {
                    self.0.stats.add_gave_up(gave_up);
                    // A packet that exhausted max_retries is never delivered,
                    // so this ordered stream can no longer advance.
                    stale.push((id, "data could not be delivered after max_retries"));
                    continue;
                }
                if t.state == TunnelState::Established
                    && t.is_idle(HEARTBEAT_IDLE_TIMEOUT)
                    && now.duration_since(t.last_heartbeat_sent) >= HEARTBEAT_MIN_INTERVAL
                {
                    t.last_heartbeat_sent = now;
                    hbs.push(ShadowPacket::new_heartbeat(t.id, rand::random()));
                }
            }

            for (id, wn) in &dead {
                self.0.tunnels.remove(id);
                self.0.established_notifiers.remove(id);
                wn.notify_one();
            }
            (exp, hbs, stale)
        };

        for (id, why) in stale {
            log::info!("tunnel {} closed: {}", id, why);
            self.close_tunnel(id).await;
        }
        for pkt in expired_pkts { self.tx_data(pkt).await?; }
        for hb  in heartbeats   { self.tx_control(hb).await?; }
        Ok(())
    }

    // ── Live tuning & stats ───────────────────────────────────────────────────

    /// The ARQ/congestion knobs new tunnels are created with.
    pub fn current_tuning(&self) -> Tuning {
        *self.0.tuning.read().unwrap_or_else(|e| e.into_inner())
    }

    /// Reorder tolerance only: while a tunnel has a gap, wake up every `tol` and
    /// send the NACKs that have become due, so recovery doesn't depend on more
    /// data arriving.  Ends when the gap is filled or the tunnel is gone.
    async fn release_held_nacks(&self, tid: u32, tol: Duration) {
        loop {
            tokio::time::sleep(tol).await;
            let Some(tunnel) = self.0.tunnels.get(&tid).map(|e| e.value().clone()) else { return };
            let nacks = {
                let mut t = tunnel.lock().await;
                if t.arq.buffered() == 0 || t.arq.reorder_tolerance().is_zero() {
                    t.gap_timer = false;
                    return;
                }
                t.arq.due_nacks()
            };
            for missing in nacks {
                if self.tx_control(ShadowPacket::new_nack(tid, missing)).await.is_err() {
                    if let Some(t) = self.0.tunnels.get(&tid).map(|e| e.value().clone()) {
                        t.lock().await.gap_timer = false;
                    }
                    return;
                }
            }
        }
    }

    /// Replace the tuning knobs for new tunnels and apply them to every
    /// existing tunnel, so a reload takes effect without dropping sessions.
    pub async fn apply_tuning(&self, tuning: Tuning) {
        *self.0.tuning.write().unwrap_or_else(|e| e.into_inner()) = tuning;
        let tunnels: Vec<Arc<Mutex<Tunnel>>> =
            self.0.tunnels.iter().map(|e| e.value().clone()).collect();
        for tunnel in tunnels {
            let mut t = tunnel.lock().await;
            t.arq.set_max_retries(tuning.max_retries);
            t.cc.set_rto_min_ms(tuning.rto_min_ms as f64);
            t.arq.set_reorder_tolerance(Duration::from_millis(tuning.reorder_tolerance_ms));
            t.cc.set_reorder_tolerance(Duration::from_millis(tuning.reorder_tolerance_ms));
            t.cc.set_loss_decrease(tuning.loss_decrease_pct as f64 / 100.0);
        }
    }

    /// Test hook: read and reset this manager's interval counters.
    #[cfg(test)]
    pub fn take_stats(&self) -> crate::stats::Snapshot { self.0.stats.take() }

    /// Log one `stats:` line per `every` while there is traffic (and at least
    /// once a minute otherwise), with interval counters and the mean
    /// smoothed RTT / RTT variance of tunnels that have an RTT sample.
    /// The line format is parsed by the panel's monitor; keep it stable.
    pub fn spawn_stats_reporter(&self, every: Duration) {
        let this = self.clone();
        tokio::spawn(async move {
            let mut iv = tokio::time::interval(every);
            iv.tick().await;
            let mut last_log = Instant::now();
            loop {
                iv.tick().await;
                let snap = this.0.stats.take();
                let tunnels: Vec<Arc<Mutex<Tunnel>>> =
                    this.0.tunnels.iter().map(|e| e.value().clone()).collect();
                let n = tunnels.len();
                let (mut srtt, mut var, mut k, mut est) = (0.0, 0.0, 0u32, 0usize);
                for tunnel in tunnels {
                    let t = tunnel.lock().await;
                    if t.state == TunnelState::Established {
                        est += 1;
                        if let Some((s, v)) = t.cc.rtt.sample() {
                            srtt += s;
                            var += v;
                            k += 1;
                        }
                    }
                }
                let tn = this.current_tuning();
                // The file is written every interval (cheap, and the panel's
                // monitor needs a fresh timestamp even when idle); the journal
                // line stays rate-limited below.
                if let Some(path) = crate::stats::stats_file_path() {
                    let (tot_tx, tot_rx) = this.0.stats.totals();
                    crate::stats::write_report(&path, &crate::stats::Report {
                        transport: "spoof", tunnels: n, established: est, interval_s: every.as_secs(),
                        snap, tot_tx, tot_rx,
                        srtt_ms: if k > 0 { Some(srtt / k as f64) } else { None },
                        rttvar_ms: if k > 0 { Some(var / k as f64) } else { None },
                        rto_min_ms: tn.rto_min_ms, max_retries: tn.max_retries,
                        reorder_tolerance_ms: tn.reorder_tolerance_ms,
                    });
                }
                if snap.is_idle() && n == 0 && last_log.elapsed() < Duration::from_secs(60) {
                    continue;
                }
                last_log = Instant::now();
                let (srtt_s, var_s) = if k > 0 {
                    (format!("{:.1}", srtt / k as f64), format!("{:.1}", var / k as f64))
                } else {
                    ("-".to_string(), "-".to_string())
                };
                log::info!(
                    "stats: tunnels={} sent={} retx_timeout={} retx_nack={} gave_up={} \
                     rtt_samples={} srtt_ms={} rttvar_ms={} rto_min_ms={} max_retries={} interval_s={} \
                     established={} rx_pkts={} bytes_tx={} bytes_rx={} transport=spoof \
                     rx_data={} dup_rx={} ooo_rx={} reorder_absorbed={} reorder_tolerance_ms={}",
                    n, snap.data_sent, snap.retx_timeout, snap.retx_nack, snap.gave_up,
                    snap.rtt_samples, srtt_s, var_s, tn.rto_min_ms, tn.max_retries,
                    every.as_secs(), est, snap.rx_pkts, snap.bytes_tx, snap.bytes_rx,
                    snap.rx_data, snap.dup_rx, snap.ooo_rx, snap.absorbed, tn.reorder_tolerance_ms
                );
            }
        });
    }

    // ── Status helpers ────────────────────────────────────────────────────────

    /// Wait until the tunnel with `id` is in the Established state (or the
    /// supplied deadline elapses).  Uses `Notify` – no polling.
    pub async fn wait_established(&self, id: u32, timeout: Duration) -> bool {
        // If already established, return immediately.
        if self.is_established(id).await { return true; }

        // Retrieve the notifier registered during open_tunnel.
        let notifier = {
            self.0.established_notifiers.get(&id).map(|n| n.clone())
        };
        let Some(notifier) = notifier else { return false; };

        let established = tokio::time::timeout(timeout, notifier.notified())
            .await
            .is_ok()
            && self.is_established(id).await;

        if established {
            self.0.established_notifiers.remove(&id);
        }
        established
    }

    /// True if the tunnel with `id` is in the Established state.
    pub async fn is_established(&self, id: u32) -> bool {
        let Some(tunnel) = self.0.tunnels.get(&id).map(|t| t.clone()) else {
            return false;
        };
        let established = {
            let guard = tunnel.lock().await;
            guard.state == TunnelState::Established
        };
        established
    }

    // ── Internal helpers ──────────────────────────────────────────────────────

    /// Spawn a background task that drains `net_rx` and sends each chunk as a
    /// data packet through the tunnel, respecting the congestion window.
    ///
    /// Uses `window_notify` to sleep until the window has room (instead of
    /// polling), avoiding unnecessary CPU usage.
    fn spawn_send_task(
        &self,
        tunnel_id:     u32,
        mut net_rx:    mpsc::Receiver<Bytes>,
        window_notify: Arc<Notify>,
        drain_notify:  Arc<Notify>,
        send_done:     Arc<AtomicBool>,
    ) {
        /// Marks the queue as drained and wakes any `drain()` waiter immediately
        /// on every exit path (normal end, send error, tunnel removed).
        struct Done(Arc<AtomicBool>, Arc<Notify>);
        impl Drop for Done {
            fn drop(&mut self) {
                self.0.store(true, Ordering::SeqCst);
                self.1.notify_waiters();
            }
        }
        let this = self.clone();
        let mtu  = self.0.cfg.mtu;
        tokio::spawn(async move {
            let _done = Done(send_done, drain_notify);
            let mut batch: Vec<ShadowPacket> = Vec::with_capacity(32);
            while let Some(data) = net_rx.recv().await {
                // Fragment large buffers into MTU-sized chunks, acquiring the
                // tunnel mutex ONCE per available-window batch instead of twice
                // per individual packet.
                let mut offset = 0;
                while offset < data.len() {
                    batch.clear();
                    let mut batch_bytes = 0u64;
                    loop {
                        let Some(tunnel) = this.0.tunnels.get(&tunnel_id).map(|t| t.clone()) else {
                            log::debug!("send task tunnel {}: tunnel gone", tunnel_id);
                            return;
                        };
                        {
                            let mut t = tunnel.lock().await;
                            if t.state == TunnelState::Closed {
                                return;
                            }
                            let avail = t.available_window().min(16) as usize;
                            if avail > 0 {
                                for _ in 0..avail {
                                    if offset >= data.len() { break; }
                                    let end = (offset + mtu).min(data.len());
                                    let chunk = data.slice(offset..end);
                                    batch_bytes += chunk.len() as u64;
                                    batch.push(t.make_data_packet(chunk));
                                    offset = end;
                                }
                                break;
                            }
                        }
                        window_notify.notified().await;
                    }
                    this.0.stats.add_sent(batch.len() as u64);
                    this.0.stats.add_bytes_tx(batch_bytes);
                    for pkt in batch.drain(..) {
                        if let Err(e) = this.tx_data(pkt).await {
                            log::debug!("send task tunnel {}: {}", tunnel_id, e);
                            return;
                        }
                    }
                }
            }
            log::debug!("send task for tunnel {} finished", tunnel_id);
        });
    }

    #[inline]
    async fn tx_control(&self, pkt: ShadowPacket) -> Result<()> {
        let a   = &self.0.addr;
        let enc = pkt.encode_authenticated_with(&self.0.auth);
        let out = OutPacket::Icmp {
            src_ip:  a.local_spoof,
            dst_ip:  a.peer_real,
            id:      a.icmp_id,
            seq:     (pkt.seq & 0xffff) as u16,
            payload: enc,
        };
        self.0.sender.send(out).await
    }

    #[inline]
    async fn tx_data(&self, pkt: ShadowPacket) -> Result<()> {
        let a   = &self.0.addr;
        let enc = pkt.encode_authenticated_with(&self.0.auth);
        let out = OutPacket::Udp {
            src_ip:   a.local_spoof,
            dst_ip:   a.peer_real,
            src_port: a.data_port,
            dst_port: a.data_port,
            payload:  enc,
        };
        self.0.sender.send(out).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn client_syn_ack_updates_recv_base_to_peer_seq_plus_one() {
        const PEER_SEQ: u32 = 777;
        let (app_tx, _app_rx) = mpsc::channel::<Bytes>(1);
        let mut tunnel = Tunnel::new(1, TunnelState::SynSent, 100, 0, app_tx, 10.0, Tuning::default());
        let syn_ack = ShadowPacket::new_syn_ack(1, 99, PEER_SEQ);

        assert_eq!(tunnel.arq.recv_base(), 0);
        assert!(tunnel.apply_syn_ack(&syn_ack));
        assert_eq!(tunnel.arq.recv_base(), PEER_SEQ + 1);
    }

    #[tokio::test]
    async fn make_data_packet_uses_arq_assigned_seq() {
        let (app_tx, _app_rx) = mpsc::channel::<Bytes>(1);
        let mut tunnel = Tunnel::new(42, TunnelState::Established, 1000, 7, app_tx, 10.0, Tuning::default());

        let p1 = tunnel.make_data_packet(Bytes::from_static(b"a"));
        let p2 = tunnel.make_data_packet(Bytes::from_static(b"b"));

        assert_eq!(p1.seq, 1000);
        assert_eq!(p2.seq, 1001);
        assert_eq!(p1.ack, 7);
        assert_eq!(p2.ack, 7);
    }

    #[tokio::test]
    async fn server_first_data_seq_is_syn_ack_seq_plus_one() {
        const TID: u32 = 9;
        const PEER_SEQ: u32 = 555;
        const OUR_SYN_ACK_SEQ: u32 = 777;
        let (app_tx, _app_rx) = mpsc::channel::<Bytes>(1);

        let mut tunnel = Tunnel::new(
            TID,
            TunnelState::Established,
            OUR_SYN_ACK_SEQ.wrapping_add(1),
            PEER_SEQ.wrapping_add(1),
            app_tx,
            10.0,
            Tuning::default(),
        );
        let syn_ack = ShadowPacket::new_syn_ack(TID, PEER_SEQ, OUR_SYN_ACK_SEQ);
        let first_data = tunnel.make_data_packet(Bytes::from_static(b"x"));

        assert_eq!(first_data.seq, syn_ack.seq.wrapping_add(1));
    }
}
