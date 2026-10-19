"""The Telegram bot against a fake Bot API server: admin-only answers, levels,
confirm buttons, remote actions through a paired panel, alerts (dedupe + rate
limit), the audit log and the rule that the token never leaks.

Run:  python3 -m unittest discover -s tests -v
"""
import json
import os
import re
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from test_agent import P

TOKEN = "123456789:AAH-fake_token_for_tests_0123456789abc"
ADMIN_V, ADMIN_O, ADMIN_F, STRANGER = 1001, 1002, 1003, 999


class FakeTelegram(object):
    """Records every Bot API call; getUpdates hands out queued updates once."""

    def __init__(self, chunked=False):
        self.calls, self.queue, self.chunked = [], [], chunked
        self.docs = []
        outer = self

        class H(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_POST(self):
                n = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(n)
                parts = self.path.strip("/").split("/")
                if len(parts) > 1 and parts[1] == "sendDocument" and parts[0] == "bot" + TOKEN:
                    ct = self.headers.get("Content-Type") or ""
                    b = ct.split("boundary=")[1].encode()
                    fields, fname, fdata = {}, None, b""
                    for seg in raw.split(b"--" + b)[1:]:
                        if seg.startswith(b"--"):
                            continue
                        head, _, body = seg.partition(b"\r\n\r\n")
                        body = body[:-2] if body.endswith(b"\r\n") else body
                        h = head.decode("latin-1")
                        if 'name="document"' in h:
                            fname = h.split('filename="')[1].split('"')[0]
                            fdata = body
                        else:
                            fields[h.split('name="')[1].split('"')[0]] = body.decode()
                    outer.docs.append({"chat_id": int(fields.get("chat_id", 0)), "caption": fields.get("caption", ""), "name": fname, "data": fdata})
                    outer.calls.append(("sendDocument", {"chat_id": int(fields.get("chat_id", 0))}))
                    return self._send(200, {"ok": True, "result": {"message_id": 1}})
                params = json.loads(raw or b"{}")
                if parts[0] != "bot" + TOKEN:
                    return self._send(401, {"ok": False, "description": "Unauthorized"})
                method = parts[1]
                outer.calls.append((method, params))
                if method == "getMe":
                    res = {"id": 1, "username": "fake_bot"}
                elif method == "getUpdates":
                    res, outer.queue = outer.queue, []
                else:
                    res = {"message_id": 1}
                self._send(200, {"ok": True, "result": res})

            def _send(self, code, obj):
                body = json.dumps(obj).encode()
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                if outer.chunked:
                    self.send_header("Transfer-Encoding", "chunked")
                    self.end_headers()
                    for i in range(0, len(body), 7):
                        piece = body[i:i + 7]
                        self.wfile.write(b"%x\r\n%s\r\n" % (len(piece), piece))
                    self.wfile.write(b"0\r\n\r\n")
                else:
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.port = self.srv.server_address[1]
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def stop(self):
        self.srv.shutdown()
        self.srv.server_close()

    def sent(self, chat=None):
        return [p for m, p in self.calls if m in ("sendMessage", "editMessageText") and (chat is None or p["chat_id"] == chat)]

    def methods(self):
        return [m for m, _ in self.calls]


class FakeInst(object):
    def __init__(self, name):
        self.name, self.role = name, "client"
        self.unit = "shadow-split-client@%s.service" % name
        self.path = P.CONF_MAIN

    def cfg(self):
        return {"socks5_port": 0, "real_ip": "1.1.1.1", "pre_shared_key": "k" * 32, "transport": "spoof"}


def plain(text):
    return re.sub(r"<[^>]+>", "", text)


def slurp(path):
    with open(path) as f:
        return f.read()


def msg(user, text, chat=None, ctype="private", date=None):
    return {"update_id": 1, "message": {"from": {"id": user}, "chat": {"id": chat if chat is not None else user, "type": ctype},
                                         "text": text, "date": date or int(time.time())}}


def cb(user, data, chat=None):
    return {"update_id": 2, "callback_query": {"id": "q1", "from": {"id": user}, "data": data,
                                                "message": {"message_id": 7, "chat": {"id": chat if chat is not None else user, "type": "private"}}}}


class Base(unittest.TestCase):
    TUNNELS = ["main", "b"]

    def setUp(self):
        self.fake = FakeTelegram()
        self.addCleanup(self.fake.stop)
        self.orig = {k: getattr(P, k) for k in ("TG_API", "instances", "systemd_show", "ctl", "_restart_panel_soon", "_peer_request")}
        self.addCleanup(lambda: [setattr(P, k, v) for k, v in self.orig.items()])
        P.TG_API = ("http", "127.0.0.1", self.fake.port)
        P.instances = lambda: [FakeInst(n) for n in self.TUNNELS]
        self.active = "active"
        P.systemd_show = lambda units: {u: {"Id": u, "ActiveState": self.active, "SubState": "running", "MainPID": "1",
                                            "NRestarts": "0", "ActiveEnterTimestampMonotonic": "1", "Result": "success"} for u in units}
        self.ctl_calls = []
        P.ctl = lambda *a: (self.ctl_calls.append(a), (0, "", ""))[1]
        self.restarts = []
        P._restart_panel_soon = lambda: self.restarts.append(1)
        for f in (P.PANEL_JSON, P.TG_TOKEN_FILE, P.TG_AUDIT_FILE, P.TG_STATE_FILE):
            if os.path.exists(f):
                os.remove(f)
        P.save_panel({"pw": P.hash_pw("old-password-123"), "telegram": {
            "enabled": True, "proxy": "",
            "admins": [{"id": ADMIN_V, "level": "view", "name": "v"}, {"id": ADMIN_O, "level": "operate", "name": "o"},
                       {"id": ADMIN_F, "level": "full", "name": "f"}]}})
        P.atomic_write(P.TG_TOKEN_FILE, TOKEN + "\n", 0o600)
        P._TG_PENDING.clear(); P._TG_SENT.clear(); P._TG_RECENT[:] = []; P._TG_DENIED.clear()
        P._TG_POLL.update(ok=None, error="", at=0)
        P.TG_LEADER_FILE = os.path.join(P.RUN, "telegram-test.lock")
        if P._TG_LEADER["fd"] is not None:
            os.close(P._TG_LEADER["fd"])
            P._TG_LEADER["fd"] = None
        P._TG_AL.update(inited=False, down={}, cond={}, agent_ts={}, peer_bad={}, peer_sent={}, upd=None)
        P._TG_AL.pop("ev_ts", None)
        P._PEER_STATE.clear()
        P._agent_save_state({})
        self.addCleanup(lambda: P._agent_save_state({}))

    def handle(self, update):
        P.tg_handle_update(update)

    def texts(self, chat):
        return [plain(p["text"]) for p in self.fake.sent(chat)]

    def texts_all(self):
        return [p["text"] for p in self.fake.sent()]


class Client(Base):
    def test_call_and_chunked_replies(self):
        self.assertEqual(P.tg_call("getMe")["username"], "fake_bot")
        self.fake.chunked = True
        self.assertEqual(P.tg_call("getMe")["username"], "fake_bot")

    def test_errors_never_contain_the_token(self):
        P.TG_API = ("http", "127.0.0.1", 1)                 # nothing listens: connection refused
        with self.assertRaises(RuntimeError) as cx:
            P.tg_call("getMe")
        self.assertNotIn(TOKEN, str(cx.exception))
        self.assertNotIn(TOKEN, P._tg_scrub("failed: http://x/bot%s/getMe" % TOKEN))
        self.assertNotIn("AAH", P._tg_scrub("failed: http://x/bot%s/getMe" % TOKEN, token=""))

    def test_errors_name_the_route_and_what_it_usually_means(self):
        P.TG_API = ("http", "127.0.0.1", 1)                 # connection refused
        with self.assertRaises(RuntimeError) as cx:
            P.tg_call("getMe", cfg=dict(P.tg_config(), proxy="", proxy_on=False))
        self.assertIn("[direct]", str(cx.exception))
        self.assertIn("SOCKS5 proxy", str(cx.exception))
        self.assertEqual(P._TG_STATUS["route"], "direct")
        with self.assertRaises(RuntimeError) as cx:
            P.tg_call("getMe", cfg=dict(P.tg_config(), proxy="127.0.0.1:1", proxy_on=True))
        self.assertIn("[via proxy 127.0.0.1:1]", str(cx.exception))
        self.assertIn("proxy could not reach Telegram", str(cx.exception))
        self.assertEqual(P._TG_STATUS["route"], "via proxy 127.0.0.1:1")
        self.assertNotIn(TOKEN, str(cx.exception))

    def test_a_transient_tls_failure_is_retried_once(self):
        calls = []
        orig = P._tg_once

        def flaky(*a):
            calls.append(1)
            if len(calls) == 1:
                raise P._TgPreSend("_ssl.c:1063: The handshake operation timed out")
            return 200, b'{"ok":true,"result":{"username":"x"}}'
        P._tg_once = flaky
        self.addCleanup(lambda: setattr(P, "_tg_once", orig))
        self.assertEqual(P.tg_call("getMe")["username"], "x")
        self.assertEqual(len(calls), 2)
        calls.clear()
        P._tg_once = lambda *a: (calls.append(1), (_ for _ in ()).throw(P._TgPreSend("handshake timed out")))[1]
        with self.assertRaises(RuntimeError):
            P.tg_call("sendMessage", {})
        self.assertEqual(len(calls), 2)                     # gives up after one retry
        calls.clear()
        P._tg_once = lambda *a: (calls.append(1), (_ for _ in ()).throw(TimeoutError("timed out waiting for the reply")))[1]
        with self.assertRaises(RuntimeError):
            P.tg_call("sendMessage", {"text": "x"})
        self.assertEqual(len(calls), 1)                     # the message may already be out: NEVER send it twice
        calls.clear()
        with self.assertRaises(RuntimeError):
            P.tg_call("getUpdates", {})
        self.assertEqual(len(calls), 1)                     # the long poll has its own backoff loop

    def test_ipv4_is_tried_first_and_names_are_cached(self):
        calls = []
        orig = P.socket.getaddrinfo
        v6 = (P.socket.AF_INET6, P.socket.SOCK_STREAM, 6, "", ("::1", 443, 0, 0))
        v4 = (P.socket.AF_INET, P.socket.SOCK_STREAM, 6, "", ("127.0.0.1", 443))
        P.socket.getaddrinfo = lambda *a, **k: (calls.append(1), [v6, v4])[1]
        self.addCleanup(lambda: setattr(P.socket, "getaddrinfo", orig))
        P._TG_DNS.clear()
        addrs = P._tg_addrs("api.telegram.org", 443)
        self.assertEqual([a[0] for a in addrs], [P.socket.AF_INET, P.socket.AF_INET6])   # a broken IPv6 route cannot stall us
        P._tg_addrs("api.telegram.org", 443)
        self.assertEqual(len(calls), 1)                                                 # cached
        P._TG_DNS.clear()

    def test_a_dead_first_address_falls_through_quickly(self):
        # a real listener on IPv4 localhost; nothing on the "first" (refused) port in front of it
        P._TG_DNS.clear()
        refused = (P.socket.AF_INET, P.socket.SOCK_STREAM, 6, "", ("127.0.0.1", 1))
        ok = (P.socket.AF_INET, P.socket.SOCK_STREAM, 6, "", ("127.0.0.1", self.fake.port))
        P._TG_DNS[("x", 80)] = (time.time() + 60, [refused, ok])
        t0 = time.time()
        s = P._tg_connect("x", 80, 20)
        s.close()
        self.assertLess(time.time() - t0, 3)
        P._TG_DNS.clear()

    def test_proxy_is_used_when_set(self):
        seen = []
        orig = P._tg_once
        P._tg_once = lambda proxy, https, host, port, path, data, timeout: (seen.append((proxy, host, https)), (200, b'{"ok":true,"result":1}'))[1]
        self.addCleanup(lambda: setattr(P, "_tg_once", orig))
        P.TG_API = ("https", "api.telegram.org", 443)
        P.tg_call("getMe", cfg=dict(P.tg_config(), proxy="127.0.0.1:1080", proxy_on=True))
        P.tg_call("getMe", cfg=dict(P.tg_config(), proxy="", proxy_on=False))
        P.tg_call("getMe", cfg=dict(P.tg_config(), proxy="127.0.0.1:1080", proxy_on=False))   # saved but switched off
        self.assertEqual(seen, [(("127.0.0.1", 1080), "api.telegram.org", True), (None, "api.telegram.org", True),
                                (None, "api.telegram.org", True)])


class Access(Base):
    def test_strangers_get_no_reply_at_all(self):
        self.handle(msg(STRANGER, "/status"))
        self.handle(msg(STRANGER, "/help"))
        self.handle(cb(STRANGER, "a:L:main:stop"))
        self.assertEqual(self.fake.calls, [])
        self.assertEqual(self.ctl_calls, [])
        rows = P.tg_audit_read()
        self.assertEqual([r["action"] for r in rows], ["ignored"])          # noted once for the owner, never answered

    def test_an_admin_id_in_a_group_chat_is_ignored(self):
        self.handle(msg(ADMIN_F, "/status", chat=-500, ctype="group"))
        self.handle(msg(ADMIN_F, "/status", chat=777))                       # chat id != user id
        self.assertEqual(self.fake.calls, [])

    def test_old_commands_sent_while_offline_are_not_executed(self):
        self.handle(msg(ADMIN_F, "/restartcore", date=int(time.time()) - 3600))
        self.handle(msg(ADMIN_F, "/restartcore", date=int(time.time()) - 3600))
        self.assertEqual(self.fake.calls, [])
        rows = [r for r in P.tg_audit_read() if r["action"] == "ignored"]
        self.assertEqual(len(rows), 1)                                       # explained once, so a clock problem is visible
        self.assertIn("clock", rows[0]["result"])

    def test_help_and_unknown_commands(self):
        self.handle(msg(ADMIN_V, "/help"))
        self.handle(msg(ADMIN_V, "/nope"))
        t = self.texts(ADMIN_V)
        self.assertIn("level view", t[0])
        self.assertIn("Unknown command", t[1])
        flat = lambda chat: [b["callback_data"] for row in self.fake.sent(chat)[0]["reply_markup"]["inline_keyboard"] for b in row]
        self.assertNotIn("m:admin", flat(ADMIN_V))                          # no Admin section below the full level
        self.handle(msg(ADMIN_F, "/menu@fake_bot"))
        self.assertIn("m:admin", flat(ADMIN_F))


class Commands(Base):
    def test_a_crashing_command_gets_an_apology_not_silence(self):
        orig = P.tg_health_text
        P.tg_health_text = lambda: 1 / 0
        self.addCleanup(lambda: setattr(P, "tg_health_text", orig))
        self.handle(msg(ADMIN_V, "/health"))
        self.assertIn("Something went wrong", self.texts(ADMIN_V)[-1])

    def test_read_only_commands_work_for_every_level(self):
        for cmd in ("/status", "/tunnels", "/agent", "/events", "/health"):
            self.fake.calls.clear()
            self.handle(msg(ADMIN_V, cmd))
            self.assertTrue(self.fake.sent(ADMIN_V), cmd)
        self.fake.calls.clear()
        self.handle(msg(ADMIN_V, "/status"))
        self.assertIn("main", self.texts(ADMIN_V)[0])
        self.fake.calls.clear()
        self.handle(msg(ADMIN_V, "/tunnels"))
        kb = self.fake.sent(ADMIN_V)[0]["reply_markup"]["inline_keyboard"]
        self.assertFalse([b for row in kb for b in row if b["callback_data"].startswith("a:")])   # view: no action buttons
        self.fake.calls.clear()
        self.handle(msg(ADMIN_O, "/tunnels"))
        kb = self.fake.sent(ADMIN_O)[0]["reply_markup"]["inline_keyboard"]
        self.assertEqual({b["callback_data"] for row in kb for b in row if b["callback_data"].startswith("a:")},
                         {"a:L:%s:%s" % (n, a) for n in ("main", "b") for a in ("start", "stop", "restart", "speed")})    # speed: client tunnels
        self.assertIn("m:main", {b["callback_data"] for row in kb for b in row})                   # always a way home

    def test_view_cannot_operate(self):
        self.handle(cb(ADMIN_V, "a:L:main:start"))
        self.assertIn("Not allowed", self.texts(ADMIN_V)[-1])
        self.assertEqual(self.ctl_calls, [])
        self.assertIn("denied", P.tg_audit_read()[-1]["result"])

    def test_operate_starts_at_once_but_stop_and_restart_need_a_confirm(self):
        self.handle(cb(ADMIN_O, "a:L:main:start"))
        self.assertEqual(self.ctl_calls, [("start", "shadow-split-client@main.service")])
        self.ctl_calls.clear()
        self.handle(cb(ADMIN_O, "a:L:main:stop"))
        self.assertEqual(self.ctl_calls, [])
        ask = self.fake.sent(ADMIN_O)[-1]
        self.assertIn("STOP tunnel main", ask["text"])
        yes = ask["reply_markup"]["inline_keyboard"][0][0]["callback_data"]
        no = ask["reply_markup"]["inline_keyboard"][0][1]["callback_data"]
        self.handle(cb(ADMIN_O, no))
        self.assertEqual(self.ctl_calls, [])
        self.handle(cb(ADMIN_O, yes))                                        # the cancelled one is gone
        self.assertEqual(self.ctl_calls, [])
        self.handle(cb(ADMIN_O, "a:L:main:restart"))
        yes = self.fake.sent(ADMIN_O)[-1]["reply_markup"]["inline_keyboard"][0][0]["callback_data"]
        self.handle(cb(ADMIN_O, yes))
        self.assertEqual(self.ctl_calls, [("restart", "shadow-split-client@main.service")])
        self.handle(cb(ADMIN_O, yes))                                        # a confirmation works once
        self.assertEqual(len(self.ctl_calls), 1)

    def test_a_confirmation_belongs_to_one_chat_and_expires(self):
        self.handle(cb(ADMIN_O, "a:L:b:stop"))
        yes = self.fake.sent(ADMIN_O)[-1]["reply_markup"]["inline_keyboard"][0][0]["callback_data"]
        self.handle(cb(ADMIN_F, yes))                                        # another admin cannot use it
        self.assertEqual(self.ctl_calls, [])
        self.handle(cb(ADMIN_O, "a:L:b:stop"))
        yes = self.fake.sent(ADMIN_O)[-1]["reply_markup"]["inline_keyboard"][0][0]["callback_data"]
        for v in P._TG_PENDING.values():
            v["exp"] = time.time() - 1
        self.handle(cb(ADMIN_O, yes))
        self.assertEqual(self.ctl_calls, [])
        self.assertIn("expired", self.texts(ADMIN_O)[-1])

    def test_core_and_panel_restart_are_full_level_with_confirm(self):
        self.handle(msg(ADMIN_O, "/restartcore"))
        self.assertIn("Not allowed", self.texts(ADMIN_O)[-1])
        self.handle(msg(ADMIN_F, "/restartpanel"))
        yes = self.fake.sent(ADMIN_F)[-1]["reply_markup"]["inline_keyboard"][0][0]["callback_data"]
        self.assertEqual(self.restarts, [])
        self.handle(cb(ADMIN_F, yes))
        self.assertEqual(self.restarts, [1])
        self.handle(msg(ADMIN_F, "/restartcore"))
        self.handle(cb(ADMIN_F, self.fake.sent(ADMIN_F)[-1]["reply_markup"]["inline_keyboard"][0][0]["callback_data"]))
        self.assertEqual({c[1] for c in self.ctl_calls}, {"shadow-split-client@main.service", "shadow-split-client@b.service"})

    def test_agent_buttons(self):
        calls = []
        orig = P.api_agent_set
        P.api_agent_set = lambda req, name: calls.append((name, dict(req.json)))
        self.addCleanup(lambda: setattr(P, "api_agent_set", orig))
        self.handle(cb(ADMIN_O, "a:L:main:on"))
        self.handle(cb(ADMIN_O, "a:L:main:off"))
        self.assertEqual(calls, [("main", {"enabled": True}), ("main", {"enabled": False})])

    def test_resetpass_is_full_only_confirmed_and_shows_the_password_once(self):
        P.SESSIONS["sess"] = {"csrf": "x", "exp": time.time() + 99}
        self.handle(msg(ADMIN_O, "/resetpass"))
        self.assertIn("Not allowed", self.texts(ADMIN_O)[-1])
        self.handle(msg(ADMIN_F, "/resetpass"))
        yes = self.fake.sent(ADMIN_F)[-1]["reply_markup"]["inline_keyboard"][0][0]["callback_data"]
        self.assertTrue(P.check_pw("old-password-123", P.load_panel()["pw"]))       # nothing changed yet
        self.handle(cb(ADMIN_F, yes))
        shown = self.texts(ADMIN_F)[-1].split("\n")[-1]          # the password is the last line, in a <code> block
        self.assertGreaterEqual(len(shown), 10)
        self.assertTrue(P.check_pw(shown, P.load_panel()["pw"]))
        self.assertFalse(P.check_pw("old-password-123", P.load_panel()["pw"]))
        self.assertEqual(P.SESSIONS, {})
        self.assertNotIn(shown, slurp(P.TG_AUDIT_FILE))


class Alerts(Base):
    def notified(self):
        return [(p["chat_id"], p["text"]) for p in self.fake.sent()]

    def test_down_needs_two_checks_is_sent_once_to_every_admin_and_up_follows(self):
        now = 10_000.0
        self.active = "inactive"
        P.tg_alert_check(now)
        self.assertEqual(self.notified(), [])
        P.tg_alert_check(now + 30)
        down = self.notified()
        self.assertEqual(sorted(c for c, t in down if "main" in t and "down" in t), [ADMIN_V, ADMIN_O, ADMIN_F])
        n = len(down)
        P.tg_alert_check(now + 60)
        P.tg_alert_check(now + 90)
        self.assertEqual(len(self.notified()), n)                           # no repeats while it stays down
        self.active = "active"
        P.tg_alert_check(now + 120)
        self.assertTrue(any("back up" in t for _, t in self.notified()))

    def test_a_flapping_tunnel_is_deduplicated(self):
        P.tg_notify("down:main", "x", now=1000.0)
        n = len(self.fake.sent())
        self.assertFalse(P.tg_notify("down:main", "x", now=1100.0))
        self.assertEqual(len(self.fake.sent()), n)
        self.assertTrue(P.tg_notify("down:main", "x", now=1000.0 + P.TG_ALERT_MIN_GAP + 1))

    def test_overall_rate_limit(self):
        sent = [P.tg_notify("k%d" % i, "m", now=5000.0 + i) for i in range(15)]
        self.assertEqual(sum(sent), P.TG_ALERT_BURST)

    def test_agent_rollback_and_restart_loop_alerts(self):
        now = 20_000.0
        P._agent_save_state({"main": {"log": []}})
        P.tg_alert_check(now)                                              # first look: only remembers
        mem = {"condition": "restart_loop", "log": [{"ts": now + 5, "kind": "rollback", "msg": "went back"}]}
        P._agent_save_state({"main": mem})
        P.tg_alert_check(now + 30)
        texts = [t for _, t in self.notified()]
        self.assertTrue(any("restart loop" in t for t in texts))
        self.assertTrue(any("rolled back" in t and "went back" in t for t in texts))
        n = len(texts)
        P.tg_alert_check(now + 60)
        self.assertEqual(len(self.notified()), n)

    def test_old_rollbacks_are_history_not_alerts(self):
        P._agent_save_state({"main": {"log": [{"ts": 1.0, "kind": "rollback", "msg": "old"}]}})
        P.tg_alert_check(20_000.0)
        P.tg_alert_check(20_030.0)
        self.assertFalse(any("rolled back" in t for _, t in self.notified()))

    def test_peer_unreachable_and_recovered(self):
        P.peers_pair(["main"], "https://peer.example:7777", "peertoken-0123456789")
        pid = P.peer_id("https://peer.example:7777")
        P._PEER_STATE[pid] = {"ok": False, "route": "", "at": time.time(), "error": "refused"}
        for i in range(2):
            P.tg_alert_check(30_000.0 + i)
        self.assertFalse(any("peer.example" in t for _, t in self.notified()))
        P.tg_alert_check(30_002.0)
        self.assertTrue(any("peer.example" in t and "unreachable" in t for _, t in self.notified()))
        P._PEER_STATE[pid] = {"ok": True, "route": "direct", "at": time.time(), "error": ""}
        P.tg_alert_check(30_003.0)
        self.assertTrue(any("reachable again" in t for _, t in self.notified()))
        self.assertFalse(any("peertoken" in t for _, t in self.notified()))
        P.peers_unpair(["main"])

    def test_version_change_is_announced_after_a_restart(self):
        P.tg_announce_version({"version": "0.0.1"})
        self.assertTrue(any("0.0.1" in t and P.PANEL_VERSION in t for _, t in self.notified()))
        n = len(self.notified())
        P.tg_announce_version({"version": P.PANEL_VERSION})
        self.assertEqual(len(self.notified()), n)


class Notifications(Base):
    def events(self, *evs):
        P.load_state_orig = P.load_state
        P.load_state = lambda: {"ts": time.time(), "events": list(evs)}
        self.addCleanup(lambda: setattr(P, "load_state", P.load_state_orig))

    def test_everything_is_on_by_default_and_the_switches_are_validated(self):
        a = P.tg_config()["alerts"]
        self.assertTrue(a["on"] and all(a[k] for k in P.TG_ALERT_KINDS))
        self.assertEqual(a["traffic"], "off")
        for bad in ({"nope": True}, {"down": "yes"}, {"traffic": "hourly"}, "x"):
            with self.assertRaises(P.ApiError):
                P.tg_set_alerts(bad)
        P.tg_set_alerts({"down": False, "traffic": "daily"})
        a = P.tg_config()["alerts"]
        self.assertEqual((a["down"], a["errors"], a["traffic"]), (False, True, "daily"))

    def test_the_master_switch_and_each_kind_silence_alerts(self):
        P.tg_set_alerts({"on": False})
        self.assertFalse(P.tg_notify("k1", "x", now=1000.0, kind="down"))
        self.assertEqual(self.fake.sent(), [])
        P.tg_set_alerts({"on": True, "down": False})
        self.assertFalse(P.tg_notify("k2", "x", now=1000.0, kind="down"))
        self.assertTrue(P.tg_notify("k3", "x", now=1000.0, kind="errors"))
        self.assertEqual(len(self.fake.sent()), 3)

    def test_a_tunnel_that_goes_down_is_not_reported_while_down_alerts_are_off(self):
        P.tg_set_alerts({"down": False})
        self.active = "inactive"
        P.tg_alert_check(10_000.0)
        P.tg_alert_check(10_030.0)
        self.assertEqual(self.fake.sent(), [])
        P.tg_set_alerts({"down": True})
        P.tg_alert_check(10_060.0)
        self.assertTrue(any("is down" in t for t in self.texts_all()))

    def test_error_events_are_reported_once_history_is_ignored(self):
        old = {"ts": 100.0, "inst": "main", "level": "error", "msg": "old failure"}
        self.events(old)
        P.tg_alert_check(1000.0)                                      # first look only remembers
        self.assertEqual(self.fake.sent(), [])
        new = {"ts": 1005.0, "inst": "main", "level": "error", "msg": "connect to 1.2.3.4 failed"}
        self.events(old, new, {"ts": 1006.0, "inst": "main", "level": "warn", "msg": "just a warning"})
        P.tg_alert_check(1030.0)
        t = self.texts_all()
        self.assertTrue(any("connect to 1.2.3.4 failed" in x for x in t))
        self.assertFalse(any("warning" in x or "old failure" in x for x in t))
        n = len(t)
        P.tg_alert_check(1060.0)                                      # the same event is not sent again
        self.assertEqual(len(self.texts_all()), n)

    def test_a_burst_of_errors_is_summarised(self):
        self.events()
        P.tg_alert_check(2000.0)
        self.events(*[{"ts": 2001.0 + i, "inst": "b", "level": "error", "msg": "failure kind %s" % chr(97 + i)} for i in range(6)])
        P.tg_alert_check(2030.0)
        t = self.texts_all()
        self.assertEqual(len([x for x in t if "failure kind" in x]) // 3, 3)             # 3 messages x 3 admins
        self.assertTrue(any("3 more error events" in x for x in t))

    def test_errors_can_be_switched_off(self):
        P.tg_set_alerts({"errors": False})
        self.events()
        P.tg_alert_check(3000.0)
        self.events({"ts": 3005.0, "inst": "main", "level": "error", "msg": "boom"})
        P.tg_alert_check(3030.0)
        self.assertEqual(self.fake.sent(), [])

    def test_an_unanswering_peer_reported_by_the_agent_is_an_error_alert(self):
        P._agent_save_state({"main": {"condition": "healthy"}})
        P.tg_alert_check(4000.0)
        P._agent_save_state({"main": {"condition": "peer_unresponsive", "explanation": "90% retransmits and no RTT replies"}})
        P.tg_alert_check(4030.0)
        self.assertTrue(any("not answering" in x and "90% retransmits" in x for x in self.texts_all()))


class TrafficReport(Base):
    def usage(self, tx, rx):
        orig = P._tg_traffic_now
        P._tg_traffic_now = lambda: {"main": {"tx": tx, "rx": rx}, "b": {"tx": tx // 2, "rx": rx // 2}}
        self.addCleanup(lambda: setattr(P, "_tg_traffic_now", orig))

    def setUp(self):
        super().setUp()
        for f in (P.TG_TRAFFIC_FILE,):
            if os.path.exists(f):
                os.remove(f)
        P._TG_TRAFFIC_MEM.update(last=0, base={})

    def test_off_by_default_nothing_is_sent(self):
        self.usage(10 * 2 ** 20, 50 * 2 ** 20)
        self.assertFalse(P.tg_traffic_check(1000.0))
        P.tg_set_alerts({"traffic": "daily", "on": False})
        self.assertFalse(P.tg_traffic_check(1000.0 + 90000))
        self.assertEqual(self.fake.sent(), [])

    def test_a_daily_report_starts_the_clock_then_sends_usage_since_the_last_report(self):
        P.tg_set_alerts({"traffic": "daily"})
        self.usage(1 * 2 ** 30, 8 * 2 ** 30)
        self.assertFalse(P.tg_traffic_check(100_000.0))               # the schedule starts now
        self.assertFalse(P.tg_traffic_check(100_000.0 + 3600))        # not due yet
        self.usage(3 * 2 ** 30, 20 * 2 ** 30)
        self.assertTrue(P.tg_traffic_check(100_000.0 + 86400 + 5))
        texts = [plain(x) for x in self.texts_all()]
        self.assertEqual(len(texts), 3)                               # every admin
        self.assertIn("main  ↑ 2.0 GB  ↓ 12.0 GB", texts[0])
        self.assertIn("b  ↑ 1.0 GB  ↓ 6.0 GB", texts[0])
        self.assertIn("total  ↑ 3.0 GB  ↓ 18.0 GB", texts[0])
        self.assertFalse(P.tg_traffic_check(100_000.0 + 86400 + 60))  # the next one is a day later

    def test_weekly_waits_a_week_and_a_reset_counter_counts_from_zero(self):
        P.tg_set_alerts({"traffic": "weekly"})
        self.usage(5 * 2 ** 30, 5 * 2 ** 30)
        P.tg_traffic_check(500_000.0)
        self.usage(2 * 2 ** 30, 1 * 2 ** 30)                          # lower than before: the monitor restarted its count
        self.assertFalse(P.tg_traffic_check(500_000.0 + 86400 * 3))
        self.assertTrue(P.tg_traffic_check(500_000.0 + 86400 * 7 + 1))
        self.assertIn("main  ↑ 2.0 GB  ↓ 1.0 GB", plain(self.texts_all()[0]))

    def test_the_traffic_screen_and_the_delta_helper(self):
        self.usage(2 ** 30, 2 ** 31)
        self.handle(msg(ADMIN_V, "/traffic"))
        t = self.texts(ADMIN_V)[-1]
        self.assertIn("main  ↑ 1.0 GB  ↓ 2.0 GB", t)
        d = P.tg_traffic_delta({"main": {"tx": 10, "rx": 5}}, {"main": {"tx": 4, "rx": 9}})
        self.assertEqual(d, {"main": {"tx": 6, "rx": 5}})


class BotSettingsAndAdmins(Base):
    def test_only_full_admins_can_change_notifications_from_the_bot(self):
        self.handle(cb(ADMIN_O, "t:down"))
        self.assertIn("Not allowed", self.texts(ADMIN_O)[-1])
        self.assertTrue(P.tg_config()["alerts"]["down"])
        self.handle(cb(ADMIN_F, "m:alerts"))
        kb = [b["callback_data"] for row in self.fake.sent(ADMIN_F)[-1]["reply_markup"]["inline_keyboard"] for b in row]
        for need in ("t:on", "t:down", "t:errors", "t:agent", "t:update", "t:peer", "tr:off", "tr:daily", "tr:weekly", "m:admin"):
            self.assertIn(need, kb)
        self.handle(cb(ADMIN_F, "t:down"))
        self.assertFalse(P.tg_config()["alerts"]["down"])
        self.assertIn("⛔ Tunnel down / up", self.texts(ADMIN_F)[-1])
        self.handle(cb(ADMIN_F, "t:down"))
        self.assertTrue(P.tg_config()["alerts"]["down"])
        self.handle(cb(ADMIN_F, "tr:weekly"))
        self.assertEqual(P.tg_config()["alerts"]["traffic"], "weekly")
        self.handle(cb(ADMIN_F, "t:on"))
        self.assertFalse(P.tg_config()["alerts"]["on"])
        self.assertEqual({r["action"] for r in P.tg_audit_read()} >= {"notifications", "traffic report"}, True)

    def test_the_admin_section_leads_to_notifications_and_admins(self):
        self.handle(cb(ADMIN_F, "m:admin"))
        kb = [b["callback_data"] for row in self.fake.sent(ADMIN_F)[-1]["reply_markup"]["inline_keyboard"] for b in row]
        self.assertIn("m:alerts", kb)
        self.assertIn("m:admins", kb)
        self.handle(cb(ADMIN_O, "m:admins"))
        self.assertIn("Not allowed", self.texts(ADMIN_O)[-1])

    def test_invite_flow_adds_an_admin_once(self):
        self.handle(cb(ADMIN_F, "ad:inv:operate"))
        code = re.search(r"/join (\S+)", plain(self.texts(ADMIN_F)[-1])).group(1)
        newbie = {"id": 4242, "username": "newbie"}
        self.handle({"update_id": 5, "message": {"from": newbie, "chat": {"id": 4242, "type": "private"}, "text": "/join " + code, "date": int(time.time())}})
        admins = {a["id"]: a for a in P.tg_config()["admins"]}
        self.assertEqual((admins[4242]["level"], admins[4242]["name"]), ("operate", "newbie"))
        self.assertIn("You are now an admin", self.texts(4242)[-1])
        self.assertTrue(any("newbie joined as operate" in t for t in self.texts(ADMIN_F)))
        self.handle({"update_id": 6, "message": {"from": {"id": 5555}, "chat": {"id": 5555, "type": "private"}, "text": "/join " + code, "date": int(time.time())}})
        self.assertEqual(self.fake.sent(5555), [])                    # a used code does nothing, and nobody answers
        self.assertNotIn(5555, {a["id"] for a in P.tg_config()["admins"]})

    def test_wrong_expired_or_group_joins_are_silent_and_rate_limited(self):
        def join(uid, code, chat=None, ctype="private"):
            self.handle({"update_id": 9, "message": {"from": {"id": uid}, "chat": {"id": chat or uid, "type": ctype}, "text": "/join " + code, "date": int(time.time())}})
        join(777, "nope")
        self.assertEqual(self.fake.calls, [])
        self.handle(cb(ADMIN_F, "ad:inv:view"))
        code = re.search(r"/join (\S+)", plain(self.texts(ADMIN_F)[-1])).group(1)
        for v in P._TG_INVITES.values():
            v["exp"] = time.time() - 1
        join(888, code)
        self.assertNotIn(888, {a["id"] for a in P.tg_config()["admins"]})
        self.handle(cb(ADMIN_F, "ad:inv:view"))
        code = re.search(r"/join (\S+)", plain(self.texts(ADMIN_F)[-1])).group(1)
        join(999, code, chat=-100, ctype="group")                     # not in a private chat
        self.assertNotIn(999, {a["id"] for a in P.tg_config()["admins"]})
        for _ in range(6):
            join(321, "wrong")
        join(321, code)                                               # locked out even with the right code
        self.assertNotIn(321, {a["id"] for a in P.tg_config()["admins"]})

    def test_levels_cycle_removal_needs_confirm_and_the_last_full_admin_stays(self):
        self.handle(cb(ADMIN_F, "ad:lv:%d" % ADMIN_V))
        self.assertEqual({a["id"]: a["level"] for a in P.tg_config()["admins"]}[ADMIN_V], "operate")
        self.handle(cb(ADMIN_F, "a:L:%d:rmadmin" % ADMIN_V))
        self.assertIn(ADMIN_V, {a["id"] for a in P.tg_config()["admins"]})            # still there: waiting for the confirm
        yes = self.fake.sent(ADMIN_F)[-1]["reply_markup"]["inline_keyboard"][0][0]["callback_data"]
        self.handle(cb(ADMIN_F, yes))
        self.assertNotIn(ADMIN_V, {a["id"] for a in P.tg_config()["admins"]})
        # ADMIN_F is the only full admin now: neither removing nor demoting them is allowed
        self.handle(cb(ADMIN_F, "ad:lv:%d" % ADMIN_F))
        self.assertIn("last full admin", self.texts(ADMIN_F)[-1])
        self.assertEqual({a["id"]: a["level"] for a in P.tg_config()["admins"]}[ADMIN_F], "full")
        self.handle(cb(ADMIN_F, "a:L:%d:rmadmin" % ADMIN_F))
        yes = self.fake.sent(ADMIN_F)[-1]["reply_markup"]["inline_keyboard"][0][0]["callback_data"]
        self.handle(cb(ADMIN_F, yes))
        self.assertIn("last full admin", self.texts(ADMIN_F)[-1])
        self.assertIn(ADMIN_F, {a["id"] for a in P.tg_config()["admins"]})


class Backup(Base):
    def setUp(self):
        super().setUp()
        os.makedirs(P.TUNNELS, exist_ok=True)
        with open(os.path.join(P.TUNNELS, "b.toml"), "w") as f:
            f.write('real_ip = "1.1.1.1"\npre_shared_key = "SECRETKEYSECRETKEY"\n')
        with open(os.path.join(P.ETC, "sessions.json"), "w") as f:
            f.write("{}")
        for f in (P.TG_BACKUP_FILE,):
            if os.path.exists(f):
                os.remove(f)
        P._TG_BACKUP_TRY["at"] = 0.0
        self.addCleanup(lambda: os.path.exists(os.path.join(P.TUNNELS, "b.toml")) and os.remove(os.path.join(P.TUNNELS, "b.toml")))

    def names(self, data):
        import io, tarfile
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tf:
            return sorted(tf.getnames()), {m.name: tf.extractfile(m).read() for m in tf.getmembers() if m.isfile()}

    def test_the_archive_has_the_config_but_never_the_bot_token_or_sessions(self):
        name, data = P.tg_backup_build()
        files, content = self.names(data)
        self.assertIn("panel.json", files)
        self.assertIn("tunnels/b.toml", files)
        self.assertNotIn("sessions.json", files)
        self.assertFalse([f for f in files if "token" in f])
        self.assertIn(b"SECRETKEYSECRETKEY", content["tunnels/b.toml"])       # the backup is meant to restore keys
        self.assertNotIn(TOKEN.encode(), data)
        self.assertTrue(name.startswith("shadow-backup-") and name.endswith(".tar.gz"))

    def test_only_full_admins_get_it_and_nothing_is_left_on_the_server(self):
        before = set(os.listdir(P.ETC)) | set(os.listdir(P.RUN))
        n = P.tg_backup_send()
        self.assertEqual(n, 1)
        self.assertEqual([d["chat_id"] for d in self.fake.docs], [ADMIN_F])
        doc = self.fake.docs[0]
        self.assertIn("keys", doc["caption"])
        self.assertIn("panel.json", self.names(doc["data"])[0])
        after = set(os.listdir(P.ETC)) | set(os.listdir(P.RUN))
        self.assertLessEqual(after - before, {"telegram-backup.json", "telegram-audit.jsonl"})   # state + audit only
        self.assertFalse([f for f in after if f.endswith((".tar.gz", ".tgz"))])

    def test_a_daily_schedule_with_retry_and_a_failure_alert(self):
        self.assertFalse(P.tg_backup_check(1000.0))                           # off by default
        P.tg_update_config(lambda t: t.__setitem__("backup", True))
        self.assertTrue(P.tg_backup_check(2000.0))                            # first one right away
        self.assertFalse(P.tg_backup_check(2000.0 + 3600))                    # then once a day
        self.assertTrue(P.tg_backup_check(2000.0 + 86400 + 5))
        # a failing send: no state change, retried after 15 minutes, one alert
        P.TG_API = ("http", "127.0.0.1", 1)
        base = 2000.0 + 2 * 86400 + 100
        self.assertFalse(P.tg_backup_check(base))
        last = P.tg_backup_state()["last"]
        self.assertFalse(P.tg_backup_check(base + 60))                        # too soon to retry
        self.assertEqual(P.tg_backup_state()["last"], last)

    def test_the_size_limit(self):
        P.TG_BACKUP_MAX, old = 10, P.TG_BACKUP_MAX
        self.addCleanup(lambda: setattr(P, "TG_BACKUP_MAX", old))
        with self.assertRaises(RuntimeError):
            P.tg_backup_build()

    def test_bot_screen_toggle_and_send_now(self):
        self.handle(cb(ADMIN_O, "bk:now"))
        self.assertIn("Not allowed", self.texts(ADMIN_O)[-1])
        self.assertEqual(self.fake.docs, [])
        self.handle(cb(ADMIN_F, "m:backup"))
        self.assertIn("Daily backup: off", self.texts(ADMIN_F)[-1])
        self.handle(cb(ADMIN_F, "bk:tog"))
        self.assertTrue(P.tg_config()["backup"])
        self.assertIn("Daily backup: on", self.texts(ADMIN_F)[-1])
        self.handle(cb(ADMIN_F, "bk:now"))
        self.assertEqual(len(self.fake.docs), 1)
        self.assertIn("Backup sent to 1", self.texts(ADMIN_F)[-1])
        self.handle(cb(ADMIN_F, "m:admin"))
        self.assertIn("m:backup", [b["callback_data"] for row in self.fake.sent(ADMIN_F)[-1]["reply_markup"]["inline_keyboard"] for b in row])

    def test_download_from_the_panel_needs_the_password(self):
        r = P.Req()
        r.query, r.token = {}, ""
        r.json = {"password": "wrong-password-123"}
        with self.assertRaises(P.ApiError) as cx:
            P.api_backup_download(r)
        self.assertEqual(cx.exception.status, 403)
        r.json = {"password": "old-password-123"}
        out = P.api_backup_download(r)
        import base64
        files, content = self.names(base64.b64decode(out["b64"]))
        self.assertIn("panel.json", files)
        self.assertNotIn(TOKEN.encode(), base64.b64decode(out["b64"]))
        self.assertEqual(P.tg_audit_read()[-1]["action"], "backup download")

    def test_panel_api(self):
        r = P.Req()
        r.json, r.query, r.token = {"backup": True}, {}, ""
        self.assertTrue(P.api_telegram_set(r)["backup"]["on"])
        out = P.api_telegram_backup(r)
        self.assertTrue(out["ok"])
        self.assertEqual(out["sent"], 1)
        p = P.load_panel()
        p["telegram"]["admins"] = [a for a in p["telegram"]["admins"] if a["level"] != "full"]
        P.save_panel(p)
        out = P.api_telegram_backup(r)
        self.assertFalse(out["ok"])
        self.assertIn("full", out["error"])


class Remote(Base):
    def setUp(self):
        super().setUp()
        P.peers_pair(["main"], "https://iran.example:7777", "iran-token-0123456789")
        self.pid = P.peer_id("https://iran.example:7777")
        self.sent = []

        def fake_peer(method, path, body=None, timeout=8, tunnel=None, peer=None):
            self.sent.append((method, path, body, peer["peer_url"]))
            if path.endswith("overview"):
                return {"host": "iran-host", "role": "client", "tunnels": [{"name": "main", "active": "active"}]}
            return {"ok": True}
        P._peer_request = fake_peer
        self.addCleanup(lambda: P.peers_unpair(["main"]))

    def test_tunnels_lists_the_paired_panel_with_buttons_for_its_tunnels(self):
        self.handle(msg(ADMIN_O, "/tunnels"))
        sent = self.fake.sent(ADMIN_O)
        self.assertEqual(len(sent), 1)                                   # one tidy panel, not one message per server
        kb = sent[0]["reply_markup"]["inline_keyboard"]
        self.assertIn("a:%s:main:start" % self.pid, [b["callback_data"] for row in kb for b in row])
        self.assertIn("iran.example", " ".join(b["text"] for row in kb for b in row))

    def test_remote_actions_go_to_that_panels_sync_action(self):
        self.handle(cb(ADMIN_O, "a:%s:main:start" % self.pid))
        self.assertEqual(self.sent[-1], ("POST", "/api/sync/action", {"action": "tunnel_start", "name": "main"}, "https://iran.example:7777"))
        self.assertEqual(self.ctl_calls, [])                               # nothing happened locally
        self.handle(cb(ADMIN_O, "a:%s:main:restart" % self.pid))
        yes = self.fake.sent(ADMIN_O)[-1]["reply_markup"]["inline_keyboard"][0][0]["callback_data"]
        self.assertIn("iran.example", self.fake.sent(ADMIN_O)[-1]["text"])
        self.handle(cb(ADMIN_O, yes))
        self.assertEqual(self.sent[-1][2], {"action": "tunnel_restart", "name": "main"})

    def test_remote_failure_is_reported_and_status_shows_both_panels(self):
        def boom(*a, **k):
            raise P.ApiError(502, "peer unreachable (tried 1 route(s))")
        P._peer_request = boom
        self.handle(cb(ADMIN_O, "a:%s:main:start" % self.pid))
        self.assertIn("Failed: peer unreachable", self.texts(ADMIN_O)[-1])
        self.handle(msg(ADMIN_V, "/status"))
        self.assertIn("unreachable", self.texts(ADMIN_V)[-1])

    def test_the_password_cannot_be_reset_remotely(self):
        self.handle(cb(ADMIN_F, "g:%s:pass" % self.pid))
        yes = self.fake.sent(ADMIN_F)[-1]["reply_markup"]["inline_keyboard"][0][0]["callback_data"]
        self.handle(cb(ADMIN_F, yes))
        self.assertIn("only be done on this panel", self.texts(ADMIN_F)[-1])
        self.assertTrue(P.check_pw("old-password-123", P.load_panel()["pw"]))


class SyncAction(Base):
    def req(self, body, allowed):
        r = P.Req()
        r.json, r.query, r.token, r.sync_allowed = body, {}, "", allowed
        return r

    def test_only_the_tunnels_paired_with_that_token(self):
        P.api_sync_action(self.req({"action": "tunnel_restart", "name": "main"}, {"main"}))
        self.assertEqual(self.ctl_calls, [("restart", "shadow-split-client@main.service")])
        for body in ({"action": "tunnel_restart", "name": "b"}, {"action": "agent_reset", "name": "b"}):
            with self.assertRaises(P.ApiError) as cx:
                P.api_sync_action(self.req(body, {"main"}))
            self.assertEqual(cx.exception.status, 403)

    def test_core_restart_is_limited_to_the_paired_tunnels(self):
        P.api_sync_action(self.req({"action": "core_restart"}, {"b"}))
        self.assertEqual(self.ctl_calls, [("restart", "shadow-split-client@b.service")])

    def test_unknown_and_forbidden_actions(self):
        for act in ("resetpass", "rm -rf", "", "update"):
            with self.assertRaises(P.ApiError) as cx:
                P.api_sync_action(self.req({"action": act, "name": "main"}, {"main"}))
            self.assertEqual(cx.exception.status, 400)

    def test_panel_restart_and_audit(self):
        P.api_sync_action(self.req({"action": "panel_restart"}, {"main"}))
        self.assertEqual(self.restarts, [1])
        self.assertEqual(P.tg_audit_read()[-1]["src"], "sync")

    def test_the_sync_channel_still_needs_the_token(self):
        P.peers_pair(["main"], "https://x.example:7777", "sync-token-0123456789")
        self.addCleanup(lambda: P.peers_unpair(["main"]))
        self.assertEqual(P.sync_tunnels_for_token("sync-token-0123456789"), {"main"})
        self.assertEqual(P.sync_tunnels_for_token("nope"), set())


class SettingsApi(Base):
    def req(self, body):
        r = P.Req()
        r.json, r.query, r.token = body, {}, ""
        return r

    def test_the_token_is_stored_0600_and_never_returned(self):
        os.remove(P.TG_TOKEN_FILE)
        out = P.api_telegram_set(self.req({"token": TOKEN}))
        self.assertTrue(out["has_token"])
        self.assertNotIn(TOKEN, json.dumps(out))
        self.assertNotIn(TOKEN, json.dumps(P.api_telegram_get(self.req({}))))
        self.assertNotIn(TOKEN, slurp(P.PANEL_JSON))
        self.assertEqual(os.stat(P.TG_TOKEN_FILE).st_mode & 0o777, 0o600)
        P.api_telegram_set(self.req({"token": ""}))
        self.assertFalse(P.api_telegram_get(self.req({}))["has_token"])

    def test_validation(self):
        for body in ({"token": "abc"}, {"proxy": "nohost"}, {"admins": [{"id": "x", "level": "view"}]},
                     {"admins": [{"id": 5, "level": "root"}]}, {"admins": [{"id": -5, "level": "view"}]},
                     {"admins": [{"id": 5, "level": "view"}, {"id": 5, "level": "full"}]}, {"admins": "all"}):
            with self.assertRaises(P.ApiError, msg=str(body)):
                P.api_telegram_set(self.req(body))
        out = P.api_telegram_set(self.req({"admins": [{"id": "42", "level": "operate", "name": "me"}], "enabled": False, "proxy": "127.0.0.1:1080"}))
        self.assertEqual((out["admins"], out["enabled"], out["proxy"]), ([{"id": 42, "level": "operate", "name": "me"}], False, "127.0.0.1:1080"))

    def test_proxy_switch_keeps_the_address_and_defaults_sensibly(self):
        out = P.api_telegram_set(self.req({"proxy": "10.0.0.5:9050"}))
        self.assertEqual((out["proxy"], out["proxy_on"]), ("10.0.0.5:9050", True))     # entering one switches it on
        out = P.api_telegram_set(self.req({"proxy_on": False}))
        self.assertEqual((out["proxy"], out["proxy_on"]), ("10.0.0.5:9050", False))     # off, address kept
        seen = []
        orig = P._tg_once
        P._tg_once = lambda proxy, *a: (seen.append(proxy), (200, b'{"ok":true,"result":1}'))[1]
        self.addCleanup(lambda: setattr(P, "_tg_once", orig))
        P.tg_call("getMe")
        P.api_telegram_set(self.req({"proxy_on": True}))
        P.tg_call("getMe")
        self.assertEqual(seen, [None, ("10.0.0.5", 9050)])
        P.api_telegram_set(self.req({"proxy": ""}))
        self.assertFalse(P.api_telegram_get(self.req({}))["proxy_on"] and P.tg_config()["proxy"])

    def test_the_suggested_proxy_is_this_panels_own_tunnel_socks_port(self):
        class C(FakeInst):
            def cfg(self):
                return dict(FakeInst.cfg(self), socks5_port=1085)
        P.instances = lambda: [C("main")]
        self.assertEqual(P.api_telegram_get(self.req({}))["proxy_suggest"], "127.0.0.1:1085")
        P.instances = lambda: []
        self.assertEqual(P.api_telegram_get(self.req({}))["proxy_suggest"], "")          # the server side has no SOCKS5 port
        P.instances = lambda: [FakeInst("main")]                                          # (FakeInst has socks5_port 0)
        self.assertEqual(P.api_telegram_get(self.req({}))["proxy_suggest"], "")

    def test_test_message_reaches_every_admin(self):
        out = P.api_telegram_test(self.req({}))
        self.assertTrue(out["ok"])
        self.assertEqual((out["bot"], out["sent"]), ("fake_bot", 3))
        self.assertEqual(sorted(p["chat_id"] for p in self.fake.sent()), [ADMIN_V, ADMIN_O, ADMIN_F])

    def test_test_message_says_whether_the_bot_is_listening(self):
        self.assertTrue(P.api_telegram_test(self.req({}))["listening"])
        p = P.load_panel()
        p["telegram"]["enabled"] = False
        P.save_panel(p)
        out = P.api_telegram_test(self.req({}))
        self.assertTrue(out["ok"])                                           # the message itself still goes out
        self.assertFalse(out["listening"])                                   # ... but the UI must not call that success
        self.assertFalse(P.api_telegram_get(self.req({}))["listening"]["expected"])

    def test_a_bad_token_reports_an_error_without_the_token(self):
        P.atomic_write(P.TG_TOKEN_FILE, "999999:wrong_token_0123456789012345678901\n", 0o600)
        out = P.api_telegram_test(self.req({}))
        self.assertFalse(out["ok"])
        self.assertNotIn("wrong_token", out["error"])
        self.assertNotIn("wrong_token", json.dumps(P.api_telegram_get(self.req({}))))


class Audit(Base):
    def test_audit_is_private_pruned_after_30_days_and_has_no_secrets(self):
        P.tg_audit(ADMIN_O, "o", "operate", "tunnel_restart", "main", "ok")
        self.assertEqual(os.stat(P.TG_AUDIT_FILE).st_mode & 0o777, 0o600)
        old = {"ts": time.time() - 31 * 86400, "chat": 1, "name": "x", "level": "view", "action": "old", "target": "", "result": "ok", "src": "telegram"}
        with open(P.TG_AUDIT_FILE, "a") as f:
            f.write(json.dumps(old) + "\n")
            f.write("not json\n")
        self.assertEqual(P.tg_audit_prune(), 1)
        rows = P.tg_audit_read()
        self.assertEqual([r["action"] for r in rows], ["tunnel_restart"])
        self.assertEqual(P.api_telegram_audit(None)["rows"][0]["action"], "tunnel_restart")
        self.assertNotIn(TOKEN, slurp(P.TG_AUDIT_FILE))


class OneTidyPanel(Base):
    def test_buttons_edit_the_same_message_instead_of_adding_new_ones(self):
        self.handle(msg(ADMIN_O, "/menu"))
        self.assertEqual(self.fake.methods().count("sendMessage"), 1)
        self.handle(cb(ADMIN_O, "m:tunnels"))
        self.handle(cb(ADMIN_O, "a:L:main:start"))
        self.handle(cb(ADMIN_O, "m:main"))
        self.assertEqual(self.fake.methods().count("sendMessage"), 1)                      # still the one panel
        edits = [p for m, p in self.fake.calls if m == "editMessageText"]
        self.assertEqual(len(edits), 3)
        self.assertTrue(all(e["message_id"] == 7 and e["parse_mode"] == "HTML" for e in edits))
        self.assertIn("m:main", [b["callback_data"] for row in edits[1]["reply_markup"]["inline_keyboard"] for b in row])   # result has Menu

    def test_markup_in_dynamic_text_is_escaped(self):
        orig = P.agent_state_all
        P.agent_state_all = lambda: {"main": {"condition": "x", "explanation": "<b>bad & </i> text"}}
        self.addCleanup(lambda: setattr(P, "agent_state_all", orig))
        self.handle(msg(ADMIN_O, "/agent"))
        text = self.fake.sent(ADMIN_O)[-1]["text"]
        self.assertIn("&lt;b&gt;bad &amp; &lt;/i&gt; text", text)


class ReadOnlyFiles(Base):
    def test_unwritable_state_and_audit_files_do_not_stop_the_bot(self):
        # the panel's systemd unit cannot write /var/lib/shadow-split: the bot must not depend on it
        self.assertTrue(P.TG_AUDIT_FILE.startswith(P.ETC) and P.TG_STATE_FILE.startswith(P.ETC))
        P.TG_AUDIT_FILE = "/proc/nope/audit.jsonl"
        P.TG_STATE_FILE = "/proc/nope/state.json"
        self.addCleanup(lambda: (setattr(P, "TG_AUDIT_FILE", os.path.join(P.ETC, "telegram-audit.jsonl")),
                                 setattr(P, "TG_STATE_FILE", os.path.join(P.ETC, "telegram-state.json"))))
        self.handle(msg(ADMIN_O, "/help"))
        self.handle(cb(ADMIN_O, "a:L:main:start"))
        self.assertEqual(self.ctl_calls, [("start", "shadow-split-client@main.service")])
        self.assertTrue(self.fake.sent(ADMIN_O))
        P.tg_state_save({"offset": 5})                                       # no exception


class PollLoop(Base):
    def test_updates_are_fetched_handled_and_acknowledged_by_offset(self):
        P._TG_STOP.clear()
        self.fake.queue = [dict(msg(ADMIN_V, "/help"), update_id=41)]
        t = threading.Thread(target=P.telegram_poll_loop, daemon=True)
        t.start()
        try:
            deadline = time.time() + 6
            while time.time() < deadline and not (self.fake.sent(ADMIN_V) and self.fake.methods().count("getUpdates") >= 2):
                time.sleep(0.05)
            self.assertTrue(self.fake.sent(ADMIN_V))
            polls = [p for m, p in self.fake.calls if m == "getUpdates"]
            self.assertEqual(polls[0].get("offset", 0), 0)
            self.assertEqual(polls[1]["offset"], 42)
            self.assertEqual(P._TG_STATUS["ok"], True)
            self.assertTrue(P._TG_POLL["ok"] and P._TG_POLL["at"] > 0)
            info = P.api_telegram_get(None)["listening"]
            self.assertTrue(info["expected"] and info["ok"])
        finally:
            P._TG_STOP.set()
            t.join(timeout=5)
            P._TG_STOP.clear()

    def test_a_repeated_update_is_handled_only_once(self):
        P._TG_STOP.clear()
        P._TG_SEEN.clear()
        same = dict(msg(ADMIN_V, "/help"), update_id=77)
        self.fake.queue = [same, same]                       # delivered twice
        t = threading.Thread(target=P.telegram_poll_loop, daemon=True)
        t.start()
        try:
            deadline = time.time() + 6
            while time.time() < deadline and not self.fake.sent(ADMIN_V):
                time.sleep(0.05)
            time.sleep(0.4)
            self.assertEqual(len(self.fake.sent(ADMIN_V)), 1)
        finally:
            P._TG_STOP.set()
            t.join(timeout=5)
            P._TG_STOP.clear()

    def test_only_one_process_per_server_listens(self):
        import fcntl
        other = os.open(P.TG_LEADER_FILE, os.O_RDWR | os.O_CREAT, 0o600)      # stands in for a second panel process
        fcntl.flock(other, fcntl.LOCK_EX)
        self.addCleanup(lambda: os.close(other) if other is not None else None)
        self.assertFalse(P.tg_is_leader())
        P._TG_STOP.clear()
        self.fake.queue = [dict(msg(ADMIN_V, "/help"), update_id=90)]
        t = threading.Thread(target=P.telegram_poll_loop, daemon=True)
        t.start()
        time.sleep(0.8)
        P._TG_STOP.set()
        t.join(timeout=12)
        P._TG_STOP.clear()
        self.assertEqual(self.fake.calls, [])                                   # the second process neither polls nor answers
        self.assertIn("already listening", P._TG_POLL["error"])
        os.close(other)
        other = None
        self.assertTrue(P.tg_is_leader())                                       # the holder exited: this one takes over
        self.assertTrue(P.tg_is_leader())

    def test_disabled_bot_does_not_poll(self):
        p = P.load_panel()
        p["telegram"]["enabled"] = False
        P.save_panel(p)
        P._TG_STOP.clear()
        t = threading.Thread(target=P.telegram_poll_loop, daemon=True)
        t.start()
        time.sleep(0.5)
        P._TG_STOP.set()
        t.join(timeout=12)
        P._TG_STOP.clear()
        self.assertEqual(self.fake.calls, [])


if __name__ == "__main__":
    unittest.main()
