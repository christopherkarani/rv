"""Asks rv before Hermes runs a command or touches a file.

Written by rv setup. rv uninstall takes it away.
"""

import json
import os
import subprocess

RV = "__RV__"
BROKEN = "rv is missing or broken, so nothing ran. Ask your user to install rv again."


def register(ctx):
    ctx.register_hook("pre_tool_call", before)


def before(tool_name="", args=None, task_id="", session_id="", **_):
    # Hermes runs the call when a hook fails, so nothing may get out of here.
    try:
        reason = ask(tool_name, args, task_id, session_id)
    except Exception:
        reason = BROKEN
    return None if reason is None else {"action": "block", "message": reason}


def ask(tool_name, args, task_id, session_id):
    """Why the call must stop, or None when it may run."""
    call = {
        "toolName": tool_name,
        "args": args or {},
        "cwd": folder(task_id),
        "sessionId": session_id or None,
    }
    try:
        rv = subprocess.run(
            [RV, "hook", "hermes"],
            input=json.dumps(call, default=str).encode(),
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            cwd="/",
            timeout=20,
        )
    except subprocess.TimeoutExpired:
        return "rv didn't answer in time, so nothing ran."
    if rv.returncode == 0 and not rv.stdout.strip():
        return None
    return json.loads(rv.stdout).get("reason") or BROKEN


def folder(task_id):
    # A `cd` in Hermes' terminal lasts, and its other tools follow it.
    try:
        from tools.file_tools import _resolve_base_dir

        return str(_resolve_base_dir(task_id or "default"))
    except Exception:
        return os.getcwd()
