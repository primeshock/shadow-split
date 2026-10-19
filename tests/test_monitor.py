"""Tests for the monitor's self-healing journal reader and non-colliding
tunnel-default suggestions."""
import os
import stat
import time
import unittest

from test_agent import P, _TMP

ETC = os.environ["SHADOW_ETC_DIR"]
STATE = os.environ["SHADOW_STATE_DIR"]


def _write(path, text, mode=0o755):
    with open(path, "w") as f:
        f.write(text)
    os.chmod(path, os.stat(path).st_mode | stat.S_IEXEC if mode & 0o111 else os.stat(path).st_mode)


class FakeJournalctl:
    """A journalctl stand-in that models the real option rules, including the
    systemd quirk seen on the Iran server: --since cannot be combined with any
    cursor option ("Please specify only one of --since=, --cursor=,
    --cursor-file=, and --after-cursor=") and exits 1."""

    def __init__(self, path, strict=True):
        self.path = path
        self.state = os.path.join(os.path.dirname(path), os.path.basename(path) + ".state")
        self.log = os.path.join(os.path.dirname(path), os.path.basename(path) + ".calls")
        for f in (self.state, self.log):
            if os.path.exists(f):
                os.unlink(f)
        with open(path, "w") as f:
            f.write(
                "#!/usr/bin/env python3\n"
                "import sys, time, json, os\n"
                "args = sys.argv[1:]\n"
                "open(%r, 'a').write(' '.join(args) + '\\n')\n"
                "pos = [a for a in args if a == '--since' or a.startswith(('--cursor', '--after-cursor', '--since='))]\n"
                "if len(pos) > 1 and %r:\n"
                "    sys.stderr.write('Please specify only one of --since=, --cursor=, --cursor-file=, and --after-cursor=.\\n')\n"
                "    sys.exit(1)\n"
                "seen = int(open(%r).read()) if os.path.exists(%r) else 0\n"
                "after = [a.split('=', 1)[1] for a in args if a.startswith('--after-cursor=')]\n"
                "if after and not after[0].startswith('s=ok'):\n"
                "    sys.stderr.write('Failed to seek to cursor: Cannot assign requested address\\n')\n"
                "    sys.exit(1)\n"
                "start = int(after[0].split('i=')[1]) if after else 0\n"
                "total = %d\n"
                "now = int(time.time() * 1e6)\n"
                "for i in range(start + 1, total + 1):\n"
                "    msg = ('[x INFO client] stats: tunnels=4 sent=10 retx_timeout=0 retx_nack=0 gave_up=0 rtt_samples=2 '\n"
                "           'srtt_ms=80.0 rttvar_ms=5.0 rto_min_ms=200 max_retries=8 interval_s=10 established=4 '\n"
                "           'rx_pkts=20 bytes_tx=500 bytes_rx=800 transport=spoof')\n"
                "    print(json.dumps({'MESSAGE': msg, '__REALTIME_TIMESTAMP': str(now), 'PRIORITY': '6',\n"
                "                      '_SYSTEMD_UNIT': 'shadow-split-client.service', '__CURSOR': 's=ok;i=%%d' %% i}))\n"
                % (self.log, bool(strict), self.state, self.state, 3)
            )
        os.chmod(path, 0o755)

    def calls(self):
        if not os.path.exists(self.log):
            return []
        with open(self.log) as f:
            return [l.strip() for l in f if l.strip()]


class JournalReader(unittest.TestCase):
    def setUp(self):
        os.makedirs(os.path.join(STATE, "monitor"), exist_ok=True)
        with open(os.path.join(ETC, "role"), "w") as f:
            f.write("client\n")
        self.jc = FakeJournalctl(os.path.join(_TMP, "journalctl_fake"))
        self._orig = P.JOURNALCTL
        P.JOURNALCTL = self.jc.path
        try:
            os.unlink(P.CURSOR_FILE)
        except OSError:
            pass
        self.addCleanup(lambda: setattr(P, "JOURNALCTL", self._orig))

    def test_never_combines_since_with_a_cursor_option(self):
        """The Iran regression: on that systemd the combined call fails every time."""
        m = P.Monitor()
        for _ in range(3):
            m.read_journal("client")
        for call in self.jc.calls():
            self.assertFalse("--since" in call and ("--cursor" in call or "--after-cursor" in call), call)
        self.assertEqual(m.jhealth.get("error"), "")

    def test_first_read_gets_lines_and_saves_a_cursor(self):
        m = P.Monitor()
        m.read_journal("client")
        self.assertEqual(m.jhealth["lines"], 3)
        self.assertTrue(m.last_est.get("main"))                 # handshake refreshed from rx_pkts
        self.assertEqual(P.read_text(P.CURSOR_FILE).strip(), "s=ok;i=3")

    def test_later_reads_continue_after_the_cursor_without_rereading(self):
        m = P.Monitor()
        m.read_journal("client")
        m.read_journal("client")
        self.assertEqual(m.jhealth["lines"], 0)                  # nothing new -> nothing re-counted
        self.assertTrue(self.jc.calls()[-1].endswith("--after-cursor=s=ok;i=3"))

    def test_a_cursor_journalctl_cannot_seek_to_is_recovered_immediately(self):
        m = P.Monitor()
        os.makedirs(os.path.dirname(P.CURSOR_FILE), exist_ok=True)
        with open(P.CURSOR_FILE, "w") as f:
            f.write("s=gone;i=9\n")                             # rotated away
        m.read_journal("client")
        self.assertEqual(m.jhealth["lines"], 3)                  # started over from --since
        self.assertEqual(P.read_text(P.CURSOR_FILE).strip(), "s=ok;i=3")

    def test_two_minutes_of_silence_resyncs_from_scratch(self):
        m = P.Monitor()
        m.read_journal("client")
        m.jhealth["lines_at"] = time.time() - 130
        m.read_journal("client")
        self.assertIn("--since", self.jc.calls()[-1])

    def test_a_single_empty_read_does_not_resync(self):
        m = P.Monitor()
        m.read_journal("client")
        m.read_journal("client")                                 # empty, but < 120 s since lines
        self.assertIn("--after-cursor", self.jc.calls()[-1])

    def test_garbage_in_the_cursor_file_is_ignored(self):
        m = P.Monitor()
        os.makedirs(os.path.dirname(P.CURSOR_FILE), exist_ok=True)
        with open(P.CURSOR_FILE, "w") as f:
            f.write("not a cursor with spaces\n")
        m.read_journal("client")
        self.assertIn("--since", self.jc.calls()[-1])
        self.assertEqual(m.jhealth["lines"], 3)


class TunnelDefaults(unittest.TestCase):
    def setUp(self):
        os.makedirs(os.path.join(ETC, "tunnels"), exist_ok=True)
        with open(os.path.join(ETC, "role"), "w") as f:
            f.write("client\n")
        key = "a" * 64
        with open(P.CONF_MAIN, "w") as f:
            f.write('transport="spoof"\nreal_ip="10.0.0.1"\npeer_real_ip="2.2.2.2"\n'
                    'spoofed_ip="8.8.8.8"\npeer_spoofed_ip="1.1.1.1"\ndata_port=40001\nicmp_id=111\n'
                    'pre_shared_key="%s"\ninterface="eth0"\nsocks5_port=1080\n' % key)
        ss = os.path.join(_TMP, "ss_none")
        with open(ss, "w") as f:
            f.write("#!/bin/sh\nexit 0\n")
        os.chmod(ss, 0o755)
        self._ss = P.SS
        P.SS = ss
        self.addCleanup(lambda: setattr(P, "SS", self._ss))

    def test_suggestions_never_collide_with_existing_tunnel(self):
        for _ in range(25):
            dp, icmp, sk = P.suggest_tunnel_defaults()
            self.assertTrue(20000 <= dp <= 65000 and 20000 <= sk <= 65000)
            self.assertTrue(1 <= icmp <= 65535)
            self.assertNotEqual(dp, 40001)
            self.assertNotEqual(icmp, 111)
            self.assertNotEqual(dp, sk)


if __name__ == "__main__":
    unittest.main()
