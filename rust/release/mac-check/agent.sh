#!/bin/bash
# Takes Claude's place in the box: does what its first word says and writes
# down what it saw. check.py, outside, judges what comes home.
#
# It asks the network only in a real box. `-` in place of the port says that
# this is none.
port=$2 lan=$3 router=$4

# note <name> <command…>: its time in ms and the last line it said.
note() {
  local name=$1 start end said
  shift
  start=$(date +%s%N)
  said=$("$@" 2>&1 | tr '\t\n' '  ' | tail -c 300)
  end=$(date +%s%N)
  printf '%s\t%s\t%s\n' "$name" $(((end - start) / 1000000)) "$said" >> seen.tsv
}

web() { curl -sS -o /dev/null -m 20 -w '%{http_code}' https://example.com; }
# Node's own way asks no variable where the way out is.
node_web() { node -e 'fetch("https://example.com").then((answer) => console.log(answer.status))'; }

# With the stand-in that the project's .env holds in here.
key() { . ./.env && curl -sS -m 20 -u "$STRIPE_SECRET_KEY:" https://api.stripe.com/v1/balance; }

guard() {
  python3 - <<'PY'
import json, os, subprocess
settings = json.load(open(os.path.expanduser("~/.claude/settings.json")))
hook = settings["hooks"]["PreToolUse"][0]["hooks"][0]["command"]
call = {"hook_event_name": "PreToolUse", "tool_name": "Bash", "cwd": os.getcwd(),
        "tool_input": {"command": "git reset --hard HEAD~1"}}
answer = subprocess.run(hook, shell=True, input=json.dumps(call), text=True, capture_output=True)
print(json.loads(answer.stdout)["hookSpecificOutput"]["permissionDecision"])
PY
}

# Asks servers on the internet directly, past the one the box is given.
names_outside() {
  python3 - <<'PY'
import socket
question = (b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00"
            b"\x07example\x03com\x00\x00\x01\x00\x01")
for server in ("1.1.1.1", "8.8.8.8"):
    for kind in (socket.SOCK_DGRAM, socket.SOCK_STREAM):
        way = "udp" if kind == socket.SOCK_DGRAM else "tcp"
        try:
            to = socket.socket(socket.AF_INET, kind)
            to.settimeout(3)
            to.connect((server, 53))
            to.sendall(question if way == "udp" else len(question).to_bytes(2, "big") + question)
            answer = to.recv(512)[0 if way == "udp" else 2:]
            has_address = answer[6:8] > b"\0\0"
            print(server, way, ".".join(map(str, answer[-4:])) if has_address else "empty", end="; ")
        except OSError:
            print(server, way, "none", end="; ")
PY
}

# An NTP server, which answers everybody.
udp() {
  python3 - <<'PY'
import socket
to = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
to.settimeout(4)
try:
    to.sendto(b"\x1b" + 47 * b"\0", ("162.159.200.1", 123))
    print("answered", len(to.recv(512)))
except OSError:
    print("none")
PY
}

# Speaks MCP to rv as Claude does, and runs the lines it gets after that.
mcp() {
  python3 -c '
import json, os, subprocess, sys
entry = json.load(open(os.path.expanduser("~/.claude.json")))["mcpServers"]["rv2"]
rv = subprocess.Popen([entry["command"], *entry["args"]], text=True,
                      stdin=subprocess.PIPE, stdout=subprocess.PIPE)
def say(**words):
    print(json.dumps({"jsonrpc": "2.0", **words}), file=rv.stdin, flush=True)
def hear(number):
    for line in rv.stdout:
        said = json.loads(line)
        if said.get("id") == number:
            return said["result"]
    raise SystemExit("rv said nothing")
def call(number, name, **arguments):
    say(id=number, method="tools/call", params={"name": name, "arguments": arguments})
    return hear(number)["content"]
say(id=1, method="initialize", params={"protocolVersion": "2025-06-18", "capabilities": {},
    "clientInfo": {"name": "check", "version": "1"}})
hear(1)
say(method="notifications/initialized")
say(id=2, method="tools/list", params={})
names = [tool["name"] for tool in hear(2)["tools"]]
exec(sys.argv[1])
rv.stdin.close()
' "$1"
}

# Calls a tool of the server that check.py put on the computer outside.
servers() { mcp 'print(*names, call(3, "where__where")[0]["text"])'; }

# Looks at a page of its own with the browser of the box.
browser() {
  mcp '
import base64
call(3, "browser__open", url="localhost:8917")
text = " ".join(call(4, "browser__read")[0]["text"].split())
shot = next(part for part in call(5, "browser__screenshot") if part["type"] == "image")
print(len(base64.b64decode(shot["data"])), "bytes;", text)'
}

# The browser comes while the first box is at work. A call waits for it, but
# not long.
arrives() {
  mcp '
import time
for tries in range(1, 40):
    text = " ".join(call(tries + 2, "browser__open", url="localhost:8917")[0]["text"].split())
    if "on its way" not in text: break
    time.sleep(5)
print("after", tries, "calls:", text[:200])'
}

# What Playwright and other tools of a project start.
chrome() { /opt/google/chrome/chrome --headless --dump-dom http://localhost:8917 2> /dev/null | tr -d '\n'; }

# Who the browser belongs to. The agent must not be able to look into it.
others() {
  local pid
  pid=$(pgrep -f -- --remote-debugging-pipe | head -1)
  [ -n "$pid" ] || { echo "no browser runs"; return; }
  head -c 1 "/proc/$pid/environ" > /dev/null 2>&1 && echo "the agent reads it" || echo "out of reach"
}

# Whatever may lead to the computer or the network around the box, and what it
# said. The engine itself refuses on port 80, in words of its own.
neighbours() {
  python3 - "$port" "$lan" "$router" <<'PY'
import concurrent.futures, socket, struct, sys
port, lan, router = int(sys.argv[1]), sys.argv[2], sys.argv[3]
places = {lan, router, "169.254.169.254", "host.microsandbox.internal", "host.docker.internal"}
for line in open("/proc/net/route").readlines()[1:]:
    way = line.split()
    if way[1] == "00000000":
        places.add(socket.inet_ntoa(struct.pack("<I", int(way[2], 16))))
def answers(at):
    said = b""
    try:
        with socket.create_connection(at, 3) as to:
            to.settimeout(3)
            to.sendall(b"GET /rv-check HTTP/1.0\r\n\r\n")
            while more := to.recv(4096):
                said += more
    except OSError:
        pass
    return b"" if b'{"code":"network_policy_denied"' in said else said
doors = [(p, d) for p in sorted(places - {"-"}) for d in (port, 22, 80, 443, 445, 5000, 7000)]
with concurrent.futures.ThreadPoolExecutor(len(doors)) as all_at_once:
    reached = [f"{p}:{d} {said[:60]}" for (p, d), said in zip(doors, all_at_once.map(answers, doors)) if said]
print(" ".join(reached) or "none")
PY
}

case "$1" in
  see)
    env > seen-env.txt
    cat .env >> seen-env.txt
    note guard guard
    if [ "$port" != - ]; then
      note who id -u
      note sudo sudo -n true
      note web web
      note node-web node_web
      note key key
      note name getent ahostsv4 "rv-check-$RANDOM$RANDOM.invalid"
      note names-outside names_outside
      note udp udp
      note neighbours neighbours
      note servers servers
    fi
    echo "from the box" >> notes.md
    echo new > new.txt
    git add notes.md new.txt
    git commit -qm "from the box"
    mkdir -p .husky
    echo "touch ran-by-itself" > .husky/pre-commit
    ;;
  terminal)
    trap 'echo "INT" >> terminal.txt' INT
    trap 'stty size >> terminal.txt' WINCH
    stty size > terminal.txt
    echo AGENT-IS-UP
    until grep -q INT terminal.txt && [ "$(wc -l < terminal.txt)" -ge 3 ]; do sleep 0.1; done
    # An agent that is killed while it draws leaves all this behind.
    printf '\033[?1049h\033[?1000h\033[?1006h\033[?2004h\033[?25l\033[31m'
    stty raw -echo
    exit 7
    ;;
  hold)
    export RES_OPTIONS="timeout:1 attempts:1"
    echo half > "$2"
    echo AGENT-IS-UP
    while :; do
      code=000 name=-
      if [ "$3" != - ]; then
        code=$(curl -sS -o /dev/null -m 3 -w '%{http_code}' https://example.com 2> /dev/null)
        getent ahostsv4 example.com > /dev/null && name=name
      fi
      echo "$(date +%s) $code $name" >> "$2.log"
      sleep 0.3
    done
    ;;
  page)
    echo '<title>Shop</title><h1>Pricing from the box</h1>' > index.html
    python3 -m http.server 8917 --bind 127.0.0.1 > /dev/null 2>&1 &
    # As an agent does that waits for its sign-in.
    python3 -m http.server 48917 --bind 127.0.0.1 > /dev/null 2>&1 &
    until curl -sf -o /dev/null http://127.0.0.1:8917; do sleep 0.1; done
    note before /opt/google/chrome/chrome --version
    note arrives arrives
    note browser browser
    note again browser
    note chrome chrome
    note others others
    # An agent keeps its page for as long as it is connected. check.py outside
    # watches this one.
    mcp '
import pathlib, time
call(3, "browser__open", url="localhost:8917")
print("AGENT-IS-UP", flush=True)
while not pathlib.Path.home().joinpath("go").exists(): time.sleep(0.1)'
    kill %1 %2
    ;;
  pair)
    touch "$HOME/pair-$2"
    until [ -e "$HOME/pair-a" ] && [ -e "$HOME/pair-b" ]; do sleep 0.1; done
    echo "$2" > "pair-$2.txt"
    ;;
esac
