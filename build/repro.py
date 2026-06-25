#!/usr/bin/env python3
"""SCGI EPIPE busy-loop reproduction client.

Talks straight to rtorrent's unix SCGI socket (the same transport nginx uses).

Modes:
  functional <sock>                       -- send a small request, read the full
                                             reply, print it. Proves normal RPC works.
  abort <sock> <n> <entries>              -- open N connections; on each, send a
                                             complete system.multicall whose *reply*
                                             is large, then close WITHOUT reading it.
                                             Exercises the EPIPE / write-window path.
  hup <sock> <workers> <entries> <secs>   -- W worker threads, each in a tight loop
                                             for `secs`: connect, send a complete
                                             multicall (so the request is fully read
                                             and dispatched to the main thread), then
                                             graceful close (shutdown+close -> FIN).
                                             Keeps many task fds in the EPOLLERR-only
                                             "Window B" (read removed, write not yet
                                             armed) with a pending HUP at all times.

On stock v0.16.10 the abort mode wedges the rtorrent-scgi thread at ~100% CPU:
send() to the dead peer returns EPIPE, which the buggy event_write() treats as
retryable, so the fd stays EPOLLOUT-armed and epoll spins forever.

On clean v0.16.13 (EPIPE fixed) the *hup* mode wedges it instead: a graceful FIN
during Window B raises EPOLLHUP without EPOLLERR; libtorrent's Poll::process() has
no EPOLLHUP branch, so the level-triggered fd is never consumed -> epoll spins.
Measure the scgi thread CPU *while the flood runs* (the stuck fds drain only as the
main thread finishes each queued multicall, so the spin is sustained under load).
"""
import hashlib
import os
import re
import socket
import sys
import threading
import time


def build_body(entries: int) -> bytes:
    """A system.multicall of `entries` no-arg calls -> a large XML reply."""
    head = ('<?xml version="1.0"?><methodCall>'
            '<methodName>system.multicall</methodName>'
            '<params><param><value><array><data>')
    item = ('<value><struct>'
            '<member><name>methodName</name>'
            '<value><string>system.client_version</string></value></member>'
            '<member><name>params</name>'
            '<value><array><data/></array></value></member>'
            '</struct></value>')
    tail = '</data></array></value></param></params></methodCall>'
    return (head + item * entries + tail).encode()


def scgi_wrap(body: bytes, accept_gzip: bool = False) -> bytes:
    """Wrap an XML-RPC body in an SCGI request (netstring header + body).

    accept_gzip adds ACCEPT_ENCODING=gzip so rtorrent routes the reply through
    gzip_response() (the path real HTTP clients hit; on by default >1000 bytes)."""
    headers = (b"CONTENT_LENGTH\x00" + str(len(body)).encode() + b"\x00"
               b"SCGI\x001\x00"
               b"CONTENT_TYPE\x00text/xml\x00")
    if accept_gzip:
        headers += b"ACCEPT_ENCODING\x00gzip\x00"
    return str(len(headers)).encode() + b":" + headers + b"," + body


def connect(sock_path: str) -> socket.socket:
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(sock_path)
    return s


def functional(sock_path: str) -> int:
    """Send one small call, read the whole reply, sanity-check it."""
    body = ('<?xml version="1.0"?><methodCall>'
            '<methodName>system.client_version</methodName>'
            '<params></params></methodCall>').encode()
    s = connect(sock_path)
    s.sendall(scgi_wrap(body))
    s.shutdown(socket.SHUT_WR)
    data = b""
    while True:
        chunk = s.recv(65536)
        if not chunk:
            break
        data += chunk
    s.close()
    ok = b"200 OK" in data and b"<string>" in data
    sys.stdout.write(data.decode("utf-8", "replace")[:400] + "\n")
    return 0 if ok else 1


def abort(sock_path: str, n: int, entries: int) -> int:
    """Fire N connections that send a full request then close before reading."""
    req = scgi_wrap(build_body(entries))
    for _ in range(n):
        s = connect(sock_path)
        s.sendall(req)                  # deliver the complete request...
        s.shutdown(socket.SHUT_RDWR)    # ...then vanish before reading the reply
        s.close()
    sys.stdout.write(f"fired {n} abort-mid-response connections "
                     f"(~{entries} multicall entries each)\n")
    return 0


def hup(sock_path: str, workers: int, entries: int, duration: float) -> int:
    """Flood: keep many fds in the EPOLLERR-only Window B with a pending FIN/HUP.

    Each worker repeatedly delivers a COMPLETE multicall (so rtorrent reads the
    whole request, calls remove_read(), and dispatches to the main thread) and
    then closes gracefully. The reply is never read. While the main thread chews
    through the backlog of multicalls, the just-closed task fds sit in Window B;
    on stock v0.16.13 each pending FIN raises an unhandled EPOLLHUP and the scgi
    thread spins. The flood runs for `duration` so CPU can be sampled mid-flood.
    """
    req = scgi_wrap(build_body(entries))
    deadline = time.monotonic() + duration
    sent = [0]

    def work() -> None:
        local = 0
        while time.monotonic() < deadline:
            try:
                s = connect(sock_path)
                s.sendall(req)                 # full request -> read + dispatch to main thread
                s.shutdown(socket.SHUT_RDWR)   # graceful FIN -> EPOLLHUP during Window B
                s.close()                      # reply is never read
                local += 1
            except OSError:
                pass                            # listener slot full / reset under churn: keep going
        sent[0] += local

    threads = [threading.Thread(target=work, daemon=True) for _ in range(workers)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    sys.stdout.write(f"hup flood done: {sent[0]} requests over {duration:g}s "
                     f"({workers} workers, ~{entries} multicall entries each)\n")
    return 0


# ── large-d.multicall2 repro (the GPF/heap-corruption path) ──────────────────

def _bencode(obj) -> bytes:
    if isinstance(obj, int):
        return b"i" + str(obj).encode() + b"e"
    if isinstance(obj, bytes):
        return str(len(obj)).encode() + b":" + obj
    if isinstance(obj, str):
        return _bencode(obj.encode())
    if isinstance(obj, dict):
        return b"d" + b"".join(_bencode(k) + _bencode(v) for k, v in sorted(obj.items())) + b"e"
    if isinstance(obj, list):
        return b"l" + b"".join(_bencode(x) for x in obj) + b"e"
    raise TypeError(type(obj))


def gentorrents(dirpath: str, n: int, namelen: int = 180) -> int:
    """Write N minimal single-piece .torrent files (no data) into a watch dir.

    They sit incomplete in the 'main' view — all d.multicall2 needs. Long names
    inflate the reply so it crosses the 8 KiB buffer-realloc threshold quickly.
    """
    os.makedirs(dirpath, exist_ok=True)
    for i in range(n):
        name = ("rt-asan-%05d-" % i) + ("x" * namelen)
        meta = {
            "announce": "http://tracker.invalid/announce",
            "info": {
                "name": name,
                "piece length": 262144,
                "pieces": hashlib.sha1(name.encode()).digest(),  # 1 piece
                "length": 1,
            },
        }
        with open(os.path.join(dirpath, "t%05d.torrent" % i), "wb") as f:
            f.write(_bencode(meta))
    sys.stdout.write("wrote %d torrents to %s\n" % (n, dirpath))
    return 0


_DMC2_FIELDS = ["d.name=", "d.hash=", "d.base_path=", "d.directory=", "d.size_bytes=",
                "d.completed_bytes=", "d.up.rate=", "d.down.rate=", "d.up.total=",
                "d.down.total=", "d.message=", "d.custom1=", "d.state=", "d.ratio="]


def _dmulticall2(view: str = "main") -> bytes:
    p = "<param><value><string></string></value></param>"            # target (empty)
    p += "<param><value><string>%s</string></value></param>" % view  # view
    for f in _DMC2_FIELDS:
        p += "<param><value><string>%s</string></value></param>" % f
    return ('<?xml version="1.0"?><methodCall><methodName>d.multicall2</methodName>'
            '<params>' + p + '</params></methodCall>').encode()


def _scalar(method: str, view: str = "main") -> bytes:
    return ('<?xml version="1.0"?><methodCall><methodName>' + method + '</methodName>'
            '<params><param><value><string></string></value></param>'
            '<param><value><string>' + view + '</string></value></param>'
            '</params></methodCall>').encode()


def viewsize(sock_path: str) -> int:
    s = connect(sock_path)
    s.sendall(scgi_wrap(_scalar("view.size")))
    s.shutdown(socket.SHUT_WR)
    data = b""
    while True:
        c = s.recv(65536)
        if not c:
            break
        data += c
    s.close()
    m = re.search(rb"<(?:i4|i8|int)>(\d+)</(?:i4|i8|int)>", data)
    sys.stdout.write((m.group(1).decode() if m else data[:200].decode("utf-8", "replace")) + "\n")
    return 0


def bigreply(sock_path: str, gzip: bool = False) -> int:
    """Variant A: large XML d.multicall2, READ the full reply (no early close).
    Isolates the response-buffer-resize / encoder path, independent of close()."""
    s = connect(sock_path)
    s.sendall(scgi_wrap(_dmulticall2(), gzip))
    s.shutdown(socket.SHUT_WR)
    data = b""
    while True:
        c = s.recv(1 << 20)
        if not c:
            break
        data += c
    s.close()
    sys.stdout.write("bigreply: %d-byte reply, ~%d rows\n" % (len(data), data.count(b"<struct>")))
    return 0


def closemid(sock_path: str, workers: int, duration: float, gzip: bool = False) -> int:
    """Variant B: large XML d.multicall2 + graceful FIN mid-process, flooded, so
    close()/teardown races in-flight main-thread rpc.process. Isolates the
    close-during-window UAF that the EPOLLHUP patch widened."""
    req = scgi_wrap(_dmulticall2(), gzip)
    deadline = time.monotonic() + duration
    sent = [0]

    def work() -> None:
        local = 0
        while time.monotonic() < deadline:
            try:
                s = connect(sock_path)
                s.sendall(req)
                s.shutdown(socket.SHUT_RDWR)  # graceful FIN mid-process
                s.close()
                local += 1
            except OSError:
                pass
        sent[0] += local

    ts = [threading.Thread(target=work, daemon=True) for _ in range(workers)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    sys.stdout.write("closemid: fired %d d.multicall2+FIN over %gs (%d workers)\n"
                     % (sent[0], duration, workers))
    return 0


def main() -> int:
    mode = sys.argv[1] if len(sys.argv) > 1 else "abort"
    if mode == "gentorrents":
        n = int(sys.argv[3]) if len(sys.argv) > 3 else 400
        namelen = int(sys.argv[4]) if len(sys.argv) > 4 else 180
        return gentorrents(sys.argv[2], n, namelen)
    if mode == "viewsize":
        return viewsize(sys.argv[2])
    if mode == "bigreply":
        return bigreply(sys.argv[2], gzip=(len(sys.argv) > 3 and sys.argv[3] == "gz"))
    if mode == "closemid":
        workers = int(sys.argv[3]) if len(sys.argv) > 3 else 24
        duration = float(sys.argv[4]) if len(sys.argv) > 4 else 20.0
        return closemid(sys.argv[2], workers, duration, gzip=(len(sys.argv) > 5 and sys.argv[5] == "gz"))
    sock = sys.argv[2] if len(sys.argv) > 2 else "/tmp/rpc.sock"
    if mode == "functional":
        return functional(sock)
    if mode == "hup":
        workers  = int(sys.argv[3]) if len(sys.argv) > 3 else 32
        entries  = int(sys.argv[4]) if len(sys.argv) > 4 else 40000
        duration = float(sys.argv[5]) if len(sys.argv) > 5 else 8.0
        return hup(sock, workers, entries, duration)
    n = int(sys.argv[3]) if len(sys.argv) > 3 else 16
    entries = int(sys.argv[4]) if len(sys.argv) > 4 else 15000
    return abort(sock, n, entries)


if __name__ == "__main__":
    raise SystemExit(main())
