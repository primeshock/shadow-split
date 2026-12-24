"""Shadow Split next to an installed Shadow Spoof: no shared names, no port / ICMP-id collisions, and an
uninstall that removes only the fork's own files and leaves the other product byte-for-byte untouched.
Everything runs in a fake root (no systemd, no raw sockets)."""
import hashlib
import json
import os
import re
import secrets
import shutil
import subprocess
import tempfile
import unittest

from test_agent import P, ROOT

FOREIGN = "upstream-compat"      # marker for lines that deliberately name the other product
LEGACY = ("shadow-spoof", "shadow_spoof", "Shadow Spoof", "shadowtun", "cs_session", "candy-spoof", "candyspoof")


def tree_hash(path):
    h = hashlib.sha256()
    for dp, dn, fn in sorted(os.walk(path)):
        dn.sort()
        for f in sorted(fn):
            p = os.path.join(dp, f)
            h.update(os.path.relpath(p, path).encode())
            h.update(open(p, "rb").read())
    return h.hexdigest()


def make_foreign(root, data_port=4000, icmp="0x4321", socks=1080, panel=7777):
    etc = os.path.join(root, "etc", "shadow-spoof")
    os.makedirs(os.path.join(etc, "tunnels"))
    open(os.path.join(etc, "role"), "w").write("server\n")
    open(os.path.join(etc, "config.toml"), "w").write(
        'data_port = %d\nicmp_id = %s\nsocks5_port = %d\npre_shared_key = "%s"\n' % (data_port, icmp, socks, "ab" * 32))
    open(os.path.join(etc, "tunnels", "b.toml"), "w").write('data_port = 4100\nicmp_id = 77\nsocks5_port = 1090\n')
    open(os.path.join(etc, "panel.json"), "w").write(json.dumps({"port": panel}))
    return etc


class FI(object):
    def __init__(self, name="main", role="client", **kw):
        self.name, self.role, self.kw = name, role, kw
        self.unit = "shadow-split-%s.service" % role

    def cfg(self):
        c = {"data_port": 51921, "icmp_id": 21331, "socks5_port": 1085}
        c.update(self.kw)
        return c


class TestLint(unittest.TestCase):
    def test_no_legacy_literal_outside_the_marked_compat_lines(self):
        bad = []
        for rel in ("install.sh", "core/src", "core/Cargo.toml", "core/config", "tests"):
            top = os.path.join(ROOT, rel)
            files = [top] if os.path.isfile(top) else [os.path.join(d, f) for d, _, fs in os.walk(top) for f in fs]
            for p in files:
                if not p.endswith((".sh", ".rs", ".toml", ".py")) or p.endswith(("test_coexist.py", "test_backup.py")):
                    continue
                for n, line in enumerate(open(p, encoding="utf-8", errors="replace").read().splitlines(), 1):
                    if any(w in line for w in LEGACY) and FOREIGN not in line:
                        bad.append("%s:%d: %s" % (os.path.relpath(p, ROOT), n, line.strip()[:90]))
        self.assertEqual(bad, [], "legacy names left in the fork:\n" + "\n".join(bad[:15]))

    def test_cookie_and_units_are_the_forks(self):
        src = open(os.path.join(ROOT, "install.sh"), encoding="utf-8").read()
        self.assertIn("shadow_split_session", src)
        self.assertNotIn("cs_session", src)
        rw = re.findall(r"ReadWritePaths=([^\n]*)", src)
        self.assertTrue(rw)
        for line in rw:
            self.assertNotIn("spoof", line)
        self.assertNotIn("migrate_legacy", src, "the fork must never migrate or touch another product's install")


class TestCollisions(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.root, True)
        self.etc = make_foreign(self.root)
        os.environ["SHADOW_FOREIGN_ETC"] = self.etc
        self.addCleanup(os.environ.pop, "SHADOW_FOREIGN_ETC", None)

    def test_foreign_values_are_read_without_writing(self):
        before = tree_hash(self.etc)
        fu = P.foreign_used()
        self.assertEqual(fu["data_port"], {4000, 4100})
        self.assertEqual(fu["icmp_id"], {0x4321, 77})
        self.assertEqual(fu["socks5_port"], {1080, 1090})
        self.assertIn(7777, fu["panel"])
        self.assertEqual(tree_hash(self.etc), before)

    def test_forced_collision_is_refused_with_a_clear_message(self):
        o = (P.instances, P.port_listening, P.detect_iface)
        P.instances, P.port_listening, P.detect_iface = (lambda: []), (lambda *a, **k: False), (lambda ip: "eth0")
        try:
            base = {"real_ip": "10.0.0.1", "peer_real_ip": "203.0.113.5", "spoofed_ip": "8.8.4.4", "peer_spoofed_ip": "1.2.3.4",
                    "data_port": 51921, "icmp_id": 21331, "socks5_port": 1085, "pre_shared_key": "cd" * 32}
            _, errs = P.validate("client", dict(base), "main", None)
            self.assertFalse(errs, errs)
            for k, v in (("data_port", 4000), ("data_port", 4100), ("icmp_id", 0x4321), ("socks5_port", 1080)):
                _, errs = P.validate("client", dict(base, **{k: v}), "main", None)
                self.assertIn(k, errs, (k, v))
                self.assertIn("another install", errs[k])
        finally:
            P.instances, P.port_listening, P.detect_iface = o

    def test_default_picker_avoids_the_other_products_values(self):
        o = (P.instances, P.port_listening)
        P.instances, P.port_listening = (lambda: []), (lambda *a, **k: False)
        orig = secrets.randbelow
        try:
            # make the picker land on a foreign port first, many times: it must still end up elsewhere
            seq = iter([4000 - 20000, 4100 - 20000, 1080 - 20000] * 50)
            secrets.randbelow = lambda n: next(seq, 12345) if n == 45001 else orig(n)
            dp, icmp, sk = P.suggest_tunnel_defaults()
            fu = P.foreign_used()
            self.assertNotIn(dp, fu["data_port"])
            self.assertNotIn(sk, fu["socks5_port"] | {dp})
            self.assertNotIn(icmp, fu["icmp_id"])
        finally:
            secrets.randbelow = orig
            P.instances, P.port_listening = o

    def test_health_flags_a_collision_that_appears_later(self):
        out = []
        P._health_foreign(lambda level, title, hint="", code=None, args=None: out.append((level, title)),
                          [FI("main", data_port=4000), FI("b", icmp_id=77), FI("c")])
        levels = [lv for lv, _ in out]
        self.assertEqual(levels.count("fail"), 2)
        self.assertTrue(any("another install" in t for _, t in out))
        self.assertTrue(any(lv == "ok" and "not modified" in t for lv, t in out))

    def test_nothing_foreign_means_no_checks(self):
        os.environ["SHADOW_FOREIGN_ETC"] = os.path.join(self.root, "absent")
        out = []
        P._health_foreign(lambda *a, **k: out.append(a), [FI()])
        self.assertEqual(out, [])


def function_text(name):
    src = open(os.path.join(ROOT, "install.sh"), encoding="utf-8").read()
    m = re.search(r"^%s\(\) \{.*?^\}\n" % re.escape(name), src, re.S | re.M)
    assert m, name
    return m.group(0)


class TestUninstall(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.root, True)
        r = self.root
        for d in ("etc/shadow-split/tunnels", "var/lib/shadow-split/src", "lib/shadow-split", "bin", "unit", "run/shadow-split", "unit/shadow-split-client@.service.d"):
            os.makedirs(os.path.join(r, d))
        self.foreign = make_foreign(r)
        os.makedirs(os.path.join(r, "unit"), exist_ok=True)
        for u in ("shadow-split-client.service", "shadow-split-client@.service", "shadow-split-panel.service", "shadow-split-monitor.service",
                  "shadow-split-watchdog.timer", "shadow-spoof-server.service", "shadow-spoof-panel.service"):
            open(os.path.join(r, "unit", u), "w").write("[Unit]\n")
        for b in ("shadow-split-client", "shadow-split-server", "shadowsplit", "shadow-spoof-server", "shadowtun"):
            open(os.path.join(r, "bin", b), "w").write("x")
        for f in ("etc/shadow-split/config.toml", "var/lib/shadow-split/src/a", "lib/shadow-split/shadow-panel.py", "etc/shadow-split/tunnels/b.toml"):
            open(os.path.join(r, f), "w").write("x")
        self.log = os.path.join(tempfile.mkdtemp(), "systemctl.log")
        self.addCleanup(shutil.rmtree, os.path.dirname(self.log), True)
        stub = os.path.join(r, "systemctl")
        open(stub, "w").write('#!/bin/bash\necho "$@" >> %s\nif [[ $1 == list-units ]]; then\n'
                              '  case "$*" in *spoof*) echo "shadow-spoof-server.service loaded active running";; *split*@*) echo "shadow-split-client@b.service loaded active running"; if [[ "$*" == *--plain* ]]; then echo "shadow-split-client@c.service loaded failed failed"; else echo "● shadow-split-client@c.service loaded failed failed"; fi;; esac\nfi\nexit 0\n' % self.log)
        os.chmod(stub, 0o755)
        self.stub = stub

    def run_fn(self, *args):
        r = self.root
        script = "set -u\nwarn(){ :; }\n%s\n%s\n%s\ncmd_uninstall %s\n" % (
            function_text("other_snapshot"), function_text("_sha_stdin"), function_text("cmd_uninstall"), " ".join(args))
        env = dict(os.environ, SYSTEMCTL=self.stub, UNIT_DIR=r + "/unit", ETC=r + "/etc/shadow-split", STATE=r + "/var/lib/shadow-split",
                   LIB=r + "/lib/shadow-split", BIN=r + "/bin", RUNDIR=r + "/run/shadow-split", LOCKFILE=r + "/lock", SHADOW_FOREIGN_ETC=self.foreign)
        p = subprocess.run(["bash", "-c", script], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)
        return p.returncode, p.stdout + p.stderr

    def exists(self, rel):
        return os.path.exists(os.path.join(self.root, rel))

    def test_dry_run_lists_only_fork_paths_and_removes_nothing(self):
        before = tree_hash(self.root)
        rc, out = self.run_fn("--dry-run")
        self.assertEqual(rc, 0, out)
        self.assertEqual(tree_hash(self.root), before)
        self.assertIn("shadow-split-client.service", out)
        self.assertIn("lib/shadow-split", out)
        listed = out.split("other product")[0]
        self.assertNotIn("shadow-spoof", listed.replace(self.foreign, ""))
        self.assertNotIn("shadowtun", listed)

    def test_confirmation_is_required(self):
        rc, out = self.run_fn()
        self.assertNotEqual(rc, 0)
        self.assertTrue(self.exists("etc/shadow-split/config.toml"))

    def test_removes_only_the_fork_and_the_other_product_is_identical(self):
        before = tree_hash(self.foreign)
        rc, out = self.run_fn("-y")
        self.assertEqual(rc, 0, out)
        self.assertEqual(tree_hash(self.foreign), before, "the other product's config changed")
        for gone in ("unit/shadow-split-client.service", "unit/shadow-split-panel.service", "unit/shadow-split-watchdog.timer",
                     "bin/shadow-split-client", "bin/shadowsplit", "etc/shadow-split", "var/lib/shadow-split", "lib/shadow-split"):
            self.assertFalse(self.exists(gone), gone)
        for kept in ("unit/shadow-spoof-server.service", "unit/shadow-spoof-panel.service", "bin/shadow-spoof-server", "bin/shadowtun"):
            self.assertTrue(self.exists(kept), kept)
        calls = open(self.log).read()
        self.assertNotIn("shadow-spoof-server.service\n", "".join(l + "\n" for l in calls.splitlines() if l.startswith(("disable", "stop"))))
        self.assertIn("disable --now shadow-split-client@b.service", calls)
        self.assertIn("disable --now shadow-split-client@c.service", calls)       # a failed unit is listed with a bullet unless --plain
        self.assertIn("daemon-reload", calls)
        self.assertIn("config hash", out)               # the before/after proof is printed
        self.assertEqual(out.count(tree_hash(self.foreign)[:16]), 0)  # (hash is of files, printed form is the shell's own)

    def test_keep_config_keeps_config_and_state(self):
        rc, out = self.run_fn("-y", "--keep-config")
        self.assertEqual(rc, 0, out)
        self.assertTrue(self.exists("etc/shadow-split/config.toml"))
        self.assertTrue(self.exists("var/lib/shadow-split/src/a"))
        self.assertFalse(self.exists("lib/shadow-split"))


if __name__ == "__main__":
    unittest.main()
