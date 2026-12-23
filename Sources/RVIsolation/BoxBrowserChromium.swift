extension BoxBrowser {
    /// The first part of ``service``: addresses, the way out through rv's proxy,
    /// and Chromium over its private pipe. Pure text, like `BoxBrowser.swift`.
    static let chromium = #"""
        import base64, json, os, queue, re, secrets, shutil, socket, subprocess, sys, threading, time, urllib.parse

        os.umask(0o022)
        # Chromium's debugging pipe is descriptors 3 and 4; nothing else gets them.
        for number in (3, 4):
            os.dup2(os.open("/dev/null", os.O_RDWR), number)

        ROOT = os.environ.get("RV_BOX_ROOT", "")
        HOME = ROOT + "/run/rv-browser"
        setup = json.loads(sys.stdin.readline())
        MOUNT, PORT, AGENT_SOCKET = setup["mount"], int(setup["port"]), HOME + "/agent.sock"
        WEB_USER = int(setup.get("webUser", 1900))
        said = threading.Lock()

        def tell(message):
            line = json.dumps(message, separators=(",", ":")) + "\n"
            with said:
                sys.stdout.write(line)
                sys.stdout.flush()

        class Refused(Exception):
            "Words for the agent or the person; nothing happened."

        def quietly(work, *words):
            try:
                return work(*words)
            except (Refused, OSError, KeyError, ValueError):
                return None

        # ---- addresses

        def host_of(url):
            try:
                return (urllib.parse.urlsplit(url).hostname or "").lower().rstrip(".")
            except ValueError:
                return ""

        def origin_of(url):
            try:
                parts = urllib.parse.urlsplit(url)
                port = parts.port
            except ValueError:
                return ""
            if parts.scheme not in ("http", "https") or not parts.hostname:
                return ""
            name = "[%s]" % parts.hostname if ":" in parts.hostname else parts.hostname.lower()
            usual = {"http": 80, "https": 443}[parts.scheme]
            return "%s://%s%s" % (parts.scheme, name, "" if port in (None, usual) else ":%d" % port)

        def is_local(url):
            "The box's own servers: the agent wrote them, so it may do anything there."
            name = host_of(url)
            return bool(origin_of(url)) and (name in ("localhost", "::1") or name.endswith(".localhost")
                                             or re.fullmatch(r"127(\.\d{1,3}){3}", name) is not None)

        def of_site(name, site):
            return name == site or name.endswith("." + site)

        def goes_to(cookie, site):
            "Whether the browser would send `cookie` to `site` or a name under it."
            domain = cookie["domain"].lower()
            bare = domain.lstrip(".")
            return of_site(bare, site) or (domain.startswith(".") and site.endswith(domain))

        def wider(cookie, site):
            "Set for a name above `site`, so other sites there would get it too."
            return not of_site(cookie["domain"].lower().lstrip("."), site)

        # ---- the way out: rv's proxy, which wants a password Chromium can't give

        class Way:
            def __init__(self):
                self.lock, self.known = threading.Lock(), {}

            def add(self, key, url):
                parts = urllib.parse.urlsplit(url)
                if parts.hostname not in ("127.0.0.1", "localhost") or not parts.port:
                    return
                named = "%s:%s" % (urllib.parse.unquote(parts.username or ""), urllib.parse.unquote(parts.password or ""))
                with self.lock:
                    self.known.pop(key, None)
                    self.known[key] = (parts.port, base64.b64encode(named.encode()) if parts.username else None)

            def drop(self, key):
                with self.lock:
                    self.known.pop(key, None)

            def newest(self):
                with self.lock:
                    return list(self.known.values())[::-1]

            def serve(self):
                listener = socket.socket()
                listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                listener.bind(("127.0.0.1", PORT))
                listener.listen(128)
                def loop():
                    while True:
                        client, _ = listener.accept()
                        threading.Thread(target=self.carry, args=(client,), daemon=True).start()
                threading.Thread(target=loop, daemon=True).start()

            def carry(self, client):
                up = None
                try:
                    client.settimeout(30)
                    data = b""
                    while b"\r\n\r\n" not in data:
                        more = client.recv(65536)
                        if not more or len(data) > 262144:
                            return
                        data += more
                    for port, word in self.newest():
                        try:
                            up = socket.create_connection(("127.0.0.1", port), timeout=5)
                            break
                        except OSError:
                            continue
                    if up is None:
                        client.sendall(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                        return
                    head, _, rest = data.partition(b"\r\n\r\n")
                    lines = [l for l in head.split(b"\r\n") if not l.lower().startswith((b"proxy-authorization:", b"proxy-connection:"))]
                    if not lines[0].startswith(b"CONNECT "):
                        # One request per connection, so every one carries the word.
                        lines = [l for l in lines if not l.lower().startswith(b"connection:")] + [b"Connection: close"]
                    if word:
                        lines.append(b"Proxy-Authorization: Basic " + word)
                    up.sendall(b"\r\n".join(lines) + b"\r\n\r\n" + rest)
                    client.settimeout(None)
                    up.settimeout(None)
                    back = threading.Thread(target=self.pour, args=(up, client), daemon=True)
                    back.start()
                    self.pour(client, up)
                    back.join()
                except OSError:
                    pass
                finally:
                    client.close()
                    if up:
                        up.close()

            @staticmethod
            def pour(source, sink):
                try:
                    while True:
                        data = source.recv(65536)
                        if not data:
                            break
                        sink.sendall(data)
                except OSError:
                    pass
                try:
                    sink.shutdown(socket.SHUT_WR)
                except OSError:
                    pass

        # ---- Chromium, over its private pipe

        FLAGS = ["--headless", "--remote-debugging-pipe", "--no-first-run", "--no-default-browser-check",
                 "--disable-background-networking", "--disable-component-update", "--disable-sync", "--disable-breakpad",
                 "--disable-dev-shm-usage", "--disable-quic", "--disable-gpu", "--mute-audio", "--password-store=basic",
                 "--force-color-profile=srgb",
                 "--disable-background-timer-throttling", "--disable-backgrounding-occluded-windows", "--disable-renderer-backgrounding", "--window-size=1280,800"]

        def walls_work():
            "Whether Chromium's own sandbox can start here as an ordinary user."
            try:
                return subprocess.run(["unshare", "-Urpn", "--fork", "true"], user=WEB_USER, group=WEB_USER, extra_groups=[],
                                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10).returncode == 0
            except (OSError, subprocess.SubprocessError):
                return False

        class Chromium:
            def __init__(self, walled, heard):
                folder = HOME + "/web"
                shutil.rmtree(folder, ignore_errors=True)
                os.makedirs(folder, mode=0o700)
                os.chown(folder, WEB_USER, WEB_USER)
                words = [MOUNT + "/bin/chromium"] + FLAGS + ["--proxy-server=http://127.0.0.1:%d" % PORT, "--user-data-dir=" + folder + "/profile"]
                words += [] if walled else ["--no-sandbox"]
                its_in, self.out = os.pipe()
                self.back, its_out = os.pipe()
                os.dup2(its_in, 3)
                os.dup2(its_out, 4)
                try:
                    self.process = subprocess.Popen(
                        words + ["about:blank"], pass_fds=(3, 4), user=WEB_USER, group=WEB_USER, extra_groups=[], cwd=folder,
                        start_new_session=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                        env={"PATH": "/usr/bin:/bin", "HOME": folder, "LANG": "C.UTF-8", "TZ": os.environ.get("TZ", "")})
                finally:
                    for number in (3, 4):
                        os.dup2(os.open("/dev/null", os.O_RDWR), number)
                    os.close(its_in)
                    os.close(its_out)
                self.lock, self.count, self.waiting, self.alive = threading.Lock(), 0, {}, True
                self.events, self.heard = queue.Queue(), heard
                threading.Thread(target=self.read, daemon=True).start()
                threading.Thread(target=self.hand_on, daemon=True).start()

            def read(self):
                data = b""
                while True:
                    try:
                        more = os.read(self.back, 1 << 20)
                    except OSError:
                        more = b""
                    if not more:
                        break
                    data += more
                    *whole, data = data.split(b"\0")
                    for raw in whole:
                        message = json.loads(raw)
                        if "id" in message:
                            with self.lock:
                                waits = self.waiting.pop(message["id"], None)
                            if waits:
                                waits.put(message)
                        else:
                            self.events.put(message)
                with self.lock:
                    self.alive = False
                    left, self.waiting = self.waiting, {}
                for waits in left.values():
                    waits.put({"error": {"message": "the browser stopped"}})
                self.events.put(None)
                self.process.wait()

            def hand_on(self):
                while True:
                    message = self.events.get()
                    if message is None:
                        return self.heard("gone", {}, None)
                    quietly(self.heard, message["method"], message.get("params", {}), message.get("sessionId"))

            def send(self, method, params=None, session=None, waits=None):
                with self.lock:
                    if not self.alive:
                        raise Refused("the browser stopped; try again")
                    self.count += 1
                    number = self.count
                    if waits is not None:
                        self.waiting[number] = waits
                    message = {"id": number, "method": method, "params": params or {}}
                    if session:
                        message["sessionId"] = session
                    data = json.dumps(message).encode() + b"\0"
                    try:
                        while data:
                            data = data[os.write(self.out, data):]
                    except OSError:
                        raise Refused("the browser stopped; try again") from None
                return number

            def ask(self, method, params=None, session=None, timeout=30):
                waits = queue.Queue()
                number = self.send(method, params, session, waits)
                try:
                    answer = waits.get(timeout=timeout)
                except queue.Empty:
                    with self.lock:
                        self.waiting.pop(number, None)
                    raise Refused("the page did not answer within %d seconds" % timeout) from None
                if "error" in answer:
                    raise Refused(answer["error"].get("message", "the browser refused"))
                return answer.get("result", {})

            def stop(self):
                try:
                    os.killpg(self.process.pid, 9)
                except OSError:
                    pass
        """#
}
