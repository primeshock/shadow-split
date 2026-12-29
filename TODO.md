# Shadow Split - backlog

Order is a proposal; core (`core/`) changes always need a go-ahead first.

## Next
- [x] **Uplink card: proxy usage (done in 1.0.5).** Show how much quota the proxy has used (bytes through the proxy: this session and a running total that survives restarts, plus per-day), next to "Proxy share of download". Data: `uplink_bytes_proxy` (already in the stats side file); the total needs a small file under `/etc/shadow-split`. Note in the UI that TCP/proxy overhead is not counted.
- [x] **Low-RAM & cancellable panel updates.** Check `MemAvailable` (not just `MemTotal`) before `cargo build`: under 1536 MB free RAM set `CARGO_BUILD_JOBS=1`, `CARGO_PROFILE_RELEASE_LTO=off`, and `CARGO_PROFILE_RELEASE_CODEGEN_UNITS=4` to prevent swap thrashing; add a 30 min timeout on `cargo build`; add a **Stop / Cancel update** button (`POST /api/update/cancel`) in Settings > Update so a stuck build never locks the panel.
- [x] **Peer sync token visibility & copy UX (done in 1.2.2).** Added `token_reused` flag in `POST /api/peers/pair`, `POST /api/peers/token` to reveal/copy any paired peer's shared token, inline visible **Generate** + **Copy** controls next to the token input in `pairDialog`, one-click **Copy** in `tokenModal`, and a **Show token** button on every paired peer card; also added ICMP/udp2raw firewall detection to Diagnose and 2-tick debounce on monitor SOCKS5-listen alerts.
- [ ] **Peer sync abroad -> Iran.** Find why the push from the abroad panel does not apply (stale peer URL after replacing a server? token? reachability). Make sync outbound-only (the Iran panel pulls), and show reachability per direction with the reason.
- [ ] **Doctor / preflight.** One button: spoofed UDP + ICMP arrival both ways, open ports, rp_filter, proxy, uplink; plain-language result and a suggested UDP port when the current one is blocked.
- [ ] **Proxy-aware install/update** (git, rustup, cargo, apt, panel Update) and an offline bundle (source + vendored crates) for restricted servers.
- [ ] **UI cleanup.** Basic/Advanced tunnel form, one "is it working?" status on the first page, merge Health + Diagnose, plain-language messages.

## Later
- [ ] Quota meter with Telegram alert when the uplink drops or the proxy quota nears a limit.
- [ ] 2FA, audit log, confirm before risky changes (sysctl), TLS on 443 by default.
- [ ] Split `install.sh` into modules built into one file.
- [ ] Optional AEAD for the uplink stream (needs a new crate: ask first).
- [ ] ICMP echo reply for server control packets in split mode (wire change: ask first).
