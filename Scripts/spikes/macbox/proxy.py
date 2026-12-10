#!/usr/bin/env python3
"""Scripts/spikes/macbox/proxy.py: a tiny HTTP proxy for spike S1.

Stands in for rv's per-run egress proxy: CONNECT tunnels and plain HTTP
requests, on 127.0.0.1 only, with one log line per request so a probe can be
matched to what really left the guest. With --require-auth it answers 407
unless the request carries that Basic credential, as rv's proxy does.
"""
import argparse
import base64
import select
import socket
import socketserver
import sys
import time
from urllib.parse import urlsplit

ARGS = None
LOG = None


def log(line):
    LOG.write(time.strftime("%H:%M:%S ") + line + "\n")
    LOG.flush()


def pump(a, b):
    sockets = [a, b]
    while True:
        readable, _, _ = select.select(sockets, [], [], 120)
        if not readable:
            return
        for s in readable:
            data = s.recv(65536)
            if not data:
                return
            (b if s is a else a).sendall(data)


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        try:
            request = self.rfile.readline(65536).decode("latin-1").strip()
            if not request:
                return
            headers = {}
            raw_headers = []
            while True:
                line = self.rfile.readline(65536).decode("latin-1")
                if line in ("\r\n", "\n", ""):
                    break
                raw_headers.append(line)
                name, _, value = line.partition(":")
                headers[name.strip().lower()] = value.strip()
            method, target, _ = (request.split(" ") + ["", ""])[:3]
            agent = headers.get("user-agent", "-")
            credential = headers.get("proxy-authorization", "")
            authed = "no"
            if credential.lower().startswith("basic "):
                authed = "yes" if base64.b64decode(credential[6:]).decode("latin-1") == (ARGS.require_auth or "") else "wrong"
            if ARGS.require_auth and authed != "yes":
                log(f"407 {method} {target} auth={authed} agent={agent!r}")
                self.wfile.write(b"HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"rv-spike\"\r\nContent-Length: 0\r\n\r\n")
                return
            if method == "CONNECT":
                host, _, port = target.rpartition(":")
                upstream = socket.create_connection((host, int(port)), timeout=30)
                self.wfile.write(b"HTTP/1.1 200 Connection established\r\n\r\n")
                log(f"200 CONNECT {target} auth={authed} agent={agent!r}")
                pump(self.connection, upstream)
                upstream.close()
                return
            parts = urlsplit(target)
            upstream = socket.create_connection((parts.hostname, parts.port or 80), timeout=30)
            path = parts.path or "/"
            if parts.query:
                path += "?" + parts.query
            kept = [h for h in raw_headers if not h.lower().startswith(("proxy-authorization", "proxy-connection", "connection"))]
            upstream.sendall((f"{method} {path} HTTP/1.1\r\n" + "".join(kept) + "Connection: close\r\n\r\n").encode("latin-1"))
            log(f"200 {method} {target} auth={authed} agent={agent!r}")
            pump(self.connection, upstream)
            upstream.close()
        except Exception as error:  # a spike tool: log and carry on
            log(f"ERR {error!r}")


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


def main():
    global ARGS, LOG
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=18080)
    parser.add_argument("--log", default="-")
    parser.add_argument("--require-auth", default=None, help="user:password")
    ARGS = parser.parse_args()
    LOG = sys.stdout if ARGS.log == "-" else open(ARGS.log, "a")
    log(f"proxy on 127.0.0.1:{ARGS.port} require_auth={'yes' if ARGS.require_auth else 'no'}")
    Server(("127.0.0.1", ARGS.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
