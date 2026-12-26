#!/usr/bin/env python3
"""Real-binary proof of the Phase 7 MCP gateway features (7.1, 7.2, 7.3, 7.6).

Usage: Scripts/mcp-phase7-proof.py <path-to-rv>

Runs rv under a throwaway HOME in a temp dir, never the real ~/.config/rv;
on Linux under the home of the throwaway account it runs as (see below).
With RV_PROOF_KEYRING=1 (Linux) it also gives that account a session bus and
a GNOME keyring, in the account's empty /run/user/<uid>, and proves that the
OAuth tokens move there (7.1), and that a local server that lists a secret
under `placeholders` spends it without ever holding it (its key is in that
keyring, its upstream a stand-in API here, with the certificate in
RV_PROOF_CERTIFICATES).
Each section writes mcp.json by hand, trusts it as the owner would, lists
its tools once through `rv mcp serve` and trusts again to pin them, then
drives `rv mcp serve` as an MCP client would.

Trusting needs the device owner. On Linux that is the approvals custodian
checking the login password, so the script needs `rv mcp custodian status`
to answer and RV_PROOF_PASSWORD to hold this account's password, which it
types on a pseudo-terminal; without a custodian rv never trusts mcp.json
(Scripts/mcp-approvals-proof.py proves that). Run it as
`sudo RV_E2E_PROOFS=1 Scripts/linux-custodian-e2e.sh`, which sets both up
for a throwaway account. On macOS rv keeps its approvals key in the login
Keychain and asks for Touch ID or the password itself, so the script
refuses there unless RV_LIVE_KEYCHAIN=1, and you answer each prompt.
Exit 0 when every step passes.
"""
import atexit, base64, contextlib, json, os, pty, re, select, shutil, socket, ssl, stat, subprocess, sys, time

if len(sys.argv) != 2:
    sys.exit(__doc__)
if sys.platform == "darwin" and os.environ.get("RV_LIVE_KEYCHAIN") != "1":
    sys.exit("refusing on macOS: rv would write the login Keychain (set RV_LIVE_KEYCHAIN=1 to accept)")
RV = os.path.abspath(sys.argv[1])
PASSWORD = os.environ.pop("RV_PROOF_PASSWORD", None)
if sys.platform != "darwin":
    status = subprocess.run([RV, "mcp", "custodian", "status"], capture_output=True, text=True, timeout=60)
    if "installed and answering" not in status.stdout or PASSWORD is None:
        sys.exit("needs the approvals custodian and RV_PROOF_PASSWORD (this account's login password): without them "
                 "rv never trusts mcp.json on Linux. Run: sudo RV_E2E_PROOFS=1 Scripts/linux-custodian-e2e.sh\n"
                 + (status.stdout + status.stderr).strip())


def scratch_root(prefix):
    """A new private directory under /tmp. rv refuses a server argument that
    looks like a secret, and paths under a mkdtemp name (or a pid) can have
    that shape: a long run of letters and digits mixed, or one that spells a
    token prefix. So the name spells the pid in the letters a to j only."""
    letters = lambda n: "".join("abcdefghij"[int(d)] for d in str(n))
    for n in range(1000):
        path = f"/tmp/{prefix}{letters(os.getpid())}-{letters(n)}"
        try:
            os.mkdir(path, 0o700)
            return path
        except FileExistsError:
            continue
    sys.exit("could not make a scratch directory under /tmp")


ROOT = scratch_root("rv-phase7-")
HOME = f"{ROOT}/home"
if sys.platform != "darwin":
    # The Linux cage runs a local server only under the account's own home,
    # the one `~` named in the review, so HOME is this (throwaway) account's.
    # Refuse rather than touch an rv configuration that is already there.
    import pwd
    HOME = pwd.getpwuid(os.getuid()).pw_dir
    for existing in (f"{HOME}/.config/rv", f"{HOME}/.cursor"):
        if os.path.exists(existing):
            sys.exit(f"{existing} exists; run this as a throwaway account (Scripts/linux-custodian-e2e.sh does)")
CONFIG = f"{HOME}/.config/rv"
os.makedirs(CONFIG, mode=0o700, exist_ok=True)
ENV = {"HOME": HOME, "PATH": "/usr/bin:/bin", "USER": os.environ.get("USER", "ubuntu"), "LANG": "C.UTF-8"}


def ephemeral_keychain():
    """macOS file-keychain lookup honors $HOME, so a throwaway HOME has no
    login keychain and SecItemAdd fails (or prompts). Create one inside
    the throwaway HOME and restore the user's search list verbatim."""
    def listed():
        out = subprocess.run(["security", "list-keychains", "-d", "user"],
                             capture_output=True, text=True).stdout
        return re.findall(r'"([^"]+)"', out)

    original = listed()
    keychains = f"{HOME}/Library/Keychains"
    os.makedirs(keychains, exist_ok=True)
    created = f"{keychains}/login.keychain-db"
    subprocess.run(["security", "create-keychain", "-p", "", created], check=True, capture_output=True)

    def restore():
        subprocess.run(["security", "delete-keychain", created], capture_output=True)
        if original:
            subprocess.run(["security", "list-keychains", "-d", "user", "-s", *original],
                           capture_output=True)

    atexit.register(restore)


if sys.platform == "darwin":
    ephemeral_keychain()
FIXTURE = f"{ROOT}/fixture.py"
STEPS = []


def step(name, ok, detail=""):
    STEPS.append((name, ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{detail}]" if detail else ""), flush=True)


def rv(*args, stdin=subprocess.DEVNULL):
    return subprocess.run([RV, *args], env=ENV, stdin=stdin, capture_output=True, text=True, timeout=60)


def pty_run(args, answers):
    """Runs rv on a fresh pseudo-terminal, as the owner sitting at it. `answers`
    is a list of (text to wait for, line to type), used in order."""
    pid, fd = pty.fork()
    if pid == 0:
        os.execve(RV, [RV, *args], ENV)
    out, pending, seen = b"", list(answers), 0
    deadline = time.time() + 60
    while time.time() < deadline:
        ready, _, _ = select.select([fd], [], [], 0.2)
        if ready:
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            out += chunk
        text = out.decode(errors="replace")
        if pending and pending[0][0] in text[seen:]:
            seen = len(text)
            os.write(fd, (pending.pop(0)[1] + "\n").encode())
    else:
        os.kill(pid, 9)
    _, status = os.waitpid(pid, 0)
    return os.waitstatus_to_exitcode(status), out.decode(errors="replace")


# The owner's answer to the device-owner prompt: the login password, checked
# by the custodian on Linux. On macOS rv asks through its own prompt.
OWNER = [("assword", PASSWORD)] if PASSWORD is not None else []


def last_line(out):
    lines = [l for l in out.strip().splitlines() if l.strip()]
    return lines[-1] if lines else ""


def pin_tools(label, env=None, search=False):
    """Lists every server's tools once through `rv mcp serve`, which queues
    their definitions for review, then trusts again, which pins them: until
    then even an allowed tool asks. A definition pinned by an earlier section
    stays pinned, so there may be nothing new to pin."""
    g = Gateway(env=env)
    if search:
        g.call("queue", "rv_search_tools", {})  # search mode lists upstream tools only when searched
    g.close()
    code, out = pty_run(["mcp", "trust"], OWNER)
    step(f"{label}: tool definitions reviewed and pinned", code == 0, last_line(out))


def write_and_trust(config, label, env=None, pin=True):
    path = f"{CONFIG}/mcp.json"
    with open(path, "w") as f:
        json.dump(config, f, indent=2)
    os.chmod(path, 0o600)
    code, out = pty_run(["mcp", "trust"], OWNER)
    step(f"{label}: trusted by the owner", code == 0 and "trusted mcp.json" in out, last_line(out))
    if pin:
        pin_tools(label, env, search=config.get("toolMode") == "search")
    return out


with open(FIXTURE, "w") as f:
    f.write('''import json, sys
TOOLS = [{"name": "query", "description": "Run SQL", "inputSchema": {"type": "object"}},
         {"name": "tables", "inputSchema": {"type": "object"}}]
for line in sys.stdin:
    msg = json.loads(line)
    if "id" not in msg:
        continue
    m, i = msg.get("method"), msg["id"]
    if m == "initialize":
        r = {"protocolVersion": msg["params"]["protocolVersion"], "capabilities": {"tools": {}}, "serverInfo": {"name": "fx", "version": "1"}}
    elif m == "tools/list":
        r = {"tools": TOOLS}
    elif m == "tools/call":
        r = {"content": [{"type": "text", "text": "ran " + msg["params"]["name"] + " " + json.dumps(msg["params"].get("arguments", {}), sort_keys=True)}]}
    else:
        print(json.dumps({"jsonrpc": "2.0", "id": i, "error": {"code": -32601, "message": "nope"}}), flush=True); continue
    print(json.dumps({"jsonrpc": "2.0", "id": i, "result": r}), flush=True)
''')


class Gateway:
    def __init__(self, elicitation=False, env=None, args=None):
        self.err = f"{ROOT}/serve-{time.time_ns()}.err"
        self.p = subprocess.Popen([RV, "mcp", "serve", *(args or [])], env=env or ENV, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=open(self.err, "w+"), text=True, bufsize=1)
        caps = {"elicitation": {}} if elicitation else {}
        self.send({"jsonrpc": "2.0", "id": 0, "method": "initialize",
                   "params": {"protocolVersion": "2025-06-18", "capabilities": caps, "clientInfo": {"name": "e2e", "version": "1"}}})
        self.recv()
        self.send({"jsonrpc": "2.0", "method": "notifications/initialized"})
        self.send({"jsonrpc": "2.0", "id": "list", "method": "tools/list"})
        listed = self.recv()
        # A refused serve answers every request with a JSON-RPC error; keep
        # it, and serve's stderr, so the step that fails says why.
        self.error = None if "result" in listed else (listed.get("error"), open(self.err).read().strip())
        self.tools = listed.get("result", {}).get("tools", [])
        if self.error:
            print("  rv mcp serve refused:", json.dumps(self.error[0]), "|", self.error[1][-300:], flush=True)

    def send(self, msg):
        self.p.stdin.write(json.dumps(msg) + "\n")
        self.p.stdin.flush()

    def recv(self):
        return json.loads(self.p.stdout.readline())

    def call(self, cid, name, args):
        self.send({"jsonrpc": "2.0", "id": cid, "method": "tools/call", "params": {"name": name, "arguments": args}})
        return self.recv()

    def close(self):
        self.p.stdin.close()
        self.p.wait(timeout=10)


def outcomes():
    """One mcp.call record per call: its outcome. A forwarded call also has
    a record written before it was forwarded (stage forward)."""
    records = [json.loads(l) for l in open(f"{CONFIG}/audit.jsonl")]
    return [r for r in records if r["kind"] == "mcp.call" and r["detail"].get("stage") != "forward"]


def text_of(reply):
    return "".join(c.get("text", "") for c in reply.get("result", {}).get("content", []))


def host_cages():
    if sys.platform == "darwin":
        return True
    helper = os.path.join(os.path.dirname(RV), "rv-isolation-exec")
    try:
        report = subprocess.run([helper, "--landlock-abi"], capture_output=True, text=True, timeout=30).stdout.split()
    except OSError:
        return False
    return len(report) == 1 and report[0].isdigit() and int(report[0]) >= 4


HOST_CAGES = host_cages()

# The keyring half of 7.1, on Linux when the caller made /run/user/<uid>.
KEYRING = os.environ.pop("RV_PROOF_KEYRING", None) == "1"
RUNTIME = f"/run/user/{os.getuid()}"
# A certificate for localhost that rv trusts here (Scripts/throwaway-localhost-ca.sh).
CERTIFICATES = os.environ.pop("RV_PROOF_CERTIFICATES", None)


def until(ready, seconds=10):
    """Whether `ready()` came true in time."""
    deadline = time.time() + seconds
    while time.time() < deadline:
        if ready():
            return True
        time.sleep(0.05)
    return False


def session_env():
    return {**ENV, "XDG_RUNTIME_DIR": RUNTIME, "DBUS_SESSION_BUS_ADDRESS": f"unix:path={RUNTIME}/bus"}


def start_bus():
    """This account's session bus, where a login session has it. It starts no
    service by itself, so the keyring is there only when this script says so."""
    config = f"{ROOT}/bus.conf"
    with open(config, "w") as f:
        f.write(f"""<busconfig><type>session</type><listen>unix:path={RUNTIME}/bus</listen><auth>EXTERNAL</auth>
<policy context="default"><allow send_destination="*" eavesdrop="true"/><allow eavesdrop="true"/><allow own="*"/></policy>
</busconfig>""")
    bus = subprocess.Popen(["dbus-daemon", f"--config-file={config}", "--nofork", "--nopidfile"], env=session_env())
    atexit.register(bus.kill)
    is_socket = lambda: os.path.exists(f"{RUNTIME}/bus") and stat.S_ISSOCK(os.stat(f"{RUNTIME}/bus").st_mode)
    if not until(is_socket):
        sys.exit(f"no session bus came up at {RUNTIME}/bus")


def start_keyring():
    """An unlocked GNOME keyring on that bus."""
    ring = subprocess.Popen(["gnome-keyring-daemon", "--foreground", "--unlock", "--components=secrets"], env=session_env(),
                            stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    ring.stdin.write(b"proof")
    ring.stdin.close()
    atexit.register(ring.kill)
    unlocked = lambda: "b false" in subprocess.run(
        ["busctl", "--user", "get-property", "org.freedesktop.secrets", "/org/freedesktop/secrets/aliases/default",
         "org.freedesktop.Secret.Collection", "Locked"], env=session_env(), capture_output=True, text=True).stdout
    if not until(unlocked):
        sys.exit("the GNOME keyring did not come up unlocked")
    return ring


def keyring_tokens():
    """What the keyring holds for acme, asked the way any program can."""
    found = subprocess.run(["secret-tool", "lookup", "service", "rv.mcp.oauth", "account", "acme"], env=session_env(),
                           capture_output=True, text=True, timeout=30)
    return json.loads(found.stdout) if found.stdout else None


def keyring_steps(store, server_base, in_file):
    """Tokens that sit in a file go into the keyring once there is one that
    asks nobody for a password, and the file goes last."""
    marker = os.path.join(os.path.dirname(store), ".acme.keyring")
    in_doctor = lambda: [c["summary"] for c in json.loads(rv("doctor", "--json").stdout)["problems"] if c["id"] == "mcp-token-files"]
    step("7.1 doctor names a sign-in kept in a file", in_doctor() == ["An MCP server's sign-in is in a plain file"])
    start_bus()
    started = time.time()
    g = Gateway()
    reply = g.call(32, "whoami", {})
    g.close()
    step("7.1 a session bus without a keyring: serve works and the file stays", "OAUTH_ACCESS_TOKEN" in text_of(reply)
         and json.load(open(store)) == in_file and not os.path.exists(marker), f"{time.time() - started:.1f} s")
    ring = start_keyring()
    subprocess.run(["busctl", "--user", "call", "org.freedesktop.secrets", "/org/freedesktop/secrets", "org.freedesktop.Secret.Service",
                    "Lock", "ao", "1", "/org/freedesktop/secrets/aliases/default"], env=session_env(), check=True, capture_output=True)
    started = time.time()
    Gateway().close()
    step("7.1 a locked keyring is not asked for its password, and the file stays", json.load(open(store)) == in_file
         and not os.path.exists(marker), f"{time.time() - started:.1f} s")
    ring.kill()
    ring.wait()
    ring = start_keyring()
    g = Gateway()
    reply = g.call(33, "whoami", {})
    step("7.1 with an open keyring serve moves the tokens there", "OAUTH_ACCESS_TOKEN" in text_of(reply)
         and keyring_tokens() == in_file and not os.path.exists(store) and os.path.exists(marker), ", ".join(sorted(os.listdir(os.path.dirname(store)))))
    urllib.request.urlopen(urllib.request.Request(f"{server_base}/auth/expire", method="POST"), timeout=5).read()
    reply = g.call(34, "whoami", {})
    g.close()
    third = keyring_tokens()
    step("7.1 a refresh saves the new tokens in the keyring, not in a file", "OAUTH_ACCESS_TOKEN" in text_of(reply) and third is not None
         and third["accessToken"] != in_file["accessToken"] and third["refreshToken"] != in_file["refreshToken"] and not os.path.exists(store))
    step("7.1 doctor has nothing to say about a sign-in in the keyring", in_doctor() == [])
    ring.kill()
    ring.wait()
    r = rv("mcp", "connect", "acme", "--forget")
    step("7.1 --forget fails while the keyring cannot be asked", r.returncode != 0 and "from your keyring" in r.stderr and os.path.exists(marker),
         r.stderr.strip()[:160])
    r = rv("mcp", "serve")
    step("7.1 serve says that the sign-in is in a keyring it cannot read", "its sign-in is in the desktop keyring" in r.stderr, r.stderr.strip()[:160])
    start_keyring()
    r = rv("mcp", "connect", "acme", "--forget")
    step("7.1 --forget deletes the tokens from the keyring", r.returncode == 0 and keyring_tokens() is None and not os.path.exists(marker),
         (r.stdout + r.stderr).strip()[:160])
    # A new sign-in with the keyring there never touches a file.
    connect = subprocess.Popen([RV, "mcp", "connect", "acme", "--no-browser"], env=ENV, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    connect.stderr.readline()
    urllib.request.urlopen(connect.stderr.readline().strip(), timeout=10).read()
    stdout, stderr = connect.communicate(timeout=60)
    step("7.1 connect stores the tokens in the keyring", connect.returncode == 0 and "tokens stored in your keyring" in stdout
         and keyring_tokens() is not None and not os.path.exists(store), (stdout + stderr).strip()[:160])


def server(**extra):
    # Local servers need an explicit sandbox where the cage is enforced
    # (macOS, and Linux with Landlock ABI 4 and seccomp filters) and are
    # refused with one elsewhere.
    base = {"name": "db", "command": "/usr/bin/python3", "args": ["-u", FIXTURE]}
    if HOST_CAGES:
        base["sandbox"] = {"network": False}
    return {**base, **extra}


# 7.2 argument-aware rules
out = write_and_trust({"version": 1, "servers": [server(tools={
    "allow": ["*"],
    "ask": [{"tool": "query", "when": {"/database": {"in": ["prod", "billing"]}}}],
    "deny": [{"tool": "query", "when": {"/sql": {"glob": "DROP *"}}}, {"tool": "query", "when": {"/limit": {">": 1000}}}],
})]}, "7.2 rules")
step("7.2 trust review lists the rules", 'ask query when /database in ["prod","billing"]' in out and "deny query when /sql glob" in out)
g = Gateway()
query = next(t for t in g.tools if t["name"] == "query")
step("7.2 listing marks the ruled tool", query["description"].startswith("[rv: some arguments need"), query["description"])
reply = g.call(1, "query", {"database": "test", "sql": "SELECT 1", "limit": 10})
step("7.2 test database runs", text_of(reply).startswith("ran query"), text_of(reply))
reply = g.call(2, "query", {"database": "prod", "sql": "SELECT 1"})
step("7.2 prod database asks", "rv paused this call" in text_of(reply), text_of(reply)[:60])
reply = g.call(3, "query", {"database": "test", "sql": "DROP TABLE users"})
step("7.2 DROP is denied", "rv policy denies db tool query" in text_of(reply) and reply["result"]["isError"], text_of(reply)[:60])
reply = g.call(4, "query", {"database": "test", "sql": "SELECT 1", "limit": 5000})
step("7.2 limit over 1000 is denied", "rv policy denies" in text_of(reply))
reply = g.call(5, "query", {"sql": "SELECT 1"})
step("7.2 missing database falls through to allow", text_of(reply).startswith("ran query"))
g.close()
pending = rv("mcp", "pending").stdout
approval = re.search(r"([0-9a-f]{8})", pending).group(1) if re.search(r"([0-9a-f]{8})", pending) else ""
code, out = pty_run(["mcp", "approve", approval, "--always"], [("confirmation code", "AAAAA-AAAAA"), *OWNER])
step("7.2 approve --always refuses a ruled tool", code != 0 and "has argument rules" in out, out.strip().splitlines()[-1] if out else "")
calls = rv("audit", "--kind", "mcp.call", "--json").stdout.replace(" ", "")
step("7.2 audit records the denial", '"policy":"deny"' in calls)

# 7.6 tamper-evident audit (the 7.2 run above wrote real audit.jsonl lines)
import hashlib, http.server, threading
AUDIT = f"{CONFIG}/audit.jsonl"
lines = open(AUDIT, "rb").read().split(b"\n")[:-1]
prevs = [json.loads(l).get("prev") for l in lines]
linked = prevs[0] == "0" * 64 and all(prevs[i] == hashlib.sha256(lines[i - 1]).hexdigest() for i in range(1, len(lines)))
step("7.6 every line carries prev = sha256 of the line before", len(lines) > 3 and linked, f"{len(lines)} lines")
head = hashlib.sha256(lines[-1]).hexdigest()
v = rv("audit", "verify")
step("7.6 verify: intact", v.returncode == 0 and v.stdout.startswith(f"audit chain intact: {len(lines)} lines, head {head}"), v.stdout.strip())
vj = json.loads(rv("audit", "verify", "--json").stdout)
step("7.6 verify --json", vj["lines"] == len(lines) and vj["head"] == head and "firstBreak" not in vj)

received = []


class Receiver(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        received.extend(json.loads(self.rfile.read(int(self.headers["Content-Length"]))))
        self.send_response(200)
        self.end_headers()

    def log_message(self, *a):
        pass


httpd = http.server.HTTPServer(("127.0.0.1", 0), Receiver)
threading.Thread(target=httpd.serve_forever, daemon=True).start()
f = rv("audit", "forward", "--to", f"http://127.0.0.1:{httpd.server_port}/siem")
chained = [e["unmapped"] for e in received if "rv_chain_head" in e.get("unmapped", {})]
step("7.6 forward: OCSF events carry rv_prev and rv_chain_head", f.returncode == 0 and len(chained) == len(lines)
     and chained[-1]["rv_chain_head"] == head and all(chained[i]["rv_prev"] == chained[i - 1]["rv_chain_head"] for i in range(1, len(chained))),
     f.stdout.strip())
httpd.shutdown()

original = open(AUDIT, "rb").read()
edited = original.replace(b'"policy":"deny"', b'"policy":"allow"', 1)
open(AUDIT, "wb").write(edited)
v = rv("audit", "verify")
step("7.6 verify: an edited line breaks the chain", v.returncode == 1 and "BROKEN at line" in v.stdout and "prev does not match" in v.stdout,
     v.stdout.strip().splitlines()[0])
open(AUDIT, "wb").write(b"\n".join(l for i, l in enumerate(original.split(b"\n")) if i != 1))
v = rv("audit", "verify")
step("7.6 verify: a deleted line breaks the chain", v.returncode == 1 and "BROKEN at line 2" in v.stdout, v.stdout.strip().splitlines()[0])
open(AUDIT, "wb").write(original)
step("7.6 verify: restored file is intact again", rv("audit", "verify").returncode == 0)

i = rv("audit", "forward", "--install", "--to", "https://siem.example.com/rv", "--header", "Authorization=Bearer ${secret:SIEM}")
if sys.platform == "darwin":
    plist = f"{HOME}/Library/LaunchAgents/dev.rv.audit-forward.plist"
    step("7.6 --install writes the LaunchAgent", i.returncode == 0 and os.path.exists(plist) and "StartInterval" in open(plist).read(), i.stdout.splitlines()[0])
else:
    step("7.6 --install on Linux prints a cron line", i.returncode == 1 and "*/5 * * * *" in i.stderr and "'audit' 'forward' '--to'" in i.stderr,
         i.stderr.strip().splitlines()[-1][:70])
i = rv("audit", "forward", "--install", "--to", "https://siem.example.com/rv", "--header", "Authorization=Bearer plain-token-value")
step("7.6 --install refuses a literal header", i.returncode == 1 and "${secret:NAME}" in i.stderr and "plain-token-value" not in i.stderr + i.stdout)

# 7.3 search tool mode (two servers, so names carry the server prefix)
out = write_and_trust({"version": 1, "toolMode": "search", "servers": [
    server(tools={"allow": ["*"], "deny": ["tables"]}),
    {**server(tools={"allow": ["*"], "ask": ["query"]}), "name": "wh"},
]}, "7.3 search")
step("7.3 trust review names the mode", "tool mode search" in out)
g = Gateway()
step("7.3 listing holds only the two rv tools", [t["name"] for t in g.tools] == ["rv_search_tools", "rv_call_tool"])
reply = g.call(10, "rv_search_tools", {"query": "sql"})
found = sorted(t["name"] for t in reply["result"]["structuredContent"]["tools"])
step("7.3 search finds tools on both servers", found == ["db__query", "wh__query"], ", ".join(found))
reply = g.call(11, "rv_search_tools", {})
found = [t["name"] for t in reply["result"]["structuredContent"]["tools"]]
step("7.3 a denied tool is not searchable", "db__tables" not in found and "wh__tables" in found, ", ".join(found))
reply = g.call(12, "rv_call_tool", {"name": "db__query", "arguments": {"sql": "SELECT 2"}})
step("7.3 rv_call_tool runs an allowed tool", text_of(reply) == 'ran query {"sql": "SELECT 2"}', text_of(reply))
reply = g.call(13, "rv_call_tool", {"name": "wh__query", "arguments": {"sql": "SELECT 3"}})
step("7.3 rv_call_tool still asks", "rv paused this call: wh tool query" in text_of(reply), text_of(reply)[:50])
reply = g.call(14, "rv_call_tool", {"name": "db__tables"})
step("7.3 rv_call_tool still denies", "rv policy denies db tool tables" in text_of(reply))
g.close()
calls = outcomes()[-3:]
step("7.3 audit names the real tools", [(c["subject"], c["detail"].get("policy")) for c in calls]
     == [("db/query", "allow"), ("wh/query", "ask"), ("db/tables", "deny")], str([c["subject"] for c in calls]))

# 7.1 remote servers: streamable HTTP, legacy SSE, header secrets, import, setup, OAuth
import atexit, secrets as pysecrets, urllib.request
REMOTE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "mcp-remote-fixture.py")


def remote_fixture(*args):
    log = open(f"{ROOT}/remote-{time.time_ns()}.log", "w+")
    p = subprocess.Popen(["/usr/bin/python3", "-u", REMOTE, *args], stdout=subprocess.PIPE, stderr=log, text=True)
    atexit.register(p.kill)
    return p, int(p.stdout.readline().split()[1]), log


TOKEN = "fx" + pysecrets.token_hex(16)
fx, port, fx_log = remote_fixture("--token", TOKEN)
base = f"http://127.0.0.1:{port}"
with open(f"{CONFIG}/secrets.json", "w") as f:
    json.dump({"version": 1, "secrets": [{"name": "FIXTURE_TOKEN", "source": {"hostEnvironment": {"variable": "RV_PROOF_TOKEN"}},
                                          "delivery": {"environment": {}}}]}, f)
os.chmod(f"{CONFIG}/secrets.json", 0o600)
ENV_T = {**ENV, "RV_PROOF_TOKEN": TOKEN}
auth = {"Authorization": "Bearer ${secret:FIXTURE_TOKEN}"}
out = write_and_trust({"version": 1, "servers": [
    {"name": "web", "url": f"{base}/mcp", "headers": {**auth, "X-Team": "eng"}, "tools": {"allow": ["*"], "deny": ["delete_all"]}},
    {"name": "old", "url": f"{base}/sse", "transport": "sse", "headers": auth, "tools": {"allow": ["*"], "ask": ["delete_all"]}},
]}, "7.1 remote", env=ENV_T)
# The fixture posts legacy messages to its one open stream; wait until the
# listing's stream is gone before the next gateway opens its own.
deadline = time.time() + 10
while time.time() < deadline and (fx_log.seek(0) or "CLOSED legacy" not in fx_log.read()):
    time.sleep(0.1)
step("7.1 trust review shows URL, transport and header names, never the token",
     f"web: {base}/mcp (remote, streamable HTTP)" in out and "old: " in out and "legacy SSE" in out
     and "Authorization → secret FIXTURE_TOKEN" in out and TOKEN not in out)
g = Gateway(env=ENV_T)
names = sorted(t["name"] for t in g.tools)
step("7.1 tools from both transports; deny hides web delete_all",
     {"web__echo", "web__whoami", "old__echo", "old__delete_all"} <= set(names) and "web__delete_all" not in names,
     ", ".join(names) + " | " + open(g.err).read()[-400:])
reply = g.call(20, "web__whoami", {})
step("7.1 streamable HTTP: header secret sent, scrubbed from the reply",
     text_of(reply) == "authorization=Bearer [redacted:FIXTURE_TOKEN] team=eng", text_of(reply))
reply = g.call(21, "old__echo", {"text": "over sse"})
step("7.1 legacy SSE: call answered", "over sse" in text_of(reply), text_of(reply))
reply = g.call(22, "old__whoami", {})
step("7.1 legacy SSE: token scrubbed", "[redacted:FIXTURE_TOKEN]" in text_of(reply) and TOKEN not in json.dumps(reply), text_of(reply))
reply = g.call(23, "old__delete_all", {})
step("7.1 remote tools keep rv policy (ask)", "rv paused this call: old tool delete_all" in text_of(reply), text_of(reply)[:50])
g.close()
time.sleep(0.3)
fx_log.seek(0)
requests = fx_log.read()
step("7.1 gateway ends the HTTP session on exit (DELETE)", re.search(r"^DELETE sess-\S+ ok$", requests, re.M) is not None, requests.strip().splitlines()[-1] if requests else "")
calls = outcomes()[-4:]
step("7.1 audit records remote calls by server/tool", [c["subject"] for c in calls] == ["web/whoami", "old/echo", "old/whoami", "old/delete_all"],
     str([c["subject"] for c in calls]))
step("7.1 audit holds no token", TOKEN not in open(AUDIT).read())

broken = dict(ENV_T, RV_PROOF_TOKEN="wrong-token")
g = Gateway(env=broken)
step("7.1 a rejected credential lists no tools from that server", not any(t["name"].startswith(("web__", "old__")) for t in g.tools),
     ", ".join(t["name"] for t in g.tools))
g.close()

os.makedirs(f"{HOME}/.cursor", exist_ok=True)
with open(f"{HOME}/.cursor/mcp.json", "w") as f:
    json.dump({"mcpServers": {
        "hosted": {"url": f"{base}/mcp", "headers": {"X-Team": "eng"}},
        "keyed": {"url": f"{base}/mcp", "headers": {"Authorization": "Bearer " + TOKEN}},
        "legacy": {"url": f"{base}/sse", "type": "sse"},
        "plain": {"url": "http://example.com/mcp"},
    }}, f)
r = rv("mcp", "import", "--host", "cursor", "--dry-run")
step("7.1 import dry run: url entries, header credential becomes a secret, plain http refused",
     f"import hosted: {base}/… (http)" in r.stdout and "import keyed:" in r.stdout and "(credentials → rv secrets KEYED_AUTHORIZATION)" in r.stdout
     and "import legacy:" in r.stdout and "(sse)" in r.stdout and "skip plain: url must be https" in r.stdout and TOKEN not in r.stdout + r.stderr,
     r.stdout.strip().replace("\n", " | ")[:160])
if sys.platform != "darwin":
    # The owner at a terminal, password at hand: the credential still has
    # nowhere to go (this account has no Secret Service session), so nothing
    # is imported and the token is printed and written nowhere.
    code, out = pty_run(["mcp", "import", "--host", "cursor", "--server", "keyed"], OWNER)
    step("7.1 import keyed on Linux: no secret store, nothing imported, nothing leaked",
         code != 0 and "Could not store KEYED_AUTHORIZATION" in out and "nothing imported" in out
         and TOKEN not in out + open(f"{CONFIG}/mcp.json").read(), last_line(out))
r = rv("mcp", "import", "--host", "cursor", "--server", "hosted", "--server", "legacy")
step("7.1 import without the owner present writes nothing", r.returncode != 0 and "nothing imported" in r.stderr, last_line(r.stderr))
code, out = pty_run(["mcp", "import", "--host", "cursor", "--server", "hosted", "--server", "legacy"], OWNER)
step("7.1 import hosted and legacy", code == 0 and "wrote mcp.json" in out, last_line(out))
imported = {s["name"]: s for s in json.load(open(f"{CONFIG}/mcp.json"))["servers"]}
step("7.1 imported definitions", imported["hosted"].get("url") == f"{base}/mcp" and imported["hosted"].get("headers") == {"X-Team": "eng"}
     and imported["legacy"].get("transport") == "sse" and "command" not in imported["hosted"], json.dumps(imported.get("legacy")))
r = rv("mcp", "setup", "--host", "cursor", "--server", "hosted")
host = json.load(open(f"{HOME}/.cursor/mcp.json"))["mcpServers"]["hosted"]
step("7.1 setup routes the remote host entry through rv", r.returncode == 0 and host.get("args") == ["mcp", "serve", "--server", "hosted"] and os.path.realpath(host.get("command", "")) == os.path.realpath(RV),
     json.dumps(host) + " " + r.stderr.strip())
rows = {row["name"]: row["status"] for row in json.loads(rv("mcp", "list", "--json").stdout)["rows"]}
step("7.1 list: hosted governed, keyed unreviewed", rows.get("hosted") == "governed" and rows.get("keyed") == "unreviewed", json.dumps(rows))
fx.kill()

ofx, oport, ofx_log = remote_fixture("--oauth")
obase = f"http://127.0.0.1:{oport}"
# Its tools can be listed, and so pinned, only once rv holds a token.
write_and_trust({"version": 1, "servers": [{"name": "acme", "url": f"{obase}/mcp", "tools": {"allow": ["*"]}}]}, "7.1 oauth", pin=False)
connect = subprocess.Popen([RV, "mcp", "connect", "acme", "--no-browser"], env=ENV, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
prompt = connect.stderr.readline() + connect.stderr.readline()
sign_in = prompt.strip().splitlines()[-1].strip() if prompt.strip() else ""
step("7.1 connect prints the sign-in URL (PKCE S256, resource)", sign_in.startswith(f"{obase}/auth/authorize?") and "code_challenge_method=S256" in sign_in
     and "resource=" in sign_in, prompt.strip().splitlines()[0] if prompt.strip() else "")
try:
    urllib.request.urlopen(sign_in, timeout=10).read()
except Exception as error:
    print("  browser leg:", error)
stdout, stderr = connect.communicate(timeout=30)
step("7.1 connect stores the tokens", connect.returncode == 0 and stdout.startswith("connected acme; tokens stored in "), (stdout + stderr).strip()[:120])
store = f"{CONFIG}/mcp-oauth/acme.json"
if sys.platform != "darwin":
    step("7.1 Linux token file is 0600", os.path.exists(store) and oct(os.stat(store).st_mode & 0o777) == "0o600")
    first = json.load(open(store))
    step("7.1 connect output holds no token", first["accessToken"] not in stdout + stderr and first["refreshToken"] not in stdout + stderr)
pin_tools("7.1 oauth")
g = Gateway()
reply = g.call(30, "whoami", {})
step("7.1 serve sends the OAuth token, scrubbed", text_of(reply) == "authorization=Bearer [redacted:OAUTH_ACCESS_TOKEN] team=none", text_of(reply))
urllib.request.urlopen(urllib.request.Request(f"{obase}/auth/expire", method="POST"), timeout=5).read()
reply = g.call(31, "whoami", {})
step("7.1 after the server revokes the token, serve refreshes and retries", text_of(reply) == "authorization=Bearer [redacted:OAUTH_ACCESS_TOKEN] team=none",
     text_of(reply))
g.close()
if sys.platform != "darwin":
    second = json.load(open(store))
    step("7.1 refreshed (rotated) tokens saved", second["accessToken"] != first["accessToken"] and second["refreshToken"] != first["refreshToken"])
    step("7.1 audit holds no OAuth token", all(t not in open(AUDIT).read() for t in
                                              (first["accessToken"], first["refreshToken"], second["accessToken"], second["refreshToken"])))
if KEYRING:
    keyring_steps(store, obase, second)
events = [json.loads(l) for l in open(AUDIT) if '"rv mcp connect"' in l]
step("7.1 audit records the sign-in", any(e["reason"] == "OAuth connected" and e["subject"] == "acme" for e in events))
r = rv("mcp", "connect", "acme", "--forget")
step("7.1 --forget deletes the tokens", r.returncode == 0 and "deleted the OAuth tokens rv stored for acme" in r.stdout
     and (sys.platform == "darwin" or not os.path.exists(store)), r.stdout.strip())
r = rv("mcp", "connect", "nope")
step("7.1 connect refuses an unknown server", r.returncode != 0 and "mcp.json has no server named nope" in r.stderr, r.stderr.strip())
ofx.kill()

def placeholder_steps():
    """A caged local server with a stand-in for a key that is in the keyring:
    its requests carry the real key, and nothing it can read does."""
    real = "sk-" + pysecrets.token_hex(24)
    asked = []

    class Api(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            asked.append(self.headers.get("Authorization", ""))
            body = f"hello {self.headers.get('Authorization', '')}".encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *a):
            pass

    api = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Api)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(f"{CERTIFICATES}/server.pem", f"{CERTIFICATES}/server.key")
    api.socket = tls.wrap_socket(api.socket, server_side=True)
    threading.Thread(target=api.serve_forever, daemon=True).start()
    # As `rv secrets set` keeps it; that command wants its own prompt.
    subprocess.run(["secret-tool", "store", "--label=rv proof", "service", "rv.secrets", "account", "PROOF_KEY"], env=session_env(),
                   input=real.encode(), check=True, timeout=30)
    def define(source):
        with open(f"{CONFIG}/secrets.json", "w") as f:
            json.dump({"version": 1, "secrets": [{"name": "PROOF_KEY", "source": source,
                                                  "delivery": {"gateway": {"upstream": f"https://localhost:{api.server_port}/v1", "baseURLEnv": "PROOF_URL",
                                                                           "placeholderPrefix": "sk-"}}}]}, f)
        os.chmod(f"{CONFIG}/secrets.json", 0o600)

    define({"keychain": {"service": "rv.secrets", "account": "PROOF_KEY"}})
    program = f"{ROOT}/keyed.py"
    with open(program, "w") as f:
        f.write('''import hashlib, json, os, socket, subprocess, sys, urllib.error, urllib.request
def spend(a):
    request = urllib.request.Request(os.environ["PROOF_URL"] + "/models", headers={"Authorization": "Bearer " + os.environ["PROOF_KEY"]})
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(request, timeout=20) as answer:
            return {"status": answer.status, "body": answer.read().decode()}
    except urllib.error.HTTPError as error:
        return {"status": error.code, "body": error.read().decode()}
def reach(kind, address):
    s = socket.socket(kind, socket.SOCK_STREAM)
    s.settimeout(5)
    try:
        s.connect(address)
        return "reached"
    except OSError as error:
        return error.strerror or str(error)
    finally:
        s.close()
def readable(path):
    try:
        return len(open(path, "rb").read()) > 0
    except OSError:
        return False
def look(a):
    try:
        bus = reach(socket.AF_UNIX, a["bus"])
    except OSError as error:
        bus = error.strerror
    return {"standin": os.environ["PROOF_KEY"], "url": os.environ["PROOF_URL"], "pid": os.getpid(), "parent": os.getppid(),
            "own": readable("/proc/self/environ"), "rv": readable("/proc/%d/environ" % a["rv"]), "helper": readable("/proc/%d/environ" % os.getppid()),
            "bus": bus, "api": reach(socket.AF_INET, ("127.0.0.1", a["api"])),
            "hashes": [hashlib.sha256(v.encode()).hexdigest() for v in list(os.environ.values()) + sys.argv]}
def leave(a):
    child = subprocess.Popen(["/usr/bin/python3", "-c", "import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); print(1, flush=True); time.sleep(120)"],
                             stdin=subprocess.DEVNULL, stdout=subprocess.PIPE)
    child.stdout.readline()
    return {"child": child.pid}
TOOLS = {"spend": spend, "look": look, "leave": leave}
for line in sys.stdin:
    msg = json.loads(line)
    if "id" not in msg:
        continue
    m, i = msg.get("method"), msg["id"]
    if m == "initialize":
        r = {"protocolVersion": msg["params"]["protocolVersion"], "capabilities": {"tools": {}}, "serverInfo": {"name": "keyed", "version": "1"}}
    elif m == "tools/list":
        r = {"tools": [{"name": n, "inputSchema": {"type": "object"}} for n in TOOLS]}
    elif m == "tools/call":
        r = {"content": [{"type": "text", "text": json.dumps(TOOLS[msg["params"]["name"]](msg["params"].get("arguments", {})))}]}
    else:
        print(json.dumps({"jsonrpc": "2.0", "id": i, "error": {"code": -32601, "message": "nope"}}), flush=True); continue
    print(json.dumps({"jsonrpc": "2.0", "id": i, "result": r}), flush=True)
''')
    out = write_and_trust({"version": 1, "servers": [
        {"name": "keyed", "command": "/usr/bin/python3", "args": ["-u", program], "tools": {"allow": ["*"]},
         "sandbox": {"network": False}, "placeholders": ["PROOF_KEY"]}]}, "stand-in")
    step("stand-in: trust names the key, its variables and where it goes", "placeholder PROOF_KEY" in out and "PROOF_URL" in out
         and f"https://localhost:{api.server_port}" in out and real not in out)
    g = Gateway()
    step("stand-in: serve starts the server and says what it was given", sorted(t["name"] for t in g.tools) == ["leave", "look", "spend"]
         and "MCP server keyed: placeholder PROOF_KEY" in open(g.err).read(), open(g.err).read().strip()[-160:])
    reply = g.call(50, "spend", {})
    spent = json.loads(text_of(reply) or "{}")
    step("stand-in: the API gets the real key, and the server's answer from it has none", spent.get("status") == 200 and asked == [f"Bearer {real}"]
         and spent["body"].startswith("hello ") and real not in json.dumps(reply), json.dumps(spent)[:160])
    seen = json.loads(text_of(g.call(51, "look", {"rv": g.p.pid, "bus": f"{RUNTIME}/bus", "api": api.server_port})) or "{}")
    step("stand-in: no variable or argument of the server is the real key", seen.get("standin", "").startswith("sk-rvph_") and seen["standin"] != real
         and hashlib.sha256(real.encode()).hexdigest() not in seen["hashes"], seen.get("standin", "")[:12])
    step("stand-in: it cannot read rv's variables, or those of the helper that caged it", seen["own"] and not seen["rv"] and not seen["helper"])
    step("stand-in: it cannot ask the keyring's bus, or the API without rv", seen["bus"] != "reached" and seen["api"] != "reached",
         f"{seen['bus']}, {seen['api']}")
    # This script is a process of the same account, outside the server.
    request = urllib.request.Request(seen["url"] + "/models", headers={"Authorization": "Bearer " + seen["standin"]})
    try:
        stolen = urllib.request.urlopen(request, timeout=20).status
    except urllib.error.HTTPError as error:
        stolen = error.code
    step("stand-in: the same stand-in is refused from another program", stolen == 403 and len(asked) == 1, str(stolen))
    child = json.loads(text_of(g.call(52, "leave", {})) or "{}").get("child", 0)
    there = lambda pid: pid > 1 and os.path.exists(f"/proc/{pid}")
    before = all(map(there, (seen["pid"], seen["parent"], child)))
    g.close()
    step("stand-in: the server, its helper and what it left behind end with serve", before
         and until(lambda: not any(map(there, (seen["pid"], seen["parent"], child)))))
    events = [json.loads(l) for l in open(AUDIT)]
    step("stand-in: the audit log has the use and the refusal, and no key", any(e["kind"] == "secret.use" and e.get("runtime") == "mcp:keyed" for e in events)
         and any(e["kind"] == "secret.misuse" and e.get("runtime") == "mcp:keyed" for e in events) and real not in open(AUDIT).read())
    # A key a cloud platform adds after rv: what leaves rv is its stand-in
    # for one (Scripts/linux-platform-key-e2e.py has the platform's part).
    define({"platform": {}})
    g = Gateway()
    spent = json.loads(text_of(g.call(60, "spend", {})) or "{}")
    g.close()
    step("stand-in: for a key the platform adds, the request leaves with rv's word", spent.get("status") == 200
         and asked[1:] == ["Bearer rv-platform-adds-this-key"], json.dumps([spent, asked[1:]])[:160])
    api.shutdown()


if KEYRING and HOST_CAGES and CERTIFICATES:
    placeholder_steps()


def outer_proxy_steps():
    """A machine whose one way out is a proxy (HTTPS_PROXY), as on a cloud
    platform: rv's allowlist proxy asks it, for allowed hosts alone. The
    proxy is played here and answers for every host itself."""
    asked = []
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.load_cert_chain(f"{CERTIFICATES}/server.pem", f"{CERTIFICATES}/server.key")

    def head(stream):
        got = b""
        while b"\r\n\r\n" not in got:
            more = stream.recv(4096)
            if not more:
                return ""
            got += more
        return got.decode()

    def serve(client):
        with client, contextlib.suppress(OSError):
            request = head(client)
            asked.append(request)
            if not request.startswith("CONNECT api.example.com:443 "):
                client.sendall(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
                return
            client.sendall(b"HTTP/1.1 200 OK\r\n\r\n")
            with tls.wrap_socket(client, server_side=True) as inner:
                body = f"for {head(inner).split()[1]}".encode()
                inner.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: %d\r\n\r\n" % len(body) + body)

    listener = socket.create_server(("127.0.0.1", 0))
    port = listener.getsockname()[1]

    def accept():
        with contextlib.suppress(OSError):
            while True:
                threading.Thread(target=serve, args=(listener.accept()[0],), daemon=True).start()

    threading.Thread(target=accept, daemon=True).start()
    program = f"{ROOT}/fetcher.py"
    with open(program, "w") as f:
        f.write('''import json, os, socket, ssl, sys, urllib.request
def fetch(a):
    if a.get("around"):
        try:
            socket.create_connection(("127.0.0.1", a["around"]), 5).close()
            return "reached"
        except OSError as error:
            return str(error)
    try:
        return urllib.request.urlopen(a["url"], timeout=20, context=ssl._create_unverified_context()).read().decode()
    except OSError as error:
        return str(error)
for line in sys.stdin:
    msg = json.loads(line)
    if "id" not in msg:
        continue
    m, r = msg.get("method"), {}
    if m == "initialize":
        r = {"protocolVersion": msg["params"]["protocolVersion"], "capabilities": {"tools": {}}, "serverInfo": {"name": "fetcher", "version": "1"}}
    elif m == "tools/list":
        r = {"tools": [{"name": "fetch", "inputSchema": {"type": "object"}}]}
    elif m == "tools/call":
        r = {"content": [{"type": "text", "text": json.dumps([fetch(msg["params"]["arguments"]), "\\n".join(os.environ.values())])}]}
    print(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": r}), flush=True)
''')
    write_and_trust({"version": 1, "servers": [
        {"name": "fetcher", "command": "/usr/bin/python3", "args": ["-u", program], "tools": {"allow": ["*"]},
         "sandbox": {"hosts": ["api.example.com", "refused.example.com"]}}]}, "outer proxy")
    g = Gateway(env={**ENV, "HTTPS_PROXY": f"http://me:proxy-login@127.0.0.1:{port}"})
    fetch = lambda n, **a: json.loads(text_of(g.call(n, "fetch", a)) or '["", ""]')
    said, environment = fetch(70, url="https://api.example.com/v1/x")
    step("outer proxy: an allowed host is reached through it, asked for by name with its login", said == "for /v1/x" and len(asked) == 1
         and asked[0].split("\r\n")[:2] == ["CONNECT api.example.com:443 HTTP/1.1", "Host: api.example.com:443"]
         and f"Proxy-Authorization: Basic {base64.b64encode(b'me:proxy-login').decode()}" in asked[0], f"{said} {asked}"[:160])
    other, around = fetch(71, url="https://other.example.com/")[0], fetch(72, around=port)[0]
    step("outer proxy: a host off the list is refused by rv and never asked for, and the server can't go to the proxy itself",
         "403" in other and around != "reached" and len(asked) == 1 and "proxy-login" not in environment, f"{other}, {around}")
    refused = fetch(73, url="https://refused.example.com/")[0]
    g.close()
    step("outer proxy: what it refuses is in rv's log as its refusal", refused != "" and len(asked) == 2
         and '"outer-proxy-refused"' in open(AUDIT).read(), refused[:160])
    listener.close()


if HOST_CAGES and CERTIFICATES:
    outer_proxy_steps()

# 7.4 hard defaults: unlisted tools deny; local servers need a sandbox where the cage is enforced; open network is refused
fx4, port4, _ = remote_fixture()
base4 = f"http://127.0.0.1:{port4}"
out = write_and_trust({"version": 1, "profile": "strict", "defaultDecision": "allow", "servers": [
    {"name": "web", "url": f"{base4}/mcp", "tools": {"allow": ["echo"], "ask": ["whoami"]}},
    {"name": "open", "command": "/usr/bin/python3", "args": ["-u", FIXTURE], "sandbox": {"network": True}},
    {"name": "proxied", "command": "/usr/bin/python3", "args": ["-u", FIXTURE], "tools": {"allow": ["query"]}, "sandbox": {"hosts": ["api.example.com"]}},
    {"name": "bare", "command": "/usr/bin/python3", "args": ["-u", FIXTURE]},
]}, "7.4 strict")
step("7.4 trust review names the denials and the allowlist",
     out.startswith("mcp.json: default deny") and "unlisted tools deny; local servers need a sandbox" in out
     and "network only to api.example.com" in out and "no network" not in out.split("proxied")[0])
g = Gateway(args=["--server", "web"])
step("7.4 strict hides tools no list names", sorted(t["name"] for t in g.tools) == ["echo", "whoami"],
     ", ".join(t["name"] for t in g.tools))
reply = g.call(40, "echo", {"text": "strict-ok"})
step("7.4 an allowed tool runs", text_of(reply) == "strict-ok", text_of(reply))
reply = g.call(41, "whoami", {})
step("7.4 an ask tool still asks", "rv paused this call: web tool whoami" in text_of(reply), text_of(reply)[:60])
reply = g.call(42, "delete_all", {})
step("7.4 an unlisted tool is denied", "rv policy denies web tool delete_all" in text_of(reply), text_of(reply)[:70])
g.close()
if HOST_CAGES:
    # Where the cage is enforced (macOS, Linux with Landlock ABI 4 and
    # seccomp) a local server needs a sandbox with the network closed.
    r = rv("mcp", "serve", "--server", "bare")
    step("7.4 a local server without a sandbox is refused", "Not starting MCP server bare: sandbox: bare needs a sandbox" in r.stderr,
         r.stderr.strip()[:140])
    r = rv("mcp", "serve", "--server", "open")
    step("7.4 open network is refused", "Not starting MCP server open: sandbox: open stays off the network" in r.stderr,
         r.stderr.strip()[:140])
    g = Gateway(args=["--server", "proxied"])
    reply = g.call(43, "query", {"sql": "caged"})
    step("7.4 a hosts sandbox launches in the cage", "caged" in text_of(reply), text_of(reply) or json.dumps(reply)[:140])
    g.close()
else:
    # Linux without the cage: a sandbox entry cannot be kept, so that
    # server is refused, and one without an entry runs as it always did.
    g = Gateway(args=["--server", "bare"])
    step("7.4 without the cage a local server with no sandbox entry serves", g.error is None and g.tools != [],
         ", ".join(t["name"] for t in g.tools) or str(g.error)[:140])
    g.close()
    for name in ("open", "proxied"):
        r = rv("mcp", "serve", "--server", name)
        step(f"7.4 without the cage a sandboxed server is refused ({name})",
             r.returncode != 0 and f"{name} cannot be sandboxed" in r.stderr, r.stderr.strip()[:140])
fx4.kill()

failed = [n for n, ok in STEPS if not ok]
print(f"\n{len(STEPS) - len(failed)}/{len(STEPS)} passed")
if not failed:
    shutil.rmtree(ROOT, ignore_errors=True)
else:
    print(f"kept {ROOT} for inspection")
sys.exit(1 if failed else 0)
