"""Host side of rv-guest-init's wire, for Scripts/firecracker-e2e.sh.

The frame format is in Sources/rv-guest-init/rv_guest_init.c. `connect` is
Firecracker's (and vhost-device-vsock's) way in: one unix socket, then
`CONNECT <port>`.
"""

import socket
import struct
import time

PORT = 29302
PATH = "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"


class GuestError(Exception):
    pass


def connect(path, port=PORT, timeout=60.0):
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    try:
        sock.connect(path)
        sock.sendall(b"CONNECT %d\n" % port)
        reply = b""
        while not reply.endswith(b"\n"):
            byte = sock.recv(1)
            if not byte:
                raise GuestError("the guest is not listening")
            reply += byte
        if not reply.startswith(b"OK "):
            raise GuestError("unexpected answer: %r" % reply)
    except BaseException:
        sock.close()
        raise
    return sock


def wait_ready(path, seconds, alive=lambda: True):
    deadline = time.monotonic() + seconds
    while True:
        try:
            connect(path, timeout=5.0).close()
            return
        except (OSError, GuestError) as error:
            if time.monotonic() > deadline or not alive():
                raise GuestError("the guest never answered: %s" % error)
            time.sleep(0.05)


def frame(kind, payload=b""):
    return kind + struct.pack(">I", len(payload)) + payload


class Command:
    """One command in the guest. `rows, cols` makes it a terminal."""

    def __init__(self, path, argv, env=(PATH,), cwd="/", user="rv", size=None, timeout=60.0):
        self.sock = connect(path, timeout=timeout)
        self.out = b""
        self.err = b""
        self.status = None
        self.running = False
        self.taken = 0
        request = b"".join(frame(b"A", a.encode()) for a in argv)
        request += b"".join(frame(b"E", e.encode()) for e in env)
        request += frame(b"D", cwd.encode()) + frame(b"U", user.encode())
        if size:
            request += frame(b"T", struct.pack(">HH", *size))
        self.sock.sendall(request + frame(b"G"))

    def send(self, kind, payload=b""):
        self.sock.sendall(frame(kind, payload))

    def _read(self, count):
        data = b""
        while len(data) < count:
            part = self.sock.recv(count - len(data))
            if not part:
                raise GuestError("the connection ended early; output so far: %r" % (self.out + self.err)[-400:])
            data += part
        return data

    def step(self):
        """Takes one frame. False once the command has ended."""
        kind, length = struct.unpack(">cI", self._read(5))
        payload = self._read(length)
        if kind == b"R":
            if self.running or self.out:
                raise GuestError("the guest said twice, or too late, that the command runs")
            self.running = True
        elif kind == b"K":
            self.taken += struct.unpack(">I", payload)[0]
        elif kind == b"O":
            self.out += payload
        elif kind == b"X":
            self.err += payload
        elif kind == b"Q":
            self.status = payload[0]
            self.sock.close()
            return False
        elif kind == b"F":
            raise GuestError(payload.decode())
        else:
            raise GuestError("unknown frame %r" % kind)
        return True

    def wait_for(self, text):
        while text not in self.out:
            if not self.step():
                raise GuestError("ended before %r: %r" % (text, self.out))

    def finish(self):
        while self.step():
            pass
        return self.status, self.out, self.err


def run(path, script, stdin=b"", **options):
    command = Command(path, ["/bin/sh", "-c", script], **options)
    for start in range(0, len(stdin), 65536):
        command.send(b"I", stdin[start : start + 65536])
    command.send(b"C")
    return command.finish()


def power_off(path):
    sock = connect(path)
    sock.sendall(frame(b"P"))
    sock.close()
