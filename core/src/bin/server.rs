//! Shadow Split **server** binary.
//!
//! Listens for incoming tunnel connections from clients and forwards each
//! SOCKS5 CONNECT session to the requested TCP destination.
//!
//! Usage:
//!   cargo run --bin server -- --config config/server.toml

use std::sync::Arc;
use std::time::Duration;

use anyhow::{bail, Context, Result};
use bytes::BytesMut;
use clap::Parser;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

use shadow_split::config::Config;
use shadow_split::raw_socket::{RawReceiver, RawSender};
use shadow_split::tunnel::{PeerAddr, TunnelManager};

#[derive(Parser, Debug)]
#[command(name = "server", about = "Shadow Split server (tunnel endpoint)")]
struct Args {
    /// Path to the TOML configuration file.
    #[arg(short, long, default_value = "config/server.toml")]
    config: String,

    /// Override log level.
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

    let level = args.log_level.as_deref().unwrap_or("info");
    env_logger::Builder::from_env(env_logger::Env::default().default_filter_or(level)).init();

    let cfg = Arc::new(Config::load(&args.config, /* client = */ false)?);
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
            "Shadow Split server starting | transport=tcp | listen 0.0.0.0:{}",
            cfg.data_port
        );
        spawn_reload_handler(None, args.config.clone(), false, cfg.clone());
        return shadow_split::tcp::run_tcp_server(cfg).await;
    }

    log::info!(
        "Shadow Split server starting | real={} spoof={} peer={} iface={}",
        cfg.real_ip,
        cfg.spoofed_ip,
        cfg.peer_real_ip,
        cfg.interface
    );

    let sender = RawSender::spawn(&cfg.interface)?;

    let mut allowed = cfg.allowed_peers.clone();
    allowed.push(cfg.peer_real_ip);
    allowed.push(cfg.peer_spoofed_ip);
    let key = shadow_split::packet::derive_key(&cfg.pre_shared_key);
    let mut receiver =
        RawReceiver::spawn(cfg.data_port, cfg.icmp_id, allowed, &cfg.interface, key)?;

    let peer_addr = PeerAddr {
        local_spoof: cfg.pick_spoofed_ip(),
        peer_real:   cfg.peer_real_ip,
        data_port:   cfg.data_port,
        icmp_id:     cfg.icmp_id,
        is_server:   true,
    };
    let manager = TunnelManager::new(sender, peer_addr, cfg.clone());
    manager.spawn_stats_reporter(Duration::from_secs(10));
    spawn_reload_handler(Some(manager.clone()), args.config.clone(), false, cfg.clone());

    // ── Optional reverse SOCKS5 (foreign -> Iran), off unless reverse_socks_listen is set ──
    if !cfg.reverse_socks_listen.trim().is_empty() {
        let (m, c) = (manager.clone(), cfg.clone());
        tokio::spawn(async move {
            if let Err(e) = shadow_split::reverse::run_reverse_socks(c, m).await {
                log::error!("reverse SOCKS5: {:#}", e);
            }
        });
    }

    // ── Periodic housekeeping ────────────────────────────────────────────────
    let mgr_tick = manager.clone();
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(Duration::from_millis(25));
        loop {
            interval.tick().await;
            if let Err(e) = mgr_tick.tick().await {
                log::warn!("tick: {}", e);
            }
        }
    });

    // ── Optional split-mode uplink listener (TCP, authenticated) ─────────────
    // Frames arrive attributed to cfg.peer_real_ip, never to the stream's own
    // source address (a proxy exit): the downlink always goes to the peer.
    let mut uplink_rx = if cfg.uplink_listen {
        let l = tokio::net::TcpListener::bind(("0.0.0.0", cfg.uplink_port))
            .await
            .with_context(|| format!("bind uplink listener on port {}", cfg.uplink_port))?;
        log::info!("uplink listener on 0.0.0.0:{} (split-mode clients)", cfg.uplink_port);
        let (tx, rx) = tokio::sync::mpsc::channel(4096);
        let ustats: Arc<shadow_split::uplink::UplinkServerStats> = Arc::new(Default::default());
        tokio::spawn(shadow_split::uplink::serve_uplink(
            l, shadow_split::packet::derive_key(&cfg.pre_shared_key), cfg.peer_real_ip, tx, ustats.clone(),
        ));
        tokio::spawn(async move {
            let mut iv = tokio::time::interval(Duration::from_secs(10));
            loop {
                iv.tick().await;
                shadow_split::uplink::write_side_file("uplink-server", &ustats.to_json());
            }
        });
        Some(rx)
    } else {
        None
    };

    // ── Main receive loop ────────────────────────────────────────────────────
    loop {
        let (src_ip, pkt) = tokio::select! {
            raw = receiver.recv() => match raw {
                Some(p) => {
                    if !cfg.is_peer_allowed(&p.src_ip) {
                        log::trace!("dropping packet from disallowed IP {}", p.src_ip);
                        continue;
                    }
                    (p.src_ip, p.pkt)
                }
                None => break,
            },
            up = async {
                match uplink_rx.as_mut() {
                    Some(r) => r.recv().await,
                    None => std::future::pending().await,
                }
            } => match up {
                Some(v) => v,
                None => { uplink_rx = None; continue; }
            },
        };

        match manager
            .handle_incoming(src_ip, pkt)
            .await
        {
            Ok(Some((syn_pkt, src_ip))) => {
                // New tunnel request – accept it and spawn a session handler.
                let mgr2 = manager.clone();
                let cfg2 = cfg.clone();
                tokio::spawn(async move {
                    if let Err(e) = handle_new_tunnel(syn_pkt, src_ip, mgr2, cfg2).await {
                        log::warn!("session error: {}", e);
                    }
                });
            }
            Ok(None) => {}
            Err(e) => log::warn!("handle_incoming: {}", e),
        }
    }

    Ok(())
}

// ── New-tunnel handler ────────────────────────────────────────────────────────

/// Accept a SYN, wait for the first DATA packet containing the CONNECT
/// destination, open a TCP connection to that destination, and relay data.
async fn handle_new_tunnel(
    syn:     shadow_split::packet::ShadowPacket,
    src_ip:  std::net::Ipv4Addr,
    manager: TunnelManager,
    cfg:     Arc<Config>,
) -> Result<()> {
    let (tunnel_id, mut app_rx, net_tx) = manager
        .accept_syn(syn, src_ip)
        .await
        .context("accept_syn")?;

    // From here on the tunnel is registered with the manager: any early
    // return must close it (manager.close_tunnel sends the peer a FIN and
    // frees the slot) instead of just bailing out, or the client is left
    // hanging on a session the server has silently abandoned - the "handshake
    // works but no data comes back" symptom.
    let first_msg = match tokio::time::timeout(Duration::from_secs(15), app_rx.recv()).await {
        Ok(Some(m)) => m,
        Ok(None) => {
            manager.close_tunnel(tunnel_id).await;
            bail!("tunnel closed before CONNECT meta");
        }
        Err(_) => {
            manager.close_tunnel(tunnel_id).await;
            bail!("timeout waiting for CONNECT meta");
        }
    };

    let meta = String::from_utf8_lossy(&first_msg);
    let (target_host, target_port) = match parse_connect_meta(&meta) {
        Ok(v) => v,
        Err(e) => {
            manager.close_tunnel(tunnel_id).await;
            return Err(e);
        }
    };

    log::info!(
        "tunnel {} forwarding to {}:{}",
        tunnel_id,
        target_host,
        target_port
    );

    // Open TCP connection to the target. A failure here reflects whatever
    // destination the tunneled client asked for (often a third party's
    // unreachable/offline service) rather than a fault in the tunnel itself,
    // so it is logged at info level and does not surface as a "session
    // error" warning - that classification is reserved for actual tunnel
    // protocol problems (handshake/auth/framing).
    let target_addr = format!("{}:{}", target_host, target_port);
    let tcp_stream = match tokio::time::timeout(Duration::from_secs(15), TcpStream::connect(&target_addr)).await {
        Ok(Ok(s)) => s,
        Ok(Err(e)) => {
            log::info!(
                "tunnel {} could not reach requested destination {}: {}",
                tunnel_id, target_addr, e
            );
            manager.close_tunnel(tunnel_id).await;
            return Ok(());
        }
        Err(_) => {
            log::info!(
                "tunnel {} timed out connecting to destination {}",
                tunnel_id, target_addr
            );
            manager.close_tunnel(tunnel_id).await;
            return Ok(());
        }
    };
    let _ = tcp_stream.set_nodelay(true);

    let (mut tcp_r, mut tcp_w) = tcp_stream.into_split();
    let read_cap = (cfg.mtu * 24).clamp(16 * 1024, 64 * 1024);

    // Tunnel → TCP
    let t_to_tcp = tokio::spawn(async move {
        loop {
            match app_rx.recv().await {
                Some(data) => {
                    if tcp_w.write_all(&data).await.is_err() { break; }
                }
                None => break,
            }
        }
    });

    // TCP → tunnel (large zero-copy BytesMut reads; spawn_send_task slices into MTU chunks)
    let net_tx2 = net_tx;
    let tcp_to_t = tokio::spawn(async move {
        let mut buf = BytesMut::with_capacity(read_cap);
        loop {
            if buf.capacity() < read_cap / 2 {
                buf.reserve(read_cap);
            }
            match tcp_r.read_buf(&mut buf).await {
                Ok(0) | Err(_) => break,
                Ok(_) => {
                    let chunk = buf.split().freeze();
                    if net_tx2.send(chunk).await.is_err() { break; }
                }
            }
        }
    });

    // If the target finished first (the usual end of a response), its last
    // bytes may still be queued or unacknowledged: wait for them to be
    // delivered before the FIN, or the client loses the tail of the reply.
    let local_done = tokio::select! {
        _ = t_to_tcp => false,
        _ = tcp_to_t => true,
    };
    if local_done {
        manager.drain(tunnel_id, shadow_split::tunnel::DRAIN_TIMEOUT).await;
    }
    manager.close_tunnel(tunnel_id).await;
    Ok(())
}

fn parse_connect_meta(meta: &str) -> Result<(String, u16)> {
    // Expected format: "CONNECT host:port"
    let rest = meta
        .strip_prefix("CONNECT ")
        .context("missing CONNECT prefix in meta")?;
    let (host, port_str) = rest
        .rsplit_once(':')
        .context("missing ':' in CONNECT meta")?;
    let port = port_str
        .trim()
        .parse::<u16>()
        .context("invalid port in CONNECT meta")?;
    Ok((host.to_string(), port))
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
