"""Regression & security tests for integrated ShadowBridge config parser (bridge/confparse.py)."""
import base64
import os
import sys
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

from bridge import confparse as CP

K1 = base64.b64encode(b"\x01" * 32).decode()
K2 = base64.b64encode(b"\x02" * 32).decode()

VALID_WG = """
[Interface]
PrivateKey = {k1}
Address = 10.66.66.2/32
DNS = 10.66.66.1
MTU = auto

[Peer]
PublicKey = {k2}
Endpoint = vpn.example.com.:51820
AllowedIPs = 0.0.0.0/0
""".format(k1=K1, k2=K2)

VALID_OVPN = """
client
dev tun0
proto udp
remote 198.51.100.10 1194 # primary EU gateway
script-security 2
up /etc/openvpn/update-resolv-conf
down /etc/openvpn/update-resolv-conf
redirect-gateway def1
inactive 300
ping-exit 60
cipher AES-256-CBC
<ca>
-----BEGIN CERTIFICATE-----
FAKECA
-----END CERTIFICATE-----
</ca>
"""


class TestWireGuardParser(unittest.TestCase):
    def test_valid_wg_auto_mtu_trailing_dot_and_default_keepalive(self):
        self.assertEqual(CP.detect_kind(VALID_WG), "wireguard")
        cfg = CP.parse_wireguard(VALID_WG)
        self.assertEqual(cfg.mtu, CP.DEFAULT_WG_MTU)
        self.assertEqual(cfg.peers[0].endpoint, "vpn.example.com:51820")
        self.assertEqual(cfg.peers[0].keepalive, CP.DEFAULT_WG_KEEPALIVE)
        self.assertIn("PersistentKeepalive = 25", cfg.setconf_text())

    def test_empty_address_rejected(self):
        bad = VALID_WG.replace("Address = 10.66.66.2/32", "Address = ")
        with self.assertRaises(CP.ConfigError) as ctx:
            CP.parse_wireguard(bad)
        self.assertIn("Address", str(ctx.exception))

    def test_quoted_values_and_ipv6_dns_warning_on_v4_only(self):
        txt = """
[Interface]
PrivateKey = "{k1}"
Address = 10.10.0.2/24
DNS = 1.1.1.1, 2606:4700:4700::1111

[Peer]
PublicKey = '{k2}'
Endpoint = "198.51.100.5:51820"
AllowedIPs = 10.0.0.0/8
""".format(k1=K1, k2=K2)
        cfg = CP.parse_wireguard(txt)
        self.assertEqual(cfg.dns, ["1.1.1.1"])
        self.assertTrue(any("IPv6 DNS" in w for w in cfg.warnings))
        self.assertTrue(any("0.0.0.0/0" in w for w in cfg.warnings))


class TestOpenVPNParser(unittest.TestCase):
    def test_provider_scripts_stripped_and_inline_comment_handled(self):
        self.assertEqual(CP.detect_kind(VALID_OVPN), "openvpn")
        cfg = CP.parse_openvpn(VALID_OVPN)
        self.assertEqual(cfg.remotes, ["198.51.100.10 1194"])
        self.assertEqual(cfg.legacy_cipher, "AES-256-CBC")
        self.assertFalse(cfg.has_data_ciphers)
        for dropped in ("script-security", "update-resolv-conf", "redirect-gateway", "inactive", "ping-exit"):
            self.assertNotIn(dropped, cfg.text)
        self.assertTrue(any("script-security" in w for w in cfg.warnings))

    def test_setenv_and_dangerous_directives_blocked(self):
        for bad_line in ("setenv PYTHONPATH /tmp/evil", "setenv-safe FOO bar", "http-proxy-user-pass /etc/shadow", "capath /etc/ssl"):
            with self.assertRaises(CP.ConfigError, msg=bad_line):
                CP.parse_openvpn(VALID_OVPN + "\n" + bad_line + "\n")

    def test_dev_tap_rejected(self):
        bad = VALID_OVPN.replace("dev tun0", "dev tap")
        with self.assertRaises(CP.ConfigError) as ctx:
            CP.parse_openvpn(bad)
        self.assertIn("TAP", str(ctx.exception))

    def test_inline_auth_user_pass_and_connection_blocks(self):
        txt = """
--client
--proto tcp-client
<connection>
remote 203.0.113.20 443 tcp
</connection>
<auth-user-pass>
alice
s3cr3t-pass
</auth-user-pass>
<ca>
-----BEGIN CERTIFICATE-----
CA
-----END CERTIFICATE-----
</ca>
"""
        self.assertEqual(CP.detect_kind(txt), "openvpn")
        cfg = CP.parse_openvpn(txt)
        self.assertTrue(cfg.needs_auth)
        self.assertEqual(cfg.inline_creds, ("alice", "s3cr3t-pass"))
        self.assertEqual(cfg.remotes, ["203.0.113.20 443 tcp"])
        self.assertNotIn("s3cr3t-pass", cfg.text)

    def test_resolved_auth_user_pass_file_is_preserved(self):
        txt = VALID_OVPN + "\nauth-user-pass creds.txt\n"
        cfg = CP.parse_openvpn(txt, resolver=lambda p: "bob\nmy-password\n")
        self.assertTrue(cfg.needs_auth)
        self.assertEqual(cfg.inline_creds, ("bob", "my-password"))

    def test_encrypted_key_rejected(self):
        txt = VALID_OVPN + "\n<key>\n-----BEGIN ENCRYPTED PRIVATE KEY-----\nABC\n-----END ENCRYPTED PRIVATE KEY-----\n</key>\n"
        with self.assertRaises(CP.ConfigError) as ctx:
            CP.parse_openvpn(txt)
        self.assertIn("encrypted", str(ctx.exception).lower())


if __name__ == "__main__":
    unittest.main()
