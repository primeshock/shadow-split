<p align="center"><picture><source media="(prefers-color-scheme: dark)" srcset="assets/logo.png"><img src="assets/logo-dark.png" width="96" alt="Shadow Split"></picture></p>

# Shadow Split (fork of Shadow Spoof) <!-- upstream-compat -->

A Shadow Split tunnel node — the Rust tunnel core, a one-shot installer, a
`shadowsplit` CLI, and a bilingual (EN/FA) web panel with a built-in **tunnel
doctor** — bundled so it builds and runs from this one repository.

> Linux + systemd server, root required. The tunnel uses raw sockets
> (`CAP_NET_RAW`) and authenticates every packet with a shared key.

## What's inside

| Path | What it is |
|---|---|
| `install.sh` | installer + runtime layer (builds the core, writes config/units, installs `shadowsplit` and the web panel) |
| `core/` | the Rust tunnel core (client/server binaries) — built automatically |
| `bridge/` | integrated VPN-to-SOCKS5 bridge manager (WireGuard & OpenVPN in isolated Linux netns) |
| `socksd/` | Go SOCKS5 + namespace-DNS proxy daemon (`shadow-split-socksd`, stdlib-only) |
| `PANEL.md` | full documentation (English) for the web panel, `shadowsplit`, config fields, API, and troubleshooting |
| `PANEL-FA.md` | **راهنمای جامع و تصویری فارسی پنل** (مناسب مبتدی تا حرفه‌ای، همراه با اسکرین‌شات و مقایسه Direct / Proxy / Bridge / Load Balancer) |

## Highlights

- **Spoofing tunnel core** (Rust): raw-socket UDP/ICMP transport with source-IP spoofing, ARQ and
  congestion control, per-packet HMAC authentication, plus a plain `tcp` transport.
- **Noise resilience knobs** (all off by default): `reorder_tolerance_ms`, `loss_decrease_pct`,
  `max_retries`, `rto_min_ms`; a per-tunnel **smart agent** can tune them live and roll back.
- **Bilingual web panel** (EN / FA, RTL): per-tunnel pages, history and incidents, events, logs,
  tunnel doctor, MTU verify, speed test, diagnostics, quick actions (`Ctrl+K`), installable as an app.
- **Two panels, one link**: setup link → same tunnel on the other side, paired and synced
  (config, agent settings, labels).
- **Telegram bot**: menus, alerts, traffic report, daily backup, speed test.
- **Backups**: manual download, export / import with a diff preview, optional daily copy to Telegram.

## Install

**One-liner** (fetches and runs the installer, which pulls this repo's core and builds it):

```bash
curl -fsSL https://raw.githubusercontent.com/primeshock/shadow-split/master/install.sh | sudo bash
```

**Or clone first** (recommended if you want to read the script, or to build fully offline from the bundled `core/`):

```bash
git clone https://github.com/primeshock/shadow-split.git
cd shadow-split
sudo ./install.sh
```

Both are interactive — pick the role (**client** or **server**) and follow the
prompts (the piped form reads your answers from the terminal). When cloned, the
installer builds from the bundled `core/` with no extra network fetch.

For an unattended install:

```bash
curl -fsSL https://raw.githubusercontent.com/primeshock/shadow-split/master/install.sh \
  | sudo SHADOW_NONINTERACTIVE=1 SHADOW_ROLE=server SHADOW_REAL_IP=203.0.113.1 bash
```

> It runs as root and installs a Rust toolchain + packages on first run. Review
> [`install.sh`](install.sh) before piping it to `sudo bash` if you prefer.

When it finishes it prints the pre-shared key, a `shadowsplit://` setup link for
the other side, and the web-panel URL + password.

## Use it

**`shadowsplit`** — one command opens an interactive menu for everything:
manage tunnels (list/active state, per-field config edit, start/stop/restart/
delete), open the web panel, **update**, **backup**, health, logs, the
**Diagnose** tunnel-doctor, and panel settings (password/watchdog/bind/port/TLS).

```bash
sudo shadowsplit
```

Or drive it directly with `shadowsplit`:

```bash
shadowsplit status          # services, config (key redacted)
shadowsplit check           # validate the config against the binary
shadowsplit diagnose        # tunnel doctor (add --link <peer link> for a 2-sided check)
shadowsplit test            # end-to-end tunnel test
shadowsplit logs -f         # follow the logs
shadowsplit backup          # tar.gz of /etc/shadow-split (config + keys)
shadowsplit update          # rebuild + reinstall the latest, keeping your config
shadowsplit panel info      # print the panel URL
```

### Updating without losing your tunnels

`shadowsplit update` (or re-running the installer) **keeps `/etc/shadow-split`** —
your config, keys, panel password and extra tunnels are preserved; only the
binary, CLI and panel are rebuilt. It makes a backup first. To update by hand:

```bash
sudo shadowsplit update            # recommended
# or, equivalently, re-run the installer (answer "y" to "keep configuration")
curl -fsSL https://raw.githubusercontent.com/primeshock/shadow-split/master/install.sh | sudo bash
```

Reach the panel (loopback by default) over SSH:

```bash
ssh -L 7788:127.0.0.1:7788 root@<your-server>
# open http://127.0.0.1:7788
```

## Setting up both ends

1. Install on the **server**. Open its panel and copy the tunnel's link: **Tunnels → Setup link**.
   That link carries the settings, the key, the panel's address and a pairing code (valid 7 days).
   (The link the installer prints at the end carries the settings and key only, without pairing.)
2. Install on the **client**, open its panel and use **Tunnels → Setup wizard**. Paste the link, review
   the checklist and press **Create & pair**: the tunnel is created with the **same name**, both panels
   are paired for it and a client side runs the tunnel test. If the same tunnel already exists, it is
   only paired. Pasting the installer's link at the client's installer prompt also works, but then you
   pair the panels yourself (Settings → Peer Sync → *Pair with a setup link*).
3. If the tunnel doesn't come up, open **Diagnose**, paste the other side's link and run the doctor:
   it checks the whole path and names the exact setting that is wrong (ports, ICMP id, key,
   spoofed-IP pairing, `rp_filter`, interface…). A new tunnel shows **pending** (yellow) until the
   first connection has used it; *Link test* is the quickest check.

## The panel at a glance

| Page | What it is for |
|---|---|
| **Overview** | node health, network chart, every tunnel's state |
| **Tunnels** | one page per tunnel: charts, smart agent, edit, setup link, label / colour / note, scheduled restart, link test, setup wizard |
| **History** | 7 days of uptime, availability bar, latency, traffic, incidents with probable causes |
| **Events** | tunnel up/down, restarts, errors; filters and CSV export |
| **Logs** | live service journal per tunnel |
| **Health** | environment checklist |
| **Diagnose** | tunnel doctor, MTU test and *Apply & verify*, speed test, diagnostics download |
| **Settings** | general (backup, export / import, global restart), appearance, web panel (port / TLS), peer sync, Telegram bot, password, update |

Handy: `Ctrl+K` / `⌘K` opens quick actions, `?` lists the shortcuts, and the panel installs as an app
(PWA) when served over HTTPS. Telegram bot, smart agent, peer sync, backups and every option are
explained page by page in **[PANEL.md](PANEL.md)**.

## Transport modes

Each tunnel picks a `transport` (installer prompt, or the panel's Tunnels → Edit):

- **`spoof`** (default) — UDP data + ICMP control over raw sockets with a forged
  source IP (needs `CAP_NET_RAW`; Linux only). The original behaviour.
- **`tcp`** — an ordinary, **non-spoofed** kernel TCP connection between the two
  real IPs. No raw sockets or spoofing; use it for reliable server-to-server
  tunneling, or where raw/spoofed packets are filtered. The session is
  authenticated with the pre-shared key; `spoofed_ip`/`icmp_id`/`interface` are
  ignored. Both ends must use the same `transport`.

See **[PANEL.md](PANEL.md)** for the complete reference.

## Split mode (spoofed downlink + SOCKS5 uplink)

For ISPs that block *sending* forged packets but still let forged packets *arrive*.
Set `uplink_mode = "split"` on the **client** (Iran): everything it sends (SYN, CONNECT, uploads, ACK/NACK, FIN)
goes over authenticated TCP to the server's `uplink_port`, through a local SOCKS5 proxy (e.g. Xray). The server's
downlink is unchanged (forged-source UDP/ICMP to the client's real IP). `direct` (default) behaves exactly like upstream.

**Setup**
1. Client panel: tunnel > Edit > *Uplink path* = "Via SOCKS5 proxy", proxy `127.0.0.1:10808` (empty = plain TCP), connections 1-4.
2. Server: *Accept uplink over TCP* + port (default 8443). Saving on the client syncs this to a paired server panel.
   Open that TCP port in the server firewall / provider panel.
3. Xray (manual SOCKS5) or **Connect via Bridge** (built-in): either point `uplink_proxy` at an existing local SOCKS5 inbound (e.g. `127.0.0.1:10808`), or click **Connect via Bridge** in the panel to import a WireGuard (`.conf`) or OpenVPN (`.ovpn`) config directly. The integrated bridge runs the VPN inside an isolated Linux network namespace, exposes a local SOCKS5 endpoint via `shadow-split-socksd`, runs an end-to-end connectivity check (SOCKS5 → TCP → TLS → DNS), and wires the tunnel's split uplink automatically without copying ports.
4. Client tunnel page > **Test uplink**: shows proxy, CONNECT, handshake and round trip, or the exact failing step.

**Config keys** (client): `uplink_mode`, `uplink_proxy`, `uplink_proxy_user`/`uplink_proxy_pass`, `uplink_conns` (default 2),
`uplink_port`, `uplink_ack_every` (default 1). Server: `uplink_listen`, `uplink_port`. Split mode raises a default
`rto_min_ms` from 200 to 400 (an explicit value wins).

**Cost** (in-process simulation, 6 MB download, proxy RTT 40-200 ms, 60 ms spoofed downlink): the proxy carries
2.7 % of the downloaded bytes (an ACK is 38 B per 1380 B packet), ~37x less than tunnelling everything. `uplink_ack_every=2`
halves that (1.4 %) but costs ~20 % throughput, because the sender's window grows per ACK received; 4 gives 0.7 % at ~30 %.
Throughput in the sim (Mbit/s, ack_every=1): 14.8 / 9.9 / 6.5 at 40 / 100 / 200 ms proxy RTT (simulator window limits, not a link benchmark).

**Security**: mutual HMAC challenge-response handshake keyed by the PSK (fresh nonce per connection, replays fail,
constant-time compare, 5 s budget, 32 concurrent unauthenticated connections, 8 failures/min per source). Frames carry the usual
HMAC'd packets. The stream is authenticated, **not encrypted** between the proxy exit and the server (AEAD not added: needs a crate).
The server ignores the stream's source address; the downlink always goes to `peer_real_ip`.

**Troubleshooting** (Health shows these): proxy unreachable > start Xray; server port closed > enable the listener and open
the firewall; handshake failed > different `pre_shared_key`; connected but no downlink packets > `net.ipv4.conf.all.rp_filter=0`
or the provider drops inbound spoofed traffic. If the server's control packets are forged ICMP *echo requests*, the client kernel
answers them; `net.ipv4.icmp_echo_ignore_all=1` on the client avoids that (the receiver also accepts echo replies, type 0, but the
server does not send them in split mode: that would change the wire behaviour, so it is left as an option).

**Verified**: cargo tests (SOCKS5 client against a mock and a real Python server, handshake, wrong key, replayed HELLO, byte-exact
transfers under loss/reorder, uplink cut + reconnect, proxy down backoff, stalled-stream backpressure, 24 tunnels over 3 connections),
Python tests (validation, secrets, sync fields, probe, health codes), sandbox-panel UI checks (375 px, light/dark, en/fa).
**Not verified** (no real servers): raw receive of spoofed packets in Iran, real Xray/VPN behaviour, real ISP filtering, ICMP echo behaviour
on a real kernel, the raw-socket paths, systemd units and a real install/update.

## Reverse SOCKS5 (foreign server -> Iran), off by default

For programs on the **foreign** server (e.g. a Telegram bot) that must reach a service on the **Iran** side (e.g. a
panel on 127.0.0.1:8000). The tunnel stays initiated from Iran; the packet format, timing and close logic are not
touched. A tunnel is "opened" by whoever sends the SYN and the protocol is symmetric, so the foreign side opens one
with the same call the client uses, and the Iran side now accepts it (it used to ignore that SYN).

```toml
# foreign (server) config - empty/absent = off
reverse_socks_listen = "127.0.0.1:1081"     # loopback only by default
reverse_socks_user   = "bot"                # optional (required if you ever expose it with reverse_socks_public = true)
reverse_socks_pass   = "a-long-random-secret"

# Iran (client) config - what the Iran side will dial for the foreign side; empty = it dials nothing
reverse_allow = ["127.0.0.1:8000"]          # exact host:port entries (may be local)
# reverse_allow = ["*"]                     # an exit in Iran: every PUBLIC destination (also "*:443", "site.example:*")
```

With a wildcard the Iran side resolves the name itself and refuses anything that points at Iran's own network
(127.x, 10.x, 172.16/12, 192.168.x, link-local, CGNAT ...); only an exact `host:port` entry can reach those. For
browsing Iranian sites from abroad use `["*"]`, keep `reverse_socks_listen` on loopback and set a user / password.

Test (on the foreign server): `curl --socks5-hostname 127.0.0.1:1081 --proxy-user bot:SECRET http://127.0.0.1:8000/`
(omit `--proxy-user` when no user is set). In Python (`requests[socks]`):
`proxies={"http": "socks5h://bot:SECRET@127.0.0.1:1081", "https": "socks5h://bot:SECRET@127.0.0.1:1081"}` - use
`socks5h` so names are resolved on the Iran side. CONNECT only (no UDP / BIND); IPv4 or a host name.
SOCKS reply codes: 2 = destination not in `reverse_allow`, 5 = refused, 4 = unreachable / Iran side not answering.
The panel has the same fields (tunnel edit form: server "Reverse SOCKS5", client "Allowed destinations").

Not tested without real servers: the raw-socket path with the reverse SYN (the in-process simulation covers the protocol,
the allowlist, 3 MB transfers, 20 concurrent streams, a tunnel outage mid-stream and slot release).

## Build from a different source

To build a specific upstream ref instead of the bundled `core/`:

```bash
sudo SHADOW_REF=<commit> ./install.sh                 # clone + build a ref
sudo SHADOW_SRC_DIR=/path/to/checkout ./install.sh    # build a local checkout
```
