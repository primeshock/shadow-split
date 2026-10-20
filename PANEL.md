# Shadow Split Web Panel

A self-contained web panel, live monitor, and CLI for operating a Shadow Split
tunnel node. It is written in the Python **standard library only** (no pip
dependencies), shipped and installed by [`install.sh`](install.sh), and runs as
a hardened systemd service.

The panel does not replace the Rust tunnel binary — it reads the real system
state (systemd, `/proc`, `ss`, journald) and edits the same TOML config the
binary parses, so what you see is what the service actually does.

---

## Contents

- [Architecture](#architecture)
- [Installing & accessing](#installing--accessing)
- [Security model](#security-model)
- [The tabs](#the-tabs)
  - [Overview](#overview)
  - [Tunnels](#tunnels)
  - [Events](#events)
  - [Logs](#logs)
  - [Health](#health)
  - [Diagnose — the tunnel doctor](#diagnose--the-tunnel-doctor)
  - [History](#history)
  - [Settings](#settings)
  - [Peer sync (per tunnel)](#peer-sync-per-tunnel)
  - [Telegram bot](#telegram-bot)
  - [Quick actions, shortcuts and installing as an app](#quick-actions-shortcuts-and-installing-as-an-app)
- [Configuration reference](#configuration-reference)
- [`shadowsplit` command-line](#shadowsplit-command-line)
- [HTTP API](#http-api)
- [Troubleshooting a tunnel](#troubleshooting-a-tunnel)
- [Internationalisation (EN / FA RTL)](#internationalisation-en--fa-rtl)

---

## Architecture

| Piece | What it is | Runs as |
|---|---|---|
| `shadow-split-client` / `shadow-split-server` | the Rust tunnel binary (built from the `Shadow Split` repo) | `shadow-split` user, `CAP_NET_RAW` |
| `shadow-panel.py panel` | the web panel (this document) | **root**, hardened by systemd |
| `shadow-panel.py monitor` | background sampler that writes metrics/history/events | `shadow-split` user |
| `shadowsplit` | the operator CLI | root (via `sudo`) |

The panel, monitor, and CLI are all the same `shadow-panel.py` file invoked with
different sub-commands. The panel talks to systemd through `shadowsplit`/`systemctl`
and reads `/etc/shadow-split/*.toml`, `/proc`, `ss`, and journald.

A node is exactly one **role** — `client` **or** `server` — chosen at install
time. One config file + one process = one **tunnel instance**. The main instance
is `main`; extra instances created from the panel live in
`/etc/shadow-split/tunnels/<name>.toml` and run as `shadow-split-<role>@<name>`.

---

## Installing & accessing

The panel is installed by `install.sh` (answer yes when asked to enable it).
After install, the final report prints the URL and the one-time password.

```bash
sudo ./install.sh                 # interactive; enables the panel by default
shadowsplit panel info               # print the panel URL any time
```

Defaults: it listens on **`127.0.0.1:7777`** over HTTP. Because it binds to
loopback, reach it from your workstation with an SSH tunnel:

```bash
ssh -L 7777:127.0.0.1:7777 root@<your-server>
# then open http://127.0.0.1:7777
```

Change where it listens (see also the **Settings** tab):

```bash
shadowsplit panel port 8443
shadowsplit panel bind 10.0.0.5      # bind a specific address
shadowsplit panel tls on             # serve HTTPS with a self-signed cert
shadowsplit panel passwd             # set a new password (prompted)
shadowsplit panel restart
```

---

## Security model

- **Password**: stored only as a PBKDF2-HMAC-SHA256 hash (200k iterations,
  random salt) in `/etc/shadow-split/panel.json` (mode `0600`). Minimum 10 chars.
- **Sessions**: an opaque `cs_session` cookie, `HttpOnly`, `SameSite=Strict`,
  `Secure` when TLS is on; 24 h lifetime, 12 h idle timeout. Mutating requests
  carry a CSRF token issued at login.
- **Brute-force**: failed logins are rate-limited per client IP.
- **Loopback by default** + optional TLS; intended to be reached over SSH.
- **Secrets**: the pre-shared key is shown in the UI only after re-entering the
  panel password, and is redacted in `shadowsplit config` output.

> The panel runs as root (it manages systemd units and raw-socket services), so
> treat access to it as root access. Keep it on loopback + SSH, or behind TLS.

---

## The tabs

### Overview

At-a-glance health of the node: CPU / memory / disk / load cards with charts
(from the monitor service), a wide network chart, and a list of the tunnels
(state, uptime, 24 h uptime, live rates) that opens each tunnel's own page.
Hover any chart for a crosshair and the value at that moment.

If the monitor service is not running, a banner says so and the cards degrade
gracefully instead of blanking.

The header shows the node role and how many tunnels are up. A tunnel counts as **active**
(green) only when authenticated packets have flowed since its service started; a running
service nobody has used yet is **pending** (yellow) - the core connects on the first SOCKS5
connection, so use *Link test* on the client side to check it.

### Tunnels

One page per tunnel: pick it from the selector at the top. Each page shows the
latency / retransmit / CPU / RAM cards, a traffic chart (upload and download,
sent / received / average), the connection card, the smart agent and the details.
Create, edit, start/stop/restart, and delete tunnel instances.

- **+ Create tunnel** — add a second (or third…) tunnel instance alongside `main` (all fields by hand).
- **Setup wizard / import link** — the normal way to make the second side: paste the other
  panel's setup link, review the checklist and press *Create & pair* (see
  [Tunnel tools](#tunnel-tools-diagnose-page-tunnels-page-settings)). *Edit fields first* opens
  the normal create form pre-filled.
- **Label, colour, note** — a short label (shown as a coloured tag), a colour and a free note for
  the tunnel. They are synced to the paired panel (the newer edit wins), so both sides show the same.
- **Edit** — the full config form (addresses, pools, interface, ports, ICMP id,
  MTU, CWND, the robustness knobs, and the pre-shared key). Saving is
  **validated, written atomically, parser-checked, restarted, and rolled back
  automatically** if the service does not come back up.
- **Setup link** — the link to paste in the other panel (contains the key, a pairing code
  valid 7 days and this panel's address). **Key & link** — reveal the pre-shared key itself
  (needs your password).
- **Scheduled restart** (in *Edit*, Reliability) — restart this tunnel every N hours, and still
  restart it whenever it fails.
- **Link test** — run the end-to-end handshake/data test.

### Events

The monitor's event stream (tunnel up/down, restarts, errors, agent actions), newest first.
Filter by level, tunnel and text; the counter shows how many events match. **Download CSV**
exports exactly what the filters show (time, level, tunnel, message). *Clear* empties the list.

### Logs

A live, colourised view of one tunnel's service journal (`journalctl` under the hood). Pick the
tunnel, level (debug/info/warn/error), search text and number of lines; *Auto-refresh* follows
new lines. The latest events are listed under it.

### Health

A quick environment checklist (with a ✕ / ! / ✓ summary and a *Run check* button): binary present, template unit installed,
`CAP_NET_RAW` granted, monitor service active, `rp_filter` sanity, per-instance
required fields, interface existence, SOCKS5 listening (client), and a reminder
that the pre-shared key authenticates every packet.

### Diagnose — the tunnel doctor

> **This is the tab to open when a tunnel "just won't come up."** It walks the
> whole path a tunnel depends on and names the **specific config field** at
> fault, with a concrete fix — not just a log dump.

**Local checks** (each finding carries the offending field + a `→ fix`):

1. **Parser acceptance** — runs the binary's own `--check-config`; if the file
   is rejected, the offending field is extracted from the error.
2. **Self-consistency** — `real_ip` vs `peer_real_ip` must differ; `spoofed_ip`
   vs `peer_spoofed_ip` must differ; `spoofed_ip` must be in `spoofed_ip_pool`
   when a pool is set.
3. **Interface** — the configured NIC exists (raw sockets are bound to it via
   `SO_BINDTODEVICE`) and actually carries `real_ip`.
4. **`rp_filter`** — strict reverse-path filtering (`=1`) silently drops packets
   whose spoofed source isn't routed back via the arrival interface. **This is
   the single most common silent failure.**
5. **Capability & service** — `CAP_NET_RAW` present, service active, and (client)
   SOCKS5 actually listening on `127.0.0.1:<socks5_port>`.
6. **Reachability** — can this host reach `peer_real_ip` at all (ICMP).

**Peer cross-check (the decisive one):** paste the **other** host's
`shadowsplit://…` setup link. Because a link is generated *for* the opposite side,
its fields are exactly what this host should have — so the doctor compares them
field by field and tells you precisely what's wrong, e.g.:

```
✕ icmp_id does not match the peer      [icmp_id]
  peer uses 9999, this host has 17185
  → set icmp_id = 9999 to match the peer

✕ pre_shared_key does not match the peer   [pre_shared_key]
  key fingerprints differ (peer df0a… vs here 1b2c…)
  → re-import the peer link, or copy the peer's key exactly
```

Symmetric fields (`data_port`, `icmp_id`, `pre_shared_key`) must match exactly;
the addressing fields are checked against what the peer's link expects. Fields
that already agree produce no noise.

#### Tunnel tools (Diagnose page, Tunnels page, Settings)

- **Speed test** (client tunnels): downloads a configurable URL (default: Tele2's 100 MB file) through the tunnel's
  local SOCKS5 port with 1-8 parallel streams and records throughput, median time-to-first-byte and success. It never
  runs by itself. The last 50 results per tunnel are kept in `/etc/shadow-split/speedtests.json` and drawn as a trend
  chart. Private/loopback URLs are refused.
- **MTU "Apply & verify"**: runs a speed test, applies the recommended MTU on this side and the peer, waits for the
  tunnel, runs the test again and **reverts automatically** if the new speed is below 90 % of the old one (or the tunnel
  does not come back). Progress is polled from `/api/mtu/job`.
- **Download diagnostics**: one redacted `.txt` (versions, Health, tunnel config without keys, core stats, monitor and
  agent state, history summary, last 200 log lines). Known secrets (PSKs, tokens, password hash, sessions) are removed
  by value, and anything key-shaped (setup links, bot tokens, long hex, `key=value`) by pattern. Covered by tests.
- **Setup wizard** (Tunnels page): on the second side, paste the other host's setup link; it checks role match, this
  host's IP, interface, free name and ports, binary/template and config validation, then creates the tunnel.
- **Export / import** (Settings > General): export needs the password (the file holds the keys). Import first shows a
  diff per tunnel (new / changed / unchanged / invalid; keys appear only as fingerprints), you pick what to apply and
  confirm with the password. The daily Telegram backup remains the off-server copy.

- **Scheduled restart** (Tunnels > Edit > Reliability): "Scheduled restart every (hours)", 0 = off. Implemented as a
  systemd `RuntimeMaxSec` drop-in per tunnel, so it works even if the panel is down, and the tunnel is still restarted
  whenever it fails (Auto-restart "no" is treated as "on failure" when a schedule is set). The old global watchdog in
  Settings > General still exists and restarts all tunnels together.
- **Import link** is part of the Setup wizard now ("Edit fields first" opens the normal create form pre-filled).

### History

Persistent history written by the monitor: one line per minute for 7 days
(`/var/lib/shadow-split/monitor/history.jsonl`, capped at 10 MB and pruned, safe to
delete). Per tunnel: RTT, retransmit %, abandoned packets, throughput, sessions and
whether the tunnel was really **up** (unit running and the peer reachable); plus
system CPU / memory / network. The page shows 24 h / 7 d uptime, an availability
bar, charts for 1 h / 24 h / 7 d and a list of **incidents** (start, duration and a
probable cause: service stopped, restarted, no handshake, heavy loss, no peer
packets). Minutes the monitor did not record count as "no data", never as downtime.

### Settings

One panel with icon tabs: General (global periodic restart of all tunnels, backup download,
configuration export / import), Appearance (theme, palette, blur,
glass, radius, motion and "Shine" - an on/off switch and a 0-150 % strength for every white
highlight on the boxes, mostly visible in the light theme; saved in this browser), Web Panel (bind / port / path / TLS /
custom certificate), Peer Sync, Telegram, Security (password) and Update (version,
update now). Every setting is a row with its hint; switches are iOS-style.

The sidebar holds the theme, language (EN / FA) and sign-out buttons.

### Peer sync (per tunnel)

Each tunnel can be paired with its own peer panel (URL + shared token + optional
SOCKS5). Tunnels that use the same peer panel share one connection and one token;
different peers never sync with each other. A peer may only touch the tunnels paired
with its token. Settings > Peer Sync lists every paired panel with its tunnels,
reachability, the route used (a local tunnel's SOCKS5, the Settings proxy, then direct,
in that order; the route that worked in the last 15 minutes goes first), last sync, and pair / unpair / test per tunnel or per panel. An old
single peer is migrated once to every existing tunnel (`panel.json.pre-peers` keeps
the previous file). "Synced" is shown only after the peer acknowledges.

When a local tunnel's far end is the peer host, the panel first asks the tunnel to connect to
the far host's own `127.0.0.1:<panel port>` (route `tunnel-lo:<name>`, shown as "via tunnel"):
that reaches a panel bound to loopback (the default) or on a filtered port. A failed attempt
lists every route and a hint (connection refused: set the other panel's bind to 0.0.0.0 or
pair from the client side; TLS EOF: the peer may be plain http or bound to loopback; timeout:
filtered or down); a filtered direct attempt only waits 3 s when fallbacks exist.

- **One link does everything.** A tunnel's setup link (Tunnels > Link) also carries this
  panel's address and a pairing code (valid 7 days). Paste it on the other panel in
  Tunnels > Setup wizard, or Settings > Peer Sync > "Pair with a setup link": the tunnel is
  created there under the **same name** (the name always comes from the link), both panels
  are paired for it, and a client side runs the tunnel test. If the same tunnel already
  exists there (same data port, ICMP id, key and address) it is only paired. The panel's own
  address is the one the browser used, or real_ip + panel port when that is a local/private
  address (set `SHADOW_PUBLIC_URL` in the panel's environment to force it).
- Pairing another tunnel with a panel that is already paired always reuses that panel's
  token ("Generate" no longer rotates it); pasting a token explicitly re-keys the panel.
  Pair the tunnel on **both** panels (same tunnel name). A token mismatch shows as
  "token rejected", not "unreachable".
- A push mirrors only the fields that must match on both ends (transport, spoofed IPs and
  pools, data_port, icmp_id, tunnel_count, mtu, initial_cwnd, key, and the sender's address
  when it is a public one). The receiver's own `real_ip`, interface, SOCKS5 port and tuning
  are never taken from the other side, and a push that changes nothing does not restart it.
- A new tunnel shows "pending" until a connection has used it since it started: the core
  connects on the first SOCKS5 connection, so press Test on the client side (the setup
  wizard does this right after creating a client tunnel).

### Quick actions, shortcuts and installing as an app

- **Quick actions**: press `Ctrl+K` (`⌘K` on Mac) anywhere, type, and press Enter: go to any page,
  open a tunnel, switch theme or language, open the setup wizard, download diagnostics, sign out.
  `↑ ↓` choose, `Esc` closes.
- **Keyboard shortcuts**: `?` shows the list. `g` then a letter jumps to a page: `o` Overview,
  `t` Tunnels, `h` History, `e` Events, `l` Logs, `a` Health, `d` Diagnose, `s` Settings.
  Shortcuts are ignored while you type in a field.
- **Install as an app (PWA)**: open the panel over HTTPS (or `localhost`) and use the browser's
  *Install* / *Add to Home Screen*. The service worker caches nothing, so you always see live data.
  With a self-signed certificate some browsers refuse to install it.

### Telegram bot

Settings > Telegram (stdlib long polling, no extra dependencies). The token lives in
`/etc/shadow-split/telegram.token` (0600) and is never returned or logged. Only
configured admin chat IDs get any answer (private chats only). Levels: **view**
(read), **operate** (+ tunnel start / stop / restart, agent on / off / reset),
**full** (+ restart core / panel, reset password, notifications, admins, backup).
`/menu` opens one control panel of buttons that edits the same message; dangerous
actions ask for a confirm. The bot can act on a paired panel through
`/api/sync/action` (only the tunnels paired with that token).

- **Speed test**: on a client tunnel of the panel you are talking to, the ⚡ button in *Tunnels*
  runs the speed test (about 10 s) and replies with Mbps / first byte (operate level; not relayed to a paired panel).
- **Notifications** (switchable in the panel and the bot): tunnel down / up, error
  events, restart loops and agent rollbacks, update results, peer unreachable;
  deduplicated and rate limited. Optional **traffic report** (daily / weekly).
- **Admins**: add by invite code (`/join <code>`, single use, 10 min), change level,
  remove; the last full admin cannot be removed.
- **Daily backup** (optional): the configuration is sent to the full admins as a
  `.tar.gz` and **nothing is kept on the server**. It contains keys.
- A SOCKS5 proxy for `api.telegram.org` can be switched on and off; IPv4 is tried
  first. Only one panel process per server polls (lock in `/run/shadow-split`), and
  each bot token must be used by one panel only.
- The panel's systemd unit can write only the config dir, the unit dir and
  `/run/shadow-split`; bot state therefore lives next to `panel.json`.

### Smart agent (per tunnel, Tunnels tab)

An optional controller that tunes a spoof-transport tunnel from measured
data. The core logs a `stats:` line every 10 s with first transmissions,
retransmissions (timeout / NACK), packets abandoned after `max_retries`, and
the smoothed RTT and RTT variance. The monitor turns these into the
**retransmit rate** shown on the card.

- **What it changes:** `rto_min_ms`, `max_retries` and `reorder_tolerance_ms`. The core
  applies them live on SIGHUP without dropping sessions. It never restarts services.
  Reordering (duplicates at the receiver, NACK-only retransmits) raises
  `reorder_tolerance_ms` and is kept only if the retransmit rate drops, otherwise rolled
  back; ICMP throttling is reported but never tuned.
- **Direction:** each endpoint tunes its own sending side. The client tunes
  upload (client → server), the server tunes download (server → client).
- **Sync:** the on/off switch, strategy and CPU limit are shared with the
  paired panel (revisioned; newer wins; a same-revision disagreement is
  shown as a conflict). The card shows "synced" only after the peer
  acknowledges.
- **When it acts:** high RTT variance with an elevated retransmit rate
  (spurious retransmits) raises the RTO floor. Abandoned packets raise
  `max_retries`. After 10 healthy minutes it steps back toward the baseline
  (the values it started from, or your last manual edit). Each change is
  confirmed against the core's next stats line, or rolled back.
- **Safety limits:** 3 consecutive bad evaluations before acting (hysteresis
  band between enter/exit thresholds), a 10-minute cooldown, at most 4
  changes per hour, and per-strategy caps (Balanced / Reliability first /
  Low latency). It does not escalate while CPU is above the limit. It pauses
  for 2 minutes after a (re)start. It reverts to the baseline and pauses for
  1 hour if it sees 3 automatic restarts within 15 minutes. **Reset to
  baseline** restores the starting values and pauses it for 30 minutes.
- **What it does not do:** it is not FEC. The protocol has no parity
  packets, so real loss can only be retransmitted. In that case the agent
  reports it rather than pretending to fix it. The TCP transport is left
  alone because the kernel already handles retransmission. Cores older
  than this release cannot reload live, so the agent only observes until
  you update.

---

## Configuration reference

All fields live in `/etc/shadow-split/config.toml` (and
`/etc/shadow-split/tunnels/<name>.toml` for extra instances). The panel validates
these and the Rust binary enforces them.

| Field | Meaning | Notes |
|---|---|---|
| `real_ip` | this node's real IPv4 | must differ from `peer_real_ip` |
| `peer_real_ip` | the peer's real IPv4 | the tunnel's routing destination |
| `spoofed_ip` | source IP this node forges | must differ from `peer_spoofed_ip` |
| `peer_spoofed_ip` | source IP the peer forges | what we expect on inbound |
| `spoofed_ip_pool` | optional rotation pool | when set, **only** pool addresses are used |
| `allowed_peers` | extra trusted source IPs | list every pool address the peer may use |
| `data_port` | UDP data-channel port | **must match the peer** |
| `icmp_id` | ICMP echo id (control channel) | **must match the peer** (dec or `0x…`) |
| `pre_shared_key` | hex key, ≥ 32 chars | **must match the peer**; authenticates every packet (HMAC-SHA256) |
| `interface` | NIC to bind raw sockets to | bound via `SO_BINDTODEVICE`; must exist |
| `socks5_port` | local SOCKS5 port (client only) | binds `127.0.0.1` |
| `mtu` | max payload bytes per packet | 512–1400 |
| `initial_cwnd` | initial congestion window (packets) | 1–1000 |
| `max_retries` | ARQ retransmits before giving up | 1–100, default 8 |
| `rto_min_ms` | retransmission-timeout floor (ms) | 10–60000, default 200; raise on lossy/high-latency links |
| `loss_decrease_pct` | percent of the window kept after a fast retransmit (3 duplicate ACKs) | 50-90, default 50 = the historical halving; 60-80 keeps more speed on noisy lines. Timeouts are not softened. Needs a core with the `loss-decrease` capability (older cores ignore it); set it on the sending side (the server for downloads). Live-tunable via reload |
| `periodic_restart_h` | restart this tunnel every N hours (0 = off) | panel-side; written as a systemd `RuntimeMaxSec` drop-in, also restarts on failure |
| `tunnel_count` | *parsed but not applied* | each connection already uses its own tunnel; see below |

**Notes on behaviour**

- **Authentication**: every packet carries a keyed HMAC-SHA256 tag derived from
  `pre_shared_key`; packets that fail verification are dropped. Both ends must
  share the identical key and be built from the same version.
- **`max_retries` / `rto_min_ms`**: safe robustness knobs that tune the existing
  ARQ/RTO. Defaults preserve historical behaviour and they do **not** increase
  how many packets are sent in the no-loss case.
- **`tunnel_count`**: has no effect — each SOCKS5 connection already opens its
  own independent tunnel, and per-packet duplication is intentionally not
  implemented. The binary logs a warning if it is set to anything but 1.

---

## `shadowsplit` command-line

```
shadowsplit [-t NAME] <command>

  status                  services, watchdog, panel and (redacted) config
  check                   validate the config with the binary (--check-config); exit 1 if rejected
  tunnels                 list tunnels on this host
  start | stop | restart  all tunnels (or one with -t NAME)
  logs [journalctl args]  e.g. shadowsplit logs -f
  monitor                 live dashboard (CPU/RAM/connections/traffic/events)
  monitor logs [LEVEL]    live colourised logs
  test [--host H --port P --secs N]
                          end-to-end tunnel test: handshake, real data, packet capture
  config                  print the config (pre_shared_key redacted)
  config edit             edit in $EDITOR; validated, applied with automatic rollback
  set key=value ...       change fields, e.g. shadowsplit set icmp_id=17185 mtu=1300
  token                   print the pre-shared key
  link                    print the setup link for the other side
  watchdog <off|30m|1h|6h|12h|24h>
  restart-sec <1-3600>    crash-recovery delay (RestartSec)
  socks-port <PORT>       (client) change the local SOCKS5 port
  panel [info|passwd|passwd-set|port N|bind IP|tls on|off|start|stop|restart]
```

`shadowsplit check` is the quickest way to confirm a config will actually be
accepted by the binary before (re)starting the service.

---

## HTTP API

All endpoints are under `/api`, require a valid session, and return JSON.
Mutating requests carry the CSRF token from `/api/session`.

| Method | Path | Purpose |
|---|---|---|
| GET | `/api/session` | current CSRF token (401 if not logged in) |
| GET | `/api/overview` | metrics + per-tunnel state |
| GET | `/api/meta` | role, build, UI defaults |
| GET | `/api/health` | environment checklist |
| GET | `/api/settings` | watchdog / bind / port / tls |
| GET | `/api/tunnels/<name>/logs` | journal rows (filterable) |
| POST | `/api/login` · `/api/logout` | auth |
| POST | `/api/keygen` | generate a hex pre-shared key |
| POST | `/api/tunnels` | create a tunnel |
| PUT | `/api/tunnels/<name>` | edit (validate → write → check → restart → rollback) |
| DELETE | `/api/tunnels/<name>` | delete a non-main tunnel |
| POST | `/api/tunnels/<name>/{start,stop,restart}` | service control |
| POST | `/api/tunnels/<name>/secret` | reveal the key (re-auth) |
| POST | `/api/tunnels/<name>/test` | end-to-end tunnel test |
| POST | `/api/link/parse` | decode a `shadowsplit://` link into fields |
| POST | `/api/diagnose` | **tunnel doctor** (optional `{link}` for peer cross-check) |
| GET | `/api/diagnostics` | redacted diagnostics text `{name,text}` |
| GET/POST | `/api/speedtest` | history `?name=` / run `{name,url,streams,seconds}` |
| POST | `/api/mtu/apply` · GET `/api/mtu/job?id=` | apply MTU with before/after test and auto-revert |
| POST | `/api/config/{export,preview,apply}` | config bundle (password for export/apply), diff preview |
| POST | `/api/wizard/check` | second-side setup checklist for a pasted link |
| POST | `/api/backup/download` | backup archive as base64 (password) |
| POST | `/api/tmeta` | label / colour / note of a tunnel (synced to the peer) |
| GET | `/api/events` | up to 500 recent events (for the Events page) |
| POST | `/api/wizard/apply` | create the tunnel from a link and pair both panels |
| POST | `/api/speedtest/clear` | clear a tunnel's speed-test results |
| GET/POST | `/api/sync/meta` · POST `/api/sync/pair` | peer channel: label sync / pairing with the link's code |
| POST | `/api/settings/watchdog` · `/api/settings/password` | settings |
| GET | `/api/agent` | smart-agent settings, state, decision log per tunnel |
| POST | `/api/agent/<name>` | `{enabled, strategy, cpu_limit}`; pushed to the paired panel |
| POST | `/api/agent/<name>/reset` | restore baseline tuning, pause 30 min |
| GET/POST | `/api/sync/agent` | peer-to-peer agent settings (sync token, not a session) |
| POST | `/api/sync/action` | peer-to-peer tunnel actions for the bot (sync token) |
| GET/POST | `/api/peers` · `/api/peers/{pair,unpair,test}` | per-tunnel peer pairing (`/api/peer` still works for `main`) |
| GET | `/api/history?name=&range=1h\|24h\|7d` | series, availability bar, uptime and incidents |
| GET/POST | `/api/telegram` · `/api/telegram/{test,backup,audit}` | bot settings, test message, backup now, audit log |

---

## Troubleshooting a tunnel

Most setup failures fall into a few buckets — run **Diagnose** first; it checks
all of these and names the field:

1. **Client/server mismatch** — `data_port`, `icmp_id`, or `pre_shared_key`
   differ between the two ends, or the spoofed-IP pairing is crossed. Paste the
   peer's setup link into Diagnose to pinpoint it, or re-import the link so both
   sides are generated from one source.
2. **`rp_filter=1`** — strict reverse-path filtering drops spoofed-source
   packets. Set `net.ipv4.conf.<iface>.rp_filter=2` (loose) on **both** ends and
   persist it.
3. **Wrong/missing `interface`** — raw sockets are bound to it; the service
   won't start if it doesn't exist. Use the device that owns `real_ip`.
4. **Firewall** — inbound `UDP/<data_port>` and ICMP echo from the peer must be
   allowed.
5. **Service "up" but not working** — `shadowsplit check` confirms the config
   parses; the Logs tab shows `tunnel N established` on success. Process-liveness
   alone is not success.

---

## Internationalisation (EN / FA RTL)

The whole UI is bilingual — English and Persian — with a toggle in the header.
Persian switches the layout to full right-to-left; monospace/technical values
(IPs, ports, keys, config dumps) stay left-to-right for readability.
