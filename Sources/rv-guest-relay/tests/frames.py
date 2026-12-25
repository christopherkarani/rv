"""The relay's frames, with this script as the host.

Usage: frames.py <folder> <loopback port> <echo server's port>

The relay under test (run.sh) relays <loopback port> to <folder>/host.sock,
<folder>/framed-pub.sock to the echo server, <folder>/framed-fwd.sock to any
port, and <folder>/inside.sock to <folder>/gh.sock. Prints one line per
check: "ok" or "failed", a tab, its name.
"""

import os
import socket
import stat
import struct
import sys
import time

FOLDER, PORT, ECHO = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
FRAME_MAX = 32768
CHECKS = []


def check(name):
    def register(body):
        CHECKS.append((name, body))
        return body

    return register


def frame(data):
    return struct.pack(">I", len(data)) + data


def frames(data, size=FRAME_MAX):
    return b"".join(frame(data[at:at + size]) for at in range(0, len(data), size))


def exactly(connection, count):
    out = b""
    while len(out) < count:
        got = connection.recv(count - len(out))
        if not got:
            raise EOFError("closed after %d of %d bytes" % (len(out), count))
        out += got
    return out


def unframe(connection):
    """What came until the end mark."""
    out = b""
    while True:
        size = struct.unpack(">I", exactly(connection, 4))[0]
        assert size <= FRAME_MAX, "a frame of %d bytes" % size
        if size == 0:
            return out
        out += exactly(connection, size)


def to_end(connection):
    out = b""
    while True:
        got = connection.recv(65536)
        if not got:
            return out
        out += got


def listen(name):
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(os.path.join(FOLDER, name))
    server.listen(4)
    server.settimeout(5)
    return server


HOST = listen("host.sock")
GITHUB = listen("gh.sock")


def pair():
    """A program in the guest and the host's end of its connection."""
    inside = socket.create_connection(("127.0.0.1", PORT), timeout=5)
    outside, _ = HOST.accept()
    outside.settimeout(5)
    return inside, outside


def dial(name):
    connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    connection.settimeout(5)
    connection.connect(os.path.join(FOLDER, name))
    return connection


def pattern(size):
    return bytes((i * 11 + 5) % 256 for i in range(size))


@check("frames: a side that stops sending still gets the answer")
def half_close():
    inside, outside = pair()
    inside.sendall(b"question")
    inside.shutdown(socket.SHUT_WR)
    assert unframe(outside) == b"question"
    outside.sendall(frame(b"answer") + frame(b""))
    assert to_end(inside) == b"answer"
    outside.close()


@check("frames: a megabyte each way at once")
def large():
    import threading
    inside, outside = pair()
    up, down = pattern(1 << 20), pattern((1 << 20) + 7)[::-1]
    got = {}
    threads = [
        threading.Thread(target=lambda: (inside.sendall(up), inside.shutdown(socket.SHUT_WR))),
        threading.Thread(target=lambda: outside.sendall(frames(down) + frame(b""))),
        threading.Thread(target=lambda: got.update(up=unframe(outside))),
    ]
    for thread in threads:
        thread.start()
    got["down"] = to_end(inside)
    for thread in threads:
        thread.join(10)
    assert got == {"up": up, "down": down}


@check("frames: headers and bytes in single pieces")
def pieces():
    inside, outside = pair()
    for byte in frames(b"in pieces", size=4) + frame(b""):
        outside.sendall(bytes([byte]))
        time.sleep(0.001)
    assert to_end(inside) == b"in pieces"


@check("frames: a host that breaks off resets the program's connection")
def broken_off():
    for tail in (b"", b"\0\0", struct.pack(">I", 100) + b"only this"):
        inside, outside = pair()
        outside.sendall(frame(b"half") + tail)
        assert exactly(inside, 4) == b"half"
        outside.close()
        try:
            to_end(inside)
        except ConnectionResetError:
            continue
        raise AssertionError("it looked complete after %r" % tail)


@check("frames: one longer than allowed ends the connection")
def oversize():
    inside, outside = pair()
    outside.sendall(struct.pack(">I", FRAME_MAX + 1))
    try:
        assert to_end(inside) == b""
    except ConnectionResetError:
        pass


@check("frames: the guest's end closes only after the host's")
def closes_last():
    inside, outside = pair()
    inside.sendall(b"last words")
    inside.close()
    assert unframe(outside) == b"last words"
    outside.sendall(frame(b""))
    outside.settimeout(0.5)
    try:
        closed = outside.recv(1) == b""
    except socket.timeout:
        closed = False
    assert not closed


@check("frames: a host that closes takes the program's connection with it")
def host_gone():
    inside, outside = pair()
    outside.sendall(frame(b""))
    assert to_end(inside) == b""
    outside.close()
    try:
        for _ in range(50):
            inside.sendall(b"still there?")
            time.sleep(0.02)
    except (ConnectionResetError, BrokenPipeError):
        return
    raise AssertionError("the program never heard of it")


@check("frames: a program that is gone costs no processor time while the host is quiet")
def idle():
    inside, outside = pair()
    inside.shutdown(socket.SHUT_WR)
    assert unframe(outside) == b""
    inside.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    inside.close()
    before = ticks()
    time.sleep(0.5)
    assert ticks() - before < 10, "the relay is spinning"
    outside.close()


def ticks():
    """Processor time of every relay process, in ticks; 0 without /proc."""
    total = 0
    for name in os.listdir("/proc") if os.path.isdir("/proc/self") else []:
        try:
            with open("/proc/%s/stat" % name) as file:
                text = file.read()
        except OSError:
            continue
        if name.isdigit() and "(rv-guest-relay)" in text:
            fields = text.rsplit(")", 1)[1].split()
            total += int(fields[11]) + int(fields[12])
    return total


@check("frames: pub: brings a connection to the program's port")
def publish():
    connection = dial("framed-pub.sock")
    payload = pattern(300_000)
    connection.sendall(frames(payload) + frame(b""))
    assert unframe(connection) == payload


@check("frames: fwd= lists the listening ports and joins the one that is named")
def forward():
    connection = dial("framed-fwd.sock")
    connection.sendall(frame(b"list\n"))
    listing = unframe(connection)
    assert not os.path.exists("/proc/net/tcp") or b"%04X" % ECHO in listing
    connection = dial("framed-fwd.sock")
    connection.sendall(frame(b"%d\nhel" % ECHO) + frame(b"lo") + frame(b""))
    assert unframe(connection) == b"hello"


@check("frames: sock: is a socket every program in the guest may use")
def inside_socket():
    assert stat.S_IMODE(os.stat(os.path.join(FOLDER, "inside.sock")).st_mode) == 0o666
    inside = dial("inside.sock")
    outside, _ = GITHUB.accept()
    outside.settimeout(5)
    inside.sendall(b"GET / HTTP/1.1\r\n\r\n")
    assert exactly(outside, 22) == frame(b"GET / HTTP/1.1\r\n\r\n")
    outside.sendall(frame(b"200") + frame(b""))
    assert to_end(inside) == b"200"


for title, body in CHECKS:
    try:
        body()
        print("ok\t%s" % title)
    except (AssertionError, OSError, EOFError, KeyError) as error:
        print("failed\t%s (%s: %s)" % (title, type(error).__name__, error))
