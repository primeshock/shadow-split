# Shadow Tunnel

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
| `PANEL.md` | full documentation for the web panel, `shadowsplit`, config fields, API, and troubleshooting |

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
cd shadow-tunnel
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
ssh -L 7777:127.0.0.1:7777 root@<your-server>
# open http://127.0.0.1:7777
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

## Build from a different source

To build a specific upstream ref instead of the bundled `core/`:

```bash
sudo SHADOW_REF=<commit> ./install.sh                 # clone + build a ref
sudo SHADOW_SRC_DIR=/path/to/checkout ./install.sh    # build a local checkout
```
