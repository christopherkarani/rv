# The browser of a box: Chromium, over a pipe that nobody else in the box has.
#
# rv starts this program in the box as root, and holds its input and output:
# one JSON object on each line. No agent can reach those two, so what goes over
# them (the person's keys and pictures while they sign in, and the sign-ins
# they shared) never passes an agent. Chromium runs as a user of its own.
#
# These files are one program: chromium.py, tools.py, logins.py, serving.py.
import base64, json, os, queue, re, shutil, subprocess, sys, threading, time, urllib.parse

os.umask(0o022)
# Chromium's debugging pipe is descriptors 3 and 4; nothing else gets them.
for number in (3, 4):
    os.dup2(os.open("/dev/null", os.O_RDWR), number)

# Only a test has another root than the box's.
ROOT = os.environ.get("RV_TEST_ROOT", "")
HOME = ROOT + "/run/rv-browser"
# The first line says what rv knows: where Chromium is, the tools, the logins.
setup = json.loads(sys.stdin.readline())
MOUNT, COMMAND, WEB_USER = ROOT + setup["mount"], setup["command"], int(setup["user"])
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

# ---- Chromium, over its private pipe

FLAGS = ["--headless", "--remote-debugging-pipe", "--no-first-run", "--no-default-browser-check",
         "--disable-background-networking", "--disable-component-update", "--disable-sync", "--disable-breakpad",
         "--disable-dev-shm-usage", "--disable-quic", "--disable-gpu", "--mute-audio", "--password-store=basic",
         "--force-color-profile=srgb",
         "--disable-background-timer-throttling", "--disable-backgrounding-occluded-windows", "--disable-renderer-backgrounding",
         "--window-size=1280,800"]
# rv itself answers at the sites of the keys it lends, with a certificate that
# only this box knows. No other certificate gets past Chromium's own check.
TRUSTS = ["--ignore-certificate-errors-spki-list=" + ",".join(setup["trusts"])] if setup["trusts"] else []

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
        words = [MOUNT + "/bin/chromium"] + FLAGS + TRUSTS + ["--user-data-dir=" + folder + "/profile"]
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
