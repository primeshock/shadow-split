"""Persistent history: one JSON line per minute, capped and pruned, uptime %, availability bar,
incidents with a probable cause, and the API on top.  Nothing here needs systemd."""
import json
import os
import tempfile
import time
import unittest

from test_agent import P

T0 = 1_800_000_000 // 60 * 60       # a minute boundary


def store(**kw):
    d = tempfile.mkdtemp(prefix="hist-")
    return P.HistoryStore(path=os.path.join(d, "history.jsonl"), **kw)


def fill(st, name, minute, up=True, svc=True, est=1, sent=120, retx=0, tx=6000, rx=60000, rtt=70.0, rst=0, samples=12):
    """One whole minute of samples (12 x 5 s)."""
    for i in range(samples):
        ts = minute + i * 5
        st.add_gauge(name, ts, svc, est if up else 0, 3, 10.0, 1000, rst, up)
        if i % 2 == 0:
            st.add_counters(name, ts, {"sent": sent // 6, "retx": retx // 6, "gave_up": 0, "bytes_tx": tx // 6, "bytes_rx": rx // 6, "srtt_ms": rtt})


def lines(st):
    with open(st.path) as f:
        return [json.loads(x) for x in f if x.strip()]


class Bucketing(unittest.TestCase):
    def test_a_minute_is_written_only_when_it_is_over(self):
        st = store()
        fill(st, "main", T0)
        st.tick(T0 + 59)
        self.assertFalse(os.path.exists(st.path))
        st.tick(T0 + 61)
        rows = lines(st)
        self.assertEqual(len(rows), 1)
        m = rows[0]["tun"]["main"]
        self.assertEqual((rows[0]["t"], m["n"], m["up"], m["svc"], m["conn"]), (T0, 12, 12, 12, 3))
        self.assertEqual((m["sent"], m["tx"], m["rx"], m["rtt"]), (120, 6000, 60000, 70.0))

    def test_several_tunnels_and_the_system_share_a_line(self):
        st = store()
        for k in range(3):
            fill(st, "main", T0 + k * 60)
            fill(st, "b", T0 + k * 60, up=False)
            st.add_system(T0 + k * 60, 20.0, 50.0, 0.5, 1000, 2000)
        st.tick(T0 + 4 * 60)
        rows = lines(st)
        self.assertEqual([r["t"] for r in rows], [T0, T0 + 60, T0 + 120])
        self.assertEqual(rows[0]["tun"]["b"]["up"], 0)
        self.assertEqual(rows[0]["sys"]["cpu"], 20.0)

    def test_persists_across_a_restart_and_keeps_appending(self):
        st = store()
        fill(st, "main", T0)
        st.tick(T0 + 61)
        st2 = P.HistoryStore(path=st.path)                      # the monitor restarted
        fill(st2, "main", T0 + 60)
        st2.tick(T0 + 130)
        self.assertEqual([r["t"] for r in lines(st2)], [T0, T0 + 60])
        self.assertEqual(len(P.history_load(st.path, now=T0 + 200)), 2)

    def test_an_unwritable_file_never_raises(self):
        st = P.HistoryStore(path="/proc/nope/history.jsonl")
        fill(st, "main", T0)
        st.tick(T0 + 61)                                         # logged, not raised


class Pruning(unittest.TestCase):
    def test_old_rows_and_corrupt_lines_are_dropped(self):
        st = store(days=7)
        with open(st.path, "w") as f:
            f.write(json.dumps({"t": T0 - 8 * 86400, "tun": {}, "sys": {}}) + "\n")
            f.write("{not json\n")
            f.write(json.dumps({"t": T0 - 3600, "tun": {}, "sys": {}}) + "\n")
            f.write(json.dumps({"t": T0, "tun": {}, "sys": {}}) + "\n")
        st.prune(T0 + 10)
        self.assertEqual([r["t"] for r in lines(st)], [T0 - 3600, T0])

    def test_the_file_is_capped_by_dropping_the_oldest(self):
        st = store(max_bytes=2000)
        with open(st.path, "w") as f:
            for k in range(200):
                f.write(json.dumps({"t": T0 - (200 - k) * 60, "tun": {"main": {"n": 12}}, "sys": {}}) + "\n")
        st.prune(T0)
        rows = lines(st)
        self.assertLess(os.path.getsize(st.path), 2100)
        self.assertEqual(rows[-1]["t"], T0 - 60)                 # the newest survive
        self.assertGreater(len(rows), 5)

    def test_a_corrupt_or_empty_file_loads_as_no_history(self):
        d = tempfile.mkdtemp()
        p = os.path.join(d, "h.jsonl")
        self.assertEqual(P.history_load(p, now=T0), [])
        with open(p, "wb") as f:
            f.write(b'\x00\xff garbage\n{"t": "x"}\n[]\n')
        self.assertEqual(P.history_load(p, now=T0), [])


def rows_for(pattern, name="main", **kw):
    """pattern: string of 'U' (up) / 'D' (down) / '.' (no data), one char per minute."""
    st = store()
    out = []
    for k, ch in enumerate(pattern):
        if ch == ".":
            continue
        m = {"n": 12, "up": 12 if ch == "U" else 0, "svc": 12, "est": 1 if ch == "U" else 0, "conn": 2, "sent": 100, "retx": 0,
             "tx": 6000, "rx": 60000, "rtt": 70.0, "rst": 0, "gu": 0}
        m.update(kw)
        out.append({"t": T0 + k * 60, "tun": {name: m}, "sys": {}})
    return out, T0 + len(pattern) * 60


class Uptime(unittest.TestCase):
    def test_percentage_counts_only_recorded_minutes(self):
        rows, now = rows_for("UUUUUUUUDD")
        up, cov = P.history_uptime(rows, "main", T0, now)
        self.assertEqual((up, cov), (80.0, 100.0))

    def test_gaps_are_unknown_not_downtime(self):
        rows, now = rows_for("UUUU......")
        up, cov = P.history_uptime(rows, "main", T0, now)
        self.assertEqual(up, 100.0)
        self.assertEqual(cov, 40.0)
        self.assertEqual(P.history_uptime([], "main", T0, now), (None, 0.0))

    def test_half_up_minutes_count_as_up_when_at_least_half_the_samples_were(self):
        rows, now = rows_for("U")
        rows[0]["tun"]["main"]["up"] = 6
        self.assertEqual(P.history_uptime(rows, "main", T0, now)[0], 100.0)
        rows[0]["tun"]["main"]["up"] = 5
        self.assertEqual(P.history_uptime(rows, "main", T0, now)[0], 0.0)


class Incidents(unittest.TestCase):
    def test_an_outage_has_start_duration_and_is_newest_first(self):
        rows, now = rows_for("UUUUDDDDDUUUUUUDDDUUUUUUUUUU")
        inc = P.history_incidents(rows, "main", T0, now)
        self.assertEqual([(i["start"], i["duration"], i["ongoing"]) for i in inc],
                         [(T0 + 15 * 60, 180, False), (T0 + 4 * 60, 300, False)])

    def test_a_blip_shorter_than_two_minutes_is_not_an_incident(self):
        rows, now = rows_for("UUUDUUUU")
        self.assertEqual(P.history_incidents(rows, "main", T0, now), [])

    def test_an_outage_that_is_still_going_is_ongoing(self):
        rows, now = rows_for("UUUUDDDD")
        inc = P.history_incidents(rows, "main", T0, now)
        self.assertTrue(inc[0]["ongoing"])
        self.assertIsNone(inc[0]["end"])

    def test_a_short_gap_in_the_data_does_not_split_one_outage(self):
        rows, now = rows_for("UUDD.DDUUUUUUUU")
        self.assertEqual(len(P.history_incidents(rows, "main", T0, now)), 1)

    def test_probable_causes(self):
        rows, now = rows_for("UUUUDDDDUUUU", svc=0)
        self.assertEqual(P.history_incidents(rows, "main", T0, now)[0]["cause"], "service_stopped")
        rows, now = rows_for("UUUUDDDDUUUU")                                  # unit runs, no handshake
        self.assertEqual(P.history_incidents(rows, "main", T0, now)[0]["cause"], "no_handshake")
        rows, now = rows_for("UUUUDDDDUUUU")
        for r in rows[:4]:
            r["tun"]["main"].update(sent=1000, retx=400)                      # heavy loss right before
        for r in rows[4:8]:
            r["tun"]["main"]["est"] = 1                                       # peer was seen, just not "up"
        self.assertEqual(P.history_incidents(rows, "main", T0, now)[0]["cause"], "heavy_loss")
        rows, now = rows_for("UUUUDDDDUUUU")
        for r in rows[4:8]:
            r["tun"]["main"]["est"] = 1
        self.assertEqual(P.history_incidents(rows, "main", T0, now)[0]["cause"], "no_peer_packets")
        rows, now = rows_for("UUUUDDDDUUUU")
        for k, r in enumerate(rows):
            r["tun"]["main"]["rst"] = 0 if k < 4 else 3
            if 4 <= k < 8:
                r["tun"]["main"]["svc"] = 0
        self.assertEqual(P.history_incidents(rows, "main", T0, now)[0]["cause"], "restarted")


class Series(unittest.TestCase):
    def test_downsampling_and_rates(self):
        rows, now = rows_for("U" * 120)
        step, s = P.history_series(rows, "main", T0, now, points=12)
        self.assertEqual(step, 600)
        self.assertEqual(len(s["t"]), 12)
        self.assertEqual(s["tx"][0], 100.0)                  # 6000 B per minute = 100 B/s
        self.assertEqual(s["rx"][0], 1000.0)
        self.assertEqual((s["rtt"][0], s["up"][0], s["conns"][0]), (70.0, 1.0, 2))

    def test_retransmit_percentage(self):
        rows, now = rows_for("UUUU", sent=1000, retx=50)
        _, s = P.history_series(rows, "main", T0, now, points=4)
        self.assertEqual(s["retx"][0], 5.0)

    def test_the_availability_bar(self):
        rows, now = rows_for("UUUUUUDDDD..UUUUUUDDUU")
        bar = P.history_bar(rows, "main", T0, now, segments=22)
        self.assertEqual(bar[0], "up")
        self.assertEqual(bar[6], "down")
        self.assertEqual(bar[10], "none")
        self.assertEqual(len(bar), 22)


class Api(unittest.TestCase):
    def setUp(self):
        self._orig = (P.HISTORY_FILE, P.instances)
        self.addCleanup(lambda: (setattr(P, "HISTORY_FILE", self._orig[0]), setattr(P, "instances", self._orig[1]),
                                 P._HIST_CACHE.update(key=None, rows=[])))
        d = tempfile.mkdtemp()
        P.HISTORY_FILE = os.path.join(d, "history.jsonl")
        P._HIST_CACHE.update(key=None, rows=[])

        class I:
            name = "main"
        P.instances = lambda: [I()]
        now = time.time() // 60 * 60
        with open(P.HISTORY_FILE, "w") as f:
            for k in range(60):
                m = {"n": 12, "up": 12 if not 20 <= k < 26 else 0, "svc": 12, "est": 1, "conn": 2, "sent": 100, "retx": 5,
                     "tx": 6000, "rx": 60000, "rtt": 70.0, "rst": 0, "gu": 0}
                f.write(json.dumps({"t": now - (60 - k) * 60, "tun": {"main": m}, "sys": {"cpu": 10, "mem": 40, "rx": 1, "tx": 2}}) + "\n")

    def req(self, **q):
        r = P.Req()
        r.query = {k: [v] for k, v in q.items()}
        return r

    def test_history_endpoint(self):
        out = P.api_history(self.req(range="1h"))
        self.assertEqual((out["name"], out["range"]), ("main", "1h"))
        self.assertEqual(len(out["incidents"]), 1)
        self.assertEqual(out["incidents"][0]["duration"], 360)
        self.assertEqual(out["uptime"]["24h"], round(100.0 * 54 / 60, 2))
        self.assertTrue(out["series"]["t"] and out["system"]["cpu"])
        self.assertEqual(len(out["bar"]), 96)
        for bad in ("2h", "", "week"):
            with self.assertRaises(P.ApiError):
                P.api_history(self.req(range=bad))

    def test_uptime_24h_is_on_the_overview_rows(self):
        class I:
            name, role, unit = "main", "client", "u"
            def cfg(self):
                return {"pre_shared_key": "k"}
        d = P.describe(I(), {}, None)
        self.assertEqual(d["uptime24"], round(100.0 * 54 / 60, 2))


if __name__ == "__main__":
    unittest.main()
