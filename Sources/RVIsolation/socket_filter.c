/*
 * The socket filter of the MCP server cage
 * (docs/security/mcp-linux-sandbox.md). Compiled only into
 * rv-isolation-exec, which includes this file after landlock_confine.c.
 *
 * Landlock's network rules cover `bind` and `connect` on a TCP socket.
 * A caged process could still reach the network without either: a
 * socket of another kind (MPTCP, UDP, ICMP, raw, SCTP, any other
 * family), a connection opened by `sendto` with TCP fast open, a socket
 * that listens without being bound, or a socket made through io_uring,
 * which no filter on system calls sees. This seccomp filter closes
 * those, so that what Landlock allows is all there is:
 *
 *   socket    AF_INET and AF_INET6 only as a plain TCP stream socket
 *             (protocol 0 or IPPROTO_TCP), and only when the cage has a
 *             port to connect to; AF_UNIX only where Landlock confines
 *             it (ABI 9); every other family, type and protocol is
 *             refused with EACCES
 *   connect   where TCP sockets exist, handed to the connector outside
 *             the cage (proxy_connector.c), which makes the connection
 *             to the proxy itself or refuses it
 *   listen    refused while TCP sockets exist: one never bound would
 *             pick a port and accept connections. In the agent cage
 *             (--listen loopback) it is handed to the connector instead,
 *             which listens only on a socket it bound to loopback itself
 *   bind      in the agent cage, handed to the connector, which binds
 *             internet sockets to loopback only; elsewhere left to
 *             Landlock, which refuses every TCP bind
 *   AF_UNIX   in the agent cage, stream and sequenced-packet sockets on
 *             every kernel: the connector carries out their `connect`
 *             and `listen` (a datagram socket still needs ABI 9)
 *   signals   in the agent cage below Landlock ABI 6, which scopes them,
 *             `kill`, `tkill`, `tgkill`, `rt_sigqueueinfo`,
 *             `rt_tgsigqueueinfo` and `pidfd_send_signal` are handed to
 *             the connector, which lets through only those aimed at the
 *             cage's own processes. So is `fcntl` with F_SETOWN, which
 *             names the process a descriptor's signals (F_SETSIG: any)
 *             go to; F_SETOWN_EX and the `ioctl`s that do the same name
 *             it in memory, and are refused
 *   terminals  in the agent cage, `open` and `openat` with O_RDWR and
 *             O_NOCTTY, as a program opens the other end of a terminal it
 *             made: the connector opens it when it is one of the cage's
 *             (box_cage.c), and hands every other path to the kernel
 *   files     in a box (--box), the calls that change a file's mode or
 *             times, or watch a folder, are handed to the connector:
 *             Landlock covers none of them (box_cage.c)
 *   Firecracker  (--vsock SOCKET) Unix stream and sequenced-packet
 *             sockets on every kernel, and no other: its `bind` and
 *             `connect` are handed to the connector, which knows the few
 *             paths they may name. Its signals are handed over as the
 *             agent cage's are. It may start threads and no process
 *             (`fork`, `vfork`, `clone` without CLONE_THREAD; `clone3`,
 *             whose flags are in memory, answers ENOSYS): nothing of it
 *             outlives the one process rv ends
 *   setsockopt  SO_REUSEPORT is refused in the agent cage: a socket that
 *             shares a port could take connections meant for another
 *             program of the user's on that port
 *   send      `sendto`, `sendmsg` and `sendmmsg` with MSG_FASTOPEN are
 *             refused
 *   io_uring  `io_uring_setup`, `_enter` and `_register` answer ENOSYS,
 *             which programs take as "not supported" and fall back from
 *   socketpair  AF_UNIX only, and where Landlock does not confine Unix
 *             sockets only as a stream or sequenced-packet pair, which
 *             stays connected to itself: a datagram pair can be sent
 *             from to any address
 *   other     a system call of another architecture (32-bit on x86-64)
 *             kills the process, and the x32 ABI's answer ENOSYS: their
 *             numbers are not these
 *
 * The arguments tested are plain numbers, so there is nothing a second
 * thread could change after the test.
 *
 * The filter is installed after Landlock and NO_NEW_PRIVS, is inherited
 * by everything the server starts, and cannot be removed. If it cannot
 * be installed the caller exits 125 and nothing runs.
 */
#ifdef __linux__

#include <errno.h>
#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/sched.h>
#include <linux/seccomp.h>
#include <netinet/in.h>
#include <stddef.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/syscall.h>

#if defined(__x86_64__)
#define RV_AUDIT_ARCH AUDIT_ARCH_X86_64
#elif defined(__aarch64__)
#define RV_AUDIT_ARCH AUDIT_ARCH_AARCH64
#else
#error "rv-isolation-exec's socket filter knows x86-64 and arm64"
#endif

#ifndef MSG_FASTOPEN
#define MSG_FASTOPEN 0x20000000
#endif
#ifndef SYS_clone3
#define SYS_clone3 435
#endif
#ifndef SYS_fchmodat2
#define SYS_fchmodat2 452
#endif
#ifndef F_SETOWN_EX
#define F_SETOWN_EX 15
#endif
#ifndef FIOSETOWN
#define FIOSETOWN 0x8901
#endif
#ifndef SIOCSPGRP
#define SIOCSPGRP 0x8902
#endif
#ifndef SECCOMP_GET_ACTION_AVAIL
#define SECCOMP_GET_ACTION_AVAIL 2
#endif
#ifndef SECCOMP_FILTER_FLAG_WAIT_KILLABLE_RECV
#define SECCOMP_FILTER_FLAG_WAIT_KILLABLE_RECV (1UL << 5)
#endif

#define RV_SECCOMP_ALLOW SECCOMP_RET_ALLOW
#define RV_SECCOMP_DENY (SECCOMP_RET_ERRNO | EACCES)
#define RV_SECCOMP_FOREIGN SECCOMP_RET_KILL_PROCESS
#define RV_SECCOMP_UNSUPPORTED (SECCOMP_RET_ERRNO | ENOSYS)
#define RV_SECCOMP_NOT_PERMITTED (SECCOMP_RET_ERRNO | EPERM)

/* The low 32 bits of system call argument `n`: what the kernel reads of
 * an `int` or `unsigned int` argument. Both architectures are
 * little-endian. */
#define RV_SECCOMP_ARG(n) (offsetof(struct seccomp_data, args) + 8 * (n))

#define RV_LOAD(offset) BPF_STMT(BPF_LD | BPF_W | BPF_ABS, (offset))
/* How a program opens a terminal that is not to become its own. The first
 * part is O_ACCMODE, which has a further bit in some libraries. */
#define RV_OPEN_TERMINAL_BITS (3 | O_NOCTTY)
#define RV_OPEN_TERMINAL (O_RDWR | O_NOCTTY)
#define RV_IF_EQUAL(value, then, otherwise) BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (value), (then), (otherwise))
#define RV_RETURN(verdict) BPF_STMT(BPF_RET | BPF_K, (verdict))

/* Installs the filter on this process. `inet_allowed`: the cage has a
 * connector, so plain TCP sockets may exist; `*listener` is then the
 * descriptor the connector reads the cage's `connect` calls from, and -1
 * otherwise. `unix_allowed`: Landlock confines AF_UNIX sockets on this
 * kernel. `loopback_listen` (only with `inet_allowed`): the connector
 * also carries out the cage's `bind` and `listen`. `mediate_signals`
 * (only with `loopback_listen` or `vsock`): the connector judges each
 * signal the cage sends. `vsock` (never with `inet_allowed` or
 * `unix_allowed`): the cage is Firecracker's, and the connector carries
 * out its `bind` and `connect`. `files` (only with `loopback_listen`):
 * the cage is a box, and the connector carries out its changes of modes
 * and times and its watches. 0, or -1 with errno set. */
static int rv_socket_filter_install(int inet_allowed, int unix_allowed, int loopback_listen, int mediate_signals,
    int vsock, int files, int *listener) {
    const int serves = inet_allowed && loopback_listen;
    const int connector = inet_allowed || vsock;
    const unsigned int signalling =
        (serves || vsock) && mediate_signals ? SECCOMP_RET_USER_NOTIF : RV_SECCOMP_ALLOW;
    const unsigned int naming = signalling == SECCOMP_RET_USER_NOTIF ? RV_SECCOMP_NOT_PERMITTED : RV_SECCOMP_ALLOW;
    const unsigned int opening = serves ? SECCOMP_RET_USER_NOTIF : RV_SECCOMP_ALLOW;
    const unsigned int filing = serves && files ? SECCOMP_RET_USER_NOTIF : RV_SECCOMP_ALLOW;
    const unsigned int inet = inet_allowed ? RV_SECCOMP_ALLOW : RV_SECCOMP_DENY;
    const unsigned int local = unix_allowed ? RV_SECCOMP_ALLOW : RV_SECCOMP_DENY;
    const unsigned int listening =
        serves ? SECCOMP_RET_USER_NOTIF : (inet_allowed ? RV_SECCOMP_DENY : RV_SECCOMP_ALLOW);
    const unsigned int binding = serves || vsock ? SECCOMP_RET_USER_NOTIF : RV_SECCOMP_ALLOW;
    const unsigned int sharing = serves ? RV_SECCOMP_DENY : RV_SECCOMP_ALLOW;
    const unsigned int local_stream = serves || vsock ? RV_SECCOMP_ALLOW : local;
    const unsigned int forking = vsock ? RV_SECCOMP_DENY : RV_SECCOMP_ALLOW;
    const unsigned int connecting = connector ? SECCOMP_RET_USER_NOTIF : RV_SECCOMP_ALLOW;
    int installed;
    /* Each jump is "skip this many instructions": (if equal, if not). */
    struct sock_filter program[] = {
        RV_LOAD(offsetof(struct seccomp_data, arch)),
        RV_IF_EQUAL(RV_AUDIT_ARCH, 1, 0),
        RV_RETURN(RV_SECCOMP_FOREIGN),
        RV_LOAD(offsetof(struct seccomp_data, nr)),
#if defined(__x86_64__)
        /* The x32 ABI shares this architecture value and offsets its numbers. */
        BPF_JUMP(BPF_JMP | BPF_JGE | BPF_K, 0x40000000u, 0, 1),
        RV_RETURN(RV_SECCOMP_UNSUPPORTED),
#endif
        RV_IF_EQUAL(SYS_io_uring_setup, 2, 0),
        RV_IF_EQUAL(SYS_io_uring_enter, 1, 0),
        RV_IF_EQUAL(SYS_io_uring_register, 0, 1),
        RV_RETURN(RV_SECCOMP_UNSUPPORTED),

        RV_IF_EQUAL(SYS_kill, 5, 0),
        RV_IF_EQUAL(SYS_tkill, 4, 0),
        RV_IF_EQUAL(SYS_tgkill, 3, 0),
        RV_IF_EQUAL(SYS_rt_sigqueueinfo, 2, 0),
        RV_IF_EQUAL(SYS_rt_tgsigqueueinfo, 1, 0),
        RV_IF_EQUAL(SYS_pidfd_send_signal, 0, 1),
        RV_RETURN(signalling),
        /* fcntl(fd, command, ...) */
        RV_IF_EQUAL(SYS_fcntl, 0, 6),
        RV_LOAD(RV_SECCOMP_ARG(1)),
        RV_IF_EQUAL(F_SETOWN, 0, 1),
        RV_RETURN(signalling),
        RV_IF_EQUAL(F_SETOWN_EX, 0, 1),
        RV_RETURN(naming),
        RV_RETURN(RV_SECCOMP_ALLOW),
        /* ioctl(fd, request, ...) */
        RV_IF_EQUAL(SYS_ioctl, 0, 5),
        RV_LOAD(RV_SECCOMP_ARG(1)),
        RV_IF_EQUAL(FIOSETOWN, 1, 0),
        RV_IF_EQUAL(SIOCSPGRP, 0, 1),
        RV_RETURN(naming),
        RV_RETURN(RV_SECCOMP_ALLOW),

        /* open(path, flags, ...), openat(folder, path, flags, ...) */
#if defined(__x86_64__)
        RV_IF_EQUAL(SYS_open, 0, 2),
        RV_LOAD(RV_SECCOMP_ARG(1)),
        BPF_STMT(BPF_JMP | BPF_JA, 2),
#endif
        RV_IF_EQUAL(SYS_openat, 0, 5),
        RV_LOAD(RV_SECCOMP_ARG(2)),
        BPF_STMT(BPF_ALU | BPF_AND | BPF_K, RV_OPEN_TERMINAL_BITS),
        RV_IF_EQUAL(RV_OPEN_TERMINAL, 0, 1),
        RV_RETURN(opening),
        RV_RETURN(RV_SECCOMP_ALLOW),

#if defined(__x86_64__)
        RV_IF_EQUAL(SYS_chmod, 5, 0),
#endif
        RV_IF_EQUAL(SYS_fchmod, 4, 0),
        RV_IF_EQUAL(SYS_fchmodat, 3, 0),
        RV_IF_EQUAL(SYS_fchmodat2, 2, 0),
        RV_IF_EQUAL(SYS_utimensat, 1, 0),
        RV_IF_EQUAL(SYS_inotify_add_watch, 0, 1),
        RV_RETURN(filing),

        RV_IF_EQUAL(SYS_clone3, 0, 1),
        RV_RETURN(vsock ? RV_SECCOMP_UNSUPPORTED : RV_SECCOMP_ALLOW),
#if defined(__x86_64__)
        RV_IF_EQUAL(SYS_fork, 1, 0),
        RV_IF_EQUAL(SYS_vfork, 0, 1),
        RV_RETURN(forking),
#endif
        /* clone(flags, ...) */
        RV_IF_EQUAL(SYS_clone, 0, 4),
        RV_LOAD(RV_SECCOMP_ARG(0)),
        BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, CLONE_THREAD, 1, 0),
        RV_RETURN(forking),
        RV_RETURN(RV_SECCOMP_ALLOW),

        RV_IF_EQUAL(SYS_listen, 0, 1),
        RV_RETURN(listening),
        RV_IF_EQUAL(SYS_bind, 0, 1),
        RV_RETURN(binding),

        /* setsockopt(fd, level, name, ...): SO_REUSEPORT */
        RV_IF_EQUAL(SYS_setsockopt, 0, 6),
        RV_LOAD(RV_SECCOMP_ARG(1)),
        RV_IF_EQUAL(SOL_SOCKET, 0, 3),
        RV_LOAD(RV_SECCOMP_ARG(2)),
        RV_IF_EQUAL(SO_REUSEPORT, 0, 1),
        RV_RETURN(sharing),
        RV_RETURN(RV_SECCOMP_ALLOW),

        RV_IF_EQUAL(SYS_connect, 0, 1),
        RV_RETURN(connecting),

        /* The flags of each sending call, then one test of them. */
        RV_IF_EQUAL(SYS_sendto, 0, 2),
        RV_LOAD(RV_SECCOMP_ARG(3)),
        BPF_STMT(BPF_JMP | BPF_JA, 5),
        RV_IF_EQUAL(SYS_sendmmsg, 0, 2),
        RV_LOAD(RV_SECCOMP_ARG(3)),
        BPF_STMT(BPF_JMP | BPF_JA, 2),
        RV_IF_EQUAL(SYS_sendmsg, 0, 4),
        RV_LOAD(RV_SECCOMP_ARG(2)),
        BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, MSG_FASTOPEN, 0, 1),
        RV_RETURN(RV_SECCOMP_DENY),
        RV_RETURN(RV_SECCOMP_ALLOW),

        /* socketpair(family, type, protocol, pair) */
        RV_IF_EQUAL(SYS_socketpair, 0, 9),
        RV_LOAD(RV_SECCOMP_ARG(0)),
        RV_IF_EQUAL(AF_UNIX, 1, 0),
        RV_RETURN(RV_SECCOMP_DENY),
        RV_LOAD(RV_SECCOMP_ARG(1)),
        BPF_STMT(BPF_ALU | BPF_AND | BPF_K, ~(unsigned int)(SOCK_NONBLOCK | SOCK_CLOEXEC)),
        RV_IF_EQUAL(SOCK_STREAM, 2, 0),
        RV_IF_EQUAL(SOCK_SEQPACKET, 1, 0),
        RV_RETURN(local),
        RV_RETURN(RV_SECCOMP_ALLOW),

        RV_IF_EQUAL(SYS_socket, 1, 0),
        RV_RETURN(RV_SECCOMP_ALLOW),
        /* socket(family, type, protocol) */
        RV_LOAD(RV_SECCOMP_ARG(0)),
        RV_IF_EQUAL(AF_UNIX, 0, 6),
        RV_LOAD(RV_SECCOMP_ARG(1)),
        BPF_STMT(BPF_ALU | BPF_AND | BPF_K, ~(unsigned int)(SOCK_NONBLOCK | SOCK_CLOEXEC)),
        RV_IF_EQUAL(SOCK_STREAM, 1, 0),
        RV_IF_EQUAL(SOCK_SEQPACKET, 0, 1),
        RV_RETURN(local_stream),
        RV_RETURN(local),
        RV_LOAD(RV_SECCOMP_ARG(0)),
        RV_IF_EQUAL(AF_INET, 1, 0),
        RV_IF_EQUAL(AF_INET6, 0, 6),
        RV_LOAD(RV_SECCOMP_ARG(1)),
        BPF_STMT(BPF_ALU | BPF_AND | BPF_K, ~(unsigned int)(SOCK_NONBLOCK | SOCK_CLOEXEC)),
        RV_IF_EQUAL(SOCK_STREAM, 0, 3),
        RV_LOAD(RV_SECCOMP_ARG(2)),
        RV_IF_EQUAL(0, 2, 0),
        RV_IF_EQUAL(IPPROTO_TCP, 1, 0),
        RV_RETURN(RV_SECCOMP_DENY),
        RV_RETURN(inet),
    };
    struct sock_fprog filter = {
        .len = (unsigned short)(sizeof(program) / sizeof(program[0])),
        .filter = program,
    };
    *listener = -1;
    if (!connector) {
        return prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &filter, 0, 0);
    }
    /* Once the connector has a call, only a fatal signal interrupts it: a
     * runtime that signals its own threads often (Go) would otherwise
     * restart every `connect` before it is answered. */
    installed = (int)syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER,
        SECCOMP_FILTER_FLAG_NEW_LISTENER | SECCOMP_FILTER_FLAG_WAIT_KILLABLE_RECV, &filter);
    if (installed < 0) {
        return -1;
    }
    *listener = installed;
    return 0;
}

/* Whether this kernel can install such a filter (seccomp filters, with
 * the three actions it uses). */
static int rv_socket_filter_available(void) {
    unsigned int refuse = SECCOMP_RET_ERRNO;
    unsigned int kill = SECCOMP_RET_KILL_PROCESS;
    unsigned int notify = SECCOMP_RET_USER_NOTIF;
    return syscall(SYS_seccomp, SECCOMP_GET_ACTION_AVAIL, 0u, &refuse) == 0
        && syscall(SYS_seccomp, SECCOMP_GET_ACTION_AVAIL, 0u, &kill) == 0
        && syscall(SYS_seccomp, SECCOMP_GET_ACTION_AVAIL, 0u, &notify) == 0;
}

#else

static int rv_socket_filter_install(int inet_allowed, int unix_allowed, int loopback_listen, int mediate_signals,
    int vsock, int files, int *listener) {
    (void)inet_allowed;
    (void)unix_allowed;
    (void)loopback_listen;
    (void)mediate_signals;
    (void)vsock;
    (void)files;
    (void)listener;
    return -1;
}

static int rv_socket_filter_available(void) {
    return 0;
}

#endif
