"""End-to-end integration tests for ShadowSplit + ShadowBridge:
- OpenVPN adapter hook fixes (L3 routing without `via`, stale IP flush, meta MTU, sorted case-insensitive DNS, 0644 resolv.conf)
- OpenVPN CLI args (--up-restart, --disable-dco on 2.6+, --data-ciphers-fallback, python3 -I)
- Real Go `shadow-split-socksd` binary traffic forwarding + blackhole detection
- Unified Panel API ("Connect via Bridge" -> automatic split-uplink binding -> switching modes -> cleanup)
"""
import base64
import json
import os
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

from bridge import confparse, manager, ovpn_hook, paths as BP, socksclient, units, vpn

K1 = base64.b64encode(b"\x11" * 32).decode()
K2 = base64.b64encode(b"\x22" * 32).decode()
WG_SAMPLE = f"""[Interface]
PrivateKey = {K1}
Address = 10.77.0.2/32
DNS = 10.77.0.1

[Peer]
PublicKey = {K2}
Endpoint = 198.51.100.44:51820
AllowedIPs = 0.0.0.0/0
"""
OVPN_SAMPLE = """client
dev tun
proto udp
remote 203.0.113.55 1194
script-security 2
up /etc/openvpn/update-resolv-conf
cipher AES-256-CBC
<ca>
-----BEGIN CERTIFICATE-----
TESTCA
-----END CERTIFICATE-----
</ca>
"""


class FakeBackend:
    """In-memory systemd backend recording every unit action."""

    def __init__(self):
        self.actions = []
        self.active = {}

    def daemon_reload(self):
        self.actions.append(("daemon-reload",))

    def enable_start(self, unit, check=False):
        self.actions.append(("enable_start", unit))
        self.active[unit] = "active"
        return 0, "", ""

    def restart(self, unit, check=False):
        self.actions.append(("restart", unit))
        self.active[unit] = "active"
        return 0, "", ""

    def stop_disable(self, unit):
        self.actions.append(("stop_disable", unit))
        self.active[unit] = "inactive"
        return 0, "", ""

    def reset_failed(self, unit):
        self.actions.append(("reset_failed", unit))
        return 0, "", ""

    def is_active(self, unit):
        return self.active.get(unit, "inactive")

    def ctl(self, name, payload, timeout=6.0):
        return None


class TestAdapterFixes(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="ssb-unit-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self._old_env = dict(os.environ)
        os.environ["SHADOW_ETC_DIR"] = os.path.join(self.tmp, "etc")
        os.environ["SHADOW_RUN_DIR"] = os.path.join(self.tmp, "run")
        os.environ["SHADOW_STATE_DIR"] = os.path.join(self.tmp, "state")
        os.environ["SHADOW_UNIT_DIR"] = os.path.join(self.tmp, "units")
        os.environ["SHADOW_NETNS_ETC"] = os.path.join(self.tmp, "netns")

    def tearDown(self):
        os.environ.clear()
        os.environ.update(self._old_env)

    def test_resolv_conf_is_world_readable_even_under_0077_umask(self):
        old_u = os.umask(0o077)
        try:
            vpn.write_resolv("nl1", ["10.77.0.1", "1.1.1.1"])
        finally:
            os.umask(old_u)
        rp = BP.resolv_path("nl1")
        ns_dir = os.path.dirname(rp)
        self.assertEqual(stat.S_IMODE(os.stat(ns_dir).st_mode), 0o755)
        self.assertEqual(stat.S_IMODE(os.stat(rp).st_mode), 0o644)
        with open(rp, encoding="utf-8") as f:
            body = f.read()
        self.assertIn("nameserver 10.77.0.1", body)

    def test_iface_names_always_fit_linux_ifnamsiz_15(self):
        for nm in ("a", "main", "my-very-long-bridge-name-12345", "br-production-frankfurt-01"):
            self.assertLessEqual(len(BP.wg_iface(nm)), 15)
            self.assertLessEqual(len(BP.tun_iface(nm)), 15)
            self.assertLessEqual(len(BP.ns_name(nm)), 15)

    def test_ovpn_args_include_up_restart_disable_dco_and_cipher_fallback(self):
        prof = os.path.join(self.tmp, "p.ovpn")
        with open(prof, "w", encoding="utf-8") as f:
            f.write(OVPN_SAMPLE)
        args = vpn.build_ovpn_args("eu1", prof, OVPN_SAMPLE, os.path.join(self.tmp, "auth"), version_tuple=(2, 6))
        self.assertIn("--up-restart", args)
        self.assertIn("--disable-dco", args)
        self.assertIn("--data-ciphers-fallback", args)
        self.assertIn("AES-256-CBC", args)
        up_cmd = args[args.index("--up") + 1]
        self.assertIn(" -I ", up_cmd)

    def test_ovpn_hook_flushes_ips_uses_l3_routes_honors_meta_mtu_and_sorted_dns(self):
        # Seed meta.json with explicit MTU 1320 (must override tun_mtu=1500)
        os.makedirs(BP.bridge_dir("eu1"), exist_ok=True)
        with open(BP.bridge_file("eu1", "meta.json"), "w", encoding="utf-8") as f:
            json.dump({"name": "eu1", "kind": "openvpn", "mtu": 1320}, f)

        cmds = []
        orig_sh = ovpn_hook.sh
        orig_ipns = ovpn_hook.ipns
        orig_vpn_ipns = vpn.ipns

        class R:
            returncode = 0
            stdout = ""
            stderr = ""

        def fake_sh(args, **kw):
            cmds.append(list(args))
            r = R()
            if args[:4] == ["ip", "-n", BP.ns_name("eu1"), "link"]:
                r.returncode = 1  # triggers move into netns
            return r

        def fake_ipns(ns, *args, **kw):
            cmds.append(["ip", "-n", ns] + list(args))
            return R()

        ovpn_hook.sh = fake_sh
        ovpn_hook.ipns = fake_ipns
        vpn.ipns = fake_ipns
        try:
            env = {
                "dev": BP.tun_iface("eu1"),
                "tun_mtu": "1500",
                "ifconfig_local": "10.8.0.6",
                "ifconfig_netmask": "255.255.255.255",  # /32 previously crashed with `via`!
                "route_vpn_gateway": "10.8.0.1",
                "ifconfig_ipv6_local": "fd00::2",
                "ifconfig_ipv6_netbits": "128",
                "ifconfig_ipv6_remote": "fd00::1",
                "foreign_option_10": "dhcp-option dns 9.9.9.9",
                "foreign_option_2": "dhcp-option DNS 10.8.0.1",
            }
            rc = ovpn_hook.main(["eu1"], env=env)
            self.assertEqual(rc, 0)
        finally:
            ovpn_hook.sh = orig_sh
            ovpn_hook.ipns = orig_ipns
            vpn.ipns = orig_vpn_ipns

        flat = [" ".join(c) for c in cmds]
        self.assertTrue(any("addr flush dev" in c for c in flat), flat)
        self.assertTrue(any("mtu 1320 up" in c for c in flat), flat)
        # Crucially: NO `via` in default routes (fixes /32 and /128 ENETUNREACH crashes)
        routes = [c for c in flat if "route replace default" in c]
        self.assertEqual(len(routes), 2, routes)
        for r in routes:
            self.assertNotIn(" via ", r)
        # DNS sorted numerically (foreign_option_2 before foreign_option_10) & case-insensitive
        with open(BP.resolv_path("eu1"), encoding="utf-8") as f:
            dns_txt = f.read()
        self.assertLess(dns_txt.index("10.8.0.1"), dns_txt.index("9.9.9.9"))
        self.assertTrue(os.path.isfile(BP.bridge_ready_file("eu1")))

    def test_unit_templates_have_umask_0022_and_start_limit_zero(self):
        units.install_templates()
        ud = BP.unit_dir()
        vpn_u = open(os.path.join(ud, "shadow-split-bridge@.service"), encoding="utf-8").read()
        sock_u = open(os.path.join(ud, "shadow-split-bridge-socks@.socket"), encoding="utf-8").read()
        svc_u = open(os.path.join(ud, "shadow-split-bridge-socks@.service"), encoding="utf-8").read()
        self.assertIn("UMask=0022", vpn_u)
        self.assertIn("StartLimitIntervalSec=0", sock_u)
        self.assertIn("StartLimitIntervalSec=0", svc_u)
        self.assertIn("--idle-timeout 300s", svc_u)


class TestRealSocksdForwarding(unittest.TestCase):
    """Compiles and runs the real integrated Go `shadow-split-socksd` binary and verifies
    actual end-to-end TCP forwarding and blackhole detection through `bridge.socksclient`."""

    @classmethod
    def setUpClass(cls):
        if shutil.which("go") is None:
            raise unittest.SkipTest("go toolchain not installed")
        cls.tmp = tempfile.mkdtemp(prefix="ss-socksd-")
        cls.bin = os.path.join(cls.tmp, "shadow-split-socksd")
        r = subprocess.run(
            ["go", "build", "-o", cls.bin, "."],
            cwd=os.path.join(ROOT, "socksd"),
            capture_output=True, text=True, timeout=60,
        )
        if r.returncode != 0:
            raise RuntimeError("go build failed: " + r.stderr)

    @classmethod
    def tearDownClass(cls):
        if hasattr(cls, "tmp"):
            shutil.rmtree(cls.tmp, ignore_errors=True)

    def _free_port(self):
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.bind(("127.0.0.1", 0))
        p = s.getsockname()[1]
        s.close()
        return p

    def test_real_socksd_forwards_traffic_and_detects_blackhole(self):
        # 1. Start a real TCP echo server
        echo_ln = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        echo_ln.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        echo_ln.bind(("127.0.0.1", 0))
        echo_port = echo_ln.getsockname()[1]
        echo_ln.listen(16)
        stop_ev = threading.Event()

        def echo_loop():
            echo_ln.settimeout(0.2)
            while not stop_ev.is_set():
                try:
                    c, _ = echo_ln.accept()
                except socket.timeout:
                    continue
                except OSError:
                    break
                with c:
                    data = c.recv(4096)
                    if data:
                        c.sendall(data)

        # 2. Start a silent blackhole server (accepts TCP, never answers TLS)
        bh_ln = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        bh_ln.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        bh_ln.bind(("127.0.0.1", 0))
        bh_port = bh_ln.getsockname()[1]
        bh_ln.listen(16)
        held = []

        def bh_loop():
            bh_ln.settimeout(0.2)
            while not stop_ev.is_set():
                try:
                    c, _ = bh_ln.accept()
                    held.append(c)
                except socket.timeout:
                    continue
                except OSError:
                    break

        t1 = threading.Thread(target=echo_loop, daemon=True)
        t2 = threading.Thread(target=bh_loop, daemon=True)
        t1.start(); t2.start()

        s_port = self._free_port()
        ctl_sock = os.path.join(self.tmp, "test.ctl")
        proc = subprocess.Popen(
            [self.bin, "--role", "member", "--name", "test", "--listen", f"127.0.0.1:{s_port}", "--ctl", ctl_sock, "--idle-timeout", "10s"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        try:
            # Wait until SOCKS port is up
            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline:
                try:
                    c = socket.create_connection(("127.0.0.1", s_port), timeout=0.2)
                    c.close()
                    break
                except OSError:
                    time.sleep(0.05)

            # A. Byte-exact traffic forwarding through real socksd
            conn = socksclient.connect(("tcp", "127.0.0.1", s_port), "127.0.0.1", echo_port, timeout=3.0)
            try:
                payload = b"shadow-split-unified-bridge-payload-12345"
                conn.sendall(payload)
                got = conn.recv(len(payload))
                self.assertEqual(got, payload)
            finally:
                conn.close()

            # B. verify_endpoint succeeds on plain TCP target
            ok_res = socksclient.verify_endpoint(("tcp", "127.0.0.1", s_port), targets=[("127.0.0.1", echo_port, False)], timeout=2.0)
            self.assertTrue(ok_res["ok"], ok_res)
            self.assertTrue(ok_res["socks_ok"] and ok_res["tcp_ok"])

            # C. verify_endpoint MUST report ok=False on a TLS blackhole (never fake connected!)
            bh_res = socksclient.verify_endpoint(("tcp", "127.0.0.1", s_port), targets=[("127.0.0.1", bh_port, True)], timeout=1.0)
            self.assertFalse(bh_res["ok"], bh_res)
            self.assertTrue(bh_res["tcp_ok"])
            self.assertFalse(bh_res["tls_ok"])
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
            stop_ev.set()
            echo_ln.close()
            bh_ln.close()
            for c in held:
                try:
                    c.close()
                except OSError:
                    pass


class TestUnifiedPanelBridgeWorkflow(unittest.TestCase):
    """Loads embedded shadow-panel.py from install.sh and tests the full unified
    'Connect via Bridge' workflow, mode switching, conflict detection, and security fixes."""

    @classmethod
    def setUpClass(cls):
        import importlib.util, re
        cls._saved_env = {
            k: os.environ.get(k)
            for k in (
                "SHADOW_ETC_DIR", "SHADOW_STATE_DIR", "SHADOW_RUN_DIR",
                "SHADOW_UNIT_DIR", "SHADOW_BIN_DIR", "SHADOW_LIB_DIR", "SHADOW_SYSTEMCTL",
            )
        }
        cls.root_tmp = tempfile.mkdtemp(prefix="ss-panel-br-")
        os.environ["SHADOW_ETC_DIR"] = os.path.join(cls.root_tmp, "etc")
        os.environ["SHADOW_STATE_DIR"] = os.path.join(cls.root_tmp, "state")
        os.environ["SHADOW_RUN_DIR"] = os.path.join(cls.root_tmp, "run")
        os.environ["SHADOW_UNIT_DIR"] = os.path.join(cls.root_tmp, "units")
        os.environ["SHADOW_BIN_DIR"] = os.path.join(cls.root_tmp, "bin")
        os.environ["SHADOW_LIB_DIR"] = ROOT
        os.makedirs(os.environ["SHADOW_ETC_DIR"], exist_ok=True)
        os.makedirs(os.environ["SHADOW_RUN_DIR"], exist_ok=True)
        os.makedirs(os.environ["SHADOW_UNIT_DIR"], exist_ok=True)
        os.makedirs(os.environ["SHADOW_BIN_DIR"], exist_ok=True)

        # Stub systemctl so apply_edit / api_action succeed in sandbox
        stub_sc = os.path.join(cls.root_tmp, "systemctl")
        with open(stub_sc, "w", encoding="utf-8") as f:
            f.write("#!/bin/bash\nif [[ $1 == show ]]; then echo 'ActiveState=active'; echo 'SubState=running'; fi\nexit 0\n")
        os.chmod(stub_sc, 0o755)
        os.environ["SHADOW_SYSTEMCTL"] = stub_sc

        with open(os.path.join(ROOT, "install.sh"), encoding="utf-8") as fh:
            src = fh.read()
        m = re.search(r"SHADOW_PANEL_PY_EOF'\s*>\s*\"\$PANEL_PY\.new\"|cat >\"\$PANEL_PY\.new\" <<'SHADOW_PANEL_PY_EOF'\n(.*?)\nSHADOW_PANEL_PY_EOF", src, re.S)
        py_text = m.group(1) if (m and m.group(1)) else re.search(r"SHADOW_PANEL_PY_EOF\n(.*?)\nSHADOW_PANEL_PY_EOF", src, re.S).group(1)
        py_path = os.path.join(cls.root_tmp, "shadow_panel.py")
        with open(py_path, "w", encoding="utf-8") as f:
            f.write(py_text)
        spec = importlib.util.spec_from_file_location("shadow_panel_br_test", py_path)
        cls.mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.mod)

        # Seed a client node with a 'main' spoof tunnel
        with open(os.path.join(os.environ["SHADOW_ETC_DIR"], "role"), "w") as f:
            f.write("client\n")
        with open(os.path.join(os.environ["SHADOW_ETC_DIR"], "panel.json"), "w") as f:
            json.dump({"bind": "127.0.0.1", "port": 7788, "tls": False, "path": "secret-admin"}, f)
        with open(os.path.join(os.environ["SHADOW_ETC_DIR"], "config.toml"), "w") as f:
            f.write(
                'transport = "spoof"\n'
                'real_ip = "198.51.100.2"\n'
                'peer_real_ip = "203.0.113.2"\n'
                'spoofed_ip = "8.8.4.4"\n'
                'peer_spoofed_ip = "1.2.3.4"\n'
                'data_port = 44333\n'
                'icmp_id = 12345\n'
                'socks5_port = 1080\n'
                'interface = "eth0"\n'
                'pre_shared_key = "' + ("ab" * 32) + '"\n'
            )

    @classmethod
    def tearDownClass(cls):
        for k, v in cls._saved_env.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        shutil.rmtree(cls.root_tmp, ignore_errors=True)

    def _req(self, body=None, query=None):
        r = self.mod.Req()
        r.json = body or {}
        r.query = query or {}
        return r

    def test_connect_via_bridge_wires_split_uplink_and_disconnects_cleanly(self):
        M = self.mod
        # Inject fast stub verify_fn on the BridgeManager so we test real binding without external internet
        mgr = M._bridge_mgr()
        self.assertIsNotNone(mgr)
        mgr.be = FakeBackend()
        mgr._verify_fn = lambda proxy, **kw: {"ok": True, "socks_ok": True, "tcp_ok": True, "tls_ok": True, "dns_ok": True, "ms": 42, "target": "1.1.1.1:443", "error": ""}
        orig_cap = M._uplink_core_ok
        M._uplink_core_ok = lambda role: True
        try:
            # 1. Connect main tunnel via WireGuard Bridge
            res = M.api_tunnel_bridge_connect(self._req({"config": WG_SAMPLE, "bridge_name": "wg-nl1"}), "main")
            self.assertTrue(res["ok"])
            self.assertEqual(res["bridge"]["kind"], "wireguard")
            self.assertTrue(res["bridge"]["verified"])
            port = res["bridge"]["port"]
            self.assertTrue(18100 <= port <= 18999)
            self.assertEqual(res["tunnel"]["uplink_mode"], "split")
            self.assertEqual(res["tunnel"]["uplink_proxy"], f"127.0.0.1:{port}")

            # 2. Verify tunnel TOML actually updated to split mode pointing at bridge port
            cfg = M.instances()[0].cfg()
            self.assertEqual(cfg["uplink_mode"], "split")
            self.assertEqual(cfg["uplink_proxy"], f"127.0.0.1:{port}")

            # 3. Verify GET /api/overview exposes unified bridges + tunnel.bridge
            ov = M.api_overview(self._req())
            self.assertEqual(len(ov["bridges"]), 1)
            self.assertEqual(ov["tunnels"][0]["bridge"]["name"], "wg-nl1")
            self.assertEqual(ov["tunnels"][0]["bridge"]["state"], "healthy")

            # 4. Switch to OpenVPN Bridge on the same tunnel (replaces cleanly!)
            res2 = M.api_tunnel_bridge_connect(self._req({"config": OVPN_SAMPLE, "bridge_name": "ovpn-de1"}), "main")
            self.assertEqual(res2["bridge"]["kind"], "openvpn")
            self.assertNotEqual(res2["bridge"]["port"], port)  # no port collision!
            self.assertEqual(M.instances()[0].cfg()["uplink_proxy"], res2["bridge"]["proxy"])

            # 5. Disconnect bridge -> cleanly returns tunnel to direct mode & stops unused bridge
            disc = M.api_tunnel_bridge_disconnect(self._req({"stop_bridge": True}), "main")
            self.assertTrue(disc["ok"])
            self.assertEqual(disc["unbound_bridge"], "ovpn-de1")
            self.assertTrue(disc["stopped_bridge"])
            self.assertEqual(M.instances()[0].cfg()["uplink_mode"], "direct")
            self.assertIsNone(mgr.tunnel_bridge("main"))

            # 6. Deleting unused bridges succeeds cleanly
            M.api_bridges_delete(self._req(), "wg-nl1")
            M.api_bridges_delete(self._req(), "ovpn-de1")
            self.assertEqual(M.api_bridges_list(self._req())["bridges"], [])
        finally:
            M._uplink_core_ok = orig_cap

    def test_security_and_settings_fixes(self):
        M = self.mod
        # Custom URL path returned by api_settings_get
        st = M.api_settings_get(self._req())
        self.assertEqual(st["path"], "secret-admin")
        # reverse_socks_pass redacted by _show_val
        self.assertEqual(M._show_val("reverse_socks_pass", "topsecret"), "(set)")
        # TOML injection via interface in tcp mode rejected
        _, errs = M.validate("client", {
            "transport": "tcp",
            "real_ip": "198.51.100.2",
            "peer_real_ip": "203.0.113.2",
            "data_port": 44333,
            "socks5_port": 1088,
            "interface": 'eth0"\npre_shared_key = "injected',
            "pre_shared_key": "cd" * 32,
        }, "t2")
        self.assertIn("interface", errs)

    def test_load_balancer_options_and_tunnel_lb_binding(self):
        M = self.mod
        mgr = M._bridge_mgr()
        orig_cap = M._uplink_core_ok
        M._uplink_core_ok = lambda role: True
        try:
            wg_conf = (
                "[Interface]\n"
                "PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\n"
                "Address = 10.77.0.2/32\n"
                "DNS = 1.1.1.1\n\n"
                "[Peer]\n"
                "PublicKey = BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=\n"
                "Endpoint = 198.51.100.20:51820\n"
                "AllowedIPs = 0.0.0.0/0\n"
            )
            mgr._verify_fn = lambda proxy, **kw: {
                "ok": True, "socks_ok": True, "tcp_ok": True, "tls_ok": True, "dns_ok": True, "ms": 32, "error": "",
            }
            r1 = M.api_bridges_create(self._req({"name": "lbwg1", "config": wg_conf, "verify": True}))
            r2 = M.api_bridges_create(self._req({"name": "lbwg2", "config": wg_conf, "verify": True}))
            self.assertTrue(r1["ok"] and r2["ok"])

            # Update per-bridge options (weight, priority, in_lb)
            u1 = M.api_bridges_update(self._req({"weight": 4, "prio": 5, "in_lb": True}), "lbwg1")
            self.assertEqual(u1["bridge"]["weight"], 4)
            self.assertEqual(u1["bridge"]["prio"], 5)

            # Configure Load Balancer
            lb_res = M.api_bridges_lb_set(self._req({
                "enabled": True, "mode": "aggregate", "port": 18250, "sticky": True,
                "kill_on_down": True, "attempts": 4, "dial_ms": 6000, "total_ms": 15000,
            }))
            self.assertTrue(lb_res["ok"])
            self.assertEqual(lb_res["lb"]["mode"], "aggregate")
            self.assertEqual(lb_res["lb"]["port"], 18250)
            self.assertEqual(lb_res["lb"]["pool_total"], 2)

            # Verify Load Balancer endpoint
            t_lb = M.api_bridges_lb_test(self._req({}))
            self.assertTrue(t_lb["ok"])
            self.assertEqual(t_lb["result"]["ms"], 32)

            # Bind client tunnel 'main' directly to the Load Balancer pool ('__lb__')
            bound = M.api_tunnel_bridge_connect(self._req({"bridge_name": "__lb__", "verify": False}), "main")
            self.assertEqual(bound["bridge"]["name"], "__lb__")
            self.assertEqual(bound["bridge"]["proxy"], "127.0.0.1:18250")
            ov = M.api_overview(self._req())
            self.assertEqual(ov["bridge_summary"]["total"], 2)
            self.assertEqual(ov["bridge_lb"]["bound_tunnels"], ["main"])

            # Cleanup
            M.api_tunnel_bridge_disconnect(self._req({"stop_bridge": False}), "main")
            M.api_bridges_lb_set(self._req({"enabled": False}))
            M.api_bridges_delete(self._req({"force": True}), "lbwg1")
            M.api_bridges_delete(self._req({"force": True}), "lbwg2")

            # Batch multi-config import (WireGuard + OpenVPN -> LB -> bind 'main' in one request)
            ovpn_conf = (
                "client\ndev tun\nproto udp\nremote 203.0.113.55 1194\n"
                "<ca>\n-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n</ca>\n"
            )
            batch = M.api_bridges_batch(self._req({
                "items": [
                    {"name": "bwg1", "config": wg_conf, "prio": 10, "weight": 2},
                    {"name": "bovpn1", "config": ovpn_conf, "prio": 20, "weight": 1},
                ],
                "in_lb": True,
                "enable_lb": True,
                "lb_mode": "weighted",
                "bind_tunnel": "main",
                "verify": True,
            }))
            self.assertTrue(batch["ok"])
            self.assertEqual(batch["imported"], 2)
            self.assertEqual(batch["failed"], 0)
            self.assertEqual(batch["lb"]["mode"], "weighted")
            self.assertEqual(batch["bound"]["bridge"]["name"], "__lb__")

            # Verify Lowest Ping ('latency') and Best Speed & Lowest Ping ('fastest') LB modes + config sync
            for mode in ("latency", "fastest"):
                lb_r = M.api_bridges_lb_set(self._req({"enabled": True, "mode": mode}))
                self.assertEqual(lb_r["lb"]["mode"], mode)
            # Verify vpn_unit_template does NOT use mount-namespace isolation (would break ip netns add with EINVAL)
            from bridge import units as BU
            tpl = BU.vpn_unit_template()
            self.assertNotIn("ProtectSystem=strict", tpl)
            self.assertNotIn("PrivateTmp=yes", tpl)
            self.assertIn("--config", BU.front_service_template())

            # Cleanup batch
            M.api_tunnel_bridge_disconnect(self._req({"stop_bridge": False}), "main")
            M.api_bridges_lb_set(self._req({"enabled": False}))
            M.api_bridges_delete(self._req({"force": True}), "bwg1")
            M.api_bridges_delete(self._req({"force": True}), "bovpn1")
        finally:
            M._uplink_core_ok = orig_cap


if __name__ == "__main__":
    unittest.main()
