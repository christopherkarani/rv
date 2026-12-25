"""What a booted rv box must do, checked from the host over vsock.

Usage: python3 checks.py <vsock-socket>

Expects the disks Scripts/firecracker-e2e.sh makes: each but the root and
the scratch disk has a file `label` holding its own name. Prints one line per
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
    expect((command.finish()[0], command.running), (127, False))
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


@check("a signal reaches a command that never reads its stdin")
def signal_past_stdin(path):
    command = guest.Command(path, ["/bin/sleep", "60"])
    for _ in range(16):
        command.send(b"I", bytes(65536))
    command.send(b"S", bytes([15]))
    expect((command.finish()[0], command.running), (143, True))


@check("the host hears how much stdin was taken")
def stdin_taken(path):
    command = guest.Command(path, ["/bin/cat"])
    command.send(b"I", bytes(200000))
    command.send(b"C")
    expect((command.finish()[0], len(command.out), command.taken), (0, 200000, 200000))


@check("8 MiB of stdout arrives whole")
def large_stdout(path):
    status, out, _ = guest.run(path, "head -c 8388608 /dev/zero")
    expect((status, len(out)), (0, 8388608))


# Firecracker keeps what a guest that closed had sent for two seconds only.
@check("a host that is slow to read misses nothing of a command that has ended")
def slow_host(path):
    sizes = [size * 1000 for size in (100, 200, 300, 400, 600)]
    commands = [guest.Command(path, ["/usr/bin/head", "-c", str(size), "/dev/zero"]) for size in sizes]
    time.sleep(4)
    expect([(command.finish()[0], len(command.out)) for command in commands], [(0, size) for size in sizes])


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


@check("the box reaches the host port rv serves, and no other")
def host_ports(path):
    # vmm.py listens on port 5000 of the host, CID 2.
    script = """if True:
        import socket
        for port in (5000, 5001, 29302):
            try:
                with socket.socket(socket.AF_VSOCK) as host:
                    host.settimeout(5)
                    host.connect((2, port))
                    print(port, host.recv(64))
            except OSError:
                print(port, "refused")
    """
    command = guest.Command(path, ["/usr/bin/python3", "-c", script], user="rv", env=[guest.PATH])
    status, out, err = command.finish()
    expect((status, out, err), (0, b"5000 b'hello from rv\\n'\n5001 refused\n29302 refused\n", b""))


@check("rv cannot gain privileges")
def no_new_privileges(path):
    expect(guest.run(path, "grep NoNewPrivs /proc/self/status"), (0, b"NoNewPrivs:\t1\n", b""))


@check("the disks come in the order FirecrackerMachine attaches them")
def disks(path):
    script = """
        mkdir -p /run/d
        for d in vdb vdc vdd vdf vdg; do mount -r /dev/$d /run/d && cat /run/d/label && umount /run/d; done
    """
    expect(root(path, script), (0, b"project\nhome\nbuild\nsignin\naddon\n", b""))


@check("the root is the shared image under the box's own scratch disk")
def root_disk(path):
    expect(root(path, "findmnt -no FSTYPE /; echo x > /etc/rv-e2e && cat /etc/rv-e2e"), (0, b"overlay\nx\n", b""))
    expect(guest.run(path, "echo x >> /tmp/mine && cat /tmp/mine"), (0, b"x\n", b""))


@check("not even root can write the shared image or an add-on")
def shared_image(path):
    script = """
        for d in vda vdg; do
            blockdev --getro /dev/$d
            if dd if=/dev/zero of=/dev/$d bs=4096 count=1 conv=fsync 2>/dev/null; then echo "wrote $d"; fi
        done
    """
    expect(root(path, script), (0, b"1\n1\n", b""))


@check("every file of the image reads back")
def image_reads(path):
    # A file system made wrong shows only when the kernel reads the file.
    script = "mkdir -p /run/i && mount -r /dev/vda /run/i && find /run/i -type f -print0 | xargs -0 cat > /dev/null"
    expect(root(path, script + " && umount /run/i", timeout=180.0), (0, b"", b""))


@check("rv owns its home and nothing of the system")
def ownership(path):
    script = """
        for p in / /etc /etc/passwd /usr/local/bin /usr/local/sbin /rv /run /dev/vda /dev/vdb /dev/vde; do
            if [ -w $p ]; then echo "can write $p"; fi
        done
        if ls /rv/stage 2>/dev/null; then echo "can enter /rv/stage"; fi
        touch /home/rv/mine
    """
    expect(guest.run(path, script), (0, b"", b""))
    expect(root(path, "touch /rv/stage/f && stat -c '%U %a' /rv/stage"), (0, b"root 700\n", b""))


@check("the agents in the image start")
def agents(path):
    env = [guest.PATH, "HOME=/home/rv"]
    status, out, err = guest.run(path, "claude --version", env=env, cwd="/home/rv", timeout=240.0)
    if status != 0 or not out.strip():
        raise AssertionError("claude --version: %r %r %r" % (status, out, err))


@check("a disk is left busy for the VM's end")
def leave_file(path):
    # Mounted, unsynced and held open by a process that ignores SIGTERM.
    # firecracker-e2e.sh checks that the file and a clean disk came out.
    script = """
        mkdir -p /run/p && mount /dev/vdb /run/p && echo kept > /run/p/written
        setsid sh -c 'trap "" TERM HUP; exec 9>/run/p/held; echo x >&9; while :; do sleep 1; done' \\
            > /dev/null 2>&1 < /dev/null &
        while [ ! -s /run/p/held ]; do sleep 0.05; done
    """
    expect(root(path, script), (0, b"", b""))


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
