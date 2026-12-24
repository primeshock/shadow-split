"""Strict, hardened parsers & sanitizers for WireGuard (.conf) and OpenVPN (.ovpn) profiles.

Pure functions, stdlib only. Nothing here touches the filesystem or OS.
Fixes all known conversion instability & security issues from standalone ShadowBridge:
- WireGuard: rejects empty Address, accepts MTU=auto, unquotes values, accepts trailing-dot
  FQDNs, defaults PersistentKeepalive=25 to prevent NAT/CGNAT expiry, warns on split
  AllowedIPs & IPv4/IPv6 mismatches.
- OpenVPN: blocks `setenv`, `http-proxy-user-pass`, `capath` (closes root RCE & file read);
  strips (instead of hard-rejecting) common Linux provider directives (`script-security`,
  `up`, `down`, `up-restart`, `route-up`, `inactive`, `ping-exit`); rejects `dev tap`;
  strips inline `#`/`;` comments; supports `<auth-user-pass>` & `<connection>` blocks;
  preserves resolved `auth-user-pass <file>` credentials; detects encrypted `<key>` blocks;
  supports `--`-prefixed directives in `detect_kind()`.
"""
from __future__ import annotations

import base64
import binascii
import ipaddress
import re
from dataclasses import dataclass, field
from typing import Callable, Dict, List, Optional, Tuple

MAX_CONF_BYTES = 256 * 1024
DEFAULT_WG_MTU = 1380
DEFAULT_WG_KEEPALIVE = 25


class ConfigError(ValueError):
    """Raised with one or more (line, message) problems."""

    def __init__(self, problems):
        self.problems = list(problems)
        super().__init__("; ".join(
            ("line %d: %s" % (ln, msg)) if ln else msg for ln, msg in self.problems))


@dataclass
class WGPeer:
    public_key: str
    preshared_key: Optional[str] = None
    endpoint: Optional[str] = None
    allowed_ips: List[str] = field(default_factory=list)
    keepalive: int = DEFAULT_WG_KEEPALIVE


@dataclass
class WGConfig:
    private_key: str
    addresses: List[str]
    dns: List[str]
    mtu: int
    peers: List[WGPeer]
    warnings: List[str] = field(default_factory=list)

    @property
    def has_v6(self) -> bool:
        return any(":" in a for a in self.addresses)

    @property
    def has_v4(self) -> bool:
        return any(":" not in a for a in self.addresses)

    @property
    def endpoint(self) -> str:
        for p in self.peers:
            if p.endpoint:
                return p.endpoint
        return ""

    def setconf_text(self) -> str:
        """Text for `wg setconf` (no wg-quick-only keys)."""
        out = ["[Interface]", "PrivateKey = " + self.private_key]
        for p in self.peers:
            out += ["", "[Peer]", "PublicKey = " + p.public_key]
            if p.preshared_key:
                out.append("PresharedKey = " + p.preshared_key)
            if p.endpoint:
                out.append("Endpoint = " + p.endpoint)
            out.append("AllowedIPs = " + ", ".join(p.allowed_ips or ["0.0.0.0/0", "::/0"]))
            if p.keepalive:
                out.append("PersistentKeepalive = %d" % p.keepalive)
        return "\n".join(out) + "\n"


def _check_text(text) -> str:
    if isinstance(text, bytes):
        try:
            text = text.decode("utf-8")
        except UnicodeDecodeError:
            raise ConfigError([(0, "file is not valid UTF-8 text")])
    if not isinstance(text, str):
        raise ConfigError([(0, "config must be text")])
    if len(text.encode("utf-8")) > MAX_CONF_BYTES:
        raise ConfigError([(0, "config is larger than %d KiB" % (MAX_CONF_BYTES // 1024))])
    if "\x00" in text:
        raise ConfigError([(0, "config contains NUL bytes")])
    return text.lstrip("\ufeff").replace("\r\n", "\n").replace("\r", "\n")


def _unquote(v: str) -> str:
    v = v.strip()
    if len(v) >= 2 and v[0] == v[-1] and v[0] in ("'", '"'):
        return v[1:-1].strip()
    return v


def _valid_key(v: str) -> bool:
    try:
        return len(base64.b64decode(v, validate=True)) == 32
    except (binascii.Error, ValueError):
        return False


def _split_list(v: str) -> List[str]:
    return [_unquote(x) for x in v.split(",") if _unquote(x)]


def _valid_host(h: str) -> bool:
    h = h.rstrip(".")
    if not h:
        return False
    if re.fullmatch(r"[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?", h) is None:
        return False
    return ".." not in h


def split_endpoint(ep: str) -> Optional[Tuple[str, int]]:
    """'host:port' | '[v6]:port' -> (host, port) or None."""
    ep = _unquote(ep)
    m = re.fullmatch(r"\[([0-9A-Fa-f:.]+)\]:(\d{1,5})", ep) or re.fullmatch(r"([^\s:\[\]]+):(\d{1,5})", ep)
    if not m:
        return None
    host, port = m.group(1), int(m.group(2))
    if not 1 <= port <= 65535:
        return None
    if ":" in host:
        try:
            ipaddress.IPv6Address(host)
        except ValueError:
            return None
    else:
        try:
            ipaddress.IPv4Address(host)
        except ValueError:
            if not _valid_host(host):
                return None
    return host, port


_WG_IGNORED = {"preup", "postup", "predown", "postdown", "saveconfig", "table", "fwmark", "listenport", "jc", "jmin", "jmax", "s1", "s2", "h1", "h2", "h3", "h4"}
_WG_IFACE = {"privatekey", "address", "dns", "mtu"} | _WG_IGNORED
_WG_PEER = {"publickey", "presharedkey", "endpoint", "allowedips", "persistentkeepalive"}


def parse_wireguard(text) -> WGConfig:
    text = _check_text(text)
    errs: List = []
    warns: List[str] = []
    iface: Dict[str, str] = {}
    peers: List[Dict[str, str]] = []
    cur = None
    seen_iface = False
    for n, raw in enumerate(text.split("\n"), 1):
        line = raw.split("#", 1)[0].split(";", 1)[0].strip()
        if not line:
            continue
        m = re.fullmatch(r"\[\s*([A-Za-z]+)\s*\]", line)
        if m:
            section = m.group(1).lower()
            if section == "interface":
                if seen_iface:
                    errs.append((n, "duplicate [Interface] section"))
                seen_iface = True
                cur = iface
            elif section == "peer":
                cur = {}
                peers.append(cur)
            else:
                errs.append((n, "unknown section [%s]" % m.group(1)))
                cur = None
            continue
        if "=" not in line:
            errs.append((n, "expected 'Key = Value'"))
            continue
        if cur is None:
            errs.append((n, "key outside of a known section"))
            continue
        k, v = (x.strip() for x in line.split("=", 1))
        kl = k.lower()
        v = _unquote(v)
        allowed = _WG_IFACE if cur is iface else _WG_PEER
        if kl not in allowed:
            errs.append((n, "unknown key '%s'" % k))
            continue
        if kl in _WG_IGNORED:
            warns.append("line %d: '%s' is ignored (Shadow Split manages the namespace itself)" % (n, k))
            continue
        if kl in cur and kl not in ("address", "dns", "allowedips"):
            errs.append((n, "duplicate key '%s'" % k))
            continue
        cur[kl] = (cur[kl] + "," + v) if (kl in cur and v) else (cur.get(kl, "") or v)
        cur["_ln_" + kl] = n  # type: ignore[assignment]

    def ln(d, k):
        return d.get("_ln_" + k, 0)

    pk = iface.get("privatekey", "")
    if not pk:
        errs.append((0, "[Interface] PrivateKey is missing"))
    elif not _valid_key(pk):
        errs.append((ln(iface, "privatekey"), "PrivateKey is not a valid 32-byte base64 key"))

    addrs = []
    for a in _split_list(iface.get("address", "")):
        try:
            ipaddress.ip_interface(a)
            addrs.append(a)
        except ValueError:
            errs.append((ln(iface, "address"), "invalid Address '%s'" % a))
    if not addrs:
        errs.append((ln(iface, "address"), "[Interface] Address is missing or empty"))

    has_v4 = any(":" not in a for a in addrs)
    has_v6 = any(":" in a for a in addrs)

    dns = []
    for d in _split_list(iface.get("dns", "")):
        try:
            ip = ipaddress.ip_address(d)
            if ip.version == 6 and not has_v6:
                warns.append("IPv6 DNS server '%s' ignored on IPv4-only WireGuard tunnel" % d)
                continue
            if ip.version == 4 and not has_v4:
                warns.append("IPv4 DNS server '%s' ignored on IPv6-only WireGuard tunnel" % d)
                continue
            dns.append(d)
        except ValueError:
            warns.append("DNS search domain '%s' ignored" % d)

    mtu = DEFAULT_WG_MTU
    if "mtu" in iface:
        mv = iface["mtu"].strip().lower()
        if mv in ("", "auto"):
            mtu = DEFAULT_WG_MTU
        elif mv.isdigit() and 576 <= int(mv) <= 1500:
            mtu = int(mv)
        else:
            errs.append((ln(iface, "mtu"), "MTU must be 'auto' or a number between 576 and 1500"))

    if not peers:
        errs.append((0, "no [Peer] section"))

    out_peers = []
    seen_default_v4 = 0
    seen_default_v6 = 0
    for p in peers:
        pub = p.get("publickey", "")
        if not _valid_key(pub):
            errs.append((ln(p, "publickey"), "PublicKey is missing or not a valid 32-byte base64 key"))
            continue
        psk = p.get("presharedkey")
        if psk and not _valid_key(psk):
            errs.append((ln(p, "presharedkey"), "PresharedKey is not a valid 32-byte base64 key"))
        ep = p.get("endpoint")
        if ep:
            sp = split_endpoint(ep)
            if not sp:
                errs.append((ln(p, "endpoint"), "invalid Endpoint '%s' (expected host:port)" % ep))
            else:
                ep = ("[%s]:%d" % (sp[0], sp[1])) if ":" in sp[0] else ("%s:%d" % (sp[0].rstrip("."), sp[1]))
        aips = []
        for a in _split_list(p.get("allowedips", "")):
            try:
                net = ipaddress.ip_network(a, strict=False)
                aips.append(str(net))
                if str(net) == "0.0.0.0/0":
                    seen_default_v4 += 1
                elif str(net) == "::/0":
                    seen_default_v6 += 1
            except ValueError:
                errs.append((ln(p, "allowedips"), "invalid AllowedIPs entry '%s'" % a))
        if not aips:
            aips = (["0.0.0.0/0"] if has_v4 else []) + (["::/0"] if has_v6 else [])
            if "0.0.0.0/0" in aips:
                seen_default_v4 += 1
            if "::/0" in aips:
                seen_default_v6 += 1
        # Default PersistentKeepalive=25 prevents NAT/CGNAT mapping expiry on idle links.
        ka = DEFAULT_WG_KEEPALIVE
        if "persistentkeepalive" in p:
            v = p["persistentkeepalive"].strip()
            if v.lower() == "off":
                ka = 0
            elif v.isdigit() and int(v) <= 65535:
                ka = int(v)
            else:
                errs.append((ln(p, "persistentkeepalive"), "invalid PersistentKeepalive"))
        out_peers.append(WGPeer(pub, psk, ep, aips, ka))

    if out_peers:
        if has_v4 and seen_default_v4 == 0:
            warns.append("AllowedIPs does not include 0.0.0.0/0; non-matching IPv4 destinations will be dropped by WireGuard")
        if has_v6 and seen_default_v6 == 0:
            warns.append("AllowedIPs does not include ::/0; IPv6 destinations outside AllowedIPs will be dropped")
        if seen_default_v4 > 1 or seen_default_v6 > 1:
            warns.append("multiple [Peer] sections declare a default route; kernel WireGuard only keeps the last peer")

    if errs:
        raise ConfigError(errs)
    return WGConfig(pk, addrs, dns, mtu, out_peers, warns)


# ---------------------------------------------------------------- OpenVPN

# Directives stripped safely with a warning (Shadow Split owns device, routing, DNS, scripts, lifecycle).
_OVPN_DROP = {
    "redirect-gateway", "redirect-private", "route-noexec", "ifconfig-noexec", "route-nopull",
    "daemon", "log", "log-append", "syslog", "writepid", "status", "status-version", "echo",
    "management", "management-client", "management-query-passwords", "management-hold",
    "management-signal", "management-forget-disconnect", "management-log-cache",
    "management-up-down", "management-external-key", "management-client-auth",
    "dev", "dev-type", "dev-node", "persist-tun", "persist-key", "user", "group", "mlock",
    "route-delay", "route-method", "block-outside-dns", "register-dns", "ip-win32",
    "win-sys", "dhcp-renew", "dhcp-release", "tap-sleep", "show-net-up", "pause-exit",
    "ifconfig-nowarn", "suppress-timestamps",
    # Common provider Linux hook directives: strip rather than rejecting Proton/Mullvad/Nord/Surfshark profiles.
    "script-security", "up", "down", "up-restart", "down-pre", "route-up", "route-pre-down",
    # Lifecycle directives that would unexpectedly exit openvpn on idle/timeout.
    "inactive", "ping-exit",
}
# Directives that execute arbitrary code, alter process env, or read arbitrary host files: hard reject.
_OVPN_DANGEROUS = {
    "ipchange", "client-connect", "client-disconnect", "learn-address",
    "tls-verify", "auth-user-pass-verify", "plugin", "config", "cd", "chroot",
    "setenv", "setenv-safe", "tls-export-cert", "tmp-dir", "engine",
    "ca-hook", "ifconfig-exec", "iproute", "openssl-engine",
    "http-proxy-user-pass", "capath",
}
# Directives whose argument is a file we inline (or reject without a resolver).
_OVPN_FILE_DIRECTIVES = {
    "ca", "cert", "key", "dh", "tls-auth", "tls-crypt", "tls-crypt-v2", "pkcs12",
    "crl-verify", "extra-certs", "secret", "askpass", "auth-user-pass",
}
_OVPN_BLOCKS = {
    "ca", "cert", "key", "dh", "tls-auth", "tls-crypt", "tls-crypt-v2", "pkcs12",
    "crl-verify", "extra-certs", "secret", "auth-user-pass", "connection",
}
_LEGACY_CIPHERS = ("BF-CBC", "DES", "RC2", "CAST", "RC4", "IDEA", "3DES", "DES-EDE")

Resolver = Callable[[str], str]


@dataclass
class OVPNConfig:
    text: str                         # sanitized profile
    remotes: List[str]                # "host port proto"
    proto: str
    needs_auth: bool
    warnings: List[str]
    inline_creds: Optional[Tuple[str, str]] = None
    legacy_cipher: Optional[str] = None
    has_data_ciphers: bool = False

    @property
    def endpoint(self) -> str:
        return self.remotes[0] if self.remotes else ""


def _tokenize(line: str) -> List[str]:
    """Tokenize an OpenVPN directive line, stopping at unquoted `#` or `;` comments."""
    toks, cur, q, esc = [], "", None, False
    for ch in line:
        if esc:
            cur += ch
            esc = False
        elif ch == "\\" and q != "'":
            esc = True
        elif q:
            if ch == q:
                q = None
            else:
                cur += ch
        elif ch in "#;":
            break
        elif ch in "\"'":
            q = ch
        elif ch.isspace():
            if cur:
                toks.append(cur)
                cur = ""
        else:
            cur += ch
    if cur:
        toks.append(cur)
    return toks


def _extract_auth_pair(content: str) -> Optional[Tuple[str, str]]:
    lines = [x.strip() for x in content.replace("\r\n", "\n").split("\n") if x.strip()]
    if len(lines) >= 2:
        return lines[0], lines[1]
    return None


def parse_openvpn(text, resolver: Optional[Resolver] = None) -> OVPNConfig:
    """Sanitize an OpenVPN profile. `resolver(path)` may supply referenced
    files (they get inlined); without it, external file references are an error."""
    text = _check_text(text)
    errs: List = []
    warns: List[str] = []
    out: List[str] = []
    remotes: List[str] = []
    proto = "udp"
    needs_auth = False
    inline_creds: Optional[Tuple[str, str]] = None
    has_client = False
    legacy_cipher: Optional[str] = None
    has_data_ciphers = False
    lines = text.split("\n")
    i = 0
    seen_block: Dict[str, bool] = {}

    def handle_directive(n: int, toks: List[str], in_connection: bool = False):
        nonlocal proto, needs_auth, inline_creds, has_client, legacy_cipher, has_data_ciphers
        d = toks[0].lower().lstrip("-")
        args = toks[1:]
        if d in _OVPN_DANGEROUS:
            errs.append((n, "'%s' runs external code or alters process environment; Shadow Split refuses such profiles" % d))
            return
        if d in ("dev", "dev-type") and args:
            val = args[0].lower()
            if val == "tap" or val.startswith("tap"):
                errs.append((n, "TAP (L2 Ethernet) profiles are not supported; use a TUN (L3) OpenVPN profile"))
                return
            warns.append("line %d: '%s' removed (Shadow Split manages the TUN device)" % (n, d))
            return
        if d in _OVPN_DROP:
            warns.append("line %d: '%s' removed (Shadow Split controls it)" % (n, d))
            return
        if d == "client" or d == "pull":
            has_client = True
        if d == "remote" and args:
            host = args[0]
            port = args[1] if len(args) > 1 else "1194"
            pr = (args[2] if len(args) > 2 else None)
            if not port.isdigit() or not 1 <= int(port) <= 65535:
                errs.append((n, "invalid remote port '%s'" % port))
                return
            if pr and not pr.lower().startswith(("udp", "tcp")):
                errs.append((n, "invalid remote proto '%s'" % pr))
                return
            remotes.append("%s %s%s" % (host, port, (" " + pr) if pr else ""))
            if in_connection:
                out.append(" ".join(_quote(t) for t in toks))
                return
        if d == "proto" and args:
            p0 = args[0].lower()
            if p0.startswith("tcp"):
                proto = "tcp"
            elif p0.startswith("udp"):
                proto = "udp"
            else:
                errs.append((n, "unsupported proto '%s'" % args[0]))
                return
            if in_connection:
                out.append(" ".join(_quote(t) for t in toks))
                return
        if d == "data-ciphers":
            has_data_ciphers = True
        if d == "cipher" and args:
            legacy_cipher = args[0]
        if d in ("cipher", "data-ciphers", "data-ciphers-fallback") and args:
            if any(c in args[0].upper() for c in _LEGACY_CIPHERS):
                warns.append("line %d: legacy cipher '%s' is weak and may be rejected by OpenVPN 2.6+" % (n, args[0]))
        if d in _OVPN_FILE_DIRECTIVES:
            if d == "auth-user-pass":
                needs_auth = True
                if not args:
                    return  # credentials supplied via bridge vpn-auth.txt
            if not args:
                errs.append((n, "'%s' needs a file or an inline <%s> block" % (d, d)))
                return
            if resolver is None:
                errs.append((n, "'%s' references file '%s'; paste the file content as an inline <%s> block" % (d, args[0], d)))
                return
            try:
                content = resolver(args[0])
            except Exception as e:  # noqa: BLE001
                errs.append((n, "cannot read '%s': %s" % (args[0], e)))
                return
            if d == "auth-user-pass":
                pair = _extract_auth_pair(content)
                if pair:
                    inline_creds = pair
                    warns.append("line %d: credentials file inlined and stored privately" % n)
                else:
                    errs.append((n, "credentials file '%s' must contain username on line 1 and password on line 2" % args[0]))
                return
            if d == "tls-auth" and len(args) > 1:
                out.append("key-direction " + args[1])
            out.append("<%s>" % d)
            out.extend(content.replace("\r\n", "\n").rstrip("\n").split("\n"))
            out.append("</%s>" % d)
            return
        if not in_connection:
            out.append(" ".join(_quote(t) for t in toks))
        else:
            out.append(" ".join(_quote(t) for t in toks))

    while i < len(lines):
        n = i + 1
        raw = lines[i]
        i += 1
        s = raw.strip()
        if not s or s[0] in "#;":
            continue
        bm = re.fullmatch(r"<\s*([A-Za-z0-9-]+)\s*>", s)
        if bm:
            tag = bm.group(1).lower()
            body: List[str] = []
            closed = False
            start = n
            while i < len(lines):
                b = lines[i]
                i += 1
                if re.fullmatch(r"\s*</\s*%s\s*>\s*" % re.escape(tag), b, re.I):
                    closed = True
                    break
                body.append(b)
            if not closed:
                errs.append((start, "unclosed <%s> block" % tag))
                continue
            if tag not in _OVPN_BLOCKS:
                errs.append((start, "unsupported inline block <%s>" % tag))
                continue
            if tag == "auth-user-pass":
                needs_auth = True
                pair = _extract_auth_pair("\n".join(body))
                if pair:
                    inline_creds = pair
                    warns.append("line %d: inline <auth-user-pass> extracted to private credentials file" % start)
                else:
                    errs.append((start, "<auth-user-pass> must have username on line 1 and password on line 2"))
                continue
            if tag == "connection":
                out.append("<connection>")
                for idx, bl in enumerate(body, start + 1):
                    bs = bl.strip()
                    if not bs or bs[0] in "#;":
                        continue
                    bt = _tokenize(bs)
                    if bt:
                        handle_directive(idx, bt, in_connection=True)
                out.append("</connection>")
                continue
            seen_block[tag] = True
            if tag == "key":
                joined = "\n".join(body)
                if "ENCRYPTED" in joined or "Proc-Type: 4,ENCRYPTED" in joined:
                    errs.append((start, "<key> block is passphrase-encrypted; decrypt the key before importing"))
                    continue
                if "PRIVATE KEY" not in joined:
                    errs.append((start, "<key> block has no PRIVATE KEY"))
                    continue
            out.append("<%s>" % tag)
            out.extend(b.rstrip() for b in body)
            out.append("</%s>" % tag)
            continue
        toks = _tokenize(s)
        if not toks:
            continue
        handle_directive(n, toks, in_connection=False)

    if not remotes:
        errs.append((0, "no 'remote' line found"))
    if not has_client and not seen_block.get("secret"):
        warns.append("no 'client' directive; assuming a client profile")
    if "ca" not in seen_block and not any(l.startswith("<ca>") for l in out) and not seen_block.get("pkcs12"):
        warns.append("no CA certificate found in the profile")
    if errs:
        raise ConfigError(errs)
    return OVPNConfig(
        text="\n".join(out) + "\n",
        remotes=remotes,
        proto=proto,
        needs_auth=needs_auth,
        warnings=warns,
        inline_creds=inline_creds,
        legacy_cipher=legacy_cipher,
        has_data_ciphers=has_data_ciphers,
    )


def _quote(t: str) -> str:
    if re.search(r"[\s\"'\\]", t):
        return '"' + t.replace("\\", "\\\\").replace('"', '\\"') + '"'
    return t


def detect_kind(text) -> str:
    """'wireguard' | 'openvpn' | raise ConfigError."""
    t = _check_text(text)
    if re.search(r"^\s*\[\s*Interface\s*\]", t, re.I | re.M):
        return "wireguard"
    if re.search(r"^\s*(?:--)?(remote|client|dev|proto)\b", t, re.I | re.M) or "<ca>" in t or "<connection>" in t:
        return "openvpn"
    raise ConfigError([(0, "unrecognized config: neither a WireGuard [Interface] file nor an OpenVPN profile")])
