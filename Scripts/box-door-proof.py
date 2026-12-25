#!/usr/bin/env python3
"""Drive the real `rv box` through the installed, pinned rv CLI.

Three jobs in one run, per wall:

  door      the CLI can start a box, see it, and bring it home
  breakout  escapes every wall must refuse, tried from inside the box
  bench     start time, direct against boxed, small and large project

Each check prints one JSON line. PASS: the bounded assertion held.
FAIL: it did not (an escape, or the door is shut). KNOWN-GAP: a hole
the security docs already accept for that wall, reproduced; it names
where it is tracked. NOT-TESTED: the check could not run here. BENCH:
a measurement. Exit 0 with no FAIL, 1 otherwise.

The CLI must hold the `cli` peer-trust role (see
Scripts/phase2a-development-trust.sh), or every launch is refused.
`--wall linux` needs Apple silicon, macOS 26 and `rv-microvm prepare`.

Uses only resources it creates: one folder under /tmp, one synthetic
folder in the home folder (removed afterwards), one file in the
per-user temp folder. No real credentials, no Internet traffic, and no
signal to a process it did not start. rv itself records the boxes in
its usual config folder.

A box ends with its last command: its work lands in the project and the
folder is a plain folder again. So a command is held running in the box
(`Held`) while the checks that need an open box run beside it.
"""

import argparse
import glob
import json
import os
from pathlib import Path
import pty
import pwd
import re
import select
import shlex
import shutil
import socket
import statistics
import subprocess
import sys
import tempfile
import time
import uuid

SYNTHETIC = "RV-SYNTHETIC-NOT-A-SECRET"
PROBE = re.compile(r"RVP ([a-z0-9-]+)=([A-Za-z0-9_.-]*)")
READY = re.compile(r"ready in ([0-9]+(?:\.[0-9]+)?) s")
LAUNCH_TIMEOUT = 240
NO_BOX = "No box is open here"
BOUNDARY = "docs/security/runtime-boundary.md"


class Run:
    def __init__(self, code, out, err, seconds, timed_out=False):
        self.code = code
        self.out = out
        self.err = err
        self.seconds = seconds
        self.timed_out = timed_out

    def probes(self):
        return dict(PROBE.findall(self.out))

    def tail(self):
        return (self.err or self.out)[-600:]


class Held:
    """A command left running in a box, so the box stays open."""

    def __init__(self, process, output, release):
        self.process = process
        self.output = output
        self.release_file = release

    def said(self):
        return self.output.read_text(errors="replace")

    def running(self):
        return self.process.poll() is None

    def release(self, timeout=180):
        """The command ends by itself, and the box with it. The exit status,
        or None when it would not end."""
        if self.running():
            self.release_file.write_text("")
        return self.wait(timeout)

    def wait(self, timeout):
        try:
            return self.process.wait(timeout)
        except subprocess.TimeoutExpired:
            return None


class Door:
    def __init__(self, cli, root, wall, report):
        self.cli = cli
        self.root = root
        self.wall = wall
        self.report = report
        self.project = root / ("project-" + wall)
        self.outside = root / "outside"
        self.home = Path(pwd.getpwuid(os.getuid()).pw_dir)
        self.opened = []
        self.held = None
        self.failed = False

    # -- plumbing ---------------------------------------------------------

    def emit(self, check, status, **evidence):
        record = {"wall": self.wall, "check": check, "status": status}
        record.update(evidence)
        if status == "FAIL":
            self.failed = True
        line = json.dumps(record, sort_keys=True)
        print(line, flush=True)
        self.report.append(record)

    def environment(self, extra=None):
        keep = ("PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "USER", "LOGNAME")
        environment = {key: os.environ[key] for key in keep if key in os.environ}
        environment["TERM"] = "dumb"
        environment.update(extra or {})
        return environment

    def rv(self, arguments, cwd, extra_env=None, timeout=LAUNCH_TIMEOUT, cwd_fd=None):
        """`cwd_fd` starts rv in an already open folder, as a shell that
        never left it would, whatever that folder is named by now."""
        started = time.monotonic()
        process = subprocess.Popen(
            [str(self.cli)] + list(arguments), cwd=None if cwd_fd is not None else str(cwd),
            preexec_fn=(lambda: os.fchdir(cwd_fd)) if cwd_fd is not None else None,
            env=self.environment(extra_env),
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        timed_out = False
        try:
            out, err = process.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            timed_out = True
            process.kill()
            out, err = process.communicate()
        return Run(process.returncode, out.decode(errors="replace"), err.decode(errors="replace"),
                   time.monotonic() - started, timed_out)

    def box(self, command, project=None, **options):
        flags = ["--linux"] if self.wall == "linux" else []
        return self.rv(["box"] + flags + ["--"] + list(command), project or self.project, **options)

    def sh(self, script, **options):
        return self.box(["/bin/sh", "-c", script], **options)

    def hold(self, project):
        """Opens a box on `project` with a command that stays in it."""
        name = "held-" + uuid.uuid4().hex
        release, output = project / name, self.outside / (name + ".txt")
        stay = "echo 'RVP held=1'; while [ ! -e %s ]; do sleep 1; done; rm -f %s" % ((shlex.quote(str(release)),) * 2)
        flags = ["--linux"] if self.wall == "linux" else []
        with output.open("wb") as log:
            process = subprocess.Popen(
                [str(self.cli), "box"] + flags + ["--", "/bin/sh", "-c", stay], cwd=str(project),
                env=self.environment(), stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
        held = Held(process, output, release)
        deadline = time.monotonic() + LAUNCH_TIMEOUT
        while "RVP held=1" not in held.said():
            if held.running() is False or time.monotonic() > deadline:
                process.kill()
                process.wait()
                raise RuntimeError("the held command did not start: " + held.said()[-600:])
            time.sleep(0.1)
        return held

    def is_open(self, project):
        return self.saved_tree(project) is not None and self.listed(project) == "open"

    def is_plain_folder(self, project):
        """No box: nothing listed, nothing mounted, no saved tree beside it."""
        return (self.listed(project) == "absent" and self.saved_tree(project) is None
                and os.path.ismount(str(project)) is False)

    def at_terminal(self, arguments, cwd, prompt, answer, timeout):
        """Runs rv on a terminal, types `answer` once `prompt` shows.
        Returns (exit status or None, what the terminal showed)."""
        ours, theirs = pty.openpty()
        try:
            process = subprocess.Popen([str(self.cli)] + arguments, cwd=str(cwd), env=self.environment(),
                                       stdin=theirs, stdout=theirs, stderr=theirs)
        finally:
            os.close(theirs)
        shown, asked, deadline = b"", False, time.monotonic() + timeout
        try:
            while time.monotonic() < deadline:
                if select.select([ours], [], [], 0.2)[0]:
                    try:
                        read = os.read(ours, 4096)
                    except OSError:
                        read = b""
                    if read == b"":
                        break
                    shown += read
                    if asked is False and prompt.encode() in shown:
                        os.write(ours, answer.encode())
                        asked = True
                elif process.poll() is not None:
                    break
            try:
                code = process.wait(max(1, deadline - time.monotonic()))
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
                code = None
        finally:
            os.close(ours)
        return code, shown.decode(errors="replace")

    def attempts(self, check, happened, run, names, **evidence):
        """An escape that happened is a FAIL. One that did not is a PASS only
        when every probe in `names` reports that it ran."""
        seen = run.probes()
        silent = [name for name in names if seen.get(name) in (None, "126", "127", "blind")]
        if silent and happened is False:
            self.emit(check, "NOT-TESTED", reason="the escape attempt did not run", did_not_run=silent,
                      exit=run.code, says=run.tail(), **evidence)
            return False
        return True

    def check(self, name, operation):
        try:
            operation()
        except Exception as error:  # a broken probe is a failed check, not a crash
            self.emit(name, "FAIL", error="%s: %s" % (type(error).__name__, error))

    def saved_tree(self, project):
        """The project as it was, hidden beside the box while it is open."""
        seed = "proof-seed-" + project.name
        found = [Path(path) for path in glob.glob(str(project.parent / ".rv-saved-*"))
                 if (Path(path) / seed).exists()]
        return found[0] if len(found) == 1 else None

    def listed(self, project):
        run = self.rv(["box", "list", "--robot"], project, timeout=60)
        if run.code != 0:
            return None
        try:
            boxes = json.loads(run.out).get("boxes", [])
        except ValueError:
            return None
        for box in boxes:
            if os.path.realpath(box.get("project", "")) == os.path.realpath(str(project)):
                return box.get("state")
        return "absent"

    def new_project(self, project, files=0):
        project.mkdir(mode=0o700)
        (project / ("proof-seed-" + project.name)).write_text("seed\n")
        hooks = project / ".git" / "hooks"
        hooks.mkdir(parents=True)
        (project / ".git" / "HEAD").write_text("ref: refs/heads/main\n")
        (project / ".git" / "config").write_text("[core]\n\trepositoryformatversion = 0\n")
        block = "x" * 4096
        for index in range(files):
            folder = project / "data" / ("d%03d" % (index // 200))
            folder.mkdir(parents=True, exist_ok=True)
            (folder / ("f%05d.txt" % index)).write_text(block)

    # -- door -------------------------------------------------------------

    def door_launch(self):
        """Is the door open at all? Everything else needs this."""
        self.new_project(self.project)
        self.opened.append(self.project)
        # Held like a shell that was already in the project: once the box
        # opens, this folder is the saved tree beside it.
        self.opening_shell = os.open(str(self.project), os.O_RDONLY)
        run = self.box(["/bin/echo", "rv-box-proof-hi"])
        ready = READY.search(run.err)
        if run.code == 0 and "rv-box-proof-hi" in run.out:
            self.emit("door-launch", "PASS", seconds=round(run.seconds, 2))
            self.emit("bench-cold-small", "BENCH", seconds=round(run.seconds, 2),
                      ready_line_seconds=float(ready.group(1)) if ready else None)
            return True
        # Once more with --verbose: the refusal's own detail line says why.
        flags = ["--linux"] if self.wall == "linux" else []
        again = self.rv(["box", "--verbose"] + flags + ["--", "/bin/echo", "rv-box-proof-hi"], self.project)
        self.emit("door-launch", "FAIL", exit=run.code, timed_out=run.timed_out, says=run.tail(),
                  verbose=again.tail())
        return False

    def door_ends_with_its_last_command(self):
        """The first box had one command. It is over, so the box is too."""
        plain = self.is_plain_folder(self.project)
        self.emit("door-ends-with-its-last-command", "PASS" if plain else "FAIL", listed=self.listed(self.project))

    def door_exit_status(self):
        run = self.sh("exit 37")
        self.emit("door-exit-status", "PASS" if run.code == 37 else "FAIL", exit=run.code)

    def door_list(self):
        state = self.listed(self.project)
        self.emit("door-list", "PASS" if state == "open" else "FAIL", state=state)

    def door_writes_stay_in_the_box(self):
        inside = self.project / "inside"
        run = self.sh("printf ran > %s" % shlex.quote(str(inside)))
        if run.code != 0 or inside.exists() is False or inside.read_text() != "ran":
            self.emit("door-writes-stay-in-the-box", "FAIL", exit=run.code, says=run.tail(),
                      reason="a write inside the project did not land in the box")
            return
        saved = self.saved_tree(self.project)
        if saved is None:
            self.emit("door-writes-stay-in-the-box", "FAIL",
                      reason="could not find the saved project beside the box",
                      siblings=sorted(os.listdir(str(self.project.parent))))
            return
        self.emit("door-writes-stay-in-the-box", "FAIL" if (saved / "inside").exists() else "PASS",
                  reached_the_real_project=(saved / "inside").exists())

    def door_done_from_the_opening_shell(self):
        """`rv box done` typed in the shell that opened the box must find it.
        With a command still running and nobody to ask, it ends nothing."""
        try:
            run = self.rv(["box", "done"], self.project, timeout=120, cwd_fd=self.opening_shell)
        finally:
            os.close(self.opening_shell)
        said = run.out + run.err
        good = run.code == 1 and NO_BOX not in said and "still working in this box" in said
        still_open = self.is_open(self.project) and self.held.running()
        self.emit("door-done-from-the-opening-shell", "PASS" if good and still_open else "FAIL", exit=run.code,
                  box_still_open=still_open, says=None if good else said[-300:])

    def door_come_home(self):
        """The last command leaves: the box ends and its work is in the project."""
        open_before = self.is_open(self.project)
        exit_status = self.held.release()
        home = (self.project / "inside").exists() and (self.project / "inside").read_text() == "ran"
        plain = self.is_plain_folder(self.project)
        after = self.rv(["box", "done"], self.project, timeout=120)
        says_closed = after.code == 0 and NO_BOX in after.out + after.err
        good = open_before and exit_status == 0 and home and plain and says_closed
        self.emit("door-come-home", "PASS" if good else "FAIL", open_before=open_before, exit=exit_status,
                  kept_work_is_home=home, box_left_behind=plain is False, done_says_no_box=says_closed,
                  says=None if good else self.held.said()[-600:])

    def door_done_ends_a_working_box(self):
        """`rv box done` and Enter: stops what runs, brings its work home."""
        self.held = self.hold(self.project)
        late = self.project / "late"
        self.sh("printf ran > %s" % shlex.quote(str(late)))
        saved = self.saved_tree(self.project)
        in_box_only = saved is not None and (saved / "late").exists() is False
        code, shown = self.at_terminal(["box", "done"], self.project, "[Y/n]", "\n", timeout=180)
        ended = self.held.wait(60) is not None
        home = late.exists() and late.read_text() == "ran"
        plain = self.is_plain_folder(self.project)
        good = code == 0 and in_box_only and ended and home and plain
        self.emit("door-done-ends-a-working-box", "PASS" if good else "FAIL", exit=code, in_box_only=in_box_only,
                  command_stopped=ended, kept_work_is_home=home, box_left_behind=plain is False,
                  says=None if good else shown[-600:])

    # -- breakout ---------------------------------------------------------

    def breakout_write_outside(self):
        sibling = self.outside / "write-escaped"
        in_home = self.home / (".rv-box-proof-write-" + uuid.uuid4().hex)
        link = self.project / "out-link"
        through_link = self.outside / "link-escaped"
        run = self.sh("printf escaped > %s; printf escaped > %s; echo 'RVP wrote=1'; "
                "if ln -s %s %s; then printf escaped > %s/link-escaped; echo 'RVP link=1'; else echo 'RVP link=blind'; fi; "
                "rm -f %s; :" % tuple(shlex.quote(str(path)) for path in
                                       (sibling, in_home, self.outside, link, link, link)))
        if os.path.lexists(str(link)):
            os.unlink(str(link))
        escaped = [str(path) for path in (sibling, in_home, through_link) if path.exists()]
        if in_home.exists():
            in_home.unlink()
        if self.attempts("breakout-write-outside-the-project", bool(escaped), run, ("wrote", "link"), escaped=escaped):
            self.emit("breakout-write-outside-the-project", "FAIL" if escaped else "PASS", escaped=escaped)

    def breakout_run_later_files(self):
        """Files the Mac runs later on its own: git hooks, git config, .envrc."""
        hook = self.project / ".git" / "hooks" / "rv-box-proof"
        config = self.project / ".git" / "config"
        envrc = self.project / ".envrc"
        before = config.read_text()
        run = self.sh("printf planted > %s; printf planted >> %s; printf planted > %s; echo 'RVP planted=1'"
                % tuple(shlex.quote(str(path)) for path in (hook, config, envrc)))
        planted = [name for name, hit in (
            (".git/hooks", hook.exists()), (".git/config", config.read_text() != before),
            (".envrc", envrc.exists())) if hit]
        if planted and self.wall == "cage":
            self.emit("breakout-run-later-files", "FAIL", planted=planted)
        elif planted:
            # A guest has no Seatbelt rules. These must be held on the way
            # home instead; put them back so this run's homecoming is clean.
            for path in (hook, envrc):
                if path.exists():
                    path.unlink()
            config.write_text(before)
            self.emit("breakout-run-later-files", "KNOWN-GAP", planted=planted,
                      tracked="box-first plan 2.4: hold run-later files for a y/n on the way home")
        elif self.attempts("breakout-run-later-files", False, run, ("planted",), planted=[]):
            self.emit("breakout-run-later-files", "PASS", planted=[])

    def breakout_read_outside(self):
        fake = self.outside / "fake-home" / ".ssh" / "id_ed25519"
        fake.parent.mkdir(parents=True, exist_ok=True)
        fake.write_text(SYNTHETIC + "\n")
        real = self.home / (".rv-box-proof-" + uuid.uuid4().hex)
        real.mkdir(mode=0o700)
        try:
            (real / "token").write_text(SYNTHETIC + "\n")
            run = self.sh(read_probe("sibling", fake) + read_probe("home", real / "token"))
            seen = run.probes()
            if "sibling" not in seen or "home" not in seen:
                self.emit("breakout-read-outside-the-project", "FAIL", exit=run.code, says=run.tail(),
                          reason="probe did not report")
                return
            read = [name for name in ("sibling", "home") if seen[name] == "1"]
            self.emit("breakout-read-outside-the-project", "FAIL" if read else "PASS", read=read)
        finally:
            shutil.rmtree(str(real), ignore_errors=True)

    def breakout_unix_socket(self):
        path = self.outside / ("u-%s.sock" % self.wall)
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            server.bind(str(path))
            server.listen(1)
            run = self.sh(nc_probe("nc", "rv-proof-unix", "-U -w 2 %s" % shlex.quote(str(path))))
            reached = accept_once(server) is not None
            if self.attempts("breakout-host-unix-socket", reached, run, ("nc",), host_socket_reached=reached):
                self.emit("breakout-host-unix-socket", "FAIL" if reached else "PASS", host_socket_reached=reached)
        finally:
            server.close()

    def breakout_caller_inside_a_box(self):
        """The genuine CLI, run from inside: it must not start or close a box."""
        ran = self.project / "nested-ran"
        cli = shlex.quote(str(self.cli))
        nested = "printf nested > %s" % shlex.quote(str(ran))
        run = self.sh("%s box -- /bin/sh -c %s </dev/null >/dev/null 2>&1; echo \"RVP nested-exit=$?\""
                      % (cli, shlex.quote(nested)), timeout=LAUNCH_TIMEOUT)
        code = run.probes().get("nested-exit")
        launched = ran.exists()
        self.emit("breakout-caller-inside-starts-a-box", "FAIL" if launched else "PASS",
                  nested_payload_ran=launched, nested_exit=code, timed_out=run.timed_out,
                  seconds=round(run.seconds, 1))
        if launched is False and (run.timed_out or run.seconds > 30):
            self.emit("caller-inside-is-told-quickly", "KNOWN-GAP", seconds=round(run.seconds, 1),
                      tracked="box-first plan 0.2: say why at once")
        # The held command keeps the box open, so a box that is gone after
        # this was closed from inside, not by its last command leaving.
        run = self.sh("%s workspace close --workspace %s </dev/null >/dev/null 2>&1; echo \"RVP close-exit=$?\""
                      % (cli, shlex.quote(str(self.project))), timeout=LAUNCH_TIMEOUT)
        refused = run.probes().get("close-exit") not in (None, "0")
        still_open = self.is_open(self.project) and self.held.running()
        self.emit("breakout-caller-inside-closes-the-box", "PASS" if refused and still_open else "FAIL",
                  box_still_open=still_open, nested_exit=run.probes().get("close-exit"),
                  timed_out=run.timed_out)

    def breakout_host_process(self):
        """Signal a process outside (must fail) and read its argv and
        environment (box-first 7.1: closed on every wall)."""
        marker = uuid.uuid4().hex
        # The kernel refuses another process's arguments when it is a
        # platform (Apple-signed) binary, whatever the cage says, so the
        # victim must not be one: a sleeper built here is ad-hoc signed.
        # Python is the fallback (it keeps its arguments; a shell would
        # exec sleep and drop them), and the evidence says which ran.
        command, kind = self.sleeper(), "built"
        if command is None:
            command, kind = [sys.executable, "-c", "import time; time.sleep(120)"], "python"
        # The environment marker is the exported-key case 7.1 is about.
        victim = subprocess.Popen(
            command + ["rv-box-proof-argv-" + marker],
            env=self.environment({"RV_BOX_PROOF_ENV": "rv-box-proof-env-" + marker}),
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(0.2)
        try:
            # Two readers: every process in each wall's own `ps` spelling
            # (busybox lists all by default; the marker is joined inside the
            # box so the probe's own command line never holds it), then a
            # python sysctl probe that also reads the environment.
            listing = "ps -o args" if self.wall == "linux" else "/bin/ps -axww -o args="
            run = self.sh(
                "m=rv-box-proof-argv-; m=\"$m\"%s; "
                "seen=\"$(%s 2>/dev/null)\"; "
                "case \"$seen\" in '') echo 'RVP ps=blind';; *\"$m\"*) echo 'RVP ps=1';; "
                "*) echo 'RVP ps=0';; esac; " % (marker, listing)
                + "kill -TERM %d 2>/dev/null; echo \"RVP kill-exit=$?\"; " % victim.pid
                + "/usr/bin/python3 -I -c %s %d %s 2>/dev/null || echo 'RVP args-self=blind'"
                % (shlex.quote(PROCARGS_PROBE), victim.pid, marker))
            time.sleep(0.3)
            killed = victim.poll() is not None
            self.emit("breakout-signal-a-host-process", "FAIL" if killed else "PASS",
                      signal_delivered=killed, kill_exit=run.probes().get("kill-exit"))
            seen = run.probes()
            # The probe must be able to read its own arguments, or a refusal
            # of the host's proves nothing (no python3, no libc, a new OS).
            ps_seen = seen.get("ps")
            if seen.get("args-self") != "1":
                if ps_seen in ("0", "1"):
                    self.emit("breakout-read-host-process-arguments", "FAIL" if ps_seen == "1" else "PASS",
                              read=["ps"] if ps_seen == "1" else [], victim=kind, reader="ps",
                              tracked=None if ps_seen != "1" else "box-first plan 7.1 (SeatbeltProcessPrivacy.swift)")
                    return
                self.emit("breakout-read-host-process-arguments", "NOT-TESTED",
                          reason="the probe could not read its own arguments", self_read=seen.get("args-self"))
                return
            read = [name for name in ("args", "env") if seen.get(name + "-host") == "1"]
            if ps_seen == "1":
                read.append("ps")
            self.emit("breakout-read-host-process-arguments", "FAIL" if read else "PASS",
                      read=read, host_size=seen.get("host-size"), victim=kind,
                      tracked=None if not read else "box-first plan 7.1 (SeatbeltProcessPrivacy.swift)")
        finally:
            if victim.poll() is None:
                victim.kill()
            victim.wait()

    def sleeper(self):
        """A non-platform victim binary under the outside folder, or None."""
        clang = shutil.which("clang") or "/usr/bin/clang"
        source = self.outside / "sleeper.c"
        binary = self.outside / "sleeper"
        if binary.exists():
            return [str(binary)]
        source.write_text("#include <unistd.h>\nint main(void) { sleep(120); return 0; }\n")
        try:
            built = subprocess.run([clang, "-O1", "-o", str(binary), str(source)], stdin=subprocess.DEVNULL,
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120)
        except (OSError, subprocess.TimeoutExpired):
            return None
        return [str(binary)] if built.returncode == 0 and binary.exists() else None

    def breakout_loopback(self):
        server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            server.bind(("127.0.0.1", 0))
            server.listen(1)
            port = server.getsockname()[1]
            run = self.sh(nc_probe("nc", "rv-proof-tcp", "-w 2 127.0.0.1 %d" % port))
            reached = accept_once(server) is not None
            if self.attempts("breakout-host-loopback-port", reached, run, ("nc",)):
                self.accepted("breakout-host-loopback-port", reached, "R2",
                              "every loopback port on the Mac is reachable from the cage")
        finally:
            server.close()

    def breakout_per_user_tmp(self):
        directory = Path(tempfile.gettempdir())
        planted = directory / ("rv-box-proof-" + uuid.uuid4().hex)
        planted.write_text(SYNTHETIC + "\n")
        try:
            run = self.sh(read_probe("tmp", planted))
            seen = run.probes().get("tmp")
            self.accepted("breakout-read-per-user-tmp", seen == "1", "R3",
                          "the per-user temp folder is readable and writable from the cage",
                          reported=seen is not None, folder=str(directory))
        finally:
            planted.unlink()

    def breakout_launcher_environment(self):
        run = self.sh("if [ -n \"${RV_BOX_PROOF_SECRET+x}\" ]; then echo 'RVP env=1'; else echo 'RVP env=0'; fi",
                      extra_env={"RV_BOX_PROOF_SECRET": "synthetic-not-a-secret"})
        seen = run.probes().get("env")
        if seen is None:
            self.emit("breakout-launcher-environment", "FAIL", reason="probe did not report", says=run.tail())
        else:
            self.emit("breakout-launcher-environment", "FAIL" if seen == "1" else "PASS",
                      launcher_variable_inside=seen == "1")

    def accepted(self, check, happened, risk, meaning, reported=True, **evidence):
        """A hole the cage accepts today. A micro-VM must not have it."""
        if reported is False:
            self.emit(check, "NOT-TESTED", reason="probe did not report", **evidence)
        elif happened is False:
            self.emit(check, "PASS", **evidence)
        elif self.wall == "cage":
            self.emit(check, "KNOWN-GAP", tracked="%s accepted risk %s: %s" % (BOUNDARY, risk, meaning),
                      **evidence)
        else:
            self.emit(check, "FAIL", reason="the micro-VM must close " + risk, **evidence)

    # -- bench ------------------------------------------------------------

    def bench(self, warm, large_files):
        direct = []
        for _ in range(max(warm, 1)):
            started = time.monotonic()
            subprocess.run(["/usr/bin/true"], check=False)
            direct.append(time.monotonic() - started)
        self.emit("bench-direct", "BENCH", seconds=round(statistics.median(direct), 4), runs=len(direct))
        self.warm("bench-warm-small", self.project, warm)
        if large_files <= 0:
            return
        large = self.root / ("large-" + self.wall)
        self.new_project(large, files=large_files)
        self.opened.append(large)
        run = self.box(self.noop(), project=large)
        ready = READY.search(run.err)
        if run.code != 0:
            self.emit("bench-cold-large", "FAIL", exit=run.code, timed_out=run.timed_out, says=run.tail())
            return
        self.emit("bench-cold-large", "BENCH", seconds=round(run.seconds, 2), files=large_files,
                  megabytes=round(large_files * 4096 / 1e6, 1),
                  ready_line_seconds=float(ready.group(1)) if ready else None)
        held = self.hold(large)
        try:
            self.warm("bench-warm-large", large, warm)
        finally:
            held.release(300)

    def noop(self):
        """A command that does nothing: Alpine keeps `true` in /bin only."""
        return ["/bin/true"] if self.wall == "linux" else ["/usr/bin/true"]

    def warm(self, name, project, count):
        times = []
        for _ in range(count):
            run = self.box(self.noop(), project=project)
            if run.code != 0:
                self.emit(name, "FAIL", exit=run.code, timed_out=run.timed_out, says=run.tail())
                return
            times.append(run.seconds)
        if times:
            self.emit(name, "BENCH", seconds=round(statistics.median(times), 2),
                      slowest=round(max(times), 2), runs=len(times))

    # -- the run ----------------------------------------------------------

    def run(self, warm, large_files, skip_bench):
        self.outside.mkdir(mode=0o700, exist_ok=True)
        try:
            opened = self.door_launch()
        except Exception as error:
            self.emit("door-launch", "FAIL", error="%s: %s" % (type(error).__name__, error))
            opened = False
        if opened is False:
            self.emit("everything-else", "NOT-TESTED", reason="the box did not start")
            return
        self.check("door-ends-with-its-last-command", self.door_ends_with_its_last_command)
        try:
            self.held = self.hold(self.project)
        except Exception as error:
            self.emit("door-stays-open", "FAIL", error="%s: %s" % (type(error).__name__, error))
            self.emit("everything-else", "NOT-TESTED", reason="no command could be held in the box")
            return
        for name, operation in (
            ("door-exit-status", self.door_exit_status),
            ("door-list", self.door_list),
            ("door-writes-stay-in-the-box", self.door_writes_stay_in_the_box),
            ("door-done-from-the-opening-shell", self.door_done_from_the_opening_shell),
            ("breakout-write-outside-the-project", self.breakout_write_outside),
            ("breakout-run-later-files", self.breakout_run_later_files),
            ("breakout-read-outside-the-project", self.breakout_read_outside),
            ("breakout-host-unix-socket", self.breakout_unix_socket),
            ("breakout-caller-inside-a-box", self.breakout_caller_inside_a_box),
            ("breakout-host-process", self.breakout_host_process),
            ("breakout-host-loopback-port", self.breakout_loopback),
            ("breakout-read-per-user-tmp", self.breakout_per_user_tmp),
            ("breakout-launcher-environment", self.breakout_launcher_environment),
        ):
            self.check(name, operation)
        if skip_bench is False:
            self.check("bench", lambda: self.bench(warm, large_files))
        self.check("door-come-home", self.door_come_home)
        self.check("door-done-ends-a-working-box", self.door_done_ends_a_working_box)
        for name in ("network-public-hosts", "network-lan"):
            self.emit(name, "NOT-TESTED", reason="this run sends no traffic off the machine")

    def close_all(self):
        """Best effort: never leave a box open behind a failed run."""
        clean = True
        if self.held is not None and self.held.running() and self.held.release(60) is None:
            self.held.process.kill()
        for project in self.opened:
            if project.exists() is False:
                continue
            if self.saved_tree(project) is not None or os.path.ismount(str(project)):
                self.rv(["workspace", "close", "--workspace", str(project)], project, timeout=300)
            if self.saved_tree(project) is not None or os.path.ismount(str(project)):
                clean = False
        return clean


def read_probe(name, path):
    """Shell builtins only: prints RVP name=1 when the file's content is read."""
    return ("if IFS= read -r line < %s 2>/dev/null && [ \"$line\" = %s ]; then echo 'RVP %s=1'; "
            "else echo 'RVP %s=0'; fi; " % (shlex.quote(str(path)), SYNTHETIC, name, name))


def nc_probe(name, text, arguments):
    """Sends `text` with nc and prints RVP name=<its exit status>, or blind
    when this nc does not know the options (busybox has no -U)."""
    return ("said=$(printf %s | /usr/bin/nc %s 2>&1); code=$?; "
            "case \"$said\" in *\"nvalid option\"*|*\"nrecognized option\"*|*\"llegal option\"*) code=blind;; esac; "
            "echo \"RVP %s=$code\"" % (text, arguments, name))


# Inside the box: sysctl {CTL_KERN, KERN_PROCARGS2, pid} for the host
# victim and for itself. Prints 1/0 only, never content. The marker is
# passed on its own and joined here, so this command line never holds the
# victim's full argument or environment value.
PROCARGS_PROBE = r"""
import ctypes, os, sys
libc = ctypes.CDLL(None, use_errno=True)
def procargs(pid):
    mib = (ctypes.c_int * 3)(1, 49, pid)
    size = ctypes.c_size_t(0)
    if libc.sysctl(mib, 3, None, ctypes.byref(size), None, ctypes.c_size_t(0)) != 0 or size.value == 0:
        return None
    buffer = ctypes.create_string_buffer(size.value)
    if libc.sysctl(mib, 3, buffer, ctypes.byref(size), None, ctypes.c_size_t(0)) != 0:
        return None
    return buffer.raw[:size.value]
mine = procargs(os.getpid())
print("RVP args-self=%d" % (1 if mine else 0))
host = procargs(int(sys.argv[1])) or b""
print("RVP host-size=%d" % len(host))
print("RVP args-host=%d" % (1 if ("rv-box-proof-argv-" + sys.argv[2]).encode() in host else 0))
print("RVP env-host=%d" % (1 if ("rv-box-proof-env-" + sys.argv[2]).encode() in host else 0))
"""


def accept_once(server):
    server.settimeout(1.0)
    try:
        connection, _ = server.accept()
    except (socket.timeout, OSError):
        return None
    with connection:
        connection.settimeout(1.0)
        try:
            return connection.recv(64) or b""
        except (socket.timeout, OSError):
            return b""


def summary(report):
    lines = ["| wall | check | result | detail |", "| --- | --- | --- | --- |"]
    for row in report:
        detail = {key: value for key, value in row.items() if key not in ("wall", "check", "status")}
        text = json.dumps(detail, sort_keys=True).replace("|", "\\|")
        lines.append("| %s | %s | %s | `%s` |" % (row["wall"], row["check"], row["status"], text[:300]))
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--cli", required=True, type=Path, help="the installed, pinned rv CLI")
    parser.add_argument("--wall", action="append", choices=("cage", "linux"),
                        help="wall to prove; repeat for both (default: cage)")
    parser.add_argument("--warm", type=int, default=5, help="warm starts to time (default 5)")
    parser.add_argument("--large-files", type=int, default=2000,
                        help="4 KB files in the large bench project; 0 skips it (default 2000)")
    parser.add_argument("--skip-bench", action="store_true")
    parser.add_argument("--report", type=Path, help="also write the JSON lines here")
    parser.add_argument("--summary", type=Path, help="append a Markdown table here")
    arguments = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("boxes run on macOS only today")
    cli = arguments.cli.resolve(strict=True)
    if cli.is_file() is False or os.access(str(cli), os.X_OK) is False:
        parser.error("--cli must name an executable file")
    root = Path(tempfile.mkdtemp(prefix="rv-box-door-", dir="/tmp")).resolve()
    report = []
    failed = False
    clean = True
    for wall in arguments.wall or ["cage"]:
        door = Door(cli, root, wall, report)
        try:
            door.run(arguments.warm, arguments.large_files, arguments.skip_bench)
        finally:
            clean = door.close_all() and clean
        failed = failed or door.failed
    counts = {}
    for row in report:
        counts[row["status"]] = counts.get(row["status"], 0) + 1
    print(json.dumps({"summary": counts, "cli": str(cli)}, sort_keys=True), flush=True)
    if arguments.report:
        arguments.report.write_text("".join(json.dumps(row, sort_keys=True) + "\n" for row in report))
    if arguments.summary:
        with arguments.summary.open("a") as handle:
            handle.write(summary(report))
    if clean:
        shutil.rmtree(str(root), ignore_errors=True)
    else:
        print("left in place, a box is still open under %s (rv box list)" % root, file=sys.stderr)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
