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

    def ctl(self, name, payload, timeout=6.0):
        path = P.bridge_ctl(name)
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
        self._in_flight = set()

    # ---- Index & persistence

    def _load_index(self):
        p = P.bridges_index()
        if not os.path.isfile(p):
            return {"version": 1, "bindings": {}}
        try:
            with open(p, encoding="utf-8") as f:
                d = json.load(f)
            if not isinstance(d, dict):
                return {"version": 1, "bindings": {}}
            d.setdefault("version", 1)
            d.setdefault("bindings", {})
            return d
        except Exception:
            return {"version": 1, "bindings": {}}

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
        # Ensure templates exist on disk (no-op if already up to date).
        if not os.path.isfile(os.path.join(ud, "shadow-split-bridge@.service")):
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
                      probe_targets=None, auto_start=True, verify=True, overwrite=False):
        name = P.validate_name(name)
        info = self._parse_and_prepare(config_text, vpn_user=vpn_user, vpn_pass=vpn_pass)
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
        return {"deleted": name, "unbound_tunnels": bound}

    # ---- Real end-to-end verification (never trusts process liveness alone!)

    def verify_bridge(self, name, timeout=6.0, dns_target=None):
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
            rt = {
                "checked_at": int(now),
                "ok": bool(res.get("ok")),
                "socks_ok": bool(res.get("socks_ok")),
                "tcp_ok": bool(res.get("tcp_ok")),
                "tls_ok": bool(res.get("tls_ok")),
                "dns_ok": res.get("dns_ok"),
                "ms": res.get("ms"),
                "target": res.get("target", ""),
                "error": res.get("error", ""),
                "vpn_unit": vpn_state,
                "kind": kind,
            }
            if ctl_stats:
                rt["active_conns"] = ctl_stats.get("active", 0)
                rt["total_conns"] = ctl_stats.get("total", 0)
                rt["rx_bytes"] = ctl_stats.get("rx", 0)
                rt["tx_bytes"] = ctl_stats.get("tx", 0)
                rt["uptime"] = ctl_stats.get("uptime", 0)
            self._runtime[name] = rt
            state = h.state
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

    # ---- Tunnel <-> Bridge binding (Connect via Bridge)

    def bind_tunnel(self, tunnel_name, bridge_name):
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
                "rx_bytes": rt.get("rx_bytes", 0),
                "tx_bytes": rt.get("tx_bytes", 0),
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
