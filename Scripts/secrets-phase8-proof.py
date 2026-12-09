#!/usr/bin/env python3
"""Real-binary proof of Phase 8 secrets UX.

Usage: Scripts/secrets-phase8-proof.py <path-to-rv>

Throwaway HOME under /tmp. Never the real ~/.config/rv, and no Keychain
writes: imported secrets point at providers, and the stored value checked
and scanned is a host variable. Exit 0 when every step passes.

Run it as an ordinary user, not root. Two current rules shape the steps:
- rv runs a provider CLI only from fixed directories or a root-owned PATH
  directory only root can write, so the fake `infisical` this script puts
  in its own PATH directory must be refused, never run.
- `rv secrets hook run` reads the store in the passwd entry's home, not
  HOME, so the hook is proven with a token-shaped value (a built-in rule),
  and a stored value is proven by `rv secrets scan`, which reads HOME.
"""
import json, os, pwd, shutil, subprocess, sys, tempfile

if len(sys.argv) != 2:
    sys.exit(__doc__)
RV = os.path.abspath(sys.argv[1])
ROOT = tempfile.mkdtemp(prefix="rv-secrets-phase8-", dir="/tmp")
HOME = f"{ROOT}/home"
CONFIG = f"{HOME}/.config/rv"
BIN = f"{ROOT}/bin"
os.makedirs(CONFIG, mode=0o700)
os.makedirs(BIN, mode=0o755)
ENV = {
    "HOME": HOME, "PATH": f"{BIN}:/usr/bin:/bin", "USER": os.environ.get("USER", "ubuntu"),
    "LANG": "C.UTF-8", "GH_TOKEN": "proof-hook-value-xyz",
    # The commit in 8.3 needs an identity; HOME holds no git config.
    "GIT_AUTHOR_NAME": "proof", "GIT_AUTHOR_EMAIL": "proof@example.invalid",
    "GIT_COMMITTER_NAME": "proof", "GIT_COMMITTER_EMAIL": "proof@example.invalid",
}
SECRET = "proof-infisical-value-xyz"
LITERAL = "sk-live-abcdefghijklmnopqrstuvwxyz"
# GitHub token shaped (ghp_ + 36), so the built-in github-token rule fires.
TOKEN = "ghp_" + "Zq7Xk2Lm9Vb4Nc8Rt1Wy5Hd3Jf6Gs0Pa2Qe4"
RAN = f"{ROOT}/infisical-ran"
STEPS = []
# The hook reads the passwd home's store; nothing here may write it.
REAL_CONFIG = f"{pwd.getpwuid(os.getuid()).pw_dir}/.config/rv"


def tree(path):
    return sorted((d, f, os.lstat(os.path.join(d, f)).st_mtime_ns)
                  for d, _, files in os.walk(path) for f in files) if os.path.exists(path) else None


REAL_BEFORE = tree(REAL_CONFIG)


def step(name, ok, detail=""):
    STEPS.append((name, ok))
    print(("PASS " if ok else "FAIL ") + name + (f"  [{detail}]" if detail else ""), flush=True)


def rv(*args):
    return subprocess.run([RV, *args], env=ENV, capture_output=True, text=True, timeout=60)


with open(f"{BIN}/infisical", "w") as f:
    f.write(f"#!/bin/sh\n: > '{RAN}'\nprintf '%s' '{SECRET}'\n")
os.chmod(f"{BIN}/infisical", 0o755)

schema = f"{ROOT}/app.env.schema"
with open(schema, "w") as f:
    f.write(f"""# @defaultSensitive=false
# @initInfisical(projectId=proj, environment=dev)
# ---
# OpenAI
# @sensitive @type=string(startsWith=sk-)
OPENAI_API_KEY=op(op://Eng/OpenAI/credential)
# @sensitive
DATABASE_URL=infisical()
# @sensitive
LITERAL={LITERAL}
PORT=3000
""")

r = rv("secrets", "import", "--varlock", schema, "--dry-run")
step("8.1 dry run names the providers and copies no literal",
     r.returncode == 0 and "import OPENAI_API_KEY: provider onePassword" in r.stdout
     and "import DATABASE_URL: provider infisical" in r.stdout
     and "literal value not copied" in r.stdout and "nothing written" in r.stdout and LITERAL not in r.stdout + r.stderr
     and not os.path.exists(f"{CONFIG}/secrets.json"),
     r.stdout.strip().splitlines()[-1] if r.stdout else r.stderr.strip())
r = rv("secrets", "import", "--varlock", schema)
stored = open(f"{CONFIG}/secrets.json").read() if os.path.exists(f"{CONFIG}/secrets.json") else ""
step("8.1 import writes secrets.json without the literal",
     r.returncode == 0 and "wrote secrets.json" in r.stdout and LITERAL not in stored + r.stdout + r.stderr
     and "op://Eng/OpenAI/credential" in stored and '"infisical"' in stored,
     r.stdout.strip().splitlines()[-1] if r.stdout else r.stderr.strip())
r = rv("secrets", "describe")
step("8.1 describe shows type and delivery, never a reference or a value",
     r.returncode == 0 and "OPENAI_API_KEY  onePassword  environment" in r.stdout and "type: string(startsWith=sk-)" in r.stdout
     and "op://" not in r.stdout and LITERAL not in r.stdout and SECRET not in r.stdout, r.stdout.strip().splitlines()[0])
described = json.loads(rv("secrets", "describe", "--json").stdout)
step("8.1 describe --json",
     {row["name"] for row in described["secrets"]} == {"OPENAI_API_KEY", "DATABASE_URL"}
     and described["secrets"][0]["source"] == "onePassword" and "op://" not in json.dumps(described))

# A stored value rv can resolve without a provider CLI: a host variable.
doc = json.load(open(f"{CONFIG}/secrets.json"))
doc["secrets"].append({
    "name": "GH_TOKEN", "source": {"hostEnvironment": {"variable": "GH_TOKEN"}}, "delivery": {"environment": {}},
})
with open(f"{CONFIG}/secrets.json", "w") as f:
    json.dump(doc, f)
os.chmod(f"{CONFIG}/secrets.json", 0o600)

r = rv("secrets", "check", "GH_TOKEN")
step("8.2 check resolves a stored value and prints a fingerprint, not the value",
     r.returncode == 0 and r.stdout.startswith("ok") and "fingerprint" in r.stdout
     and ENV["GH_TOKEN"] not in r.stdout + r.stderr, r.stdout.strip())
r = rv("secrets", "check", "DATABASE_URL")
step("8.2 a provider CLI found only in a user-writable PATH directory is refused, never run",
     r.returncode == 1 and "not installed" in r.stdout and "root-owned directory on PATH that only root can write" in r.stdout
     and not os.path.exists(RAN) and SECRET not in r.stdout + r.stderr, r.stdout.strip())
r = rv("secrets", "check", "OPENAI_API_KEY")
step("8.2 a missing provider CLI is a typed failure and exits 1",
     r.returncode == 1 and "not installed" in r.stdout and LITERAL not in r.stdout, r.stdout.strip())

repo = f"{ROOT}/repo"
hooks = f"{repo}/.git/hooks"
FOREIGN = "#!/bin/sh\necho foreign\n"
os.makedirs(repo)
subprocess.run(["git", "init", "-q"], cwd=repo, env=ENV, check=True)
with open(f"{hooks}/pre-commit", "w") as f:
    f.write(FOREIGN)
os.chmod(f"{hooks}/pre-commit", 0o755)


def git_rv(*args):
    return subprocess.run([RV, *args], cwd=repo, env=ENV, capture_output=True, text=True, timeout=60)


# rv adds a marked block right after the shebang and keeps every other line;
# no copy of the old hook is moved aside.
r = git_rv("secrets", "hook", "install")
hook = open(f"{hooks}/pre-commit").read()
again = git_rv("secrets", "hook", "install")
step("8.3 install adds rv's block to the existing hook, keeps it, and is idempotent",
     r.returncode == 0 and hook.startswith("#!/bin/sh\n# >>> rv secrets >>>\n")
     and hook.endswith("# <<< rv secrets <<<\necho foreign\n") and hook.count("# >>> rv secrets >>>") == 1
     and "secrets hook run" in hook and os.access(f"{hooks}/pre-commit", os.X_OK)
     and not os.path.exists(f"{hooks}/pre-commit.rv-saved")
     and again.returncode == 0 and open(f"{hooks}/pre-commit").read() == hook,
     r.stdout.strip())

with open(f"{repo}/leak.txt", "w") as f:
    f.write(f"notes\n{TOKEN}\n{ENV['GH_TOKEN']}\n")
subprocess.run(["git", "add", "leak.txt"], cwd=repo, env=ENV, check=True)
r = git_rv("secrets", "hook", "run")
step("8.3 hook run prints path:line and rule, never the value",
     r.returncode == 1 and "leak.txt:2  github-token" in r.stdout
     and TOKEN not in r.stdout + r.stderr and ENV["GH_TOKEN"] not in r.stdout + r.stderr, r.stdout.strip().splitlines()[0])
r = subprocess.run(["git", "commit", "-q", "-m", "leak"], cwd=repo, env=ENV, capture_output=True, text=True, timeout=60)
head = subprocess.run(["git", "rev-parse", "-q", "--verify", "HEAD"], cwd=repo, env=ENV, capture_output=True, text=True)
step("8.3 the installed hook stops the commit and runs the old hook's lines only after it",
     r.returncode != 0 and head.returncode != 0 and "leak.txt:2  github-token" in r.stdout + r.stderr
     and "foreign" not in r.stdout + r.stderr and TOKEN not in r.stdout + r.stderr
     and ENV["GH_TOKEN"] not in r.stdout + r.stderr, (r.stdout + r.stderr).strip().splitlines()[0])
r = git_rv("secrets", "scan", "leak.txt")
step("8.3 scan names a stored value by path:line and name, never the value",
     r.returncode == 1 and "leak.txt:3   GH_TOKEN" in r.stdout and "leak.txt:2   github-token" in r.stdout
     and ENV["GH_TOKEN"] not in r.stdout + r.stderr and TOKEN not in r.stdout + r.stderr, r.stdout.strip())
r = git_rv("secrets", "hook", "uninstall")
step("8.3 uninstall removes only rv's block, leaving the previous hook byte for byte",
     r.returncode == 0 and open(f"{hooks}/pre-commit").read() == FOREIGN, r.stdout.strip())

# The installer before the block replaced the whole hook and moved the old
# one to pre-commit.rv-saved. Installing over it puts the old hook back with
# rv's block in it and drops the saved copy.
with open(f"{hooks}/pre-commit", "w") as f:
    f.write("#!/bin/sh\n# rv-secrets-hook\nexec rv secrets hook run\n")
with open(f"{hooks}/pre-commit.rv-saved", "w") as f:
    f.write(FOREIGN)
r = git_rv("secrets", "hook", "install")
hook = open(f"{hooks}/pre-commit").read()
step("8.3 install migrates the old whole-file hook and its saved copy",
     r.returncode == 0 and hook.startswith("#!/bin/sh\n# >>> rv secrets >>>\n") and hook.endswith("echo foreign\n")
     and "# rv-secrets-hook" not in hook and not os.path.exists(f"{hooks}/pre-commit.rv-saved")
     and git_rv("secrets", "hook", "uninstall").returncode == 0 and open(f"{hooks}/pre-commit").read() == FOREIGN,
     r.stdout.strip())

step("nothing under the real ~/.config/rv changed", tree(REAL_CONFIG) == REAL_BEFORE, REAL_CONFIG)

failed = [name for name, ok in STEPS if not ok]
print(f"\n{len(STEPS) - len(failed)}/{len(STEPS)} passed")
if failed:
    print(f"kept {ROOT}")
    sys.exit(1)
shutil.rmtree(ROOT, ignore_errors=True)
