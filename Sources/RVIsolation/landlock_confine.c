/*
 * Landlock confinement for an MCP server (docs/security/mcp-linux-sandbox.md).
 * Compiled only into rv-isolation-exec, which includes this file after
 * landlock_apply.c and shares its syscall wrappers.
 *
 *   rv-isolation-exec --confine FLOOR [--read PATH]... [--write PATH]...
 *                     [--temp PATH]... [--device PATH]... [--terminal own]
 *                     [--tcp PORT]... [--listen loopback] [--signals connector]
 *                     [--box NONCE] [--vsock SOCKET --parent PID]
 *                     -- EXECUTABLE ARGV0 [ARG...]
 *
 * --device, --terminal, --listen, --signals and --box are the agent cage's (Sources/
 * RVIsolation/LinuxAgentCage.swift); an MCP server never gets them:
 *
 *   --device PATH     read, write and `ioctl` on the devices beneath PATH
 *                     (ABI 5 handles ioctl). The agent cage names
 *                     /dev/ptmx, so a build or test can make a new
 *                     terminal, and /dev/tty. A PATH that is gone or is a
 *                     link is skipped. Never /dev/pts: the user's other
 *                     terminals are there, and who opens one reads what is
 *                     typed in it. The connector opens the cage's own
 *                     (box_cage.c).
 *   --terminal own    the same for the terminal this was started on, by
 *                     its name in /dev/pts, when it is the controlling one.
 *   --listen loopback the cage may listen on loopback and connect to
 *                     what it listens on itself. Still no Landlock rule:
 *                     the connector binds, listens and connects for it
 *                     (proxy_connector.c). Needs --tcp, and may name
 *                     more ports of rv's than an MCP server, which has
 *                     at most its proxy's and its secrets gateway's.
 *   --signals connector  the connector judges every signal the cage
 *                     sends, as it always does below ABI 6, where
 *                     Landlock does not scope signals. Needs --listen
 *                     or --vsock.
 *                     For tests on newer kernels.
 *   --box NONCE       the program is a box's, and rv watches this
 *                     process through descriptor 3: it writes NONCE there
 *                     once the cage is in force, ends every process of
 *                     the cage when the program ends or rv says so, and
 *                     writes NONCE again when none is left
 *                     (proxy_connector.c). Needs --listen. No core dump:
 *                     one could hold what the box may not keep.
 *
 * --vsock and --parent are the Linux box's (Sources/RVFirecracker/
 * FirecrackerLimits.swift), always together and never with --tcp:
 *
 *   --vsock SOCKET    the program is Firecracker, and SOCKET the Unix
 *                     socket of its VM's vsock device. It may make Unix
 *                     stream sockets and no other kind. The connector
 *                     binds one to SOCKET, and connects them to
 *                     SOCKET_<port> while PID listens there; every other
 *                     bind and connect is refused, on every kernel. So
 *                     SOCKET's folder is no --write path. Signals are
 *                     judged as in the agent cage below ABI 6. It may
 *                     start threads and no process. No core dump: this
 *                     process holds the VM's memory.
 *   --parent PID      the pid that starts this. The program ends when
 *                     the thread that started it does (PR_SET_PDEATHSIG),
 *                     and never starts when PID is not the parent.
 *
 * In this process, before exec: NO_NEW_PRIVS, then one ruleset that
 * handles every file, network and scope right this file knows (through
 * ABI 10) that the running kernel has:
 *
 *   files     nothing is readable but each --read path (read, list,
 *             execute) and nothing is writable but each --write and
 *             --temp path (everything, beneath it)
 *   TCP       no bind and no connect (ABI 4). With --tcp PORT the
 *             cage's connections to that port on loopback are made for
 *             it, from outside, by the connector (proxy_connector.c)
 *   devices   no ioctl on a device the server opens (ABI 5)
 *   scopes    no abstract Unix socket and no signal outside this domain
 *             (ABI 6)
 *   sockets   no connect to a pathname Unix socket outside a --write
 *             path; a --temp path (/tmp, /dev, the caches) does not
 *             carry it (ABI 9)
 *   UDP       no bind and no send (ABI 10)
 *
 * The caller then installs the socket filter (socket_filter.c), which
 * closes the ways onto the network that these rules do not cover.
 *
 * The ABI is asked of the kernel (LANDLOCK_CREATE_RULESET_VERSION), never
 * inferred from its version. FLOOR is the lowest ABI the caller accepts:
 * below it, or below 4, nothing is applied and nothing runs. Any failure
 * exits 125 with one line on stderr and does not exec. A --read path that
 * is gone, or has become a symlink, since the caller listed it is skipped:
 * that only withholds access.
 */
#ifdef __linux__

#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <termios.h>

#ifndef LANDLOCK_ACCESS_FS_IOCTL_DEV
#define LANDLOCK_ACCESS_FS_IOCTL_DEV (1ULL << 15)
#endif
#ifndef LANDLOCK_ACCESS_FS_RESOLVE_UNIX
#define LANDLOCK_ACCESS_FS_RESOLVE_UNIX (1ULL << 16)
#endif
#ifndef LANDLOCK_ACCESS_NET_BIND_TCP
#define LANDLOCK_ACCESS_NET_BIND_TCP (1ULL << 0)
#define LANDLOCK_ACCESS_NET_CONNECT_TCP (1ULL << 1)
#endif
#ifndef LANDLOCK_ACCESS_NET_BIND_UDP
#define LANDLOCK_ACCESS_NET_BIND_UDP (1ULL << 2)
#define LANDLOCK_ACCESS_NET_CONNECT_SEND_UDP (1ULL << 3)
#endif
#ifndef LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET
#define LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET (1ULL << 0)
#define LANDLOCK_SCOPE_SIGNAL (1ULL << 1)
#endif

#define RV_CONFINE_MINIMUM_ABI 4
#define RV_CONFINE_NONCE_MAX 64

/* The first three fields of struct landlock_ruleset_attr, by value: the
 * build host's header may be older than the kernel this runs on. */
struct rv_ruleset_attr {
    uint64_t handled_access_fs;
    uint64_t handled_access_net;
    uint64_t scoped;
};

/* Rights a rule on a file (not a directory) may carry. */
#define RV_FS_FILE_RIGHTS                                          \
    (LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_WRITE_FILE     \
        | LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_TRUNCATE \
        | LANDLOCK_ACCESS_FS_IOCTL_DEV)

/* Handled, so denied, and granted on no path: device nodes sit in /dev,
 * which every server may write, and `ioctl` on one (a terminal's
 * TIOCSTI) is not a file write. Descriptors the server inherits are not
 * affected. */
#define RV_FS_NEVER_GRANTED LANDLOCK_ACCESS_FS_IOCTL_DEV

/* What a --device rule grants, before masking with what the kernel
 * handles. No MAKE_* or REMOVE_*: a device directory is not a place to
 * create files. */
#define RV_FS_DEVICE_RIGHTS                                                                      \
    (LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_WRITE_FILE | LANDLOCK_ACCESS_FS_READ_DIR \
        | LANDLOCK_ACCESS_FS_IOCTL_DEV)

#define RV_FS_READ_RIGHTS \
    (LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_READ_DIR)

/* Whose confinement this is, for the lines it prints. */
static const char *rv_confine_subject = "rv mcp: the server was not started";

/* From the request's options, before anything can fail. */
static void rv_confine_name_subject(int argc, char **argv) {
    int index;
    for (index = 3; index + 1 < argc && strcmp(argv[index], "--") != 0; index += 2) {
        if (strcmp(argv[index], "--vsock") == 0) {
            rv_confine_subject = "rv box: the VM was not started";
        } else if (strcmp(argv[index], "--box") == 0) {
            rv_confine_subject = "rv box: the agent was not started";
            return;
        } else if (strcmp(argv[index], "--listen") == 0) {
            rv_confine_subject = "rv: the agent was not started";
        }
    }
}

static int rv_confine_fail(const char *what, const char *detail) {
    dprintf(STDERR_FILENO, "%s: %s%s%s\n", rv_confine_subject, what,
        detail != NULL ? ": " : "", detail != NULL ? detail : "");
    return -1;
}

/* Decimal digits only, at most `limit`. */
static int rv_confine_number(const char *text, unsigned long limit, unsigned long *value) {
    unsigned long parsed = 0;
    const char *digit = text;
    if (*digit == '\0') {
        return -1;
    }
    for (; *digit != '\0'; digit++) {
        if (*digit < '0' || *digit > '9') {
            return -1;
        }
        parsed = parsed * 10 + (unsigned long)(*digit - '0');
        if (parsed > limit) {
            return -1;
        }
    }
    *value = parsed;
    return 0;
}

static uint64_t rv_confine_handled_fs(int abi) {
    uint64_t handled = RV_LANDLOCK_HANDLED_FS | LANDLOCK_ACCESS_FS_EXECUTE;
    if (abi >= 5) {
        handled |= LANDLOCK_ACCESS_FS_IOCTL_DEV;
    }
    if (abi >= 9) {
        handled |= LANDLOCK_ACCESS_FS_RESOLVE_UNIX;
    }
    return handled;
}

static uint64_t rv_confine_handled_net(int abi) {
    uint64_t handled = LANDLOCK_ACCESS_NET_BIND_TCP | LANDLOCK_ACCESS_NET_CONNECT_TCP;
    if (abi >= 10) {
        handled |= LANDLOCK_ACCESS_NET_BIND_UDP | LANDLOCK_ACCESS_NET_CONNECT_SEND_UDP;
    }
    return handled;
}

/* 0: rule added. 1: path skipped (allowed only for a --read path).
 * -1: failed. Every component is resolved without following a symlink. */
static int rv_confine_allow_path(int ruleset_fd, const char *path, uint64_t access, int may_skip) {
    struct open_how how;
    struct landlock_path_beneath_attr beneath;
    struct stat info;
    int fd;

    if (path[0] != '/') {
        return rv_confine_fail("a confined path is not absolute", path);
    }
    memset(&how, 0, sizeof(how));
    how.flags = O_PATH | O_CLOEXEC;
    how.resolve = RESOLVE_NO_SYMLINKS | RESOLVE_NO_MAGICLINKS;
    fd = (int)syscall(SYS_openat2, AT_FDCWD, path, &how, sizeof(how));
    if (fd < 0) {
        if (may_skip && (errno == ENOENT || errno == ELOOP || errno == ENOTDIR)) {
            return 1;
        }
        return rv_confine_fail(strerror(errno), path);
    }
    if (fstat(fd, &info) != 0) {
        close(fd);
        return rv_confine_fail(strerror(errno), path);
    }
    if (!S_ISDIR(info.st_mode)) {
        access &= RV_FS_FILE_RIGHTS;
    }
    memset(&beneath, 0, sizeof(beneath));
    beneath.allowed_access = access;
    beneath.parent_fd = fd;
    if (rv_sys_landlock_add_rule(ruleset_fd, LANDLOCK_RULE_PATH_BENEATH, &beneath, 0) != 0) {
        close(fd);
        return rv_confine_fail(strerror(errno), path);
    }
    close(fd);
    return 0;
}

/* A rule for the controlling terminal, when this was started on it: the
 * terminal itself, not whatever has its name later. A terminal the kernel
 * takes no rule for has none, and programs use it as they were given it. */
static void rv_confine_allow_terminal(int ruleset_fd, uint64_t access) {
    struct landlock_path_beneath_attr beneath;
    pid_t session;
    int number;

    for (number = 0; number <= 2; number++) {
        if (ioctl(number, TIOCGSID, &session) == 0 && session == getsid(0)) {
            memset(&beneath, 0, sizeof(beneath));
            beneath.allowed_access = access & RV_FS_FILE_RIGHTS;
            beneath.parent_fd = number;
            (void)rv_sys_landlock_add_rule(ruleset_fd, LANDLOCK_RULE_PATH_BENEATH, &beneath, 0);
            return;
        }
    }
}

/* Returns the index of EXECUTABLE in argv, or -1 after printing why not.
 * argv[1] is "--confine". On success `*kernel_abi` is the Landlock ABI
 * applied and `*tcp_ports` how many --tcp ports there are. */
int rv_landlock_confine(int argc, char **argv, int *kernel_abi, int *tcp_ports) {
    unsigned short ports[RV_CONFINE_PORTS];
    struct rv_ruleset_attr attr;
    unsigned long floor;
    unsigned long port;
    uint64_t handled_fs;
    int ruleset_fd;
    int restricted;
    int abi;
    int index;
    int chosen;

    if (argc < 3 || rv_confine_number(argv[2], 1000, &floor) != 0 || floor < RV_CONFINE_MINIMUM_ABI) {
        rv_confine_fail("the confinement request is malformed", NULL);
        return -1;
    }
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) {
        rv_confine_fail("NO_NEW_PRIVS could not be set", strerror(errno));
        return -1;
    }
    abi = rv_sys_landlock_create_ruleset(NULL, 0, LANDLOCK_CREATE_RULESET_VERSION);
    if (abi < 0) {
        rv_confine_fail("this kernel has no Landlock", strerror(errno));
        return -1;
    }
    if ((unsigned long)abi < floor) {
        dprintf(STDERR_FILENO, "%s: this kernel's Landlock is ABI %d and its sandbox needs ABI %lu\n",
            rv_confine_subject, abi, floor);
        return -1;
    }

    handled_fs = rv_confine_handled_fs(abi);
    memset(&attr, 0, sizeof(attr));
    attr.handled_access_fs = handled_fs;
    attr.handled_access_net = rv_confine_handled_net(abi);
    if (abi >= 6) {
        attr.scoped = LANDLOCK_SCOPE_ABSTRACT_UNIX_SOCKET | LANDLOCK_SCOPE_SIGNAL;
    }
    /* A kernel before ABI 6 rejects a size that includes `scoped`. */
    ruleset_fd = rv_sys_landlock_create_ruleset(
        (const struct landlock_ruleset_attr *)&attr,
        abi >= 6 ? sizeof(attr) : sizeof(attr) - sizeof(attr.scoped), 0);
    if (ruleset_fd < 0) {
        rv_confine_fail("the Landlock ruleset could not be created", strerror(errno));
        return -1;
    }

    for (index = 3; index < argc; index += 2) {
        if (strcmp(argv[index], "--") == 0) {
            break;
        }
        if (index + 1 >= argc) {
            close(ruleset_fd);
            rv_confine_fail("the confinement request is malformed", NULL);
            return -1;
        }
        if (strcmp(argv[index], "--read") == 0) {
            if (rv_confine_allow_path(ruleset_fd, argv[index + 1], RV_FS_READ_RIGHTS, 1) < 0) {
                close(ruleset_fd);
                return -1;
            }
        } else if (strcmp(argv[index], "--write") == 0) {
            if (rv_confine_allow_path(ruleset_fd, argv[index + 1], handled_fs & ~RV_FS_NEVER_GRANTED, 0) != 0) {
                close(ruleset_fd);
                return -1;
            }
        } else if (strcmp(argv[index], "--temp") == 0) {
            if (rv_confine_allow_path(ruleset_fd, argv[index + 1],
                    handled_fs & ~(RV_FS_NEVER_GRANTED | LANDLOCK_ACCESS_FS_RESOLVE_UNIX), 0) != 0) {
                close(ruleset_fd);
                return -1;
            }
        } else if (strcmp(argv[index], "--device") == 0) {
            /* Skipped when gone or a link, as a --read path is: where
             * /dev/ptmx is a link to pts/ptmx, that is named too. */
            if (rv_confine_allow_path(ruleset_fd, argv[index + 1], RV_FS_DEVICE_RIGHTS & handled_fs, 1) < 0) {
                close(ruleset_fd);
                return -1;
            }
        } else if (strcmp(argv[index], "--terminal") == 0) {
            if (strcmp(argv[index + 1], "own") != 0) {
                close(ruleset_fd);
                rv_confine_fail("the confined terminal is not the caller's own", argv[index + 1]);
                return -1;
            }
            rv_confine_allow_terminal(ruleset_fd, RV_FS_DEVICE_RIGHTS & handled_fs);
        } else if (strcmp(argv[index], "--signals") == 0) {
            /* Read by rv_landlock_confine_signals. */
            if (strcmp(argv[index + 1], "connector") != 0) {
                close(ruleset_fd);
                rv_confine_fail("the confined signals are not mediated by the connector", argv[index + 1]);
                return -1;
            }
        } else if (strcmp(argv[index], "--listen") == 0) {
            /* No Landlock rule either; read by rv_landlock_confine_listens. */
            if (strcmp(argv[index + 1], "loopback") != 0) {
                close(ruleset_fd);
                rv_confine_fail("the confined listener is not loopback", argv[index + 1]);
                return -1;
            }
        } else if (strcmp(argv[index], "--vsock") == 0 || strcmp(argv[index], "--parent") == 0
            || strcmp(argv[index], "--box") == 0) {
            /* No Landlock rule; read by rv_landlock_confine_vsock and
             * rv_landlock_confine_box. */
        } else if (strcmp(argv[index], "--tcp") == 0) {
            /* No Landlock rule: a port rule would allow the port on every
             * host. The connector makes these connections (proxy_connector.c). */
            if (rv_confine_number(argv[index + 1], 65535, &port) != 0 || port == 0) {
                close(ruleset_fd);
                rv_confine_fail("the confined port is not a TCP port", argv[index + 1]);
                return -1;
            }
        } else {
            close(ruleset_fd);
            rv_confine_fail("the confinement request is malformed", argv[index]);
            return -1;
        }
    }
    /* "--", an absolute executable, and its argv[0]. */
    if (index + 2 >= argc || argv[index + 1][0] != '/') {
        close(ruleset_fd);
        rv_confine_fail("the confinement request is malformed", NULL);
        return -1;
    }

    chosen = rv_landlock_confine_ports(argc, argv, ports);
    if (chosen < 0) {
        close(ruleset_fd);
        rv_confine_fail("the confined ports are too many, or one is named twice", NULL);
        return -1;
    }

    restricted = rv_sys_landlock_restrict_self(ruleset_fd, 0);
    close(ruleset_fd);
    if (restricted != 0) {
        rv_confine_fail("the Landlock ruleset could not be enforced", strerror(errno));
        return -1;
    }
    *kernel_abi = abi;
    *tcp_ports = chosen;
    return index + 1;
}

/* The request's --tcp ports, read before anything is applied: how many
 * are now in `ports` (room for RV_CONFINE_PORTS), 0 for none, or -1 when
 * the request is not one rv_landlock_confine would take (which then says
 * why). More than RV_CONFINE_SERVER_PORTS is the agent cage's alone
 * (--listen loopback). */
int rv_landlock_confine_ports(int argc, char **argv, unsigned short *ports) {
    unsigned long port;
    int index;
    int known;
    int found = 0;
    int listens = 0;

    for (index = 3; index + 1 < argc && strcmp(argv[index], "--") != 0; index += 2) {
        if (strcmp(argv[index], "--listen") == 0) {
            listens = 1;
        }
        if (strcmp(argv[index], "--tcp") != 0) {
            continue;
        }
        if (found == RV_CONFINE_PORTS || rv_confine_number(argv[index + 1], 65535, &port) != 0 || port == 0) {
            return -1;
        }
        for (known = 0; known < found; known++) {
            if (ports[known] == port) {
                return -1;
            }
        }
        ports[found++] = (unsigned short)port;
    }
    if (index >= argc || strcmp(argv[index], "--") != 0 || (found > RV_CONFINE_SERVER_PORTS && !listens)) {
        return -1;
    }
    return found;
}

/* Whether the request asks for loopback listening (--listen loopback):
 * 1 or 0, or -1 when it asks without a --tcp port, which carries the
 * connector that does the listening, or the request is malformed. */
int rv_landlock_confine_listens(int argc, char **argv) {
    unsigned short ports[RV_CONFINE_PORTS];
    int index;
    int listens = 0;

    for (index = 3; index + 1 < argc && strcmp(argv[index], "--") != 0; index += 2) {
        if (strcmp(argv[index], "--listen") == 0) {
            if (listens != 0 || strcmp(argv[index + 1], "loopback") != 0) {
                return -1;
            }
            listens = 1;
        }
    }
    if (listens && rv_landlock_confine_ports(argc, argv, ports) <= 0) {
        return -1;
    }
    return listens;
}

/* Whether the request asks the connector to judge signals on every
 * kernel (--signals connector): 1 or 0, or -1 when it asks without
 * --listen loopback or --vsock. */
int rv_landlock_confine_signals(int argc, char **argv) {
    const char *socket;
    int parent;
    int index;
    int asked = 0;

    for (index = 3; index + 1 < argc && strcmp(argv[index], "--") != 0; index += 2) {
        if (strcmp(argv[index], "--signals") == 0) {
            asked = 1;
        }
    }
    if (asked && rv_landlock_confine_listens(argc, argv) != 1
        && rv_landlock_confine_vsock(argc, argv, &socket, &parent) != 1) {
        return -1;
    }
    return asked;
}

/* The nonce of the box the request is for (--box NONCE): 1 with it in
 * `*nonce`, 0 when it is for none, or -1 when it is asked for twice or
 * without --listen loopback, or NONCE is not 1 to 64 letters and digits. */
int rv_landlock_confine_box(int argc, char **argv, const char **nonce) {
    const char *found = NULL;
    size_t length;
    int index;

    *nonce = NULL;
    for (index = 3; index + 1 < argc && strcmp(argv[index], "--") != 0; index += 2) {
        if (strcmp(argv[index], "--box") != 0) {
            continue;
        }
        length = strlen(argv[index + 1]);
        if (found != NULL || length == 0 || length > RV_CONFINE_NONCE_MAX
            || strspn(argv[index + 1], "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz") != length) {
            return -1;
        }
        found = argv[index + 1];
    }
    if (found == NULL) {
        return 0;
    }
    if (rv_landlock_confine_listens(argc, argv) != 1) {
        return -1;
    }
    *nonce = found;
    return 1;
}

/* Room for "_", a 32-bit port and the NUL after SOCKET. */
#define RV_VSOCK_SOCKET_MAX (sizeof(((struct sockaddr_un *)0)->sun_path) - 12)

/* The VM's vsock socket (--vsock SOCKET --parent PID): 1 with both read,
 * 0 when the request has neither, or -1 when it has one without the
 * other, one twice, a port too, or a SOCKET that is no absolute path
 * with room for a port. */
int rv_landlock_confine_vsock(int argc, char **argv, const char **socket, int *parent) {
    unsigned long pid = 0;
    int index;

    *socket = NULL;
    *parent = 0;
    for (index = 3; index + 1 < argc && strcmp(argv[index], "--") != 0; index += 2) {
        const char *value = argv[index + 1];
        if (strcmp(argv[index], "--vsock") == 0) {
            if (*socket != NULL || value[0] != '/' || strlen(value) > RV_VSOCK_SOCKET_MAX) {
                return -1;
            }
            *socket = value;
        } else if (strcmp(argv[index], "--parent") == 0) {
            if (pid != 0 || rv_confine_number(value, INT_MAX, &pid) != 0 || pid == 0) {
                return -1;
            }
        } else if (strcmp(argv[index], "--tcp") == 0 || strcmp(argv[index], "--listen") == 0) {
            *parent = -1;
        }
    }
    if (*socket == NULL && pid == 0) {
        return 0;
    }
    if (*socket == NULL || pid == 0 || *parent != 0) {
        return -1;
    }
    *parent = (int)pid;
    return 1;
}

/* The running kernel's Landlock ABI; 0 when it has none. */
int rv_landlock_abi(void) {
    int abi = rv_sys_landlock_create_ruleset(NULL, 0, LANDLOCK_CREATE_RULESET_VERSION);
    return abi < 0 ? 0 : abi;
}

#else

int rv_landlock_confine(int argc, char **argv, int *kernel_abi, int *tcp_ports) {
    (void)argc;
    (void)argv;
    (void)kernel_abi;
    (void)tcp_ports;
    return -1;
}

int rv_landlock_confine_ports(int argc, char **argv, unsigned short *ports) {
    (void)argc;
    (void)argv;
    (void)ports;
    return -1;
}

int rv_landlock_confine_box(int argc, char **argv, const char **nonce) {
    (void)argc;
    (void)argv;
    (void)nonce;
    return -1;
}

int rv_landlock_confine_listens(int argc, char **argv) {
    (void)argc;
    (void)argv;
    return -1;
}

int rv_landlock_confine_signals(int argc, char **argv) {
    (void)argc;
    (void)argv;
    return -1;
}

int rv_landlock_confine_vsock(int argc, char **argv, const char **socket, int *parent) {
    (void)argc;
    (void)argv;
    (void)socket;
    (void)parent;
    return -1;
}

int rv_landlock_abi(void) {
    return 0;
}

#endif
