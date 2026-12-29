"""Per-tunnel peer pairing: storage + migration, shared connection per peer panel,
isolation between peers, acknowledgement-only 'synced', and one peer being down
while another works.  The panel is loaded sandboxed by test_agent."""
import json
import os
import unittest

from test_agent import P

TOK_A, TOK_B = "tokA-secret-0123456789", "tokB-secret-9876543210"
URL_A, URL_B = "https://a.example:7777", "https://b.example:7777"


class Fake:
    def __init__(self, name):
        self.name, self.role, self.path = name, "client", P.CONF_MAIN
        self.unit = "shadow-split-%s.service" % name

    def cfg(self):
        return {"socks5_port": 0, "real_ip": "1.1.1.1", "peer_real_ip": "2.2.2.2", "spoofed_ip": "10.0.0.1",
                "peer_spoofed_ip": "10.0.0.2", "data_port": 4000, "icmp_id": 7, "pre_shared_key": "k" * 32}


def req(body=None, **query):
    r = P.Req()
    r.json = body if body is not None else {}
    r.query = {k: [v] for k, v in query.items()}
    return r


class PeersBase(unittest.TestCase):
    TUNNELS = ["main", "b", "c"]

    def setUp(self):
        self._orig = (P.instances, P.port_listening, P._peer_once)
        P.instances = lambda: [Fake(n) for n in self.TUNNELS]
        P.port_listening = lambda *a, **k: False
        self.addCleanup(lambda: (setattr(P, "instances", self._orig[0]), setattr(P, "port_listening", self._orig[1]),
                                 setattr(P, "_peer_once", self._orig[2])))
        for f in (P.PANEL_JSON, P.PANEL_JSON + ".pre-peers"):
            if os.path.exists(f):
                os.remove(f)
        P._PEER_STATE.clear(); P._SYNC_LAST.clear(); P._PEER_LAST_ROUTE.update(route="", at=0)

    def panel(self):
        return P.load_panel()


class Migration(PeersBase):
    def test_old_single_peer_moves_to_tunnels_and_is_kept(self):
        P.save_panel({"peer_url": URL_A + "/", "sync_token": TOK_A, "sync_proxy": "1.2.3.4:1080", "x": 1})
        self.assertTrue(P.migrate_peers())
        p = self.panel()
        for k in ("peer_url", "sync_token", "sync_proxy"):
            self.assertNotIn(k, p)
        self.assertEqual(p["x"], 1)
        # the peer was syncing every tunnel before, so none is silently dropped
        self.assertEqual(sorted(p["peers"]), ["b", "c", "main"])
        self.assertEqual(p["peers"]["main"], {"peer_url": URL_A, "sync_token": TOK_A, "sync_proxy": "1.2.3.4:1080"})
        self.assertTrue(os.path.exists(P.PANEL_JSON + ".pre-peers"))
        with open(P.PANEL_JSON + ".pre-peers") as f:
            self.assertIn(TOK_A, f.read())

    def test_migration_is_idempotent_and_keeps_later_changes(self):
        P.save_panel({"peer_url": URL_A, "sync_token": TOK_A})
        P.migrate_peers()
        P.peers_unpair(["b"])
        self.assertFalse(P.migrate_peers())
        self.assertEqual(sorted(self.panel()["peers"]), ["c", "main"])

    def test_unmigrated_config_still_works(self):
        P.save_panel({"peer_url": URL_A, "sync_token": TOK_A})
        self.assertEqual(sorted(P.peer_map()), ["b", "c", "main"])
        self.assertIn("peer_url", self.panel())    # reading does not rewrite the file

    def test_half_filled_old_peer_goes_to_main_only(self):
        P.save_panel({"peer_url": URL_A})
        P.migrate_peers()
        self.assertEqual(self.panel()["peers"], {"main": {"peer_url": URL_A, "sync_token": "", "sync_proxy": ""}})
        self.assertEqual(P.peer_map(), {})          # not paired until a token exists


class Pairing(PeersBase):
    def test_same_panel_shares_one_token_and_proxy(self):
        P.peers_pair(["main"], URL_A, TOK_A, "1.1.1.1:1080")
        P.peers_pair(["b"], URL_A + "/")             # no token: reuse the panel's
        m = P.peer_map()
        self.assertEqual(m["b"], {"peer_url": URL_A, "sync_token": TOK_A, "sync_proxy": "1.1.1.1:1080"})
        P.peers_pair(["c"], URL_A, "newtok-0000", "")  # a new token for the panel moves everyone
        m = P.peer_map()
        self.assertEqual({m[n]["sync_token"] for n in ("main", "b", "c")}, {"newtok-0000"})
        self.assertEqual({m[n]["sync_proxy"] for n in ("main", "b", "c")}, {""})

    def test_different_panels_stay_separate(self):
        P.peers_pair(["main", "b"], URL_A, TOK_A)
        P.peers_pair(["c"], URL_B, TOK_B)
        m = P.peer_map()
        self.assertEqual(m["c"]["sync_token"], TOK_B)
        self.assertEqual(m["main"]["sync_token"], TOK_A)
        ov = P.peers_overview()
        self.assertEqual(sorted((g["peer_url"], [t["name"] for t in g["tunnels"]]) for g in ov["peers"]),
                         [(URL_A, ["main", "b"]), (URL_B, ["c"])])

    def test_moving_a_tunnel_to_another_panel(self):
        P.peers_pair(["main", "b"], URL_A, TOK_A)
        P.peers_pair(["b"], URL_B, TOK_B)
        m = P.peer_map()
        self.assertEqual((m["main"]["peer_url"], m["b"]["peer_url"]), (URL_A, URL_B))

    def test_generate_returns_token_once_and_validation(self):
        t = P.peers_pair(["main"], URL_A, generate=True)
        self.assertEqual(P.peer_map()["main"]["sync_token"], t)
        with self.assertRaises(P.ApiError):
            P.peers_pair(["main"], "ftp://x")
        with self.assertRaises(P.ApiError):
            P.peers_pair(["nope"], URL_A, TOK_A)
        with self.assertRaises(P.ApiError):
            P.peers_pair(["b"], URL_B)               # new panel, no token
        with self.assertRaises(P.ApiError):
            P.peers_pair([], URL_A, TOK_A)
        with self.assertRaises(P.ApiError):
            P.peers_pair(["b"], URL_A, TOK_A, "nohostport")

    def test_generate_for_an_already_paired_panel_reuses_its_token(self):
        t = P.peers_pair(["main"], URL_A, generate=True)
        again = P.peers_pair(["b"], URL_A, generate=True)          # used to rotate main's token too
        self.assertIsNone(again)
        m = P.peer_map()
        self.assertEqual((m["main"]["sync_token"], m["b"]["sync_token"]), (t, t))
        P.peers_pair(["c"], URL_A, TOK_B)                           # an explicitly pasted token still re-keys the panel
        self.assertEqual({c["sync_token"] for c in P.peer_map().values()}, {TOK_B})

    def test_a_paired_tunnel_does_not_show_a_stale_unpaired_agent_state(self):
        P.peers_pair(["main", "b"], URL_A, TOK_A)
        P.peers_unpair(["b"])
        P.agent_push("b")                                           # an agent change while b was unpaired
        self.assertEqual(P.agent_state_all()["b"]["sync"]["state"], "unpaired")
        P.peers_pair(["b"], URL_A)
        self.assertNotIn("sync", P.agent_state_all().get("b", {}))
        rows = {x["name"]: x for g in P.peers_overview()["peers"] for x in g["tunnels"]}
        self.assertIsNone(rows["b"]["agent"])

    def test_unpair_one_tunnel_or_a_whole_panel(self):
        P.peers_pair(["main", "b"], URL_A, TOK_A)
        P.peers_pair(["c"], URL_B, TOK_B)
        P.peers_unpair(["b"])
        self.assertEqual(sorted(P.peer_map()), ["c", "main"])
        P.peers_unpair(pid=P.peer_id(URL_B))
        self.assertEqual(sorted(P.peer_map()), ["main"])
        self.assertEqual(P.peers_overview()["unpaired"], ["b", "c"])

    def test_no_token_in_overview_or_legacy_get(self):
        P.peers_pair(["main", "c"], URL_A, TOK_A)
        blob = json.dumps(P.peers_overview()) + json.dumps(P.api_peer_get(req()))
        self.assertNotIn(TOK_A, blob)


class Isolation(PeersBase):
    def setUp(self):
        super().setUp()
        P.peers_pair(["main", "b"], URL_A, TOK_A)
        P.peers_pair(["c"], URL_B, TOK_B)

    def test_incoming_token_maps_to_its_own_tunnels(self):
        self.assertEqual(P.sync_tunnels_for_token(TOK_A), {"main", "b"})
        self.assertEqual(P.sync_tunnels_for_token(TOK_B), {"c"})
        self.assertEqual(P.sync_tunnels_for_token("wrong"), set())
        self.assertEqual(P.sync_tunnels_for_token(""), set())
        self.assertEqual(P.sync_tunnels_for_token("é-non-ascii"), set())

    def test_peer_cannot_touch_a_tunnel_paired_with_someone_else(self):
        r = req({"name": "c"}); r.sync_allowed = {"main", "b"}
        with self.assertRaises(P.ApiError) as cx:
            P.api_sync_apply(r)
        self.assertEqual(cx.exception.status, 403)
        r = req({"name": "c", "settings": {}}); r.sync_allowed = {"main", "b"}
        with self.assertRaises(P.ApiError):
            P.api_sync_agent_post(r)

    def test_overview_and_agent_list_are_filtered(self):
        orig = (P.systemd_show, P.unit_status, P.get_role)
        try:
            P.systemd_show = lambda units: {}
            P.unit_status = lambda i, props: {"active": "active"}
            P.get_role = lambda: "client"
            r = req(); r.sync_allowed = {"c"}
            self.assertEqual([t["name"] for t in P.api_sync_overview(r)["tunnels"]], ["c"])
            self.assertEqual(sorted(P.api_sync_agent_get(r)["tunnels"]), ["c"])
        finally:
            P.systemd_show, P.unit_status, P.get_role = orig


class Outbound(PeersBase):
    def setUp(self):
        super().setUp()
        P.peers_pair(["main", "b"], URL_A, TOK_A)
        P.peers_pair(["c"], URL_B, TOK_B)
        self.calls = []
        self.down = set()
        self.reply = {}

        def once(proxy, host, port, https, method, path, headers, data, timeout):
            self.calls.append((host, method, path, headers.get("X-Sync-Token")))
            if host in self.down:
                raise OSError("connection refused")
            return 200, json.dumps(self.reply.get((host, method, path), {"ok": True})).encode()
        P._peer_once = once

    def test_each_tunnel_talks_only_to_its_own_panel(self):
        P._peer_request("GET", "/api/sync/overview", tunnel="main")
        P._peer_request("GET", "/api/sync/overview", tunnel="c")
        self.assertEqual([(c[0], c[3]) for c in self.calls], [("a.example", TOK_A), ("b.example", TOK_B)])

    def test_config_push_goes_to_that_tunnels_peer_and_needs_an_ack(self):
        out = P._maybe_push_peer(Fake("c"))
        self.assertEqual(out, {"ok": True})
        self.assertEqual({c[0] for c in self.calls}, {"b.example"})
        self.reply[("b.example", "POST", "/api/sync/apply")] = {"error": "x"}   # 200 without ok
        out = P._maybe_push_peer(Fake("c"))
        self.assertFalse(out["ok"])
        self.assertFalse(P._SYNC_LAST["c"]["ok"])

    def test_unpaired_tunnel_is_not_pushed(self):
        P.peers_unpair(["b"])
        self.assertIsNone(P._maybe_push_peer(Fake("b")))
        self.assertEqual(self.calls, [])

    def test_one_peer_down_does_not_block_the_other(self):
        self.down.add("a.example")
        self.assertFalse(P._maybe_push_peer(Fake("main"))["ok"])
        self.assertTrue(P._maybe_push_peer(Fake("c"))["ok"])
        ov = {g["peer_url"]: g for g in P.peers_overview()["peers"]}
        self.assertFalse(ov[URL_A]["status"]["ok"])
        self.assertTrue(ov[URL_B]["status"]["ok"])
        self.assertIn("unreachable", ov[URL_A]["status"]["error"])
        t = P.peers_test(tunnel="main")
        self.assertFalse(t["ok"])
        self.assertTrue(P.peers_test(tunnel="c")["ok"])

    def test_reconcile_skips_a_dead_panel_and_still_syncs_the_live_one(self):
        self.down.add("a.example")
        mine = dict(P.agent_settings("c"))
        self.reply[("b.example", "GET", "/api/sync/agent")] = {"tunnels": {"c": dict(mine, rev=mine["rev"] + 3, enabled=not mine["enabled"])}}
        P.agent_reconcile()
        self.assertEqual(P.agent_settings("c")["rev"], mine["rev"] + 3)
        self.assertEqual([c for c in self.calls if c[0] == "a.example" and c[1] == "GET"][:1][0][2], "/api/sync/agent")

    def test_test_reports_when_the_other_side_has_not_paired_a_tunnel(self):
        self.reply[("a.example", "GET", "/api/sync/overview")] = {"host": "h", "role": "server", "tunnels": [{"name": "main"}]}
        t = P.peers_test(pid=P.peer_id(URL_A))
        self.assertTrue(t["ok"])
        self.assertEqual(t["tunnels"], {"main": True, "b": False})
        self.assertNotIn(TOK_A, json.dumps(t))

    def test_agent_conflict_and_ack_logic_per_peer(self):
        P.agent_receive("c", {"enabled": True, "strategy": "balanced", "cpu_limit": 85, "rev": 7})
        self.reply[("b.example", "POST", "/api/sync/agent")] = {"ok": False, "conflict": True,
                                                                 "settings": {"enabled": False, "strategy": "balanced", "cpu_limit": 85, "rev": 7}}
        self.assertEqual(P.agent_push("c")["state"], "conflict")
        self.reply[("b.example", "POST", "/api/sync/agent")] = {"ok": True}
        self.assertEqual(P.agent_push("c")["state"], "synced")
        P.peers_unpair(["c"])
        self.assertEqual(P.agent_push("c")["state"], "unpaired")

    def test_sync_error_message_never_contains_the_token(self):
        self.down.update({"a.example", "b.example"})
        out = P._maybe_push_peer(Fake("main"))
        self.assertNotIn(TOK_A, json.dumps(out))
        self.assertNotIn(TOK_A, json.dumps(P.peers_overview()))


class LegacyApi(PeersBase):
    def test_old_api_manages_the_main_tunnels_peer(self):
        r = P.api_peer_set(req({"peer_url": URL_A, "sync_token": TOK_A, "sync_proxy": "9.9.9.9:1080"}))
        self.assertTrue(r["paired"])
        self.assertEqual(P.peer_map()["main"]["peer_url"], URL_A)
        g = P.api_peer_get(req())
        self.assertEqual(g, {"peer_url": URL_A, "paired": True, "sync_proxy": "9.9.9.9:1080"})
        P.api_peer_set(req({"peer_url": URL_B}))     # partial update keeps the token
        self.assertEqual(P.peer_map()["main"]["sync_token"], TOK_A)
        out = P.api_peer_set(req({"generate": True}))
        self.assertEqual(out["sync_token"], P.peer_map()["main"]["sync_token"])
        self.assertFalse(P.api_peer_set(req({"unpair": True}))["paired"])
        self.assertEqual(P.peer_map(), {})

    def test_old_api_half_state_like_before(self):
        P.api_peer_set(req({"generate": True}))      # token first, URL later
        self.assertFalse(P.api_peer_get(req())["peer_url"])
        P.api_peer_set(req({"peer_url": URL_A}))
        self.assertIn("main", P.peer_map())

    def test_old_api_validation(self):
        with self.assertRaises(P.ApiError):
            P.api_peer_set(req({"peer_url": "nope"}))
        with self.assertRaises(P.ApiError):
            P.api_peer_set(req({"sync_proxy": "bad"}))

    def test_old_status_uses_main(self):
        P.api_peer_set(req({"peer_url": URL_A, "sync_token": TOK_A}))
        seen = []
        P._peer_once = lambda proxy, host, *a: (seen.append(host), (200, b"{}"))[1]
        P.api_peer_status(req())
        self.assertEqual(seen, ["a.example"])

    def test_new_http_style_api_roundtrip(self):
        out = P.api_peers_pair(req({"tunnels": ["main", "b"], "peer_url": URL_A, "generate": True}))
        self.assertTrue(out["sync_token"])
        self.assertFalse(out["token_reused"])
        tok = out["sync_token"]
        pid = out["peers"][0]["id"]
        self.assertEqual([g["peer_url"] for g in out["peers"]], [URL_A])
        self.assertNotIn("sync_token", P.api_peers_get(req()))
        # Re-generating for an already-paired peer URL reuses the token and flags token_reused=True
        out2 = P.api_peers_pair(req({"tunnels": ["c"], "peer_url": URL_A, "generate": True}))
        self.assertIsNone(out2["sync_token"])
        self.assertTrue(out2["token_reused"])
        # Admin can explicitly reveal the stored token by peer id or tunnel name
        rev_id = P.api_peers_token(req({"id": pid}))
        self.assertEqual(rev_id["sync_token"], tok)
        self.assertEqual(rev_id["peer_url"], URL_A)
        rev_tun = P.api_peers_token(req({"tunnels": ["c"]}))
        self.assertEqual(rev_tun["sync_token"], tok)
        with self.assertRaises(P.ApiError):
            P.api_peers_token(req({"id": "nonexistent"}))
        out = P.api_peers_unpair(req({"tunnels": ["main", "c"]}))
        self.assertEqual(out["unpaired"], ["main", "c"])
        with self.assertRaises(P.ApiError):
            P.api_peers_unpair(req({}))

    def test_firewall_block_detection(self):
        ipt = (
            "-P INPUT ACCEPT\n"
            "-A INPUT -p icmp -m icmp --icmp-type 8 -j udp2rawDwrW_46b0d930_C1\n"
            "-A INPUT -p udp -m udp --dport 51921 -j DROP\n"
        )
        issues = P._detect_firewall_blocks(ipt, "", 51921)
        self.assertEqual(len(issues), 2)
        self.assertIn("ICMP", issues[0][0])
        self.assertIn("udp2raw", issues[0][2])
        self.assertIn("51921", issues[1][0])
        nft = "chain INPUT {\n  ip protocol icmp icmp type echo-request counter packets 8 jump udp2rawDwrW_1\n}\n"
        nft_issues = P._detect_firewall_blocks("", nft, 51921)
        self.assertEqual(len(nft_issues), 1)
        self.assertIn("nftables", nft_issues[0][0])
        self.assertEqual(P._detect_firewall_blocks("-P INPUT ACCEPT\n", "", 51921), [])



class OneLinkUnits(PeersBase):
    def test_invite_is_reused_checked_and_expires(self):
        c = P.invite_for("main")
        self.assertEqual(P.invite_for("main"), c)
        self.assertTrue(P.invite_check("main", c))
        self.assertFalse(P.invite_check("main", c + "x"))
        self.assertFalse(P.invite_check("b", c))
        self.assertFalse(P.invite_check("main", ""))
        p = P.load_panel()
        p["invites"]["main"]["exp"] = P.time.time() - 1
        P.save_panel(p)
        self.assertFalse(P.invite_check("main", c))
        self.assertNotEqual(P.invite_for("main"), c)
        self.assertIn(P.invite_for("main"), P.diag_secrets())

    def test_own_address(self):
        r = P.Req()
        o = os.environ.pop("SHADOW_PUBLIC_URL", None)
        self.addCleanup(lambda: o is not None and os.environ.__setitem__("SHADOW_PUBLIC_URL", o))
        p = P.load_panel()
        p.update(port=7777, tls=True, path="")
        P.save_panel(p)
        for host, want in (("37.202.226.213:7777", "https://37.202.226.213:7777"), ("panel.example.com:8443", "https://panel.example.com:8443"),
                           ("127.0.0.1:7777", "https://9.9.9.9:7777"), ("localhost:7777", "https://9.9.9.9:7777"),
                           ("192.168.1.5:7777", "https://9.9.9.9:7777"), ("[::1]:7777", "https://9.9.9.9:7777"), ("", "https://9.9.9.9:7777")):
            r.host = host
            self.assertEqual(P.my_panel_url(r, "9.9.9.9"), want, host)
        r.host = "127.0.0.1:7777"
        self.assertEqual(P.my_panel_url(r, ""), "")
        p["path"] = "secret"
        P.save_panel(p)
        r.host = "37.202.226.213:7777"
        self.assertEqual(P.my_panel_url(r), "https://37.202.226.213:7777/secret")

if __name__ == "__main__":
    unittest.main()
