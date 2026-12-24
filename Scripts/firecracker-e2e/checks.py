"""What a booted rv box must do, checked from the host over vsock.

Usage: python3 checks.py <vsock-socket>

Expects Scripts/firecracker-e2e.sh's three extra disks: project, home and
build, each with a file `label` holding its own name. Prints one line per
check, then asks the VM to end. Exits 1 when any check fails.
"""

import hashlib
import sys
import time

import guest_client as guest

CHECKS = []


def check(name):
    def register(body):
        CHECKS.append((name, body))
        return body

    return register


def expect(got, wanted):
    if got != wanted:
        raise AssertionError("got %r, wanted %r" % (got, wanted))


def root(path, script, **options):
    return guest.run(path, script, user="root", **options)


@check("a command runs as the image's rv user")
def runs_as_user(path):
    expect(guest.run(path, "id -un; pwd", cwd="/home/rv"), (0, b"rv\n/home/rv\n", b""))


@check("stdout, stderr and the exit status stay apart")
def separate_streams(path):
    expect(guest.run(path, "echo out; echo err >&2; exit 7"), (7, b"out\n", b"err\n"))


@check("a command killed by a signal reports 128+n")
def killed(path):
    expect(guest.run(path, "kill -9 $$"), (137, b"", b""))


@check("a missing command and a missing user are refused")
def refused(path):
    command = guest.Command(path, ["/no/such/program"])
    expect(command.finish()[0], 127)
    try:
        guest.run(path, "true", user="nobody-here")
    except guest.GuestError as error:
        expect(str(error), "no such user in the image")
    else:
        raise AssertionError("an unknown user ran a command")


@check("8 MiB of stdin comes back whole")
def large_stdin(path):
    data = bytes(range(256)) * (8 * 4096)
    status, out, _ = guest.run(path, "sha256sum", stdin=data)
    expect((status, out.split()[0].decode()), (0, hashlib.sha256(data).hexdigest()))


@check("8 MiB of stdout arrives whole")
def large_stdout(path):
    status, out, _ = guest.run(path, "head -c 8388608 /dev/zero")
    expect((status, len(out)), (0, 8388608))


@check("a terminal has a size, follows a resize and takes ^C")
def terminal(path):
    env = [guest.PATH, "TERM=xterm-256color"]
    command = guest.Command(path, ["/bin/bash", "--norc", "--noprofile"], env=env, size=(24, 80))
    command.send(b"I", b"tty; stty size\r")
    command.wait_for(b"24 80\r\n")
    if b"/dev/pts/" not in command.out:
        raise AssertionError("no terminal: %r" % command.out)
    command.send(b"W", b"\x00\x32\x00\x84")
    command.send(b"I", b"stty size\r")
    command.wait_for(b"50 132\r\n")
    command.send(b"I", b"echo wait''ing; sleep 600\r")
    command.wait_for(b"waiting\r\n")
    # Until sleep is in the foreground, ^C only cancels the line.
    time.sleep(1.0)
    command.send(b"I", b"\x03")
    command.send(b"I", b"echo code=$?\r")
    command.wait_for(b"code=130\r\n")
    command.send(b"I", b"exit 3\r")
    expect(command.finish()[0], 3)


@check("a signal from the host reaches the command")
def signal(path):
    command = guest.Command(path, ["/bin/sh", "-c", "echo up; exec sleep 600"])
    command.wait_for(b"up\n")
    command.send(b"S", b"\x0f")
    expect(command.finish()[0], 143)


@check("closing the connection ends the command")
def hang_up(path):
    command = guest.Command(path, ["/bin/sh", "-c", "echo up; exec sleep 98765"])
    command.wait_for(b"up\n")
    command.sock.close()
    for _ in range(50):
        if guest.run(path, "pgrep -f '[s]leep 98765'")[0] == 1:
            return
        time.sleep(0.2)
    raise AssertionError("the command outlived its connection")


@check("the only network interface is loopback, and it is up")
def no_network(path):
    expect(root(path, "ls /sys/class/net"), (0, b"lo\n", b""))
    status, _, _ = guest.run(path, "grep -q '^[^I]*:' /proc/net/route && exit 1; test $(wc -l < /proc/net/route) -le 1")
    expect(status, 0)
    probe = "exec 3<>/dev/tcp/1.1.1.1/443"
    command = guest.Command(path, ["/bin/bash", "-c", probe])
    status, _, err = command.finish()
    if status == 0 or b"unreachable" not in err:
        raise AssertionError("an outside address answered oddly: %r %r" % (status, err))


@check("rv cannot gain privileges")
def no_new_privileges(path):
    expect(guest.run(path, "grep NoNewPrivs /proc/self/status"), (0, b"NoNewPrivs:\t1\n", b""))


@check("the disks come in the order BoxGuestDevices.firecracker names")
def disks(path):
    script = "mkdir -p /run/d && for d in vdb vdc vdd; do mount /dev/$d /run/d && cat /run/d/label && umount /run/d; done"
    expect(root(path, script), (0, b"project\nhome\nbuild\n", b""))
    expect(root(path, "findmnt -no SOURCE,FSTYPE /"), (0, b"/dev/vda ext4\n", b""))


@check("the agents in the image start")
def agents(path):
    env = [guest.PATH, "HOME=/home/rv"]
    status, out, err = guest.run(path, "claude --version", env=env, cwd="/home/rv", timeout=240.0)
    if status != 0 or not out.strip():
        raise AssertionError("claude --version: %r %r %r" % (status, out, err))


@check("a file written to a disk is flushed when the VM ends")
def leave_file(path):
    # Left mounted and unsynced on purpose; firecracker-e2e.sh reads it back.
    expect(root(path, "mkdir -p /run/p && mount /dev/vdb /run/p && echo kept > /run/p/written"), (0, b"", b""))


def main():
    path = sys.argv[1]
    started = time.monotonic()
    guest.wait_ready(path, 60)
    print("the guest answered after %.2fs" % (time.monotonic() - started))
    failed = 0
    for name, body in CHECKS:
        started = time.monotonic()
        try:
            body(path)
            line = "PASS %s" % name
        except Exception as error:  # Each failure is reported; the run goes on.
            failed += 1
            line = "FAIL %s: %s: %s" % (name, type(error).__name__, error)
        print("%s (%.1fs)" % (line, time.monotonic() - started), flush=True)
    print("%d checks, %d failed" % (len(CHECKS), failed))
    guest.power_off(path)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
