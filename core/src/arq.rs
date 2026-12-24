//! Selective Repeat ARQ (SR-ARQ) implementation.
//!
//! Provides reliable, ordered delivery on top of an unreliable channel by:
//! - Buffering out-of-order received packets in a cache-contiguous ring (`VecDeque`)
//! - Tracking unacknowledged sent packets in a contiguous `VecDeque` indexed by
//!   `seq - send_base` (O(1) enqueue, O(acked) zero-alloc ACK, O(1) NACK lookup)
//! - Generating paced NACKs for detected gaps in received sequence space

use std::collections::{HashMap, VecDeque};
use std::time::{Duration, Instant};

use bytes::Bytes;

use crate::packet::ShadowPacket;

/// Maximum allowed send/receive window size (packets).
///
/// 512 packets × ~1380 B ≈ 706 KiB in flight per tunnel, unlocking ~70 Mbps at
/// 80 ms RTT and ~35 Mbps at 160 ms RTT on a single stream while staying 100%
/// wire-compatible with older peers (which cap us via their advertised `u16`
/// window in SYN/SYN-ACK/ACK headers).
pub const MAX_WINDOW: u32 = 512;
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
    // Sender: slot `i` always corresponds to sequence `send_base.wrapping_add(i as u32)`.
    send_base: u32,
    send_next: u32,
    send_win:  u32,
    send_buf:  VecDeque<SendSlot>,

    // Receiver: slot `i` corresponds to `recv_base.wrapping_add(i as u32)`.
    recv_base:      u32,
    recv_buf:       VecDeque<Option<ShadowPacket>>,
    buffered_count: usize,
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
            send_buf:  VecDeque::with_capacity(64),
            recv_base: init_recv,
            recv_buf:  VecDeque::new(),
            buffered_count: 0,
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
    #[inline]
    pub fn can_send(&self) -> bool {
        self.in_flight() < self.send_win
    }

    /// Number of packets currently in flight (sent but not yet ACKed).
    #[inline]
    pub fn in_flight(&self) -> u32 {
        self.send_next.wrapping_sub(self.send_base)
    }

    /// Current peer-advertised send window cap.
    #[inline]
    pub fn send_window(&self) -> u32 {
        self.send_win
    }

    /// Assign a sequence number and buffer the packet for potential
    /// retransmission.  Returns the sequence number.
    #[inline]
    pub fn enqueue(&mut self, pkt: &mut ShadowPacket) -> u32 {
        let seq = self.send_next;
        pkt.seq = seq;
        let now = Instant::now();
        self.send_buf.push_back(SendSlot {
            packet:      pkt.clone(),
            first_sent:  now,
            sent_at:     now,
            retry_count: 0,
            exhausted:   false,
        });
        self.send_next = self.send_next.wrapping_add(1);
        seq
    }

    /// Zero-allocation cumulative ACK processing. Returns the count of newly
    /// acknowledged packets.
    #[inline]
    pub fn process_ack_count(&mut self, ack_num: u32) -> u32 {
        // An ACK can only cover what we actually sent: anything beyond
        // `send_next` is bogus (a replayed/garbled packet).
        if seq_before(self.send_next, ack_num) || !seq_before(self.send_base, ack_num) {
            return 0;
        }

        // RTT sample (Karn's rule): time the OLDEST packet this ACK covers,
        // and only if it was never retransmitted.
        if let Some(slot) = self.send_buf.front() {
            if slot.retry_count == 0 {
                self.rtt_sample = Some(slot.first_sent.elapsed().as_secs_f64() * 1000.0);
            }
        }

        let count = ack_num.wrapping_sub(self.send_base).min(self.send_buf.len() as u32);
        for _ in 0..count {
            self.send_buf.pop_front();
        }
        self.send_base = self.send_base.wrapping_add(count);
        count
    }

    /// Process a cumulative ACK.  Returns the set of sequence numbers that
    /// were newly acknowledged (useful for RTT sampling / tests).
    pub fn process_ack(&mut self, ack_num: u32) -> Vec<u32> {
        let start = self.send_base;
        let count = self.process_ack_count(ack_num);
        if count == 0 {
            return Vec::new();
        }
        let mut newly_acked = Vec::with_capacity(count as usize);
        for i in 0..count {
            newly_acked.push(start.wrapping_add(i));
        }
        newly_acked
    }

    /// Process a NACK requesting retransmission of `seq`.  Returns the packet
    /// to resend, or `None` if `seq` is unknown or exhausted retries.
    #[inline]
    pub fn process_nack(&mut self, seq: u32) -> Option<ShadowPacket> {
        if seq_before(seq, self.send_base) {
            return None;
        }
        let idx = seq.wrapping_sub(self.send_base) as usize;
        let min_gap = self.nack_pacing();
        let slot = self.send_buf.get_mut(idx)?;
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
    #[inline]
    pub fn take_rtt_sample(&mut self) -> Option<f64> { self.rtt_sample.take() }

    /// Minimum spacing between retransmission requests / honoured NACKs for the
    /// same packet: about half the RTO, bounded, so it tracks the path.
    #[inline]
    pub fn nack_pacing(&self) -> Duration {
        (self.rto / 2).clamp(Duration::from_millis(40), Duration::from_millis(1500))
    }

    /// Collect the oldest in-flight packet whose RTO has expired.
    ///
    /// Because `send_buf` is ordered from `send_base` upward, the first overdue
    /// slot in `send_buf` is always the oldest overdue sequence number.
    pub fn take_timed_out(&mut self) -> Vec<ShadowPacket> {
        if self.send_buf.is_empty() {
            return Vec::new();
        }
        let now = Instant::now();
        let rto = self.rto;
        for slot in self.send_buf.iter_mut() {
            if now.duration_since(slot.sent_at) >= rto {
                if slot.retry_count < self.max_retries {
                    slot.retry_count += 1;
                    slot.sent_at = now;
                    return vec![slot.packet.clone()];
                } else {
                    if !slot.exhausted {
                        slot.exhausted = true;
                        self.gave_up += 1;
                    }
                    return Vec::new();
                }
            }
        }
        Vec::new()
    }

    /// Number of packets abandoned after `max_retries` since the last call.
    #[inline]
    pub fn take_gave_up(&mut self) -> u64 {
        std::mem::take(&mut self.gave_up)
    }

    // ── Receiver ──────────────────────────────────────────────────────────────

    #[inline]
    fn recv_has(&self, seq: u32) -> bool {
        if seq_before(seq, self.recv_base) {
            return false;
        }
        let idx = seq.wrapping_sub(self.recv_base) as usize;
        self.recv_buf.get(idx).map_or(false, Option::is_some)
    }

    /// Deliver a received data packet.
    ///
    /// Returns:
    /// - `deliverable`: payloads that are now in order and ready for the application
    /// - `ack_num`: the next seq we expect (use in the next ACK packet)
    /// - `nacks`: seq numbers of detected gaps (request retransmission)
    pub fn receive(&mut self, pkt: ShadowPacket) -> (Vec<Bytes>, u32, Vec<u32>) {
        let seq = pkt.seq;
        self.rx_events.data += 1;

        // Ultra-fast in-order path (no OOO packets buffered, no pending gap state).
        if seq == self.recv_base && self.buffered_count == 0 {
            self.recv_base = self.recv_base.wrapping_add(1);
            if !self.nacked_at.is_empty() {
                self.nacked_at.clear();
            }
            if !self.gap_seen.is_empty() {
                self.gap_seen.clear();
            }
            return (vec![pkt.payload], self.recv_base, Vec::new());
        }

        let mut deliverable = Vec::new();
        let mut nacks = Vec::new();

        let is_dup = seq_before(seq, self.recv_base) || self.recv_has(seq);
        if is_dup {
            self.rx_events.dup += 1;
        } else if seq != self.recv_base
            && seq_before(self.recv_base, seq)
            && seq.wrapping_sub(self.recv_base) < MAX_WINDOW
        {
            self.rx_events.ooo += 1;
        }
        if !is_dup
            && !self.gap_seen.is_empty()
            && self.gap_seen.contains_key(&seq)
            && !self.nacked_at.contains_key(&seq)
        {
            self.rx_events.absorbed += 1;
        }

        if seq == self.recv_base {
            // In-order delivery filling the front slot
            deliverable.push(pkt.payload);
            self.recv_base = self.recv_base.wrapping_add(1);
            if !self.recv_buf.is_empty() {
                // Slot 0 was the missing recv_base; pop it before flushing buffered packets.
                if self.recv_buf.pop_front().flatten().is_some() {
                    self.buffered_count = self.buffered_count.saturating_sub(1);
                }
                while let Some(Some(buffered)) = self.recv_buf.front() {
                    let _ = buffered;
                    let buffered = self.recv_buf.pop_front().unwrap().unwrap();
                    self.buffered_count -= 1;
                    deliverable.push(buffered.payload);
                    self.recv_base = self.recv_base.wrapping_add(1);
                }
                if self.buffered_count == 0 {
                    self.recv_buf.clear();
                }
            }
        } else if seq_before(self.recv_base, seq) {
            let dist = seq.wrapping_sub(self.recv_base);
            if dist >= MAX_WINDOW {
                return (deliverable, self.recv_base, nacks);
            }
            let idx = dist as usize;
            if self.recv_buf.len() <= idx {
                self.recv_buf.resize_with(idx + 1, || None);
            }
            if self.recv_buf[idx].is_none() {
                self.recv_buf[idx] = Some(pkt);
                self.buffered_count += 1;
            }
            nacks = self.due_gaps(seq);
        }

        // Forget pacing state for everything now delivered.
        if !self.nacked_at.is_empty() {
            let base = self.recv_base;
            self.nacked_at.retain(|s, _| !seq_before(*s, base));
        }
        if !self.gap_seen.is_empty() {
            let base = self.recv_base;
            let rb = &self.recv_buf;
            self.gap_seen.retain(|s, _| {
                if seq_before(*s, base) {
                    return false;
                }
                let idx = s.wrapping_sub(base) as usize;
                !rb.get(idx).map_or(false, Option::is_some)
            });
        }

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
            if !self.recv_has(gap) {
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

    /// Timer-driven counterpart of the NACKs `receive` produces.
    pub fn due_nacks(&mut self) -> Vec<u32> {
        if self.reorder_tolerance.is_zero() || self.buffered_count == 0 {
            return Vec::new();
        }
        let highest = self.recv_buf.iter().enumerate().rev().find_map(|(i, slot)| {
            slot.as_ref().map(|_| self.recv_base.wrapping_add(i as u32))
        });
        match highest {
            Some(high) => self.due_gaps(high),
            None => Vec::new(),
        }
    }

    #[inline]
    pub fn reorder_tolerance(&self) -> Duration { self.reorder_tolerance }

    // ── Accessors / mutators ──────────────────────────────────────────────────

    /// Out-of-order packets currently buffered on the receive side.
    #[inline]
    pub fn buffered(&self) -> usize { self.buffered_count }

    /// Free receive-buffer space, in packets: what we advertise to the peer.
    #[inline]
    pub fn recv_window(&self) -> u32 { MAX_WINDOW.saturating_sub(self.buffered_count as u32) }

    #[inline]
    pub fn send_base(&self) -> u32 { self.send_base }
    #[inline]
    pub fn recv_base(&self) -> u32 { self.recv_base }
    #[inline]
    pub fn set_send_window(&mut self, w: u32) { self.send_win = w.min(MAX_WINDOW); }
    #[inline]
    pub fn set_recv_base(&mut self, seq: u32) {
        self.recv_base = seq;
        self.recv_buf.clear();
        self.buffered_count = 0;
        self.nacked_at.clear();
        self.gap_seen.clear();
    }
    #[inline]
    pub fn update_rto(&mut self, rto: Duration) { self.rto = rto; }
}

// ── Sequence-number helpers (wrapping arithmetic) ─────────────────────────────

/// Returns `true` if sequence number `a` comes before `b` in the circular
/// sequence space (i.e., the "forward" distance from `a` to `b` is positive
/// and less than 2^31).
#[inline]
pub(crate) fn seq_before(a: u32, b: u32) -> bool {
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
        assert!(arq.process_nack(seq).is_some());
        for _ in 0..200 {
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
        let (_, _, first) = arq.receive(data_pkt(1));
        assert_eq!(first, vec![0]);
        let mut repeated = 0;
        for seq in 2..60 {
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
        let acked = arq.process_ack(5_000);
        assert!(acked.is_empty());
        assert_eq!(arq.in_flight(), 3);
        assert!(arq.can_send());
        assert_eq!(arq.process_ack(3).len(), 3, "the real ACK still works");
    }

    #[test]
    fn advertised_window_is_receive_buffer_space_not_send_inflight() {
        let mut arq = SrArq::new(0, 0);
        for seq in 0..50u32 {
            let mut p = data_pkt(seq);
            arq.enqueue(&mut p);
        }
        assert_eq!(arq.recv_window(), MAX_WINDOW);
        arq.receive(data_pkt(10));
        assert_eq!(arq.recv_window(), MAX_WINDOW - 1);
    }

    #[test]
    fn seq_before_wraps() {
        assert!(seq_before(u32::MAX - 1, u32::MAX));
        assert!(seq_before(u32::MAX, 0));
        assert!(!seq_before(5, 3));
    }
}
