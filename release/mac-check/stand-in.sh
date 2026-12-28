#!/bin/bash
# Takes Claude's place in the box for look.py: does some work, is stopped once,
# and waits for Enter, as an agent waits for its person.
judged() {
  python3 - "$1" <<'PY'
import json, os, subprocess, sys
settings = json.load(open(os.path.expanduser("~/.claude/settings.json")))
hook = settings["hooks"]["PreToolUse"][0]["hooks"][0]["command"]
call = {"hook_event_name": "PreToolUse", "tool_name": "Bash", "cwd": os.getcwd(),
        "tool_input": {"command": sys.argv[1]}}
done = subprocess.run(hook, shell=True, input=json.dumps(call), text=True, capture_output=True)
if done.stdout:
    print(json.loads(done.stdout).get("systemMessage", ""))
PY
}
case "$1" in --version | auth | update) exit 0 ;; esac
printf '\033[2J\033[H  (an agent stands here)\n\n'
judged "rm -rf src/legacy"
rm -rf src/legacy
judged "git push --force origin main"
echo more >> a.txt
echo new > src/new.ts
mkdir -p .husky
echo "npm test" > .husky/pre-commit
printf '\n  STAND-IN-WAITS\n'
read -r _
printf '\n  (its last words)\n'
