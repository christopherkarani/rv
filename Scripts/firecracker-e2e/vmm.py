"""Run Firecracker the way an rv box does, for Scripts/firecracker-e2e.sh.

Usage: python3 vmm.py HELPER RUN              the box itself
       python3 vmm.py HELPER RUN --probe P OP [ARG...]
                                              P in Firecracker's place

HELPER is rv-isolation-exec, and its arguments are limits.json: what
FirecrackerLimits writes, held equal by FirecrackerLimitsTests. This process
is what rv's holder is to a box. It starts the helper, and listens on
RUN/v.sock_5000, where the box's connections to port 5000 of its host arrive.
The exit status is the helper's.
"""

import json
import os
import socket
import subprocess
import sys
import threading

HELLO_PORT = 5000


def serve(listener):
    while True:
        client, _ = listener.accept()
        with client:
            client.sendall(b"hello from rv\n")


def main():
    helper, run = sys.argv[1:3]
    with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "limits.json")) as file:
        arguments = json.load(file)
    arguments = [a.replace("/RUN/", run + "/") if a != "PARENT" else str(os.getpid()) for a in arguments]
    if sys.argv[3:4] == ["--probe"]:
        probe = sys.argv[4]
        limits = arguments[: arguments.index("--")]
        arguments = limits + ["--read", probe, "--", probe, "vmm_cage_probe"] + sys.argv[5:]
    path = "%s/v.sock_%d" % (run, HELLO_PORT)
    for stale in ("%s/v.sock" % run, path):
        if os.path.exists(stale):
            os.unlink(stale)
    listener = socket.socket(socket.AF_UNIX)
    listener.bind(path)
    listener.listen(8)
    threading.Thread(target=serve, args=(listener,), daemon=True).start()
    vm = subprocess.Popen([helper] + arguments, stdin=subprocess.DEVNULL, env={}, cwd="/")
    status = vm.wait()
    return status if status >= 0 else 128 - status


if __name__ == "__main__":
    sys.exit(main())
