"""Minimal stdlib SOCKS5 client & real end-to-end bridge verification probe."""
import ipaddress
import socket
import ssl
import struct
import time


class SocksError(OSError):
    pass


REP = {
    1: "general failure",
    2: "not allowed",
    3: "network unreachable",
    4: "host unreachable",
    5: "connection refused",
    6: "TTL expired",
    7: "command not supported",
    8: "address type not supported",
}


def _recv(s, n):
    b = b""
    while len(b) < n:
        c = s.recv(n - len(b))
        if not c:
            raise SocksError("connection closed by proxy")
        b += c
    return b


def connect(proxy, host, port, auth=None, timeout=8.0, on_socks_ok=None):
    """proxy: ('tcp', ip, port) or ('unix', path). Returns a connected socket."""
    if proxy[0] == "unix":
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(timeout)
        try:
            s.connect(proxy[1])
        except BaseException:
            s.close()
            raise
    else:
        s = socket.create_connection((proxy[1], proxy[2]), timeout=timeout)
    try:
        s.settimeout(timeout)
        s.sendall(b"\x05\x01" + (b"\x02" if auth else b"\x00"))
        r = _recv(s, 2)
        if r[0] != 5 or r[1] == 0xFF:
            raise SocksError("proxy rejected the auth method")
        if r[1] == 2:
            if not auth or ":" not in auth:
                raise SocksError("proxy requires username:password authentication")
            u, p = auth.split(":", 1)
            ub, pb = u.encode("utf-8"), p.encode("utf-8")
            if len(ub) > 255 or len(pb) > 255:
                raise SocksError("proxy username/password exceeds 255 UTF-8 bytes")
            s.sendall(b"\x01" + bytes([len(ub)]) + ub + bytes([len(pb)]) + pb)
            if _recv(s, 2)[1] != 0:
                raise SocksError("proxy authentication failed")
        if on_socks_ok is not None:
            on_socks_ok()
        try:
            ip = ipaddress.ip_address(host)
            addr = (b"\x01" if ip.version == 4 else b"\x04") + ip.packed
        except ValueError:
            hb = host.encode("utf-8")
            if not hb or len(hb) > 255:
                raise SocksError("invalid target hostname")
            addr = b"\x03" + bytes([len(hb)]) + hb
        s.sendall(b"\x05\x01\x00" + addr + struct.pack(">H", int(port)))
        h = _recv(s, 4)
        if h[1] != 0:
            raise SocksError("SOCKS error: %s" % REP.get(h[1], h[1]))
        if h[3] == 1:
            _recv(s, 6)
        elif h[3] == 4:
            _recv(s, 18)
        elif h[3] == 3:
            _recv(s, _recv(s, 1)[0] + 2)
        else:
            raise SocksError("unsupported SOCKS reply address type")
        return s
    except BaseException:
        s.close()
        raise


def http_get(proxy, host, path="/", port=80, auth=None, timeout=8.0, max_bytes=65536, use_tls=False):
    s = connect(proxy, host, port, auth, timeout)
    try:
        if use_tls:
            ctx = ssl.create_default_context()
            ctx.check_hostname = False
            ctx.verify_mode = ssl.CERT_NONE
            sni = host if not _is_ip(host) else None
            s = ctx.wrap_socket(s, server_hostname=sni)
        req = "GET %s HTTP/1.0\r\nHost: %s\r\nUser-Agent: shadow-split-bridge\r\nConnection: close\r\n\r\n" % (path, host)
        s.sendall(req.encode("ascii", "ignore"))
        buf = b""
        while len(buf) < max_bytes:
            c = s.recv(65536)
            if not c:
                break
            buf += c
        head, _, body = buf.partition(b"\r\n\r\n")
        return head.decode("latin-1", "replace"), body
    finally:
        s.close()


def _is_ip(host):
    try:
        ipaddress.ip_address(host)
        return True
    except ValueError:
        return False


def verify_endpoint(proxy, targets=None, dns_target=None, auth=None, timeout=6.0):
    """Real end-to-end verification through the local SOCKS5 endpoint.

    Returns {
        ok: bool,
        socks_ok: bool,
        tcp_ok: bool,
        tls_ok: bool,
        dns_ok: bool | None,
        ms: int | None,
        target: str,
        error: str,
    }
    Never reports ok=True just because the SOCKS port accepted TCP; requires actual
    end-to-end forwarding through the tunnel.
    """
    targets = targets or [("1.1.1.1", 443, True), ("8.8.8.8", 443, True)]
    last_err = ""
    socks_ok = False
    tcp_ok = False
    tls_ok = False
    ms = None
    hit_target = ""

    for item in targets:
        if isinstance(item, str):
            h, _, p = item.rpartition(":")
            port = int(p) if p.isdigit() else 443
            use_tls = (port == 443)
        else:
            h, port = item[0], int(item[1])
            use_tls = bool(item[2]) if len(item) > 2 else (port == 443)
        t0 = time.monotonic()
        def _mark_socks():
            nonlocal socks_ok
            socks_ok = True
        try:
            s = connect(proxy, h, port, auth=auth, timeout=timeout, on_socks_ok=_mark_socks)
        except Exception as e:
            last_err = str(e)
            if "SOCKS error:" in last_err:
                socks_ok = True
            elif socks_ok and "timed out" in last_err.lower():
                last_err = "VPN tunnel timed out reaching %s:%d (SOCKS5 ok)" % (h, port)
            continue
        socks_ok = True
        tcp_ok = True
        try:
            if use_tls:
                ctx = ssl.create_default_context()
                ctx.check_hostname = False
                ctx.verify_mode = ssl.CERT_NONE
                sni = None
                if not _is_ip(h):
                    sni = h
                elif h in ("1.1.1.1", "1.0.0.1"):
                    sni = "one.one.one.one"
                elif h in ("8.8.8.8", "8.8.4.4"):
                    sni = "dns.google"
                s.settimeout(min(timeout, 5.0))
                ss = ctx.wrap_socket(s, server_hostname=sni)
                ss.do_handshake()
                ss.close()
                tls_ok = True
            else:
                s.close()
                tls_ok = True
            ms = max(1, int((time.monotonic() - t0) * 1000))
            hit_target = "%s:%d" % (h, port)
            last_err = ""
            break
        except Exception as e:
            try:
                s.close()
            except Exception:
                pass
            last_err = "TCP connected but TLS handshake failed (%s:%d): %s" % (h, port, e)

    dns_ok = None
    if tcp_ok and tls_ok and dns_target:
        dh, dp = dns_target if isinstance(dns_target, tuple) else (dns_target, 443)
        try:
            ds = connect(proxy, dh, int(dp), auth=auth, timeout=timeout)
            ds.close()
            dns_ok = True
        except Exception as e:
            dns_ok = False
            last_err = "tunnel forwards IPs, but DNS resolution failed (%s): %s" % (dh, e)

    ok = bool(socks_ok and tcp_ok and tls_ok and (dns_ok is not False))
    return {
        "ok": ok,
        "socks_ok": socks_ok,
        "tcp_ok": tcp_ok,
        "tls_ok": tls_ok,
        "dns_ok": dns_ok,
        "ms": ms,
        "target": hit_target,
        "error": last_err,
    }
