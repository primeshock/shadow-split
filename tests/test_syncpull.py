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
