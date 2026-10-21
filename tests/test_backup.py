"""Local backup copies: the CLI keeps only the newest N (the old code never deleted any), local copies can be
switched off (panel download / Telegram stay), and the panel manages the setting."""
import os
import re
import shutil
import subprocess
import tempfile
import time
import unittest

from test_agent import P, ROOT


def fn(name):
    src = open(os.path.join(ROOT, "install.sh"), encoding="utf-8").read()
    m = re.search(r"^%s\(\) \{.*?^\}\n" % re.escape(name), src, re.S | re.M)
    assert m, name
    return m.group(0)


class Cli(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.d, True)
        self.etc = os.path.join(self.d, "etc-shadow-split")
        self.bk = os.path.join(self.d, "root")
        os.makedirs(self.etc)
        os.makedirs(self.bk)
        open(os.path.join(self.etc, "config.toml"), "w").write("x = 1\n")
        open(os.path.join(self.bk, "shadow-spoof-backup-1.tar.gz"), "w").write("other product")   # must never be touched

    def old(self, n):
        for i in range(n):
            p = os.path.join(self.bk, "shadow-split-backup-2026-01-%02d-000000.tar.gz" % (i + 1))
            open(p, "w").write("old")
            os.utime(p, (1_700_000_000 + i * 100, 1_700_000_000 + i * 100))

    def conf(self, text):
        open(os.path.join(self.etc, "backup.conf"), "w").write(text)

    def run_sh(self, call):
        script = "set -u\ndie(){ echo \"$*\" >&2; exit 1; }\n%s\n%s\n%s\n%s\n%s\n%s\n" % (
            fn("backup_conf"), fn("backup_prune"), fn("cmd_backup"), fn("auto_backup"), "ETC=%s; BACKUP_DIR=%s" % (self.etc, self.bk), call)
        p = subprocess.run(["bash", "-c", script], capture_output=True, text=True, timeout=60)
        return p.returncode, p.stdout, p.stderr

    def names(self):
        return sorted(os.listdir(self.bk))

    def test_default_keeps_the_newest_three_and_never_touches_other_files(self):
        self.old(6)
        rc, out, err = self.run_sh("cmd_backup")
        self.assertEqual(rc, 0, err)
        mine = [n for n in self.names() if n.startswith("shadow-split-backup-")]
        self.assertEqual(len(mine), 3)
        self.assertIn(os.path.basename(out.strip()), mine)               # the new one survives
        self.assertIn("shadow-spoof-backup-1.tar.gz", self.names())       # the other product's file is untouched

    def test_keep_comes_from_the_config_file(self):
        self.old(6)
        self.conf("local=1\nkeep=1\n")
        self.run_sh("cmd_backup")
        self.assertEqual(len([n for n in self.names() if n.startswith("shadow-split-backup-")]), 1)

    def test_an_explicit_file_is_written_without_pruning(self):
        self.old(5)
        target = os.path.join(self.d, "mine.tar.gz")
        rc, out, err = self.run_sh("cmd_backup %s" % target)
        self.assertEqual(rc, 0, err)
        self.assertTrue(os.path.exists(target))
        self.assertEqual(len([n for n in self.names() if n.startswith("shadow-split-backup-")]), 5)

    def test_local_off_refuses_the_default_backup_and_skips_the_automatic_one(self):
        self.old(2)
        self.conf("local=0\nkeep=3\n")
        rc, out, err = self.run_sh("cmd_backup")
        self.assertNotEqual(rc, 0)
        self.assertIn("off", err)
        rc, out, err = self.run_sh("auto_backup 'Backing up first'")
        self.assertEqual(rc, 0)
        self.assertIn("off", err)
        self.assertEqual(len([n for n in self.names() if n.startswith("shadow-split-backup-")]), 2)   # nothing new, nothing deleted

    def test_prune_flag_applies_the_policy_and_with_local_off_removes_all_of_ours(self):
        self.old(5)
        rc, out, err = self.run_sh("cmd_backup --prune")
        self.assertEqual(rc, 0, err)
        self.assertEqual(len([n for n in self.names() if n.startswith("shadow-split-backup-")]), 3)
        self.assertIn("removed 2", out + err)
        self.conf("local=0\n")
        self.run_sh("cmd_backup --prune")
        self.assertEqual([n for n in self.names() if n.startswith("shadow-split-backup-")], [])
        self.assertIn("shadow-spoof-backup-1.tar.gz", self.names())

    def test_automatic_backup_when_on_writes_and_prunes(self):
        self.old(4)
        rc, out, err = self.run_sh("auto_backup 'Backing up first'")
        self.assertEqual(rc, 0, err)
        self.assertIn("Backing up first", err)
        self.assertEqual(len([n for n in self.names() if n.startswith("shadow-split-backup-")]), 3)


class Panel(unittest.TestCase):
    def setUp(self):
        d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, d, True)
        self.keys = ("BACKUP_CONF", "BACKUP_DIR")
        self.o = {k: getattr(P, k, None) for k in self.keys}
        self.addCleanup(lambda: [setattr(P, k, v) for k, v in self.o.items()])
        P.BACKUP_CONF = os.path.join(d, "backup.conf")
        P.BACKUP_DIR = os.path.join(d, "root")
        os.makedirs(P.BACKUP_DIR)

    class Req(object):
        def __init__(self, j=None):
            self.json = j or {}
            self.query = {}

    def test_defaults_and_roundtrip(self):
        r = P.api_backup_settings_get(self.Req())
        self.assertEqual((r["local"], r["keep"], r["files"]), (True, 3, []))
        r = P.api_backup_settings_set(self.Req({"local": False, "keep": 5}))
        self.assertEqual((r["local"], r["keep"]), (False, 5))
        self.assertEqual(open(P.BACKUP_CONF).read(), "local=0\nkeep=5\n")
        self.assertEqual(P.api_backup_settings_get(self.Req())["local"], False)

    def test_validation(self):
        for bad in ({"keep": 0}, {"keep": 99}, {"keep": "x"}):
            with self.assertRaises(P.ApiError):
                P.api_backup_settings_set(self.Req(bad))

    def test_lists_only_our_files_newest_first_with_a_total(self):
        for n, t in (("shadow-split-backup-a.tar.gz", 100), ("shadow-split-backup-b.tar.gz", 200), ("shadow-spoof-backup-z.tar.gz", 300), ("notes.txt", 400)):
            p = os.path.join(P.BACKUP_DIR, n)
            open(p, "w").write("x" * 10)
            os.utime(p, (t, t))
        r = P.api_backup_settings_get(self.Req())
        self.assertEqual([f["name"] for f in r["files"]], ["shadow-split-backup-b.tar.gz", "shadow-split-backup-a.tar.gz"])
        self.assertEqual(r["total"], 20)

    def test_prune_runs_the_cli_outside_the_panels_sandbox(self):
        seen = []
        old = P.run
        P.run = lambda cmd, **k: (seen.append(cmd), (0, "removed 2", ""))[1]
        self.addCleanup(lambda: setattr(P, "run", old))
        r = P.api_backup_prune(self.Req())
        self.assertTrue(r["ok"])
        self.assertIn("systemd-run", seen[0][0])
        self.assertEqual(seen[0][-2:], ["backup", "--prune"])


if __name__ == "__main__":
    unittest.main()
