//! Interval counters for the spoof transport's ARQ data path.
//!
//! The tunnel manager logs one `stats:` line per interval (see
//! [`crate::tunnel::TunnelManager::spawn_stats_reporter`]) so the panel can
//! act on measured values instead of guesses.  `retx / sent` is a
//! retransmission rate: it rises with real packet loss but also with spurious
//! retransmits when the RTO is too tight for the path's jitter, which is why
//! RTT and RTT variance are reported alongside it.

use std::io::Write;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Debug, Default)]
pub struct Stats {
    data_sent:    AtomicU64,
    retx_timeout: AtomicU64,
    retx_nack:    AtomicU64,
    gave_up:      AtomicU64,
    rtt_samples:  AtomicU64,
    /// Authenticated packets received from the peer (any kind). Non-zero means
    /// the peer is alive even when no new session was opened.
    rx_pkts:      AtomicU64,
    /// Application payload bytes sent to / received from the peer.
    bytes_tx:     AtomicU64,
    bytes_rx:     AtomicU64,
    /// Lifetime payload bytes since the process started. Never reset by
    /// `take()`: the panel derives exact per-tunnel traffic from the deltas of
    /// these, so a missed sample can never lose or double-count bytes.
    tot_tx:       AtomicU64,
    tot_rx:       AtomicU64,
    /// Receive-side path evidence: data packets received, duplicates (spurious
    /// retransmissions), packets that arrived ahead of a gap, and gaps that
    /// filled by themselves before any NACK was sent (reordering absorbed by
    /// `reorder_tolerance_ms`).
    rx_data:      AtomicU64,
    dup_rx:       AtomicU64,
    ooo_rx:       AtomicU64,
    absorbed:     AtomicU64,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Snapshot {
    pub data_sent:    u64,
    pub retx_timeout: u64,
    pub retx_nack:    u64,
    pub gave_up:      u64,
    pub rtt_samples:  u64,
    pub rx_pkts:      u64,
    pub bytes_tx:     u64,
    pub bytes_rx:     u64,
    pub rx_data:      u64,
    pub dup_rx:       u64,
    pub ooo_rx:       u64,
    pub absorbed:     u64,
}

impl Stats {
    pub fn add_sent(&self, n: u64)         { self.data_sent.fetch_add(n, Relaxed); }
    pub fn add_retx_timeout(&self, n: u64) { self.retx_timeout.fetch_add(n, Relaxed); }
    pub fn add_retx_nack(&self, n: u64)    { self.retx_nack.fetch_add(n, Relaxed); }
    pub fn add_gave_up(&self, n: u64)      { self.gave_up.fetch_add(n, Relaxed); }
    pub fn add_rtt_sample(&self)           { self.rtt_samples.fetch_add(1, Relaxed); }
    pub fn add_rx_pkt(&self)               { self.rx_pkts.fetch_add(1, Relaxed); }
    pub fn add_bytes_tx(&self, n: u64)     { self.bytes_tx.fetch_add(n, Relaxed); self.tot_tx.fetch_add(n, Relaxed); }
    pub fn add_bytes_rx(&self, n: u64)     { self.bytes_rx.fetch_add(n, Relaxed); self.tot_rx.fetch_add(n, Relaxed); }

    pub fn add_rx_events(&self, e: crate::arq::RxEvents) {
        self.rx_data.fetch_add(e.data, Relaxed);
        self.dup_rx.fetch_add(e.dup, Relaxed);
        self.ooo_rx.fetch_add(e.ooo, Relaxed);
        self.absorbed.fetch_add(e.absorbed, Relaxed);
    }

    /// Lifetime (tx, rx) payload byte totals since the process started.
    pub fn totals(&self) -> (u64, u64) { (self.tot_tx.load(Relaxed), self.tot_rx.load(Relaxed)) }

    /// Read and reset every counter.
    pub fn take(&self) -> Snapshot {
        Snapshot {
            data_sent:    self.data_sent.swap(0, Relaxed),
            retx_timeout: self.retx_timeout.swap(0, Relaxed),
            retx_nack:    self.retx_nack.swap(0, Relaxed),
            gave_up:      self.gave_up.swap(0, Relaxed),
            rtt_samples:  self.rtt_samples.swap(0, Relaxed),
            rx_pkts:      self.rx_pkts.swap(0, Relaxed),
            bytes_tx:     self.bytes_tx.swap(0, Relaxed),
            bytes_rx:     self.bytes_rx.swap(0, Relaxed),
            rx_data:      self.rx_data.swap(0, Relaxed),
            dup_rx:       self.dup_rx.swap(0, Relaxed),
            ooo_rx:       self.ooo_rx.swap(0, Relaxed),
            absorbed:     self.absorbed.swap(0, Relaxed),
        }
    }
}

impl Snapshot {
    pub fn retransmits(&self) -> u64 { self.retx_timeout + self.retx_nack }

    pub fn is_idle(&self) -> bool {
        self.data_sent == 0 && self.retransmits() == 0 && self.gave_up == 0
            && self.rx_pkts == 0 && self.bytes_rx == 0
    }
}

/// Everything the panel needs from one reporting interval.  `srtt_ms` and
/// `rttvar_ms` are `None` when no RTT sample exists yet.
pub struct Report<'a> {
    pub transport:    &'a str,
    pub tunnels:      usize,
    pub established:  usize,
    pub interval_s:   u64,
    pub snap:         Snapshot,
    pub tot_tx:       u64,
    pub tot_rx:       u64,
    pub srtt_ms:      Option<f64>,
    pub rttvar_ms:    Option<f64>,
    pub rto_min_ms:   u64,
    pub max_retries:  u32,
    pub reorder_tolerance_ms: u64,
}

impl Report<'_> {
    fn json(&self, started: f64) -> String {
        let now = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0);
        let opt = |v: Option<f64>| v.map(|x| format!("{:.1}", x)).unwrap_or_else(|| "null".to_string());
        let s = &self.snap;
        let raw = crate::raw_socket::raw_stats().snapshot();
        format!(
            "{{\"v\":1,\"ts\":{:.3},\"started\":{:.3},\"pid\":{},\"transport\":\"{}\",\"tunnels\":{},\"established\":{},\
\"interval_s\":{},\"sent\":{},\"retx_timeout\":{},\"retx_nack\":{},\"gave_up\":{},\"rtt_samples\":{},\
\"srtt_ms\":{},\"rttvar_ms\":{},\"rto_min_ms\":{},\"max_retries\":{},\"rx_pkts\":{},\"bytes_tx\":{},\"bytes_rx\":{},\
\"tot_tx\":{},\"tot_rx\":{},\"rx_data\":{},\"dup_rx\":{},\"ooo_rx\":{},\"reorder_absorbed\":{},\"reorder_tolerance_ms\":{},\
\"raw_tx_pkts\":{},\"raw_tx_batches\":{},\"raw_tx_errors\":{},\"raw_rx_pkts\":{},\"raw_rx_batches\":{},\
\"raw_auth_fail\":{},\"raw_kernel_ovfl\":{},\"raw_sndbuf\":{},\"raw_rcvbuf\":{}}}\n",
            now, started, std::process::id(), self.transport, self.tunnels, self.established,
            self.interval_s, s.data_sent, s.retx_timeout, s.retx_nack, s.gave_up, s.rtt_samples,
            opt(self.srtt_ms), opt(self.rttvar_ms), self.rto_min_ms, self.max_retries, s.rx_pkts, s.bytes_tx, s.bytes_rx,
            self.tot_tx, self.tot_rx, s.rx_data, s.dup_rx, s.ooo_rx, s.absorbed, self.reorder_tolerance_ms,
            raw.tx_pkts, raw.tx_batches, raw.tx_errors, raw.rx_pkts, raw.rx_batches,
            raw.rx_auth_fail, raw.rx_kernel_ovfl, raw.sndbuf_bytes, raw.rcvbuf_bytes
        )
    }
}

/// Process start time (unix seconds), captured once.
pub fn process_started() -> f64 {
    static START: std::sync::OnceLock<f64> = std::sync::OnceLock::new();
    *START.get_or_init(|| SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0))
}

/// Path the panel's monitor reads, from `SHADOW_STATS_FILE` (set by the
/// systemd unit).  Unset means "do not write" (e.g. a hand-run binary).
pub fn stats_file_path() -> Option<String> {
    std::env::var("SHADOW_STATS_FILE").ok().filter(|p| !p.trim().is_empty())
}

/// Write the report where the monitor can read it without journald: a temp
/// file in the same directory, then an atomic rename, so a reader never sees
/// a half-written file.  Failures are logged once-per-call at debug level and
/// never affect the tunnel.
pub fn write_report(path: &str, r: &Report<'_>) {
    let tmp = format!("{}.tmp", path);
    let res = (|| -> std::io::Result<()> {
        let mut f = std::fs::File::create(&tmp)?;
        f.write_all(r.json(process_started()).as_bytes())?;
        f.sync_all().ok();
        std::fs::rename(&tmp, path)
    })();
    if let Err(e) = res {
        log::debug!("stats file {}: {}", path, e);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lifetime_totals_survive_take() {
        let s = Stats::default();
        s.add_bytes_tx(100);
        s.add_bytes_rx(40);
        let _ = s.take();
        s.add_bytes_tx(5);
        assert_eq!(s.totals(), (105, 40));
    }

    #[test]
    fn report_file_is_valid_atomic_json() {
        let dir = std::env::temp_dir().join(format!("shadow-stats-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("core-main.json").to_string_lossy().into_owned();
        let r = Report {
            transport: "spoof", tunnels: 4, established: 3, interval_s: 10,
            snap: Snapshot { data_sent: 10, retx_timeout: 1, retx_nack: 2, gave_up: 0, rtt_samples: 5,
                             rx_pkts: 7, bytes_tx: 1000, bytes_rx: 9000, rx_data: 50, dup_rx: 4, ooo_rx: 6, absorbed: 3 },
            tot_tx: 5000, tot_rx: 90000, srtt_ms: Some(80.25), rttvar_ms: None, rto_min_ms: 200, max_retries: 8,
            reorder_tolerance_ms: 40,
        };
        write_report(&path, &r);
        let text = std::fs::read_to_string(&path).unwrap();
        assert!(text.starts_with('{') && text.trim_end().ends_with('}'));
        for needle in ["\"established\":3", "\"rx_pkts\":7", "\"bytes_rx\":9000", "\"tot_rx\":90000",
                       "\"srtt_ms\":80.2", "\"rttvar_ms\":null", "\"transport\":\"spoof\"",
                       "\"rx_data\":50", "\"dup_rx\":4", "\"ooo_rx\":6", "\"reorder_absorbed\":3",
                       "\"reorder_tolerance_ms\":40"] {
            assert!(text.contains(needle), "missing {} in {}", needle, text);
        }
        assert!(!std::path::Path::new(&format!("{}.tmp", path)).exists());
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn take_resets_counters() {
        let s = Stats::default();
        s.add_sent(10);
        s.add_retx_timeout(2);
        s.add_retx_nack(1);
        s.add_gave_up(1);
        s.add_rtt_sample();
        s.add_rx_pkt();
        s.add_bytes_tx(1200);
        s.add_bytes_rx(800);
        s.add_rx_events(crate::arq::RxEvents { data: 9, dup: 2, ooo: 3, absorbed: 1 });
        let a = s.take();
        assert_eq!(a, Snapshot { data_sent: 10, retx_timeout: 2, retx_nack: 1, gave_up: 1, rtt_samples: 1,
                                 rx_pkts: 1, bytes_tx: 1200, bytes_rx: 800, rx_data: 9, dup_rx: 2, ooo_rx: 3, absorbed: 1 });
        assert_eq!(a.retransmits(), 3);
        assert!(s.take().is_idle());
    }
}
