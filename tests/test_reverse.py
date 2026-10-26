"""Reverse SOCKS5 (foreign -> Iran) in the panel: validation, rendering, secrets, and that nothing is written
unless the feature is used (a config without it stays byte-identical)."""
import unittest

from test_agent import P


def cfg(**kw):
    c = {"transport": "spoof", "real_ip": "10.0.0.1", "peer_real_ip": "203.0.113.5", "spoofed_ip": "8.8.4.4", "peer_spoofed_ip": "1.2.3.4",
         "spoofed_ip_pool": [], "allowed_peers": [], "data_port": 4000, "icmp_id": 100, "pre_shared_key": "ab" * 32, "tunnel_count": 4,
         "mtu": 1380, "initial_cwnd": 10.0, "max_retries": 8, "rto_min_ms": 200, "auto_restart": "on-failure", "restart_sec": 5,
         "interface": "eth0", "socks5_port": 1080}
    c.update(kw)
    return c


def validate(role, data, cur=None):
    o = (P.instances, P.port_listening, P.detect_iface)
    P.instances, P.port_listening, P.detect_iface = (lambda: []), (lambda *a, **k: False), (lambda ip: "eth0")
    try:
        return P.validate(role, data, "main", cur)
    finally:
        P.instances, P.port_listening, P.detect_iface = o


class TestReverse(unittest.TestCase):
    def test_a_config_without_the_feature_is_unchanged(self):
        for role in ("client", "server"):
            clean, errs = validate(role, cfg())
            self.assertFalse(errs, errs)
            self.assertNotIn("reverse", P.render_config(role, clean, "x"))

    def test_server_listener_renders_and_never_leaks_the_password(self):
        clean, errs = validate("server", cfg(socks5_port=None, reverse_socks_listen="127.0.0.1:1081", reverse_socks_user="bot", reverse_socks_pass="s3cret"))
        self.assertFalse(errs, errs)
        text = P.render_config("server", clean, "x")
        for line in ('reverse_socks_listen = "127.0.0.1:1081"', 'reverse_socks_user = "bot"', 'reverse_socks_pass = "s3cret"'):
            self.assertIn(line, text)
        red = P.redact(clean)
        self.assertNotIn("reverse_socks_pass", red)
        self.assertTrue(red["has_reverse_pass"])
        self.assertNotIn("s3cret", repr(red))
        # the password is kept when only the user is sent again, cleared with the user
        again, _ = validate("server", {"reverse_socks_listen": "127.0.0.1:1081", "reverse_socks_user": "bot"}, clean)
        self.assertEqual(again["reverse_socks_pass"], "s3cret")
        cleared, _ = validate("server", {"reverse_socks_listen": "127.0.0.1:1081", "reverse_socks_user": ""}, clean)
        self.assertEqual((cleared["reverse_socks_user"], cleared["reverse_socks_pass"]), ("", ""))

    def test_the_listener_must_be_loopback_unless_explicitly_public_with_credentials(self):
        base = dict(socks5_port=None, reverse_socks_listen="0.0.0.0:1081")
        _, errs = validate("server", cfg(**base))
        self.assertIn("reverse_socks_listen", errs)
        _, errs = validate("server", cfg(reverse_socks_public=True, **base))
        self.assertIn("reverse_socks_listen", errs)           # public needs a user / password
        _, errs = validate("server", cfg(reverse_socks_public=True, reverse_socks_user="u", reverse_socks_pass="p", **base))
        self.assertFalse(errs, errs)
        for bad in ("nonsense", "127.0.0.1", "127.0.0.1:99999", "localhost:1081"):
            _, errs = validate("server", cfg(socks5_port=None, reverse_socks_listen=bad))
            self.assertIn("reverse_socks_listen", errs, bad)

    def test_client_allowlist(self):
        clean, errs = validate("client", cfg(reverse_allow="127.0.0.1:8000, panel.example.com:443\n10.0.0.5:8000"))
        self.assertFalse(errs, errs)
        self.assertEqual(clean["reverse_allow"], ["127.0.0.1:8000", "panel.example.com:443", "10.0.0.5:8000"])
        text = P.render_config("client", clean, "x")
        self.assertIn('reverse_allow = ["127.0.0.1:8000", "panel.example.com:443", "10.0.0.5:8000"]', text)
        back = P.parse_toml(text)
        self.assertEqual(back["reverse_allow"], clean["reverse_allow"])
        wild, errs = validate("client", cfg(reverse_allow="*, *:443, site.example:*"))
        self.assertFalse(errs, errs)
        self.assertEqual(wild["reverse_allow"], ["*", "*:443", "site.example:*"])
        self.assertIn('reverse_allow = ["*", "*:443", "site.example:*"]', P.render_config("client", wild, "x"))
        for bad in ("noport", "host:0", "host:99999", "bad host:80", '"quote":80', "*:0", "*:abc", ":80"):
            _, errs = validate("client", cfg(reverse_allow=bad))
            self.assertIn("reverse_allow", errs, bad)

    def test_only_spoof_transport_and_it_is_not_synced_to_the_peer(self):
        _, errs = validate("client", cfg(transport="tcp", reverse_allow="127.0.0.1:8000"))
        self.assertTrue(errs)
        for k in ("reverse_socks_listen", "reverse_allow", "reverse_socks_pass"):
            self.assertNotIn(k, P.SYNC_FIELDS)
            self.assertNotIn(k, P.peer_view("client", cfg(reverse_allow=["127.0.0.1:8000"])))


if __name__ == "__main__":
    unittest.main()


# ---- "Test reverse proxy": walk the same path a program would, report the exact failing step ----------

import socket
import threading


class FakeReverse(object):
    """A fake reverse SOCKS5 on loopback: replies with the given code; on success serves one canned answer."""

    def __init__(self, code=0, answer=b"HTTP/1.0 200 OK\r\n\r\nhello", auth=None):
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(4)
        self.port = self.sock.getsockname()[1]
        self.code, self.answer, self.auth, self.seen = code, answer, auth, {}
        threading.Thread(target=self.run, daemon=True).start()

    def run(self):
        while True:
            try:
                c, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self.serve, args=(c,), daemon=True).start()

    def serve(self, c):
        try:
            g = c.recv(2)
            m = c.recv(g[1])
            if self.auth:
                c.sendall(b"\x05\x02")
                v = c.recv(2)
                u = c.recv(v[1])
                pl = c.recv(1)
                pw = c.recv(pl[0])
                ok = (u.decode(), pw.decode()) == self.auth
                c.sendall(b"\x01" + (b"\x00" if ok else b"\x01"))
                if not ok:
                    return
            else:
                c.sendall(b"\x05\x00")
            r = c.recv(4)
            n = c.recv(1)[0]
            self.seen["host"] = c.recv(n).decode()
            self.seen["port"] = int.from_bytes(c.recv(2), "big")
            c.sendall(bytes([5, self.code, 0, 1, 0, 0, 0, 0, 0, 0]))
            if self.code == 0:
                c.recv(1024)
                c.sendall(self.answer)
        except (OSError, IndexError):
            pass
        finally:
            c.close()


class TestReverseProbe(unittest.TestCase):
    def cfg(self, port, **kw):
        c = {"reverse_socks_listen": "127.0.0.1:%d" % port}
        c.update(kw)
        return c

    def steps(self, r):
        return [(s["step"], s["ok"]) for s in r["steps"]]

    def test_success_reports_bytes_and_first_line(self):
        f = FakeReverse()
        r = P.reverse_probe(self.cfg(f.port), "127.0.0.1:8000")
        self.assertTrue(r["ok"], r)
        self.assertEqual(f.seen, {"host": "127.0.0.1", "port": 8000})
        self.assertEqual(r["first_line"], "HTTP/1.0 200 OK")
        self.assertGreater(r["bytes"], 5)
        self.assertEqual([s for s, ok in self.steps(r)], ["proxy", "verdict", "data"])

    def test_each_verdict_has_its_own_failing_step_and_hint(self):
        for code, key in ((2, "denied"), (5, "refused"), (4, "unreachable"), (1, "general")):
            r = P.reverse_probe(self.cfg(FakeReverse(code=code).port), "10.9.9.9:81")
            self.assertFalse(r["ok"])
            self.assertEqual(r["failed"], key, code)

    def test_proxy_not_listening_and_bad_credentials(self):
        s = socket.socket()
        s.bind(("127.0.0.1", 0))
        dead = s.getsockname()[1]
        s.close()
        self.assertEqual(P.reverse_probe(self.cfg(dead), "127.0.0.1:8000")["failed"], "proxy_down")
        f = FakeReverse(auth=("bot", "right"))
        self.assertEqual(P.reverse_probe(self.cfg(f.port, reverse_socks_user="bot", reverse_socks_pass="wrong"), "127.0.0.1:8000")["failed"], "auth")
        self.assertTrue(P.reverse_probe(self.cfg(f.port, reverse_socks_user="bot", reverse_socks_pass="right"), "127.0.0.1:8000")["ok"])

    def test_connected_but_silent_service_is_named(self):
        r = P.reverse_probe(self.cfg(FakeReverse(answer=b"").port), "127.0.0.1:8000", timeout=2)
        self.assertFalse(r["ok"])
        self.assertEqual(r["failed"], "no_data")

    def test_bad_target_and_secrets(self):
        with self.assertRaises(ValueError):
            P.reverse_probe(self.cfg(1), "no-port")
        f = FakeReverse(auth=("bot", "s3cret"))
        r = P.reverse_probe(self.cfg(f.port, reverse_socks_user="bot", reverse_socks_pass="s3cret"), "127.0.0.1:8000")
        self.assertNotIn("s3cret", repr(r))
