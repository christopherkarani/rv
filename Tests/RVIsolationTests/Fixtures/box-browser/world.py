"""A made-up web for the box browser's proof: a shop on localhost, a staging
site that signs in through a company login page, and rv's proxy in front of
both. Used by proof.py and, by hand, to try `rv browser`."""
import base64, http.server, json, os, socket, ssl, subprocess, threading, time

SHOP = """<title>Shop</title><h1>Pricing</h1><label>Name <input id=n></label>
<select aria-label=Plan><option>Free<option>Team</select>
<button onclick="document.title='hi '+n.value;console.log('clicked',n.value)">Buy</button>
<button onclick="document.body.append(confirm('Sure?'))">Ask</button><script>console.warn('w1')</script>"""
SSO = """<title>Company login</title><form action=/ok><input name=u aria-label=Email>
<input name=p type=password aria-label=Password><button>Go</button></form>"""
HOME = """<title>Home</title><h1>Signed in here</h1><script>localStorage.tok=localStorage.tok||'LOCALSECRET';
indexedDB.open('fb',1).onupgradeneeded=e=>{e.target.result.createObjectStore('u',{keyPath:'k'}).put({k:'a',d:new Date(5)})}</script>"""


class World:
    def __init__(self, folder, chromium):
        self.root, self.asked = folder, []
        os.makedirs(folder + "/run", exist_ok=True)
        os.makedirs(folder + "/mnt/bin", exist_ok=True)
        with open(folder + "/mnt/bin/chromium", "w") as f:
            f.write('#!/bin/sh\nexec "%s" --ignore-certificate-errors "$@"\n' % chromium)
        os.chmod(folder + "/mnt/bin/chromium", 0o755)
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", folder + "/k", "-out", folder + "/c",
                        "-days", "2", "-subj", "/CN=x"], stderr=subprocess.DEVNULL, check=True)
        world = self

        class Pages(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_):
                pass

            def do_GET(self):
                host, cookies = self.headers.get("Host", ""), self.headers.get("Cookie", "")
                world.asked.append((host, self.path, cookies))
                body, heads = SHOP, []
                if host.startswith("sso."):
                    body = SSO
                    if self.path.startswith("/ok"):
                        body, heads = "", [("Set-Cookie", "sso=COMPANYSECRET; Secure; HttpOnly; Path=/"), ("Location", "https://staging.shop.test/cb")]
                elif host.startswith("staging."):
                    if self.path == "/cb":
                        body, heads = "", [("Set-Cookie", "sid=SITESECRET; Secure; HttpOnly; Path=/"),
                                           ("Set-Cookie", "wide=W; Secure; Domain=shop.test; Path=/; Max-Age=9999"), ("Location", "https://staging.shop.test/home")]
                    else:
                        body = HOME if "sid=SITESECRET" in cookies else "<title>Sign in</title><a href='https://sso.corp.test/'>Sign in with your company</a>"
                self.send_response(302 if any(k == "Location" for k, _ in heads) else 200)
                for k, v in heads:
                    self.send_header(k, v)
                self.send_header("Content-Type", "text/html")
                self.end_headers()
                self.wfile.write(body.encode())

        plain = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
        secure = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Pages)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(folder + "/c", folder + "/k")
        secure.socket = context.wrap_socket(secure.socket, server_side=True)
        for server in (plain, secure):
            threading.Thread(target=server.serve_forever, daemon=True).start()
        self.shop, self.tls = plain.server_address[1], secure.server_address[1]
        self.proxy = socket.create_server(("127.0.0.1", 0), backlog=50)
        threading.Thread(target=self.pass_on, daemon=True).start()

    def pass_on(self):
        while True:
            client, _ = self.proxy.accept()
            threading.Thread(target=self.tunnel, args=(client,), daemon=True).start()

    def tunnel(self, client):
        head = b""
        while b"\r\n\r\n" not in head:
            more = client.recv(9999)
            if not more:
                return
            head += more
        if base64.b64encode(b"rv:tok") not in head or b".test:443" not in head.split(b"\r\n")[0]:
            client.sendall(b"HTTP/1.1 403 No\r\nContent-Length: 0\r\n\r\n")
            return client.close()
        site = socket.create_connection(("127.0.0.1", self.tls))
        client.sendall(b"HTTP/1.1 200 OK\r\n\r\n")

        def copy(a, b):
            try:
                while data := a.recv(9999):
                    b.sendall(data)
            except OSError:
                pass
            try:
                b.shutdown(socket.SHUT_WR)
            except OSError:
                pass
        threading.Thread(target=copy, args=(site, client), daemon=True).start()
        copy(client, site)

    def start_line(self, logins):
        with socket.create_server(("127.0.0.1", 0)) as free:
            port = free.getsockname()[1]
        return {"mount": self.root + "/mnt", "port": port, "logins": {site: json.dumps(login) for site, login in logins.items() if login},
                "ways": ["http://rv:tok@127.0.0.1:%d" % self.proxy.getsockname()[1]]}


class Service:
    """The service as the holder runs it, and what it said."""

    def __init__(self, world, program, logins):
        self.child = subprocess.Popen(["python3", "-I", "-c", program], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
                                      env={"PATH": os.environ["PATH"], "RV_BOX_ROOT": world.root})
        self.said, self.keep, self.frames, self.lock = [], dict(logins), 0, threading.Condition()
        self.tell(**world.start_line(logins))
        threading.Thread(target=self.read, daemon=True).start()
        self.wait("ready")

    def tell(self, **words):
        self.child.stdin.write(json.dumps(words) + "\n")
        self.child.stdin.flush()

    def read(self):
        for line in self.child.stdout:
            message = json.loads(line)
            with self.lock:
                if "frame" in message:
                    self.frames += 1
                    self.tell(do="seen", n=message["n"])
                elif "keep" in message:
                    self.keep[message["keep"]["site"]] = json.loads(message["keep"]["login"] or "null")
                else:
                    self.said.append(message)
                self.lock.notify_all()

    def wait(self, kind, fits=lambda words: True, limit=20):
        until = time.time() + limit
        with self.lock:
            while True:
                for message in self.said:
                    if kind in message and fits(message[kind]):
                        self.said.remove(message)
                        return message[kind]
                if not self.lock.wait(max(0, until - time.time())):
                    raise SystemExit("no %s came; there is %s" % (kind, self.said))

    def stop(self):
        self.child.stdin.close()
        self.child.wait(10)


class Agent:
    def __init__(self, world, name):
        self.line = socket.socket(socket.AF_UNIX)
        self.line.connect(world.root + "/run/rv-browser/agent.sock")
        self.file, self.count = self.line.makefile("rw"), 0
        self.file.write(name + "\n")

    def ask(self, method, **words):
        self.count += 1
        self.file.write(json.dumps({"jsonrpc": "2.0", "id": self.count, "method": method, "params": words}) + "\n")
        self.file.flush()
        return json.loads(self.file.readline())["result"]

    def use(self, tool, **words):
        return self.ask("tools/call", name=tool, arguments=words)

    def text(self, tool, **words):
        return self.use(tool, **words)["content"][0]["text"]
