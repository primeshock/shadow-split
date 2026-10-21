"""Panel sync when the server cannot reach the client panel: route order (tunnel, proxy, direct), the
queued outbox on a failed push, and the client-side pull that applies it."""
import json
import os
import unittest

from test_agent import P


class FI(object):
    def __init__(self, name="main", role="client", sp=1080):
        self.name, self.role, self.sp = name, role, sp
        self.unit = "x.service"

    def cfg(self):
        return {"socks5_port": self.sp, "peer_real_ip": "203.0.113.5", "real_ip": "10.0.0.1", "spoofed_ip": "8.8.4.4", "peer_spoofed_ip": "1.2.3.4",
                "data_port": 4000, "icmp_id": 100, "pre_shared_key": "ab" * 32, "tunnel_count": 4, "mtu": 1380, "initial_cwnd": 10.0}


class Base(unittest.TestCase):
    def setUp(self):
        keys = ("instances", "port_listening", "_peer_request", "peer_map", "get_role", "find_inst", "_sync_apply", "OUTBOX_FILE", "_note_sync")
        self.o = {k: getattr(P, k) for k in keys}
        self.addCleanup(lambda: [setattr(P, k, v) for k, v in self.o.items()])
        P.OUTBOX_FILE = os.path.join(os.path.dirname(P.PANEL_JSON), "sync-outbox-test.json")
        if os.path.exists(P.OUTBOX_FILE):
            os.remove(P.OUTBOX_FILE)
        self.addCleanup(lambda: os.path.exists(P.OUTBOX_FILE) and os.remove(P.OUTBOX_FILE))
        P._note_sync = lambda *a, **k: None


class TestRoutes(Base):
    def test_tunnel_first_then_proxy_then_direct(self):
        P.instances = lambda: [FI("main", "client", 1080), FI("b", "client", 1081)]
        P.port_listening = lambda port, local=False: port == 1080
        labels = [l for l, _ in P._peer_routes({"sync_proxy": "10.1.1.1:1080"})]
        self.assertEqual(labels, ["tunnel:main", "proxy", "direct"])

    def test_server_has_no_tunnel_route(self):
        P.instances = lambda: [FI("main", "server")]
        P.port_listening = lambda *a, **k: True
        self.assertEqual([l for l, _ in P._peer_routes({})], ["direct"])


class TestOutbox(Base):
    def test_failed_push_is_queued_and_a_later_success_clears_it(self):
        inst = FI("main", "server")
        P.peer_map = lambda: {"main": {"peer_url": "https://iran:7788", "sync_token": "t" * 20}}

        def boom(*a, **k):
            raise P.ApiError(502, "peer unreachable")
        P._peer_request = boom
        r = P._maybe_push_peer(inst)
        self.assertFalse(r["ok"])
        self.assertTrue(r["queued"])
        q = json.loads(open(P.OUTBOX_FILE).read())
        self.assertIn("main", q)
        self.assertEqual(q["main"]["fields"]["uplink_port"], 8443)
        P._peer_request = lambda *a, **k: {"ok": True}
        self.assertTrue(P._maybe_push_peer(inst)["ok"])
        self.assertEqual(json.loads(open(P.OUTBOX_FILE).read()), {})

    def test_endpoints_respect_the_token_scope_and_ack_by_revision(self):
        P.outbox_put("main", {"data_port": 4001})
        P.outbox_put("b", {"data_port": 4002})

        class R(object):
            json = {}
            sync_allowed = ["main"]
        items = P.api_sync_outbox_get(R())["items"]
        self.assertEqual([i["name"] for i in items], ["main"])
        rev = items[0]["rev"]
        R.json = {"name": "main", "rev": rev + 1}      # a newer change arrived meanwhile: keep it
        P.api_sync_outbox_ack(R())
        self.assertEqual([i["name"] for i in P.api_sync_outbox_get(R())["items"]], ["main"])
        R.json = {"name": "main", "rev": rev}
        P.api_sync_outbox_ack(R())
        self.assertEqual(P.api_sync_outbox_get(R())["items"], [])


class TestPull(Base):
    def test_client_applies_queued_changes_then_acks(self):
        P.get_role = lambda: "client"
        P.find_inst = lambda n: FI(n)
        P.peer_map = lambda: {"main": {"peer_url": "https://abroad:7788", "sync_token": "t" * 20}}
        applied, calls = [], []

        def fake_request(method, path, body=None, **k):
            calls.append((method, path))
            if path == "/api/sync/outbox" and method == "GET":
                return {"items": [{"name": "main", "rev": 5, "fields": {"data_port": 4999}}]}
            return {"ok": True}
        P._peer_request = fake_request
        P._sync_apply = lambda n, f: applied.append((n, f))
        self.assertEqual(P.sync_pull_once(), 1)
        self.assertEqual(applied, [("main", {"data_port": 4999})])
        self.assertIn(("POST", "/api/sync/outbox/ack"), calls)

    def test_server_does_not_pull_and_an_unreachable_peer_is_quiet(self):
        P.get_role = lambda: "server"
        self.assertEqual(P.sync_pull_once(), 0)
        P.get_role = lambda: "client"
        P.find_inst = lambda n: FI(n)
        P.peer_map = lambda: {"main": {"peer_url": "https://abroad:7788", "sync_token": "t" * 20}}

        def boom(*a, **k):
            raise P.ApiError(502, "down")
        P._peer_request = boom
        self.assertEqual(P.sync_pull_once(), 0)

    def test_a_failing_apply_is_not_acked(self):
        P.get_role = lambda: "client"
        P.find_inst = lambda n: FI(n)
        P.peer_map = lambda: {"main": {"peer_url": "https://abroad:7788", "sync_token": "t" * 20}}
        calls = []

        def fake_request(method, path, body=None, **k):
            calls.append(path)
            return {"items": [{"name": "main", "rev": 1, "fields": {"data_port": 1}}]} if method == "GET" else {"ok": True}
        P._peer_request = fake_request

        def bad(n, f):
            raise P.ApiError(400, "validation failed")
        P._sync_apply = bad
        self.assertEqual(P.sync_pull_once(), 0)
        self.assertNotIn("/api/sync/outbox/ack", calls)


if __name__ == "__main__":
    unittest.main()


class TestUsageAndPullSeen(Base):
    def test_usage_survives_core_restarts_and_buckets_by_day(self):
        import time
        keys = ("read_uplink_stats", "instances", "USAGE_FILE")
        old = {k: getattr(P, k) for k in keys}
        self.addCleanup(lambda: [setattr(P, k, v) for k, v in old.items()])

        class I(FI):
            def cfg(self):
                return {"uplink_mode": "split"}
        P.instances = lambda: [I("main", "client")]
        P.USAGE_FILE = os.path.join(os.path.dirname(P.PANEL_JSON), "usage-test.json")
        if os.path.exists(P.USAGE_FILE):
            os.remove(P.USAGE_FILE)
        self.addCleanup(lambda: os.path.exists(P.USAGE_FILE) and os.remove(P.USAGE_FILE))
        t0 = 1_700_000_000.0
        for cur, at in ((1000, t0), (5000, t0 + 10), (200, t0 + 20), (700, t0 + 30), (700, t0 + 86400 + 40)):
            P.read_uplink_stats = lambda inst, c=cur: {"uplink_bytes_proxy": c}
            P.uplink_usage_tick(at)
        u = P.uplink_usage("main", t0 + 86400 + 40)
        # 1000 + 4000 + (restart: 200) + 500 + 0
        self.assertEqual(u["usage_total"], 5700)
        self.assertEqual(u["usage_today"], 0)
        self.assertEqual(P.uplink_usage("main", t0 + 30)["usage_today"], 5700)

    def test_overview_shows_a_client_that_pulls_as_connected(self):
        import time
        P._PULL_SEEN.clear()

        class R(object):
            json = {}
            sync_allowed = ["main"]
        P.api_sync_outbox_get(R())
        self.assertLess(P._pull_ago(["main"]), 3)
        self.assertIsNone(P._pull_ago(["other"]))


# ---- reaching the other panel on its loopback through the tunnel ---------------------------

class TunInst(FI):
    def __init__(self, name="main", far="203.0.113.5", sp=1080):
        FI.__init__(self, name, "client", sp)
        self.far = far

    def cfg(self):
        c = FI.cfg(self)
        c["peer_real_ip"] = self.far
        return c


class TestLoopbackRoute(Base):
    PEER = {"peer_url": "https://203.0.113.5:7788", "sync_token": "t" * 20}

    def setUp(self):
        Base.setUp(self)
        keys = ("_peer_once", "_peer_routes", "_PEER_STATE")
        old = {k: getattr(P, k) for k in keys}
        self.addCleanup(lambda: [setattr(P, k, v) for k, v in old.items()])
        P._PEER_STATE = {}
        self.calls = []
        P._peer_routes = lambda p: [("tunnel:main", ("127.0.0.1", 1080)), ("direct", None)]
        P.find_inst = lambda n: TunInst(far=self.far)
        self.far = "203.0.113.5"

    def fail_all(self, msg):
        def once(proxy, host, port, https, method, path, headers, data, timeout):
            self.calls.append((proxy, host, timeout))
            raise OSError(msg)
        P._peer_once = once

    def test_tunnel_far_end_equal_to_peer_host_adds_the_loopback_attempt_first(self):
        self.fail_all("SSL UNEXPECTED_EOF")
        with self.assertRaises(P.ApiError) as cm:
            P._peer_request("GET", "/api/sync/overview", peer=self.PEER)
        self.assertEqual([(p, h) for p, h, _ in self.calls],
                         [(("127.0.0.1", 1080), "127.0.0.1"), (("127.0.0.1", 1080), "203.0.113.5"), (None, "203.0.113.5")])
        self.assertIn("tunnel-lo:main", cm.exception.msg)
        self.assertIn("UNEXPECTED_EOF", cm.exception.msg)
        self.assertIn("bind", cm.exception.msg)          # the hint for the TLS-EOF / loopback case

    def test_error_hints(self):
        for text, word in (("[Errno 111] Connection refused", "0.0.0.0"), ("timed out", "filtered"), ("SSL UNEXPECTED_EOF", "plain http")):
            self.calls = []
            self.fail_all(text)
            with self.assertRaises(P.ApiError) as cm:
                P._peer_request("GET", "/api/sync/overview", peer=self.PEER)
            self.assertIn(word, cm.exception.msg, text)

    def test_other_far_end_has_no_loopback_attempt(self):
        self.far = "198.51.100.9"
        self.fail_all("x")
        with self.assertRaises(P.ApiError):
            P._peer_request("GET", "/api/sync/overview", peer=self.PEER)
        self.assertNotIn("127.0.0.1", [h for _, h, _ in self.calls])
        self.assertEqual(len(self.calls), 2)

    def test_the_route_that_worked_recently_goes_first(self):
        import time
        pid = P.peer_id(self.PEER["peer_url"])
        P._PEER_STATE[pid] = {"ok": True, "route": "direct", "at": time.time()}
        order = []

        def once(proxy, host, port, https, method, path, headers, data, timeout):
            order.append(proxy)
            return 200, b'{"ok": true}'
        P._peer_once = once
        self.assertEqual(P._peer_request("GET", "/api/sync/overview", peer=self.PEER), {"ok": True})
        self.assertEqual(order, [None])                       # no tunnel attempt before the known-good direct one
        # an old success does not count
        P._PEER_STATE[pid] = {"ok": True, "route": "direct", "at": time.time() - 2000}
        order[:] = []
        P._peer_request("GET", "/api/sync/overview", peer=self.PEER)
        self.assertEqual(order, [("127.0.0.1", 1080)])
        # "tunnel-lo:" and "tunnel:" count as the same route
        P._PEER_STATE[pid] = {"ok": True, "route": "tunnel-lo:main", "at": time.time()}
        P._peer_routes = lambda p: [("direct", None), ("tunnel:main", ("127.0.0.1", 1080))]
        order[:] = []
        P._peer_request("GET", "/api/sync/overview", peer=self.PEER)
        self.assertEqual(order, [("127.0.0.1", 1080)])

    def test_a_filtered_direct_attempt_gets_a_short_timeout_when_there_are_fallbacks(self):
        self.fail_all("timed out")
        with self.assertRaises(P.ApiError):
            P._peer_request("GET", "/api/sync/overview", timeout=8, peer=self.PEER)
        direct = [t for p, h, t in self.calls if p is None]
        self.assertEqual(direct, [3])
        self.assertTrue(all(t == 6 for p, h, t in self.calls if p is not None))
        self.calls = []
        P._peer_routes = lambda p: [("direct", None)]
        with self.assertRaises(P.ApiError):
            P._peer_request("GET", "/api/sync/overview", timeout=8, peer=self.PEER)
        self.assertEqual([t for _, _, t in self.calls], [6])   # only one attempt: full timeout

    def test_route_label_is_what_the_ui_shows(self):
        import time
        order = []

        def once(proxy, host, port, https, method, path, headers, data, timeout):
            order.append(host)
            return 200, b"{}"
        P._peer_once = once
        P._peer_request("GET", "/api/sync/overview", peer=self.PEER)
        st = P._PEER_STATE[P.peer_id(self.PEER["peer_url"])]
        self.assertEqual(st["route"], "tunnel-lo:main")
        self.assertEqual(order, ["127.0.0.1"])
        self.assertTrue(st["route"].startswith("tunnel"))     # frontend: route.indexOf('tunnel') === 0


class TestTwoPanelsOverLoopback(Base):
    def test_panel_bound_to_loopback_is_reached_through_a_socks5_hop(self):
        import json as _json
        import socket
        import threading
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

        class H(BaseHTTPRequestHandler):
            def do_GET(self):
                body = _json.dumps({"role": "server", "tunnels": []}).encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *a):
                pass
        panel = ThreadingHTTPServer(("127.0.0.1", 0), H)          # the far panel listens on loopback only
        threading.Thread(target=panel.serve_forever, daemon=True).start()
        self.addCleanup(panel.shutdown)
        pport = panel.server_address[1]

        socks = socket.socket()
        socks.bind(("127.0.0.1", 0))
        socks.listen(4)
        self.addCleanup(socks.close)

        def pump(a, b):
            try:
                while True:
                    d = a.recv(65536)
                    if not d:
                        break
                    b.sendall(d)
            except OSError:
                pass
            finally:
                for s_ in (a, b):
                    try:
                        s_.close()
                    except OSError:
                        pass

        def serve():
            while True:
                try:
                    c, _ = socks.accept()
                except OSError:
                    return
                c.recv(3)
                c.sendall(b"\x05\x00")
                h = c.recv(4)
                n = c.recv(1)[0]
                dest = c.recv(n).decode()
                c.recv(2)
                if dest != "127.0.0.1":                         # the public address is closed from the far host
                    c.sendall(b"\x05\x05\x00\x01\x00\x00\x00\x00\x00\x00")
                    c.close()
                    continue
                up = socket.create_connection(("127.0.0.1", pport))
                c.sendall(b"\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00")
                threading.Thread(target=pump, args=(c, up), daemon=True).start()
                threading.Thread(target=pump, args=(up, c), daemon=True).start()
        threading.Thread(target=serve, daemon=True).start()

        keys = ("instances", "port_listening", "find_inst")
        old = {k: getattr(P, k) for k in keys}
        self.addCleanup(lambda: [setattr(P, k, v) for k, v in old.items()])
        inst = TunInst(far="203.0.113.5", sp=socks.getsockname()[1])
        P.instances = lambda: [inst]
        P.find_inst = lambda n: inst
        P.port_listening = lambda port, local=False: True
        peer = {"peer_url": "http://203.0.113.5:%d" % pport, "sync_token": "t" * 20}
        r = P._peer_request("GET", "/api/sync/overview", peer=peer)
        self.assertEqual(r["role"], "server")
        self.assertEqual(P._PEER_STATE[P.peer_id(peer["peer_url"])]["route"], "tunnel-lo:main")


# ---- every kind of change (config, agent settings, label/colour/note) is queued and pulled -------

class TestOutboxKinds(Base):
    def setUp(self):
        Base.setUp(self)
        keys = ("agent_settings", "_agent_save_state", "agent_state_all", "agent_receive", "tmeta_set", "tmeta_all", "peer_map",
                "_peer_request", "find_inst", "get_role", "_sync_apply", "_SYNC_LAST", "_inst_or_404")
        old = {k: getattr(P, k) for k in keys}
        self.addCleanup(lambda: [setattr(P, k, v) for k, v in old.items()])
        P._note_sync = self.o["_note_sync"]          # the real one: these tests check what it records
        P._SYNC_LAST = {}
        self.states = {}
        P.agent_state_all = lambda: self.states
        P._agent_save_state = lambda st: None
        P.peer_map = lambda: {"main": {"peer_url": "https://iran:7788", "sync_token": "t" * 20}}

    def boom(self, *a, **k):
        raise P.ApiError(502, "peer unreachable")

    def test_failed_agent_push_is_queued_and_shown_as_queued(self):
        P.agent_settings = lambda n: {"enabled": True, "strategy": "balanced", "cpu_limit": 85, "rev": 4, "updated": 1, "by": "x"}
        P._peer_request = self.boom
        res = P.agent_push("main")
        self.assertEqual(res["state"], "queued")
        q = json.loads(open(P.OUTBOX_FILE).read())
        self.assertIn("agent:main", q)
        self.assertEqual(q["agent:main"]["fields"]["settings"]["rev"], 4)

    def test_failed_meta_push_is_queued(self):
        P.tmeta_all = lambda: {"main": {"label": "x", "ts": 9}}
        P.tmeta_set = lambda *a, **k: True
        P.find_inst = lambda n: FI(n)
        P._inst_or_404 = lambda n: FI(n)
        P._peer_request = self.boom

        class R(object):
            json = {"name": "main", "label": "x"}
        out = P.api_tmeta_set(R())
        self.assertFalse(out["peer"]["ok"])
        self.assertIn("meta:main", json.loads(open(P.OUTBOX_FILE).read()))

    def test_config_push_failure_is_flagged_queued_for_the_ui(self):
        inst = FI("main", "server")
        P._peer_request = self.boom
        P._maybe_push_peer(inst)
        self.assertTrue(P._SYNC_LAST["main"]["queued"])

    def test_client_applies_each_kind_and_acks_with_the_kind(self):
        P.get_role = lambda: "client"
        P.find_inst = lambda n: FI(n)
        got, acks = [], []
        P._sync_apply = lambda n, f: got.append(("apply", n, f))
        P.agent_receive = lambda n, s: got.append(("agent", n, s))
        P.tmeta_set = lambda n, m, ts=0: got.append(("meta", n, m))

        def req(method, path, body=None, **k):
            if method == "GET":
                return {"items": [{"kind": "apply", "name": "main", "rev": 1, "fields": {"data_port": 5}},
                                  {"kind": "agent", "name": "main", "rev": 2, "fields": {"name": "main", "settings": {"rev": 3}}},
                                  {"kind": "meta", "name": "main", "rev": 3, "fields": {"meta": {"label": "L", "ts": 5}}}]}
            acks.append(body)
            return {"ok": True}
        P._peer_request = req
        self.assertEqual(P.sync_pull_once(), 3)
        self.assertEqual([g[0] for g in got], ["apply", "agent", "meta"])
        self.assertEqual(got[1][2], {"rev": 3})
        self.assertEqual([a["kind"] for a in acks], ["apply", "agent", "meta"])

    def test_ack_marks_the_change_synced_on_the_sending_side(self):
        P.outbox_put("main", {"data_port": 1})
        P.outbox_put("main", {"name": "main", "settings": {"rev": 7}}, kind="agent")

        class R(object):
            sync_allowed = ["main"]
        R.json = {"name": "main", "rev": P._outbox_load()["main"]["rev"], "kind": "apply"}
        P.api_sync_outbox_ack(R())
        self.assertTrue(P._SYNC_LAST["main"]["ok"])
        R.json = {"name": "main", "rev": P._outbox_load()["agent:main"]["rev"], "kind": "agent"}
        P.api_sync_outbox_ack(R())
        self.assertEqual(self.states["main"]["sync"]["state"], "synced")
        self.assertEqual(P._outbox_load(), {})


# ---- a wrong peer address must not break sync: the tunnel knows where its far end is -------------

class TestWrongPeerAddress(Base):
    def setUp(self):
        Base.setUp(self)
        keys = ("_peer_once", "_peer_routes", "_PEER_STATE", "find_inst", "instances", "port_listening")
        old = {k: getattr(P, k) for k in keys}
        self.addCleanup(lambda: [setattr(P, k, v) for k, v in old.items()])
        P._PEER_STATE = {}
        P._peer_routes = lambda p: [("tunnel:main", ("127.0.0.1", 1080)), ("direct", None)]
        self.inst = TunInst(far="64.118.156.95")
        P.find_inst = lambda n: self.inst
        P.instances = lambda: [self.inst]
        P.save_panel({"peers": {"main": {"peer_url": "https://64.118.156.151:7788", "sync_token": "t" * 20, "sync_proxy": ""}}})
        self.peer = P.peer_map()["main"]

    def test_the_paired_tunnels_far_loopback_is_tried_even_when_the_url_host_is_wrong(self):
        host = "64.118.156.151"
        a = P._peer_attempts(self.peer, host, P.peer_id(self.peer["peer_url"]))
        self.assertEqual(a[0][0], "tunnel-lo:main")
        self.assertEqual(a[0][2], "127.0.0.1")

    def test_a_working_loopback_route_corrects_the_stored_address(self):
        calls = []

        def once(proxy, host, port, https, method, path, headers, data, timeout):
            calls.append((proxy, host))
            return 200, b'{"ok": true}'
        P._peer_once = once
        P._peer_request("GET", "/api/sync/overview", peer=self.peer)
        self.assertEqual(calls, [(("127.0.0.1", 1080), "127.0.0.1")])
        fixed = P.peer_map()["main"]
        self.assertEqual(fixed["peer_url"], "https://64.118.156.95:7788")
        self.assertEqual(fixed["sync_token"], "t" * 20)
        st = P._PEER_STATE[P.peer_id(fixed["peer_url"])]
        self.assertTrue(st["ok"])
        self.assertIn("64.118.156.151", st.get("note", ""))

    def test_a_matching_address_is_left_alone(self):
        self.inst.far = "64.118.156.151"
        P._peer_once = lambda *a, **k: (200, b"{}")
        P._peer_request("GET", "/api/sync/overview", peer=self.peer)
        self.assertEqual(P.peer_map()["main"]["peer_url"], "https://64.118.156.151:7788")


class TestPeerTestWhenThePeerPulls(Base):
    def setUp(self):
        Base.setUp(self)
        keys = ("_peer_request", "peer_map", "_tunnel_names", "_PULL_SEEN")
        old = {k: getattr(P, k) for k in keys}
        self.addCleanup(lambda: [setattr(P, k, v) for k, v in old.items()])
        P.peer_map = lambda: {"main": {"peer_url": "https://iran:7788", "sync_token": "t" * 20}}
        P._tunnel_names = lambda: ["main"]

        def boom(*a, **k):
            raise P.ApiError(502, "peer unreachable (tried 1 route(s): direct: timed out)")
        P._peer_request = boom

    def test_a_peer_that_pulled_recently_counts_as_connected(self):
        import time
        P._PULL_SEEN = {"main": time.time() - 4}
        r = P.peers_test(tunnel="main")
        self.assertTrue(r["ok"])
        self.assertTrue(r["pulled"])
        self.assertLess(r["pull_ago"], 10)
        self.assertEqual(r["tunnels"], {"main": True})

    def test_a_stale_pull_is_still_a_failure(self):
        import time
        P._PULL_SEEN = {"main": time.time() - 300}
        r = P.peers_test(tunnel="main")
        self.assertFalse(r["ok"])
        P._PULL_SEEN = {}
        self.assertFalse(P.peers_test(tunnel="main")["ok"])

    def test_a_rejected_token_is_never_hidden_by_a_pull(self):
        import time
        P._PULL_SEEN = {"main": time.time()}

        def bad(*a, **k):
            e = P.ApiError(502, "the other panel rejected the sync token")
            e.auth_failed = True
            raise e
        P._peer_request = bad
        self.assertFalse(P.peers_test(tunnel="main")["ok"])


class TestTunnelPingPeerPanel(Base):
    def test_unreachable_but_pulling_peer_panel_is_ok_on_the_tunnel_card(self):
        import time
        keys = ("_peer_request", "peer_map", "_inst_or_404", "_PULL_SEEN", "run")
        old = {k: getattr(P, k) for k in keys}
        self.addCleanup(lambda: [setattr(P, k, v) for k, v in old.items()])
        P._inst_or_404 = lambda n: FI(n, "server")
        P.peer_map = lambda: {"main": {"peer_url": "https://iran:7788", "sync_token": "t" * 20}}
        P.run = lambda *a, **k: (1, "", "")

        def boom(*a, **k):
            raise P.ApiError(502, "peer unreachable")
        P._peer_request = boom
        P._PULL_SEEN = {}
        self.assertFalse(P.api_tunnel_ping(None, "main")["peer_panel"]["ok"])
        P._PULL_SEEN = {"main": time.time() - 3}
        pp = P.api_tunnel_ping(None, "main")["peer_panel"]
        self.assertTrue(pp["ok"])
        self.assertTrue(pp["pulled"])
        self.assertLess(pp["pull_ago"], 10)
