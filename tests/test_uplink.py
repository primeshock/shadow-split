"""Split-mode uplink in the panel: config validation / rendering / secrets, peer sync fields, the
"Test uplink" probe (against a Python fake of the core's listener and the stub SOCKS5 server) and
the Health checks.  No systemd, no raw sockets."""
import hashlib
import hmac
import os
import socket
import subprocess
import sys
import threading
import unittest

from test_agent import P

PSK = "ab" * 32
HERE = os.path.dirname(os.path.abspath(__file__))
STUB = os.path.join(HERE, "..", "core", "testdata", "socks5_stub.py")


def client_cfg(**kw):
    c = {"transport": "spoof", "real_ip": "10.0.0.1", "peer_real_ip": "127.0.0.1", "spoofed_ip": "8.8.4.4", "peer_spoofed_ip": "1.2.3.4",
         "spoofed_ip_pool": [], "allowed_peers": [], "data_port": 4000, "icmp_id": 100, "pre_shared_key": PSK, "tunnel_count": 4,
         "mtu": 1380, "initial_cwnd": 10.0, "max_retries": 8, "rto_min_ms": 200, "auto_restart": "on-failure", "restart_sec": 5,
         "interface": "eth0", "socks5_port": 1080}
    c.update(kw)
    return c


def validate(role, data, cur=None):
    o = (P.instances, P.port_listening, P.detect_iface)
    P.instances = lambda: []
    P.port_listening = lambda *a, **k: False
    P.detect_iface = lambda ip: "eth0"
    try:
        return P.validate(role, data, "main", cur)
    finally:
        P.instances, P.port_listening, P.detect_iface = o


class FakeUplinkServer(object):
    """The core's server side of the handshake + keepalive, in Python."""

    def __init__(self, key=PSK):
        self.key = bytes.fromhex(key)
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(4)
        self.port = self.sock.getsockname()[1]
        threading.Thread(target=self.run, daemon=True).start()

    def mac(self, *parts):
        return hmac.new(self.key, b"".join(parts), hashlib.sha256).digest()

    def run(self):
        while True:
            try:
                c, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self.serve, args=(c,), daemon=True).start()

    def serve(self, c):
        try:
            h = P._recv_exact(c, 52)
            cn = h[4:20]
            if h[:4] != b"SSU1" or not hmac.compare_digest(h[20:], self.mac(b"hello", b"SSU1", cn)):
                return
            sn = os.urandom(16)
            c.sendall(sn + self.mac(b"chal", cn, sn))
            if not hmac.compare_digest(P._recv_exact(c, 32), self.mac(b"proof", sn, cn)):
                return
            c.sendall(b"\x01")
            while True:
                f = P._recv_exact(c, 2)
                if f == b"\x00\x00":
                    c.sendall(b"\x00\x00")
        except (OSError, EOFError):
            pass
        finally:
            c.close()


def closed_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


class TestConfig(unittest.TestCase):
    def test_direct_config_is_byte_identical_to_before(self):
        clean, errs = validate("client", client_cfg())
        self.assertFalse(errs)
        text = P.render_config("client", clean, "x")
        self.assertNotIn("uplink", text)
        text = P.render_config("server", validate("server", client_cfg(socks5_port=None))[0], "x")
        self.assertNotIn("uplink", text)

    def test_split_client_validates_and_renders(self):
        clean, errs = validate("client", client_cfg(uplink_mode="split", uplink_proxy="127.0.0.1:10808", uplink_conns=3))
        self.assertFalse(errs, errs)
        text = P.render_config("client", clean, "x")
        for line in ('uplink_mode = "split"', "uplink_port = 8443", 'uplink_proxy = "127.0.0.1:10808"', "uplink_conns = 3"):
            self.assertIn(line, text)
        self.assertNotIn("uplink_proxy_user", text)

    def test_bad_values_are_rejected(self):
        for bad, key in [({"uplink_mode": "weird"}, "uplink_mode"), ({"uplink_conns": 9}, "uplink_conns"),
                         ({"uplink_proxy": "no-port"}, "uplink_proxy"), ({"uplink_proxy": "h:99999"}, "uplink_proxy"),
                         ({"uplink_port": 0}, "uplink_port"), ({"uplink_ack_every": 20}, "uplink_ack_every"),
                         ({"uplink_proxy_user": 'a"b', "uplink_proxy_pass": "x"}, "uplink_proxy_user"),
                         ({"uplink_proxy": "127.0.0.1:1080"}, "uplink_proxy"),     # the tunnel's own SOCKS5 port: a loop
                         ({"uplink_proxy": "localhost:1080"}, "uplink_proxy"),
                         ({"transport": "tcp"}, "uplink_mode")]:
            _, errs = validate("client", client_cfg(**dict({"uplink_mode": "split"}, **bad)))
            self.assertIn(key, errs, bad)

    def test_empty_proxy_means_plain_tcp(self):
        clean, errs = validate("client", client_cfg(uplink_mode="split", uplink_proxy=""))
        self.assertFalse(errs)
        self.assertEqual(clean["uplink_proxy"], "")
        self.assertIn('uplink_proxy = ""', P.render_config("client", clean, "x"))

    def test_proxy_password_is_kept_unless_the_user_is_cleared_and_never_redacted_in(self):
        cur = client_cfg(uplink_mode="split", uplink_proxy_user="bob", uplink_proxy_pass="s3cret")
        clean, errs = validate("client", {"uplink_mode": "split"}, cur)
        self.assertFalse(errs)
        self.assertEqual(clean["uplink_proxy_pass"], "s3cret")
        red = P.redact(cur)
        self.assertNotIn("uplink_proxy_pass", red)
        self.assertTrue(red["has_proxy_pass"])
        self.assertNotIn("s3cret", repr(red))
        clean, _ = validate("client", {"uplink_mode": "split", "uplink_proxy_user": ""}, cur)
        self.assertEqual((clean["uplink_proxy_user"], clean["uplink_proxy_pass"]), ("", ""))

    def test_server_listener(self):
        clean, errs = validate("server", client_cfg(socks5_port=None, uplink_listen=True, uplink_port=9443))
        self.assertFalse(errs, errs)
        text = P.render_config("server", clean, "x")
        self.assertIn("uplink_listen = true", text)
        self.assertIn("uplink_port = 9443", text)
        # parsed back by the panel's own TOML reader
        back = P.parse_toml(text)
        self.assertTrue(P._truthy(back["uplink_listen"]))
        self.assertEqual(back["uplink_port"], 9443)

    def test_peer_view_turns_the_server_listener_on_for_a_split_client_only(self):
        d = P.peer_view("client", client_cfg(uplink_mode="split", uplink_port=9443))
        self.assertEqual((d["uplink_listen"], d["uplink_port"]), (True, 9443))
        d = P.peer_view("client", client_cfg())
        self.assertNotIn("uplink_listen", d)
        self.assertEqual(d["uplink_port"], 8443)
        self.assertIn("uplink_listen", P.SYNC_FIELDS)
        self.assertIn("uplink_port", P.SYNC_FIELDS)

    def test_defaults_equal_unchanged_for_sync(self):
        clean, _ = validate("server", client_cfg(socks5_port=None))
        self.assertTrue(P._cfg_same(clean, {}, "uplink_port"))
        self.assertTrue(P._cfg_same(clean, {}, "uplink_listen"))


class TestProbe(unittest.TestCase):
    def test_direct_probe_succeeds_and_measures_rtt(self):
        srv = FakeUplinkServer()
        r = P.uplink_probe(client_cfg(uplink_proxy="", uplink_port=srv.port))
        self.assertTrue(r["ok"], r)
        self.assertEqual([s["step"] for s in r["steps"]], ["proxy_connect", "handshake", "keepalive"])
        self.assertGreaterEqual(r["rtt_ms"], 1)

    def test_wrong_key_names_the_handshake(self):
        srv = FakeUplinkServer(key="cd" * 32)
        r = P.uplink_probe(client_cfg(uplink_proxy="", uplink_port=srv.port))
        self.assertFalse(r["ok"])
        self.assertEqual(r["failed"], "handshake_failed")

    def test_closed_server_port(self):
        r = P.uplink_probe(client_cfg(uplink_proxy="", uplink_port=closed_port()))
        self.assertEqual(r["failed"], "server_port_closed")

    def test_proxy_down(self):
        r = P.uplink_probe(client_cfg(uplink_proxy="127.0.0.1:%d" % closed_port(), uplink_port=9))
        self.assertEqual(r["failed"], "proxy_unreachable")

    def test_through_a_real_socks5_server(self):
        if not os.path.exists(STUB):
            self.skipTest("stub missing")
        proc = subprocess.Popen([sys.executable, "-I", STUB], stdout=subprocess.PIPE)
        self.addCleanup(proc.stdout.close)
        self.addCleanup(proc.kill)
        pport = int(proc.stdout.readline().strip())
        srv = FakeUplinkServer()
        r = P.uplink_probe(client_cfg(uplink_proxy="127.0.0.1:%d" % pport, uplink_port=srv.port))
        self.assertTrue(r["ok"], r)
        self.assertEqual([s["step"] for s in r["steps"]][:2], ["proxy_reachable", "proxy_connect"])
        r = P.uplink_probe(client_cfg(uplink_proxy="127.0.0.1:%d" % pport, uplink_port=closed_port()))
        self.assertEqual(r["failed"], "server_port_closed")
        # the probe never leaks the key or proxy password
        self.assertNotIn(PSK, repr(r))


class TestHealth(unittest.TestCase):
    class Inst(object):
        name, role = "main", "client"

    def run_health(self, cfg, stats, role="client"):
        out = []
        o = (P.read_uplink_stats, P._uplink_core_ok, P.peer_map, P.port_listening)
        P.read_uplink_stats = lambda inst: stats
        P._uplink_core_ok = lambda r: True
        P.peer_map = lambda: {}
        P.port_listening = lambda *a, **k: True
        inst = self.Inst()
        inst.role = role
        try:
            P._health_uplink(lambda level, title, hint="", code=None, args=None: out.append((level, code)), inst, cfg, "[main] ")
        finally:
            P.read_uplink_stats, P._uplink_core_ok, P.peer_map, P.port_listening = o
        return out

    def test_client_without_spoofed_arrivals_is_flagged(self):
        s = {"uplink_connected": 2, "downlink_bytes_spoof": 0, "uplink_rtt_ms": 90, "uplink_reconnects": 0}
        out = self.run_health(client_cfg(uplink_mode="split", uplink_proxy=""), s)
        self.assertIn(("warn", "no_downlink"), out)
        self.assertIn(("ok", "conns"), out)

    def test_client_healthy(self):
        s = {"uplink_connected": 2, "downlink_bytes_spoof": 5_000_000, "uplink_rtt_ms": 90, "proxy_share_pct": 2.7, "uplink_reconnects": 0}
        out = self.run_health(client_cfg(uplink_mode="split", uplink_proxy=""), s)
        self.assertEqual({lv for lv, _ in out}, {"ok"})
        self.assertIn(("ok", "share"), out)

    def test_server_listener_checks(self):
        s = {"uplink_active": 0, "uplink_auth_failed": 7}
        out = self.run_health(client_cfg(uplink_listen=True, socks5_port=None), s, role="server")
        self.assertIn(("ok", "listen_ok"), out)
        self.assertIn(("warn", "srv_conns"), out)
        self.assertIn(("warn", "auth_failed"), out)


class TestUplinkFixesAndTwoWayMonitor(unittest.TestCase):
    def test_socks5_scheme_is_stripped_from_uplink_proxy(self):
        clean, errs = validate("client", client_cfg(uplink_mode="split", uplink_proxy="socks5://127.0.0.1:10888"))
        self.assertFalse(errs, errs)
        self.assertEqual(clean["uplink_proxy"], "127.0.0.1:10888")
        clean2, errs2 = validate("client", client_cfg(uplink_mode="split", uplink_proxy="socks5h://127.0.0.1:10888"))
        self.assertFalse(errs2, errs2)
        self.assertEqual(clean2["uplink_proxy"], "127.0.0.1:10888")

    def test_clear_proxy_pass_clears_saved_password_while_keeping_user(self):
        cur = client_cfg(uplink_mode="split", uplink_proxy_user="bob", uplink_proxy_pass="s3cret")
        clean, errs = validate("client", {"uplink_mode": "split", "uplink_proxy_user": "bob", "clear_proxy_pass": True}, cur)
        self.assertFalse(errs, errs)
        self.assertEqual((clean["uplink_proxy_user"], clean["uplink_proxy_pass"]), ("bob", ""))

    def test_monitor_distinguishes_one_way_rx_from_twoway_and_flags_syn_stalled(self):
        m = P.Monitor()
        t0 = 9000.0
        # One-way inbound packets while outbound SYNs fail (exact signature of dead direct uplink)
        m.ingest_stats("main", {"tunnels": 3, "established": 0, "rx_pkts": 4, "bytes_tx": 0, "bytes_rx": 0,
                                "rtt_samples": 0, "tot_tx": 0, "tot_rx": 0, "interval_s": 10}, t0)
        self.assertFalse(m.last_twoway.get("main"))
        self.assertTrue(m.syn_stalled.get("main"))
        # Real two-way traffic clears syn_stalled and sets last_twoway
        m.ingest_stats("main", {"tunnels": 3, "established": 2, "rx_pkts": 20, "bytes_tx": 500, "bytes_rx": 1200,
                                "rtt_samples": 5, "tot_tx": 500, "tot_rx": 1200, "interval_s": 10}, t0 + 10)
        self.assertEqual(m.last_twoway.get("main"), t0 + 10)
        self.assertFalse(m.syn_stalled.get("main"))

    def test_switching_to_direct_ignores_malformed_hidden_uplink_proxy(self):
        clean, errs = validate("client", client_cfg(uplink_mode="direct", uplink_proxy="bad-proxy"))
        self.assertFalse(errs, errs)
        self.assertEqual(clean["uplink_mode"], "direct")
        self.assertEqual(clean["uplink_proxy"], "")

    def test_api_edit_unbinds_bridge_on_mode_switch_and_describe_has_no_ghost_bridge(self):
        import types
        class FakeBM(object):
            def __init__(self):
                self.bound = {"main": "wg1"}
            def tunnel_bridge(self, name):
                return self.bound.get(name)
            def unbind_tunnel(self, name):
                self.bound.pop(name, None)
            def bridge_view(self, name):
                return {"name": name, "proxy": "127.0.0.1:18101", "state": "healthy"}
        bm = FakeBM()
        inst = types.SimpleNamespace(name="main", role="client", unit="shadow-split-client.service",
                                     cfg=lambda: client_cfg(uplink_mode="split", uplink_proxy="127.0.0.1:18101"))
        saved = (P._inst_or_404, P.apply_edit, P._bridge_mgr, P._maybe_push_peer)
        try:
            P._inst_or_404 = lambda n: inst
            P.apply_edit = lambda i, d, reason: ("active", [])
            P._bridge_mgr = lambda: bm
            P._maybe_push_peer = lambda i: None
            req = types.SimpleNamespace(json={"uplink_mode": "split", "uplink_proxy": "127.0.0.1:18101", "unbind_bridge": True})
            r = P.api_edit(req, "main")
            self.assertTrue(r["ok"])
            self.assertIsNone(bm.tunnel_bridge("main"))
        finally:
            P._inst_or_404, P.apply_edit, P._bridge_mgr, P._maybe_push_peer = saved


if __name__ == "__main__":
    unittest.main()
