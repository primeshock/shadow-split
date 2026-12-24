//! Configuration types for Shadow Split.
//!
//! Both client and server share this configuration schema. Load with
//! `Config::from_file("config/client.toml")`.

use std::net::Ipv4Addr;
use serde::Deserialize;

/// Top-level configuration loaded from a TOML file.
#[derive(Debug, Clone, PartialEq, Deserialize)]
pub struct Config {
    /// The real (physical) IPv4 address of this node.
    pub real_ip: Ipv4Addr,

    /// The real IPv4 address of the remote peer.
    pub peer_real_ip: Ipv4Addr,

    /// Transport mode: "spoof" (default: UDP data + ICMP control over raw
    /// sockets with a forged source IP) or "tcp" (a standard, non-spoofed TCP
    /// connection between the two real IPs).  The spoof-only fields below are
    /// ignored in "tcp" mode.
    #[serde(default = "default_transport")]
    pub transport: String,

    /// The spoofed source IP this node puts in outgoing packets (spoof mode).
    #[serde(default = "unspecified_ip")]
    pub spoofed_ip: Ipv4Addr,

    /// The spoofed source IP the peer uses (expected in incoming packets).
    #[serde(default = "unspecified_ip")]
    pub peer_spoofed_ip: Ipv4Addr,

    /// Optional pool of spoofed IPs for rotation.  If empty, `spoofed_ip` is
    /// always used.
    #[serde(default)]
    pub spoofed_ip_pool: Vec<Ipv4Addr>,

    /// UDP destination port used for the data channel.
    pub data_port: u16,

    /// ICMP echo identifier used to distinguish Shadow Split control packets
    /// from regular ping traffic (spoof mode).
    #[serde(default)]
    pub icmp_id: u16,

    /// Whitelist of peer real IPs whose packets are accepted. In addition to
    /// `peer_real_ip`, any address in this list is trusted.
    #[serde(default)]
    pub allowed_peers: Vec<Ipv4Addr>,

    /// Number of independent parallel tunnels to maintain.
    #[serde(default = "default_tunnel_count")]
    pub tunnel_count: usize,

    /// Pre-shared key (hex string) used to authenticate packets.  Both sides
    /// must share the same key.
    pub pre_shared_key: String,

    /// Network interface name to bind raw sockets to (e.g. "eth0", "ens3").
    /// Spoof mode only; ignored in "tcp" mode.
    #[serde(default)]
    pub interface: String,

    /// Port for the local SOCKS5 proxy (client only, ignored on server).
    #[serde(default = "default_socks5_port")]
    pub socks5_port: u16,

    /// Maximum payload size per tunnel packet (bytes, default 1380).
    #[serde(default = "default_mtu")]
    pub mtu: usize,

    /// Initial congestion window in packets.
    #[serde(default = "default_cwnd")]
    pub initial_cwnd: f64,

    /// Maximum number of times a packet is retransmitted before it is given up
    /// on.  Raising it helps on very lossy links at the cost of latency; the
    /// default preserves the historical behaviour.  Does not change how many
    /// packets are sent in the common (no-loss) case.
    #[serde(default = "default_max_retries")]
    pub max_retries: u32,

    /// Floor for the retransmission timeout, in milliseconds.  Raising it avoids
    /// spurious retransmissions on high-latency/jittery censored links; the
    /// default preserves the historical behaviour.
    #[serde(default = "default_rto_min_ms")]
    pub rto_min_ms: u64,

    /// How long (ms) a gap in the received sequence must persist before it is
    /// treated as loss: the receiver then NACKs it, and the sender counts
    /// duplicate ACKs as congestion.  Paths that reorder packets otherwise get
    /// spurious retransmissions and window cuts.  0 (default) keeps the
    /// historical behaviour of reacting immediately.
    #[serde(default)]
    pub reorder_tolerance_ms: u64,

    /// Percent of the congestion window kept after a fast retransmit (three
    /// duplicate ACKs).  50 (default) is the historical halving; up to 90 keeps
    /// more window on paths that lose packets without being congested.
    /// Timeouts always halve the slow-start threshold.
    #[serde(default = "default_loss_decrease_pct")]
    pub loss_decrease_pct: u32,

    /// Uplink (client -> server) path of the spoof transport.  "direct"
    /// (default) is the historical behaviour: forged-source packets.  "split"
    /// sends everything the client transmits over authenticated TCP to
    /// `uplink_port` on the server, through `uplink_proxy` when set; the
    /// server's downlink stays forged-source UDP/ICMP.
    #[serde(default = "default_uplink_mode")]
    pub uplink_mode: String,
    /// Server: accept uplink connections on `uplink_port` (split clients).
    #[serde(default)]
    pub uplink_listen: bool,
    /// TCP port of the uplink listener (server listens, client connects).
    #[serde(default = "default_uplink_port")]
    pub uplink_port: u16,
    /// Client: SOCKS5 proxy `host:port` for the uplink; empty = plain TCP.
    #[serde(default = "default_uplink_proxy")]
    pub uplink_proxy: String,
    #[serde(default)]
    pub uplink_proxy_user: String,
    #[serde(default)]
    pub uplink_proxy_pass: String,
    /// Client: parallel uplink connections (tunnels are pinned by id).
    #[serde(default = "default_uplink_conns")]
    pub uplink_conns: usize,
    /// Client: fold up to this many consecutive ACKs of a tunnel into one
    /// uplink frame (1 = off, default).  Saves proxy bytes but slows the
    /// sender's window growth (it grows per ACK); see README "Split mode".
    #[serde(default = "default_uplink_ack_every")]
    pub uplink_ack_every: u32,

    /// Reverse SOCKS5 (foreign -> Iran), foreign side: `host:port` of a local SOCKS5 proxy.  Every
    /// CONNECT travels through the tunnel and is dialed from the Iran side.  Empty (default) = off.
    #[serde(default)]
    pub reverse_socks_listen: String,
    /// Optional SOCKS5 username / password for that proxy (both empty = no authentication).
    #[serde(default)]
    pub reverse_socks_user: String,
    #[serde(default)]
    pub reverse_socks_pass: String,
    /// Allow `reverse_socks_listen` on a non-loopback address (off by default: it would be an open relay
    /// into the Iran side unless the password is strong).
    #[serde(default)]
    pub reverse_socks_public: bool,
    /// Reverse SOCKS5, Iran side: the only `host:port` destinations it will dial for the foreign side.
    /// Empty (default) = it dials nothing.
    #[serde(default)]
    pub reverse_allow: Vec<String>,
}

fn default_transport() -> String { "spoof".into() }
fn unspecified_ip() -> Ipv4Addr { Ipv4Addr::UNSPECIFIED }
fn default_tunnel_count() -> usize { 4 }
fn default_socks5_port() -> u16 { 1080 }
fn default_mtu() -> usize { 1380 }
fn default_cwnd() -> f64 { 10.0 }
// These mirror the historical constants in arq.rs (MAX_RETRIES) and
// congestion.rs (RttEstimator::MIN_RTO_MS) so defaults change no behaviour.
fn default_max_retries() -> u32 { 8 }
fn default_rto_min_ms() -> u64 { 200 }
fn default_loss_decrease_pct() -> u32 { 50 }
/// RTO floor applied in split mode when `rto_min_ms` is left at its default.
pub const SPLIT_RTO_MIN_MS: u64 = 400;
fn default_uplink_ack_every() -> u32 { 1 }
fn default_uplink_mode() -> String { "direct".into() }
fn default_uplink_port() -> u16 { 8443 }
fn default_uplink_proxy() -> String { "127.0.0.1:10808".into() }
fn default_uplink_conns() -> usize { 2 }

/// Robustness knobs applied to each tunnel's ARQ/congestion state.  Keeping
/// these in one `Copy` struct avoids threading several parameters through every
/// tunnel constructor.  Defaults preserve the historical behaviour.
#[derive(Debug, Clone, Copy)]
pub struct Tuning {
    pub max_retries: u32,
    pub rto_min_ms: u64,
    pub reorder_tolerance_ms: u64,
    pub loss_decrease_pct: u32,
}

impl Default for Tuning {
    fn default() -> Self {
        Self { max_retries: default_max_retries(), rto_min_ms: default_rto_min_ms(), reorder_tolerance_ms: 0, loss_decrease_pct: default_loss_decrease_pct() }
    }
}

/// Error raised when a loaded [`Config`] fails semantic validation.
///
/// Kept separate from the I/O and TOML-syntax errors produced by
/// [`Config::from_file`] so that callers (and operators reading the logs) can
/// tell a *missing/invalid value* apart from a *malformed file*.
#[derive(Debug, thiserror::Error)]
#[error("invalid configuration: {0}")]
pub struct ValidationError(pub String);

impl Config {
    /// Load configuration from a TOML file.
    ///
    /// This performs I/O and TOML parsing only.  Call [`Config::validate`] (or
    /// use [`Config::load`]) to additionally check the values for sanity.
    pub fn from_file(path: &str) -> anyhow::Result<Self> {
        let content = std::fs::read_to_string(path)
            .map_err(|e| anyhow::anyhow!("Cannot read config '{}': {}", path, e))?;
        toml::from_str(&content)
            .map_err(|e| anyhow::anyhow!("Invalid config '{}': {}", path, e))
    }

    /// Load and validate configuration from a TOML file.
    ///
    /// `client` selects client-specific checks (e.g. the SOCKS5 port).
    pub fn load(path: &str, client: bool) -> anyhow::Result<Self> {
        let mut cfg = Self::from_file(path)?;
        cfg.apply_split_defaults(client);
        cfg.validate(client)
            .map_err(|e| anyhow::anyhow!("Config '{}': {}", path, e))?;
        Ok(cfg)
    }

    /// Check the loaded values for sanity, returning a [`ValidationError`] that
    /// names the offending field.  Non-fatal oddities are reported via
    /// [`Config::warnings`] instead.
    pub fn validate(&self, client: bool) -> Result<(), ValidationError> {
        let err = |m: String| Err(ValidationError(m));

        match self.transport.as_str() {
            "spoof" | "tcp" => {}
            other => return err(format!(
                "transport must be \"spoof\" or \"tcp\" (got {:?})", other
            )),
        }
        if self.pre_shared_key.trim().is_empty() {
            return err("pre_shared_key must not be empty (both peers must share \
                        the same key)".into());
        }
        if self.data_port == 0 {
            return err("data_port must be between 1 and 65535".into());
        }
        if client && self.socks5_port == 0 {
            return err("socks5_port must be between 1 and 65535 on the client".into());
        }
        // The raw-socket interface and the spoofed-source addresses only matter
        // in spoof mode; tcp mode uses an ordinary kernel socket.
        if self.is_spoof() {
            if self.interface.trim().is_empty() {
                return err("interface must name the network device to bind raw \
                            sockets to (e.g. \"eth0\") in spoof mode".into());
            }
            if self.spoofed_ip.is_unspecified() || self.peer_spoofed_ip.is_unspecified() {
                return err("spoofed_ip and peer_spoofed_ip are required in spoof \
                            mode".into());
            }
        }
        if self.tunnel_count == 0 {
            return err("tunnel_count must be at least 1".into());
        }
        // The protocol header is 20 bytes and rides inside a UDP or ICMP
        // payload; anything below ~1 byte of payload is useless, and values
        // above a jumbo IP payload cannot be represented.
        if self.mtu == 0 || self.mtu > 65_000 {
            return err(format!(
                "mtu must be between 1 and 65000 (got {})",
                self.mtu
            ));
        }
        if !(self.initial_cwnd.is_finite() && self.initial_cwnd >= 1.0) {
            return err(format!(
                "initial_cwnd must be a finite number >= 1.0 (got {})",
                self.initial_cwnd
            ));
        }
        if !(1..=100).contains(&self.max_retries) {
            return err(format!(
                "max_retries must be between 1 and 100 (got {})",
                self.max_retries
            ));
        }
        if !(10..=60_000).contains(&self.rto_min_ms) {
            return err(format!(
                "rto_min_ms must be between 10 and 60000 (got {})",
                self.rto_min_ms
            ));
        }
        if self.reorder_tolerance_ms > 1_000 {
            return err(format!(
                "reorder_tolerance_ms must be between 0 and 1000 (got {})",
                self.reorder_tolerance_ms
            ));
        }
        if !(50..=90).contains(&self.loss_decrease_pct) {
            return err(format!(
                "loss_decrease_pct must be between 50 and 90 (got {})",
                self.loss_decrease_pct
            ));
        }
        if !self.reverse_socks_listen.trim().is_empty() {
            if self.is_tcp() {
                return err("the reverse SOCKS5 needs transport \"spoof\"".into());
            }
            let a: std::net::SocketAddr = match self.reverse_socks_listen.trim().parse() {
                Ok(a) => a,
                Err(_) => return err(format!("reverse_socks_listen must look like 127.0.0.1:1081 (got {:?})", self.reverse_socks_listen)),
            };
            if !a.ip().is_loopback() && !self.reverse_socks_public {
                return err("reverse_socks_listen is not a loopback address: set reverse_socks_public = true to expose it \
                            (and use a strong reverse_socks_user / reverse_socks_pass)".into());
            }
            if self.reverse_socks_user.len() > 255 || self.reverse_socks_pass.len() > 255 {
                return err("reverse_socks_user / reverse_socks_pass must be at most 255 bytes".into());
            }
            if self.reverse_socks_user.is_empty() && !self.reverse_socks_pass.is_empty() {
                return err("reverse_socks_pass needs reverse_socks_user".into());
            }
            if !a.ip().is_loopback() && (self.reverse_socks_user.is_empty() || self.reverse_socks_pass.is_empty()) {
                return err("a reverse SOCKS5 that is not on loopback needs reverse_socks_user / reverse_socks_pass".into());
            }
        }
        for e in &self.reverse_allow {
            // host:port, or with a wildcard: "*", "*:port", "host:*"
            let ok = e.trim() == "*" || e.rsplit_once(':').map_or(false, |(h, p)| {
                !h.trim().is_empty() && !h.chars().any(|c| c.is_whitespace() || c.is_control()) && (p.trim() == "*" || p.trim().parse::<u16>().map_or(false, |p| p != 0))
            });
            if !ok {
                return err(format!("reverse_allow entries must look like host:port (got {:?})", e));
            }
        }
        if !self.reverse_allow.is_empty() && self.is_tcp() {
            return err("reverse_allow needs transport \"spoof\"".into());
        }
        if self.uplink_listen {
            if self.is_tcp() {
                return err("uplink_listen needs transport \"spoof\"".into());
            }
            if self.uplink_port == 0 {
                return err("uplink_port must be between 1 and 65535 when uplink_listen is enabled".into());
            }
        }
        match self.uplink_mode.as_str() {
            "direct" => {}
            "split" => {
                if self.is_tcp() {
                    return err("uplink_mode \"split\" needs transport \"spoof\"".into());
                }
                if self.uplink_port == 0 {
                    return err("uplink_port must be between 1 and 65535 in split mode".into());
                }
                if client {
                    if !(1..=16).contains(&self.uplink_conns) {
                        return err(format!("uplink_conns must be between 1 and 16 (got {})", self.uplink_conns));
                    }
                    if !(1..=8).contains(&self.uplink_ack_every) {
                        return err(format!("uplink_ack_every must be between 1 and 8 (got {})", self.uplink_ack_every));
                    }
                    if self.uplink_proxy_user.len() > 255 || self.uplink_proxy_pass.len() > 255 {
                        return err("uplink_proxy_user / uplink_proxy_pass must be at most 255 bytes".into());
                    }
                    // Loop guard & host:port validation: the uplink must not go through this very tunnel.
                    if let Some((h, p)) = self.uplink_proxy.trim().rsplit_once(':') {
                        let port = match p.parse::<u16>() {
                            Ok(v) if v > 0 => v,
                            _ => return err("uplink_proxy port must be between 1 and 65535".into()),
                        };
                        let host_clean = h.trim_matches(|c| c == '[' || c == ']');
                        let local = matches!(host_clean, "localhost" | "0.0.0.0" | "::1")
                            || host_clean.parse::<std::net::IpAddr>().map(|ip| ip.is_loopback() || ip == std::net::IpAddr::V4(self.real_ip)).unwrap_or(false);
                        if local && port == self.socks5_port {
                            return err("uplink_proxy points at this tunnel's own socks5_port (the uplink would loop through itself)".into());
                        }
                    } else if !self.uplink_proxy.trim().is_empty() {
                        return err("uplink_proxy must look like host:port (or be empty for a plain TCP uplink)".into());
                    }
                }
            }
            other => return err(format!("uplink_mode must be \"direct\" or \"split\" (got {:?})", other)),
        }
        Ok(())
    }

    /// Split mode raises the RTO floor from the historical 200 ms to
    /// [`SPLIT_RTO_MIN_MS`] when the user left it at the default: the RTT now
    /// includes the proxy path and a proxy hiccup easily exceeds 200 ms.  Only
    /// a client in split mode, or a server that accepts uplinks, is affected;
    /// direct mode is untouched.
    pub fn apply_split_defaults(&mut self, client: bool) {
        let split = if client { self.is_split() } else { self.uplink_listen };
        if split && self.rto_min_ms == default_rto_min_ms() {
            self.rto_min_ms = SPLIT_RTO_MIN_MS;
        }
    }

    /// True when the client sends its uplink over TCP instead of forging packets.
    pub fn is_split(&self) -> bool { self.uplink_mode == "split" }

    /// True when `other` differs from `self` only in fields that can be
    /// applied to a running process (see [`Config::tuning`]).
    pub fn differs_only_in_tuning(&self, other: &Config) -> bool {
        let mut o = other.clone();
        o.max_retries = self.max_retries;
        o.rto_min_ms = self.rto_min_ms;
        o.reorder_tolerance_ms = self.reorder_tolerance_ms;
        o.loss_decrease_pct = self.loss_decrease_pct;
        o == *self
    }

    /// The robustness knobs applied to each tunnel.
    pub fn tuning(&self) -> Tuning {
        Tuning { max_retries: self.max_retries, rto_min_ms: self.rto_min_ms, reorder_tolerance_ms: self.reorder_tolerance_ms,
                 loss_decrease_pct: self.loss_decrease_pct }
    }

    /// True when the raw-socket, source-spoofing transport is selected (default).
    pub fn is_spoof(&self) -> bool { self.transport != "tcp" }

    /// True when the standard-socket TCP transport is selected.
    pub fn is_tcp(&self) -> bool { self.transport == "tcp" }

    /// Non-fatal configuration observations, suitable for logging at startup.
    /// These never block startup but help operators spot mistakes and surface
    /// currently-unenforced settings honestly (see the project's known
    /// limitations).
    pub fn warnings(&self) -> Vec<String> {
        let mut w = Vec::new();

        // The installer generates a hex key of >= 32 chars; flag anything that
        // does not look like one so a hand-edited key mismatch is noticed.
        let key = self.pre_shared_key.trim();
        let looks_hex = !key.is_empty() && key.bytes().all(|b| b.is_ascii_hexdigit());
        if !looks_hex || key.len() < 32 {
            w.push(format!(
                "pre_shared_key does not look like the expected >=32-char hex \
                 string (len {}); both peers must use the identical key",
                key.len()
            ));
        }

        // The remaining notes are about the spoof data path; they do not apply
        // to the tcp transport.
        if self.is_spoof() {
            // `pick_spoofed_ip` uses ONLY the pool when it is non-empty, so a
            // pool that omits `spoofed_ip` silently stops that address from
            // being used.
            if !self.spoofed_ip_pool.is_empty() && !self.spoofed_ip_pool.contains(&self.spoofed_ip) {
                w.push(format!(
                    "spoofed_ip {} is not in spoofed_ip_pool; when a pool is set \
                     only pool addresses are used",
                    self.spoofed_ip
                ));
            }
            // Be honest about fields parsed but not wired into the data path.
            // Each SOCKS5 connection already opens its own independent tunnel,
            // so tunnel_count has no effect; packet-level duplication is
            // deliberately not implemented.
            if self.tunnel_count != 1 {
                w.push(format!(
                    "tunnel_count = {} has no effect: each connection already uses \
                     its own tunnel and per-packet redundancy is not implemented",
                    self.tunnel_count
                ));
            }
        }

        w
    }

    /// Returns true if `ip` is a trusted peer address.
    pub fn is_peer_allowed(&self, ip: &Ipv4Addr) -> bool {
        *ip == self.peer_real_ip
            || *ip == self.peer_spoofed_ip
            || self.allowed_peers.contains(ip)
    }

    /// Pick a (possibly random) spoofed source IP from the configured pool.
    /// Falls back to `spoofed_ip` when the pool is empty.
    pub fn pick_spoofed_ip(&self) -> Ipv4Addr {
        if self.spoofed_ip_pool.is_empty() {
            return self.spoofed_ip;
        }
        use rand::seq::SliceRandom;
        *self
            .spoofed_ip_pool
            .choose(&mut rand::thread_rng())
            .unwrap_or(&self.spoofed_ip)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A minimal, valid configuration as TOML.  Tests mutate individual lines
    /// to exercise the parser and the validator.
    fn valid_toml() -> String {
        let hex_key = "a".repeat(32);
        format!(
            r#"
real_ip         = "10.0.0.1"
peer_real_ip    = "203.0.113.1"
spoofed_ip      = "8.8.4.4"
peer_spoofed_ip = "1.2.3.4"
data_port       = 51820
icmp_id         = 0x4321
pre_shared_key  = "{hex_key}"
interface       = "eth0"
mtu             = 1380
initial_cwnd    = 10.0
"#
        )
    }

    fn parse(toml: &str) -> Config {
        toml::from_str(toml).expect("config should parse")
    }

    #[test]
    fn reorder_tolerance_is_off_by_default_and_live_tunable() {
        let a = parse(&valid_toml());
        assert_eq!(a.reorder_tolerance_ms, 0, "default must keep the historical behaviour");
        assert_eq!(a.tuning().reorder_tolerance_ms, 0);
        assert_eq!(Tuning::default().reorder_tolerance_ms, 0);
        let mut b = a.clone();
        b.reorder_tolerance_ms = 40;
        assert!(a.differs_only_in_tuning(&b), "changeable through a reload");
        assert_eq!(b.tuning().reorder_tolerance_ms, 40);
        assert!(parse(&format!("{}\nreorder_tolerance_ms = 40\n", valid_toml())).validate(false).is_ok());
        assert!(parse(&format!("{}\nreorder_tolerance_ms = 1001\n", valid_toml())).validate(false).is_err());
    }

    #[test]
    fn loss_decrease_is_the_historical_half_by_default_range_checked_and_live_tunable() {
        let a = parse(&valid_toml());
        assert_eq!(a.loss_decrease_pct, 50, "default must keep the historical behaviour");
        assert_eq!(Tuning::default().loss_decrease_pct, 50);
        let mut b = a.clone();
        b.loss_decrease_pct = 70;
        assert!(a.differs_only_in_tuning(&b), "changeable through a reload");
        assert_eq!(b.tuning().loss_decrease_pct, 70);
        for ok in [50, 60, 90] {
            assert!(parse(&format!("{}\nloss_decrease_pct = {}\n", valid_toml(), ok)).validate(false).is_ok(), "{}", ok);
        }
        for bad in [0, 49, 91, 100] {
            assert!(parse(&format!("{}\nloss_decrease_pct = {}\n", valid_toml(), bad)).validate(false).is_err(), "{}", bad);
        }
    }

    #[test]
    fn tuning_only_change_is_detected() {
        let a = parse(&valid_toml());
        let mut b = a.clone();
        b.rto_min_ms = 900;
        b.max_retries = 20;
        assert!(a.differs_only_in_tuning(&b));
        b.mtu = 1200;
        assert!(!a.differs_only_in_tuning(&b));
    }

    #[test]
    fn parses_minimal_config_with_defaults() {
        let cfg = parse(&valid_toml());
        assert_eq!(cfg.tunnel_count, 4); // default
        assert_eq!(cfg.socks5_port, 1080); // default
        assert!(cfg.spoofed_ip_pool.is_empty());
        assert_eq!(cfg.icmp_id, 0x4321);
        // New tuning knobs default to the historical constants.
        assert_eq!(cfg.max_retries, 8);
        assert_eq!(cfg.rto_min_ms, 200);
        assert_eq!(cfg.tuning().max_retries, 8);
        cfg.validate(true).expect("minimal config should be valid");
    }

    #[test]
    fn uplink_defaults_to_direct_and_changes_nothing() {
        let cfg = parse(&valid_toml());
        assert_eq!(cfg.uplink_mode, "direct");
        assert!(!cfg.is_split() && !cfg.uplink_listen);
        cfg.validate(true).unwrap();
        cfg.validate(false).unwrap();
    }

    #[test]
    fn split_mode_raises_only_the_default_rto_floor() {
        let mut d = parse(&valid_toml());
        d.apply_split_defaults(true);
        assert_eq!(d.rto_min_ms, 200, "direct mode unchanged");
        let mut s = parse(&format!("{}\nuplink_mode = \"split\"\n", valid_toml()));
        s.apply_split_defaults(true);
        assert_eq!(s.rto_min_ms, SPLIT_RTO_MIN_MS);
        let mut e = parse(&format!("{}\nuplink_mode = \"split\"\nrto_min_ms = 250\n", valid_toml()));
        e.apply_split_defaults(true);
        assert_eq!(e.rto_min_ms, 250, "an explicit value wins");
        let mut srv = parse(&format!("{}\nuplink_listen = true\n", valid_toml()));
        srv.apply_split_defaults(false);
        assert_eq!(srv.rto_min_ms, SPLIT_RTO_MIN_MS);
        let mut srv_off = parse(&valid_toml());
        srv_off.apply_split_defaults(false);
        assert_eq!(srv_off.rto_min_ms, 200);
    }

    #[test]
    fn reverse_socks_is_off_by_default_and_validated() {
        let d = parse(&valid_toml());
        assert!(d.reverse_socks_listen.is_empty() && d.reverse_allow.is_empty() && !d.reverse_socks_public);
        d.validate(true).unwrap();
        d.validate(false).unwrap();
        let ok = |extra: &str| parse(&format!("{}\n{}\n", valid_toml(), extra)).validate(false);
        ok("reverse_socks_listen = \"127.0.0.1:1081\"").unwrap();
        ok("reverse_socks_listen = \"127.0.0.1:1081\"\nreverse_socks_user = \"u\"\nreverse_socks_pass = \"p\"").unwrap();
        ok("reverse_allow = [\"127.0.0.1:8000\", \"panel.example.com:443\", \"*\", \"*:443\", \"site.example:*\"]").unwrap();
        for bad in [
            "reverse_socks_listen = \"nonsense\"",
            "reverse_socks_listen = \"0.0.0.0:1081\"",                                       // public without the explicit switch
            "reverse_socks_listen = \"0.0.0.0:1081\"\nreverse_socks_public = true",          // public needs credentials
            "reverse_socks_listen = \"127.0.0.1:1081\"\nreverse_socks_pass = \"p\"",       // password without user
            "reverse_socks_listen = \"127.0.0.1:1081\"\ntransport = \"tcp\"",
            "reverse_allow = [\"noport\"]",
            "reverse_allow = [\"host:0\"]",
            "reverse_allow = [\"bad host:80\"]",
        ] {
            assert!(ok(bad).is_err(), "should be rejected: {bad}");
        }
        ok("reverse_socks_listen = \"0.0.0.0:1081\"\nreverse_socks_public = true\nreverse_socks_user = \"u\"\nreverse_socks_pass = \"p\"").unwrap();
    }

    #[test]
    fn split_mode_validation() {
        let ok = format!("{}\nuplink_mode = \"split\"\n", valid_toml());
        let c = parse(&ok);
        assert!(c.is_split());
        c.validate(true).unwrap();
        c.validate(false).unwrap();
        for bad in [
            "uplink_mode = \"weird\"",
            "uplink_mode = \"split\"\nuplink_conns = 0",
            "uplink_mode = \"split\"\nuplink_conns = 99",
            "uplink_mode = \"split\"\nuplink_port = 0",
            "uplink_mode = \"split\"\nuplink_ack_every = 0",
            "uplink_mode = \"split\"\nuplink_ack_every = 9",
            "uplink_mode = \"split\"\nuplink_proxy = \"noport\"",
            "uplink_mode = \"split\"\nuplink_proxy = \"127.0.0.1:1080\"",   // loop: own socks5_port
            "uplink_mode = \"split\"\nuplink_proxy = \"localhost:1080\"",
            "uplink_mode = \"split\"\ntransport = \"tcp\"",
        ] {
            let c = parse(&format!("{}\n{}\n", valid_toml(), bad));
            assert!(c.validate(true).is_err(), "should be rejected: {bad}");
        }
        // empty proxy = plain TCP is fine; a proxy on another port is fine
        parse(&format!("{}\nuplink_mode = \"split\"\nuplink_proxy = \"\"\n", valid_toml())).validate(true).unwrap();
        parse(&format!("{}\nuplink_mode = \"split\"\nuplink_proxy = \"127.0.0.1:10808\"\n", valid_toml())).validate(true).unwrap();
    }

    #[test]
    fn defaults_to_spoof_transport() {
        let cfg = parse(&valid_toml());
        assert_eq!(cfg.transport, "spoof");
        assert!(cfg.is_spoof() && !cfg.is_tcp());
    }

    #[test]
    fn tcp_transport_config_is_minimal_and_valid() {
        // A tcp config may omit interface, spoofed_ip, peer_spoofed_ip, icmp_id.
        let toml = format!(
            r#"
transport       = "tcp"
real_ip         = "10.0.0.1"
peer_real_ip    = "203.0.113.1"
data_port       = 443
socks5_port     = 1080
pre_shared_key  = "{}"
"#,
            "a".repeat(32)
        );
        let cfg = parse(&toml);
        assert!(cfg.is_tcp());
        cfg.validate(true).expect("tcp config should be valid without spoof fields");
        // The spoof-only warnings must not fire in tcp mode.
        assert!(cfg.warnings().iter().all(|w| !w.contains("tunnel_count")));
    }

    #[test]
    fn spoof_mode_still_requires_interface_and_spoofed_ips() {
        // Dropping interface from a spoof config is rejected.
        let no_iface = valid_toml().replace("interface       = \"eth0\"", "");
        assert!(parse(&no_iface).validate(false).is_err());
    }

    #[test]
    fn rejects_unknown_transport() {
        let cfg = parse(&format!("{}\ntransport = \"quic\"\n", valid_toml()));
        assert!(cfg.validate(false).is_err());
    }

    #[test]
    fn rejects_out_of_range_tuning() {
        let base = valid_toml();
        assert!(parse(&format!("{base}\nmax_retries = 0\n")).validate(false).is_err());
        assert!(parse(&format!("{base}\nrto_min_ms = 1\n")).validate(false).is_err());
        // In-range values are accepted and carried into Tuning.
        let ok = parse(&format!("{base}\nmax_retries = 12\nrto_min_ms = 800\n"));
        ok.validate(false).expect("in-range tuning is valid");
        assert_eq!(ok.tuning().max_retries, 12);
        assert_eq!(ok.tuning().rto_min_ms, 800);
    }

    #[test]
    fn parse_error_is_distinct_from_validation_error() {
        // A malformed file fails at parse time ...
        assert!(toml::from_str::<Config>("real_ip = \"not-an-ip\"").is_err());
        // ... while a parseable-but-nonsensical value fails validation.
        let cfg = parse(&valid_toml().replace("data_port       = 51820", "data_port = 0"));
        assert!(cfg.validate(false).is_err());
    }

    #[test]
    fn empty_psk_is_rejected() {
        let cfg = parse(
            &valid_toml().replace(&format!("\"{}\"", "a".repeat(32)), "\"\""),
        );
        let msg = cfg.validate(false).unwrap_err().to_string();
        assert!(msg.contains("pre_shared_key"), "got: {msg}");
    }

    #[test]
    fn zero_tunnel_count_and_mtu_are_rejected() {
        let base = valid_toml();
        let t0 = parse(&format!("{base}\ntunnel_count = 0\n"));
        assert!(t0.validate(false).is_err());
        let m0 = parse(&base.replace("mtu             = 1380", "mtu = 0"));
        assert!(m0.validate(false).is_err());
    }

    #[test]
    fn client_requires_nonzero_socks_port() {
        let cfg = parse(&format!("{}\nsocks5_port = 0\n", valid_toml()));
        // Fails only in client mode; the server ignores socks5_port.
        assert!(cfg.validate(true).is_err());
        assert!(cfg.validate(false).is_ok());
    }

    #[test]
    fn warns_about_pool_without_spoofed_ip_and_nonhex_key() {
        let cfg = parse(
            &valid_toml()
                .replace(&format!("\"{}\"", "a".repeat(32)), "\"short-non-hex\"")
                .replace(
                    "spoofed_ip      = \"8.8.4.4\"",
                    "spoofed_ip      = \"8.8.4.4\"\nspoofed_ip_pool = [\"1.1.1.1\"]",
                ),
        );
        let warnings = cfg.warnings().join("\n");
        assert!(warnings.contains("pre_shared_key"), "got: {warnings}");
        assert!(warnings.contains("spoofed_ip_pool"), "got: {warnings}");
    }
}
