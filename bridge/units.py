"""Systemd unit & drop-in templates for Shadow Split's integrated bridge.

Uses Shadow Split's own `shadow-split-bridge*` namespace (zero conflict with
standalone `shadow-bridge` or `shadow-spoof`).
Key fixes baked in:
- `UMask=0022` on `shadow-split-bridge@.service` so `/etc/netns/ssb-*/resolv.conf`
  is readable by unprivileged `shadow-split-bridge-socks@.service`.
- `StartLimitIntervalSec=0` on BOTH `.socket` and `.service` templates so rapid
  tunnel restarts cannot lock out socket activation.
- `--idle-timeout 300s` on `shadow-split-socksd` to prevent dead-tunnel FD leaks.
"""
import os
import sys

from . import paths as P


def vpn_unit_template() -> str:
    py = sys.executable or "/usr/bin/python3"
    lib = P.lib_dir()
    # IMPORTANT: Do NOT set ProtectSystem=strict, ProtectHome=yes, PrivateTmp=yes,
    # ReadWritePaths=, or ProtectKernelModules=yes here. Any systemd mount-namespace
    # directive puts this service into a private MS_SLAVE mount namespace, so
    # `ip netns add` bind-mounts in /run/netns NEVER propagate back to the host
    # mount namespace — leaving a 0-byte regular file that fails with EINVAL
    # ("Invalid argument") when shadow-split-bridge-socks@.service opens NetworkNamespacePath.
    # The unprivileged socksd unit keeps full ProtectSystem=strict + zero capabilities.
    return """[Unit]
Description=Shadow Split Bridge VPN (%i)
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=notify
NotifyAccess=all
Environment=PYTHONPATH={lib}
Environment=PYTHONDONTWRITEBYTECODE=1
Environment=SHADOW_ETC_DIR={etc}
Environment=SHADOW_RUN_DIR={run}
Environment=SHADOW_STATE_DIR={state}
Environment=SHADOW_NETNS_ETC={netns_etc}
ExecStartPre=-{py} -m bridge.vpn cleanup %i
ExecStart={py} -m bridge.vpn run %i
ExecStopPost=-{py} -m bridge.vpn cleanup %i
Restart=always
RestartSec=3
TimeoutStartSec=90
TimeoutStopSec=15
UMask=0022
RestrictSUIDSGID=yes
LockPersonality=yes
CapabilityBoundingSet=CAP_NET_ADMIN CAP_SYS_ADMIN CAP_DAC_OVERRIDE CAP_KILL CAP_CHOWN CAP_FOWNER CAP_SYS_MODULE
AmbientCapabilities=CAP_NET_ADMIN CAP_SYS_ADMIN

[Install]
WantedBy=multi-user.target
""".format(
        py=py,
        lib=lib,
        etc=P.etc_dir(),
        run=P.run_dir(),
        state=P.state_dir(),
        netns_etc=P.netns_etc_dir(),
    )


def socks_socket_template() -> str:
    return """[Unit]
Description=Shadow Split Bridge SOCKS5 Socket (%i)
StartLimitIntervalSec=0

[Socket]
Backlog=256
ReusePort=yes
SocketMode=0660
SocketUser={user}
SocketGroup={user}

[Install]
WantedBy=sockets.target
""".format(user=P.svc_user())


def socks_service_template() -> str:
    return """[Unit]
Description=Shadow Split Bridge SOCKS5 Daemon (%i)
BindsTo=shadow-split-bridge@%i.service
After=shadow-split-bridge@%i.service
Requires=shadow-split-bridge-socks@%i.socket
StartLimitIntervalSec=0

[Service]
Type=simple
User={user}
Group={user}
NetworkNamespacePath={netns_run}/ssb-%i
ExecStart={socksd} --role member --name %i --ctl {run}/bridge/%i.ctl --resolv {netns_etc}/ssb-%i/resolv.conf --idle-timeout {idle}
Restart=always
RestartSec=2
LimitNOFILE=65536
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ReadWritePaths={run}
CapabilityBoundingSet=
AmbientCapabilities=
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
SystemCallArchitectures=native

[Install]
WantedBy=multi-user.target
""".format(
        user=P.svc_user(),
        netns_run=P.netns_run_dir(),
        netns_etc=P.netns_etc_dir(),
        run=P.run_dir(),
        socksd=P.socksd_bin(),
        idle=P.DEFAULT_SOCKS_IDLE,
    )


def listen_dropin(name: str, bind: str, port: int, extra_streams=None) -> str:
    lines = [
        "[Socket]",
        "ListenStream=",
        "ListenStream=%s:%d" % (bind, int(port)),
        "ListenStream=%s" % P.bridge_sock(name),
    ]
    for s in (extra_streams or []):
        lines.append("ListenStream=%s" % s)
    return "\n".join(lines) + "\n"


def socks_service_dropin(name: str, auth_file=None, allow=None) -> str:
    ns = P.ns_name(name)
    cmd = [
        P.socksd_bin(),
        "--role", "member",
        "--name", name,
        "--ctl", P.bridge_ctl(name),
        "--resolv", P.resolv_path(name),
        "--idle-timeout", P.DEFAULT_SOCKS_IDLE,
    ]
    if auth_file:
        cmd += ["--auth-file", auth_file]
    if allow:
        cmd += ["--allow", ",".join(allow)]
    lines = [
        "[Service]",
        "NetworkNamespacePath=%s/%s" % (P.netns_run_dir(), ns),
        "ExecStart=",
        "ExecStart=" + " ".join(cmd),
    ]
    if auth_file:
        lines.append("ReadOnlyPaths=%s" % auth_file)
    return "\n".join(lines) + "\n"


def front_socket_template() -> str:
    return """[Unit]
Description=Shadow Split Bridge Load Balancer Socket
StartLimitIntervalSec=0

[Socket]
Backlog=256
ReusePort=yes
SocketMode=0660
SocketUser={user}
SocketGroup={user}

[Install]
WantedBy=sockets.target
""".format(user=P.svc_user())


def front_service_template() -> str:
    return """[Unit]
Description=Shadow Split Bridge Load Balancer
Requires=shadow-split-bridge-front.socket
StartLimitIntervalSec=0

[Service]
Type=simple
User={user}
Group={user}
ExecStart={socksd} --role front --name front --ctl {ctl} --config {cfg} --idle-timeout {idle}
Restart=always
RestartSec=2
LimitNOFILE=65536
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ReadWritePaths={run}
CapabilityBoundingSet=
AmbientCapabilities=
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
SystemCallArchitectures=native

[Install]
WantedBy=multi-user.target
""".format(
        user=P.svc_user(),
        socksd=P.socksd_bin(),
        ctl=P.front_ctl(),
        cfg=P.front_config_file(),
        run=P.run_dir(),
        idle=P.DEFAULT_SOCKS_IDLE,
    )


def front_listen_dropin(bind: str, port: int) -> str:
    return "[Socket]\nListenStream=\nListenStream=%s:%d\n" % (bind, int(port))


def install_templates(unit_dir=None):
    ud = unit_dir or P.unit_dir()
    os.makedirs(ud, exist_ok=True)
    files = {
        "shadow-split-bridge@.service": vpn_unit_template(),
        "shadow-split-bridge-socks@.socket": socks_socket_template(),
        "shadow-split-bridge-socks@.service": socks_service_template(),
        "shadow-split-bridge-front.socket": front_socket_template(),
        "shadow-split-bridge-front.service": front_service_template(),
    }
    for fname, content in files.items():
        path = os.path.join(ud, fname)
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            f.write(content)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    return list(files.keys())
