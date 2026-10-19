#!/usr/bin/env python3
"""Tiny stand-alone SOCKS5 server (no-auth, CONNECT, IPv4/domain) used by the uplink tests.
Prints its listening port on the first stdout line, then serves until killed."""
import select, socket, struct, sys, threading


def pump(a, b):
    try:
        while True:
            r, _, _ = select.select([a, b], [], [], 30)
            if not r:
                return
            for s in r:
                d = s.recv(65536)
                if not d:
                    return
                (b if s is a else a).sendall(d)
    except OSError:
        pass
    finally:
        a.close(); b.close()


def handle(c):
    try:
        ver, n = c.recv(2)
        c.recv(n)
        c.sendall(b"\x05\x00")
        ver, cmd, _, atyp = c.recv(4)
        if atyp == 1:
            host = socket.inet_ntoa(c.recv(4))
        elif atyp == 3:
            host = c.recv(c.recv(1)[0]).decode()
        else:
            c.close(); return
        port = struct.unpack(">H", c.recv(2))[0]
        try:
            t = socket.create_connection((host, port), 5)
        except OSError:
            c.sendall(b"\x05\x05\x00\x01\x00\x00\x00\x00\x00\x00"); c.close(); return
        c.sendall(b"\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00")
        pump(c, t)
    except Exception:
        c.close()


s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(16)
print(s.getsockname()[1], flush=True)
while True:
    c, _ = s.accept()
    threading.Thread(target=handle, args=(c,), daemon=True).start()
