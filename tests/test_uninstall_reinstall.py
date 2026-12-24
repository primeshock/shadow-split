"""Regression tests for CLI uninstallation, broken-install recovery, reinstall, and backup restore."""
import io
import os
import re
import shutil
import subprocess
import tarfile
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def extract_shadowsplitctl():
    with open(os.path.join(ROOT, "install.sh"), encoding="utf-8") as fh:
        src = fh.read()
    m = re.search(r'cat >"\$SHADOWCTL\.new" <<\'SHADOWCTL_EOF\'\n(.*?)\nSHADOWCTL_EOF', src, re.S)
    assert m, "SHADOWCTL_EOF block not found in install.sh"
    return m.group(1)


class TestUninstallAndRestore(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="ss-uninst-")
        self.addCleanup(shutil.rmtree, self.root, True)
        self.ctl = os.path.join(self.root, "bin", "shadowsplitctl")
        self.log = os.path.join(self.root, "systemctl.log")
        self.stub_sc = os.path.join(self.root, "stub_systemctl")
        with open(self.stub_sc, "w", encoding="utf-8") as f:
            f.write(
                '#!/bin/bash\n'
                f'echo "$@" >> "{self.log}"\n'
                'if [[ $1 == list-units ]]; then\n'
                '  case "$*" in\n'
                '    *spoof*) echo "shadow-spoof-server.service loaded active running" ;;\n'  # upstream-compat
                '    *split*@*)\n'
                '      echo "shadow-split-client@extra.service loaded failed failed"\n'
                '      echo "shadow-split-bridge@wg1.service loaded active running"\n'
                '      echo "shadow-split-bridge-socks@wg1.socket loaded active listening"\n'
                '      ;;\n'
                '  esac\n'
                'elif [[ $1 == list-unit-files ]]; then\n'
                '  echo "shadow-split-client@stopped.service enabled"\n'
                'fi\n'
                'exit 0\n'
            )
        os.chmod(self.stub_sc, 0o755)
        self._seed_install()

    def _seed_install(self, with_role=True):
        r = self.root
        for d in (
            "etc/shadow-split/tunnels",
            "etc/shadow-split/bridges/wg1",
            "etc/shadow-spoof",  # upstream-compat
            "var/lib/shadow-split/monitor",
            "lib/shadow-split/bridge",
            "bin",
            "run/shadow-split/bridge",
            "etc/netns/ssb-wg1",
            "etc/tmpfiles.d",
            "unit/shadow-split-client.service.d",
            "unit/shadow-split-client@extra.service.d",
            "unit/shadow-split-bridge-socks@wg1.socket.d",
            "unit/multi-user.target.wants",
            "unit/sockets.target.wants",
        ):
            os.makedirs(os.path.join(r, d), exist_ok=True)
        with open(self.ctl, "w", encoding="utf-8") as f:
            f.write(extract_shadowsplitctl())
        os.chmod(self.ctl, 0o755)
        for u in (
            "shadow-split-client.service",
            "shadow-split-client@.service",
            "shadow-split-panel.service",
            "shadow-split-monitor.service",
            "shadow-split-bridge@.service",
            "shadow-split-bridge-socks@.socket",
            "shadow-split-bridge-socks@.service",
            "shadow-spoof-server.service",  # upstream-compat
        ):
            with open(os.path.join(r, "unit", u), "w") as f:
                f.write("[Unit]\n")
        # Symlink in multi-user.target.wants for an enabled-but-stopped instance
        wlink = os.path.join(r, "unit/multi-user.target.wants/shadow-split-client@stopped.service")
        if not os.path.lexists(wlink):
            os.symlink("../shadow-split-client@.service", wlink)
        for b in ("shadow-split-client", "shadow-split-server", "shadow-split-socksd", "shadowsplit", "shadow-spoof-server"):  # upstream-compat
            with open(os.path.join(r, "bin", b), "w") as f:
                f.write("#!/bin/sh\n")
        if with_role:
            with open(os.path.join(r, "etc/shadow-split/role"), "w") as f:
                f.write("client\n")
        with open(os.path.join(r, "etc/shadow-split/config.toml"), "w") as f:
            f.write('real_ip = "198.51.100.1"\n')
        with open(os.path.join(r, "etc/shadow-split/tunnels/extra.toml"), "w") as f:
            f.write('real_ip = "198.51.100.1"\n')
        with open(os.path.join(r, "etc/shadow-spoof/config.toml"), "w") as f:  # upstream-compat
            f.write('real_ip = "203.0.113.9"\n')
        with open(os.path.join(r, "etc/tmpfiles.d/shadow-split.conf"), "w") as f:
            f.write("d /run/shadow-split 0755 root shadow-split -\n")
        with open(os.path.join(r, "etc/netns/ssb-wg1/resolv.conf"), "w") as f:
            f.write("nameserver 1.1.1.1\n")

    def _env(self):
        r = self.root
        # Fake EUID=0 check bypassed by invoking bash function or running as current user:
        # shadowsplitctl checks EUID!=0, so we strip that guard only when running unprivileged in test.
        return dict(
            os.environ,
            SHADOW_ETC_DIR=r + "/etc/shadow-split",
            SHADOW_STATE_DIR=r + "/var/lib/shadow-split",
            SHADOW_LIB_DIR=r + "/lib/shadow-split",
            SHADOW_BIN_DIR=r + "/bin",
            SHADOW_RUN_DIR=r + "/run/shadow-split",
            SHADOW_UNIT_DIR=r + "/unit",
            SHADOW_BACKUP_DIR=r + "/backups",
            SHADOW_FOREIGN_ETC=r + "/etc/shadow-spoof",  # upstream-compat
            SHADOW_NETNS_ETC=r + "/etc/netns",
            SHADOW_TMPFILES=r + "/etc/tmpfiles.d/shadow-split.conf",
            PATH=os.path.dirname(self.stub_sc) + ":" + os.environ.get("PATH", ""),
        )

    def _run_ctl(self, args, stdin_text=None):
        # Run extracted shadowsplitctl with EUID check neutralized for unprivileged test user,
        # preserving `set -Eeuo pipefail` verbatim!
        txt = open(self.ctl, encoding="utf-8").read()
        txt = txt.replace('if [[ $EUID -ne 0 ]]; then', 'if false; then')
        txt = txt.replace('SYSTEMCTL=$(command -v systemctl 2>/dev/null || echo systemctl)', f'SYSTEMCTL="{self.stub_sc}"')
        script = os.path.join(self.root, "ctl_run.sh")
        with open(script, "w", encoding="utf-8") as f:
            f.write(txt)
        os.chmod(script, 0o755)
        p = subprocess.run(
            ["bash", script] + list(args),
            env=self._env(),
            input=stdin_text,
            capture_output=True, text=True, timeout=30,
        )
        return p.returncode, p.stdout + p.stderr

    def test_full_uninstall_removes_all_shadowsplit_and_bridge_artifacts_and_preserves_foreign(self):
        rc, out = self._run_ctl(["uninstall", "-y"])
        self.assertEqual(rc, 0, out)
        self.assertIn("The other product is untouched.", out)
        r = self.root
        for gone in (
            "etc/shadow-split",
            "var/lib/shadow-split",
            "lib/shadow-split",
            "run/shadow-split",
            "bin/shadow-split-client",
            "bin/shadow-split-socksd",
            "bin/shadowsplit",
            "bin/shadowsplitctl",
            "etc/tmpfiles.d/shadow-split.conf",
            "etc/netns/ssb-wg1",
            "unit/shadow-split-client.service",
            "unit/shadow-split-bridge@.service",
            "unit/shadow-split-bridge-socks@.socket",
            "unit/shadow-split-client@extra.service.d",
            "unit/shadow-split-bridge-socks@wg1.socket.d",
            "unit/multi-user.target.wants/shadow-split-client@stopped.service",
        ):
            self.assertFalse(os.path.lexists(os.path.join(r, gone)), "leftover: " + gone)
        # Foreign product untouched
        self.assertTrue(os.path.exists(os.path.join(r, "etc/shadow-spoof/config.toml")))  # upstream-compat
        self.assertTrue(os.path.exists(os.path.join(r, "unit/shadow-spoof-server.service")))  # upstream-compat
        self.assertTrue(os.path.exists(os.path.join(r, "bin/shadow-spoof-server")))  # upstream-compat
        calls = open(self.log, encoding="utf-8").read()
        self.assertIn("disable --now shadow-split-client@extra.service", calls)
        self.assertIn("disable --now shadow-split-client@stopped.service", calls)
        self.assertIn("disable --now shadow-split-bridge@wg1.service", calls)
        self.assertIn("reset-failed shadow-split-*", calls)

        # Reinstallation after uninstall works cleanly
        self._seed_install(with_role=True)
        rc2, out2 = self._run_ctl(["uninstall", "--dry-run"])
        self.assertEqual(rc2, 0, out2)
        self.assertIn("shadow-split-bridge@.service", out2)

    def test_uninstall_succeeds_even_when_role_file_is_missing(self):
        os.unlink(os.path.join(self.root, "etc/shadow-split/role"))
        rc, out = self._run_ctl(["uninstall", "-y"])
        self.assertEqual(rc, 0, out)
        self.assertFalse(os.path.exists(os.path.join(self.root, "etc/shadow-split")))

    def test_uninstall_confirmation_accepts_piped_yes_and_rejects_no(self):
        rc_no, _ = self._run_ctl(["uninstall"], stdin_text="no\n")
        self.assertNotEqual(rc_no, 0)
        self.assertTrue(os.path.exists(os.path.join(self.root, "etc/shadow-split/config.toml")))
        rc_yes, out_yes = self._run_ctl(["uninstall"], stdin_text="YES\n")
        self.assertEqual(rc_yes, 0, out_yes)
        self.assertFalse(os.path.exists(os.path.join(self.root, "etc/shadow-split")))

    def test_restore_handles_root_level_panel_backup_without_wiping_etc(self):
        # Create a panel/Telegram-style backup tarball (files at root + tunnels/ subdir)
        os.makedirs(os.path.join(self.root, "backups"), exist_ok=True)
        bk = os.path.join(self.root, "panel-backup.tar.gz")
        with tarfile.open(bk, "w:gz") as tf:
            for name, content in (
                ("config.toml", b'real_ip = "198.51.100.99"\n'),
                ("role", b"client\n"),
                ("panel.json", b'{"port": 7788}\n'),
                ("tunnels/b.toml", b'real_ip = "198.51.100.99"\n'),
            ):
                ti = tarfile.TarInfo(name)
                ti.size = len(content)
                tf.addfile(ti, io.BytesIO(content))
        rc, out = self._run_ctl(["restore", bk])
        self.assertEqual(rc, 0, out)
        # Previously this wiped config.toml/role/panel.json and replaced /etc/shadow-split with tunnels/!
        self.assertIn("198.51.100.99", open(os.path.join(self.root, "etc/shadow-split/config.toml")).read())
        self.assertEqual(open(os.path.join(self.root, "etc/shadow-split/role")).read().strip(), "client")
        self.assertTrue(os.path.isfile(os.path.join(self.root, "etc/shadow-split/panel.json")))
        self.assertTrue(os.path.isfile(os.path.join(self.root, "etc/shadow-split/tunnels/b.toml")))


if __name__ == "__main__":
    unittest.main()
