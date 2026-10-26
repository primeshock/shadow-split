"""Updating through the local tunnel, then a SOCKS5 proxy (with user/password), then direct."""
import socket
import threading
import unittest

from test_agent import P


class FI(object):
    def __init__(self, name, role, sp):
        self.name, self.role, self.sp = name, role, sp

    def cfg(self):
        return {"socks5_port": self.sp}


class Base(unittest.TestCase):
    def setUp(self):
        keys = ("instances", "port_listening", "update_settings", "_github_get")
        self.o = {k: getattr(P, k) for k in keys}
        self.addCleanup(lambda: [setattr(P, k, v) for k, v in self.o.items()])


class TestRoutes(Base):
    def test_default_is_tunnel_then_proxy_then_direct(self):
        P.instances = lambda: [FI("main", "client", 1080), FI("s", "server", 0)]
        P.port_listening = lambda port, local=False: port == 1080
        P.update_settings = lambda: {"via_tunnel": True, "proxy": "bob:pw@10.1.1.1:1080"}
        r = P._update_routes()
        self.assertEqual([l for l, _ in r], ["tunnel:main", "proxy", "direct"])
        self.assertEqual(r[1][1]["user"], "bob")
        self.assertEqual(r[1][1]["pass"], "pw")

    def test_tunnel_can_be_switched_off_and_a_down_tunnel_is_skipped(self):
        P.instances = lambda: [FI("main", "client", 1080)]
        P.port_listening = lambda *a, **k: True
        P.update_settings = lambda: {"via_tunnel": False, "proxy": "10.1.1.1:1080"}
        self.assertEqual([l for l, _ in P._update_routes()], ["proxy", "direct"])
        P.update_settings = lambda: {"via_tunnel": True, "proxy": ""}
        P.port_listening = lambda *a, **k: False
        self.assertEqual([l for l, _ in P._update_routes()], ["direct"])

    def test_proxy_parsing(self):
        self.assertEqual(P._parse_proxy("socks5h://u:p@h.example:18561"), {"host": "h.example", "port": 18561, "user": "u", "pass": "p"})
        self.assertEqual(P._parse_proxy("1.2.3.4:1080")["user"], "")
        self.assertIsNone(P._parse_proxy("  "))
        for bad in ("nohost", "h:99999", "h:abc", "bad host:1"):
            with self.assertRaises(ValueError):
                P._parse_proxy(bad)

    def test_first_working_route_wins_and_errors_are_listed(self):
        P.instances = lambda: [FI("main", "client", 1080)]
        P.port_listening = lambda *a, **k: True
        P.update_settings = lambda: {"via_tunnel": True, "proxy": "10.1.1.1:1080"}
        seen = []

        def get(spec, timeout=8):
            seen.append(spec and spec["port"])
            if spec and spec["port"] == 1080 and spec["host"] == "127.0.0.1":
                raise OSError("tunnel down")
            return 200, b'{"sha": "abcdef1234567890"}'
        P._github_get = get
        sha, label, spec, err = P._latest_commit()
        self.assertEqual((sha, label, err), ("abcdef1234567890", "proxy", ""))
        P._github_get = lambda *a, **k: (_ for _ in ()).throw(OSError("no route"))
        sha, label, spec, err = P._latest_commit()
        self.assertEqual(sha, "")
        self.assertIn("tunnel:main: no route", err)
        self.assertIn("direct: no route", err)

    def test_proxy_env_carries_the_proxy_to_git_cargo_and_rustup(self):
        env = P._proxy_env({"host": "h", "port": 1, "user": "u@x", "pass": "p:w"})
        url = "socks5h://u%40x:p%3Aw@h:1"
        for k in ("ALL_PROXY", "https_proxy", "CARGO_HTTP_PROXY", "GIT_CONFIG_VALUE_0"):
            self.assertEqual(env[k], url)
        self.assertEqual(env["RUSTUP_USE_CURL"], "1")
        self.assertEqual(P._proxy_env(None), {})


class Req(object):
    def __init__(self, j=None):
        self.json = j or {}
        self.query = {}


class TestSettings(Base):
    def test_password_is_never_returned_and_kept_when_only_the_user_is_sent(self):
        P.save_panel({})
        r = P.api_update_settings_set(Req({"via_tunnel": True, "proxy": "bob:s3cret@10.1.1.1:1080"}))
        self.assertEqual(r, {"via_tunnel": True, "proxy": "bob@10.1.1.1:1080", "has_pass": True, "has_token": False})
        self.assertNotIn("s3cret", repr(P.api_update_settings_get(Req())))
        P.api_update_settings_set(Req({"proxy": "bob@10.1.1.1:1080"}))          # what the form sends back
        self.assertEqual(P._parse_proxy(P.load_panel()["update_proxy"])["pass"], "s3cret")
        r = P.api_update_settings_set(Req({"proxy": ""}))
        self.assertEqual(r["proxy"], "")
        with self.assertRaises(P.ApiError):
            P.api_update_settings_set(Req({"proxy": "nonsense"}))


class TestSocksClient(unittest.TestCase):
    def test_socks5_user_password_handshake_and_chunked_decoding(self):
        srv = socket.socket()
        srv.bind(("127.0.0.1", 0))
        srv.listen(1)
        got = {}

        def run():
            c, _ = srv.accept()
            c.recv(4)                                  # 05 02 00 02
            c.sendall(b"\x05\x02")
            h = c.recv(64)
            got["auth"] = h
            c.sendall(b"\x01\x00")
            c.recv(64)
            c.sendall(b"\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00")
            c.close()
        threading.Thread(target=run, daemon=True).start()
        s = P._socks5_connect("127.0.0.1", srv.getsockname()[1], "example.com", 443, 5, ("bob", "pw"))
        s.close()
        self.assertEqual(got["auth"], b"\x01\x03bob\x02pw")
        self.assertEqual(P._dechunk(b"4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n"), b"Wikipedia")


if __name__ == "__main__":
    unittest.main()
