/*
 * Linux trampoline: apply first-slice Landlock in *this* process, then exec.
 * IsolationBackends.apply / run must never Landlock the caller — that is why
 * this helper exists (fork-from-Swift is unsafe).
 *
 * Argv lock: rv-isolation-exec --workspace RESOLVED -- INNER...
 * Core dumps are disabled before exec (soft and hard RLIMIT_CORE = 0):
 * a core file can hold injected secrets or gateway placeholders. This
 * mirrors rv-pty-claim on Darwin; the configurable caps stay Darwin-only
 * because Linux contained launch still refuses before exec.
 * Apply failure or bad argv exits 125 and does not exec.
 * Successful apply then failed execve exits 126 and does not claim
 * the inner ran.
 *
 * Second form, for `rv run` (no Landlock):
 *   rv-isolation-exec --stopped FLOOR PARENT -- EXECUTABLE ARGV0 [ARG...]
 * closes every descriptor from FLOOR up, stops itself with SIGSTOP and,
 * once continued, execs EXECUTABLE with the arguments after it. PARENT is
 * the pid of the rv that started it. glibc has
 * no spawn that starts a process stopped; this is that. rv binds its
 * placeholders to this process while it is stopped, and pid, process
 * group and start time survive exec, so what it bound is the command.
 * Bad argv or descriptors that cannot be closed exit 125 before the stop,
 * as does a parent that is not PARENT before or after it (rv is gone); a
 * failed execve says why on stderr and exits 126.
 *
 *   rv-isolation-exec --stopped FLOOR PARENT --terminal PATH -- EXECUTABLE ARGV0 [ARG...]
 * does the same in a session of its own whose controlling terminal, standard
 * input, output and error are the terminal at PATH, with its own process
 * group in the foreground. Nothing in that session would continue or end it
 * once rv is gone, so the kernel kills it while it is stopped.
 *
 * Third form, for an MCP server (Sources/RVIsolation/landlock_confine.c):
 *   rv-isolation-exec --confine FLOOR [--read PATH]... [--write PATH]...
 *                     [--temp PATH]... [--device PATH]... [--terminal own]
 *                     [--tcp PORT]... [--listen loopback] [--box NONCE]
 *                     [--vsock SOCKET --parent PID]
 *                     -- EXECUTABLE ARGV0 [ARG...]
 * closes inherited descriptors, sets NO_NEW_PRIVS, applies the Landlock
 * ruleset the request describes, installs the socket filter
 * (Sources/RVIsolation/socket_filter.c) and execs. Anything that fails
 * exits 125 with a line on stderr and does not exec. A request with a
 * port (--tcp) or a VM's socket (--vsock) does that in a child and stays as the child's connector
 * (Sources/RVIsolation/proxy_connector.c). A box's (--box) keeps
 * descriptors 3 to 5, which are rv's ends of its watch; the agent gets none.
 * It has a second filter, and its connector carries out more calls
 * (Sources/RVIsolation/box_cage.c).
 *
 *   rv-isolation-exec --landlock-abi
 * prints the kernel's Landlock ABI (0 when it has none), followed by
 * " no-socket-filter" on a kernel without seccomp filters, and exits 0.
 *
 * SwiftPM cannot compile C into the RVIsolation Swift target, so this
 * translation unit includes the shim from Sources/RVIsolation.
 */
#include "rv_landlock_apply.h"

#include "../RVIsolation/landlock_apply.c"
#include "../RVIsolation/landlock_confine.c"
#include "../RVIsolation/socket_filter.c"
#include "../RVIsolation/proxy_connector.c"
#include "../RVIsolation/box_cage.c"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <string.h>
#include <unistd.h>

#ifndef RV_ISOLATION_EXEC_ESTABLISH_FAILED
#define RV_ISOLATION_EXEC_ESTABLISH_FAILED 125
#endif
#ifndef RV_ISOLATION_EXEC_EXEC_FAILED
#define RV_ISOLATION_EXEC_EXEC_FAILED 126
#endif

extern char **environ;

/* Decimal digits only, from `least` to INT_MAX. FLOOR is 3 or more: stdio
 * is never closed here. */
static int rv_parse_number(const char *text, unsigned long least, unsigned int *number) {
    unsigned long value = 0;
    const char *digit = text;
    if (*digit == '\0') {
        return -1;
    }
    for (; *digit != '\0'; digit++) {
        if (*digit < '0' || *digit > '9') {
            return -1;
        }
        value = value * 10 + (unsigned long)(*digit - '0');
        if (value > INT_MAX) {
            return -1;
        }
    }
    if (value < least) {
        return -1;
    }
    *number = (unsigned int)value;
    return 0;
}

/* Makes this process the leader of a new session on the terminal at `path`,
 * which becomes its standard input, output and error. */
static int rv_take_terminal(const char *path) {
    int terminal;

    if (path[0] != '/' || setsid() < 0) {
        return -1;
    }
    terminal = open(path, O_RDWR | O_NOCTTY);
    /* 0: a terminal that another session has is not taken from it. */
    if (terminal < 0 || ioctl(terminal, TIOCSCTTY, 0) != 0) {
        return -1;
    }
    if (dup2(terminal, STDIN_FILENO) < 0 || dup2(terminal, STDOUT_FILENO) < 0
        || dup2(terminal, STDERR_FILENO) < 0) {
        return -1;
    }
    if (terminal > STDERR_FILENO && close(terminal) != 0) {
        return -1;
    }
    return tcgetpgrp(STDIN_FILENO) == getpid() ? 0 : -1;
}

static int rv_run_stopped(int argc, char **argv) {
    const char *terminal = NULL;
    unsigned int floor;
    unsigned int parent;
    int command = 5;
    int failure;

    /* PARENT: any pid. rv is pid 1 or 2 when it is a container's entry point. */
    if (argc < 7 || rv_parse_number(argv[2], 3, &floor) != 0 || rv_parse_number(argv[3], 1, &parent) != 0) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    if (strcmp(argv[4], "--terminal") == 0) {
        terminal = argv[5];
        command = 7;
    }
    if (argc < command + 2 || strcmp(argv[command - 1], "--") != 0 || argv[command][0] != '/') {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    /* Everything rv had open that is not close-on-exec is still open here.
     * None of it may reach the command; a kernel without close_range
     * (before 5.9) or a filter that refuses it must not run the command. */
    if (syscall(SYS_close_range, floor, UINT_MAX, 0u) != 0) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    if (terminal != NULL && (rv_take_terminal(terminal) != 0 || prctl(PR_SET_PDEATHSIG, SIGKILL) != 0)) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    /* The rv that started this must still be the parent, or nobody will
     * wait for the stop: stopping would leave this (and rv's stdio) held
     * forever, for any later SIGCONT to run the command. */
    if ((unsigned int)getppid() != parent) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    if (raise(SIGSTOP) != 0) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    /* Continued by someone other than the rv that started this: rv died
     * while this was stopped, so nothing bound the command and nothing
     * will serve it. (The kernel continues a stopped group that its
     * parent's death orphans; where the new parent shares the session it
     * does not, and this stays stopped until someone continues it.) */
    if ((unsigned int)getppid() != parent) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    /* That was for the stop alone: the command outlives the thread of rv's
     * that started it. */
    if (terminal != NULL && prctl(PR_SET_PDEATHSIG, 0) != 0) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    execve(argv[command], &argv[command + 1], environ);
    failure = errno;
    dprintf(STDERR_FILENO, "rv run: could not start the command: %s\n", strerror(failure));
    return RV_ISOLATION_EXEC_EXEC_FAILED;
}

/* In the process that becomes the server: the cage, then the server.
 * `channel` is the socket to the connector, or -1 when the request has
 * no port and so no connector. */
static int rv_start_confined(int argc, char **argv, int channel) {
    sigset_t none;
    char go = 0;
    int executable;
    int failure;
    int listener = -1;
    int abi = 0;
    int ports = 0;
    int listens;
    int parent;
    int vsock;
    int box;
    const char *nonce;
    const char *socket;

    executable = rv_landlock_confine(argc, argv, &abi, &ports);
    listens = rv_landlock_confine_listens(argc, argv);
    if (executable >= 0 && listens < 0) {
        dprintf(STDERR_FILENO, "rv: the agent was not started: --listen needs a --tcp port\n");
    }
    if (executable >= 0 && listens >= 0 && rv_landlock_confine_signals(argc, argv) < 0) {
        dprintf(STDERR_FILENO, "rv: the agent was not started: --signals needs --listen loopback or --vsock\n");
        listens = -1;
    }
    vsock = rv_landlock_confine_vsock(argc, argv, &socket, &parent);
    if (executable >= 0 && vsock < 0) {
        dprintf(STDERR_FILENO, "%s: --vsock and --parent are malformed\n", rv_confine_subject);
    }
    box = rv_landlock_confine_box(argc, argv, &nonce);
    if (executable >= 0 && box < 0) {
        dprintf(STDERR_FILENO, "%s: --box is malformed, or without --listen loopback\n", rv_confine_subject);
    }
    if (executable < 0 || vsock < 0 || box < 0 || (ports > 0 || vsock > 0) != (channel >= 0) || listens < 0) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    if (box == 1 && rv_box_filter_install() != 0) {
        dprintf(STDERR_FILENO, "%s: the box's filter could not be installed: %s\n", rv_confine_subject,
            strerror(errno));
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    /* Plain TCP sockets only where a connector will connect them; Unix
     * sockets only where Landlock confines them (ABI 9); bind and listen
     * through the connector only in the agent cage (--listen loopback). */
    /* Signals through the connector where Landlock does not scope them
     * (ABI 6), or where the request asks for it (--signals connector). */
    if (rv_socket_filter_install(ports > 0, vsock == 0 && abi >= 9, listens,
            (listens || vsock) && (abi < 6 || rv_landlock_confine_signals(argc, argv) == 1), vsock, box == 1, &listener)
        != 0) {
        dprintf(STDERR_FILENO, "%s: the socket filter could not be installed: %s\n", rv_confine_subject,
            strerror(errno));
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    if (channel >= 0) {
        /* The connector gets the filter's listener, and says when it is
         * ready to answer. */
        if (rv_connector_send(channel, listener) != 0 || close(listener) != 0 || read(channel, &go, 1) != 1
            || go != 'g') {
            return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
        }
        close(channel);
    }
    /* The gateway starts servers from a thread that blocks most signals,
     * and a blocked SIGTERM would be one the server never hears. */
    sigemptyset(&none);
    if (sigprocmask(SIG_SETMASK, &none, NULL) != 0) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    execve(argv[executable], &argv[executable + 1], environ);
    failure = errno;
    dprintf(STDERR_FILENO, "%s: %s: %s\n", rv_confine_subject, argv[executable], strerror(failure));
    return RV_ISOLATION_EXEC_EXEC_FAILED;
}

/* No core dump of this process or of what it starts. */
static int rv_no_core(void) {
    struct rlimit no_core = {0, 0};
    return setrlimit(RLIMIT_CORE, &no_core);
}

/* What Firecracker's cage asks of this process before the fork, and the
 * child inherits: no core dump, sockets made for the owner alone, and an
 * end with the thread that started this. */
static int rv_prepare_vsock(int parent) {
    if (rv_no_core() != 0 || prctl(PR_SET_PDEATHSIG, SIGKILL) != 0) {
        return -1;
    }
    umask(077);
    /* Gone before the line above: nobody is left to end this. */
    return getppid() == parent ? 0 : -1;
}

/* A cage with a port or a VM's socket: the program is this process's
 * child, and this process stays outside the cage as its connector
 * (proxy_connector.c). */
static int rv_run_connected(int argc, char **argv, const struct rv_connector_job *job) {
    sigset_t relayed;
    pid_t self = getpid();
    pid_t server;
    int channel[2];
    int listener;
    int status;
    int null;

    if (job->vsock != NULL && rv_prepare_vsock(job->parent) != 0) {
        dprintf(STDERR_FILENO, "%s: the process that asked for it is gone\n", rv_confine_subject);
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    if (job->box != NULL && rv_no_core() != 0) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    if (socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, channel) != 0) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    /* Blocked before the server exists, so that its exit and a signal
     * meant for it are never missed; the server unblocks its own. */
    rv_connector_signals(&relayed);
    if (sigprocmask(SIG_BLOCK, &relayed, NULL) != 0) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    /* In the agent cage and Firecracker's the connector judges signals by descent from
     * itself; an orphan of the cage must stay its descendant. */
    if ((job->loopback_listen || job->vsock != NULL) && prctl(PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0) != 0) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    server = fork();
    if (server < 0) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    if (server == 0) {
        close(channel[0]);
        /* What rv watches a box through is this process's parent's alone. */
        if (job->box != NULL
            && syscall(SYS_close_range, RV_CONNECTOR_BOX_FD, RV_CONNECTOR_BOX_LAST_FD, 0u) != 0) {
            _exit(RV_ISOLATION_EXEC_ESTABLISH_FAILED);
        }
        /* A server must not outlive the process the gateway holds. */
        if (prctl(PR_SET_PDEATHSIG, SIGKILL) != 0 || getppid() != self) {
            _exit(RV_ISOLATION_EXEC_ESTABLISH_FAILED);
        }
        _exit(rv_start_confined(argc, argv, channel[1]));
    }
    close(channel[1]);
    listener = rv_connector_receive(channel[0]);
    if (listener < 0) {
        /* The cage was not established; the child said why. */
        kill(server, SIGKILL);
        waitpid(server, &status, 0);
        return WIFEXITED(status) ? WEXITSTATUS(status) : RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    if (!rv_connector_can_serve(server)) {
        dprintf(STDERR_FILENO,
            "%s: this host does not let rv connect a caged %s (reading its sockets: %s). It needs /proc and "
            "kernel.yama.ptrace_scope 0 or 1\n",
            rv_confine_subject, job->vsock != NULL ? "VM to its relays" : "server to its allowlist proxy",
            strerror(errno));
        kill(server, SIGKILL);
        waitpid(server, &status, 0);
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    /* The server's input and output are its own; this keeps stderr. */
    null = open("/dev/null", O_RDWR | O_CLOEXEC);
    if (null < 0 || dup2(null, STDIN_FILENO) < 0 || dup2(null, STDOUT_FILENO) < 0
        || (job->box != NULL && rv_connector_tell(job->box) != 0)
        || send(channel[0], "g", 1, MSG_NOSIGNAL) != 1) {
        kill(server, SIGKILL);
        waitpid(server, &status, 0);
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    close(null);
    close(channel[0]);
    return rv_connector_serve(listener, server, job);
}

static int rv_run_confined(int argc, char **argv) {
    struct rv_connector_job job;
    struct rv_box_folders folders;
    int number;
    int box;

    memset(&job, 0, sizeof(job));
    rv_confine_name_subject(argc, argv);
    box = rv_landlock_confine_box(argc, argv, &job.box);
    for (number = RV_CONNECTOR_BOX_FD; box == 1 && number <= RV_CONNECTOR_BOX_LAST_FD; number++) {
        if (fcntl(number, F_GETFD) < 0) {
            dprintf(STDERR_FILENO, "%s: rv is not watching it (descriptor %d)\n", rv_confine_subject, number);
            return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
        }
    }
    /* Landlock does not revoke descriptors opened before it. */
    if (syscall(SYS_close_range, box == 1 ? RV_CONNECTOR_BOX_LAST_FD + 1u : 3u, UINT_MAX, 0u) != 0) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    job.port_count = rv_landlock_confine_ports(argc, argv, job.ports);
    if (box == 1) {
        if (rv_box_read_folders(argc, argv, &folders) != 0) {
            return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
        }
        job.folders = &folders;
    }
    if (job.port_count > 0 && box >= 0) {
        /* -1 (malformed): the cage refuses it before anything runs. */
        job.loopback_listen = rv_landlock_confine_listens(argc, argv) == 1;
        return rv_run_connected(argc, argv, &job);
    }
    if (job.port_count == 0 && rv_landlock_confine_vsock(argc, argv, &job.vsock, &job.parent) == 1) {
        return rv_run_connected(argc, argv, &job);
    }
    /* A malformed request too: rv_landlock_confine says what is wrong. */
    return rv_start_confined(argc, argv, -1);
}

int main(int argc, char **argv) {
    if (argc >= 2 && strcmp(argv[1], "--stopped") == 0) {
        return rv_run_stopped(argc, argv);
    }
    if (argc >= 2 && strcmp(argv[1], "--confine") == 0) {
        return rv_run_confined(argc, argv);
    }
    if (argc == 2 && strcmp(argv[1], "--landlock-abi") == 0) {
        /* The cage needs both; a kernel without seccomp filters says so. */
        printf(rv_socket_filter_available() ? "%d\n" : "%d no-socket-filter\n", rv_landlock_abi());
        return 0;
    }
    if (argc < 5) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    if (strcmp(argv[1], "--workspace") != 0) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    if (argv[2] == NULL || argv[2][0] != '/') {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    if (strcmp(argv[3], "--") != 0) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    if (argv[4] == NULL || argv[4][0] != '/') {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    /* Landlock cannot revoke access through descriptors opened beforehand.
     * Only the deliberately supplied stdio descriptors survive the boundary.
     * A blocked or unsupported close_range must not run the inner command. */
    if (syscall(SYS_close_range, 3u, UINT_MAX, 0u) != 0) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    struct rlimit no_core = {0, 0};
    if (setrlimit(RLIMIT_CORE, &no_core) != 0) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    if (rv_landlock_restrict_self_to_workspace(argv[2]) != 0) {
        return RV_ISOLATION_EXEC_ESTABLISH_FAILED;
    }
    execve(argv[4], &argv[4], environ);
    return RV_ISOLATION_EXEC_EXEC_FAILED;
}
