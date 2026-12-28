"""Centralized internal BridgeManager for Shadow Split.

Owns:
- Bridge configuration storage (`/etc/shadow-split/bridges/<name>/`, index `bridges.json`)
- Conflict-free loopback port allocation (checked against bridges, tunnels, and live OS bind)
- Systemd unit / drop-in reconciliation (`shadow-split-bridge@*`, `shadow-split-bridge-socks@*`)
- Non-blocking per-bridge health verification & recovery (never holds global lock across I/O!)
- Real end-to-end verification through the local SOCKS5 port (SOCKS5 + TCP/TLS + DNS)
- Clean tunnel <-> bridge bindings so "Connect via Bridge" wires automatically into
  Shadow Split's existing `uplink_mode="split"` + `uplink_proxy="127.0.0.1:<port>"`.
"""
import json
import os
import secrets
import shutil
import socket
import subprocess
import threading
import time

from . import confparse, health, paths as P, socksclient, units, vpn

DEFAULT_PROBE_TARGETS = ["1.1.1.1:443", "8.8.8.8:443"]
LB_MODES = ("failover", "latency", "fastest", "rr", "lc", "weighted", "aggregate")
DEFAULT_LB = {
    "enabled": False,
    "bind": "127.0.0.1",
    "port": P.DEFAULT_LB_PORT,
    "mode": "failover",
    "sticky": False,
    "kill_on_down": True,
    "attempts": 3,
    "dial_ms": 8000,
    "total_ms": 20000,
}


class BridgeError(RuntimeError):
    pass


def _atomic_write(path, text, mode=0o600):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp.%d" % os.getpid()
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def _port_free_on_host(port, bind="127.0.0.1"):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind((bind, int(port)))
        return True
    except OSError:
        return False
    finally:
        s.close()


class SystemdBackend:
    """Thin backend wrapper over systemctl + socksd ctl socket (stubbable in tests)."""

    def __init__(self, systemctl=None):
        self.systemctl = systemctl or os.environ.get("SHADOW_SYSTEMCTL", "systemctl")

    def _sc(self, *args, check=False, timeout=30):
        try:
            r = subprocess.run([self.systemctl] + list(args), capture_output=True, text=True, timeout=timeout)
            if check and r.returncode != 0:
                raise BridgeError("systemctl %s failed: %s" % (" ".join(args), (r.stderr or r.stdout).strip()[:200]))
            return r.returncode, (r.stdout or "").strip(), (r.stderr or "").strip()
        except FileNotFoundError:
            return 127, "", "systemctl not found"
        except subprocess.TimeoutExpired:
            return 124, "", "systemctl timeout"

    def daemon_reload(self):
        self._sc("daemon-reload")

    def enable_start(self, unit, check=False):
        return self._sc("enable", "--now", unit, check=check)

    def restart(self, unit, check=False):
        return self._sc("restart", unit, check=check)

    def stop_disable(self, unit):
        return self._sc("disable", "--now", unit, check=False)

    def reset_failed(self, unit):
        return self._sc("reset-failed", unit, check=False)

    def is_active(self, unit):
        rc, out, _ = self._sc("is-active", unit, check=False)
        return out if out else ("active" if rc == 0 else "inactive")

    def ctl_path(self, path, payload, timeout=6.0):
        if not os.path.exists(path):
            return None
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(timeout)
        try:
            s.connect(path)
            s.sendall((json.dumps(payload) + "\n").encode("utf-8"))
            buf = b""
            while b"\n" not in buf and len(buf) < 1 << 20:
                c = s.recv(65536)
                if not c:
                    break
                buf += c
            line = buf.split(b"\n", 1)[0].strip()
            return json.loads(line.decode("utf-8")) if line else None
        except Exception:
            return None
        finally:
            s.close()

    def ctl(self, name, payload, timeout=6.0):
        return self.ctl_path(P.bridge_ctl(name), payload, timeout=timeout)

    def link_exists(self, name, iface):
        try:
            r = subprocess.run(["ip", "-n", P.ns_name(name), "link", "show", "dev", iface],
                               capture_output=True, text=True, timeout=5)
            return r.returncode == 0
        except Exception:
            return False


class BridgeManager:
    """Thread-safe, non-blocking manager for Shadow Split's integrated WireGuard/OpenVPN bridges."""

    def __init__(self, backend=None, extra_used_ports_fn=None, verify_fn=None):
        self.be = backend or SystemdBackend()
        self._extra_used_ports_fn = extra_used_ports_fn
        self._verify_fn = verify_fn or socksclient.verify_endpoint
        self._lock = threading.RLock()
        self._health = {}      # name -> health.Health
        self._ladder = {}      # name -> health.Ladder
        self._runtime = {}     # name -> dict(last_probe, ms, exit_ip, verified, error, socks_ok, tcp_ok, tls_ok, dns_ok)
        self._lb_runtime = {}  # last LB probe / stats snapshot
        self._in_flight = set()

    # ---- Index & persistence

    def _load_index(self):
        p = P.bridges_index()
        base = {"version": 1, "bindings": {}, "lb": dict(DEFAULT_LB)}
        if not os.path.isfile(p):
            return base
        try:
            with open(p, encoding="utf-8") as f:
                d = json.load(f)
            if not isinstance(d, dict):
                return base
            d.setdefault("version", 1)
            d.setdefault("bindings", {})
            lb = dict(DEFAULT_LB)
            if isinstance(d.get("lb"), dict):
                lb.update(d["lb"])
            d["lb"] = lb
            return d
        except Exception:
            return base

    def _save_index(self, idx):
        _atomic_write(P.bridges_index(), json.dumps(idx, indent=2, sort_keys=True) + "\n", mode=0o600)

    def _read_meta(self, name):
        p = P.bridge_file(name, "meta.json")
        if not os.path.isfile(p):
            return None
        with open(p, encoding="utf-8") as f:
            return json.load(f)

    def _write_meta(self, name, meta):
        _atomic_write(P.bridge_file(name, "meta.json"), json.dumps(meta, indent=2, sort_keys=True) + "\n", mode=0o600)

    def _list_names(self):
        bd = P.bridges_dir()
        if not os.path.isdir(bd):
            return []
        out = []
        for entry in sorted(os.listdir(bd)):
            if os.path.isfile(os.path.join(bd, entry, "meta.json")):
                out.append(entry)
        return out

    def _state_obj(self, name):
        with self._lock:
            if name not in self._health:
                self._health[name] = health.Health()
            if name not in self._ladder:
                self._ladder[name] = health.Ladder()
            return self._health[name], self._ladder[name]

    # ---- Port allocation & conflict checks

    def used_ports(self, exclude_bridge=None):
        used = set()
        for nm in self._list_names():
            if nm == exclude_bridge:
                continue
            m = self._read_meta(nm)
            if m and m.get("port"):
                used.add(int(m["port"]))
        if exclude_bridge != P.LB_NAME:
            lb = self._load_index().get("lb") or {}
            if lb.get("enabled") and lb.get("port"):
                used.add(int(lb["port"]))
        if self._extra_used_ports_fn:
            try:
                used |= set(int(p) for p in self._extra_used_ports_fn() if p)
            except Exception:
                pass
        return used

    def allocate_port(self, preferred=None, bind="127.0.0.1", exclude_bridge=None):
        used = self.used_ports(exclude_bridge=exclude_bridge)
        if preferred is not None:
            p = int(preferred)
            if not (1024 <= p <= 65535):
                raise BridgeError("bridge port must be between 1024 and 65535")
            if p in used:
                raise BridgeError("port %d is already allocated to another bridge or tunnel" % p)
            if not _port_free_on_host(p, bind):
                raise BridgeError("TCP port %d is already in use on %s" % (p, bind))
            return p
        for p in range(P.BRIDGE_PORT_MIN, P.BRIDGE_PORT_MAX + 1):
            if p not in used and _port_free_on_host(p, bind):
                return p
        raise BridgeError("no free local port available in %d-%d" % (P.BRIDGE_PORT_MIN, P.BRIDGE_PORT_MAX))

    # ---- Systemd reconciliation

    def _write_dropins(self, name, meta):
        ud = P.unit_dir()
        sock_dir = os.path.join(ud, P.socks_socket_unit(name) + ".d")
        svc_dir = os.path.join(ud, P.socks_service_unit(name) + ".d")
        os.makedirs(sock_dir, mode=0o755, exist_ok=True)
        os.makedirs(svc_dir, mode=0o755, exist_ok=True)
        _atomic_write(
            os.path.join(sock_dir, "10-listen.conf"),
            units.listen_dropin(name, meta.get("bind", "127.0.0.1"), int(meta["port"])),
            mode=0o644,
        )
        auth_file = P.bridge_file(name, "socks-auth")
        if not os.path.isfile(auth_file):
            auth_file = None
        _atomic_write(
            os.path.join(svc_dir, "10-bridge.conf"),
            units.socks_service_dropin(name, auth_file=auth_file),
            mode=0o644,
        )
        # Ensure templates exist and self-heal old templates that set ProtectSystem=strict on bridge@.service
        # (which put ip netns add into a private MS_SLAVE mount namespace, causing EINVAL in socks@.service).
        vpn_tpl = os.path.join(ud, "shadow-split-bridge@.service")
        need_tpl = not os.path.isfile(vpn_tpl)
        if not need_tpl:
            try:
                with open(vpn_tpl, encoding="utf-8") as f:
                    if "ProtectSystem=strict" in f.read():
                        need_tpl = True
            except OSError:
                need_tpl = True
        if need_tpl:
            units.install_templates(ud)

    def _remove_dropins(self, name):
        ud = P.unit_dir()
        for suffix in (P.socks_socket_unit(name) + ".d", P.socks_service_unit(name) + ".d"):
            shutil.rmtree(os.path.join(ud, suffix), ignore_errors=True)

    # ---- CRUD & Lifecycle

    def _parse_and_prepare(self, config_text, vpn_user="", vpn_pass=""):
        kind = confparse.detect_kind(config_text)
        if kind == "wireguard":
            parsed = confparse.parse_wireguard(config_text)
            sanitized = config_text.lstrip("\ufeff").replace("\r\n", "\n").replace("\r", "\n")
            return {
                "kind": "wireguard",
                "sanitized": sanitized,
                "endpoint": parsed.endpoint,
                "mtu": parsed.mtu,
                "warnings": parsed.warnings,
                "needs_auth": False,
                "creds": None,
                "has_v6": parsed.has_v6,
                "dns": parsed.dns,
            }
        parsed = confparse.parse_openvpn(config_text)
        creds = None
        if vpn_user or vpn_pass:
            if not vpn_user or not vpn_pass:
                raise BridgeError("both OpenVPN username and password are required")
            if "\n" in vpn_user or "\r" in vpn_user or "\n" in vpn_pass or "\r" in vpn_pass:
                raise BridgeError("OpenVPN credentials cannot contain newlines")
            creds = (vpn_user, vpn_pass)
        elif parsed.inline_creds:
            creds = parsed.inline_creds
        if parsed.needs_auth and not creds:
            raise BridgeError("this OpenVPN profile requires a username and password")
        return {
            "kind": "openvpn",
            "sanitized": parsed.text,
            "endpoint": parsed.endpoint,
            "mtu": 0,  # 0 = use OpenVPN tun_mtu unless overridden
            "warnings": parsed.warnings,
            "needs_auth": parsed.needs_auth,
            "creds": creds,
            "has_v6": False,
            "dns": [],
        }

    def create_bridge(self, name, config_text, vpn_user="", vpn_pass="", port=None, mtu=None,
                      weight=1, prio=10, in_lb=True, probe_targets=None, auto_start=True, verify=True, overwrite=False):
        name = P.validate_name(name)
        info = self._parse_and_prepare(config_text, vpn_user=vpn_user, vpn_pass=vpn_pass)
        weight = max(1, min(100, int(weight or 1)))
        prio = max(1, min(100, int(prio or 10)))
        with self._lock:
            existing = self._read_meta(name)
            if existing and not overwrite:
                raise BridgeError("bridge '%s' already exists" % name)
            bind = "127.0.0.1"
            if port is None and existing and existing.get("port"):
                alloc_port = int(existing["port"])
            else:
                alloc_port = self.allocate_port(preferred=port, bind=bind, exclude_bridge=name if existing else None)
            use_mtu = int(mtu) if mtu else int(info["mtu"] or 0)
            if use_mtu and not (576 <= use_mtu <= 1500):
                raise BridgeError("MTU must be between 576 and 1500")
            bdir = P.bridge_dir(name)
            os.makedirs(bdir, mode=0o700, exist_ok=True)
            _atomic_write(P.bridge_file(name, "profile"), info["sanitized"], mode=0o600)
            creds_file = P.bridge_file(name, "vpn-auth.txt")
            if info["creds"]:
                _atomic_write(creds_file, "%s\n%s\n" % info["creds"], mode=0o600)
            elif os.path.isfile(creds_file):
                os.unlink(creds_file)

            meta = {
                "name": name,
                "kind": info["kind"],
                "endpoint": info["endpoint"],
                "bind": bind,
                "port": alloc_port,
                "mtu": use_mtu,
                "weight": int((existing or {}).get("weight", weight)),
                "prio": int((existing or {}).get("prio", prio)),
                "in_lb": bool((existing or {}).get("in_lb", in_lb)),
                "needs_auth": info["needs_auth"],
                "has_creds": bool(info["creds"]),
                "warnings": info["warnings"],
                "probe_targets": list(probe_targets) if probe_targets else list(DEFAULT_PROBE_TARGETS),
                "desired": "up" if auto_start else "down",
                "created_at": (existing or {}).get("created_at", int(time.time())),
                "updated_at": int(time.time()),
            }
            self._write_meta(name, meta)
            self._write_dropins(name, meta)
            h, lad = self._state_obj(name)
            lad.reset()
            if auto_start:
                h.mark_starting(time.time())
            else:
                h.mark_stopped(time.time())

        self.be.daemon_reload()
        if auto_start:
            self.start_bridge(name, verify=verify)
        self._sync_front_ctl()
        return self.bridge_view(name)

    def update_bridge(self, name, weight=None, prio=None, in_lb=None, mtu=None, port=None, probe_targets=None):
        """Update per-bridge options (load balancer weight/priority/membership, MTU, port, probe targets)."""
        name = P.validate_name(name)
        need_restart = False
        with self._lock:
            meta = self._read_meta(name)
            if not meta:
                raise BridgeError("unknown bridge '%s'" % name)
            if weight is not None:
                w = int(weight)
                if not (1 <= w <= 100):
                    raise BridgeError("weight must be between 1 and 100")
                meta["weight"] = w
            if prio is not None:
                pr = int(prio)
                if not (1 <= pr <= 100):
                    raise BridgeError("priority must be between 1 and 100")
                meta["prio"] = pr
            if in_lb is not None:
                meta["in_lb"] = bool(in_lb)
            if mtu is not None:
                mval = int(mtu)
                if mval != 0 and not (576 <= mval <= 1500):
                    raise BridgeError("MTU must be 0 (auto) or between 576 and 1500")
                if mval != int(meta.get("mtu", 0)):
                    meta["mtu"] = mval
                    need_restart = True
            if port is not None and int(port) != int(meta.get("port", 0)):
                new_port = self.allocate_port(preferred=int(port), bind=meta.get("bind", "127.0.0.1"), exclude_bridge=name)
                meta["port"] = new_port
                need_restart = True
            if probe_targets is not None:
                clean = [str(t).strip() for t in probe_targets if str(t).strip() and ":" in str(t)]
                meta["probe_targets"] = clean or list(DEFAULT_PROBE_TARGETS)
            meta["updated_at"] = int(time.time())
            self._write_meta(name, meta)
            if need_restart:
                self._write_dropins(name, meta)
            was_up = meta.get("desired") == "up"
        if need_restart:
            self.be.daemon_reload()
            if was_up:
                self.restart_bridge(name, verify=False)
        self._sync_front_ctl()
        return self.bridge_view(name)

    def start_bridge(self, name, verify=True):
        name = P.validate_name(name)
        with self._lock:
            meta = self._read_meta(name)
            if not meta:
                raise BridgeError("unknown bridge '%s'" % name)
            meta["desired"] = "up"
            self._write_meta(name, meta)
            self._write_dropins(name, meta)
            h, lad = self._state_obj(name)
            lad.reset()
            h.mark_starting(time.time())

        self.be.daemon_reload()
        rc_sock, _, err_sock = self.be.enable_start(P.socks_socket_unit(name))
        rc_vpn, _, err_vpn = self.be.enable_start(P.vpn_unit(name))
        if rc_vpn != 0 and rc_vpn != 127:
            with self._lock:
                h.mark_error(time.time(), err_vpn or "VPN unit failed to start")
            raise BridgeError("failed to start %s: %s" % (P.vpn_unit(name), err_vpn))
        if rc_sock != 0 and rc_sock != 127:
            with self._lock:
                h.mark_error(time.time(), err_sock or "SOCKS socket failed to start")
            raise BridgeError("failed to start %s: %s" % (P.socks_socket_unit(name), err_sock))

        with self._lock:
            h.mark_connecting(time.time())

        if verify:
            self.verify_bridge(name)
        self._sync_front_ctl()
        return self.bridge_view(name)

    def stop_bridge(self, name):
        name = P.validate_name(name)
        with self._lock:
            meta = self._read_meta(name)
            if not meta:
                raise BridgeError("unknown bridge '%s'" % name)
            meta["desired"] = "down"
            self._write_meta(name, meta)
            h, lad = self._state_obj(name)
            lad.reset()
            h.mark_stopped(time.time())
            self._runtime.pop(name, None)

        self.be.stop_disable(P.socks_service_unit(name))
        self.be.stop_disable(P.socks_socket_unit(name))
        self.be.stop_disable(P.vpn_unit(name))
        self.be.reset_failed(P.vpn_unit(name))
        self.be.reset_failed(P.socks_service_unit(name))
        self._sync_front_ctl()
        return self.bridge_view(name)

    def restart_bridge(self, name, verify=True):
        name = P.validate_name(name)
        with self._lock:
            meta = self._read_meta(name)
            if not meta:
                raise BridgeError("unknown bridge '%s'" % name)
            h, lad = self._state_obj(name)
            lad.reset()
            h.mark_starting(time.time())
        self.be.restart(P.vpn_unit(name))
        self.be.restart(P.socks_socket_unit(name))
        if verify:
            self.verify_bridge(name)
        self._sync_front_ctl()
        return self.bridge_view(name)

    def delete_bridge(self, name, force=False):
        name = P.validate_name(name)
        with self._lock:
            idx = self._load_index()
            bound = [t for t, b in idx.get("bindings", {}).items() if b == name]
            if bound and not force:
                raise BridgeError("bridge '%s' is currently bound to tunnel(s): %s" % (name, ", ".join(bound)))
            for t in bound:
                idx["bindings"].pop(t, None)
            self._save_index(idx)

        self.be.stop_disable(P.socks_service_unit(name))
        self.be.stop_disable(P.socks_socket_unit(name))
        self.be.stop_disable(P.vpn_unit(name))
        self.be.reset_failed(P.vpn_unit(name))
        self.be.reset_failed(P.socks_service_unit(name))
        self._remove_dropins(name)
        self.be.daemon_reload()
        # Clean up any leftover namespace/interface if running on Linux.
        if os.path.isdir("/proc"):
            try:
                vpn.cleanup(name)
            except Exception:
                pass
        shutil.rmtree(P.bridge_dir(name), ignore_errors=True)
        with self._lock:
            self._health.pop(name, None)
            self._ladder.pop(name, None)
            self._runtime.pop(name, None)
        self._sync_front_ctl()
        return {"deleted": name, "unbound_tunnels": bound}

    # ---- Real end-to-end verification (never trusts process liveness alone!)

    def verify_bridge(self, name, timeout=9.0, dns_target=None):
        name = P.validate_name(name)
        with self._lock:
            meta = self._read_meta(name)
            if not meta:
                raise BridgeError("unknown bridge '%s'" % name)
            port = int(meta["port"])
            bind = meta.get("bind", "127.0.0.1")
            targets = list(meta.get("probe_targets") or DEFAULT_PROBE_TARGETS)
            kind = meta.get("kind", "wireguard")

        # 1. Check systemd unit state (if systemd is present).
        vpn_state = self.be.is_active(P.vpn_unit(name))
        socks_state = self.be.is_active(P.socks_service_unit(name))
        # 2. Prefer direct socksd ctl probe inside the netns when available, PLUS
        #    always test the real local SOCKS5 TCP endpoint so we verify listener + auth + forwarding!
        proxy = ("tcp", bind, port)
        auth = None
        auth_file = P.bridge_file(name, "socks-auth")
        if os.path.isfile(auth_file):
            try:
                with open(auth_file, encoding="utf-8") as f:
                    auth = f.read().strip() or None
            except OSError:
                auth = None

        res = self._verify_fn(proxy, targets=targets, dns_target=dns_target, auth=auth, timeout=timeout)
        now = time.time()
        ctl_stats = self.be.ctl(name, {"cmd": "stats"}, timeout=2.0)

        with self._lock:
            h, lad = self._state_obj(name)
            if meta.get("desired") == "down":
                h.mark_stopped(now)
            else:
                h.observe(bool(res.get("ok")), now, reason=res.get("error", ""))
                if res.get("ok"):
                    lad.reset()
            prev = self._runtime.get(name) or {}
            rt = {
                "checked_at": int(now),
                "ok": bool(res.get("ok")),
                "socks_ok": bool(res.get("socks_ok")),
                "tcp_ok": bool(res.get("tcp_ok")),
                "tls_ok": bool(res.get("tls_ok")),
                "dns_ok": res.get("dns_ok"),
                "ms": res.get("ms"),
                "target": res.get("target", ""),
                "error": res.get("error", "") or (
                    ("VPN service %s" % vpn_state) if vpn_state not in ("active", "inactive", "") else ""
                ),
                "vpn_unit": vpn_state,
                "socks_unit": socks_state,
                "kind": kind,
                "rx_bytes": prev.get("rx_bytes", 0),
                "tx_bytes": prev.get("tx_bytes", 0),
                "rate_rx": prev.get("rate_rx", 0),
                "rate_tx": prev.get("rate_tx", 0),
                "active_conns": prev.get("active_conns", 0),
                "total_conns": prev.get("total_conns", 0),
                "fails": prev.get("fails", 0),
                "uptime": prev.get("uptime", 0),
            }
            if ctl_stats:
                rx_new = int(ctl_stats.get("rx", 0) or 0)
                tx_new = int(ctl_stats.get("tx", 0) or 0)
                dt = max(1.0, now - float(prev.get("checked_at") or (now - 1)))
                rt["rate_rx"] = max(0, int((rx_new - int(prev.get("rx_bytes", 0))) / dt)) if prev.get("checked_at") else 0
                rt["rate_tx"] = max(0, int((tx_new - int(prev.get("tx_bytes", 0))) / dt)) if prev.get("checked_at") else 0
                rt["active_conns"] = int(ctl_stats.get("active", 0) or 0)
                rt["total_conns"] = int(ctl_stats.get("total", 0) or 0)
                rt["rx_bytes"] = rx_new
                rt["tx_bytes"] = tx_new
                rt["fails"] = int(ctl_stats.get("dial_fail", 0) or 0) + int(ctl_stats.get("dial_timeout", ctl_stats.get("dial_to", 0)) or 0)
                rt["uptime"] = int(ctl_stats.get("uptime", 0) or 0)
            self._runtime[name] = rt
            state = h.state
        self._sync_front_ctl()
        return {"bridge": name, "state": state, **rt}

    def probe_all_async(self):
        """Non-blocking background probe across desired=up bridges (never holds self._lock across I/O)."""
        for nm in self._list_names():
            with self._lock:
                m = self._read_meta(nm)
                if not m or m.get("desired") != "up" or nm in self._in_flight:
                    continue
                self._in_flight.add(nm)

            def _run(bname=nm):
                try:
                    self.verify_bridge(bname, timeout=5.0)
                except Exception:
                    pass
                finally:
                    with self._lock:
                        self._in_flight.discard(bname)

            threading.Thread(target=_run, daemon=True, name="bridge-probe-" + nm).start()

    # ---- Load Balancer (socksd front) configuration & telemetry

    def _front_payload(self):
        idx = self._load_index()
        lb = idx.get("lb") or dict(DEFAULT_LB)
        members = []
        for nm in self._list_names():
            m = self._read_meta(nm)
            if not m or not m.get("in_lb", True):
                continue
            h, _ = self._state_obj(nm)
            st = "disabled" if m.get("desired") == "down" else h.state
            if st not in ("healthy", "degraded", "down", "recovering", "draining", "disabled"):
                st = "recovering" if st in ("starting", "connecting") else "down"
            rt = self._runtime.get(nm) or {}
            members.append({
                "name": nm,
                "sock": P.bridge_sock(nm),
                "weight": int(m.get("weight", 1) or 1),
                "prio": int(m.get("prio", 10) or 10),
                "state": st,
                "latency_ms": int(rt.get("ms") or 0),
            })
        return {
            "mode": lb.get("mode", "failover"),
            "sticky": bool(lb.get("sticky", False)),
            "attempts": int(lb.get("attempts", 3) or 3),
            "dial_ms": int(lb.get("dial_ms", 8000) or 8000),
            "total_ms": int(lb.get("total_ms", 20000) or 20000),
            "kill_on_down": bool(lb.get("kill_on_down", True)),
            "members": members,
        }

    def _sync_front_ctl(self):
        try:
            idx = self._load_index()
            cfg = self._front_payload()
            try:
                _atomic_write(P.front_config_file(), json.dumps(cfg, indent=2, sort_keys=True) + "\n", mode=0o644)
            except OSError:
                pass
            if not (idx.get("lb") or {}).get("enabled"):
                return
            fn = getattr(self.be, "ctl_path", None)
            if fn:
                fn(P.front_ctl(), {"cmd": "config", "config": cfg}, timeout=2.0)
        except Exception:
            pass

    def _write_front_dropin(self, bind, port):
        ud = P.unit_dir()
        sock_dir = os.path.join(ud, P.front_socket_unit() + ".d")
        os.makedirs(sock_dir, mode=0o755, exist_ok=True)
        _atomic_write(os.path.join(sock_dir, "10-listen.conf"), units.front_listen_dropin(bind, int(port)), mode=0o644)
        if not os.path.isfile(os.path.join(ud, P.front_socket_unit())):
            units.install_templates(ud)

    def get_lb(self):
        with self._lock:
            idx = self._load_index()
            lb = dict(DEFAULT_LB)
            lb.update(idx.get("lb") or {})
            bound_tunnels = sorted(t for t, b in idx.get("bindings", {}).items() if b == P.LB_NAME)
            rt = dict(self._lb_runtime)
        ctl_fn = getattr(self.be, "ctl_path", None)
        ctl = ctl_fn(P.front_ctl(), {"cmd": "stats"}, timeout=1.5) if (lb.get("enabled") and ctl_fn) else None
        member_stats = {}
        if isinstance(ctl, dict):
            for ms in (ctl.get("members") or []):
                if isinstance(ms, dict) and ms.get("name"):
                    member_stats[ms["name"]] = ms
        bs = self.list_bridges()
        pool = [b for b in bs if b.get("in_lb", True)]
        healthy_pool = [b for b in pool if b.get("state") in (health.HEALTHY, health.DEGRADED)]
        state = health.STOPPED if not lb.get("enabled") else (
            health.HEALTHY if healthy_pool else (health.CONNECTING if pool else health.DOWN)
        )
        return {
            **lb,
            "proxy": "%s:%d" % (lb.get("bind", "127.0.0.1"), int(lb.get("port", P.DEFAULT_LB_PORT))),
            "state": state,
            "pool_total": len(pool),
            "pool_healthy": len(healthy_pool),
            "bound_tunnels": bound_tunnels,
            "active_conns": int((ctl or {}).get("active", 0) or sum(b.get("active_conns", 0) for b in pool)),
            "total_conns": int((ctl or {}).get("total", 0) or sum(b.get("total_conns", 0) for b in pool)),
            "rx_bytes": int((ctl or {}).get("rx", 0) or sum(b.get("rx_bytes", 0) for b in pool)),
            "tx_bytes": int((ctl or {}).get("tx", 0) or sum(b.get("tx_bytes", 0) for b in pool)),
            "verified": rt.get("ok"),
            "ms": rt.get("ms"),
            "socks_ok": rt.get("socks_ok"),
            "tcp_ok": rt.get("tcp_ok"),
            "tls_ok": rt.get("tls_ok"),
            "dns_ok": rt.get("dns_ok"),
            "error": rt.get("error", ""),
            "checked_at": rt.get("checked_at", 0),
            "member_stats": member_stats,
        }

    def set_lb(self, enabled=None, mode=None, port=None, sticky=None, kill_on_down=None,
               attempts=None, dial_ms=None, total_ms=None):
        with self._lock:
            idx = self._load_index()
            lb = dict(DEFAULT_LB)
            lb.update(idx.get("lb") or {})
            if enabled is not None:
                lb["enabled"] = bool(enabled)
            if mode is not None:
                m = str(mode).strip().lower()
                if m not in LB_MODES:
                    raise BridgeError("load balancer mode must be one of: %s" % ", ".join(LB_MODES))
                lb["mode"] = m
            if port is not None and int(port) != int(lb.get("port", P.DEFAULT_LB_PORT)):
                p = self.allocate_port(preferred=int(port), bind=lb.get("bind", "127.0.0.1"), exclude_bridge=P.LB_NAME)
                lb["port"] = p
            if sticky is not None:
                lb["sticky"] = bool(sticky)
            if kill_on_down is not None:
                lb["kill_on_down"] = bool(kill_on_down)
            if attempts is not None:
                a = int(attempts)
                if not (1 <= a <= 8):
                    raise BridgeError("attempts must be between 1 and 8")
                lb["attempts"] = a
            if dial_ms is not None:
                dm = int(dial_ms)
                if not (1000 <= dm <= 30000):
                    raise BridgeError("dial_ms must be between 1000 and 30000")
                lb["dial_ms"] = dm
            if total_ms is not None:
                tm = int(total_ms)
                if not (2000 <= tm <= 60000):
                    raise BridgeError("total_ms must be between 2000 and 60000")
                lb["total_ms"] = tm
            idx["lb"] = lb
            self._save_index(idx)

        if lb["enabled"]:
            self._write_front_dropin(lb.get("bind", "127.0.0.1"), int(lb["port"]))
            self.be.daemon_reload()
            self.be.enable_start(P.front_socket_unit())
            self.be.enable_start(P.front_service_unit())
            self._sync_front_ctl()
        else:
            self.be.stop_disable(P.front_service_unit())
            self.be.stop_disable(P.front_socket_unit())
        return self.get_lb()

    def test_lb(self, timeout=6.0, dns_target=None):
        lb = self.get_lb()
        if not lb.get("enabled"):
            raise BridgeError("load balancer is currently disabled")
        proxy = ("tcp", lb.get("bind", "127.0.0.1"), int(lb["port"]))
        res = self._verify_fn(proxy, targets=list(DEFAULT_PROBE_TARGETS), dns_target=dns_target, timeout=timeout)
        now = int(time.time())
        rt = {
            "checked_at": now,
            "ok": bool(res.get("ok")),
            "socks_ok": bool(res.get("socks_ok")),
            "tcp_ok": bool(res.get("tcp_ok")),
            "tls_ok": bool(res.get("tls_ok")),
            "dns_ok": res.get("dns_ok"),
            "ms": res.get("ms"),
            "target": res.get("target", ""),
            "error": res.get("error", ""),
        }
        with self._lock:
            self._lb_runtime = rt
        return {"ok": rt["ok"], "result": rt, "lb": self.get_lb()}

    def summary(self, bridges=None):
        bs = self.list_bridges() if bridges is None else bridges
        counts = {"healthy": 0, "degraded": 0, "down": 0, "stopped": 0, "connecting": 0}
        rx = tx = r_rx = r_tx = active = total_c = 0
        for b in bs:
            st = b.get("state") or "down"
            if st in counts:
                counts[st] += 1
            elif st in ("starting", "recovering"):
                counts["connecting"] += 1
            else:
                counts["down"] += 1
            rx += int(b.get("rx_bytes") or 0)
            tx += int(b.get("tx_bytes") or 0)
            r_rx += int(b.get("rate_rx") or 0)
            r_tx += int(b.get("rate_tx") or 0)
            active += int(b.get("active_conns") or 0)
            total_c += int(b.get("total_conns") or 0)
        return {
            "total": len(bs),
            **counts,
            "rx_bytes": rx,
            "tx_bytes": tx,
            "rate_rx": r_rx,
            "rate_tx": r_tx,
            "active_conns": active,
            "total_conns": total_c,
        }

    # ---- Tunnel <-> Bridge binding (Connect via Bridge)

    def bind_tunnel(self, tunnel_name, bridge_name):
        if bridge_name == P.LB_NAME:
            lb = self.get_lb()
            with self._lock:
                idx = self._load_index()
                idx.setdefault("bindings", {})[tunnel_name] = P.LB_NAME
                self._save_index(idx)
            return {
                "tunnel": tunnel_name,
                "bridge": P.LB_NAME,
                "proxy": lb["proxy"],
                "port": int(lb["port"]),
                "kind": "lb",
            }
        if isinstance(bridge_name, str) and bridge_name.startswith("__tunnel:"):
            src_tun = bridge_name[9:].strip()
            if not src_tun:
                raise BridgeError("source tunnel name is required")
            with self._lock:
                idx = self._load_index()
                idx.setdefault("bindings", {})[tunnel_name] = "__tunnel:" + src_tun
                self._save_index(idx)
            return {
                "tunnel": tunnel_name,
                "bridge": "__tunnel:" + src_tun,
                "source_tunnel": src_tun,
                "kind": "tunnel",
            }
        bridge_name = P.validate_name(bridge_name)
        with self._lock:
            meta = self._read_meta(bridge_name)
            if not meta:
                raise BridgeError("unknown bridge '%s'" % bridge_name)
            idx = self._load_index()
            idx.setdefault("bindings", {})[tunnel_name] = bridge_name
            self._save_index(idx)
            return {
                "tunnel": tunnel_name,
                "bridge": bridge_name,
                "proxy": "%s:%d" % (meta.get("bind", "127.0.0.1"), int(meta["port"])),
                "port": int(meta["port"]),
                "kind": meta.get("kind", ""),
            }

    def unbind_tunnel(self, tunnel_name):
        with self._lock:
            idx = self._load_index()
            prev = idx.get("bindings", {}).pop(tunnel_name, None)
            self._save_index(idx)
            return prev

    def tunnel_bridge(self, tunnel_name):
        with self._lock:
            idx = self._load_index()
            return idx.get("bindings", {}).get(tunnel_name)

    def bindings_map(self):
        with self._lock:
            return dict(self._load_index().get("bindings", {}))

    # ---- Safe redacted views (never return private keys or credentials)

    def bridge_view(self, name):
        if isinstance(name, str) and name.startswith("__tunnel:"):
            src_tun = name[9:].strip()
            with self._lock:
                idx = self._load_index()
                bound_tunnels = sorted(t for t, b in idx.get("bindings", {}).items() if b == name)
            return {
                "name": name,
                "kind": "tunnel",
                "tunnel": src_tun,
                "endpoint": "Tunnel: %s" % src_tun,
                "bind": "127.0.0.1",
                "port": 0,
                "proxy": "",
                "state": health.CONNECTING,
                "verified": False,
                "bound_tunnels": bound_tunnels,
            }
        if name == P.LB_NAME:
            lb = self.get_lb()
            return {
                "name": P.LB_NAME,
                "kind": "lb",
                "endpoint": "Load Balancer (%s · %d/%d)" % (lb.get("mode", "failover"), lb.get("pool_healthy", 0), lb.get("pool_total", 0)),
                "bind": lb.get("bind", "127.0.0.1"),
                "port": int(lb.get("port", P.DEFAULT_LB_PORT)),
                "proxy": lb["proxy"],
                "mtu": 0,
                "weight": 1,
                "prio": 1,
                "in_lb": True,
                "desired": "up" if lb.get("enabled") else "down",
                "state": lb.get("state", health.STOPPED),
                "verified": bool(lb.get("verified")),
                "ms": lb.get("ms"),
                "socks_ok": lb.get("socks_ok"),
                "tcp_ok": lb.get("tcp_ok"),
                "tls_ok": lb.get("tls_ok"),
                "dns_ok": lb.get("dns_ok"),
                "error": lb.get("error", ""),
                "checked_at": lb.get("checked_at", 0),
                "active_conns": lb.get("active_conns", 0),
                "total_conns": lb.get("total_conns", 0),
                "rx_bytes": lb.get("rx_bytes", 0),
                "tx_bytes": lb.get("tx_bytes", 0),
                "rate_rx": 0,
                "rate_tx": 0,
                "fails": 0,
                "uptime": 0,
                "probe_targets": list(DEFAULT_PROBE_TARGETS),
                "warnings": [],
                "bound_tunnels": lb.get("bound_tunnels", []),
                "needs_auth": False,
                "has_creds": False,
                "updated_at": 0,
            }
        name = P.validate_name(name)
        with self._lock:
            meta = self._read_meta(name)
            if not meta:
                raise BridgeError("unknown bridge '%s'" % name)
            h, _ = self._state_obj(name)
            rt = dict(self._runtime.get(name, {}))
            idx = self._load_index()
            bound_tunnels = sorted(t for t, b in idx.get("bindings", {}).items() if b == name)
            state = h.state
            if meta.get("desired") == "down":
                state = health.STOPPED
            elif state == health.STOPPED and meta.get("desired") == "up":
                state = health.CONNECTING
            return {
                "name": name,
                "kind": meta.get("kind", ""),
                "endpoint": meta.get("endpoint", ""),
                "bind": meta.get("bind", "127.0.0.1"),
                "port": int(meta.get("port", 0)),
                "proxy": "%s:%d" % (meta.get("bind", "127.0.0.1"), int(meta.get("port", 0))),
                "mtu": int(meta.get("mtu", 0)),
                "weight": int(meta.get("weight", 1) or 1),
                "prio": int(meta.get("prio", 10) or 10),
                "in_lb": bool(meta.get("in_lb", True)),
                "probe_targets": list(meta.get("probe_targets") or DEFAULT_PROBE_TARGETS),
                "desired": meta.get("desired", "down"),
                "state": state,
                "verified": bool(rt.get("ok")),
                "ms": rt.get("ms"),
                "socks_ok": rt.get("socks_ok"),
                "tcp_ok": rt.get("tcp_ok"),
                "tls_ok": rt.get("tls_ok"),
                "dns_ok": rt.get("dns_ok"),
                "error": rt.get("error") or h.last_failure,
                "checked_at": rt.get("checked_at", 0),
                "active_conns": rt.get("active_conns", 0),
                "total_conns": rt.get("total_conns", 0),
                "rx_bytes": rt.get("rx_bytes", 0),
                "tx_bytes": rt.get("tx_bytes", 0),
                "rate_rx": rt.get("rate_rx", 0),
                "rate_tx": rt.get("rate_tx", 0),
                "fails": rt.get("fails", 0),
                "uptime": rt.get("uptime", 0),
                "warnings": list(meta.get("warnings") or []),
                "bound_tunnels": bound_tunnels,
                "needs_auth": bool(meta.get("needs_auth")),
                "has_creds": bool(meta.get("has_creds")),
                "updated_at": meta.get("updated_at", 0),
            }

    def list_bridges(self):
        out = []
        for nm in self._list_names():
            try:
                out.append(self.bridge_view(nm))
            except Exception:
                pass
        return out
