"""Two real panel processes talking over HTTP (stub systemctl / ss / ip / journalctl).

Reproduces the owner's report: a second tunnel paired with "Generate" on one panel
broke the sync of every tunnel with that panel ("sync auth failed"), a push
restarted the other side even when nothing mirrored had changed, and a push
overwrote the receiver's own real_ip."""
import http.cookiejar
import json
import os
import re
import socket
import stat
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.request

from test_agent import P

HERE = os.path.dirname(os.path.abspath(__file__))
PW = "e2e-pass-0123456789"
PSK_MAIN, PSK_SHADOW = "11" * 32, "22" * 32

STUB_SYSTEMCTL = r'''#!/usr/bin/env python3
import os, sys
a = sys.argv[1:]
with open(os.environ["STUB_LOG"], "a") as f:
    f.write(" ".join(a) + "\n")
if a and a[0] == "show":
    units, skip = [], False
    for x in a[1:]:
        if skip:
            skip = False
            continue
        if x == "-p":
            skip = True
            continue
        if not x.startswith("-"):
            units.append(x)
    for u in units:
        print("Id=%s\nActiveState=active\nSubState=running\nMainPID=1\nNRestarts=0\n"
              "ActiveEnterTimestampMonotonic=1\nResult=success\n" % u)
'''
STUB_EMPTY = "#!/bin/sh\nexit 0\n"
STUB_IP = """#!/bin/sh
case "$*" in
  *"link show"*) echo "2: eth0: <BROADCAST,UP> mtu 1500" ;;
  *"addr show"*) echo "2: eth0    inet 10.9.9.9/24 brd 10.9.9.255 scope global eth0" ;;
esac
exit 0
"""


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def cfg(role, real, peer_real, sp, peer_sp, port, icmp, psk, **kw):
    c = {"transport": "spoof", "real_ip": real, "peer_real_ip": peer_real, "spoofed_ip": sp, "peer_spoofed_ip": peer_sp,
         "spoofed_ip_pool": [], "allowed_peers": [], "data_port": port, "icmp_id": icmp, "pre_shared_key": psk,
         "tunnel_count": 4, "mtu": 1380, "initial_cwnd": 10.0, "max_retries": 8, "rto_min_ms": 200,
         "auto_restart": "on-failure", "restart_sec": 5, "interface": "eth0", "reorder_tolerance_ms": 0}
    if role == "client":
        c["socks5_port"] = kw.pop("socks5_port", 1080)
    c.update(kw)
    return c


class Panel(object):
    def __init__(self, src, role, tunnels):
        self.dir = tempfile.mkdtemp(prefix="e2e-%s-" % role)
        self.port = free_port()
        self.etc, st, run, units, bin_ = [os.path.join(self.dir, x) for x in ("etc", "state", "run", "units", "bin")]
        for d in (self.etc, st, run, units, bin_, os.path.join(self.etc, "tunnels"), os.path.join(st, "monitor")):
            os.makedirs(d, exist_ok=True)
        open(os.path.join(units, "shadow-spoof-%s@.service" % role), "w").close()
        self.log = os.path.join(self.dir, "systemctl.log")
        for name, body in (("systemctl", STUB_SYSTEMCTL), ("journalctl", STUB_EMPTY), ("ss", STUB_EMPTY), ("ip", STUB_IP),
                           ("shadow-spoof-" + role, STUB_EMPTY)):
            p = os.path.join(bin_, name)
            with open(p, "w") as f:
                f.write(body)
            os.chmod(p, os.stat(p).st_mode | stat.S_IEXEC)
        with open(os.path.join(self.etc, "role"), "w") as f:
            f.write(role + "\n")
        for n, c in tunnels.items():
            path = os.path.join(self.etc, "config.toml") if n == "main" else os.path.join(self.etc, "tunnels", n + ".toml")
            with open(path, "w") as f:
                f.write(P.render_config(role, c, "e2e"))
        with open(os.path.join(self.etc, "panel.json"), "w") as f:
            json.dump({"bind": "127.0.0.1", "port": self.port, "tls": False, "pw": P.hash_pw(PW)}, f)
        env = dict(os.environ, SHADOW_ETC_DIR=self.etc, SHADOW_STATE_DIR=st, SHADOW_RUN_DIR=run, SHADOW_UNIT_DIR=units,
                   SHADOW_SYSTEMCTL=os.path.join(bin_, "systemctl"), SHADOW_JOURNALCTL=os.path.join(bin_, "journalctl"),
                   SHADOW_SS=os.path.join(bin_, "ss"), SHADOW_IP=os.path.join(bin_, "ip"), STUB_LOG=self.log,
                   SHADOW_BIN_DIR=bin_, SHADOW_PUBLIC_URL="http://127.0.0.1:%d" % self.port)
        self.out = open(os.path.join(self.dir, "panel.log"), "w")
        self.proc = subprocess.Popen([sys.executable, "-I", src, "panel"], env=env, stdout=self.out, stderr=subprocess.STDOUT)
        self.url = "http://127.0.0.1:%d" % self.port
        jar = http.cookiejar.CookieJar()
        self.op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))
        for _ in range(100):
            try:
                socket.create_connection(("127.0.0.1", self.port), timeout=0.2).close()
                break
            except OSError:
                time.sleep(0.1)
        self.csrf = self.call("POST", "/api/login", {"password": PW})["csrf"]

    def call(self, method, path, body=None, expect=200):
        data = json.dumps(body).encode() if body is not None else None
        r = urllib.request.Request(self.url + path, data=data, method=method, headers={"Content-Type": "application/json"})
        if getattr(self, "csrf", None):
            r.add_header("X-CSRF-Token", self.csrf)
        try:
            with self.op.open(r, timeout=30) as resp:
                status, raw = resp.status, resp.read()
        except urllib.error.HTTPError as e:
            status, raw = e.code, e.read()
        out = json.loads(raw.decode() or "{}")
        if expect is not None and status != expect:
            raise AssertionError("%s %s -> %d %s" % (method, path, status, out))
        return out

    def restarts(self, unit_part):
        try:
            with open(self.log) as f:
                return sum(1 for l in f if "restart" in l and unit_part in l)
        except OSError:
            return 0

    def toml(self, name):
        p = os.path.join(self.etc, "config.toml") if name == "main" else os.path.join(self.etc, "tunnels", name + ".toml")
        with open(p) as f:
            return f.read()

    def stop(self):
        self.proc.terminate()
        try:
            self.proc.wait(5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
        self.out.close()


class TwoPanels(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with open(os.path.join(HERE, "..", "install.sh")) as f:
            src = f.read()
        py = re.search(r"<<'SHADOW_PANEL_PY_EOF'\n(.*?)\nSHADOW_PANEL_PY_EOF", src, re.S).group(1)
        cls.src = os.path.join(tempfile.mkdtemp(prefix="e2e-src-"), "shadow_panel.py")
        with open(cls.src, "w") as f:
            f.write(py)

    def setUp(self):
        # A = foreign server, B = Iran client (B is behind NAT: its own real_ip is private)
        self.A = Panel(self.src, "server", {
            "main": cfg("server", "64.0.0.1", "37.0.0.2", "1.1.1.1", "2.2.2.2", 4000, 100, PSK_MAIN),
            "shadow": cfg("server", "64.0.0.1", "37.0.0.2", "1.1.1.1", "2.2.2.2", 4001, 101, PSK_SHADOW)})
        self.B = Panel(self.src, "client", {
            "main": cfg("client", "10.9.9.9", "64.0.0.1", "2.2.2.2", "1.1.1.1", 4000, 100, PSK_MAIN),
            "shadow": cfg("client", "10.9.9.9", "64.0.0.1", "2.2.2.2", "1.1.1.1", 4001, 101, PSK_SHADOW, socks5_port=1081)})
        self.addCleanup(self.A.stop)
        self.addCleanup(self.B.stop)
        tok = self.A.call("POST", "/api/peers/pair", {"tunnels": ["main"], "peer_url": self.B.url, "generate": True})["sync_token"]
        self.B.call("POST", "/api/peers/pair", {"tunnels": ["main"], "peer_url": self.A.url, "sync_token": tok})
        self.assertTrue(self.A.call("POST", "/api/peers/test", {"tunnel": "main"})["ok"])

    def test_pairing_a_second_tunnel_with_generate_keeps_the_existing_pairing_working(self):
        r = self.A.call("POST", "/api/peers/pair", {"tunnels": ["shadow"], "peer_url": self.B.url, "generate": True})
        res = self.A.call("POST", "/api/peers/test", {"tunnel": "main"})
        self.assertTrue(res["ok"], res)                                     # was: "peer: sync auth failed"
        self.assertEqual(res["tunnels"], {"main": True, "shadow": False})  # B has not paired shadow yet
        self.assertFalse(r.get("sync_token"))                              # nothing new to paste: the existing token is reused
        self.B.call("POST", "/api/peers/pair", {"tunnels": ["shadow"], "peer_url": self.A.url})
        res = self.A.call("POST", "/api/peers/test", {"tunnel": "shadow"})
        self.assertEqual(res["tunnels"], {"main": True, "shadow": True})

    def test_a_token_mismatch_is_reported_as_such_not_as_unreachable(self):
        self.B.call("POST", "/api/peers/pair", {"tunnels": ["main"], "peer_url": self.A.url, "sync_token": "another-token-0123456789"})
        res = self.A.call("POST", "/api/peers/test", {"tunnel": "main"})
        self.assertFalse(res["ok"])
        self.assertTrue(res.get("auth_failed"), res)
        self.assertIn("token", res["error"])

    def test_push_mirrors_shared_fields_and_keeps_the_receivers_own(self):
        self.B.call("POST", "/api/peers/pair", {"tunnels": ["shadow"], "peer_url": self.A.url})
        self.A.call("POST", "/api/peers/pair", {"tunnels": ["shadow"], "peer_url": self.B.url})
        out = self.A.call("PUT", "/api/tunnels/shadow", {"mtu": 1300})
        self.assertTrue(out["peer"]["ok"], out)
        tb = self.B.toml("shadow")
        self.assertIn("mtu = 1300", tb)
        self.assertIn('real_ip = "10.9.9.9"', tb)          # B's own (NAT) address, not A's view of it
        self.assertIn("socks5_port = 1081", tb)
        self.assertIn('interface = "eth0"', tb)
        self.assertIn('pre_shared_key = "%s"' % PSK_SHADOW, tb)

    def test_label_colour_and_note_follow_the_paired_panel_and_the_newer_one_wins(self):
        self.A.call("POST", "/api/peers/pair", {"tunnels": ["shadow"], "peer_url": self.B.url})
        self.B.call("POST", "/api/peers/pair", {"tunnels": ["shadow"], "peer_url": self.A.url})
        out = self.A.call("POST", "/api/tmeta", {"name": "shadow", "label": "Iran-1", "color": "red", "note": "uplink via X"})
        self.assertTrue(out["peer"]["ok"], out)
        got = {x["name"]: x for x in self.B.call("GET", "/api/overview")["tunnels"]}["shadow"]["tmeta"]
        self.assertEqual((got["label"], got["color"], got["note"]), ("Iran-1", "red", "uplink via X"))
        time.sleep(0.01)
        self.B.call("POST", "/api/tmeta", {"name": "shadow", "label": "Iran-2", "color": "bogus", "note": ""})
        got = {x["name"]: x for x in self.A.call("GET", "/api/overview")["tunnels"]}["shadow"]["tmeta"]
        self.assertEqual((got["label"], got["color"]), ("Iran-2", ""))      # unknown colours are dropped; newer edit wins

    def test_pwa_files_are_served_without_login_and_the_csp_allows_them(self):
        for path, ctype in (("/manifest.webmanifest", "application/manifest+json"), ("/sw.js", "application/javascript"),
                            ("/icon.svg", "image/svg+xml")):
            with urllib.request.urlopen(self.A.url + path, timeout=10) as r:
                self.assertEqual(r.status, 200)
                self.assertTrue(r.headers["Content-Type"].startswith(ctype), path)
                self.assertTrue(r.read())
        with urllib.request.urlopen(self.A.url + "/", timeout=10) as r:
            csp = r.headers["Content-Security-Policy"]
            html = r.read().decode()
        self.assertIn("manifest-src 'self'", csp)
        self.assertIn("worker-src 'self'", csp)
        self.assertNotIn("unsafe-inline", csp)
        self.assertIn("serviceWorker", html)

    def test_a_change_the_peer_does_not_mirror_does_not_restart_the_peer(self):
        self.A.call("POST", "/api/peers/pair", {"tunnels": ["shadow"], "peer_url": self.B.url})
        self.B.call("POST", "/api/peers/pair", {"tunnels": ["shadow"], "peer_url": self.A.url})
        before = self.B.restarts("@shadow")
        out = self.A.call("PUT", "/api/tunnels/shadow", {"max_retries": 12})   # side-local tuning
        self.assertTrue(out["peer"]["ok"], out)
        self.assertEqual(self.B.restarts("@shadow"), before)
        self.assertIn("max_retries = 8", self.B.toml("shadow"))



class OneLink(unittest.TestCase):
    """Copy a tunnel's link on one panel, paste it in the other's setup wizard: done."""
    setUpClass = TwoPanels.setUpClass

    def setUp(self):
        self.src = TwoPanels.src
        self.A = Panel(self.src, "server", {
            "main": cfg("server", "64.0.0.1", "37.0.0.2", "1.1.1.1", "2.2.2.2", 4000, 100, PSK_MAIN),
            "shadow": cfg("server", "64.0.0.1", "37.0.0.2", "1.1.1.1", "2.2.2.2", 4001, 101, PSK_SHADOW)})
        self.B = Panel(self.src, "client", {
            "main": cfg("client", "10.9.9.9", "64.0.0.1", "2.2.2.2", "1.1.1.1", 4000, 100, PSK_MAIN)})
        self.addCleanup(self.A.stop)
        self.addCleanup(self.B.stop)

    def paste(self, name):
        link = self.A.call("GET", "/api/tunnels/%s/link" % name)["link"]
        chk = self.B.call("POST", "/api/wizard/check", {"link": link, "interface": "eth0"})
        self.assertTrue(chk["ready"], chk["checks"])
        return chk, self.B.call("POST", "/api/wizard/apply", {"link": link, "interface": "eth0"})

    def test_one_paste_creates_the_tunnel_with_the_same_name_and_pairs_both_panels(self):
        chk, out = self.paste("shadow")
        self.assertEqual((out["name"], out["created"], out["paired"]), ("shadow", True, True), out)
        tb = self.B.toml("shadow")
        self.assertIn('pre_shared_key = "%s"' % PSK_SHADOW, tb)
        self.assertIn("data_port = 4001", tb)
        res = self.A.call("POST", "/api/peers/test", {"tunnel": "shadow"})
        self.assertTrue(res["ok"], res)
        self.assertEqual(res["tunnels"], {"shadow": True})
        res = self.B.call("POST", "/api/peers/test", {"tunnel": "shadow"})
        self.assertTrue(res["ok"], res)

    def test_an_existing_identical_tunnel_is_only_paired_and_tunnels_share_one_token(self):
        chk, out = self.paste("main")
        self.assertTrue(chk["pair_only"])
        self.assertEqual((out["created"], out["paired"]), (False, True), out)
        chk, out = self.paste("shadow")
        self.assertTrue(out["paired"], out)
        res = self.A.call("POST", "/api/peers/test", {"tunnel": "main"})
        self.assertEqual(res["tunnels"], {"main": True, "shadow": True}, res)
        self.assertEqual(len(self.A.call("GET", "/api/peers")["peers"]), 1)   # one panel, one group

    def test_a_wrong_pairing_code_does_not_pair(self):
        link = self.A.call("GET", "/api/tunnels/shadow/link")["link"]
        d = P.parse_link(link)
        d["sync"]["code"] = "forged-code-0123456789"
        bad = "shadowspoof://" + P.base64.urlsafe_b64encode(json.dumps(d).encode()).decode().rstrip("=")
        out = self.B.call("POST", "/api/wizard/apply", {"link": bad, "interface": "eth0"})
        self.assertTrue(out["created"])
        self.assertFalse(out["paired"])
        self.assertIn("pairing code", out["pair_error"])
        self.assertEqual(self.A.call("GET", "/api/peers")["peers"], [])


if __name__ == "__main__":
    unittest.main()
