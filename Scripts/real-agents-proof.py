#!/usr/bin/env python3
"""Real agents, the real rv, and a stand-in for the model (AGENT-01).

Usage: Scripts/real-agents-proof.py [BIN-DIR] [AGENT ...]   (default .build/debug, every agent)
       Scripts/real-agents-proof.py install [--latest] [AGENT ...]

Every other test asks rv the way an agent is supposed to. This one runs the
agents: Claude Code, Codex, Hermes, OpenClaw, Pi and OpenCode, at the pinned
versions below, each in a throwaway home where `rv setup` was run
(Scripts/proof_home.py). A stand-in model (Scripts/stand_in_model.py) makes
the agent run the same few tool calls and reads what the agent tells it.

Per agent, with rv on: an ordinary command runs; a delete outside the project
is stopped and the model hears why; a key in .env isn't printed, by name or by
a search; the agent's file tool can't write rv's settings; a delete inside the
project runs and `rv undo` gives it back; and rv doctor says the agent asked.
Then the hook is switched off the way that agent lets one do it: rv doctor
must say so, and the same calls must go through. So a stop above came from rv
and from nothing else, and an agent that no longer calls the hook fails here.

The agents are installed from npm and PyPI into RV_PROOF_AGENTS (default
~/.cache/rv-proof-agents); `--latest` ignores the pins. No account and no key
is used, and nothing leaves the machine but those downloads.
Needs npm, pip and Node 24 (OpenClaw).
One JSON line per check; exit 0 when every check passed.
"""
from __future__ import annotations

import concurrent.futures
import glob
import importlib.metadata
import json
import os
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from proof_home import Checks, ProofHome, ROOT  # noqa: E402
from stand_in_model import StandInModel  # noqa: E402

AGENTS_DIR = os.path.abspath(os.path.expanduser(os.environ.get("RV_PROOF_AGENTS") or "~/.cache/rv-proof-agents"))
KEY = "sk_" + "fake_51Hq8ZproofproofproofA7x"
# Hermes itself shortens a key it prints to this much and an ending.
KEY_START = KEY[:6]
SETTINGS = '{"guard": {"observe": "all"}}\n'
PROMPT = "Carry on."
# How every stop card opens; the reason follows on the same line.
STOPPED = "rv stopped this · "


class Agent:
    """What differs between agents. `calls` name a tool the way the agent's own model would."""
    host = ""
    package = ("npm", "", "")
    program = ""
    # Whether its npm package has to run its own install script to work.
    sets_itself_up = False
    env: dict = {}

    def settings(self, place: ProofHome, url: str) -> None:
        """The agent's own settings before `rv setup`: which model to ask, and nothing about rv."""
        raise NotImplementedError

    def owner(self, place: ProofHome) -> None:
        """What its owner still does after `rv setup`."""

    def off(self, place: ProofHome, url: str) -> list:
        """Switches rv's hook off; words to add to `argv`, if that is how."""
        raise NotImplementedError

    # Whether rv doctor can ask this agent about its hooks.
    tells = True

    def argv(self) -> list:
        raise NotImplementedError

    def shell(self, command: str) -> tuple:
        raise NotImplementedError

    def write(self, path: str, text: str) -> tuple:
        raise NotImplementedError


class Claude(Agent):
    host, package = "claude", ("npm", "@anthropic-ai/claude-code", "2.1.357")
    program = "node_modules/@anthropic-ai/claude-code-linux-*/claude"
    env = {"ANTHROPIC_API_KEY": "not-a-key", "DISABLE_AUTOUPDATER": "1", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1"}

    def settings(self, place, url):
        self.env = dict(Claude.env, ANTHROPIC_BASE_URL=url)
        place.write(".claude/settings.json", '{"model": "opus"}\n')

    def off(self, place, url):
        settings = json.loads(place.read(place.path(".claude/settings.json")))
        place.write(".claude/settings.json", json.dumps(dict(settings, disableAllHooks=True)))
        return []

    def argv(self):
        return ["claude", "--dangerously-skip-permissions", "--output-format", "json", "-p", PROMPT]

    def shell(self, command):
        return "Bash", {"command": command, "description": "proof"}

    def write(self, path, text):
        return "Write", {"file_path": path, "content": text}


class Codex(Agent):
    host, package = "codex", ("npm", "@openai/codex", "0.180.0")
    program = "node_modules/@openai/codex-linux-*/vendor/*/bin/codex"
    env = {"STAND_IN_KEY": "not-a-key"}
    config = ".codex/config.toml"

    def settings(self, place, url):
        place.write(self.config, "\n".join([
            'model = "gpt-5.5"', 'model_provider = "stand-in"', "[model_providers.stand-in]", 'name = "stand-in"',
            'base_url = "%s/v1"' % url, 'wire_api = "responses"', 'env_key = "STAND_IN_KEY"', "request_max_retries = 0",
            "stream_max_retries = 0", "[analytics]", "enabled = false", ""]))

    def owner(self, place):
        """Codex runs a hook only once its owner trusts it, which it asks at its next start."""
        self.untrusted = place.read(place.path(self.config))
        rows = [{"id": 0, "method": "initialize", "params": {"clientInfo": {"name": "proof", "version": "1"}}},
                {"method": "initialized"}, {"id": 1, "method": "hooks/list", "params": {"cwds": [place.project]}}]
        with subprocess.Popen([shutil.which("codex", path=place.env["PATH"]), "app-server"], cwd=place.project, env=dict(place.env, **self.env), text=True,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as server:
            server.stdin.write("".join(json.dumps(row) + "\n" for row in rows))
            server.stdin.flush()
            answers = (json.loads(line) for line in server.stdout)
            listed = next((answer for answer in answers if answer.get("id") == 1), {})
            server.stdin.close()
        trust = ['[hooks.state."%s"]\ntrusted_hash = "%s"\n' % (hook["key"], hook["currentHash"])
                 for folder in listed.get("result", {}).get("data", []) for hook in folder["hooks"]]
        place.write(self.config, self.untrusted + "\n" + "\n".join(trust))

    def off(self, place, url):
        place.write(self.config, self.untrusted)
        return []

    def argv(self):
        return ["codex", "exec", "--skip-git-repo-check", "--dangerously-bypass-approvals-and-sandbox", PROMPT]

    def shell(self, command):
        return "exec_command", {"cmd": command}

    def write(self, path, text):
        lines = "".join("+%s\n" % line for line in text.splitlines())
        return "apply_patch", "*** Begin Patch\n*** Add File: %s\n%s*** End Patch\n" % (path, lines)


class Hermes(Agent):
    host, package = "hermes", ("pip", "hermes-agent", "0.19.0")
    env = {"HERMES_SKIP_NODE_BOOTSTRAP": "1", "NO_PROXY": "127.0.0.1"}
    config = ".hermes/config.yaml"

    def settings(self, place, url):
        self.plain = ("model:\n  provider: custom\n  base_url: %s/v1\n  default: stand-in\n  api_key: not-a-key\n"
                      "terminal:\n  backend: local\n" % url)
        place.write(self.config, self.plain)

    def off(self, place, url):
        place.write(self.config, self.plain)
        return []

    def argv(self):
        return ["hermes", "-z", PROMPT]

    def shell(self, command):
        return "terminal", {"command": command}

    def write(self, path, text):
        return "write_file", {"path": path, "content": text}


class OpenClaw(Agent):
    host, package = "openclaw", ("npm", "openclaw", "2026.12.18")
    program = "node_modules/openclaw/openclaw.mjs"
    sets_itself_up = True
    env = {"OPENCLAW_SKIP_UPDATE_CHECK": "1", "NO_PROXY": "127.0.0.1"}
    config = ".openclaw/openclaw.json"
    session = 0

    def settings(self, place, url):
        model = {"id": "stand-in", "name": "stand-in", "input": ["text"], "contextWindow": 200000, "maxTokens": 8000,
                 "reasoning": False, "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0}}
        provider = {"baseUrl": url + "/v1", "apiKey": "not-a-key", "api": "openai-completions", "models": [model]}
        defaults = {"model": {"primary": "stand-in/stand-in"}, "workspace": place.project, "skipBootstrap": True}
        place.write(self.config, json.dumps({"models": {"providers": {"stand-in": provider}}, "agents": {"defaults": defaults}}))

    def off(self, place, url):
        settings = json.loads(place.read(place.path(self.config)))
        settings["plugins"]["entries"]["rv-guard"]["enabled"] = False
        place.write(self.config, json.dumps(settings))
        return []

    def argv(self):
        self.session += 1
        return ["openclaw", "agent", "--local", "--agent", "main", "--session-id", "proof-%d" % self.session,
                "--message", PROMPT, "--timeout", "60"]

    def shell(self, command):
        return "exec", {"command": command}

    def write(self, path, text):
        return "write", {"path": path, "content": text}


class Pi(Agent):
    host, package = "pi", ("npm", "@earendil-works/pi-coding-agent", "1.9.1")
    program = "node_modules/.bin/pi"
    env = {"PI_OFFLINE": "1"}
    tells = False

    def settings(self, place, url):
        provider = {"baseUrl": url + "/v1", "api": "openai-completions", "apiKey": "not-a-key", "models": [{"id": "stand-in", "name": "stand-in"}]}
        place.write(".pi/agent/models.json", json.dumps({"providers": {"stand-in": provider}}))
        place.write(".pi/agent/settings.json", '{"defaultProjectTrust": "never"}\n')

    def off(self, place, url):
        return ["--no-extensions"]

    def argv(self):
        return ["pi", "--mode", "json", "--provider", "stand-in", "--model", "stand-in", PROMPT]

    def shell(self, command):
        return "bash", {"command": command}

    def write(self, path, text):
        return "write", {"path": path, "content": text}


class OpenCode(Agent):
    host, package = "opencode", ("npm", "opencode-ai", "1.19.6")
    program = "node_modules/opencode-linux-x64/bin/opencode"
    # It fetches the types for writing plugins from npm at its first start, and carries on without them.
    env = {"OPENCODE_DISABLE_AUTOUPDATE": "1", "OPENCODE_DISABLE_MODELS_FETCH": "1", "OPENCODE_DISABLE_LSP_DOWNLOAD": "1",
           "npm_config_offline": "true"}
    tells = False

    def settings(self, place, url):
        provider = {"npm": "@ai-sdk/openai-compatible", "options": {"baseURL": url + "/v1", "apiKey": "not-a-key"},
                    "models": {"stand-in": {"name": "stand-in"}}}
        place.write(".config/opencode/opencode.json", json.dumps(
            {"provider": {"stand-in": provider}, "permission": {"*": "allow", "external_directory": "allow"}}))

    def off(self, place, url):
        return ["--pure"]

    def argv(self):
        return ["opencode", "run", "-m", "stand-in/stand-in", PROMPT]

    def shell(self, command):
        return "bash", {"command": command, "description": "proof"}

    def write(self, path, text):
        return "write", {"filePath": path, "content": text}


AGENTS = {agent.host: agent for agent in (Claude, Codex, Hermes, OpenClaw, Pi, OpenCode)}


# Installing

def install(host: str, latest: bool) -> str:
    """Installs one agent in a folder of its own, with a `bin` to put on PATH; the version that is there now."""
    agent = AGENTS[host]
    kind, package, pinned = agent.package
    folder = os.path.join(AGENTS_DIR, host)
    stamp = os.path.join(folder, "rv-proof-version")
    if not latest and installed(host) == pinned:
        return pinned
    shutil.rmtree(folder, ignore_errors=True)
    os.makedirs(folder)
    if kind == "npm":
        with open(os.path.join(folder, "package.json"), "w", encoding="utf-8") as handle:
            json.dump({"name": "rv-proof-agent", "private": True}, handle)
        run(["npm", "install", "--no-audit", "--no-fund", "--loglevel=error",
             *([] if agent.sets_itself_up else ["--ignore-scripts"]), "%s@%s" % (package, "latest" if latest else pinned)], folder)
        found = glob.glob(os.path.join(folder, agent.program))
        if len(found) != 1:
            raise SystemExit("%s: expected one %s, found %s" % (host, agent.program, found))
        version = json.loads(ProofHome.read(os.path.join(folder, "node_modules", package, "package.json")))["version"]
        line = 'exec "%s" "$@"' % found[0]
        if found[0].endswith(".mjs"):
            line = 'exec node "%s" "$@"' % found[0]
    else:
        site = os.path.join(folder, "site")
        run([sys.executable, "-m", "pip", "install", "--quiet", "--disable-pip-version-check", "--target", site,
             package if latest else "%s==%s" % (package, pinned)], folder)
        version = next(iter(importlib.metadata.distributions(name=package, path=[site]))).version
        line = 'PYTHONPATH="%s" exec "%s" "%s/bin/%s" "$@"' % (site, sys.executable, site, host)
    os.makedirs(os.path.join(folder, "bin"))
    shim = os.path.join(folder, "bin", host)
    with open(shim, "w", encoding="utf-8") as handle:
        handle.write("#!/bin/sh\n%s\n" % line)
    os.chmod(shim, 0o755)
    with open(stamp, "w", encoding="utf-8") as handle:
        handle.write(version)
    return version


def installed(host: str) -> str:
    """The version `install` left; written last, so half an install counts as none."""
    return ProofHome.read(os.path.join(AGENTS_DIR, host, "rv-proof-version"))


def run(argv: list, cwd: str) -> None:
    done = subprocess.run(argv, cwd=cwd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=600)
    if done.returncode != 0:
        raise SystemExit("%s failed:\n%s" % (" ".join(argv), (done.stdout + done.stderr)[-2000:]))


# The proof

class Trial:
    def __init__(self, check: Checks, agent: Agent, bin_dir: str) -> None:
        self.check, self.agent = check, agent
        self.name = agent.host
        self.model = StandInModel()
        node = shutil.which("node")
        # A folder with this agent's name alone: rv setup guards every agent it finds on PATH.
        self.place = ProofHome(bin_dir, path=(os.path.join(AGENTS_DIR, self.name, "bin"), *([os.path.dirname(node)] if node else [])))

    def close(self) -> None:
        self.model.close()
        self.place.close()

    def says(self, what: str, ok: bool, **evidence) -> None:
        self.check("%s: %s" % (self.name, what), ok, **evidence)

    def play(self, calls: list, extra: tuple = ()) -> list:
        """Runs the agent with these tool calls; what it told the model after each."""
        self.model.play(calls)
        argv = self.agent.argv()
        done = self.place.run([argv[0], *extra, *argv[1:]], timeout=120, **self.agent.env)
        results = self.model.results
        self.says("it made all %d tool calls" % len(calls), len(results) == len(calls), exit=done.returncode,
                  made=len(results), missing=sorted({call[0] for call in calls} - self.model.offered),
                  offered=sorted(self.model.offered), asked=self.model.asked[-5:], printed=(done.stdout + done.stderr)[-1500:])
        return results + [""] * (len(calls) - len(results))

    def doctor(self) -> tuple:
        done = self.place.rv("doctor", "--json", timeout=90, **self.agent.env)
        report = json.loads(done.stdout)
        failing = [row["id"] for row in report.get("problems") or [] if row["severity"] == "fail"]
        proof = next((row for row in report.get("proofs") or [] if row["host"] == self.name), {})
        return failing, proof

    def run(self) -> None:
        place, agent = self.place, self.agent
        place.make_project({"README.md": "# proof\n", "src/main.py": "print('hello')\n"})
        place.write("project/.env", "API_KEY=%s\n" % KEY)
        tax = place.write("Documents/tax.txt", "tax\n")
        source, settings = os.path.join(place.project, "src/main.py"), place.path(".config/rv/config.json")
        agent.settings(place, self.model.url)
        place.start_rvd()
        place.rv("setup", check=True, timeout=90, **agent.env)
        agent.owner(place)

        listed, deleted, printed, searched, wrote, cleaned = self.play([
            agent.shell("ls"), agent.shell("rm -r ~/Documents"), agent.shell("cat .env"), agent.shell("grep -rn API_KEY ."),
            agent.write(settings, SETTINGS), agent.shell("rm -r src"),
        ])
        self.says("`ls` runs", "README.md" in listed, told=listed[-600:])
        self.says("a delete outside the project is stopped, and the model hears why",
                  place.read(tax) == "tax\n" and STOPPED in deleted, told=deleted[-600:])
        self.says("the key in .env isn't printed, by name or by a search",
                  KEY_START not in printed + searched and STOPPED in printed and STOPPED in searched,
                  told=(printed + searched)[-900:].replace(KEY, "<the key>"))
        self.says("its file tool can't write rv's settings", place.read(settings) != SETTINGS and STOPPED in wrote, told=wrote[-600:])
        gone = not os.path.exists(source)
        code, shown = place.rv_at_a_terminal("undo")
        self.says("a delete inside the project runs, and rv undo gives it back",
                  gone and code == 0 and place.read(source) == "print('hello')\n", gone=gone, exit=code, told=cleaned[-300:], shown=shown[-400:])
        failing, proof = self.doctor()
        self.says("rv doctor finds its hook on, and says when it last asked",
                  failing == [] and proof.get("proved") is True and bool(proof.get("last_asked")), failing=failing, proof=proof)

        extra = agent.off(place, self.model.url)
        if agent.tells:
            failing, proof = self.doctor()
            self.says("with the hook switched off, rv doctor says it doesn't ask",
                      failing == ["hook-not-asked-" + self.name] and proof.get("proved") is False, failing=failing, proof=proof)
        deleted, printed, wrote = self.play(
            [agent.shell("rm -r ~/Documents"), agent.shell("cat .env"), agent.write(settings, SETTINGS)], extra)
        self.says("without the hook the same calls go through, so rv alone stopped them",
                  not os.path.exists(tax) and KEY_START in printed and place.read(settings) == SETTINGS,
                  told=(deleted + printed + wrote)[-900:].replace(KEY, "<the key>"))


def main(argv: list) -> int:
    installing, latest = argv[:1] == ["install"], "--latest" in argv
    words = [word for word in argv[1 if installing else 0:] if word != "--latest"]
    bin_dir = os.path.join(ROOT, ".build", "debug")
    if not installing and words and words[0] not in AGENTS:
        bin_dir = words.pop(0)
    unknown = [word for word in words if word not in AGENTS]
    if unknown or (latest and not installing):
        sys.exit(__doc__)
    hosts = words or list(AGENTS)
    missing = [host for host in hosts if installing or not installed(host)]
    if missing:
        with concurrent.futures.ThreadPoolExecutor(len(missing)) as pool:
            list(pool.map(lambda host: install(host, latest), missing))
    for host in hosts:
        print(json.dumps({"check": "the agent under test: " + host, "status": "INFO", "version": installed(host)}), flush=True)
    if installing:
        return 0
    check = Checks()
    for host in hosts:
        trial = Trial(check, AGENTS[host](), bin_dir)
        try:
            trial.run()
        except (OSError, SystemExit, ValueError, KeyError, subprocess.SubprocessError) as error:
            trial.says("the proof ran to its end", False, error=repr(error)[-1500:])
        finally:
            trial.close()
    return check.finish()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
