//! Selective Repeat ARQ (SR-ARQ) implementation.
//!
//! Provides reliable, ordered delivery on top of an unreliable channel by:
//! - Buffering out-of-order received packets until the window advances
//! - Tracking unacknowledged sent packets and detecting timeouts
//! - Generating NACKs for detected gaps in received sequence space

use std::collections::HashMap;
use std::time::{Duration, Instant};

use bytes::Bytes;

use crate::packet::ShadowPacket;

/// Maximum allowed send/receive window size.
pub const MAX_WINDOW: u32 = 128;
/// Maximum number of times a packet will be retransmitted before giving up.
pub const MAX_RETRIES: u32 = 8;
/// Default RTO when no RTT sample is available.
pub const DEFAULT_RTO: Duration = Duration::from_millis(500);

// ── Internal book-keeping ─────────────────────────────────────────────────────

struct SendSlot {
    packet:      ShadowPacket,
    /// When the packet was FIRST sent (never updated on retransmit), for RTT
    /// sampling; `sent_at` is refreshed on every retransmission.
    first_sent:  Instant,
    sent_at:     Instant,
    retry_count: u32,
    /// Set once the slot has used every allowed retransmission and timed out
    /// again, so it is counted in [`SrArq::take_gave_up`] exactly once.
    exhausted:   bool,
}

// ── Public types ──────────────────────────────────────────────────────────────

/// Receive-side counters for path diagnosis (reported in the `stats:` line).
/// They only observe; they never influence behaviour.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct RxEvents {
    /// data packets received (including duplicates)
    pub data: u64,
    /// copies of data we already had: a retransmission that turned out unnecessary
    pub dup: u64,
    /// packets that arrived ahead of a gap (out of order, or after a loss)
    pub ooo: u64,
    /// missing packets that arrived before any NACK was sent for them: reordering
    /// that `reorder_tolerance_ms` absorbed
    pub absorbed: u64,
}

/// Selective Repeat ARQ state for one tunnel direction.
pub struct SrArq {
    // Sender
    send_base: u32,
    send_next: u32,
    send_win:  u32,
    send_buf:  HashMap<u32, SendSlot>,

    // Receiver
    recv_base: u32,
    recv_buf:  HashMap<u32, ShadowPacket>,
    /// When each missing seq was last NACKed, so a gap is re-requested once
    /// per pacing interval instead of once per packet that arrives after it.
    nacked_at: HashMap<u32, Instant>,
    /// When each missing seq was first seen as a gap (only used when a reorder
    /// tolerance is set).
    gap_seen: HashMap<u32, Instant>,
    /// A gap younger than this is assumed to be reordering, not loss (0 = off).
    reorder_tolerance: Duration,

    /// Current retransmission timeout.
    pub rto: Duration,

    /// Maximum retransmissions before a packet is dropped (configurable; the
    /// default matches [`MAX_RETRIES`]).
    max_retries: u32,

    /// Packets abandoned after exhausting `max_retries` since the last
    /// [`SrArq::take_gave_up`] call.
    gave_up: u64,

    /// Latest RTT measured from an ACK (ms), waiting to be taken.
    rtt_sample: Option<f64>,

    rx_events: RxEvents,
}

impl SrArq {
    /// Create a new ARQ state.  `init_seq` is the first sequence number the
    /// sender will use; `init_recv` is the first sequence number we expect to
    /// receive.
    pub fn new(init_seq: u32, init_recv: u32) -> Self {
        Self {
            send_base: init_seq,
            send_next: init_seq,
            send_win:  MAX_WINDOW,
            send_buf:  HashMap::new(),
            recv_base: init_recv,
            recv_buf:  HashMap::new(),
            nacked_at: HashMap::new(),
            gap_seen: HashMap::new(),
            reorder_tolerance: Duration::ZERO,
            rtt_sample: None,
            rto:       DEFAULT_RTO,
            max_retries: MAX_RETRIES,
            gave_up:   0,
            rx_events: RxEvents::default(),
        }
    }

    /// Counters accumulated by `receive` since the last call.
    pub fn take_rx_events(&mut self) -> RxEvents { std::mem::take(&mut self.rx_events) }

    /// Override the retransmission cap (defaults to [`MAX_RETRIES`]).
    pub fn set_max_retries(&mut self, n: u32) { self.max_retries = n; }

    /// Only NACK a gap once it has persisted this long (0 = immediately, the default).
    pub fn set_reorder_tolerance(&mut self, d: Duration) { self.reorder_tolerance = d; }

    // ── Sender ────────────────────────────────────────────────────────────────

    /// Returns `true` if the sender window has room for at least one more packet.
    pub fn can_send(&self) -> bool {
        self.in_flight() < self.send_win
    }

    /// Number of packets currently in flight (sent but not yet ACKed).
    pub fn in_flight(&self) -> u32 {
        self.send_next.wrapping_sub(self.send_base)
    }

    /// Assign a sequence number and buffer the packet for potential
    /// retransmission.  Returns the sequence number.
    pub fn enqueue(&mut self, pkt: &mut ShadowPacket) -> u32 {
        let seq = self.send_next;
        pkt.seq = seq;
        self.send_buf.insert(seq, SendSlot {
            packet:      pkt.clone(),
            first_sent:  Instant::now(),
            sent_at:     Instant::now(),
            retry_count: 0,
            exhausted:   false,
        });
        self.send_next = self.send_next.wrapping_add(1);
        seq
    }

    /// Process a cumulative ACK.  Returns the set of sequence numbers that
    /// were newly acknowledged (useful for RTT sampling).
    pub fn process_ack(&mut self, ack_num: u32) -> Vec<u32> {
        let mut newly_acked = Vec::new();

        // An ACK can only cover what we actually sent: anything beyond
        // `send_next` is bogus (a replayed/garbled packet). Honouring it threw
        // away unacknowledged data and moved `send_base` past `send_next`, so
        // `in_flight()` underflowed and the sender never sent again.
        if seq_before(self.send_next, ack_num) {
            return newly_acked;
        }

        // RTT sample (Karn's rule): time the OLDEST packet this ACK covers,
        // and only if it was never retransmitted - its ACK is then
        // unambiguous. Later packets in the same ACK may have waited behind a
        // hole and would inflate the estimate, and a retransmitted packet's
        // ACK cannot be attributed to a particular copy. Without these samples
        // the RTO was never measured during a transfer (heartbeat replies were
        // the only source) and could only grow.
        if let Some(slot) = self.send_buf.get(&self.send_base) {
            if seq_before(self.send_base, ack_num) && slot.retry_count == 0 {
                self.rtt_sample = Some(slot.first_sent.elapsed().as_secs_f64() * 1000.0);
            }
        }

        // Remove every slot with seq < ack_num (already delivered).
        let keys: Vec<u32> = self.send_buf.keys().copied().collect();
        for seq in keys {
            if seq_before(seq, ack_num) {
                self.send_buf.remove(&seq);
                newly_acked.push(seq);
            }
        }

        if !newly_acked.is_empty() {
            self.send_base = ack_num;
        }
        newly_acked
    }

    /// Process a NACK requesting retransmission of `seq`.  Returns the packet
    /// to resend, or `None` if `seq` is unknown or exhausted retries.
    pub fn process_nack(&mut self, seq: u32) -> Option<ShadowPacket> {
        let min_gap = self.nack_pacing();
        let slot = self.send_buf.get_mut(&seq)?;
        // A burst of NACKs for one loss (the receiver used to send one per
        // packet arriving after the gap) must trigger ONE retransmission, not
        // one per NACK: each one used to burn a retry, so a single lost packet
        // exhausted all `max_retries` in milliseconds - before even one copy
        // could arrive - and the stream was declared undeliverable. A NACK for
        // a packet that was (re)sent less than a pacing interval ago is a
        // duplicate: ignore it, and do not count it as a retry.
        if slot.retry_count > 0 && slot.sent_at.elapsed() < min_gap {
            return None;
        }
        if slot.retry_count >= self.max_retries {
            if !slot.exhausted {
                slot.exhausted = true;
                self.gave_up += 1;
                log::warn!("ARQ: seq {} exceeded max retries – dropping", seq);
            }
            return None;
        }
        slot.retry_count += 1;
        slot.sent_at = Instant::now();
        Some(slot.packet.clone())
    }

    /// The RTT measured by the last ACK, if any (consumed).
    pub fn take_rtt_sample(&mut self) -> Option<f64> { self.rtt_sample.take() }

    /// Minimum spacing between retransmission requests / honoured NACKs for the
    /// same packet: about half the RTO, bounded, so it tracks the path (a
    /// satellite-like 600 ms path is not hammered; a LAN is not made to wait).
    pub fn nack_pacing(&self) -> Duration {
        (self.rto / 2).clamp(Duration::from_millis(40), Duration::from_millis(1500))
    }

    /// Collect all in-flight packets whose RTO has expired.  The caller should
    /// retransmit them and notify the congestion controller.
    ///
    /// Like TCP's RTO, only the OLDEST overdue packet is retransmitted: ACKs are
    /// cumulative (no selective information), so everything behind a hole looks
    /// "unacknowledged" even though the receiver already holds it. Resending the
    /// whole window wasted upstream/downstream bandwidth and fed the loss it was
    /// reacting to. Anything else that is really missing is requested by the
    /// receiver's NACKs, and as the base advances the next overdue packet is
    /// picked up on the following tick.
    pub fn take_timed_out(&mut self) -> Vec<ShadowPacket> {
        let now = Instant::now();
        let rto = self.rto;
        let base = self.send_base;
        let mut oldest: Option<u32> = None;
        for (&seq, slot) in self.send_buf.iter() {
            if now.duration_since(slot.sent_at) >= rto
                && oldest.map_or(true, |o| seq.wrapping_sub(base) < o.wrapping_sub(base))
            {
                oldest = Some(seq);
            }
        }
        let Some(seq) = oldest else { return Vec::new(); };
        let slot = self.send_buf.get_mut(&seq).expect("slot exists");
        if slot.retry_count < self.max_retries {
            slot.retry_count += 1;
            slot.sent_at = now;
            vec![slot.packet.clone()]
        } else {
            if !slot.exhausted {
                slot.exhausted = true;
                self.gave_up += 1;
            }
            Vec::new()
        }
    }

    /// Number of packets abandoned after `max_retries` since the last call.
    pub fn take_gave_up(&mut self) -> u64 {
        std::mem::take(&mut self.gave_up)
    }

    // ── Receiver ──────────────────────────────────────────────────────────────

    /// Deliver a received data packet.
    ///
    /// Returns:
    /// - `deliverable`: payloads that are now in order and ready for the application
    /// - `ack_num`: the next seq we expect (use in the next ACK packet)
    /// - `nacks`: seq numbers of detected gaps (request retransmission)
    pub fn receive(&mut self, pkt: ShadowPacket) -> (Vec<Bytes>, u32, Vec<u32>) {
        let seq = pkt.seq;
        let mut deliverable = Vec::new();
        let mut nacks = Vec::new();

        // Diagnostics only (see RxEvents).
        self.rx_events.data += 1;
        if seq_before(seq, self.recv_base) || self.recv_buf.contains_key(&seq) {
            self.rx_events.dup += 1;
        } else if seq != self.recv_base && seq_before(self.recv_base, seq) && seq.wrapping_sub(self.recv_base) < MAX_WINDOW {
            self.rx_events.ooo += 1;
        }
        if self.gap_seen.contains_key(&seq) && !self.nacked_at.contains_key(&seq)
            && !seq_before(seq, self.recv_base) && !self.recv_buf.contains_key(&seq) {
            self.rx_events.absorbed += 1;
        }

        if seq == self.recv_base {
            // In-order delivery
            deliverable.push(pkt.payload);
            self.recv_base = self.recv_base.wrapping_add(1);

            // Flush any buffered contiguous packets
            while let Some(buffered) = self.recv_buf.remove(&self.recv_base) {
                deliverable.push(buffered.payload);
                self.recv_base = self.recv_base.wrapping_add(1);
            }
        } else if seq_before(self.recv_base, seq) {
            // Outside the receive window: a correct sender never has more than
            // MAX_WINDOW packets in flight, so this is a stray/replayed packet.
            // Buffering it and NACKing the whole gap up to it could mean
            // billions of entries (an out-of-memory kill of the process).
            if seq.wrapping_sub(self.recv_base) >= MAX_WINDOW {
                return (deliverable, self.recv_base, nacks);
            }
            // Future packet – buffer it
            self.recv_buf.entry(seq).or_insert(pkt);

            // Request retransmission of the missing packets in the gap - but
            // each one at most once per pacing interval. Re-NACKing the whole
            // gap on every later arrival (hundreds of control packets for one
            // loss) wasted upstream bandwidth and, via the sender, burned the
            // retry budget of a packet that was already on its way.
            nacks = self.due_gaps(seq);
        }
        // Forget pacing state for everything now delivered.
        if !self.nacked_at.is_empty() {
            let base = self.recv_base;
            self.nacked_at.retain(|s, _| !seq_before(*s, base));
        }
        if !self.gap_seen.is_empty() {
            let base = self.recv_base;
            self.gap_seen.retain(|s, _| !seq_before(*s, base) && !self.recv_buf.contains_key(s));
        }
        // Packets before recv_base are duplicates – ignore.

        (deliverable, self.recv_base, nacks)
    }

    /// Missing seqs below `upto` that should be NACKed now: not NACKed within the
    /// pacing interval and, with a reorder tolerance, present as a gap for at
    /// least that long (reordering fills its gap sooner).
    fn due_gaps(&mut self, upto: u32) -> Vec<u32> {
        let mut nacks = Vec::new();
        let now = Instant::now();
        let pace = self.nack_pacing();
        let mut gap = self.recv_base;
        while seq_before(gap, upto) {
            if !self.recv_buf.contains_key(&gap) {
                let aged = self.reorder_tolerance.is_zero() || {
                    let seen = *self.gap_seen.entry(gap).or_insert(now);
                    now.duration_since(seen) >= self.reorder_tolerance
                };
                let due = aged && self.nacked_at.get(&gap).map_or(true, |t| now.duration_since(*t) >= pace);
                if due {
                    self.nacked_at.insert(gap, now);
                    nacks.push(gap);
                }
            }
            gap = gap.wrapping_add(1);
        }
        nacks
    }

    /// Timer-driven counterpart of the NACKs `receive` produces: with a reorder
    /// tolerance a gap's NACK is held back, and if no later packet arrives (a
    /// small congestion window) nothing would release it until the sender's RTO.
    pub fn due_nacks(&mut self) -> Vec<u32> {
        if self.reorder_tolerance.is_zero() { return Vec::new(); }
        let base = self.recv_base;
        match self.recv_buf.keys().copied().max_by_key(|s| s.wrapping_sub(base)) {
            Some(high) => self.due_gaps(high),
            None => Vec::new(),
        }
    }

    pub fn reorder_tolerance(&self) -> Duration { self.reorder_tolerance }

    // ── Accessors / mutators ──────────────────────────────────────────────────

    /// Out-of-order packets currently buffered on the receive side.
    pub fn buffered(&self)           -> usize { self.recv_buf.len() }

    /// Free receive-buffer space, in packets: what we may advertise to the peer
    /// as its send window.  (It used to be derived from OUR OWN send-side
    /// in-flight count, so a peer that was busy uploading advertised a tiny
    /// window to the data it was receiving.)
    pub fn recv_window(&self)        -> u32 { MAX_WINDOW.saturating_sub(self.recv_buf.len() as u32) }

    pub fn send_base(&self)          -> u32 { self.send_base }
    pub fn recv_base(&self)          -> u32 { self.recv_base }
    pub fn set_send_window(&mut self, w: u32) { self.send_win = w.min(MAX_WINDOW); }
    pub fn set_recv_base(&mut self, seq: u32) { self.recv_base = seq; }
    pub fn update_rto(&mut self, rto: Duration) { self.rto = rto; }
}

// ── Sequence-number helpers (wrapping arithmetic) ─────────────────────────────

/// Returns `true` if sequence number `a` comes before `b` in the circular
/// sequence space (i.e., the "forward" distance from `a` to `b` is positive
/// and less than 2^31).
fn seq_before(a: u32, b: u32) -> bool {
    let dist = b.wrapping_sub(a);
    dist != 0 && dist < (1u32 << 31)
}

// ── Unit tests ────────────────────────────────────────────────────────────────

#[cfg(test)]
mod tests {
    use super::*;
    use crate::packet::ShadowPacket;

    fn data_pkt(seq: u32) -> ShadowPacket {
        ShadowPacket::new_data(1, seq, 0, 64, bytes::Bytes::from(vec![seq as u8]))
    }

    #[test]
    fn reorder_tolerance_holds_a_nack_until_the_gap_has_aged() {
        let mut arq = SrArq::new(0, 0);
        arq.set_reorder_tolerance(Duration::from_millis(30));
        let (_, _, nacks) = arq.receive(data_pkt(1));          // seq 0 missing
        assert!(nacks.is_empty(), "a fresh gap may just be reordering");
        assert!(arq.due_nacks().is_empty());
        std::thread::sleep(Duration::from_millis(40));
        assert_eq!(arq.due_nacks(), vec![0], "the timer path releases it without another arrival");
        assert!(arq.due_nacks().is_empty(), "and only once per pacing interval");
    }

    #[test]
    fn reorder_tolerance_forgets_a_gap_that_fills_in() {
        let mut arq = SrArq::new(0, 0);
        arq.set_reorder_tolerance(Duration::from_millis(30));
        arq.receive(data_pkt(2));
        let (delivered, ack, nacks) = arq.receive(data_pkt(0));
        assert_eq!((delivered.len(), ack), (1, 1));
        assert!(nacks.is_empty());
        let (delivered, ack, _) = arq.receive(data_pkt(1));
        assert_eq!((delivered.len(), ack), (2, 3));
        std::thread::sleep(Duration::from_millis(40));
        assert!(arq.due_nacks().is_empty(), "nothing is missing any more");
    }

    #[test]
    fn without_a_tolerance_a_gap_is_nacked_at_once_as_before() {
        let mut arq = SrArq::new(0, 0);
        let (_, _, nacks) = arq.receive(data_pkt(1));
        assert_eq!(nacks, vec![0]);
        assert!(arq.due_nacks().is_empty(), "the timer path is inert by default");
    }

    #[test]
    fn rx_events_count_duplicates_out_of_order_and_absorbed_gaps() {
        let mut arq = SrArq::new(0, 0);
        arq.set_reorder_tolerance(Duration::from_millis(500));
        arq.receive(data_pkt(1));                 // ahead of a gap
        arq.receive(data_pkt(1));                 // the same packet again
        arq.receive(data_pkt(0));                 // the gap fills before any NACK
        arq.receive(data_pkt(0));                 // already delivered
        let e = arq.take_rx_events();
        assert_eq!((e.data, e.ooo, e.dup, e.absorbed), (4, 1, 2, 1));
        assert_eq!(arq.take_rx_events(), RxEvents::default(), "taken counters reset");
    }

    #[test]
    fn a_nacked_gap_is_not_counted_as_absorbed() {
        let mut arq = SrArq::new(0, 0);           // no tolerance: NACK at once
        arq.receive(data_pkt(1));
        arq.receive(data_pkt(0));
        assert_eq!(arq.take_rx_events().absorbed, 0);
    }

    #[test]
    fn in_order_delivery() {
        let mut arq = SrArq::new(0, 0);
        let (delivered, ack, nacks) = arq.receive(data_pkt(0));
        assert_eq!(delivered.len(), 1);
        assert_eq!(ack, 1);
        assert!(nacks.is_empty());
    }

    #[test]
    fn out_of_order_buffering_and_flush() {
        let mut arq = SrArq::new(0, 0);
        // Receive seq=1 before seq=0
        let (d1, _, nacks1) = arq.receive(data_pkt(1));
        assert!(d1.is_empty());
        assert_eq!(nacks1, vec![0]);

        // Now receive seq=0 – both should be delivered
        let (d0, ack, nacks0) = arq.receive(data_pkt(0));
        assert_eq!(d0.len(), 2);
        assert_eq!(ack, 2);
        assert!(nacks0.is_empty());
    }

    #[test]
    fn ack_advances_window() {
        let mut arq = SrArq::new(0, 0);
        let mut p = data_pkt(0);
        let _seq = arq.enqueue(&mut p);
        assert!(!arq.can_send() || arq.in_flight() == 1);
        let acked = arq.process_ack(1);
        assert_eq!(acked.len(), 1);
        assert_eq!(arq.send_base(), 1);
    }

    #[test]
    fn configurable_max_retries_caps_nack_retransmits() {
        let mut arq = SrArq::new(0, 0);
        arq.set_max_retries(2);
        arq.rto = Duration::from_millis(80);           // pacing = 40 ms
        let mut p = data_pkt(0);
        let seq = arq.enqueue(&mut p);
        let gap = arq.nack_pacing() + Duration::from_millis(15);
        // Two retransmits are allowed (NACKs a pacing interval apart), the third is refused.
        assert!(arq.process_nack(seq).is_some());
        std::thread::sleep(gap);
        assert!(arq.process_nack(seq).is_some());
        std::thread::sleep(gap);
        assert!(arq.process_nack(seq).is_none());
    }

    #[test]
    fn a_burst_of_nacks_for_one_loss_costs_one_retry() {
        let mut arq = SrArq::new(0, 0);
        arq.set_max_retries(3);
        arq.rto = Duration::from_millis(400);
        let mut p = data_pkt(0);
        let seq = arq.enqueue(&mut p);
        assert!(arq.process_nack(seq).is_some());      // first NACK: retransmit
        for _ in 0..200 {                              // the storm that used to burn every retry
            assert!(arq.process_nack(seq).is_none());
        }
        assert_eq!(arq.take_gave_up(), 0, "duplicate NACKs must not exhaust the packet");
        std::thread::sleep(arq.nack_pacing() + Duration::from_millis(15));
        assert!(arq.process_nack(seq).is_some(), "a later NACK must still be honoured");
    }

    #[test]
    fn a_gap_is_nacked_once_per_pacing_interval_not_per_arrival() {
        let mut arq = SrArq::new(0, 0);
        arq.rto = Duration::from_millis(400);
        let (_, _, first) = arq.receive(data_pkt(1));          // seq 0 missing
        assert_eq!(first, vec![0]);
        let mut repeated = 0;
        for seq in 2..60 {                                      // 58 more packets arrive behind the gap
            let (_, _, n) = arq.receive(data_pkt(seq));
            repeated += n.iter().filter(|&&x| x == 0).count();
        }
        assert_eq!(repeated, 0, "the same gap must not be re-NACKed on every arrival");
        std::thread::sleep(arq.nack_pacing() + Duration::from_millis(15));
        let (_, _, again) = arq.receive(data_pkt(60));
        assert!(again.contains(&0), "after the pacing interval the gap is requested again");
    }

    #[test]
    fn exhausted_packet_is_counted_once() {
        let mut arq = SrArq::new(0, 0);
        arq.set_max_retries(1);
        arq.rto = Duration::from_millis(80);
        let mut p = data_pkt(0);
        let seq = arq.enqueue(&mut p);
        let gap = arq.nack_pacing() + Duration::from_millis(15);
        assert!(arq.process_nack(seq).is_some());
        std::thread::sleep(gap);
        assert!(arq.process_nack(seq).is_none());
        std::thread::sleep(gap);
        assert!(arq.process_nack(seq).is_none());
        assert_eq!(arq.take_gave_up(), 1);
        assert_eq!(arq.take_gave_up(), 0);
    }

    #[test]
    fn a_packet_far_outside_the_receive_window_is_dropped_not_nacked() {
        // A seq hundreds of thousands ahead used to make receive() build a NACK
        // for every missing number in between (up to ~2^31 entries: an OOM).
        let mut arq = SrArq::new(0, 0);
        let (delivered, ack, nacks) = arq.receive(data_pkt(300_000));
        assert!(delivered.is_empty());
        assert_eq!(ack, 0);
        assert!(nacks.len() <= MAX_WINDOW as usize, "{} NACKs for one far-away packet", nacks.len());
        assert!(arq.buffered() <= MAX_WINDOW as usize, "{} packets buffered", arq.buffered());
    }

    #[test]
    fn packets_inside_the_window_are_still_buffered_and_nacked() {
        let mut arq = SrArq::new(0, 0);
        let (_, _, nacks) = arq.receive(data_pkt(MAX_WINDOW - 1));
        assert_eq!(nacks.len(), (MAX_WINDOW - 1) as usize);
        assert_eq!(arq.buffered(), 1);
    }

    #[test]
    fn an_ack_for_data_never_sent_is_ignored() {
        let mut arq = SrArq::new(0, 0);
        for seq in 0..3u32 {
            let mut p = data_pkt(seq);
            arq.enqueue(&mut p);
        }
        // A bogus / replayed ACK far beyond what we sent must not wipe the
        // send buffer or push send_base past send_next (which made
        // in_flight() underflow and wedged the sender for good).
        let acked = arq.process_ack(5_000);
        assert!(acked.is_empty());
        assert_eq!(arq.in_flight(), 3);
        assert!(arq.can_send());
        assert_eq!(arq.process_ack(3).len(), 3, "the real ACK still works");
    }

    #[test]
    fn advertised_window_is_receive_buffer_space_not_send_inflight() {
        let mut arq = SrArq::new(0, 0);
        for seq in 0..50u32 {                      // we have 50 packets unacknowledged...
            let mut p = data_pkt(seq);
            arq.enqueue(&mut p);
        }
        // ...but our receive buffer is empty, so we can still take a full window.
        assert_eq!(arq.recv_window(), MAX_WINDOW);
        arq.receive(data_pkt(10));                  // one out-of-order packet buffered
        assert_eq!(arq.recv_window(), MAX_WINDOW - 1);
    }

    #[test]
    fn seq_before_wraps() {
        assert!(seq_before(u32::MAX - 1, u32::MAX));
        assert!(seq_before(u32::MAX, 0));
        assert!(!seq_before(5, 3));
    }
}
