#!/usr/bin/env python3
"""Run the panel locally for frontend dev, against a sandbox (no systemd, no root).

Extracts shadow_panel.py from ../install.sh (same trick as tests/test_agent.py),
points it at a throwaway etc/state/run dir, stubs systemctl/journalctl/ss/ip (same
stubs as tests/test_sync_e2e.py) so the panel's background loops don't error out,
seeds one "main" client tunnel so the UI has something to show, and runs the real
`panel` and `monitor` subcommands as subprocesses.

Usage:  python3 dev-panel.py [--port 8787] [--role client|server]
Then open the printed URL and log in with the printed password.
Ctrl-C stops both the panel and the monitor.

This only runs the Python HTTP panel — it never touches the Rust core, so tunnels
always show as down/pending. That's fine for UI work; it is not a tunnel test.
"""
import argparse
import importlib.util
import json
import os
import re
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
INSTALL_SH = os.path.join(ROOT, "install.sh")
PASSWORD = "dev-panel-pass-0123456789"

STUB_SYSTEMCTL = r'''#!/usr/bin/env python3
import os, sys
a = sys.argv[1:]
if a and a[0] == "show":
    units, skip = [], False
    for x in a[1:]:
        if skip:
            skip = False
            continue
        if x == "-p":
            skip = True
            continue
        if not x.startswith("-"):
            units.append(x)
    for u in units:
        print("Id=%s\nActiveState=active\nSubState=running\nMainPID=1\nNRestarts=0\n"
              "ActiveEnterTimestampMonotonic=1\nResult=success\n" % u)
'''
STUB_EMPTY = "#!/bin/sh\nexit 0\n"
STUB_IP = """#!/bin/sh
case "$*" in
  *"link show"*) echo "2: eth0: <BROADCAST,UP> mtu 1500" ;;
  *"addr show"*) echo "2: eth0    inet 10.9.9.9/24 brd 10.9.9.255 scope global eth0" ;;
esac
exit 0
"""


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def extract_panel(tmp):
    with open(INSTALL_SH, encoding="utf-8") as f:
        src = re.search(r"<<'SHADOW_PANEL_PY_EOF'\n(.*?)\nSHADOW_PANEL_PY_EOF", f.read(), re.S).group(1)
    path = os.path.join(tmp, "shadow_panel.py")
    with open(path, "w", encoding="utf-8") as f:
        f.write(src)
    return path


def load_module(path):
    spec = importlib.util.spec_from_file_location("shadow_panel_dev", path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules["shadow_panel_dev"] = mod
    spec.loader.exec_module(mod)
    return mod


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=None)
    ap.add_argument("--role", choices=["client", "server"], default="client")
    args = ap.parse_args()

    tmp = tempfile.mkdtemp(prefix="shadow-split-dev-panel-")
    etc, state, run, units, bin_ = [os.path.join(tmp, x) for x in ("etc", "state", "run", "units", "bin")]
    for d in (etc, state, run, units, bin_, os.path.join(etc, "tunnels"), os.path.join(state, "monitor")):
        os.makedirs(d, exist_ok=True)

    panel_py = extract_panel(tmp)
    P = load_module(panel_py)  # only to reuse hash_pw/render_config, not served from here

    port = args.port or free_port()
    role = args.role

    with open(os.path.join(etc, "role"), "w") as f:
        f.write(role + "\n")

    tunnel_cfg = {
        "transport": "spoof", "real_ip": "10.9.9.9", "peer_real_ip": "10.9.9.8",
        "spoofed_ip": "10.9.9.10", "peer_spoofed_ip": "10.9.9.11", "spoofed_ip_pool": [],
        "allowed_peers": [], "data_port": 44123, "icmp_id": 17185,
        "pre_shared_key": "ab" * 32, "tunnel_count": 1, "mtu": 1380, "initial_cwnd": 10.0,
        "max_retries": 8, "rto_min_ms": 200, "auto_restart": "on-failure", "restart_sec": 5,
        "interface": "eth0", "reorder_tolerance_ms": 0,
    }
    if role == "client":
        tunnel_cfg["socks5_port"] = 1080
    with open(os.path.join(etc, "config.toml"), "w") as f:
        f.write(P.render_config(role, tunnel_cfg, "dev"))

    with open(os.path.join(etc, "panel.json"), "w") as f:
        json.dump({"bind": "127.0.0.1", "port": port, "tls": False, "pw": P.hash_pw(PASSWORD)}, f)

    # Seed two sample bridges + Load Balancer config in the throwaway sandbox so the
    # Bridges & Load Balancer UI page has rich live data to explore immediately.
    for bname, meta in (
        ("wg-eu", {
            "name": "wg-eu", "kind": "wireguard", "endpoint": "198.51.100.14:51820",
            "bind": "127.0.0.1", "port": 18101, "mtu": 1280, "weight": 3, "prio": 10,
            "in_lb": True, "needs_auth": False, "has_creds": False, "warnings": [],
            "probe_targets": ["1.1.1.1:443", "8.8.8.8:443"], "desired": "up",
            "created_at": int(time.time()) - 7200, "updated_at": int(time.time()) - 60,
        }),
        ("ovpn-de", {
            "name": "ovpn-de", "kind": "openvpn", "endpoint": "203.0.113.42:1194",
            "bind": "127.0.0.1", "port": 18102, "mtu": 0, "weight": 1, "prio": 20,
            "in_lb": True, "needs_auth": True, "has_creds": True, "warnings": [],
            "probe_targets": ["1.1.1.1:443", "8.8.8.8:443"], "desired": "up",
            "created_at": int(time.time()) - 3600, "updated_at": int(time.time()) - 60,
        }),
    ):
        bdir = os.path.join(etc, "bridges", bname)
        os.makedirs(bdir, exist_ok=True)
        with open(os.path.join(bdir, "meta.json"), "w") as f:
            json.dump(meta, f, indent=2)
    with open(os.path.join(etc, "bridges.json"), "w") as f:
        json.dump({
            "version": 1,
            "bindings": {},
            "lb": {
                "enabled": True, "bind": "127.0.0.1", "port": 18100, "mode": "aggregate",
                "sticky": False, "kill_on_down": True, "attempts": 3, "dial_ms": 8000, "total_ms": 20000,
            },
        }, f, indent=2)

    for name, body in (("systemctl", STUB_SYSTEMCTL), ("journalctl", STUB_EMPTY), ("ss", STUB_EMPTY),
                       ("ip", STUB_IP), ("shadow-split-" + role, STUB_EMPTY)):
        p = os.path.join(bin_, name)
        with open(p, "w") as f:
            f.write(body)
        os.chmod(p, os.stat(p).st_mode | stat.S_IEXEC)
    open(os.path.join(units, "shadow-split-%s@.service" % role), "w").close()

    env = dict(os.environ, SHADOW_ETC_DIR=etc, SHADOW_STATE_DIR=state, SHADOW_RUN_DIR=run, SHADOW_UNIT_DIR=units,
               SHADOW_SYSTEMCTL=os.path.join(bin_, "systemctl"), SHADOW_JOURNALCTL=os.path.join(bin_, "journalctl"),
               SHADOW_SS=os.path.join(bin_, "ss"), SHADOW_IP=os.path.join(bin_, "ip"), SHADOW_BIN_DIR=bin_,
               SHADOW_LIB_DIR=ROOT, SHADOW_PUBLIC_URL="http://127.0.0.1:%d" % port)

    procs = [
        subprocess.Popen([sys.executable, "-I", panel_py, "panel"], env=env),
        subprocess.Popen([sys.executable, "-I", panel_py, "monitor"], env=env),
    ]

    def stop(*_a):
        for p in procs:
            p.terminate()
        sys.exit(0)

    signal.signal(signal.SIGINT, stop)
    signal.signal(signal.SIGTERM, stop)

    for _ in range(100):
        try:
            socket.create_connection(("127.0.0.1", port), timeout=0.2).close()
            break
        except OSError:
            time.sleep(0.1)

    print("\nShadow Split panel (dev sandbox, role=%s)" % role)
    print("  URL:      http://127.0.0.1:%d" % port)
    print("  Password: %s" % PASSWORD)
    print("  Sandbox:  %s  (delete freely; it's throwaway)" % tmp)
    print("\nCtrl-C to stop.\n")

    for p in procs:
        p.wait()


if __name__ == "__main__":
    main()
