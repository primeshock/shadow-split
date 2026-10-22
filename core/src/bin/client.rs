//! Shadow Split **client** binary.
//!
//! Starts a local SOCKS5 proxy and connects it to the remote Shadow Split server
//! via a spoofed UDP/ICMP tunnel.
//!
//! Usage:
//!   cargo run --bin client -- --config config/client.toml

use std::sync::Arc;
use std::time::Duration;

use anyhow::Result;
use clap::Parser;

use shadow_split::config::Config;
use shadow_split::raw_socket::{RawReceiver, RawSender};
use shadow_split::socks5::run_socks5;
use shadow_split::tunnel::{PeerAddr, TunnelManager};

#[derive(Parser, Debug)]
#[command(name = "client", about = "Shadow Split client (SOCKS5 proxy)")]
struct Args {
    /// Path to the TOML configuration file.
    #[arg(short, long, default_value = "config/client.toml")]
    config: String,

    /// Override log level (e.g. debug, info, warn).
    #[arg(short, long)]
    log_level: Option<String>,

    /// Load and validate the configuration, print any warnings, then exit
    /// without opening any sockets.  Exit code 0 means the config is accepted.
    #[arg(long)]
    check_config: bool,
    /// Print the runtime features this binary supports (one per line) and
    /// exit.  The panel checks this before relying on live reload.
    #[arg(long)]
    capabilities: bool,
}

#[tokio::main]
async fn main() -> Result<()> {
    let args = Args::parse();
    if args.capabilities {
        println!("live-tuning\nstats\nreorder-tolerance\nloss-decrease\nsplit-uplink\nreverse-socks");
        return Ok(());
    }

    // Initialise logging.
    let level = args
        .log_level
        .as_deref()
        .unwrap_or("info");
    env_logger::Builder::from_env(env_logger::Env::default().default_filter_or(level)).init();

    let cfg = Arc::new(Config::load(&args.config, /* client = */ true)?);
    for warning in cfg.warnings() {
        log::warn!("config: {}", warning);
    }

    if args.check_config {
        log::info!("config '{}' is valid", args.config);
        return Ok(());
    }

    // TCP transport: a standard, non-spoofed socket path (no raw sockets).
    if cfg.is_tcp() {
        log::info!(
            "Shadow Split client starting | transport=tcp | real={} peer={}:{}",
            cfg.real_ip, cfg.peer_real_ip, cfg.data_port
        );
        spawn_reload_handler(None, args.config.clone(), true, cfg.clone());
        return shadow_split::tcp::run_tcp_client(cfg).await;
    }

    log::info!(
        "Shadow Split client starting | real={} spoof={} peer={} iface={}",
        cfg.real_ip,
        cfg.spoofed_ip,
        cfg.peer_real_ip,
        cfg.interface
    );

    // Build the sender: raw spoofing sockets (default), or - in split mode -
    // the authenticated TCP uplink (nothing is forged on the way out).
    let mut uplink_stats: Option<Arc<shadow_split::uplink::UplinkStats>> = None;
    let sender = if cfg.is_split() {
        let opts = shadow_split::uplink::UplinkClientOpts::from_config(&cfg);
        log::info!(
            "uplink_mode=split | {} connection(s) to {}:{} via {}",
            opts.conns, opts.host, opts.port,
            if opts.proxy.is_empty() { "plain TCP".to_string() } else { format!("SOCKS5 {}", opts.proxy) }
        );
        let (sender, ustats) = shadow_split::uplink::spawn_client(opts);
        uplink_stats = Some(ustats.clone());
        tokio::spawn(async move {
            use std::sync::atomic::Ordering::SeqCst;
            let mut iv = tokio::time::interval(Duration::from_secs(10));
            loop {
                iv.tick().await;
                log::info!(
                    "uplink: up={} frames={} batches={} bytes={} reconnects={} dropped={} rtt_ms={} acks_coalesced={} downlink_bytes_spoof={} proxy_share_pct={:.2}",
                    ustats.connected.load(SeqCst), ustats.frames.load(SeqCst), ustats.batches.load(SeqCst), ustats.bytes_proxy.load(SeqCst),
                    ustats.reconnects.load(SeqCst), ustats.dropped.load(SeqCst), ustats.rtt_ms.load(SeqCst),
                    ustats.acks_coalesced.load(SeqCst), ustats.downlink_bytes_spoof.load(SeqCst), ustats.proxy_share_pct()
                );
                shadow_split::uplink::write_side_file("uplink", &ustats.to_json());
            }
        });
        sender
    } else {
        RawSender::spawn(&cfg.interface)?
    };

    // Build the raw socket receiver (listens for UDP data + ICMP control).
    let mut allowed = cfg.allowed_peers.clone();
    allowed.push(cfg.peer_real_ip);
    allowed.push(cfg.peer_spoofed_ip);
    let key = shadow_split::packet::derive_key(&cfg.pre_shared_key);
    let mut receiver =
        RawReceiver::spawn(cfg.data_port, cfg.icmp_id, allowed, &cfg.interface, key)?;

    // Build the tunnel manager.
    let peer_addr = PeerAddr {
        local_spoof: cfg.pick_spoofed_ip(),
        peer_real:   cfg.peer_real_ip,
        data_port:   cfg.data_port,
        icmp_id:     cfg.icmp_id,
        is_server:   false,
    };
    let manager = TunnelManager::new(sender, peer_addr, cfg.clone());
    manager.spawn_stats_reporter(Duration::from_secs(10));
    spawn_reload_handler(Some(manager.clone()), args.config.clone(), true, cfg.clone());

    // ── Background task: process incoming packets ─────────────────────────────
    let mgr2 = manager.clone();
    let uplink_stats2 = uplink_stats.clone();
    let cfg_rev = cfg.clone();
    tokio::spawn(async move {
        loop {
            if let Some(incoming) = receiver.recv().await {
                if let Some(u) = &uplink_stats2 {
                    u.downlink_bytes_spoof.fetch_add(
                        (shadow_split::packet::HEADER_SIZE + shadow_split::packet::MAC_LEN + incoming.pkt.payload.len()) as u64,
                        std::sync::atomic::Ordering::SeqCst);
                }
                // A SYN here is a tunnel the SERVER opened (reverse SOCKS5): served only when
                // `reverse_allow` is configured; otherwise it is ignored exactly as before.
                match mgr2
                    .handle_incoming(incoming.src_ip, incoming.pkt)
                    .await
                {
                    Ok(Some((syn, src))) if !cfg_rev.reverse_allow.is_empty() => {
                        let (m, c) = (mgr2.clone(), cfg_rev.clone());
                        tokio::spawn(async move {
                            if let Err(e) = shadow_split::reverse::serve_reverse_tunnel(syn, src, m, c).await {
                                log::debug!("reverse tunnel: {}", e);
                            }
                        });
                    }
                    Ok(_) => {}
                    Err(e) => log::warn!("handle_incoming: {}", e),
                }
            }
        }
    });

    // ── Background task: periodic housekeeping (retransmit, heartbeat) ───────
    let mgr3 = manager.clone();
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(Duration::from_millis(100));
        loop {
            interval.tick().await;
            if let Err(e) = mgr3.tick().await {
                log::warn!("tick: {}", e);
            }
        }
    });

    // ── Foreground: SOCKS5 proxy ──────────────────────────────────────────────
    run_socks5(cfg, manager).await?;

    Ok(())
}

/// Reload tuning knobs on SIGHUP without dropping tunnels.  Installing the
/// handler also stops SIGHUP from terminating the process (its default
/// action), so a stray `systemctl reload`/`kill -HUP` is harmless.
fn spawn_reload_handler(manager: Option<TunnelManager>, path: String, client: bool, current: Arc<Config>) {
    tokio::spawn(async move {
        let mut hup = match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::hangup()) {
            Ok(s) => s,
            Err(e) => { log::warn!("reload: cannot install SIGHUP handler: {}", e); return; }
        };
        let mut current = current;
        while hup.recv().await.is_some() {
            let Some(mgr) = manager.as_ref() else {
                log::info!("reload: the tcp transport has no live-tunable settings; restart to apply changes");
                continue;
            };
            match Config::load(&path, client) {
                Ok(new) => {
                    let t = new.tuning();
                    mgr.apply_tuning(t).await;
                    log::info!("reload: tuning applied max_retries={} rto_min_ms={} reorder_tolerance_ms={} loss_decrease_pct={}", t.max_retries, t.rto_min_ms, t.reorder_tolerance_ms, t.loss_decrease_pct);
                    if !current.differs_only_in_tuning(&new) {
                        log::warn!("reload: settings other than max_retries/rto_min_ms/reorder_tolerance_ms/loss_decrease_pct changed; they take effect after a restart");
                    }
                    let mut keep = (*current).clone();
                    keep.max_retries = new.max_retries;
                    keep.rto_min_ms = new.rto_min_ms;
                    keep.reorder_tolerance_ms = new.reorder_tolerance_ms;
                    keep.loss_decrease_pct = new.loss_decrease_pct;
                    current = Arc::new(keep);
                }
                Err(e) => log::warn!("reload: config rejected, keeping current tuning: {}", e),
            }
        }
    });
}
