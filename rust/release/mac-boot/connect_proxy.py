"""A tiny CONNECT proxy with a password. Logs what it was asked for, never what was sent."""
import base64, os, select, socket, sys, threading, time
want = "Basic " + base64.b64encode(b"rv:" + os.environ["RV_PROXY_PASSWORD"].encode()).decode()
log = open(sys.argv[2], "a", buffering=1)
def serve(c):
    try:
        head = b""
        while b"\r\n\r\n" not in head and len(head) < 65536:
            d = c.recv(4096)
            if not d: return
            head += d
        lines = head.split(b"\r\n\r\n")[0].decode("latin1").split("\r\n")
        verb, target, _ = lines[0].split(" ", 2)
        headers = {k.strip().lower(): v.strip() for k, v in (l.split(":", 1) for l in lines[1:] if ":" in l)}
        ok = headers.get("proxy-authorization") == want
        log.write(f"{time.time():.3f} {verb} {target} password={'ok' if ok else 'WRONG'}\n")
        if verb != "CONNECT" or not ok:
            c.sendall(b"HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n"); return
        host, port = target.rsplit(":", 1)
        s = socket.create_connection((host.strip("[]"), int(port)), 10)
        c.sendall(b"HTTP/1.1 200 OK\r\n\r\n")
        while True:
            for r in select.select([c, s], [], [], 60)[0] or [None]:
                if r is None: return
                d = r.recv(65536)
                if not d: return
                (s if r is c else c).sendall(d)
    except Exception as e:
        log.write(f"{time.time():.3f} error {type(e).__name__} {e}\n")
    finally:
        c.close()
srv = socket.create_server(("127.0.0.1", int(sys.argv[1])))
log.write(f"listening {srv.getsockname()[1]}\n")
while True:
    threading.Thread(target=serve, args=(srv.accept()[0],), daemon=True).start()
