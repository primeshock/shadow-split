"""Hardened OpenVPN `--up` / `--up-restart` hook for Shadow Split bridges.

Fixes every root cause of OpenVPN adapter failures:
1. Moves `dev` into `ssb-<slug>` idempotently (works on both initial connect and `--up-restart`).
2. Flushes stale global IPv4/IPv6 addresses before assigning the new pushed IP so
   dynamic-IP reconnects never leave an old primary source address stuck on the adapter.
3. Honors configured/auto-tuned `meta["mtu"]` instead of resetting back to `tun_mtu`.
4. Uses L3 `default dev <dev>` routing (no `via`), avoiding `/32` IPv4 and `/128` IPv6 crashes.
5. Parses `dhcp-option DNS` / `DNS6` case-insensitively in sorted `foreign_option_N` order.
6. Writes a world-readable `resolv.conf` (`0644`) and atomic readiness marker.
"""
import ipaddress
import json
import os
import sys
import time

from . import paths as P
from .vpn import ipns, log, setup_routes, sh, write_resolv


def parse_pushed_dns(env):
    """Extract DNS server IPs from OpenVPN `foreign_option_N` env vars in numeric order."""
    items = []
    for k, v in env.items():
        if k.startswith("foreign_option_"):
            suffix = k[len("foreign_option_"):]
            idx = int(suffix) if suffix.isdigit() else 999999
            items.append((idx, v))
    items.sort(key=lambda x: x[0])
    dns = []
    for _, v in items:
        p = v.split()
        if len(p) >= 3 and p[0].lower() == "dhcp-option" and p[1].upper() in ("DNS", "DNS6"):
            try:
                ipaddress.ip_address(p[2])
                if p[2] not in dns:
                    dns.append(p[2])
            except ValueError:
                pass
    return dns


def parse_ipv4_prefixlen(netmask):
    """Parse dotted netmask or integer prefix length safely, defaulting to /32 on invalid input."""
    if not netmask:
        return 32
    s = str(netmask).strip()
    if s.isdigit():
        n = int(s)
        return n if 0 <= n <= 32 else 32
    try:
        return ipaddress.ip_network("0.0.0.0/" + s).prefixlen
    except ValueError:
        return 32


def resolve_mtu(name, env):
    """Honor persisted bridge meta['mtu'] if set; otherwise use OpenVPN's tun_mtu."""
    try:
        with open(P.bridge_file(name, "meta.json"), encoding="utf-8") as f:
            meta = json.load(f)
        m = int(meta.get("mtu") or 0)
        if 576 <= m <= 1500:
            return m
    except Exception:
        pass
    try:
        m = int(env.get("tun_mtu") or 1500)
        if 576 <= m <= 1500:
            return m
    except ValueError:
        pass
    return 1500


def main(argv, env=None):
    env = env if env is not None else os.environ
    if not argv:
        return 2
    name = P.validate_name(argv[0])
    ns = P.ns_name(name)
    dev = env.get("dev") or (argv[1] if len(argv) > 1 else P.tun_iface(name))
    mtu = resolve_mtu(name, env)

    local = (env.get("ifconfig_local") or "").strip()
    netmask = (env.get("ifconfig_netmask") or "").strip()
    remote = (env.get("ifconfig_remote") or "").strip()
    v6 = (env.get("ifconfig_ipv6_local") or "").strip()
    v6_bits = (env.get("ifconfig_ipv6_netbits") or "64").strip()
    if not v6_bits.isdigit() or not (1 <= int(v6_bits) <= 128):
        v6_bits = "64"

    # Move adapter into VPN namespace if not already moved (safe on --up-restart).
    if sh(["ip", "-n", ns, "link", "show", "dev", dev], check=False).returncode != 0:
        sh(["ip", "link", "set", "dev", dev, "netns", ns])

    # Flush stale global addresses before applying pushed IPs so dynamic reconnects never blackhole.
    if local:
        ipns(ns, "-4", "addr", "flush", "dev", dev, "scope", "global", check=False)
        if netmask:
            plen = parse_ipv4_prefixlen(netmask)
            ipns(ns, "addr", "replace", "%s/%d" % (local, plen), "dev", dev)
        else:
            ipns(ns, "addr", "replace", local, "peer", remote or local, "dev", dev)
    if v6:
        ipns(ns, "-6", "addr", "flush", "dev", dev, "scope", "global", check=False)
        ipns(ns, "-6", "addr", "replace", "%s/%s" % (v6, v6_bits), "dev", dev)

    ipns(ns, "link", "set", dev, "mtu", str(mtu), "up")
    setup_routes(ns, dev, mtu, has_v4=bool(local), has_v6=bool(v6))

    dns = parse_pushed_dns(env)
    write_resolv(name, dns)

    os.makedirs(P.bridge_run_dir(), mode=0o755, exist_ok=True)
    ready = P.bridge_ready_file(name)
    tmp = ready + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump({"iface": dev, "mtu": mtu, "v4": local, "v6": v6, "dns": dns, "ts": int(time.time())}, f)
    os.chmod(tmp, 0o644)
    os.replace(tmp, ready)

    log("openvpn adapter %s configured in %s (v4=%s v6=%s mtu=%d dns=%s)" % (
        dev, ns, local or "-", v6 or "-", mtu, ",".join(dns) or "fallback"))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
