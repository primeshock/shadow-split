"""Updating from a PRIVATE GitHub repo with a personal access token: it is stored 0600, goes to curl / git without
appearing in a command line, is used by the panel's version check, and is never returned or logged."""
import base64
import os
import re
import shutil
import stat
import subprocess
import tempfile
import unittest

from test_agent import P, ROOT

TOKEN = "ghp_" + "A1b2C3d4E5f6G7h8I9j0" * 2


def fn(name):
    src = open(os.path.join(ROOT, "install.sh"), encoding="utf-8").read()
    m = re.search(r"^%s\(\) \{.*?^\}\n" % re.escape(name), src, re.S | re.M)
    assert m, name
    return m.group(0)


class Sh(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.d, True)
        self.bin = os.path.join(self.d, "bin")
        self.etc = os.path.join(self.d, "etc")
        os.makedirs(self.bin)
        os.makedirs(self.etc)
        self.log = os.path.join(self.d, "calls.log")
        for tool in ("curl", "git"):
            p = os.path.join(self.bin, tool)
            open(p, "w").write('#!/bin/bash\n{ echo "ARGS: $*"; echo "ENV: ${GIT_CONFIG_COUNT-} ${GIT_CONFIG_KEY_0-} ${GIT_CONFIG_VALUE_0-}"; '
                               '[[ " $* " == *" -K - "* ]] && { echo -n "STDIN: "; cat; }; } >> %s\nexit 0\n' % self.log)
            os.chmod(p, 0o755)

    def run_sh(self, script, env=None):
        e = dict(os.environ, PATH=self.bin + ":" + os.environ["PATH"], **(env or {}))
        p = subprocess.run(["bash", "-c", "set -u\nETC=%s ETC_DIR=%s\n%s" % (self.etc, self.etc, script)], env=e, capture_output=True, text=True, timeout=30)
        return p.returncode, p.stdout, p.stderr

    def calls(self):
        return open(self.log).read() if os.path.exists(self.log) else ""

    def test_ctl_curl_sends_the_token_through_stdin_not_argv(self):
        open(os.path.join(self.etc, "update.token"), "w").write(TOKEN + "\n")
        rc, out, err = self.run_sh(fn("curl_gh") + '\ncurl_gh -fsSL https://raw.githubusercontent.com/x/y/master/install.sh')
        self.assertEqual(rc, 0, err)
        c = self.calls()
        self.assertIn("-K -", c)
        self.assertIn('header = "Authorization: Bearer %s"' % TOKEN, c)
        self.assertNotIn(TOKEN, "".join(l for l in c.splitlines() if l.startswith("ARGS")))

    def test_ctl_curl_is_plain_without_a_token(self):
        rc, out, err = self.run_sh(fn("curl_gh") + '\ncurl_gh -fsSL https://example.com/x')
        self.assertEqual(rc, 0, err)
        self.assertNotIn("-K -", self.calls())
        self.assertNotIn("Authorization", self.calls())

    def test_installer_git_gets_a_scoped_basic_header_through_the_environment(self):
        open(os.path.join(self.etc, "update.token"), "w").write(TOKEN + "\n")
        rc, out, err = self.run_sh(fn("gh_token") + "\n" + fn("git_auth") + "\ngit_auth clone --quiet https://github.com/x/y.git /tmp/z")
        self.assertEqual(rc, 0, err)
        c = self.calls()
        want = base64.b64encode(("x-access-token:" + TOKEN).encode()).decode()
        self.assertIn("http.https://github.com/.extraheader Authorization: Basic " + want, c)
        self.assertIn("ENV: 1 ", c)
        self.assertNotIn(TOKEN, "".join(l for l in c.splitlines() if l.startswith("ARGS")))

    def test_installer_git_is_untouched_without_a_token(self):
        rc, out, err = self.run_sh(fn("gh_token") + "\n" + fn("git_auth") + "\ngit_auth fetch origin")
        self.assertEqual(rc, 0, err)
        self.assertIn("ENV:   ", self.calls())
        self.assertNotIn("extraheader", self.calls())

    def test_a_token_given_in_the_environment_is_saved_0600_and_not_echoed(self):
        rc, out, err = self.run_sh(fn("gh_token") + "\n" + fn("persist_gh_token") + "\npersist_gh_token", {"SHADOW_GIT_TOKEN": TOKEN})
        self.assertEqual(rc, 0, err)
        f = os.path.join(self.etc, "update.token")
        self.assertEqual(open(f).read().strip(), TOKEN)
        self.assertEqual(stat.S_IMODE(os.stat(f).st_mode), 0o600)
        self.assertNotIn(TOKEN, out + err)


class PanelTok(unittest.TestCase):
    def setUp(self):
        d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, d, True)
        self.old = getattr(P, "UPDATE_TOKEN_FILE", None)
        P.UPDATE_TOKEN_FILE = os.path.join(d, "update.token")
        self.addCleanup(lambda: setattr(P, "UPDATE_TOKEN_FILE", self.old))
        self.save = P.save_panel({}) if False else None

    class Req(object):
        def __init__(self, j=None):
            self.json = j or {}
            self.query = {}

    def test_token_roundtrip_never_returns_it(self):
        P.save_panel({})
        r = P.api_update_settings_set(self.Req({"github_token": TOKEN}))
        self.assertTrue(r["has_token"])
        self.assertNotIn(TOKEN, repr(r))
        self.assertNotIn(TOKEN, repr(P.api_update_settings_get(self.Req())))
        self.assertEqual(open(P.UPDATE_TOKEN_FILE).read().strip(), TOKEN)
        self.assertEqual(stat.S_IMODE(os.stat(P.UPDATE_TOKEN_FILE).st_mode), 0o600)
        P.api_update_settings_set(self.Req({"via_tunnel": True}))                # other edits keep it
        self.assertTrue(P.api_update_settings_get(self.Req())["has_token"])
        r = P.api_update_settings_set(self.Req({"github_token": ""}))            # empty string clears
        self.assertFalse(r["has_token"])
        self.assertFalse(os.path.exists(P.UPDATE_TOKEN_FILE))

    def test_junk_tokens_are_rejected(self):
        for bad in ("short", "has space " + "x" * 30, "quote\"" + "x" * 30, "x" * 300):
            with self.assertRaises(P.ApiError):
                P.api_update_settings_set(self.Req({"github_token": bad}))

    def test_version_check_sends_the_token_and_explains_a_404(self):
        P.save_panel({})
        self.assertNotIn("Authorization", P._github_headers())
        P.api_update_settings_set(self.Req({"github_token": TOKEN}))
        self.assertEqual(P._github_headers()["Authorization"], "Bearer " + TOKEN)
        keys = ("_update_routes", "_github_get")
        old = {k: getattr(P, k) for k in keys}
        self.addCleanup(lambda: [setattr(P, k, v) for k, v in old.items()])
        P._update_routes = lambda: [("direct", None)]
        P._github_get = lambda spec, timeout=8: (404, b'{"message": "Not Found"}')
        sha, label, spec, err = P._latest_commit()
        self.assertEqual(sha, "")
        self.assertIn("token", err.lower())
        self.assertNotIn(TOKEN, err)


if __name__ == "__main__":
    unittest.main()
