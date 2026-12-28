//! Raw-socket I/O layer.
//!
//! Provides two abstractions:
//!
//! - [`RawSender`] – builds and transmits spoofed IPv4/UDP or IPv4/ICMP packets
//!   via a `SOCK_RAW | IPPROTO_RAW` socket with `IP_HDRINCL`.
//! - [`RawReceiver`] – receives raw IP packets from a `SOCK_RAW | IPPROTO_UDP`
//!   or `SOCK_RAW | IPPROTO_ICMP` socket and demultiplexes them into
//!   `ShadowPacket`s.
//!
//! Kernel-level optimizations (Linux):
//! - Classic BPF (`SO_ATTACH_FILTER`) installed directly on both RX raw sockets
//!   so unrelated host UDP/ICMP traffic is dropped inside the kernel before any
//!   `sk_buff` copy or user-space wakeup.
//! - Socket buffer sizing (`SO_RCVBUF`/`SO_SNDBUF` up to 4 MiB with graceful
//!   step-down) to eliminate silent kernel tail drops under high BDP bursts.
//! - `SO_RXQ_OVFL` kernel overflow drop counter inspection on receive sockets.
//! - Batched `sendmmsg(2)` / `recvmmsg(2, MSG_WAITFORONE)` syscalls with
//!   pre-allocated scratch buffer rings (zero heap allocations on the TX hot
//!   path and zero added idle latency on RX).
//! - Precomputed [`PacketAuth`] HMAC key schedules inside RX threads and fast
//!   RFC 1071 ones-complement checksums with a per-thread wrapping IP ID counter.

use std::net::Ipv4Addr;
use std::os::unix::io::RawFd;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};

use anyhow::{Context, Result};
use bytes::Bytes;
use tokio::sync::mpsc;

use crate::packet::{PacketAuth, ShadowPacket};

// ── Constants ────────────────────────────────────────────────────────────────

const IP_HDR_LEN: usize = 20;
const UDP_HDR_LEN: usize = 8;
const ICMP_ECHO_HDR_LEN: usize = 8;

/// IP TTL for spoofed packets.
const SPOOF_TTL: u8 = 64;

/// Maximum packets batched into a single `sendmmsg` / `recvmmsg` syscall.
#[cfg(target_os = "linux")]
const RAW_BATCH: usize = 32;
/// Pre-allocated per-packet TX scratch buffer size (fits standard MTU + overhead).
const TX_BUF_CAP: usize = 2048;
/// Pre-allocated per-packet RX buffer size (fits jumbo Ethernet frames up to 9 KiB).
#[cfg(target_os = "linux")]
const RX_BUF_CAP: usize = 9216;
/// Target kernel socket buffer sizes tried in order (4 MiB down to 512 KiB).
const BUF_TARGETS: [libc::c_int; 4] = [4 * 1024 * 1024, 2 * 1024 * 1024, 1024 * 1024, 512 * 1024];

// ── Kernel-boundary diagnostics ──────────────────────────────────────────────

/// Lock-free counters covering the raw-socket kernel/user-space boundary.
#[derive(Debug, Default)]
pub struct RawStats {
    pub tx_pkts:        AtomicU64,
    pub tx_batches:     AtomicU64,
    pub tx_errors:      AtomicU64,
    pub rx_pkts:        AtomicU64,
    pub rx_batches:     AtomicU64,
    pub rx_auth_fail:   AtomicU64,
    pub rx_kernel_ovfl: AtomicU64,
    pub sndbuf_bytes:   AtomicU64,
    pub rcvbuf_bytes:   AtomicU64,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct RawStatsSnapshot {
    pub tx_pkts:        u64,
    pub tx_batches:     u64,
    pub tx_errors:      u64,
    pub rx_pkts:        u64,
    pub rx_batches:     u64,
    pub rx_auth_fail:   u64,
    pub rx_kernel_ovfl: u64,
    pub sndbuf_bytes:   u64,
    pub rcvbuf_bytes:   u64,
}

impl RawStats {
    pub fn snapshot(&self) -> RawStatsSnapshot {
        RawStatsSnapshot {
            tx_pkts:        self.tx_pkts.load(Relaxed),
            tx_batches:     self.tx_batches.load(Relaxed),
            tx_errors:      self.tx_errors.load(Relaxed),
            rx_pkts:        self.rx_pkts.load(Relaxed),
            rx_batches:     self.rx_batches.load(Relaxed),
            rx_auth_fail:   self.rx_auth_fail.load(Relaxed),
            rx_kernel_ovfl: self.rx_kernel_ovfl.load(Relaxed),
            sndbuf_bytes:   self.sndbuf_bytes.load(Relaxed),
            rcvbuf_bytes:   self.rcvbuf_bytes.load(Relaxed),
        }
    }
}

static RAW_STATS: RawStats = RawStats {
    tx_pkts:        AtomicU64::new(0),
    tx_batches:     AtomicU64::new(0),
    tx_errors:      AtomicU64::new(0),
    rx_pkts:        AtomicU64::new(0),
    rx_batches:     AtomicU64::new(0),
    rx_auth_fail:   AtomicU64::new(0),
    rx_kernel_ovfl: AtomicU64::new(0),
    sndbuf_bytes:   AtomicU64::new(0),
    rcvbuf_bytes:   AtomicU64::new(0),
};

/// Process-wide kernel/raw-socket boundary counters.
pub fn raw_stats() -> &'static RawStats { &RAW_STATS }

// ── Outgoing packet descriptor ────────────────────────────────────────────────

/// A request to transmit a single spoofed packet.
#[derive(Debug)]
pub enum OutPacket {
    /// Send a UDP packet carrying `payload` on the data channel.
    Udp {
        src_ip:   Ipv4Addr,
        dst_ip:   Ipv4Addr,
        src_port: u16,
        dst_port: u16,
        payload:  Bytes,
    },
    /// Send an ICMP Echo Request carrying `payload` on the control channel.
    Icmp {
        src_ip:  Ipv4Addr,
        dst_ip:  Ipv4Addr,
        id:      u16,
        seq:     u16,
        payload: Bytes,
    },
    /// Send an ICMP Echo Reply (server → client) on the control channel.
    IcmpReply {
        src_ip:  Ipv4Addr,
        dst_ip:  Ipv4Addr,
        id:      u16,
        seq:     u16,
        payload: Bytes,
    },
}

/// A received packet that has been validated and parsed.
#[derive(Debug)]
pub struct InPacket {
    /// True source IP (from the IP header).
    pub src_ip: Ipv4Addr,
    /// Parsed Shadow Split application packet.
    pub pkt:    ShadowPacket,
}

// ── RawSender ────────────────────────────────────────────────────────────────

/// Sends spoofed IPv4 packets using a background thread.
///
/// Clone the inner `mpsc::Sender` to send packets from multiple tasks.
#[derive(Clone)]
pub struct RawSender {
    tx: mpsc::Sender<OutPacket>,
}

impl RawSender {
    /// Spawn the background sender thread and return a `RawSender` handle.
    ///
    /// `interface` is the network device the raw socket is bound to (see
    /// [`bind_to_device`]).
    pub fn spawn(interface: &str) -> Result<Self> {
        let fd = create_raw_send_socket(interface)?;
        let (tx, rx) = mpsc::channel::<OutPacket>(8192);

        // Dedicated blocking sender thread with zero-alloc scratch buffers and
        // Linux sendmmsg(2) batching.
        std::thread::Builder::new()
            .name("raw-send".into())
            .spawn(move || {
                raw_send_loop(fd, rx);
                unsafe { libc::close(fd) };
            })
            .context("spawn raw send thread")?;

        Ok(Self { tx })
    }

    /// A sender that feeds an existing channel instead of a raw socket (the
    /// split-mode uplink consumes it; nothing is ever forged on this path).
    pub fn from_channel(tx: mpsc::Sender<OutPacket>) -> Self { Self { tx } }

    /// Enqueue an [`OutPacket`] for transmission.
    #[inline]
    pub async fn send(&self, pkt: OutPacket) -> Result<()> {
        self.tx.send(pkt).await.context("raw sender closed")
    }

    /// A sender whose packets land in a channel instead of a raw socket, so the
    /// whole protocol can be run in-process (see `sim_test`).
    #[cfg(test)]
    pub(crate) fn test_channel() -> (Self, mpsc::Receiver<OutPacket>) {
        let (tx, rx) = mpsc::channel::<OutPacket>(16384);
        (Self { tx }, rx)
    }
}

// ── RawReceiver ───────────────────────────────────────────────────────────────

/// Receives and parses incoming raw IP packets in a background thread.
pub struct RawReceiver {
    rx: mpsc::Receiver<InPacket>,
}

impl RawReceiver {
    /// Spawn background threads for UDP and ICMP reception and return a
    /// combined `RawReceiver`.
    ///
    /// `icmp_id` – the ICMP identifier to match (filters out foreign pings).
    /// `allowed` – set of peer IPs whose packets are trusted.
    pub fn spawn(
        data_port:   u16,
        icmp_id:     u16,
        allowed:     Vec<Ipv4Addr>,
        interface:   &str,
        key:         Vec<u8>,
    ) -> Result<Self> {
        let (tx, rx) = mpsc::channel::<InPacket>(8192);

        let udp_fd  = create_raw_recv_socket(libc::IPPROTO_UDP as libc::c_int, interface)?;
        let icmp_fd = match create_raw_recv_socket(libc::IPPROTO_ICMP as libc::c_int, interface) {
            Ok(fd) => fd,
            Err(e) => {
                unsafe { libc::close(udp_fd) };
                return Err(e);
            }
        };

        // Install kernel-space cBPF filters so unrelated host UDP/ICMP traffic
        // is discarded inside the kernel before any copy to user space.
        attach_udp_bpf(udp_fd, data_port, &allowed);
        attach_icmp_bpf(icmp_fd, icmp_id, &allowed);

        let auth = PacketAuth::new(&key);

        // UDP receive thread
        {
            let tx2      = tx.clone();
            let allowed2 = allowed.clone();
            let auth2    = auth.clone();
            std::thread::Builder::new()
                .name("raw-recv-udp".into())
                .spawn(move || {
                    udp_recv_loop(udp_fd, data_port, &allowed2, &auth2, tx2);
                    unsafe { libc::close(udp_fd) };
                })
                .context("spawn udp recv thread")?;
        }

        // ICMP receive thread
        {
            let tx2      = tx;
            let allowed2 = allowed;
            std::thread::Builder::new()
                .name("raw-recv-icmp".into())
                .spawn(move || {
                    icmp_recv_loop(icmp_fd, icmp_id, &allowed2, &auth, tx2);
                    unsafe { libc::close(icmp_fd) };
                })
                .context("spawn icmp recv thread")?;
        }

        Ok(Self { rx })
    }

    /// Await the next validated incoming packet.
    #[inline]
    pub async fn recv(&mut self) -> Option<InPacket> {
        self.rx.recv().await
    }
}

// ── Socket creation & kernel tuning helpers ──────────────────────────────────

fn create_raw_send_socket(interface: &str) -> Result<RawFd> {
    let fd = unsafe { libc::socket(libc::AF_INET, libc::SOCK_RAW, libc::IPPROTO_RAW) };
    if fd < 0 {
        return Err(std::io::Error::last_os_error())
            .context("socket(AF_INET, SOCK_RAW, IPPROTO_RAW) failed – CAP_NET_RAW required");
    }
    // Tell the kernel we are supplying the IP header ourselves.
    let one: libc::c_int = 1;
    let rc = unsafe {
        libc::setsockopt(
            fd,
            libc::IPPROTO_IP,
            libc::IP_HDRINCL,
            &one as *const _ as *const libc::c_void,
            std::mem::size_of_val(&one) as libc::socklen_t,
        )
    };
    if rc != 0 {
        let err = std::io::Error::last_os_error();
        unsafe { libc::close(fd) };
        return Err(err).context("setsockopt(IP_HDRINCL) failed");
    }
    if let Err(e) = bind_to_device(fd, interface) {
        unsafe { libc::close(fd) };
        return Err(e);
    }
    let granted = tune_socket_buf(fd, libc::SO_SNDBUF);
    if granted > 0 {
        RAW_STATS.sndbuf_bytes.store(granted as u64, Relaxed);
        log::info!("raw send socket SO_SNDBUF={} bytes", granted);
    }
    Ok(fd)
}

fn create_raw_recv_socket(proto: libc::c_int, interface: &str) -> Result<RawFd> {
    let fd = unsafe { libc::socket(libc::AF_INET, libc::SOCK_RAW, proto) };
    if fd < 0 {
        return Err(std::io::Error::last_os_error())
            .context("socket(AF_INET, SOCK_RAW, …) failed – CAP_NET_RAW required");
    }
    if let Err(e) = bind_to_device(fd, interface) {
        unsafe { libc::close(fd) };
        return Err(e);
    }
    let granted = tune_socket_buf(fd, libc::SO_RCVBUF);
    if granted > 0 {
        RAW_STATS.rcvbuf_bytes.store(granted as u64, Relaxed);
        log::info!("raw recv socket (proto={}) SO_RCVBUF={} bytes", proto, granted);
    }
    enable_rxq_ovfl(fd);
    Ok(fd)
}

/// Request a large kernel socket buffer (stepping down gracefully if the
/// host's `net.core.{r,w}mem_max` is lower) and return the actual granted size.
fn tune_socket_buf(fd: RawFd, opt: libc::c_int) -> libc::c_int {
    for &sz in &BUF_TARGETS {
        let rc = unsafe {
            libc::setsockopt(
                fd,
                libc::SOL_SOCKET,
                opt,
                &sz as *const _ as *const libc::c_void,
                std::mem::size_of_val(&sz) as libc::socklen_t,
            )
        };
        if rc == 0 {
            break;
        }
    }
    let mut actual: libc::c_int = 0;
    let mut len = std::mem::size_of_val(&actual) as libc::socklen_t;
    let rc = unsafe {
        libc::getsockopt(
            fd,
            libc::SOL_SOCKET,
            opt,
            &mut actual as *mut _ as *mut libc::c_void,
            &mut len,
        )
    };
    if rc == 0 { actual } else { 0 }
}

#[cfg(target_os = "linux")]
fn enable_rxq_ovfl(fd: RawFd) {
    let one: libc::c_int = 1;
    unsafe {
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_RXQ_OVFL,
            &one as *const _ as *const libc::c_void,
            std::mem::size_of_val(&one) as libc::socklen_t,
        );
    }
}

#[cfg(not(target_os = "linux"))]
fn enable_rxq_ovfl(_fd: RawFd) {}

/// Bind a raw socket to a named network device (`SO_BINDTODEVICE` on Linux).
#[cfg(target_os = "linux")]
fn bind_to_device(fd: RawFd, interface: &str) -> Result<()> {
    if interface.is_empty() {
        return Ok(());
    }
    let rc = unsafe {
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_BINDTODEVICE,
            interface.as_ptr() as *const libc::c_void,
            interface.len() as libc::socklen_t,
        )
    };
    if rc != 0 {
        return Err(std::io::Error::last_os_error()).with_context(|| {
            format!(
                "SO_BINDTODEVICE to interface '{}' failed – check that the \
                 interface exists and the process has CAP_NET_RAW",
                interface
            )
        });
    }
    log::debug!("raw socket bound to interface '{}'", interface);
    Ok(())
}

#[cfg(not(target_os = "linux"))]
fn bind_to_device(_fd: RawFd, interface: &str) -> Result<()> {
    if !interface.is_empty() {
        log::warn!(
            "interface '{}' is configured but SO_BINDTODEVICE is only supported \
             on Linux; raw sockets are not bound to a device on this platform",
            interface
        );
    }
    Ok(())
}

// ── Kernel-space Classic BPF (cBPF) filters ──────────────────────────────────

/// Layout-identical to Linux `struct sock_filter`.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BpfInsn {
    pub code: u16,
    pub jt:   u8,
    pub jf:   u8,
    pub k:    u32,
}

const BPF_LD:   u16 = 0x00;
const BPF_LDX:  u16 = 0x01;
const BPF_JMP:  u16 = 0x05;
const BPF_RET:  u16 = 0x06;
const BPF_W:    u16 = 0x00;
const BPF_H:    u16 = 0x08;
const BPF_B:    u16 = 0x10;
const BPF_ABS:  u16 = 0x20;
const BPF_IND:  u16 = 0x40;
const BPF_MSH:  u16 = 0xa0;
const BPF_JEQ:  u16 = 0x10;
const BPF_K:    u16 = 0x00;
const BPF_ALU:  u16 = 0x04;
const BPF_AND:  u16 = 0x50;

const BPF_ACCEPT: u32 = 0x0004_0000;
const BPF_DROP:   u32 = 0;
/// Cap in-kernel src_ip checks so the filter always stays tiny (user space still
/// checks `allowed` unconditionally for defense-in-depth).
const MAX_BPF_IPS: usize = 16;

#[inline]
const fn insn(code: u16, jt: u8, jf: u8, k: u32) -> BpfInsn {
    BpfInsn { code, jt, jf, k }
}

/// Build a classic BPF program for an `AF_INET` `SOCK_RAW` `IPPROTO_UDP` socket.
///
/// The kernel passes packets starting at the IPv4 header (offset 0). The filter
/// verifies IPv4 version, UDP protocol, optional `allowed` source IP whitelist,
/// and UDP destination port (respecting variable `IHL` via `BPF_MSH`).
pub fn build_udp_bpf(data_port: u16, allowed: &[Ipv4Addr]) -> Vec<BpfInsn> {
    let mut prog = Vec::with_capacity(12 + allowed.len().min(MAX_BPF_IPS));
    // Verify IPv4 version == 4: (pkt[0] & 0xf0) == 0x40
    prog.push(insn(BPF_LD | BPF_B | BPF_ABS, 0, 0, 0));
    prog.push(insn(BPF_ALU | BPF_AND | BPF_K, 0, 0, 0xf0));
    let j_ver = prog.len();
    prog.push(insn(BPF_JMP | BPF_JEQ | BPF_K, 0, 0, 0x40));

    // Verify protocol == UDP (17)
    prog.push(insn(BPF_LD | BPF_B | BPF_ABS, 0, 0, 9));
    let j_proto = prog.len();
    prog.push(insn(BPF_JMP | BPF_JEQ | BPF_K, 0, 0, 17));

    // Optional source-IP filter in kernel
    let mut ip_ok_jumps = Vec::new();
    let mut j_ip_drop = None;
    if !allowed.is_empty() && allowed.len() <= MAX_BPF_IPS {
        prog.push(insn(BPF_LD | BPF_W | BPF_ABS, 0, 0, 12)); // IPv4 src_ip
        for (idx, &ip) in allowed.iter().enumerate() {
            let is_last = idx + 1 == allowed.len();
            if is_last {
                j_ip_drop = Some(prog.len());
                prog.push(insn(BPF_JMP | BPF_JEQ | BPF_K, 0, 0, u32::from(ip)));
            } else {
                ip_ok_jumps.push(prog.len());
                prog.push(insn(BPF_JMP | BPF_JEQ | BPF_K, 0, 0, u32::from(ip)));
            }
        }
    }

    let check_udp = prog.len();
    // X = 4 * (pkt[0] & 0x0f)  (IPv4 header length in bytes)
    prog.push(insn(BPF_LDX | BPF_B | BPF_MSH, 0, 0, 0));
    // A = UDP dst_port at [X + 2]
    prog.push(insn(BPF_LD | BPF_H | BPF_IND, 0, 0, 2));
    // If dst_port == data_port -> ACCEPT, else DROP
    prog.push(insn(BPF_JMP | BPF_JEQ | BPF_K, 0, 1, data_port as u32));
    prog.push(insn(BPF_RET | BPF_K, 0, 0, BPF_ACCEPT));
    let drop_idx = prog.len();
    prog.push(insn(BPF_RET | BPF_K, 0, 0, BPF_DROP));

    // Patch jump offsets
    prog[j_ver].jf = (drop_idx - j_ver - 1) as u8;
    prog[j_proto].jf = (drop_idx - j_proto - 1) as u8;
    for j in ip_ok_jumps {
        prog[j].jt = (check_udp - j - 1) as u8;
    }
    if let Some(j) = j_ip_drop {
        prog[j].jf = (drop_idx - j - 1) as u8;
    }
    prog
}

/// Build a classic BPF program for an `AF_INET` `SOCK_RAW` `IPPROTO_ICMP` socket.
///
/// Accepts only IPv4 ICMP Echo Request (8) or Echo Reply (0) packets matching
/// `icmp_id` (and `allowed` source IPs when `allowed.len() <= 16`).
pub fn build_icmp_bpf(icmp_id: u16, allowed: &[Ipv4Addr]) -> Vec<BpfInsn> {
    let mut prog = Vec::with_capacity(16 + allowed.len().min(MAX_BPF_IPS));
    // Verify IPv4 version == 4
    prog.push(insn(BPF_LD | BPF_B | BPF_ABS, 0, 0, 0));
    prog.push(insn(BPF_ALU | BPF_AND | BPF_K, 0, 0, 0xf0));
    let j_ver = prog.len();
    prog.push(insn(BPF_JMP | BPF_JEQ | BPF_K, 0, 0, 0x40));

    // Verify protocol == ICMP (1)
    prog.push(insn(BPF_LD | BPF_B | BPF_ABS, 0, 0, 9));
    let j_proto = prog.len();
    prog.push(insn(BPF_JMP | BPF_JEQ | BPF_K, 0, 0, 1));

    // Optional source-IP filter in kernel
    let mut ip_ok_jumps = Vec::new();
    let mut j_ip_drop = None;
    if !allowed.is_empty() && allowed.len() <= MAX_BPF_IPS {
        prog.push(insn(BPF_LD | BPF_W | BPF_ABS, 0, 0, 12));
        for (idx, &ip) in allowed.iter().enumerate() {
            let is_last = idx + 1 == allowed.len();
            if is_last {
                j_ip_drop = Some(prog.len());
                prog.push(insn(BPF_JMP | BPF_JEQ | BPF_K, 0, 0, u32::from(ip)));
            } else {
                ip_ok_jumps.push(prog.len());
                prog.push(insn(BPF_JMP | BPF_JEQ | BPF_K, 0, 0, u32::from(ip)));
            }
        }
    }

    let check_icmp = prog.len();
    // X = 4 * (pkt[0] & 0x0f)
    prog.push(insn(BPF_LDX | BPF_B | BPF_MSH, 0, 0, 0));
    // ICMP type at [X + 0]: must be 8 (Echo Request) or 0 (Echo Reply)
    prog.push(insn(BPF_LD | BPF_B | BPF_IND, 0, 0, 0));
    prog.push(insn(BPF_JMP | BPF_JEQ | BPF_K, 1, 0, 8)); // if == 8, skip next check
    let j_type0 = prog.len();
    prog.push(insn(BPF_JMP | BPF_JEQ | BPF_K, 0, 0, 0)); // if != 0 -> DROP
    // ICMP id at [X + 4]
    prog.push(insn(BPF_LD | BPF_H | BPF_IND, 0, 0, 4));
    prog.push(insn(BPF_JMP | BPF_JEQ | BPF_K, 0, 1, icmp_id as u32));
    prog.push(insn(BPF_RET | BPF_K, 0, 0, BPF_ACCEPT));
    let drop_idx = prog.len();
    prog.push(insn(BPF_RET | BPF_K, 0, 0, BPF_DROP));

    prog[j_ver].jf = (drop_idx - j_ver - 1) as u8;
    prog[j_proto].jf = (drop_idx - j_proto - 1) as u8;
    prog[j_type0].jf = (drop_idx - j_type0 - 1) as u8;
    for j in ip_ok_jumps {
        prog[j].jt = (check_icmp - j - 1) as u8;
    }
    if let Some(j) = j_ip_drop {
        prog[j].jf = (drop_idx - j - 1) as u8;
    }
    prog
}

#[cfg(target_os = "linux")]
fn attach_bpf(fd: RawFd, prog: &[BpfInsn], label: &str) {
    if prog.is_empty() || prog.len() > u16::MAX as usize {
        return;
    }
    #[repr(C)]
    struct SockFprog {
        len:    u16,
        filter: *const BpfInsn,
    }
    let fprog = SockFprog { len: prog.len() as u16, filter: prog.as_ptr() };
    let rc = unsafe {
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_ATTACH_FILTER,
            &fprog as *const _ as *const libc::c_void,
            std::mem::size_of::<SockFprog>() as libc::socklen_t,
        )
    };
    if rc == 0 {
        log::info!("attached {}-instruction kernel BPF filter to raw {} socket", prog.len(), label);
    } else {
        log::warn!("SO_ATTACH_FILTER ({}) failed: {} (falling back to user-space filter)", label, std::io::Error::last_os_error());
    }
}

#[cfg(not(target_os = "linux"))]
fn attach_bpf(_fd: RawFd, _prog: &[BpfInsn], _label: &str) {}

fn attach_udp_bpf(fd: RawFd, data_port: u16, allowed: &[Ipv4Addr]) {
    let prog = build_udp_bpf(data_port, allowed);
    attach_bpf(fd, &prog, "udp");
}

fn attach_icmp_bpf(fd: RawFd, icmp_id: u16, allowed: &[Ipv4Addr]) {
    let prog = build_icmp_bpf(icmp_id, allowed);
    attach_bpf(fd, &prog, "icmp");
}

// ── Packet transmission (zero-alloc scratch buffers + Linux sendmmsg) ────────

fn encode_out_into(buf: &mut [u8], ip_id: u16, out: &OutPacket) -> Option<(usize, Ipv4Addr)> {
    match out {
        OutPacket::Udp { src_ip, dst_ip, src_port, dst_port, payload } => {
            let n = build_udp_packet_into(buf, ip_id, *src_ip, *dst_ip, *src_port, *dst_port, payload)?;
            Some((n, *dst_ip))
        }
        OutPacket::Icmp { src_ip, dst_ip, id, seq, payload } => {
            let n = build_icmp_echo_into(buf, ip_id, *src_ip, *dst_ip, *id, *seq, payload, false)?;
            Some((n, *dst_ip))
        }
        OutPacket::IcmpReply { src_ip, dst_ip, id, seq, payload } => {
            let n = build_icmp_echo_into(buf, ip_id, *src_ip, *dst_ip, *id, *seq, payload, true)?;
            Some((n, *dst_ip))
        }
    }
}

#[cfg(target_os = "linux")]
fn raw_send_loop(fd: RawFd, mut rx: mpsc::Receiver<OutPacket>) {
    let mut bufs: Vec<[u8; TX_BUF_CAP]> = vec![[0u8; TX_BUF_CAP]; RAW_BATCH];
    let mut addrs: [libc::sockaddr_in; RAW_BATCH] = unsafe { std::mem::zeroed() };
    let mut iovs: [libc::iovec; RAW_BATCH] = unsafe { std::mem::zeroed() };
    let mut msgs: [libc::mmsghdr; RAW_BATCH] = unsafe { std::mem::zeroed() };
    let mut ip_id: u16 = rand::random();

    while let Some(first) = rx.blocking_recv() {
        let mut count = 0usize;
        let mut push = |out: OutPacket, count: &mut usize| {
            ip_id = ip_id.wrapping_add(1);
            let idx = *count;
            if let Some((len, dst)) = encode_out_into(&mut bufs[idx], ip_id, &out) {
                let addr = &mut addrs[idx];
                addr.sin_family = libc::AF_INET as libc::sa_family_t;
                addr.sin_port = 0;
                addr.sin_addr = libc::in_addr { s_addr: u32::from(dst).to_be() };
                iovs[idx] = libc::iovec {
                    iov_base: bufs[idx].as_mut_ptr() as *mut libc::c_void,
                    iov_len:  len,
                };
                msgs[idx].msg_hdr = unsafe { std::mem::zeroed() };
                msgs[idx].msg_hdr.msg_name = addr as *mut libc::sockaddr_in as *mut libc::c_void;
                msgs[idx].msg_hdr.msg_namelen = std::mem::size_of::<libc::sockaddr_in>() as libc::socklen_t;
                msgs[idx].msg_hdr.msg_iov = &mut iovs[idx];
                msgs[idx].msg_hdr.msg_iovlen = 1;
                msgs[idx].msg_len = 0;
                *count = idx + 1;
            } else {
                // Oversized packet fallback (> TX_BUF_CAP)
                let (raw, dst) = encode_out_alloc(&out, ip_id);
                if let Err(e) = raw_sendto(fd, &raw, dst) {
                    RAW_STATS.tx_errors.fetch_add(1, Relaxed);
                    log::warn!("raw-send error: {}", e);
                } else {
                    RAW_STATS.tx_pkts.fetch_add(1, Relaxed);
                    RAW_STATS.tx_batches.fetch_add(1, Relaxed);
                }
            }
        };

        push(first, &mut count);
        while count < RAW_BATCH {
            match rx.try_recv() {
                Ok(next) => push(next, &mut count),
                Err(_) => break,
            }
        }
        drop(push);
        if count == 0 {
            continue;
        }

        let mut sent = 0usize;
        while sent < count {
            let n = unsafe {
                libc::sendmmsg(
                    fd,
                    msgs[sent..].as_mut_ptr(),
                    (count - sent) as libc::c_uint,
                    0,
                )
            };
            if n < 0 {
                let err = std::io::Error::last_os_error();
                if err.kind() == std::io::ErrorKind::Interrupted {
                    continue;
                }
                RAW_STATS.tx_errors.fetch_add(1, Relaxed);
                log::warn!("raw-send sendmmsg error: {}", err);
                break;
            }
            let k = n as usize;
            if k == 0 {
                break;
            }
            sent += k;
            RAW_STATS.tx_pkts.fetch_add(k as u64, Relaxed);
            RAW_STATS.tx_batches.fetch_add(1, Relaxed);
        }
    }
}

#[cfg(not(target_os = "linux"))]
fn raw_send_loop(fd: RawFd, mut rx: mpsc::Receiver<OutPacket>) {
    let mut scratch = [0u8; TX_BUF_CAP];
    let mut ip_id: u16 = rand::random();
    while let Some(out) = rx.blocking_recv() {
        ip_id = ip_id.wrapping_add(1);
        let res = if let Some((len, dst)) = encode_out_into(&mut scratch, ip_id, &out) {
            raw_sendto(fd, &scratch[..len], dst)
        } else {
            let (raw, dst) = encode_out_alloc(&out, ip_id);
            raw_sendto(fd, &raw, dst)
        };
        match res {
            Ok(()) => {
                RAW_STATS.tx_pkts.fetch_add(1, Relaxed);
                RAW_STATS.tx_batches.fetch_add(1, Relaxed);
            }
            Err(e) => {
                RAW_STATS.tx_errors.fetch_add(1, Relaxed);
                log::warn!("raw-send error: {}", e);
            }
        }
    }
}

fn encode_out_alloc(out: &OutPacket, ip_id: u16) -> (Vec<u8>, Ipv4Addr) {
    match out {
        OutPacket::Udp { src_ip, dst_ip, src_port, dst_port, payload } => {
            let mut buf = vec![0u8; IP_HDR_LEN + UDP_HDR_LEN + payload.len()];
            build_udp_packet_into(&mut buf, ip_id, *src_ip, *dst_ip, *src_port, *dst_port, payload);
            (buf, *dst_ip)
        }
        OutPacket::Icmp { src_ip, dst_ip, id, seq, payload } => {
            let mut buf = vec![0u8; IP_HDR_LEN + ICMP_ECHO_HDR_LEN + payload.len()];
            build_icmp_echo_into(&mut buf, ip_id, *src_ip, *dst_ip, *id, *seq, payload, false);
            (buf, *dst_ip)
        }
        OutPacket::IcmpReply { src_ip, dst_ip, id, seq, payload } => {
            let mut buf = vec![0u8; IP_HDR_LEN + ICMP_ECHO_HDR_LEN + payload.len()];
            build_icmp_echo_into(&mut buf, ip_id, *src_ip, *dst_ip, *id, *seq, payload, true);
            (buf, *dst_ip)
        }
    }
}

fn raw_sendto(fd: RawFd, data: &[u8], dst: Ipv4Addr) -> Result<()> {
    let mut addr: libc::sockaddr_in = unsafe { std::mem::zeroed() };
    addr.sin_family = libc::AF_INET as libc::sa_family_t;
    addr.sin_port   = 0;
    addr.sin_addr   = libc::in_addr { s_addr: u32::from(dst).to_be() };

    let n = unsafe {
        libc::sendto(
            fd,
            data.as_ptr() as *const libc::c_void,
            data.len(),
            0,
            &addr as *const libc::sockaddr_in as *const libc::sockaddr,
            std::mem::size_of::<libc::sockaddr_in>() as libc::socklen_t,
        )
    };
    if n < 0 {
        return Err(std::io::Error::last_os_error()).context("sendto failed");
    }
    Ok(())
}

// ── Packet reception loops (batched recvmmsg on Linux) ───────────────────────

#[inline]
fn process_udp_datagram(
    data:      &[u8],
    src_ip:    Ipv4Addr,
    data_port: u16,
    allowed:   &[Ipv4Addr],
    auth:      &PacketAuth,
    tx:        &mpsc::Sender<InPacket>,
) -> bool {
    if !is_allowed(src_ip, allowed) {
        return true;
    }
    if data.len() < IP_HDR_LEN {
        return true;
    }
    let ihl = ((data[0] & 0x0f) as usize) * 4;
    if ihl < IP_HDR_LEN || data.len() < ihl + UDP_HDR_LEN {
        return true;
    }
    let udp_data = &data[ihl..];
    let dst_port = u16::from_be_bytes([udp_data[2], udp_data[3]]);
    if dst_port != data_port {
        return true;
    }
    let payload = Bytes::copy_from_slice(&udp_data[UDP_HDR_LEN..]);
    match ShadowPacket::decode_authenticated_with(payload, auth) {
        Ok(pkt) => {
            RAW_STATS.rx_pkts.fetch_add(1, Relaxed);
            tx.blocking_send(InPacket { src_ip, pkt }).is_ok()
        }
        Err(e) => {
            RAW_STATS.rx_auth_fail.fetch_add(1, Relaxed);
            log::trace!("udp decode: {}", e);
            true
        }
    }
}

#[inline]
fn process_icmp_datagram(
    data:    &[u8],
    src_ip:  Ipv4Addr,
    icmp_id: u16,
    allowed: &[Ipv4Addr],
    auth:    &PacketAuth,
    tx:      &mpsc::Sender<InPacket>,
) -> bool {
    if !is_allowed(src_ip, allowed) {
        return true;
    }
    if data.len() < IP_HDR_LEN {
        return true;
    }
    let ihl = ((data[0] & 0x0f) as usize) * 4;
    if ihl < IP_HDR_LEN || data.len() < ihl + ICMP_ECHO_HDR_LEN {
        return true;
    }
    let icmp_data = &data[ihl..];
    let icmp_type = icmp_data[0];
    if icmp_type != 8 && icmp_type != 0 {
        return true;
    }
    let id = u16::from_be_bytes([icmp_data[4], icmp_data[5]]);
    if id != icmp_id {
        return true;
    }
    let payload = Bytes::copy_from_slice(&icmp_data[ICMP_ECHO_HDR_LEN..]);
    match ShadowPacket::decode_authenticated_with(payload, auth) {
        Ok(pkt) => {
            RAW_STATS.rx_pkts.fetch_add(1, Relaxed);
            tx.blocking_send(InPacket { src_ip, pkt }).is_ok()
        }
        Err(e) => {
            RAW_STATS.rx_auth_fail.fetch_add(1, Relaxed);
            log::trace!("icmp decode: {}", e);
            true
        }
    }
}

#[cfg(target_os = "linux")]
fn recv_loop_batched<F>(fd: RawFd, kind: &str, mut on_pkt: F)
where
    F: FnMut(&[u8], Ipv4Addr) -> bool,
{
    let mut bufs: Vec<[u8; RX_BUF_CAP]> = vec![[0u8; RX_BUF_CAP]; RAW_BATCH];
    let mut addrs: [libc::sockaddr_in; RAW_BATCH] = unsafe { std::mem::zeroed() };
    let mut iovs: [libc::iovec; RAW_BATCH] = unsafe { std::mem::zeroed() };
    let mut cbufs: [[u8; 64]; RAW_BATCH] = [[0u8; 64]; RAW_BATCH];
    let mut msgs: [libc::mmsghdr; RAW_BATCH] = unsafe { std::mem::zeroed() };
    let mut last_ovfl: u32 = 0;

    loop {
        for i in 0..RAW_BATCH {
            iovs[i] = libc::iovec {
                iov_base: bufs[i].as_mut_ptr() as *mut libc::c_void,
                iov_len:  RX_BUF_CAP,
            };
            msgs[i].msg_hdr = unsafe { std::mem::zeroed() };
            msgs[i].msg_hdr.msg_name = &mut addrs[i] as *mut libc::sockaddr_in as *mut libc::c_void;
            msgs[i].msg_hdr.msg_namelen = std::mem::size_of::<libc::sockaddr_in>() as libc::socklen_t;
            msgs[i].msg_hdr.msg_iov = &mut iovs[i];
            msgs[i].msg_hdr.msg_iovlen = 1;
            msgs[i].msg_hdr.msg_control = cbufs[i].as_mut_ptr() as *mut libc::c_void;
            msgs[i].msg_hdr.msg_controllen = cbufs[i].len();
            msgs[i].msg_len = 0;
        }

        let n = unsafe {
            libc::recvmmsg(
                fd,
                msgs.as_mut_ptr(),
                RAW_BATCH as libc::c_uint,
                libc::MSG_WAITFORONE,
                std::ptr::null_mut(),
            )
        };
        if n < 0 {
            let err = anyhow::Error::from(std::io::Error::last_os_error()).context("recvmmsg failed");
            recv_error(kind, &err);
            continue;
        }
        let k = n as usize;
        if k == 0 {
            continue;
        }
        RAW_STATS.rx_batches.fetch_add(1, Relaxed);

        for i in 0..k {
            // Inspect SO_RXQ_OVFL cmsg to track exact kernel buffer drops.
            unsafe {
                let mut cmsg = libc::CMSG_FIRSTHDR(&msgs[i].msg_hdr);
                while !cmsg.is_null() {
                    if (*cmsg).cmsg_level == libc::SOL_SOCKET && (*cmsg).cmsg_type == libc::SO_RXQ_OVFL {
                        let mut ovfl: u32 = 0;
                        std::ptr::copy_nonoverlapping(
                            libc::CMSG_DATA(cmsg),
                            &mut ovfl as *mut u32 as *mut u8,
                            std::mem::size_of::<u32>(),
                        );
                        let delta = ovfl.wrapping_sub(last_ovfl);
                        if delta > 0 {
                            last_ovfl = ovfl;
                            RAW_STATS.rx_kernel_ovfl.fetch_add(delta as u64, Relaxed);
                        }
                    }
                    cmsg = libc::CMSG_NXTHDR(&msgs[i].msg_hdr, cmsg);
                }
            }

            let len = (msgs[i].msg_len as usize).min(RX_BUF_CAP);
            let src_ip = Ipv4Addr::from(u32::from_be(addrs[i].sin_addr.s_addr));
            if !on_pkt(&bufs[i][..len], src_ip) {
                return; // receiver dropped: exit thread cleanly
            }
        }
    }
}

#[cfg(target_os = "linux")]
fn udp_recv_loop(
    fd:        RawFd,
    data_port: u16,
    allowed:   &[Ipv4Addr],
    auth:      &PacketAuth,
    tx:        mpsc::Sender<InPacket>,
) {
    recv_loop_batched(fd, "udp", |data, src_ip| {
        process_udp_datagram(data, src_ip, data_port, allowed, auth, &tx)
    });
}

#[cfg(target_os = "linux")]
fn icmp_recv_loop(
    fd:      RawFd,
    icmp_id: u16,
    allowed: &[Ipv4Addr],
    auth:    &PacketAuth,
    tx:      mpsc::Sender<InPacket>,
) {
    recv_loop_batched(fd, "icmp", |data, src_ip| {
        process_icmp_datagram(data, src_ip, icmp_id, allowed, auth, &tx)
    });
}

#[cfg(not(target_os = "linux"))]
fn udp_recv_loop(
    fd:        RawFd,
    data_port: u16,
    allowed:   &[Ipv4Addr],
    auth:      &PacketAuth,
    tx:        mpsc::Sender<InPacket>,
) {
    let mut buf = vec![0u8; 65535];
    loop {
        let (n, src_ip) = match raw_recvfrom(fd, &mut buf) {
            Ok(v)  => v,
            Err(e) => { recv_error("udp", &e); continue; }
        };
        RAW_STATS.rx_batches.fetch_add(1, Relaxed);
        if !process_udp_datagram(&buf[..n], src_ip, data_port, allowed, auth, &tx) {
            return;
        }
    }
}

#[cfg(not(target_os = "linux"))]
fn icmp_recv_loop(
    fd:      RawFd,
    icmp_id: u16,
    allowed: &[Ipv4Addr],
    auth:    &PacketAuth,
    tx:      mpsc::Sender<InPacket>,
) {
    let mut buf = vec![0u8; 65535];
    loop {
        let (n, src_ip) = match raw_recvfrom(fd, &mut buf) {
            Ok(v)  => v,
            Err(e) => { recv_error("icmp", &e); continue; }
        };
        RAW_STATS.rx_batches.fetch_add(1, Relaxed);
        if !process_icmp_datagram(&buf[..n], src_ip, icmp_id, allowed, auth, &tx) {
            return;
        }
    }
}

/// Handle a `recvfrom`/`recvmmsg` failure in a receive loop.
fn recv_error(kind: &str, e: &anyhow::Error) {
    let interrupted = e
        .downcast_ref::<std::io::Error>()
        .map_or(false, |io| io.kind() == std::io::ErrorKind::Interrupted);
    if interrupted {
        return;
    }
    log::warn!("{} recv: {}", kind, e);
    std::thread::sleep(std::time::Duration::from_millis(200));
}

#[cfg(not(target_os = "linux"))]
fn raw_recvfrom(fd: RawFd, buf: &mut [u8]) -> Result<(usize, Ipv4Addr)> {
    let mut addr: libc::sockaddr_in = unsafe { std::mem::zeroed() };
    let mut addrlen = std::mem::size_of::<libc::sockaddr_in>() as libc::socklen_t;
    let n = unsafe {
        libc::recvfrom(
            fd,
            buf.as_mut_ptr() as *mut libc::c_void,
            buf.len(),
            0,
            &mut addr as *mut libc::sockaddr_in as *mut libc::sockaddr,
            &mut addrlen,
        )
    };
    if n < 0 {
        return Err(std::io::Error::last_os_error()).context("recvfrom failed");
    }
    let ip = Ipv4Addr::from(u32::from_be(addr.sin_addr.s_addr));
    Ok((n as usize, ip))
}

#[inline]
fn is_allowed(ip: Ipv4Addr, allowed: &[Ipv4Addr]) -> bool {
    allowed.contains(&ip)
}

// ── Fast RFC 1071 ones-complement checksums & zero-alloc packet builders ─────

#[inline]
fn csum_add_bytes(mut sum: u64, data: &[u8]) -> u64 {
    // Accumulate 64-bit native-endian words using 1's-complement end-around
    // carry invariance: summing 16-bit big-endian words equals summing 64-bit
    // words folded to 16 bits and byte-swapped once on little-endian CPUs.
    let mut acc: u128 = 0;
    let mut chunks = data.chunks_exact(32);
    for c in &mut chunks {
        acc += u64::from_ne_bytes(c[0..8].try_into().unwrap()) as u128;
        acc += u64::from_ne_bytes(c[8..16].try_into().unwrap()) as u128;
        acc += u64::from_ne_bytes(c[16..24].try_into().unwrap()) as u128;
        acc += u64::from_ne_bytes(c[24..32].try_into().unwrap()) as u128;
    }
    let mut rem8 = chunks.remainder().chunks_exact(8);
    for c in &mut rem8 {
        acc += u64::from_ne_bytes(c.try_into().unwrap()) as u128;
    }
    // Fold u128 -> u16 in native endianness, then convert to host-value of BE words.
    let mut f = (acc as u64) + ((acc >> 64) as u64);
    f = (f & 0xffff_ffff) + (f >> 32);
    f = (f & 0xffff) + (f >> 16);
    f = (f & 0xffff) + (f >> 16);
    #[cfg(target_endian = "little")]
    {
        sum += (f as u16).swap_bytes() as u64;
    }
    #[cfg(target_endian = "big")]
    {
        sum += f as u64;
    }
    let mut pairs = rem8.remainder().chunks_exact(2);
    for p in &mut pairs {
        sum += u16::from_be_bytes([p[0], p[1]]) as u64;
    }
    if let Some(&last) = pairs.remainder().first() {
        sum += (last as u64) << 8;
    }
    sum
}

#[inline]
fn csum_finish(mut sum: u64) -> u16 {
    while (sum >> 16) != 0 {
        sum = (sum & 0xffff) + (sum >> 16);
    }
    !(sum as u16)
}

#[inline]
fn ipv4_header_checksum(hdr: &[u8; 20]) -> u16 {
    let mut sum = 0u64;
    let mut i = 0;
    while i < 20 {
        sum += u16::from_be_bytes([hdr[i], hdr[i + 1]]) as u64;
        i += 2;
    }
    csum_finish(sum)
}

#[inline]
fn fill_ipv4_header_fast(
    buf:      &mut [u8],
    ip_id:    u16,
    src_ip:   Ipv4Addr,
    dst_ip:   Ipv4Addr,
    protocol: u8,
    ip_total: u16,
) {
    let src = src_ip.octets();
    let dst = dst_ip.octets();
    let tot = ip_total.to_be_bytes();
    let id  = ip_id.to_be_bytes();
    let hdr: &mut [u8; 20] = (&mut buf[..20]).try_into().unwrap();
    hdr[0] = 0x45; // IPv4, IHL = 5 (20 bytes)
    hdr[1] = 0x00; // DSCP/ECN = 0
    hdr[2] = tot[0];
    hdr[3] = tot[1];
    hdr[4] = id[0];
    hdr[5] = id[1];
    hdr[6] = 0x40; // Don't Fragment
    hdr[7] = 0x00;
    hdr[8] = SPOOF_TTL;
    hdr[9] = protocol;
    hdr[10] = 0x00;
    hdr[11] = 0x00;
    hdr[12..16].copy_from_slice(&src);
    hdr[16..20].copy_from_slice(&dst);
    let cksum = ipv4_header_checksum(hdr).to_be_bytes();
    hdr[10] = cksum[0];
    hdr[11] = cksum[1];
}

/// Build a spoofed IPv4/UDP packet directly into `buf` (zero heap allocations).
/// Returns total written bytes, or `None` if `buf` is too small or packet > 65535 B.
#[inline]
pub fn build_udp_packet_into(
    buf:      &mut [u8],
    ip_id:    u16,
    src_ip:   Ipv4Addr,
    dst_ip:   Ipv4Addr,
    src_port: u16,
    dst_port: u16,
    payload:  &[u8],
) -> Option<usize> {
    let udp_total = UDP_HDR_LEN + payload.len();
    let ip_total  = IP_HDR_LEN + udp_total;
    if ip_total > buf.len() || ip_total > u16::MAX as usize {
        return None;
    }

    // UDP header at offset 20
    let udp = &mut buf[IP_HDR_LEN..ip_total];
    udp[0..2].copy_from_slice(&src_port.to_be_bytes());
    udp[2..4].copy_from_slice(&dst_port.to_be_bytes());
    udp[4..6].copy_from_slice(&(udp_total as u16).to_be_bytes());
    udp[6] = 0;
    udp[7] = 0;
    udp[UDP_HDR_LEN..].copy_from_slice(payload);

    // UDP IPv4 pseudo-header + UDP header + payload checksum
    let s = src_ip.octets();
    let d = dst_ip.octets();
    let mut sum: u64 =
        u16::from_be_bytes([s[0], s[1]]) as u64 +
        u16::from_be_bytes([s[2], s[3]]) as u64 +
        u16::from_be_bytes([d[0], d[1]]) as u64 +
        u16::from_be_bytes([d[2], d[3]]) as u64 +
        17u64 + // IPPROTO_UDP
        udp_total as u64;
    sum = csum_add_bytes(sum, udp);
    let mut cksum = csum_finish(sum);
    if cksum == 0 {
        cksum = 0xffff; // RFC 768: transmitted zero checksum becomes 0xFFFF
    }
    udp[6..8].copy_from_slice(&cksum.to_be_bytes());

    fill_ipv4_header_fast(buf, ip_id, src_ip, dst_ip, 17, ip_total as u16);
    Some(ip_total)
}

/// Build a spoofed IPv4/ICMP Echo Request or Reply directly into `buf`.
#[inline]
pub fn build_icmp_echo_into(
    buf:     &mut [u8],
    ip_id:   u16,
    src_ip:  Ipv4Addr,
    dst_ip:  Ipv4Addr,
    id:      u16,
    seq:     u16,
    payload: &[u8],
    reply:   bool,
) -> Option<usize> {
    let icmp_total = ICMP_ECHO_HDR_LEN + payload.len();
    let ip_total   = IP_HDR_LEN + icmp_total;
    if ip_total > buf.len() || ip_total > u16::MAX as usize {
        return None;
    }

    let icmp = &mut buf[IP_HDR_LEN..ip_total];
    icmp[0] = if reply { 0 } else { 8 }; // EchoReply(0) or EchoRequest(8)
    icmp[1] = 0;                         // code 0
    icmp[2] = 0;
    icmp[3] = 0;
    icmp[4..6].copy_from_slice(&id.to_be_bytes());
    icmp[6..8].copy_from_slice(&seq.to_be_bytes());
    icmp[ICMP_ECHO_HDR_LEN..].copy_from_slice(payload);

    let cksum = csum_finish(csum_add_bytes(0, icmp));
    icmp[2..4].copy_from_slice(&cksum.to_be_bytes());

    fill_ipv4_header_fast(buf, ip_id, src_ip, dst_ip, 1, ip_total as u16);
    Some(ip_total)
}

/// Build a spoofed IPv4/UDP packet (allocating helper kept for callers/tests).
pub fn build_udp_packet(
    src_ip:   Ipv4Addr,
    dst_ip:   Ipv4Addr,
    src_port: u16,
    dst_port: u16,
    payload:  &[u8],
) -> Vec<u8> {
    let ip_total = IP_HDR_LEN + UDP_HDR_LEN + payload.len();
    let mut buf = vec![0u8; ip_total];
    build_udp_packet_into(&mut buf, next_ip_id(), src_ip, dst_ip, src_port, dst_port, payload)
        .expect("UDP packet fits buffer");
    buf
}

/// Build a spoofed IPv4/ICMP echo request (or reply) packet.
pub fn build_icmp_echo(
    src_ip:  Ipv4Addr,
    dst_ip:  Ipv4Addr,
    id:      u16,
    seq:     u16,
    payload: &[u8],
    reply:   bool,
) -> Vec<u8> {
    let ip_total = IP_HDR_LEN + ICMP_ECHO_HDR_LEN + payload.len();
    let mut buf = vec![0u8; ip_total];
    build_icmp_echo_into(&mut buf, next_ip_id(), src_ip, dst_ip, id, seq, payload, reply)
        .expect("ICMP packet fits buffer");
    buf
}

#[inline]
fn next_ip_id() -> u16 {
    thread_local! {
        static ID: std::cell::Cell<u16> = std::cell::Cell::new(rand::random());
    }
    ID.with(|c| {
        let v = c.get().wrapping_add(1);
        c.set(v);
        v
    })
}

// ── Unit tests (checksum equivalence + classic BPF bytecode VM verification) ─

#[cfg(test)]
mod tests {
    use super::*;
    use pnet_packet::icmp::IcmpPacket;
    use pnet_packet::ipv4::Ipv4Packet;
    use pnet_packet::udp::UdpPacket;

    /// Minimal classic BPF interpreter verifying our kernel filter programs
    /// work identically on both Linux and non-Linux dev hosts.
    fn eval_cbpf(prog: &[BpfInsn], pkt: &[u8]) -> u32 {
        let mut pc = 0usize;
        let mut a = 0u32;
        let mut x = 0u32;
        while pc < prog.len() {
            let ins = prog[pc];
            match ins.code {
                c if c == BPF_LD | BPF_B | BPF_ABS => {
                    let off = ins.k as usize;
                    if off >= pkt.len() { return 0; }
                    a = pkt[off] as u32;
                }
                c if c == BPF_LD | BPF_W | BPF_ABS => {
                    let off = ins.k as usize;
                    if off + 4 > pkt.len() { return 0; }
                    a = u32::from_be_bytes([pkt[off], pkt[off + 1], pkt[off + 2], pkt[off + 3]]);
                }
                c if c == BPF_LDX | BPF_B | BPF_MSH => {
                    let off = ins.k as usize;
                    if off >= pkt.len() { return 0; }
                    x = ((pkt[off] & 0x0f) as u32) * 4;
                }
                c if c == BPF_LD | BPF_B | BPF_IND => {
                    let off = (x + ins.k) as usize;
                    if off >= pkt.len() { return 0; }
                    a = pkt[off] as u32;
                }
                c if c == BPF_LD | BPF_H | BPF_IND => {
                    let off = (x + ins.k) as usize;
                    if off + 2 > pkt.len() { return 0; }
                    a = u16::from_be_bytes([pkt[off], pkt[off + 1]]) as u32;
                }
                c if c == BPF_ALU | BPF_AND | BPF_K => {
                    a &= ins.k;
                }
                c if c == BPF_JMP | BPF_JEQ | BPF_K => {
                    pc += 1 + if a == ins.k { ins.jt as usize } else { ins.jf as usize };
                    continue;
                }
                c if c == BPF_RET | BPF_K => {
                    return ins.k;
                }
                other => panic!("unsupported BPF opcode 0x{:x}", other),
            }
            pc += 1;
        }
        0
    }

    #[test]
    fn fast_udp_and_icmp_checksums_match_pnet_exact() {
        let src = Ipv4Addr::new(8, 8, 8, 1);
        let dst = Ipv4Addr::new(198, 51, 100, 7);
        for len in [0usize, 1, 2, 7, 13, 36, 127, 1380, 1416] {
            let payload: Vec<u8> = (0..len).map(|i| ((i * 73 + 19) & 0xff) as u8).collect();
            let raw_udp = build_udp_packet(src, dst, 44123, 44123, &payload);
            let ip = Ipv4Packet::new(&raw_udp).unwrap();
            assert_eq!(ip.get_checksum(), pnet_packet::ipv4::checksum(&ip), "IPv4 cksum len={len}");
            let udp = UdpPacket::new(&raw_udp[20..]).unwrap();
            let expected_udp = pnet_packet::udp::ipv4_checksum(&udp, &src, &dst);
            assert_eq!(udp.get_checksum(), expected_udp, "UDP cksum len={len}");

            for reply in [false, true] {
                let raw_icmp = build_icmp_echo(src, dst, 4242, 99, &payload, reply);
                let ip_i = Ipv4Packet::new(&raw_icmp).unwrap();
                assert_eq!(ip_i.get_checksum(), pnet_packet::ipv4::checksum(&ip_i), "ICMP IPv4 cksum len={len}");
                let icmp = IcmpPacket::new(&raw_icmp[20..]).unwrap();
                assert_eq!(icmp.get_checksum(), pnet_packet::icmp::checksum(&icmp), "ICMP cksum len={len}");
            }
        }
    }

    #[test]
    fn udp_bpf_filters_port_source_and_handles_ip_options() {
        let allowed = [Ipv4Addr::new(8, 8, 8, 1), Ipv4Addr::new(203, 0, 113, 2)];
        let prog = build_udp_bpf(44123, &allowed);
        let dst = Ipv4Addr::new(10, 0, 0, 2);

        let good1 = build_udp_packet(allowed[0], dst, 44123, 44123, b"hello");
        assert!(eval_cbpf(&prog, &good1) > 0);
        let good2 = build_udp_packet(allowed[1], dst, 55555, 44123, b"hello");
        assert!(eval_cbpf(&prog, &good2) > 0);

        let bad_port = build_udp_packet(allowed[0], dst, 44123, 53, b"dns");
        assert_eq!(eval_cbpf(&prog, &bad_port), 0);

        let bad_src = build_udp_packet(Ipv4Addr::new(1, 2, 3, 4), dst, 44123, 44123, b"spoof");
        assert_eq!(eval_cbpf(&prog, &bad_src), 0);

        // IPv4 packet with 4-byte IP option (IHL=6 -> 24 bytes)
        let mut opt_pkt = Vec::with_capacity(good1.len() + 4);
        opt_pkt.extend_from_slice(&good1[..20]);
        opt_pkt[0] = 0x46; // IHL = 6
        opt_pkt.extend_from_slice(&[1, 1, 1, 1]); // 4 NOP options
        opt_pkt.extend_from_slice(&good1[20..]);
        assert!(eval_cbpf(&prog, &opt_pkt) > 0, "BPF must honor variable IHL");

        // Truncated packet
        assert_eq!(eval_cbpf(&prog, &good1[..10]), 0);
    }

    #[test]
    fn icmp_bpf_filters_type_id_and_source() {
        let allowed = [Ipv4Addr::new(8, 8, 8, 2)];
        let prog = build_icmp_bpf(4242, &allowed);
        let dst = Ipv4Addr::new(10, 0, 0, 1);

        let req = build_icmp_echo(allowed[0], dst, 4242, 1, b"ctl", false);
        assert!(eval_cbpf(&prog, &req) > 0);

        let rep = build_icmp_echo(allowed[0], dst, 4242, 1, b"ctl", true);
        assert!(eval_cbpf(&prog, &rep) > 0);

        let bad_id = build_icmp_echo(allowed[0], dst, 9999, 1, b"ctl", false);
        assert_eq!(eval_cbpf(&prog, &bad_id), 0);

        let mut bad_type = req.clone();
        bad_type[20] = 3; // Destination Unreachable
        assert_eq!(eval_cbpf(&prog, &bad_type), 0);

        let bad_src = build_icmp_echo(Ipv4Addr::new(9, 9, 9, 9), dst, 4242, 1, b"ctl", false);
        assert_eq!(eval_cbpf(&prog, &bad_src), 0);
    }
}
