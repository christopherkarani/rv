#!/usr/bin/env python3
"""The smallest MCP server: its one tool says on which kind of computer it runs.

check.py gives it to rv, and an agent in a box calls it."""

import json
import platform
import sys

TOOL = {"name": "where", "description": "Says where it runs",
        "inputSchema": {"type": "object", "properties": {}}}


def answer(method, params):
    if method == "initialize":
        return {"protocolVersion": params["protocolVersion"], "capabilities": {"tools": {}},
                "serverInfo": {"name": "where", "version": "1"}}
    if method == "tools/list":
        return {"tools": [TOOL]}
    if method == "tools/call":
        return {"content": [{"type": "text", "text": f"here is {platform.node()}"}]}
    return {}


if __name__ == "__main__":
    for line in sys.stdin:
        asked = json.loads(line)
        if "id" in asked:
            result = answer(asked["method"], asked.get("params", {}))
            print(json.dumps({"jsonrpc": "2.0", "id": asked["id"], "result": result}), flush=True)
