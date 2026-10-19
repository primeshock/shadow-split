"""Session 4 tools: redacted diagnostics (and proof nothing secret leaks), the speed test through a SOCKS5
port, MTU apply-and-verify with automatic revert, configuration export / import with a diff, and
the second-side setup check.  Everything runs against fakes (no systemd, no raw sockets)."""
import json
import os
import select
import socket
import struct
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from test_agent import P

PSK = "ab" * 32                       # a 64-hex pre-shared key
PSK2 = "cd" * 32
BOT = "123456789:AAH-fake_token_for_tests_0123456789abc"
SYNC = "sync-token-ABCDEFGH-0123456789"
PW = "old-password-123"


def full_cfg(**kw):
    c = {"transport": "spoof", "real_ip": "10.0.0.1", "peer_real_ip": "203.0.113.5", "spoofed_ip": "8.8.4.4", "peer_spoofed_ip": "1.2.3.4",
         "spoofed_ip_pool": [], "allowed_peers": [], "data_port": 4000, "icmp_id": 100, "pre_shared_key": PSK, "tunnel_count": 4,
         "mtu": 1380, "initial_cwnd": 10.0, "max_retries": 8, "rto_min_ms": 200, "auto_restart": "on-failure", "restart_sec": 5,
         "interface": "eth0", "socks5_port": 1080}
    c.update(kw)
    return c


class FI(object):
    def __init__(self, name="main", role="client", **kw):
        self.name, self.role, self.kw = name, role, kw
        self.unit = "shadow-split-%s@%s.service" % (role, name)
        self.path = P.CONF_MAIN

    def cfg(self):
        return full_cfg(**self.kw)


class Base(unittest.TestCase):
    def setUp(self):
        self.o = {k: getattr(P, k) for k in ("instances", "systemd_show", "get_role", "read_logs", "api_health", "port_listening",
                                              "SPEED_FILE", "detect_ip", "list_ifaces", "detect_iface", "find_inst")}
        self.addCleanup(lambda: [setattr(P, k, v) for k, v in self.o.items()])
        self.insts = [FI("main"), FI("b", socks5_port=1081, pre_shared_key=PSK2, data_port=4001, icmp_id=101)]
        P.instances = lambda: list(self.insts)
        P.find_inst = lambda n: next((i for i in self.insts if i.name == n), None)
        P.get_role = lambda: "client"
        P.systemd_show = lambda units: {u: {"Id": u, "ActiveState": "active", "SubState": "running", "MainPID": "1", "NRestarts": "0",
                                            "ActiveEnterTimestampMonotonic": "1", "Result": "success"} for u in units}
        P.SPEED_FILE = os.path.join(tempfile.mkdtemp(), "speed.json")
        for f in (P.PANEL_JSON, P.TG_TOKEN_FILE):
            if os.path.exists(f):
                os.remove(f)
        P.save_panel({"pw": P.hash_pw(PW), "peers": {"main": {"peer_url": "https://peer.example:7777", "sync_token": SYNC, "sync_proxy": ""}},
                      "telegram": {"enabled": True, "admins": [{"id": 5, "level": "full", "name": "me"}]}})
        P.atomic_write(P.TG_TOKEN_FILE, BOT + "\n", 0o600)
        P._JOBS.clear()

    def req(self, body=None, **q):
        r = P.Req()
        r.json, r.query, r.token = body if body is not None else {}, {k: [v] for k, v in q.items()}, ""
        return r


# ------------------------------------------------------------------ diagnostics ---
class Diagnostics(Base):
    SECRETS = (PSK, PSK2, BOT, SYNC)

    def test_nothing_secret_is_in_the_report(self):
        link = P.make_link("main", "client", full_cfg())
        P.SESSIONS["s1"] = {"csrf": "csrf-token-SECRET-123456", "exp": time.time() + 99}
        self.addCleanup(lambda: P.SESSIONS.pop("s1", None))
        h = P.load_panel()["pw"]
        P.read_logs = lambda inst, n=300, **k: [
            {"ts": time.time(), "level": "INFO", "msg": "config pre_shared_key = %s loaded" % PSK},
            {"ts": time.time(), "level": "WARN", "msg": "setup link %s was used" % link},
            {"ts": time.time(), "level": "INFO", "msg": "bot %s token %s" % (BOT, BOT)},
            {"ts": time.time(), "level": "INFO", "msg": "sync token=%s csrf csrf-token-SECRET-123456 key %s" % (SYNC, "ef" * 40)},
            {"ts": time.time(), "level": "INFO", "msg": "hash %s salt %s" % (h["hash"], h["salt"])}]
        P.api_health = lambda req: {"checks": [{"level": "ok", "title": "key %s is fine" % PSK, "hint": ""}]}
        text = P.diag_report()
        for secret in self.SECRETS + ("csrf-token-SECRET-123456", h["hash"], h["salt"], "ef" * 40, link):
            self.assertNotIn(secret, text, "leaked: %s" % secret[:12])
        self.assertNotIn("shadowsplit://", text)
        self.assertIn("[redacted]", text)
        # still useful
        self.assertIn(P.PANEL_VERSION, text)
        for needle in ("== Health ==", "== Tunnels", "main", "mtu = 1380", "== Last 200 log lines", "interface = eth0"):
            self.assertIn(needle, text)
        self.assertIn("has_key = True", text)

    def test_the_scrubber_also_catches_unknown_secrets_by_shape(self):
        out = P.diag_scrub("pre_shared_key = deadbeef1234  token: abcdef  password=hunter2 key %s" % ("a1" * 30), secrets_=set())
        for bad in ("deadbeef1234", "abcdef", "hunter2", "a1" * 30):
            self.assertNotIn(bad, out)
        self.assertEqual(P.diag_scrub("nothing to hide here 12345", secrets_=set()), "nothing to hide here 12345")

    def test_the_api_returns_a_file_name_and_text(self):
        P.read_logs = lambda inst, n=300, **k: []
        P.api_health = lambda req: {"checks": []}
        out = P.api_diagnostics(self.req())
        self.assertTrue(out["name"].startswith("shadow-diagnostics-") and out["name"].endswith(".txt"))
        self.assertIn("SHADOW SPOOF DIAGNOSTICS", out["text"])


# ------------------------------------------------------------------- speed test ---
class FakeHttp(object):
    def __init__(self, size=65536 * 46, status=200):
        outer = self
        self.size, self.status, self.hits = size, status, 0

        class H(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_GET(self):
                outer.hits += 1
                self.send_response(outer.status)
                self.send_header("Content-Length", str(outer.size))
                self.end_headers()
                try:
                    sent = 0
                    while sent < outer.size:
                        self.wfile.write(b"x" * 65536)
                        sent += 65536
                except OSError:
                    pass
        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.port = self.srv.server_address[1]
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def stop(self):
        self.srv.shutdown()
        self.srv.server_close()


class FakeSocks(object):
    """A minimal SOCKS5 proxy (no auth) that sends every CONNECT to one local port."""

    def __init__(self, target_port):
        self.target, self.requests = target_port, []
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(16)
        self.port = self.sock.getsockname()[1]
        threading.Thread(target=self._accept, daemon=True).start()

    def _accept(self):
        while True:
            try:
                c, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self._serve, args=(c,), daemon=True).start()

    def _serve(self, c):
        try:
            c.recv(3)
            c.sendall(b"\x05\x00")
            head = c.recv(4)
            n = c.recv(1)[0]
            host = c.recv(n).decode()
            c.recv(2)
            self.requests.append(host)
            up = socket.create_connection(("127.0.0.1", self.target), timeout=5)
            c.sendall(b"\x05\x00\x00\x01" + b"\x00" * 6)
            while True:
                r, _, _ = select.select([c, up], [], [], 5)
                if not r:
                    break
                for s in r:
                    data = s.recv(65536)
                    if not data:
                        return
                    (up if s is c else c).sendall(data)
        except OSError:
            pass
        finally:
            c.close()

    def stop(self):
        self.sock.close()


class SpeedTest(Base):
    def setUp(self):
        super().setUp()
        self.http = FakeHttp()
        self.socks = FakeSocks(self.http.port)
        self.addCleanup(self.http.stop)
        self.addCleanup(self.socks.stop)
        self.insts[0].kw["socks5_port"] = self.socks.port
        P.port_listening = lambda port, local=False: port == self.socks.port

    def test_parallel_download_through_the_socks_port(self):
        res = P.speedtest_run(self.insts[0], "http://speed.example/file", streams=3, seconds=5)
        self.assertTrue(res["success"], res)
        self.assertEqual((res["streams"], res["ok_streams"]), (3, 3))
        self.assertEqual(res["bytes"], 3 * 65536 * 46)
        self.assertGreater(res["mbps"], 1)
        self.assertIsNotNone(res["ttfb_ms"])
        self.assertEqual(self.socks.requests, ["speed.example"] * 3)           # it really went through the proxy
        self.assertEqual(P.speed_history("main")[-1]["ts"], res["ts"])

    def test_a_failing_server_reports_the_error(self):
        self.http.status = 503
        res = P.speedtest_run(self.insts[0], "http://speed.example/file", streams=2, seconds=3)
        self.assertFalse(res["success"])
        self.assertEqual(res["ok_streams"], 0)
        self.assertIn("503", res["error"])

    def test_it_needs_a_listening_client_tunnel(self):
        P.port_listening = lambda *a, **k: False
        with self.assertRaises(P.ApiError) as cx:
            P.speedtest_run(self.insts[0], "http://speed.example/f")
        self.assertEqual(cx.exception.status, 409)
        with self.assertRaises(P.ApiError) as cx:
            P.speedtest_run(FI("srv", role="server"), "http://speed.example/f")
        self.assertEqual(cx.exception.status, 400)

    def test_url_rules(self):
        for bad in ("ftp://x.example/f", "http://127.0.0.1/f", "http://10.1.2.3/f", "https://localhost/f", "http://192.168.0.9/f",
                    "http://[::1]/f", "javascript:alert(1)", "http://" + "a" * 500 + ".com"):
            with self.assertRaises(P.ApiError, msg=bad):
                P.speed_check_url(bad)
        self.assertEqual(P.speed_check_url(""), P.SPEED_DEFAULT_URL)
        self.assertEqual(P.speed_check_url("https://example.com/x?y=1"), "https://example.com/x?y=1")

    def test_only_the_last_50_are_kept_per_tunnel_and_a_busy_lock_refuses_a_second_run(self):
        for k in range(60):
            P._speed_save({"ts": 1000.0 + k, "name": "main", "mbps": k})
        P._speed_save({"ts": 5000.0, "name": "b", "mbps": 1})
        self.assertEqual(len(P.speed_history("main")), 50)
        self.assertEqual(P.speed_history("main")[-1]["mbps"], 59)
        self.assertEqual(len(P.speed_history("b")), 1)
        P._SPEED_LOCK.acquire()
        try:
            with self.assertRaises(P.ApiError) as cx:
                P.speedtest_run(self.insts[0], "http://speed.example/f")
            self.assertEqual(cx.exception.status, 409)
        finally:
            P._SPEED_LOCK.release()

    def test_the_bot_action_runs_it_locally_only(self):
        self.assertIn("Mbps", P._tg_local_action("tunnel_speed", "main").replace("speed test main: ", ""))
        self.assertEqual(P.TG_ACTIONS["tunnel_speed"], ("operate", False))
        with self.assertRaises(P.ApiError):
            P.tg_execute("tunnel_speed", "peer1", "main")                 # never relayed: the peer call would time out
        with self.assertRaises(P.ApiError):
            P.api_sync_action(self._sync_req({"action": "tunnel_speed", "name": "main"}))

    def _sync_req(self, body):
        r = self.req(body)
        r.sync_allowed = {"main"}
        return r

    def test_clear_only_removes_that_tunnels_results(self):
        P._speed_save({"ts": 1.0, "name": "main", "mbps": 1})
        P._speed_save({"ts": 2.0, "name": "b", "mbps": 2})
        self.assertEqual(P.api_speedtest_clear(self.req({"name": "main"}))["removed"], 1)
        self.assertEqual(P.speed_history("main"), [])
        self.assertEqual(len(P.speed_history("b")), 1)

    def test_api(self):
        out = P.api_speedtest_run(self.req({"name": "main", "url": "http://speed.example/f", "streams": 2, "seconds": 3}))
        self.assertTrue(out["success"])
        got = P.api_speedtest_get(self.req(name="main"))
        self.assertEqual(len(got["results"]), 1)
        self.assertEqual(got["default_url"], P.SPEED_DEFAULT_URL)


# ---------------------------------------------------------------------- MTU job ---
class MtuJob(Base):
    def setUp(self):
        super().setUp()
        self.real_job = P.mtu_verify_job
        self.addCleanup(lambda: setattr(P, "mtu_verify_job", self.real_job))
        self.applied, self.pushed = [], []
        self.speeds = []
        self.o2 = (P.speedtest_run, P.apply_edit, P._maybe_push_peer, P._wait_tunnel_up)
        self.addCleanup(lambda: (setattr(P, "speedtest_run", self.o2[0]), setattr(P, "apply_edit", self.o2[1]),
                                 setattr(P, "_maybe_push_peer", self.o2[2]), setattr(P, "_wait_tunnel_up", self.o2[3])))
        P.speedtest_run = lambda inst, url=None, **k: self.speeds.pop(0)
        P.apply_edit = lambda inst, data, note="": (self.applied.append(data["mtu"]), inst.kw.__setitem__("mtu", data["mtu"]))[0]
        P._maybe_push_peer = lambda inst: self.pushed.append(inst.cfg()["mtu"])
        P._wait_tunnel_up = lambda inst, timeout=45: True

    def run_job(self, new=1300):
        P._job_set("j", step="start")
        P.mtu_verify_job("j", self.insts[0], new, P.SPEED_DEFAULT_URL)
        return P._JOBS["j"]

    def test_a_better_mtu_is_kept(self):
        self.speeds = [{"success": True, "mbps": 100.0}, {"success": True, "mbps": 120.0}]
        j = self.run_job()
        self.assertEqual((j["decision"], j["mtu"]), ("kept", 1300))
        self.assertEqual(self.applied, [1300])
        self.assertEqual(self.pushed, [1300])                                 # the peer gets the same value
        self.assertEqual(self.insts[0].cfg()["mtu"], 1300)

    def test_a_worse_mtu_is_reverted_automatically(self):
        self.speeds = [{"success": True, "mbps": 100.0}, {"success": True, "mbps": 80.0}]
        j = self.run_job()
        self.assertEqual((j["decision"], j["mtu"]), ("reverted", 1380))
        self.assertEqual(self.applied, [1300, 1380])
        self.assertEqual(self.insts[0].cfg()["mtu"], 1380)
        self.assertEqual(self.pushed, [1300, 1380])

    def test_slightly_slower_within_ten_percent_is_still_kept(self):
        self.speeds = [{"success": True, "mbps": 100.0}, {"success": True, "mbps": 95.0}]
        self.assertEqual(self.run_job()["decision"], "kept")

    def test_a_failed_after_test_reverts(self):
        self.speeds = [{"success": True, "mbps": 100.0}, {"success": False, "mbps": 0.0}]
        self.assertEqual(self.run_job()["decision"], "reverted")
        self.assertEqual(self.insts[0].cfg()["mtu"], 1380)

    def test_when_the_tunnel_does_not_come_back_it_is_reverted(self):
        self.speeds = [{"success": True, "mbps": 100.0}]
        P._wait_tunnel_up = lambda inst, timeout=45: len(self.applied) > 1   # up again only after the revert
        j = self.run_job()
        self.assertEqual(j["step"], "error")
        self.assertEqual(self.insts[0].cfg()["mtu"], 1380)
        self.assertEqual(self.applied, [1300, 1380])

    def test_an_error_before_applying_leaves_everything_alone(self):
        def boom(inst, url=None, **k):
            raise P.ApiError(409, "tunnel not listening")
        P.speedtest_run = boom
        j = self.run_job()
        self.assertEqual((j["step"], j["decision"]), ("error", "reverted"))
        self.assertEqual(self.applied, [])

    def test_api_validation_and_the_single_job_rule(self):
        for body in ({"name": "main", "mtu": 100}, {"name": "main", "mtu": 9000}, {"name": "main"}):
            with self.assertRaises(P.ApiError):
                P.api_mtu_apply(self.req(body))
        self.insts.append(FI("srv", role="server"))
        with self.assertRaises(P.ApiError):
            P.api_mtu_apply(self.req({"name": "srv", "mtu": 1300}))
        started = threading.Event()
        P.mtu_verify_job = lambda *a: started.wait(0.05)
        out = P.api_mtu_apply(self.req({"name": "main", "mtu": 1300}))
        self.assertIn(out["job"], P._JOBS)
        with self.assertRaises(P.ApiError) as cx:
            P.api_mtu_apply(self.req({"name": "main", "mtu": 1290}))
        self.assertEqual(cx.exception.status, 409)
        self.assertEqual(P.api_mtu_job(self.req(id=out["job"]))["step"], "start")
        with self.assertRaises(P.ApiError):
            P.api_mtu_job(self.req(id="nope"))



# ------------------------------------------------------------ export / import ---
class ConfigBundle(Base):
    def setUp(self):
        super().setUp()
        self.edits, self.created = [], []
        self.o3 = (P.apply_edit, P._maybe_push_peer, P.api_create)
        self.addCleanup(lambda: (setattr(P, "apply_edit", self.o3[0]), setattr(P, "_maybe_push_peer", self.o3[1]), setattr(P, "api_create", self.o3[2])))
        P.apply_edit = lambda inst, data, note="": self.edits.append((inst.name, dict(data), note))
        P._maybe_push_peer = lambda inst: None
        P.api_create = lambda req: self.created.append(req.json) or {"ok": True}

    def bundle(self):
        return P.api_config_export(self.req({"password": PW}))["bundle"]

    def test_export_needs_the_password_and_has_the_keys(self):
        with self.assertRaises(P.ApiError) as cx:
            P.api_config_export(self.req({"password": "nope-nope-12345"}))
        self.assertEqual(cx.exception.status, 403)
        b = self.bundle()
        self.assertEqual((b["format"], b["role"], sorted(b["tunnels"])), (P.CFG_FORMAT, "client", ["b", "main"]))
        self.assertEqual(b["tunnels"]["main"]["pre_shared_key"], PSK)
        self.assertEqual(P.tg_audit_read()[-1]["action"], "config export")

    def test_preview_shows_changes_without_revealing_keys(self):
        b = self.bundle()
        b["tunnels"]["main"]["mtu"] = 1200
        b["tunnels"]["main"]["pre_shared_key"] = PSK2
        b["tunnels"]["new1"] = dict(full_cfg(data_port=4100, icmp_id=150, socks5_port=1085))
        prev = P.api_config_preview(self.req({"bundle": b}))
        items = {i["name"]: i for i in prev["items"]}
        self.assertEqual(items["b"]["status"], "same")
        self.assertEqual(items["new1"]["status"], "new", items["new1"])
        self.assertEqual(items["main"]["status"], "changed")
        fields = {d["field"]: d for d in items["main"]["diff"]}
        self.assertEqual((fields["mtu"]["old"], fields["mtu"]["new"]), (1380, 1200))
        self.assertTrue(fields["pre_shared_key"]["old"].startswith("(key "))
        blob = json.dumps(prev)
        self.assertNotIn(PSK, blob)
        self.assertNotIn(PSK2, blob)

    def test_wrong_files_are_refused(self):
        for bad in (None, {}, {"format": "other", "tunnels": {}}, {"format": P.CFG_FORMAT, "role": "server", "tunnels": {}},
                    {"format": P.CFG_FORMAT, "role": "client", "tunnels": []}):
            with self.assertRaises(P.ApiError):
                P.api_config_preview(self.req({"bundle": bad}))
        b = self.bundle()
        b["tunnels"]["main"]["mtu"] = 99999
        b["tunnels"]["../etc"] = full_cfg()
        items = {i["name"]: i for i in P.api_config_preview(self.req({"bundle": b}))["items"]}
        self.assertEqual(items["main"]["status"], "invalid")
        self.assertIn("mtu", items["main"]["errors"])
        self.assertEqual(items["../etc"]["status"], "invalid")

    def test_apply_needs_the_password_and_only_touches_the_chosen_tunnels(self):
        b = self.bundle()
        b["tunnels"]["main"]["mtu"] = 1200
        b["tunnels"]["b"]["mtu"] = 1100
        b["tunnels"]["fresh"] = full_cfg(data_port=4200, icmp_id=7, socks5_port=1090)
        with self.assertRaises(P.ApiError) as cx:
            P.api_config_apply(self.req({"bundle": b, "names": ["main"], "password": "wrong-wrong-1"}))
        self.assertEqual(cx.exception.status, 403)
        self.assertEqual(self.edits, [])
        out = P.api_config_apply(self.req({"bundle": b, "names": ["main", "fresh", "ghost"], "password": PW}))
        self.assertEqual([(r["name"], r["ok"]) for r in out["results"]], [("main", True), ("fresh", True), ("ghost", False)])
        self.assertEqual([e[0] for e in self.edits], ["main"])               # b was not selected
        self.assertEqual(self.created[0]["name"], "fresh")
        self.assertEqual(P.tg_audit_read()[-1]["action"], "config import")


# ------------------------------------------------------------------- wizard ---
class Wizard(Base):
    def setUp(self):
        super().setUp()
        from unittest import mock
        pa = mock.patch.object(P.os, "access", return_value=True)
        pa.start()
        self.addCleanup(pa.stop)
        P.detect_ip = lambda: "203.0.113.5"
        P.list_ifaces = lambda: ["eth0", "lo"]
        P.detect_iface = lambda ip: "eth0"
        P.port_listening = lambda port, local=False: False
        self.o4 = (P.suggest_tunnel_defaults,)
        P.suggest_tunnel_defaults = lambda: (4555, 77, 1095)
        self.addCleanup(lambda: setattr(P, "suggest_tunnel_defaults", self.o4[0]))
        # the OTHER side (a server) made this link for us (a client)
        other = full_cfg(real_ip="203.0.113.5", peer_real_ip="10.0.0.1", spoofed_ip="1.2.3.4", peer_spoofed_ip="8.8.4.4", data_port=4999, icmp_id=33)
        other.pop("socks5_port")
        self.link = P.make_link("remote", "server", other)

    def levels(self, out):
        return {c["title"]: c["level"] for c in out["checks"]}

    def test_a_good_link_gives_a_ready_checklist_and_prefilled_fields(self):
        out = P.api_wizard_check(self.req({"link": self.link, "name": "second"}))
        self.assertTrue(out["ready"], out["checks"])
        self.assertEqual(out["name"], "remote")                             # always the other panel's name
        self.assertFalse(out["pair_only"])
        self.assertEqual(out["fields"]["pre_shared_key"], PSK)
        self.assertEqual(out["fields"]["interface"], "eth0")
        self.assertEqual(out["fields"]["socks5_port"], 1095)
        self.assertEqual(out["fields"]["data_port"], 4999)
        self.assertFalse([c for c in out["checks"] if c["level"] == "fail"])

    def test_problems_are_named(self):
        P.get_role = lambda: "server"                                       # the link is for a client
        out = P.api_wizard_check(self.req({"link": self.link}))
        self.assertFalse(out["ready"])
        self.assertTrue([c for c in out["checks"] if c["level"] == "fail" and "meant for" in c["title"]])
        P.get_role = lambda: "client"
        P.list_ifaces = lambda: ["lo"]
        P.detect_iface = lambda ip: ""
        self.insts.append(FI("remote", data_port=4321))                     # a different tunnel with that name
        out = P.api_wizard_check(self.req({"link": self.link}))
        titles = " | ".join(c["title"] for c in out["checks"] if c["level"] == "fail")
        self.assertIn("interface", titles)
        self.assertIn("a different tunnel named 'remote'", titles)

    def test_ports_in_use_are_flagged_and_a_free_socks_port_is_chosen(self):
        P.port_listening = lambda port, local=False: port in (4999, 1080)
        out = P.api_wizard_check(self.req({"link": self.link, "name": "second"}))
        warn = " | ".join(c["title"] for c in out["checks"] if c["level"] == "warn")
        self.assertIn("data port 4999", warn)
        self.assertEqual(out["fields"]["socks5_port"], 1095)

    # regression guard for the owner's report: the wizard must create exactly what the old "Import link" flow created
    FORM_KEYS = ("name", "transport", "real_ip", "peer_real_ip", "spoofed_ip", "peer_spoofed_ip", "spoofed_ip_pool", "allowed_peers",
                 "data_port", "icmp_id", "interface", "socks5_port", "mtu", "initial_cwnd", "max_retries", "rto_min_ms",
                 "reorder_tolerance_ms", "tunnel_count", "auto_restart", "restart_sec", "periodic_restart_h", "pre_shared_key")

    def _old_import_payload(self):
        """/api/link/parse fields as formModal('create', null, fields) posts them (prefill > meta defaults > 'auto')."""
        pre = P.api_link_parse(self.req({"link": self.link}))["fields"]
        dflt = P.api_meta(self.req())["defaults"]
        out = {}
        for k in self.FORM_KEYS:
            v = pre.get(k) if pre.get(k) is not None else (dflt.get(k) if k in dflt else ("auto" if k == "interface" else ""))
            out[k] = ",".join(v) if isinstance(v, list) else str(v)
        out["name"] = "second"
        return out

    def _wizard_payload(self):
        w = P.api_wizard_check(self.req({"link": self.link, "name": "second"}))
        d = {"name": w["name"]}
        for k, v in w["fields"].items():
            d[k] = ",".join(v) if isinstance(v, list) else str(v)
        return d

    def _render(self, payload):
        clean, errs = P.validate("client", payload, "second", None)
        self.assertEqual(errs, {})
        clean.pop("_warn", None)
        return P.render_config("client", clean, "x")

    def test_the_wizard_creates_the_same_config_as_the_old_import_flow(self):
        self.assertEqual(self._render(self._wizard_payload()), self._render(self._old_import_payload()))
        cfg = self._render(self._wizard_payload())
        for line in ('real_ip = "10.0.0.1"', 'peer_real_ip = "203.0.113.5"', 'spoofed_ip = "8.8.4.4"', 'peer_spoofed_ip = "1.2.3.4"',
                     "data_port = 4999", "icmp_id = 33", 'pre_shared_key = "%s"' % PSK):
            self.assertIn(line, cfg)

    def test_an_interface_can_be_chosen_when_it_is_not_detected(self):
        P.detect_iface = lambda ip: ""                                   # behind NAT: real_ip is not on a local interface
        out = P.api_wizard_check(self.req({"link": self.link, "name": "second"}))
        self.assertFalse(out["ready"])
        self.assertIn("eth0", out["ifaces"])
        out = P.api_wizard_check(self.req({"link": self.link, "name": "second", "interface": "eth0"}))
        self.assertTrue(out["ready"], out["checks"])
        self.assertEqual(out["fields"]["interface"], "eth0")

    def test_the_same_tunnel_already_here_is_only_paired(self):
        self.insts.append(FI("remote", real_ip="10.0.0.1", peer_real_ip="203.0.113.5", data_port=4999, icmp_id=33))
        out = P.api_wizard_check(self.req({"link": self.link, "name": "ignored"}))
        self.assertTrue(out["pair_only"], out["checks"])
        self.assertTrue(out["ready"], out["checks"])
        self.assertEqual(out["name"], "remote")

    def test_links_with_and_without_pairing_info(self):
        out = P.api_wizard_check(self.req({"link": self.link}))
        self.assertIsNone(out["sync"])
        self.assertTrue([c for c in out["checks"] if c["level"] == "warn" and "no pairing info" in c["title"]])
        d = P.parse_link(self.link)
        d["sync"] = {"url": "https://203.0.113.5:7777", "code": "c0de"}
        link2 = "shadowsplit://" + P.base64.urlsafe_b64encode(json.dumps(d).encode()).decode().rstrip("=")
        out = P.api_wizard_check(self.req({"link": link2}))
        self.assertEqual(out["sync"]["url"], "https://203.0.113.5:7777")
        self.assertNotIn("sync", out["fields"])
        self.assertNotIn("sync", P.api_link_parse(self.req({"link": link2}))["fields"])

    def test_garbage_links_are_rejected(self):
        for bad in ("", "nonsense", "shadowsplit://!!!", "http://x"):
            with self.assertRaises(P.ApiError):
                P.api_wizard_check(self.req({"link": bad}))


class ScheduledRestart(Base):
    def test_validation(self):
        base = full_cfg()
        for v, ok in ((0, True), ("", True), (6, True), ("720", True), (721, False), (-1, False), ("x", False)):
            clean, errs = P.validate("client", dict(base, periodic_restart_h=v), "main", {})
            self.assertEqual("periodic_restart_h" in errs, not ok, v)
        clean, errs = P.validate("client", dict(base, periodic_restart_h=6), "main", {})
        self.assertEqual(clean["periodic_restart_h"], 6)

    def test_dropin_runtime_max_and_restart_on_failure(self):
        d = tempfile.mkdtemp()
        o = (P.UNIT_DIR, P.ctl)
        P.UNIT_DIR, P.ctl = d, lambda *a, **k: (0, "", "")
        self.addCleanup(lambda: (setattr(P, "UNIT_DIR", o[0]), setattr(P, "ctl", o[1])))
        inst = FI("main")
        f = os.path.join(d, inst.unit + ".d", "20-autorestart.conf")
        P._apply_autorestart(inst, {"auto_restart": "on-failure", "restart_sec": 5, "periodic_restart_h": 6})
        txt = open(f).read()
        self.assertIn("RuntimeMaxSec=6h", txt)
        self.assertIn("Restart=on-failure", txt)
        P._apply_autorestart(inst, {"auto_restart": "no", "restart_sec": 5, "periodic_restart_h": 3})
        self.assertIn("Restart=on-failure", open(f).read())          # a scheduled restart needs systemd to bring it back
        P._apply_autorestart(inst, {"auto_restart": "always", "restart_sec": 5, "periodic_restart_h": 0})
        self.assertIn("RuntimeMaxSec=infinity", open(f).read())



class LossDecrease(Base):
    def test_validation_default_and_rendering(self):
        base = full_cfg()
        for v, ok in ((50, True), ("", True), (70, True), ("90", True), (49, False), (91, False), ("x", False)):
            clean, errs = P.validate("client", dict(base, loss_decrease_pct=v), "main", {})
            self.assertEqual("loss_decrease_pct" in errs, not ok, v)
        clean, errs = P.validate("client", dict(base), "main", {})
        self.assertEqual(clean["loss_decrease_pct"], 50)
        self.assertNotIn("loss_decrease_pct", P.render_config("client", clean, "x"))      # default: older cores see no new key
        clean, errs = P.validate("client", dict(base, loss_decrease_pct=70), "main", {})
        self.assertIn("loss_decrease_pct = 70", P.render_config("client", clean, "x"))
        cur = dict(base, loss_decrease_pct=70)
        clean, errs = P.validate("client", {"mtu": 1300}, "main", cur)                   # an edit that does not mention it keeps it
        self.assertEqual(clean["loss_decrease_pct"], 70)

if __name__ == "__main__":
    unittest.main()
