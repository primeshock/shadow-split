"""Centralized paths and safe Linux identifier derivation for Shadow Split bridges.

All paths respect SHADOW_* environment variables so unit tests, sandboxes, and
custom installations work with zero hardcoded assumptions.
"""
import hashlib
import os
import re

NAME_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,31}$")

BRIDGE_PORT_MIN = 18100
BRIDGE_PORT_MAX = 18999
DEFAULT_LB_PORT = 18100
LB_NAME = "__lb__"
DEFAULT_SOCKS_IDLE = "300s"


def etc_dir() -> str:
    return os.environ.get("SHADOW_ETC_DIR", "/etc/shadow-split")


def bridges_dir() -> str:
    return os.path.join(etc_dir(), "bridges")


def bridges_index() -> str:
    return os.path.join(etc_dir(), "bridges.json")


def state_dir() -> str:
    return os.environ.get("SHADOW_STATE_DIR", "/var/lib/shadow-split")


def run_dir() -> str:
    return os.environ.get("SHADOW_RUN_DIR", "/run/shadow-split")


def bridge_run_dir() -> str:
    return os.path.join(run_dir(), "bridge")


def unit_dir() -> str:
    return os.environ.get("SHADOW_UNIT_DIR", "/etc/systemd/system")


def bin_dir() -> str:
    return os.environ.get("SHADOW_BIN_DIR", "/usr/local/bin")


def lib_dir() -> str:
    return os.environ.get("SHADOW_LIB_DIR", "/usr/local/lib/shadow-split")


def netns_etc_dir() -> str:
    return os.environ.get("SHADOW_NETNS_ETC", "/etc/netns")


def netns_run_dir() -> str:
    return os.environ.get("SHADOW_NETNS_RUN", "/run/netns")


def svc_user() -> str:
    return os.environ.get("SHADOW_SVC_USER", "shadow-split")


def socksd_bin() -> str:
    return os.environ.get("SHADOW_SOCKSD_BIN", os.path.join(bin_dir(), "shadow-split-socksd"))


def validate_name(name: str) -> str:
    s = (name or "").strip().lower()
    if not NAME_RE.fullmatch(s):
        raise ValueError("bridge name must be 1-32 chars [a-z0-9_-], starting with a letter or digit")
    return s


def _iface_slug(name: str) -> str:
    """Return a deterministic <=11-char slug so `ssw-<slug>` / `sst-<slug>` fits Linux IFNAMSIZ (15)."""
    if len(name) <= 11 and re.fullmatch(r"[a-z0-9_-]+", name):
        return name
    h = hashlib.sha256(name.encode("utf-8")).hexdigest()[:8]
    prefix = re.sub(r"[^a-z0-9]", "", name)[:2] or "b"
    return "%s-%s" % (prefix, h)


def ns_name(name: str) -> str:
    return "ssb-" + _iface_slug(name)


def wg_iface(name: str) -> str:
    return "ssw-" + _iface_slug(name)


def tun_iface(name: str) -> str:
    return "sst-" + _iface_slug(name)


def bridge_dir(name: str) -> str:
    return os.path.join(bridges_dir(), validate_name(name))


def bridge_file(name: str, filename: str) -> str:
    return os.path.join(bridge_dir(name), filename)


def bridge_sock(name: str) -> str:
    return os.path.join(bridge_run_dir(), validate_name(name) + ".sock")


def bridge_ctl(name: str) -> str:
    return os.path.join(bridge_run_dir(), validate_name(name) + ".ctl")


def bridge_ready_file(name: str) -> str:
    return os.path.join(bridge_run_dir(), validate_name(name) + ".ready")


def resolv_path(name: str) -> str:
    return os.path.join(netns_etc_dir(), ns_name(name), "resolv.conf")


def vpn_unit(name: str) -> str:
    return "shadow-split-bridge@%s.service" % validate_name(name)


def socks_socket_unit(name: str) -> str:
    return "shadow-split-bridge-socks@%s.socket" % validate_name(name)


def socks_service_unit(name: str) -> str:
    return "shadow-split-bridge-socks@%s.service" % validate_name(name)


def front_ctl() -> str:
    return os.path.join(bridge_run_dir(), "front.ctl")


def front_config_file() -> str:
    return os.path.join(etc_dir(), "bridges-front.json")


def front_socket_unit() -> str:
    return "shadow-split-bridge-front.socket"


def front_service_unit() -> str:
    return "shadow-split-bridge-front.service"
