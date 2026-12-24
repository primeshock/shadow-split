"""Integrated WireGuard / OpenVPN -> local SOCKS5 bridge engine for Shadow Split.

Each bridge runs its VPN tunnel device inside an isolated Linux network namespace
(`ssb-<slug>`) so host routes, SSH, firewall rules, and other tunnels are never
touched, and a dead VPN can never leak traffic to the host network.
"""
__all__ = ["paths", "confparse", "health", "socksclient", "units", "vpn", "ovpn_hook", "manager"]
