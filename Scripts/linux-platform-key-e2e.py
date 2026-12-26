#!/usr/bin/env python3
"""`rv run` where the cloud platform adds the key: rv never has it.

Usage: Scripts/linux-platform-key-e2e.py <path-to-rv> <certificate-directory>

Run by Scripts/linux-rv-run-e2e.sh as a throwaway account, in a network
namespace with nothing but loopback. The platform is a proxy this script
runs: the only way to api.openai.com, which it answers for with the
certificate in <certificate-directory> (trusted, like a platform's own,
through the system's CA bundle). It plays the two kinds there are:

  writes over   whatever key a request carries is replaced by the real one
  swaps         only its own stand-in, given to the machine in a variable,
                is replaced; any other key goes on as it is
  adds nothing  a platform nobody set the key up at
  refuses       a platform that lets nothing out to this host

The API then takes the real key and answers 401 to any other. Each step
prints PASS or FAIL; exit 0 when every step passes.
"""
import json, os, socket, ssl, subprocess, sys, threading

if len(sys.argv) != 3:
    sys.exit(__doc__)
RV, CERTIFICATES = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
HOME = os.environ["HOME"]
CONFIG = f"{HOME}/.config/rv"
REAL = "sk-platform-REAL-0123456789abcdef"
STAND_IN = "sbx-cs-9f8e7d6c5b4a3928"
WORD = "rv-platform-adds-this-key"
FAILED = []


def step(name, ok, detail=""):
    if not ok:
        FAILED.append(name)
    print(("PASS " if ok else "FAIL ") + name + (f"  [{detail}]" if detail and not ok else ""), flush=True)


class Platform:
    """The proxy and, behind it, the API."""

    def __init__(self):
        self.kind, self.left, self.arrived, self.stray = "writes over", [], [], []
        self.tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.tls.load_cert_chain(f"{CERTIFICATES}/server.pem", f"{CERTIFICATES}/server.key")
        self.listener = socket.create_server(("127.0.0.1", 0))
        self.address = "http://127.0.0.1:%d" % self.listener.getsockname()[1]
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while True:
            client, _ = self.listener.accept()
            threading.Thread(target=self.serve, args=(client,), daemon=True).start()

    @staticmethod
    def head(stream):
        got = b""
        while b"\r\n\r\n" not in got:
            chunk = stream.recv(4096)
            if not chunk:
                return []
            got += chunk
        return got.split(b"\r\n\r\n")[0].decode().split("\r\n")

    def serve(self, client):
        with client:
            asked = self.head(client)
            known = bool(asked) and asked[0].startswith("CONNECT api.openai.com:443 ")
            if not known:
                self.stray.append(asked[:1])
            if not known or self.kind == "refuses":
                client.sendall(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                return
            client.sendall(b"HTTP/1.1 200 OK\r\n\r\n")
            with self.tls.wrap_socket(client, server_side=True) as inner:
                request = self.head(inner)
                key = next((line.split(":", 1)[1].strip() for line in request
                            if line.lower().startswith("authorization:")), "")
                self.left.append(key)
                if self.kind == "writes over":
                    key = f"Bearer {REAL}"
                elif self.kind == "swaps":
                    key = key.replace(STAND_IN, REAL)
                self.arrived.append(key)
                status, body = ("200 OK", b"models") if key == f"Bearer {REAL}" else ("401 Unauthorized", b"bad key")
                inner.sendall(f"HTTP/1.1 {status}\r\nContent-Length: {len(body)}\r\nConnection: close\r\n\r\n".encode() + body)

    def set(self, kind):
        self.kind = kind
        self.left.clear(), self.arrived.clear(), self.stray.clear()


def secrets(source):
    os.makedirs(CONFIG, mode=0o700, exist_ok=True)
    with open(f"{CONFIG}/secrets.json", "w") as f:
        json.dump({"version": 1, "secrets": [{
            "name": "OPENAI_API_KEY", "source": {"platform": source},
            "delivery": {"gateway": {"upstream": "https://api.openai.com/v1", "baseURLEnv": "OPENAI_BASE_URL",
                                     "placeholderPrefix": "sk-", "allow": [{"methods": ["GET"], "path": "/v1/models"}]}},
        }]}, f)
    os.chmod(f"{CONFIG}/secrets.json", 0o600)


# What an SDK does: its key and base URL from the environment, through whatever proxy the environment names.
CLIENT = '''
import json, os, urllib.error, urllib.request
def ask(path):
    request = urllib.request.Request(os.environ["OPENAI_BASE_URL"] + path,
                                     headers={"Authorization": "Bearer " + os.environ["OPENAI_API_KEY"]})
    try:
        with urllib.request.urlopen(request, timeout=30) as answer:
            return answer.status, answer.read().decode()
    except urllib.error.HTTPError as error:
        return error.code, error.read().decode()
print(json.dumps({"models": ask("/models"), "elsewhere": ask("/files"), "environment": dict(os.environ)}))
'''


def rv(platform, *arguments, **variables):
    # Both proxies, as a platform sets them, and no exceptions: rv's gateway is still reached.
    environment = {"HOME": HOME, "PATH": "/usr/bin:/bin", "USER": os.environ.get("USER", "e2e"), "LANG": "C.UTF-8",
                   "HTTPS_PROXY": platform.address, "HTTP_PROXY": platform.address, "http_proxy": platform.address}
    return subprocess.run([RV, *arguments], env={**environment, **variables}, capture_output=True, text=True, timeout=120)


def run(platform, **variables):
    done = rv(platform, "run", "--secret", "OPENAI_API_KEY", "--", "/usr/bin/python3", "-c", CLIENT, **variables)
    try:
        return json.loads(done.stdout), done
    except ValueError:
        return {"models": [0, ""], "elsewhere": [0, ""], "environment": {}}, done


platform = Platform()

secrets({})
report, done = run(platform)
key = report["environment"].get("OPENAI_API_KEY", "")
step("the command asks with a placeholder and the API answers",
     key.startswith("sk-rvph_") and report["models"] == [200, "models"], done.stdout + done.stderr)
step("the request left this machine with rv's word, and arrived with the platform's key",
     platform.left == [f"Bearer {WORD}"] and platform.arrived == [f"Bearer {REAL}"], [platform.left, platform.arrived])
step("rv's rules still hold: a path outside them is refused and never leaves",
     report["elsewhere"][0] == 403 and len(platform.left) == 1, report["elsewhere"])
step("the platform's proxy was never asked for rv's own gateway", platform.stray == [], platform.stray)
step("the key is in nothing the command or rv wrote", REAL not in done.stdout + done.stderr)

platform.set("adds nothing")
report, done = run(platform)
step("a platform that adds no key: the API's refusal says where to set it up",
     report["models"][0] == 502 and "your platform added none" in report["models"][1]
     and platform.arrived == [f"Bearer {WORD}"], [report["models"], platform.arrived])

platform.set("refuses")
report, done = run(platform)
step("a platform that lets nothing out to the API: its refusal is not passed off as the API's",
     report["models"][0] == 502 and "403" in report["models"][1] and platform.left == [], report["models"])

secrets({"variable": "OPENAI_API_KEY"})
platform.set("swaps")
report, done = run(platform, OPENAI_API_KEY=STAND_IN, COPY=STAND_IN)
step("the platform's own stand-in goes out unchanged and is swapped",
     report["models"] == [200, "models"] and platform.left == [f"Bearer {STAND_IN}"]
     and platform.arrived == [f"Bearer {REAL}"], [done.stderr, platform.left, platform.arrived])
step("the command holds the stand-in under no name",
     report["environment"].get("OPENAI_API_KEY", "").startswith("sk-rvph_")
     and not [n for n, v in report["environment"].items() if STAND_IN in v], report["environment"])
platform.set("swaps")
report, done = run(platform)
step("without the platform's stand-in nothing starts",
     done.returncode == 125 and "OPENAI_API_KEY is not set; it holds your platform's stand-in" in done.stderr
     and platform.left == [], [done.returncode, done.stderr])

secrets({})
checked = rv(platform, "secrets", "check", "--json")
rows = json.loads(checked.stdout or "null")
rows = rows if isinstance(rows, list) else (rows or {}).get("secrets", [])
step("rv secrets check says that rv has no value",
     len(rows) == 1 and rows[0].get("heldByPlatform") is True and rows[0].get("fingerprint") is None, checked.stdout + checked.stderr)

records = [json.loads(line) for line in open(f"{CONFIG}/audit.jsonl")]
staged = [r for r in records if r.get("reason") == "staged for launch; your platform adds the key"]
sent = [r for r in records if r.get("detail", {}).get("event") == "forward"]
step("the audit log says who has the key, and what was sent where",
     len(staged) == 4 and all(r["detail"]["provider"] == "platform" for r in staged) and len(sent) == 4
     and all(r["detail"]["upstream"] == "api.openai.com" for r in sent)
     and not [r for r in staged + sent if "fingerprint" in r["detail"]], [len(staged), len(sent), staged[:1], sent[:1]])
kept = b""
for folder, _, names in os.walk(CONFIG):
    for name in names:
        with open(os.path.join(folder, name), "rb") as f:
            kept += f.read()
step("neither the key nor the platform's stand-in is in rv's own files",
     REAL.encode() not in kept and STAND_IN.encode() not in kept)

print(f"{'FAILED: ' + ', '.join(FAILED) if FAILED else 'every step passed'}")
sys.exit(1 if FAILED else 0)
