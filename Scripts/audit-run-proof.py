#!/usr/bin/env python3
"""Real-binary proof that forwarded audit events name their agent run (AUDIT-01).

Usage: Scripts/audit-run-proof.py <path-to-rv>

Runs rv under a throwaway HOME, never the real ~/.config/rv. Writes three
ledger lines the way rvd and the workspace host write them (a contained
run's admission and Agent Instance line, and a host agent's hook deny), then
reads them back through `rv audit export`:
- OCSF names the run (`actor.session.uid`, `unmapped.rv_agent_run`) and the
  Agent Instance (`actor.app_uid`, `unmapped.rv_agent_instance`);
- a hook deny's run is its hook session, and it names no instance;
- the rv.audit.v1 export is unchanged: no new keys, so an event's OCSF uid
  and what a SIEM already holds stay the same.
Exit 0 when every step passes.
"""
import atexit, json, os, shutil, subprocess, sys, tempfile, time

if len(sys.argv) != 2:
    sys.exit(__doc__)
RV = os.path.abspath(sys.argv[1])
STEPS = []


def step(name, ok, detail=""):
    STEPS.append(ok)
    print(("PASS " if ok else "FAIL ") + name + (f" ({detail})" if detail and not ok else ""), flush=True)


root = tempfile.mkdtemp(prefix="rv-audit-run-")
atexit.register(shutil.rmtree, root, ignore_errors=True)
home = os.path.join(root, "home")
config = os.path.join(home, ".config", "rv")
os.makedirs(config, mode=0o700)
env = {"HOME": home, "PATH": "/usr/bin:/bin", "LANG": "C.UTF-8", "USER": os.environ.get("USER", "rvproof")}
now = time.time()


def write(name, row):
    with open(os.path.join(config, name), "a", encoding="utf-8") as handle:
        handle.write(json.dumps(row, sort_keys=True) + "\n")


RUN, INSTANCE, WORKSPACE = "7F3E2A10-0000-4000-8000-000000000001", "1C2D3E4F-0000-4000-8000-000000000002", "9A8B7C6D-0000-4000-8000-000000000003"
write("runtime-admission.jsonl", {
    "authorization": "allowed", "recordedAt": now - 30, "session": RUN, "workspace": WORKSPACE,
    "agentInstance": INSTANCE, "agentDefinition": "rv-box", "httpDestination": "api.github.com", "result": "allowed",
})
write("agent-instances.jsonl", {
    "kind": "established", "instance": INSTANCE, "workspace": WORKSPACE, "runtime": RUN, "definition": "rv-box",
    "revision": "ab" * 32, "ownerUID": os.getuid(), "assurance": "unattested", "recordedAt": now - 40,
})
write("blocks.jsonl", {
    "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now - 20)), "rule_id": "core.git:reset-hard",
    "host": "claude", "tool": "Bash", "session": "sess-proof-1",
})


def export(fmt):
    done = subprocess.run([RV, "audit", "export", "--format", fmt], env=env, capture_output=True, text=True, timeout=60)
    step(f"rv audit export --format {fmt} exits 0", done.returncode == 0, done.stderr.strip()[:300])
    return [json.loads(line) for line in done.stdout.splitlines() if line.strip()]


ocsf = export("ocsf")
by_kind = {e.get("unmapped", {}).get("rv_kind"): e for e in ocsf}
admission, instance, deny = by_kind.get("admission"), by_kind.get("agent.established"), by_kind.get("command.denied")
step("three events exported", admission is not None and instance is not None and deny is not None, str(sorted(by_kind)))
if admission and instance and deny:
    for name, event in (("admission", admission), ("agent instance line", instance)):
        actor, unmapped = event.get("actor", {}), event.get("unmapped", {})
        step(f"{name}: actor.session.uid is the run", actor.get("session", {}).get("uid") == RUN, json.dumps(actor))
        step(f"{name}: rv_agent_run is the run", unmapped.get("rv_agent_run") == RUN, json.dumps(unmapped))
        step(f"{name}: actor.app_uid is the Agent Instance", actor.get("app_uid") == INSTANCE, json.dumps(actor))
        step(f"{name}: rv_agent_instance is the Agent Instance", unmapped.get("rv_agent_instance") == INSTANCE, json.dumps(unmapped))
    step("hook deny: the run is its hook session",
         deny.get("actor", {}).get("session", {}).get("uid") == "sess-proof-1"
         and deny.get("unmapped", {}).get("rv_agent_run") == "sess-proof-1", json.dumps(deny.get("actor")))
    step("hook deny: names no Agent Instance",
         "app_uid" not in deny.get("actor", {}) and "rv_agent_instance" not in deny.get("unmapped", {}), json.dumps(deny))

native = export("rv")
keys = set().union(*(e.keys() for e in native)) if native else set()
step("rv.audit.v1 export adds no keys", keys <= {"schema", "time", "kind", "decision", "subject", "reason", "workspace", "runtime",
                                                  "agent", "source", "detail", "prev", "chainHead"}, str(sorted(keys)))

print(f"{sum(STEPS)}/{len(STEPS)} passed", flush=True)
sys.exit(0 if all(STEPS) else 1)
