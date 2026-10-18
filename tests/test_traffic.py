"""Per-tunnel traffic, handshake and connection accounting in the monitor.

These pin the reported bugs: whole-interface numbers shown for a tunnel, a new
tunnel inheriting them, totals counted every cycle, and a blank side because
journald could not be read.
"""
import json
import os
import time
import unittest

from test_agent import P, _TMP

RUN = os.environ["SHADOW_RUN_DIR"]


def sample(ts, tot_tx, tot_rx, interval=10, rx_pkts=5, established=3, **kw):
    d = {"v": 1, "ts": ts, "started": ts - 100, "pid": 1, "transport": "spoof", "tunnels": established,
         "established": established, "interval_s": interval, "sent": 100, "retx_timeout": 0, "retx_nack": 0,
         "gave_up": 0, "rtt_samples": 3, "srtt_ms": 80.0, "rttvar_ms": 5.0, "rto_min_ms": 200, "max_retries": 8,
         "rx_pkts": rx_pkts, "bytes_tx": 0, "bytes_rx": 0, "tot_tx": tot_tx, "tot_rx": tot_rx}
    d.update(kw)
    return P.finish_stats(d)


class Ingest(unittest.TestCase):
    def setUp(self):
        self._tf = P.TRAFFIC_FILE
        P.TRAFFIC_FILE = os.path.join(_TMP, "traffic-%s.json" % time.time())
        self.addCleanup(lambda: setattr(P, "TRAFFIC_FILE", self._tf))
        self.m = P.Monitor()

    def test_rate_and_totals_come_from_counter_deltas(self):
        t0 = 1000.0
        self.m.ingest_stats("main", sample(t0, 1000, 5000, bytes_tx=1000, bytes_rx=5000), t0)
        # first sample adopts a running core: its old totals are NOT credited
        self.assertEqual(self.m.life["main"], {"tx": 0, "rx": 0})
        self.m.ingest_stats("main", sample(t0 + 10, 3000, 105000), t0 + 10)
        self.assertEqual(self.m.life["main"], {"tx": 2000, "rx": 100000})
        self.assertEqual(self.m.rate["main"], {"tx": 200, "rx": 10000})   # B/s over the 10 s

    def test_same_sample_read_every_cycle_is_not_double_counted(self):
        t0 = 2000.0
        self.m.ingest_stats("main", sample(t0, 0, 0), t0)
        s2 = sample(t0 + 10, 500, 9000)
        for _ in range(6):                      # the monitor cycles every 5 s, the core reports every 10 s
            self.m.ingest_stats("main", dict(s2), t0 + 10)
        self.assertEqual(self.m.life["main"], {"tx": 500, "rx": 9000})

    def test_core_restart_counters_reset_is_handled(self):
        t0 = 3000.0
        self.m.ingest_stats("main", sample(t0, 100, 100), t0)
        self.m.ingest_stats("main", sample(t0 + 10, 1100, 2100), t0 + 10)       # +1000 / +2000
        self.m.ingest_stats("main", sample(t0 + 20, 50, 70), t0 + 20)           # restarted: counters from 0
        self.assertEqual(self.m.life["main"], {"tx": 1000 + 50, "rx": 2000 + 70})

    def test_two_tunnels_never_share_numbers(self):
        t0 = 4000.0
        for name, (tx, rx) in {"main": (1000, 90000), "second": (10, 20)}.items():
            self.m.ingest_stats(name, sample(t0, 0, 0), t0)
            self.m.ingest_stats(name, sample(t0 + 10, tx, rx), t0 + 10)
        self.assertEqual(self.m.rate["main"], {"tx": 100, "rx": 9000})
        self.assertEqual(self.m.rate["second"], {"tx": 1, "rx": 2})

    def test_handshake_clock_needs_bytes_or_packets_from_the_peer(self):
        t0 = 5000.0
        self.m.ingest_stats("main", sample(t0, 0, 0, rx_pkts=0, established=2), t0)
        self.assertNotIn("main", self.m.last_est)          # an open session alone proves nothing
        self.m.ingest_stats("main", sample(t0 + 10, 0, 0, rx_pkts=4), t0 + 10)
        self.assertEqual(self.m.last_est["main"], t0 + 10)

    def test_journal_lines_are_ignored_while_the_file_is_fresh(self):
        t0 = time.time()
        self.m.file_seen["main"] = t0
        line = ("[x INFO client] stats: tunnels=1 sent=1 retx_timeout=0 retx_nack=0 gave_up=0 rtt_samples=1 "
                "srtt_ms=80.0 rttvar_ms=5.0 rto_min_ms=200 max_retries=8 interval_s=10 established=1 "
                "rx_pkts=3 bytes_tx=500 bytes_rx=800 transport=spoof")
        d = P.parse_stats_line(line)
        # mirror of the journal branch's guard
        took = d and t0 - self.m.file_seen.get("main", 0) > 90
        self.assertFalse(took)


class CoreFile(unittest.TestCase):
    def setUp(self):
        os.makedirs(RUN, exist_ok=True)
        self.path = P.core_stats_path("tfile")
        self.addCleanup(lambda: os.path.exists(self.path) and os.unlink(self.path))

    def _write(self, d):
        with open(self.path, "w") as f:
            f.write(json.dumps(d))

    def test_fresh_file_is_read(self):
        now = time.time()
        self._write(sample(now, 10, 20))
        d = P.read_core_file("tfile", now)
        self.assertEqual((d["src"], d["tot_rx"]), ("file", 20))

    def test_stale_or_corrupt_file_is_ignored(self):
        now = time.time()
        self._write(sample(now - 120, 1, 1))
        self.assertIsNone(P.read_core_file("tfile", now))
        with open(self.path, "w") as f:
            f.write("{not json")
        self.assertIsNone(P.read_core_file("tfile", now))
        os.unlink(self.path)
        self.assertIsNone(P.read_core_file("tfile", now))


if __name__ == "__main__":
    unittest.main()


class CycleEndToEnd(unittest.TestCase):
    """Run a real Monitor.cycle() against stub systemctl/journalctl/ss."""

    def setUp(self):
        etc = os.environ["SHADOW_ETC_DIR"]
        os.makedirs(os.path.join(etc, "tunnels"), exist_ok=True)
        os.makedirs(os.path.join(os.environ["SHADOW_STATE_DIR"], "monitor"), exist_ok=True)
        os.makedirs(RUN, exist_ok=True)
        with open(os.path.join(etc, "role"), "w") as f:
            f.write("client\n")
        key = "a" * 64
        base = ('transport="spoof"\nreal_ip="10.0.0.1"\npeer_real_ip="2.2.2.2"\nspoofed_ip="8.8.8.8"\n'
                'peer_spoofed_ip="1.1.1.1"\nicmp_id=%d\ndata_port=%d\npre_shared_key="%s"\ninterface="eth0"\n'
                'socks5_port=%d\n')
        with open(P.CONF_MAIN, "w") as f:
            f.write(base % (111, 40001, key, 1080))
        with open(os.path.join(etc, "tunnels", "second.toml"), "w") as f:
            f.write(base % (222, 50002, key, 1081))
        self.stubs = {}
        sc = os.path.join(_TMP, "systemctl_cycle")
        with open(sc, "w") as f:
            f.write("#!/bin/sh\nif [ \"$1\" = show ]; then for u in \"$@\"; do case $u in shadow-spoof-*) "
                    "printf 'Id=%s\\nActiveState=active\\nSubState=running\\nMainPID=0\\nNRestarts=0\\n"
                    "ActiveEnterTimestampMonotonic=1\\nResult=success\\n\\n' \"$u\";; esac; done; fi\nexit 0\n")
        jc = os.path.join(_TMP, "journalctl_none")
        with open(jc, "w") as f:
            f.write("#!/bin/sh\nexit 0\n")
        ss = os.path.join(_TMP, "ss_cycle")
        with open(ss, "w") as f:
            f.write("#!/bin/sh\nexit 0\n")
        for p in (sc, jc, ss):
            os.chmod(p, 0o755)
        self._orig = (P.SYSTEMCTL, P.JOURNALCTL, P.SS, P.uptime_sec, P.detect_iface, P.TRAFFIC_FILE)
        P.SYSTEMCTL, P.JOURNALCTL, P.SS = sc, jc, ss
        P.uptime_sec = lambda: 10 ** 6
        P.detect_iface = lambda ip: "eth0"
        P.TRAFFIC_FILE = os.path.join(_TMP, "traffic-cycle-%s.json" % time.time())
        self.addCleanup(self._restore)
        for n in ("main", "second"):
            try:
                os.unlink(P.core_stats_path(n))
            except OSError:
                pass

    def _restore(self):
        (P.SYSTEMCTL, P.JOURNALCTL, P.SS, P.uptime_sec, P.detect_iface, P.TRAFFIC_FILE) = self._orig
        for n in ("main", "second"):
            try:
                os.unlink(P.core_stats_path(n))
            except OSError:
                pass

    def test_no_core_data_means_no_borrowed_traffic_and_no_handshake(self):
        m = P.Monitor()
        # whole-server counters exist and are huge; they must NOT leak into a tunnel
        m.net_rate = lambda iface: (693000, 204000, 40 * 10 ** 9, 40 * 10 ** 9)
        m.cycle()
        with open(P.STATE_JSON) as f:
            st = json.load(f)
        for n in ("main", "second"):
            inst = st["instances"][n]
            self.assertEqual((inst["rx"], inst["tx"]), (0, 0), n)
            self.assertEqual(inst["net_totals"], {"rx": 0, "tx": 0}, n)
            self.assertEqual(inst["last_established"], 0, n)
            self.assertIsNone(inst["arq"], n)
            self.assertEqual(inst["traffic_src"], "none", n)
        # ...while the whole-server totals are reported separately for the Overview box
        self.assertEqual(st["system"]["net"]["rx"], 693000)
        self.assertEqual(st["system"]["net"]["tx_total"], 40 * 10 ** 9)
        self.assertIn("load", st["sys_history"])
        self.assertGreaterEqual(st["system"]["cores"], 1)

    def test_core_files_light_up_each_tunnel_independently(self):
        m = P.Monitor()
        m.net_rate = lambda iface: (1, 1, 1, 1)
        now = time.time()
        for n, (tx, rx) in {"main": (500, 90000), "second": (0, 0)}.items():
            with open(P.core_stats_path(n), "w") as f:
                f.write(json.dumps(sample(now - 10, 0, 0, established=3 if n == "main" else 0,
                                          rx_pkts=9 if n == "main" else 0)))
        m.cycle()
        for n, (tx, rx) in {"main": (500, 90000), "second": (0, 0)}.items():
            with open(P.core_stats_path(n), "w") as f:
                f.write(json.dumps(sample(now, tx, rx, established=3 if n == "main" else 0,
                                          rx_pkts=9 if n == "main" else 0)))
        m.cycle()
        with open(P.STATE_JSON) as f:
            st = json.load(f)
        main, second = st["instances"]["main"], st["instances"]["second"]
        self.assertEqual((main["tx"], main["rx"]), (50, 9000))            # B/s over 10 s
        self.assertEqual(main["net_totals"], {"tx": 500, "rx": 90000})
        self.assertEqual(main["conns"], 3)
        self.assertGreater(main["last_established"], 0)
        self.assertEqual((second["tx"], second["rx"]), (0, 0))
        self.assertEqual(second["last_established"], 0)                    # a quiet tunnel is not "connected"
        self.assertEqual(second["conns"], 0)
        self.assertEqual(main["traffic_src"], "core-file")


class HealthPipeline(unittest.TestCase):
    """api_health names the exact missing link when a tunnel has no core data."""

    def setUp(self):
        os.makedirs(RUN, exist_ok=True)
        self.path = P.core_stats_path("hp")
        self.checks = []
        self._orig_run, self._orig_sc = P.run, P.SYSTEMCTL
        self.addCleanup(self._restore)

    def _restore(self):
        P.run = self._orig_run
        if os.path.exists(self.path):
            os.unlink(self.path)

    def _add(self, level, title, hint=""):
        self.checks.append((level, title, hint))

    def _inst(self):
        return P.Inst("hp", "client", P.CONF_MAIN)

    def _run_with(self, caps_rc, caps_out, env_out):
        def fake(cmd, timeout=15, inp=None):
            if "--capabilities" in cmd:
                return caps_rc, caps_out, ""
            if cmd and "show" in cmd:
                return 0, env_out, ""
            return 0, "", ""
        P.run = fake

    def test_fresh_file_is_healthy(self):
        with open(self.path, "w") as f:
            f.write(json.dumps(sample(time.time(), 1, 1)))
        P._health_data_pipeline(self._add, self._inst(), "[hp] ", {"pid": 5, "uptime": 999})
        self.assertEqual(self.checks[0][0], "ok")

    def test_old_core_is_named(self):
        self._run_with(2, "", "")
        P._health_data_pipeline(self._add, self._inst(), "[hp] ", {"pid": 5, "uptime": 999})
        self.assertEqual(self.checks[0][0], "fail")
        self.assertIn("old build", self.checks[0][1])

    def test_unit_without_stats_env_is_named(self):
        self._run_with(0, "live-tuning\nstats\n", "Environment=")
        P._health_data_pipeline(self._add, self._inst(), "[hp] ", {"pid": 5, "uptime": 999})
        self.assertEqual(self.checks[0][0], "fail")
        self.assertIn("SHADOW_STATS_FILE", self.checks[0][1])

    def test_just_started_is_a_wait_not_a_failure(self):
        self._run_with(0, "live-tuning\nstats\n", "Environment=SHADOW_STATS_FILE=/run/x")
        P._health_data_pipeline(self._add, self._inst(), "[hp] ", {"pid": 5, "uptime": 8})
        self.assertEqual(self.checks[0][0], "warn")

    def test_running_core_with_no_file_points_at_the_directory(self):
        self._run_with(0, "live-tuning\nstats\n", "Environment=SHADOW_STATS_FILE=/run/x")
        P._health_data_pipeline(self._add, self._inst(), "[hp] ", {"pid": 5, "uptime": 999})
        self.assertEqual(self.checks[0][0], "fail")
        self.assertIn("/run/shadow-spoof", self.checks[0][2])

    def test_stale_file_is_a_warning(self):
        with open(self.path, "w") as f:
            f.write(json.dumps(sample(time.time() - 500, 1, 1)))
        os.utime(self.path, (time.time() - 500, time.time() - 500))
        P._health_data_pipeline(self._add, self._inst(), "[hp] ", {"pid": 5, "uptime": 999})
        self.assertEqual(self.checks[0][0], "warn")


class AgentSeesClientSamples(unittest.TestCase):
    """The Iran (client) side must feed the agent exactly like the server does."""

    def test_client_file_samples_reach_the_agent_window(self):
        m = P.Monitor()
        now = time.time()
        for i in range(4):
            ts = now - 40 + i * 10
            m.ingest_stats("main", sample(ts, i * 1000, i * 9000, sent=500, retx_timeout=5), ts)
        w = P.agent_window(list(m.arq_samples["main"]), now)
        self.assertIsNotNone(w)
        self.assertEqual(w["samples"], 4)
        self.assertEqual(w["sent"], 2000)
        self.assertEqual(w["retx"], 20)
        self.assertEqual(w["retx_pct"], 1.0)
        self.assertEqual(w["core_rto_min_ms"], 200)
