/// Libraries that ignore the address rv sets for a service (Stripe's and
/// Twilio's own) reach rv anyway inside a box: the box answers for those
/// sites itself, with a certificate that exists only in that one VM and
/// names only them. Each request goes on to rv's gateway, which puts the
/// real key in, so the agent still never holds one.
///
/// One root process per VM, started beside `rv-box-init` (neither reads
/// what the other writes) and up before the agent: it makes the
/// certificate (its signing key is deleted at once), adds it to the box's
/// own trust list, points the names at itself and serves. The root disk is
/// a fresh clone each boot, so all of it is gone when the VM stops. What
/// it knows of a launch it reads from that launch's stage folder on every
/// request (``fileName``), so agents that join later and keys that arrive
/// later need nothing started again.
///
/// Compiled into two modules like `BoxProjectVM.swift`:
/// `Packages/rv-microvm/Sources/RVMicroVMCore/BoxLocalCertificate.swift` is
/// a symlink to this file. Keep it pure: no imports, no I/O.
package enum BoxLocalCertificate {
    /// The sites whose own libraries go around rv.
    package static let sites = ["api.stripe.com", "api.twilio.com"]
    /// In the launch's stage folder: rv's gateway port and, for each stand-in
    /// a site above takes, the key it stands for.
    package static let fileName = "sites.json"
    /// Every program's list of whom to trust, in Debian's place for it.
    package static let trustedList = "/etc/ssl/certs/ca-certificates.crt"
    /// Never offered to the Mac as a port the project opened.
    package static let port = 443

    /// What each runtime needs to trust it. The list has every public
    /// authority too, so nothing else changes for them.
    package static let environment: [(name: String, value: String)] = [
        ("NODE_EXTRA_CA_CERTS", trustedList), ("REQUESTS_CA_BUNDLE", trustedList), ("SSL_CERT_FILE", trustedList),
    ]

    /// Hosts no proxy is used for: rv's relays, and the sites, which the box
    /// answers itself.
    package static let direct = (["localhost", "127.0.0.1", "::1"] + sites).joined(separator: ",")

    /// The guest process, as root. Says `ready` on stdout once it serves.
    package static func arguments(stages: String) -> [String] {
        ["python3", "-I", "-c", script, stages, String(port)] + sites
    }

    static let script = #"""
        import base64, glob, json, os, re, socket, ssl, subprocess, sys, threading

        os.umask(0o022)

        stages, port, sites = sys.argv[1], int(sys.argv[2]), sys.argv[3:]
        root = os.environ.get("RV_BOX_ROOT", "")
        folder = root + "/run/rv-sites"
        trusted = root + "/etc/ssl/certs/ca-certificates.crt"
        LIMIT = 32 * 1024 * 1024

        def openssl(*words):
            subprocess.run(("openssl",) + words, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

        def certify():
            os.makedirs(folder, mode=0o700, exist_ok=True)
            os.chmod(folder, 0o700)
            at = lambda name: folder + "/" + name
            key = ("-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes")
            allowed = ",".join("permitted;DNS:" + s for s in sites)
            openssl("req", "-x509", *key, "-keyout", at("ca.key"), "-out", at("ca.pem"), "-days", "3650",
                    "-subj", "/CN=rv, this box only", "-addext", "keyUsage=critical,keyCertSign",
                    "-addext", "nameConstraints=critical," + allowed)
            openssl("req", *key, "-keyout", at("site.key"), "-out", at("site.csr"), "-subj", "/CN=" + sites[0])
            with open(at("site.ext"), "w") as f:
                f.write("subjectAltName=" + ",".join("DNS:" + s for s in sites) + "\nextendedKeyUsage=serverAuth\n"
                        "basicConstraints=critical,CA:FALSE\n")
            openssl("x509", "-req", "-in", at("site.csr"), "-CA", at("ca.pem"), "-CAkey", at("ca.key"),
                    "-CAcreateserial", "-out", at("site.pem"), "-days", "3650", "-extfile", at("site.ext"))
            os.unlink(at("ca.key"))
            with open(at("ca.pem")) as f:
                own = f.read()
            with open(trusted) as f:
                known = f.read()
            with open(trusted + ".rv", "w") as f:
                f.write(known.rstrip("\n") + "\n" + own)
            os.chmod(trusted + ".rv", 0o644)
            os.rename(trusted + ".rv", trusted)

        def point():
            path = root + "/etc/hosts"
            try:
                with open(path) as f:
                    text = f.read()
            except FileNotFoundError:
                text = "127.0.0.1 localhost\n::1 localhost\n"
            with open(path, "w") as f:
                f.write(text.rstrip("\n") + "\n127.0.0.1 " + " ".join(sites) + "\n")

        def spoken(head):
            forms = [head]
            for coded in re.findall(rb"(?im)^authorization:[ \t]*basic[ \t]+([A-Za-z0-9+/=]+)", head):
                try:
                    forms.append(base64.b64decode(coded))
                except ValueError:
                    pass
            return b"\n".join(forms)

        def route(site, head):
            said = spoken(head)
            files = glob.glob(stages + "/*/sites.json")
            for path in sorted(files, key=lambda p: os.stat(p).st_mtime, reverse=True):
                try:
                    with open(path) as f:
                        launch = json.load(f)
                    for key in launch["keys"]:
                        if key["site"] == site and key["standIn"].encode() in said:
                            return launch["port"], key
                except (OSError, ValueError, KeyError, TypeError):
                    continue
            return None, None

        def refuse(client, status, words):
            body = json.dumps({"error": {"type": "rv", "message": words}}).encode()
            client.sendall(("HTTP/1.1 %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n"
                            % (status, len(body))).encode() + body)

        def fields(lines):
            return {l.split(b":", 1)[0].strip().lower(): l.split(b":", 1)[1].strip() for l in lines if b":" in l}

        def more(client, data):
            got = client.recv(65536)
            if not got:
                raise ValueError("ended early")
            return data + got

        # The whole body, read before any of it goes on; chunks are joined.
        def body(client, rest, said):
            if said.get(b"transfer-encoding", b"").lower() != b"chunked":
                size = int(said.get(b"content-length", b"0"))
                if size > LIMIT:
                    raise ValueError("too large")
                while len(rest) < size:
                    rest = more(client, rest)
                return rest[:size]
            whole = b""
            while True:
                while b"\r\n" not in rest:
                    rest = more(client, rest)
                line, _, rest = rest.partition(b"\r\n")
                size = int(line.split(b";")[0], 16)
                if size == 0:
                    return whole
                while len(rest) < size + 2:
                    rest = more(client, rest)
                whole += rest[:size]
                rest = rest[size + 2:]
                if len(whole) > LIMIT:
                    raise ValueError("too large")

        def answer(raw, context):
            raw.settimeout(300)
            try:
                with context.wrap_socket(raw, server_side=True) as client:
                    data = b""
                    while b"\r\n\r\n" not in data:
                        more = client.recv(65536)
                        if not more or len(data) > 65536:
                            return
                        data += more
                    head, _, rest = data.partition(b"\r\n\r\n")
                    lines = head.split(b"\r\n")
                    method, target, version = lines[0].split(b" ", 2)
                    host = next((l.split(b":", 1)[1].strip().decode("latin-1").lower() for l in lines[1:]
                                 if l.lower().startswith(b"host:")), "").split(":")[0]
                    gateway, key = route(host, head) if host in sites else (None, None)
                    if key is None:
                        return refuse(client, "401 Unauthorized",
                                      "this box has no key from rv for " + (host if host in sites else "that site")
                                      + " in this request. Ask for one with the keys server's need_key.")
                    base = key.get("base", "").encode()
                    if not target.startswith(base + b"/"):
                        return refuse(client, "403 Forbidden", "rv's key does not cover that address.")
                    said = fields(lines[1:])
                    if said.get(b"expect", b"").lower() == b"100-continue":
                        client.sendall(b"HTTP/1.1 100 Continue\r\n\r\n")
                    whole = body(client, rest, said)
                    first = b" ".join((method, b"/s/" + key["name"].encode() + target[len(base):], b"HTTP/1.1"))
                    ours = (b"connection", b"host", b"expect", b"content-length", b"transfer-encoding")
                    kept = [l for l in lines[1:] if l.split(b":", 1)[0].strip().lower() not in ours]
                    if whole or method not in (b"GET", b"HEAD", b"DELETE"):
                        kept.append(b"Content-Length: %d" % len(whole))
                    with socket.create_connection(("127.0.0.1", gateway), timeout=10) as up:
                        up.settimeout(300)
                        up.sendall(b"\r\n".join([first, b"Host: 127.0.0.1", b"Connection: close"] + kept) + b"\r\n\r\n" + whole)
                        while True:
                            data = up.recv(65536)
                            if not data:
                                break
                            client.sendall(data)
                    client.settimeout(5)
                    client.unwrap()
            except (OSError, ValueError):
                pass

        certify()
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.load_cert_chain(folder + "/site.pem", folder + "/site.key")
        context.set_alpn_protocols(["http/1.1"])
        listener = socket.socket()
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind(("127.0.0.1", port))
        listener.listen(64)
        point()
        print("ready", flush=True)
        while True:
            raw, _ = listener.accept()
            threading.Thread(target=answer, args=(raw, context), daemon=True).start()
        """#
}
