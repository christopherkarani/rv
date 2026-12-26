# The lighter box on Linux

A Linux box is a VM ([linux-firecracker.md](linux-firecracker.md)). Many Linux
machines can't run one: most cloud servers and containers have no KVM. There
rv offers a lighter box. The agent is a program of this machine, held by the
kernel's own access rules instead of by a second kernel.

It is the weaker wall, so nobody gets it without asking for it. **No released
rv has it yet**: see [the switch](linux-firecracker.md#the-switch).

## How it is asked for

Where the VM can't run, `rv box` and the agents (`rv claude`, `rv codex`, ...)
say why, say what the lighter box is, and ask `Start the lighter box this
time? [y/N]`. Only `y` or `yes` starts it.

- **The answer is never remembered.** The next start asks again. There is no
  setting for it.
- **Without a terminal nothing starts.** rv exits with 1 and names the command
  that would: the same one with `--lighter`.
- **`--lighter` is a yes in the command itself**: `rv box --lighter -- npm
  test`, `rv claude --lighter`. It takes the lighter box where the VM could
  run too.
- **Root gets no lighter box.** The agent would be root as well, and could read
  what only root may. On a server where you are root, use another account.

`BoxLighter` holds the words and the question, `LinuxWallChoice` decides what
the machine can run, and a workspace host starts one only when the launch
names it (`agentCage`). A host never falls back to it.

## What holds the agent

The project's private copy, the masked keys, the proxy, the stand-ins for keys
and the way the work comes home are the ones of every Linux box. Only the wall
differs. It is the agent cage of
[mcp-linux-sandbox.md](mcp-linux-sandbox.md#the-agent-cage-the-linux-box-without-kvm),
made by `rv-isolation-exec` from Landlock, two system call filters and a
connector outside the cage, before the agent's program starts:

| What | In the lighter box |
|---|---|
| Files it writes | its copy of the project, its own home for this run, and Claude's sign-in folder for Claude |
| Files it reads | those, the system's folders (`/usr`, `/etc`, `/opt`, ...), and the tools on your `PATH` |
| Your home | only the tools in it. Where a tool's folder also holds a secret (`~/.cargo/credentials.toml`), the rest is granted name by name |
| The project itself | neither read nor written: it works on the copy |
| Internet | public HTTPS through rv's proxy, nothing else |
| This machine's services | none. It reaches the servers it starts itself, on loopback |
| Other programs | it can't signal, trace, limit or open them, nor read their memory or environment |
| Terminals | its own, and those it makes. Never another of yours |
| Its own rights | no namespace, no setuid, no `bpf`, `io_uring`, `userfaultfd` or kernel keyring |

**Behind a platform's proxy.** Many cloud machines have no KVM and one way out:
a proxy the platform runs, named in `HTTPS_PROXY`. rv's proxy then asks that
one, and the box still sees only rv's
([runtime-boundary.md](runtime-boundary.md), "Outer proxy"). A platform that
opens TLS to add keys must have its certificate in the system's bundle; the
box reads that bundle, and rv keeps `NODE_EXTRA_CA_CERTS` and the like out of
it. A key the platform adds is added to the box's requests too.

**Each run has a home of its own**, `~/.config/rv/cage/<project>-<run>`, which
rv removes at the end. So an agent's settings and history from an earlier run
are not there, and `claude --resume` finds nothing. Claude's sign-in is, from
the folder all boxes share.

**The agent and the tools are yours**, as installed on this machine. rv's agent
image is for the VM.

## How it ends

A program can leave the group it was started in, so rv can't find every one by
itself. The helper that made the cage can: everything in it is its descendant.
At the end rv asks the helper, which lets the programs finish for two seconds,
kills the rest, and says that none is left. Only then does the work land. A
helper that was killed says nothing: rv then lands nothing, keeps the copy, and
prints where it is.

When rv, its host or the terminal goes away, the helper notices and ends the
box by itself.

## What it does not hold

- **It shares this machine's kernel.** A bug in the kernel that a program can
  use is a way out. In the VM the same bug opens only the VM.
- **It reads the system's folders.** `/etc/passwd`, the installed programs, and
  configuration there that every account may read.
- **It sees that other programs run**, with their command lines, from `/proc`.
  A secret in a command line is one it can read.
- **It can ask about any path it knows**: whether a file is there, how large it
  is and when it changed, but not what is in it.
- **On Linux 6.7 to 6.9 it can control devices it may open** (`ioctl`), which
  Landlock covers from Linux 6.10. rv says so before it asks.
- **No limit on memory or processors.** It can slow this machine down, and
  lower the priority of your other programs.

## What does not work in it

- **`/tmp` and `/dev/shm`** are not its to use. `$TMPDIR` is in its own home.
  Programs that insist on `/dev/shm`, such as Python's `multiprocessing` locks,
  fail.
- **System V shared memory, POSIX message queues and extended attributes** say
  that they are not supported. A PostgreSQL server needs `shared_memory_type`
  and `dynamic_shared_memory_type` set to `mmap`.
- **Programs that sandbox themselves** with namespaces (bubblewrap, Chrome's
  sandbox, rootless containers) can't, and need their own flag to go without.
- **The project is at another path**, the copy's. A tool that kept the old
  absolute path looks where it can't.
- **MCP servers that only this computer can run** are not bridged into it.
- **A second run in the same project** works in the same copy as the first, with
  no worktree of its own.
- **Output and errors share one terminal**, as in the VM.

## What is proved, and where

| Check | What it shows |
|---|---|
| `Scripts/lighter-box-proof.py` | the whole of it through `rv` itself: the question and every answer, a copy that lands, what the box can't reach beside what the same program reaches outside it, servers, a person's terminal, and six ways it ends |
| `Sources/rv-c/tests/agent_cage_test.sh` | the cage alone against this machine's kernel, one attempt at a time |
| `Scripts/linux-kernel-e2e.sh` | the cage on pinned kernels, Landlock ABI 4, 6 and 11 |
| `AgentCageLaunchTests`, `LinuxAgentCageTests`, `BoxLighterTests` | the choice, the words, the folders and the arguments |

`Scripts/lighter-box-e2e.sh` runs the first two on GitHub's x86-64 and arm64
machines (`.github/workflows/lighter-box-e2e.yml`).

Someone who did not write this wall has not reviewed it yet. That comes before
the switch.
