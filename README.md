<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo.png">
    <img src="assets/logo-dark.png" width="96" alt="Shadow Split">
  </picture>
</p>

<h1 align="center">Shadow Split (fork of Shadow Spoof) <!-- upstream-compat --></h1>

<p align="center">
  <strong>Kernel-optimized Spoof &amp; Split Tunnel + Integrated WireGuard/OpenVPN Bridges, Multi-Bridge Load Balancer &amp; Bilingual Web Panel</strong>
</p>

<p align="center">
  <a href="#english"><b>🇬🇧 English</b></a>
  &nbsp;·&nbsp;
  <a href="#persian"><b>🇮🇷 فارسی</b></a>
  &nbsp;·&nbsp;
  <a href="PANEL.md"><b>📘 Panel Docs (EN)</b></a>
  &nbsp;·&nbsp;
  <a href="PANEL-FA.md"><b>📗 راهنمای جامع و تصویری پنل (فارسی)</b></a>
</p>

---

<a id="english"></a>

## 🇬🇧 English

A unified **Shadow Split** tunnel node — the high-performance Rust tunnel core, an integrated **WireGuard / OpenVPN Bridge & Multi-Bridge Load Balancer** (`bridge/` + Go `socksd/`), a one-shot installer, the `shadowsplit` CLI, and a bilingual (**EN / FA RTL**) web panel with a built-in **Tunnel Doctor** — all bundled to build and run from this single repository.

> **Requirements:** Linux + `systemd` server, `root` required. Spoof mode uses raw sockets (`CAP_NET_RAW`) and authenticates every packet with HMAC-SHA256 using a pre-shared key.

### Documentation & Guides

| Document | Description |
|---|---|
| **[PANEL.md](PANEL.md)** | Full English reference: web panel pages, `shadowsplit` CLI, config keys, HTTP API, smart agent, peer sync, Telegram bot & troubleshooting |
| **[PANEL-FA.md](PANEL-FA.md)** | **راهنمای جامع و تصویری فارسی پنل** — beginner-to-pro walkthrough with 9 live screenshots covering every button, Direct Spoof vs Manual Proxy vs Bridge vs Load Balancer |

### Panel Preview

| Overview (EN/FA RTL) | Multi-Bridge Load Balancer |
|---|---|
| [![Overview](docs/screenshots/01-overview.png)](PANEL-FA.md#41-نمای-کلی-overview) | [![Load Balancer](docs/screenshots/05-bridges-load-balancer.png)](PANEL-FA.md#45-بریج‌ها-bridges--تب-۲-لود-بالانسر-load-balancer) |

### What's inside

| Path | What it is |
|---|---|
| [`install.sh`](install.sh) | Installer + runtime layer (builds the Rust core & Go `socksd`, writes configs/systemd units, installs `shadowsplit`, bridges, and the web panel) |
| [`core/`](core/) | Rust tunnel core (`client` / `server` binaries) — built automatically |
| [`bridge/`](bridge/) | Integrated VPN-to-SOCKS5 bridge manager (WireGuard & OpenVPN inside isolated Linux `netns` namespaces + multi-bridge Load Balancer) |
| [`socksd/`](socksd/) | Go SOCKS5 + namespace-DNS proxy daemon (`shadow-split-socksd`, stdlib-only) |
| [`frontend/`](frontend/) | Web panel source (HTML/CSS/JS + build pipeline into `install.sh`) |
| [`PANEL.md`](PANEL.md) | Complete English documentation for the panel, CLI, config fields, HTTP API, and troubleshooting |
| [`PANEL-FA.md`](PANEL-FA.md) | Complete illustrated Persian panel guide (with screenshots in [`docs/screenshots/`](docs/screenshots/)) |

### Highlights

- **Kernel-optimized Spoof & Split core (Rust):** raw-socket UDP/ICMP transport with source-IP spoofing, Linux cBPF filtering (`SO_ATTACH_FILTER`), batched `sendmmsg`/`recvmmsg`, 4 MiB socket buffers, RFC 8312 CUBIC congestion control, ARQ, per-packet HMAC-SHA256 authentication, and an optional plain `tcp` transport.
- **Integrated VPN Bridges (no separate app needed):** import one or many WireGuard (`.conf`) and OpenVPN (`.ovpn`) configs directly in the panel. Each bridge runs in an isolated Linux network namespace (`netns`), exposes a local SOCKS5 endpoint via `shadow-split-socksd`, runs an end-to-end health check (SOCKS5 → TCP → TLS → DNS), and attaches to any tunnel in one click.
- **Multi-Bridge Load Balancer:** combine multiple WireGuard and OpenVPN bridges into a single local SOCKS5 pool (`127.0.0.1:18100`) with 5 strategies (`Failover`, `Bandwidth Aggregate`, `Weighted`, `Round-Robin`, `Least Connections`), live 3-step routing view, sticky sessions, automatic health recovery, and per-bridge traffic monitoring.
- **Noise resilience & Smart Agent:** `reorder_tolerance_ms`, `loss_decrease_pct`, `max_retries`, `rto_min_ms` (all off by default); a per-tunnel **Smart Agent** tunes them live and rolls back automatically if metrics degrade.
- **Bilingual Web Panel (EN / FA RTL):** Overview, Tunnels (with unified `Uplink Path` strip), Bridges (3 compact tabs: VPN Configs, Load Balancer, Monitoring & Usage), History & incidents, Events, Live Logs, Health, Tunnel Doctor + MTU verify + Speed test, quick actions (`Ctrl+K`), PWA-installable.
- **Two panels, one link:** export a `shadowsplit://` setup link on the server and paste it into the client's **Setup wizard** to create, pair, and sync both ends automatically.
- **Telegram bot & backups:** live alerts, traffic reports, speed tests, manual/daily backups, and export/import with diff preview.
- **Safe CLI lifecycle:** interactive `shadowsplit` menu with config-preserving `update` and clean `uninstall` (removes services, namespaces, firewall/netns leftovers, and binaries safely).

### Connection Modes at a Glance

| Mode | How traffic flows | Best when | External proxy needed? |
|---|---|---|---|
| **1. Direct Spoof** | Forged-source UDP/ICMP both ways | Both servers allow sending & receiving spoofed packets | No |
| **2. Manual SOCKS5 (Split)** | Uplink (~1–3% traffic) via an external local SOCKS5 (e.g. Xray); downlink (~97%) via direct Spoof | You already run a local SOCKS5 inbound on the client | Yes (e.g. Xray) |
| **3. Integrated Bridge + Spoof** | Uplink via a built-in WireGuard or OpenVPN bridge (`netns` → local SOCKS5); downlink via direct Spoof | ISP blocks outbound spoofing and you have a `.conf` or `.ovpn` config | **No** (built-in) |
| **4. Multi-Bridge Load Balancer + Spoof** | Uplink distributed/failed-over across multiple WireGuard & OpenVPN bridges; downlink via direct Spoof | Maximum uptime & stability with automatic failover / bandwidth aggregation | **No** (built-in) |
| **5. Plain TCP (`transport = tcp`)** | Standard authenticated TCP between real IPs (no raw sockets / spoofing) | Provider blocks *inbound* spoofed packets too | No |

### Install

**One-liner** (fetches and runs the installer, builds the bundled core & `socksd`):

```bash
curl -fsSL https://raw.githubusercontent.com/primeshock/shadow-split/master/install.sh | sudo bash
```

**Or clone first** (recommended to inspect the script or build offline from the bundled `core/`):

```bash
git clone https://github.com/primeshock/shadow-split.git
cd shadow-split
sudo ./install.sh
```

Both are interactive — choose the role (**client** or **server**) and follow the prompts. For an unattended install:

```bash
curl -fsSL https://raw.githubusercontent.com/primeshock/shadow-split/master/install.sh \
  | sudo SHADOW_NONINTERACTIVE=1 SHADOW_ROLE=server SHADOW_REAL_IP=203.0.113.1 bash
```

> Runs as `root` and installs the Rust toolchain + Go/system packages on first run. Review [`install.sh`](install.sh) before piping to `sudo bash` if you prefer.

When finished, it prints the pre-shared key, a `shadowsplit://` setup link for the peer, and the web-panel URL + password.

### Use it (`shadowsplit` CLI)

Run `sudo shadowsplit` for the interactive menu, or drive it directly:

```bash
shadowsplit status          # services, tunnels, config (key redacted)
shadowsplit check           # validate the config against the binary
shadowsplit diagnose        # tunnel doctor (add --link <peer link> for a 2-sided check)
shadowsplit test            # end-to-end tunnel test
shadowsplit logs -f         # follow live service logs
shadowsplit backup          # tar.gz backup of /etc/shadow-split (config + keys)
shadowsplit update          # rebuild + reinstall latest, keeping your config
shadowsplit uninstall       # cleanly stop & remove services, netns bridges, and binaries
shadowsplit panel info      # print the panel URL & access info
```

**Updating without losing tunnels:** `sudo shadowsplit update` (or re-running the installer and keeping configuration) preserves `/etc/shadow-split` (tunnels, keys, bridges, panel password) and creates a backup first.

**Accessing the panel** (bound to loopback by default) over SSH:

```bash
ssh -L 7788:127.0.0.1:7788 root@<your-server>
# open http://127.0.0.1:7788
```

### Setting up both ends

1. Install on the **server** (foreign). Open its panel → **Tunnels → Setup link** and copy the `shadowsplit://` link (includes settings, PSK, panel address, and a 7-day pairing code).
2. Install on the **client** (Iran). Open its panel → **Tunnels → Setup wizard**, paste the link, review the checklist, and click **Create & pair**. Both panels are now paired and synced.
3. **If direct spoof uplink is blocked:** open **Bridges → Import VPNs** on the client, select one or more `.conf` (WireGuard) / `.ovpn` (OpenVPN) files, enable **Add to Load Balancer** + **Bind tunnel**, and verify the server has **Accept uplink over TCP** (`uplink_port`, default `8443`) open in its firewall.
4. If the tunnel stays down or pending, open **Diagnose**, paste the peer's link, and run the **Tunnel Doctor** to pinpoint the exact misconfigured field.

### The panel at a glance

| Page | What it is for | Docs (EN / FA) |
|---|---|---|
| **Overview** | Node CPU/RAM/network health, live throughput chart, and status of every tunnel | [EN](PANEL.md#overview) · [FA](PANEL-FA.md#41-نمای-کلی-overview) |
| **Tunnels** | Per-tunnel charts, unified **Uplink Path** strip (Direct / Bridge / LB / Manual SOCKS5), Smart Agent, Edit, Setup link, Setup wizard, Link/Uplink tests | [EN](PANEL.md#tunnels) · [FA](PANEL-FA.md#42-تونل‌ها-tunnels-و-نوار-مسیر-ارسال) |
| **Bridges** | 3 compact tabs: **VPN Configs** (WireGuard/OpenVPN + batch import), **Load Balancer** (3-step live routing diagram, 5 strategies, 1-click tunnel & member toggles), **Monitoring & Usage** | [FA (Configs)](PANEL-FA.md#44-بریج‌ها-bridges--تب-۱-کانفیگ‌های-vpn) · [FA (LB)](PANEL-FA.md#45-بریج‌ها-bridges--تب-۲-لود-بالانسر-load-balancer) · [FA (Usage)](PANEL-FA.md#46-بریج‌ها-bridges--تب-۳-پایش-و-مصرف-monitoring--usage) |
| **History** | 7-day uptime, availability bar, latency, traffic, incidents with probable causes | [EN](PANEL.md#history) · [FA](PANEL-FA.md#48-تاریخچه-رویدادها-لاگ‌ها-و-سلامت) |
| **Events** | Tunnel up/down, restarts, errors, filters, CSV export | [EN](PANEL.md#events) · [FA](PANEL-FA.md#48-تاریخچه-رویدادها-لاگ‌ها-و-سلامت) |
| **Logs** | Live `systemd` journal per tunnel | [EN](PANEL.md#logs) · [FA](PANEL-FA.md#48-تاریخچه-رویدادها-لاگ‌ها-و-سلامت) |
| **Health** | Host & kernel environment checklist (`rp_filter`, `CAP_NET_RAW`, `netns`, binaries) | [EN](PANEL.md#health) · [FA](PANEL-FA.md#48-تاریخچه-رویدادها-لاگ‌ها-و-سلامت) |
| **Diagnose** | Tunnel Doctor, MTU test (*Apply & verify*), speed test, diagnostics bundle download | [EN](PANEL.md#diagnose--the-tunnel-doctor) · [FA](PANEL-FA.md#49-عیب‌یابی-diagnose--دکتر-تونل-mtu-و-تست-سرعت) |
| **Settings** | General (backup, export/import, global restart), Appearance, Web Panel (port/TLS), Peer Sync, Telegram Bot, Security, Update | [EN](PANEL.md#settings) · [FA](PANEL-FA.md#410-تنظیمات-settings) |

Handy shortcuts: `Ctrl+K` / `⌘K` opens quick actions, `?` lists all shortcuts, and the panel installs as a PWA when served over HTTPS.

### Split Mode & Technical Details (Spoofed Downlink + SOCKS5/Bridge Uplink)

For ISPs that block *sending* forged packets from the client while still allowing forged packets to *arrive*.
Set `uplink_mode = "split"` on the **client** (or select **Bridge / Load Balancer / Manual SOCKS5** in the panel): everything the client sends (SYN, CONNECT, uploads, ACK/NACK, FIN) goes over authenticated TCP to the server's `uplink_port`, through either the integrated Bridge/Load Balancer SOCKS5 (`127.0.0.1:18100`+) or an external SOCKS5 proxy (e.g. Xray on `127.0.0.1:10808`). The server's downlink stays unchanged (direct forged-source UDP/ICMP to the client's real IP).

- **Config keys:** Client: `uplink_mode`, `uplink_proxy`, `uplink_proxy_user`/`uplink_proxy_pass`, `uplink_conns` (default `2`), `uplink_port`, `uplink_ack_every` (default `1`). Server: `uplink_listen`, `uplink_port` (default `8443`). Split mode raises default `rto_min_ms` from `200` to `400` unless explicitly set.
- **Overhead:** In-process simulation (6 MB download, 40–200 ms proxy RTT, 60 ms spoofed downlink): the uplink proxy carries **2.7%** of downloaded bytes (38 B ACK per 1380 B packet) — ~37× less than tunneling everything. `uplink_ack_every=2` halves that to 1.4% (~20% throughput tradeoff); `4` gives 0.7% (~30% tradeoff).
- **Security:** Mutual HMAC challenge-response handshake keyed by the PSK (fresh nonce per connection, replay protection, constant-time compare, 5 s budget, 32 concurrent unauthenticated connections, 8 failures/min per source). Note: the stream is authenticated, **not encrypted** between the proxy exit and the server. The server ignores the TCP source IP and always sends downlink to `peer_real_ip`.
- **Troubleshooting:** proxy unreachable → start Xray or check **Bridges** health; server port closed → enable `uplink_listen` and open the TCP firewall port; handshake failed → mismatched `pre_shared_key`; connected but zero downlink → ensure `net.ipv4.conf.all.rp_filter=0` and check whether the provider drops inbound spoofed packets. Setting `net.ipv4.icmp_echo_ignore_all=1` on the client prevents kernel replies to forged ICMP echo requests.

<details>
<summary><strong>Reverse SOCKS5 (Foreign Server → Iran), off by default</strong></summary>

For services on the **foreign** server (e.g. a Telegram bot) that need to reach a service on the **Iran** side (e.g. a panel on `127.0.0.1:8000`). The tunnel stays initiated from Iran; the foreign server opens a stream over the existing symmetric protocol and the Iran client dials only destinations matching `reverse_allow`.

```toml
# Foreign (server) config — empty/absent = off
reverse_socks_listen = "127.0.0.1:1081"     # loopback only by default
reverse_socks_user   = "bot"                # optional (required if reverse_socks_public = true)
reverse_socks_pass   = "a-long-random-secret"

# Iran (client) config — empty = dials nothing
reverse_allow = ["127.0.0.1:8000"]          # exact host:port entries (may be local)
# reverse_allow = ["*"]                     # exit in Iran: every PUBLIC destination (blocks private/loopback ranges)
```

Test from the foreign server:

```bash
curl --socks5-hostname 127.0.0.1:1081 --proxy-user bot:SECRET http://127.0.0.1:8000/
```

SOCKS reply codes: `2` = blocked by `reverse_allow`, `5` = connection refused, `4` = unreachable / Iran side not answering. Configurable in the panel under **Tunnels → Edit** (*Reverse SOCKS5* / *Allowed destinations*).

</details>

<details>
<summary><strong>Build from a custom source / upstream ref</strong></summary>

```bash
sudo SHADOW_REF=<commit> ./install.sh                 # clone + build a specific ref
sudo SHADOW_SRC_DIR=/path/to/checkout ./install.sh    # build from a local checkout
```

</details>

---

<a id="persian"></a>
<div dir="rtl">

## 🇮🇷 فارسی — Shadow Split

**Shadow Split** یک سیستم کامل و یکپارچه برای راه‌اندازی تانل‌های پرسرعت **اسپوف (Spoof)** و **اسپلیت (Split)** بین سرور ایران و خارج است که تمام اجزای زیر را در همین یک مخزن به شکل خودکار نصب و مدیریت می‌کند:

- **هسته تانل فوق‌سریع با زبان Rust** (بهینه‌شده در سطح کرنل لینوکس)
- **بریج داخلی WireGuard و OpenVPN + لود بالانسر چندبریجی** (بدون نیاز به نصب هیچ ابزار جداگانه!)
- **وب‌پنل مدرن دوزبانه (فارسی راست‌به‌چپ + انگلیسی)** با دکتر عیب‌یابی، تست سرعت، تست MTU و ربات تلگرام
- **ابزار خط فرمان `shadowsplit`** برای مدیریت، بکاپ، آپدیت بدون از دست رفتن تنظیمات و حذف کامل (Uninstall)

> **پیشنیاز:** سرور لینوکس با `systemd` و دسترسی `root`. حالت Spoof از raw socket (`CAP_NET_RAW`) استفاده می‌کند و تمام بسته‌ها را با کلید مشترک و امضای `HMAC-SHA256` احراز هویت می‌کند.

### 📚 مستندات و لینک‌های مستقیم راهنمای تصویری

اگر تازه با Shadow Split آشنا شده‌اید یا می‌خواهید کارکرد تک‌تک بخش‌ها و دکمه‌های پنل را با اسکرین‌شات یاد بگیرید، از راهنمای کامل فارسی شروع کنید:

- 📗 **[مطالعه راهنمای جامع و تصویری پنل (`PANEL-FA.md`)](PANEL-FA.md)** *(مناسب از صفر تا حرفه‌ای با ۹ اسکرین‌شات واقعی)*
- 📘 **[مستندات فنی انگلیسی پنل و API (`PANEL.md`)](PANEL.md)**

| بخش در راهنمای فارسی | لینک مستقیم |
|---|---|
| ۱. تونل چیست و اسپوف چطور کار می‌کند؟ | [شروع مفاهیم پایه](PANEL-FA.md#1-تونل-چیست-و-shadow-split-دقیقاً-چه-کاری-انجام-می‌دهد) |
| ۲. مقایسه Direct Spoof، پروکسی دستی، Bridge و Load Balancer | [مقایسه و جدول تصمیم‌گیری](PANEL-FA.md#2-مقایسه-کامل-روش‌های-اتصال-direct-spoof-پروکسی-دستی-bridge-و-load-balancer) |
| ۳. آموزش قدم‌به‌قدم راه‌اندازی از صفر (سرور خارج + ایران) | [راهنمای گام‌به‌گام](PANEL-FA.md#3-راه‌اندازی-گام‌به‌گام-از-صفر-سرور-خارج--سرور-ایران) |
| ۴. نمای کلی، تونل‌ها و نوار مسیر ارسال (`Uplink Path`) | [نمای کلی](PANEL-FA.md#41-نمای-کلی-overview) · [تونل‌ها](PANEL-FA.md#42-تونل‌ها-tunnels-و-نوار-مسیر-ارسال) · [ویرایش مسیر ارسال](PANEL-FA.md#43-ویرایش-تونل-و-انتخاب-مسیر-ارسال) |
| ۵. بخش بریج‌ها (کانفیگ‌های VPN، لود بالانسر و پایش مصرف) | [کانفیگ‌های VPN](PANEL-FA.md#44-بریج‌ها-bridges--تب-۱-کانفیگ‌های-vpn) · [لود بالانسر](PANEL-FA.md#45-بریج‌ها-bridges--تب-۲-لود-بالانسر-load-balancer) · [پایش و مصرف](PANEL-FA.md#46-بریج‌ها-bridges--تب-۳-پایش-و-مصرف-monitoring--usage) |
| ۶. افزودن گروهی چند WireGuard و OpenVPN هم‌زمان | [آموزش Batch Import](PANEL-FA.md#47-افزودن-گروهی-چند-wireguard-و-openvpn-همزمان) |
| ۷. عیب‌یابی (دکتر تونل، MTU، تست سرعت) و تنظیمات پنل | [عیب‌یابی](PANEL-FA.md#49-عیب‌یابی-diagnose--دکتر-تونل-mtu-و-تست-سرعت) · [تنظیمات](PANEL-FA.md#410-تنظیمات-settings) |
| ۸. رفع سریع خطاها، میانبرها و دستورات CLI | [سوالات پرتکرار](PANEL-FA.md#5-پرسش‌های-پرتکرار-و-رفع-سریع-خطاها) · [CLI و میانبرها](PANEL-FA.md#6-میانبرهای-صفحه‌کلید-و-دستورات-cli) |

### مقایسه سریع روش‌های اتصال در Shadow Split

در سرور ایران (`client`)، شما تعیین می‌کنید **بسته‌های رفت (آپلود — فقط حدود ۱ تا ۳ درصد کل ترافیک)** از کدام مسیر بروند؛ در حالی که **بسته‌های برگشت (دانلود سنگین — ~۹۷٪ ترافیک)** همیشه با اسپوف مستقیم و پرسرعت از سرور خارج برمی‌گردند:

| روش اتصال | شرح کوتاه | چه زمانی انتخاب کنیم؟ | نیاز به ابزار جداگانه |
|---|---|---|---|
| **۱. اسپوف مستقیم (`Direct Spoof`)** | رفت و برگشت هر دو با بسته‌ی اسپوف مستقیم | وقتی هر دو دیتاسنتر ارسال و دریافت اسپوف را باز گذاشته‌اند | ندارد |
| **۲. پروکسی دستی (`Manual SOCKS5`)** | مسیر رفت از یک پورت SOCKS5 محلی (مثل Xray) و برگشت مستقیم | وقتی خودتان از قبل یک پروکسی محلی روی سرور ایران آماده کرده‌اید | دارد (مثلاً Xray) |
| **۳. بریج یکپارچه (`Bridge + Spoof`)** | یک فایل WireGuard (`.conf`) یا OpenVPN (`.ovpn`) را مستقیم به پنل می‌دهید؛ خود Shadow Split در `netns` ایزوله آن را بالا می‌آورد و به تونل وصل می‌کند | وقتی دیتاسنتر ایران ارسال اسپوف را بسته و کانفیگ WireGuard یا OpenVPN دارید | **ندارد (کاملاً داخلی)** |
| **۴. لود بالانسر بریج (`Load Balancer + Spoof`)** | چند کانفیگ WireGuard و OpenVPN را هم‌زمان در یک استخر می‌گذارد (با Failover خودکار یا تجمیع پهنای باند) | بیشترین پایداری و سرعت؛ با افتادن یک کانفیگ VPN، تونل قطع نمی‌شود | **ندارد (کاملاً داخلی)** |
| **۵. حالت TCP ساده (`transport = tcp`)** | اتصال TCP احرازهویت‌شده بدون اسپوف | وقتی دیتاسنتر حتی دریافت بسته‌ی اسپوف را هم مسدود کرده است | ندارد |

### ویژگی‌های کلیدی

- **هسته بهینه‌شده در سطح کرنل (Rust):** فیلتر `cBPF` روی سوکت خام، ارسال و دریافت دسته‌ای (`sendmmsg`/`recvmmsg`)، بافر ۴ مگابایتی، کنترل ازدحام RFC 8312 CUBIC، مکانیزم ARQ و امضای HMAC-SHA256 روی تک‌تک بسته‌ها.
- **بریج داخلی WireGuard و OpenVPN:** اجرای هر VPN در فضای شبکه ایزوله (`netns`) بدون به‌هم‌ریختن جدول روتینگ سرور، ساخت خودکار پروکسی SOCKS5 محلی با `shadow-split-socksd` و تست سلامت واقعی سرتاسری (`SOCKS5 → TCP → TLS → DNS`).
- **لود بالانسر حرفه‌ای با ۵ استراتژی:** پشتیبانی از `Failover`، `Bandwidth Aggregate`، `Weighted`، `Round-Robin` و `Least Connections`، همراه با نمودار زنده ۳مرحله‌ای، امکان اضافه کردن ده‌ها کانفیگ به‌صورت گروهی (`Batch Import`) و پایش لحظه‌ای مصرف هر بریج.
- **وب‌پنل فارسی/انگلیسی + سینک دوطرفه:** ساخت تونل روی سرور دوم فقط با کپی یک لینک `shadowsplit://`، همگام‌سازی خودکار تنظیمات، عامل هوشمند (`Smart Agent`) برای تنظیم خودکار پارامترهای ضد نویز، ربات تلگرام و بکاپ روزانه.
- **مدیریت ایمن با `shadowsplit`:** آپدیت بدون پاک شدن تنظیمات (`shadowsplit update`) و حذف کامل و تمیز سرویس‌ها و `netns`ها (`shadowsplit uninstall`).

### نصب سریع

**نصب تک‌خطی (پیشنهادی):**

```bash
curl -fsSL https://raw.githubusercontent.com/primeshock/shadow-split/master/install.sh | sudo bash
```

**یا کلون مخزن و نصب (مناسب نصب آفلاین از `core/` داخلی):**

```bash
git clone https://github.com/primeshock/shadow-split.git
cd shadow-split
sudo ./install.sh
```

در مراحل نصب فقط نقش سرور را انتخاب کنید: روی سرور خارج **`server`** و روی سرور ایران **`client`**. در پایان، کلید مشترک، لینک راه‌اندازی و آدرس + رمز عبور وب‌پنل نمایش داده می‌شود.

### راه‌اندازی سریع دو سرور (در ۴ قدم)

1. روی **سرور خارج (`server`)** نصب کنید، وارد پنل شوید و از بخش **تونل‌ها ← لینک راه‌اندازی (`Setup link`)** لینک `shadowsplit://` را کپی کنید.
2. روی **سرور ایران (`client`)** نصب کنید، وارد پنل شوید و از **تونل‌ها ← ویزارد راه‌اندازی (`Setup wizard`)** لینک را بچسبانید و **ساخت و جفت‌کردن (`Create & pair`)** را بزنید.
3. اگر ارسال مستقیم اسپوف روی سرور ایران بسته بود، به منوی **بریج‌ها (`Bridges`)** بروید، **افزودن گروهی VPN** را بزنید، فایل‌های `.conf` (وایرگارد) یا `.ovpn` (اوپن‌وی‌پی‌ان) خود را وارد کنید و تیک **لود بالانسر** + **اتصال به تونل `main`** را بزنید.
4. مطمئن شوید پورت TCP دریافت آپلینک روی سرور خارج (پیش‌فرض `8443`) در فایروال باز است. برای اطمینان از سلامت کامل مسیر، در بخش **عیب‌یابی (`Diagnose`)** گزینه **اجرای عیب‌یابی (دکتر تونل)** را بزنید.

### دسترسی به وب‌پنل و دستورات پرکاربرد `shadowsplit`

پنل به‌صورت پیش‌فرض روی `127.0.0.1` اجرا می‌شود. برای باز کردن امن آن از طریق SSH:

```bash
ssh -L 7788:127.0.0.1:7788 root@<آی‌پی-سرور>
# سپس در مرورگر باز کنید: http://127.0.0.1:7788
```

دستورات خط فرمان (یا اجرای `sudo shadowsplit` برای منوی تعاملی):

```bash
shadowsplit status          # وضعیت سرویس‌ها و تونل‌ها
shadowsplit diagnose        # دکتر عیب‌یابی تونل
shadowsplit test            # تست سرتاسری تونل
shadowsplit logs -f         # مشاهده زنده لاگ‌ها
shadowsplit backup          # تهیه فایل بکاپ از /etc/shadow-split
shadowsplit update          # آپدیت به آخرین نسخه بدون پاک شدن تنظیمات
shadowsplit uninstall       # حذف کامل و ایمن سرویس‌ها، بریج‌ها و فایل‌ها
shadowsplit panel info      # نمایش آدرس و اطلاعات پنل
```

<p align="center"><a href="#english">⬆️ Back to English</a> &nbsp;·&nbsp; <a href="PANEL-FA.md">📗 ادامه در راهنمای جامع تصویری پنل</a></p>

</div>
