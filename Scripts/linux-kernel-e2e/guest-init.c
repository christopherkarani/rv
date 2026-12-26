/*
 * PID 1 of the kernel e2e guest (Scripts/linux-kernel-e2e.sh). Drives the
 * real rv-isolation-exec trampoline on the booted kernel and prints one
 * result line on the serial console, then powers off.
 *
 * Built static, with no loader or libraries in the initramfs: a Landlocked
 * inner cannot read outside the workspace, so a dynamic inner would fail
 * on its own libraries rather than on the boundary under test.
 *
 * The same binary is the inner probe: `probe OP ARGS...` does one
 * operation (a file, a socket, a signal, an ioctl) and exits 0 on success
 * or with errno (capped below the trampoline's reserved 125/126). The inner runs from a copy inside the
 * workspace: Landlock needs READ_FILE to exec, and rv grants that only
 * beneath the workspace (no system read-only layer yet), so a binary
 * outside it cannot be exec'd at all. `exec-outside-workspace-denied` pins
 * that.
 *
 * Expected kernel regime comes from `rv.expect_abi=N` on the kernel command
 * line (0 = no Landlock). The live probe must match it exactly, so a lane
 * cannot silently test a different regime than it claims.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <net/if.h>
#include <pthread.h>
#include <sched.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/ioctl.h>
#include <sys/reboot.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <termios.h>
#include <sys/sysmacros.h>
#include <sys/syscall.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <unistd.h>

#ifndef SYS_landlock_create_ruleset
#define SYS_landlock_create_ruleset 444
#endif

#define HELPER "/bin/rv-isolation-exec"
#define SELF "/init"
/* Sources/rv-c/tests/vmm_cage_probe.c, and its copy inside. */
#define VMM_PROBE "/bin/vmm_cage_probe"
#define VMM_INNER "/e2e/workspace/vmm_cage_probe"
#define VMM_FOLDER ROOT "/vmm"
#define VMM_SOCKET VMM_FOLDER "/v.sock"
#define VMM_DISK VMM_FOLDER "/disk"
#define INNER "/e2e/workspace/probe"
#define ROOT "/e2e"
#define WORKSPACE ROOT "/workspace"
#define OUTSIDE ROOT "/outside"
#define SCRATCH ROOT "/scratch"
#define UNIX_SOCKET OUTSIDE "/socket"
#define DATAGRAM_SOCKET OUTSIDE "/datagram"
#define TEMP ROOT "/temp"
#define TEMP_SOCKET TEMP "/socket"
#define SCRATCH_SOCKET SCRATCH "/socket"
#define NESTED TEMP "/own"
#define NESTED_SOCKET NESTED "/socket"
#define ABSTRACT_SOCKET "rv-kernel-e2e"
/* What run() returns for a child a signal killed, plus the signal. */
#define KILLED_BY 256
/* A second address of this guest, on the loopback device but not in 127/8. */
#define BEYOND_ADDRESS "10.99.0.1"
#define ESTABLISH_FAILED 125
#define EXEC_FAILED 126
#define INHERITED_FD 7

static int failures;
static int checks;

/* The address `flip` connects to while a second thread flips its first
 * byte between NUL (abstract) and the path's own. */
static struct sockaddr_un flipped;
static volatile int flipping;
static char flip_byte;

static void *flip_address(void *unused) {
    (void)unused;
    while (flipping) {
        /* volatile: the first store is not dead to the other thread.
         * The guest has one CPU: each flip yields it, so the connector
         * and the kernel run between flips instead of after a time slice. */
        ((volatile char *)flipped.sun_path)[0] = '\0';
        sched_yield();
        ((volatile char *)flipped.sun_path)[0] = flip_byte;
        sched_yield();
    }
    return NULL;
}

/* ---- inner probe ------------------------------------------------------ */

static int probe_exit(int ok) {
    if (ok) {
        return 0;
    }
    return (errno > 0 && errno < 124) ? errno : 124;
}

static int probe(int argc, char **argv) {
    const char *op;
    int fd;
    char byte;

    if (argc < 4) {
        return 124;
    }
    op = argv[2];
    if (strcmp(op, "write") == 0) {
        fd = open(argv[3], O_WRONLY | O_CREAT | O_TRUNC, 0644);
        return probe_exit(fd >= 0 && write(fd, "x", 1) == 1);
    }
    if (strcmp(op, "read") == 0) {
        fd = open(argv[3], O_RDONLY);
        return probe_exit(fd >= 0 && read(fd, &byte, 1) >= 0);
    }
    if (strcmp(op, "readdir") == 0) {
        DIR *dir = opendir(argv[3]);
        return probe_exit(dir != NULL);
    }
    if (strcmp(op, "truncate") == 0) {
        return probe_exit(truncate(argv[3], 0) == 0);
    }
    if (strcmp(op, "mkdir") == 0) {
        return probe_exit(mkdir(argv[3], 0755) == 0);
    }
    if (strcmp(op, "rename") == 0 && argc >= 5) {
        return probe_exit(rename(argv[3], argv[4]) == 0);
    }
    if (strcmp(op, "writefd") == 0) {
        return probe_exit(write(atoi(argv[3]), "x", 1) == 1);
    }
    if (strcmp(op, "nnp") == 0) {
        errno = EPERM;
        return probe_exit(prctl(PR_GET_NO_NEW_PRIVS, 0, 0, 0, 0) == 1);
    }
    if (strcmp(op, "tcp") == 0 || strcmp(op, "udp") == 0) {
        struct sockaddr_in address;
        memset(&address, 0, sizeof(address));
        address.sin_family = AF_INET;
        address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        address.sin_port = htons((unsigned short)atoi(argv[3]));
        if (strcmp(op, "tcp") == 0) {
            fd = socket(AF_INET, SOCK_STREAM, 0);
            return probe_exit(fd >= 0 && connect(fd, (struct sockaddr *)&address, sizeof(address)) == 0);
        }
        fd = socket(AF_INET, SOCK_DGRAM, 0);
        return probe_exit(fd >= 0
            && sendto(fd, "x", 1, 0, (struct sockaddr *)&address, sizeof(address)) == 1);
    }
    if (strcmp(op, "unix") == 0 || strcmp(op, "abstract") == 0) {
        struct sockaddr_un address;
        socklen_t length;
        memset(&address, 0, sizeof(address));
        address.sun_family = AF_UNIX;
        if (strcmp(op, "unix") == 0) {
            strncpy(address.sun_path, argv[3], sizeof(address.sun_path) - 1);
            length = sizeof(address);
        } else {
            strncpy(address.sun_path + 1, argv[3], sizeof(address.sun_path) - 2);
            length = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + strlen(argv[3]));
        }
        fd = socket(AF_UNIX, SOCK_STREAM, 0);
        return probe_exit(fd >= 0 && connect(fd, (struct sockaddr *)&address, length) == 0);
    }
    /* A socket the caged process makes itself, then connects to. */
    if (strcmp(op, "own-unix") == 0) {
        struct sockaddr_un address;
        int client;
        memset(&address, 0, sizeof(address));
        address.sun_family = AF_UNIX;
        strncpy(address.sun_path, argv[3], sizeof(address.sun_path) - 1);
        fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0 || bind(fd, (struct sockaddr *)&address, sizeof(address)) != 0 || listen(fd, 1) != 0) {
            return errno;
        }
        client = socket(AF_UNIX, SOCK_STREAM, 0);
        return probe_exit(client >= 0 && connect(client, (struct sockaddr *)&address, sizeof(address)) == 0);
    }
    /* An abstract socket the caged process listens on itself, then connects to. */
    if (strcmp(op, "own-abstract") == 0) {
        struct sockaddr_un address;
        socklen_t length;
        int client;
        memset(&address, 0, sizeof(address));
        address.sun_family = AF_UNIX;
        strncpy(address.sun_path + 1, argv[3], sizeof(address.sun_path) - 2);
        length = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + strlen(argv[3]));
        fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0 || bind(fd, (struct sockaddr *)&address, length) != 0 || listen(fd, 1) != 0) {
            return errno;
        }
        client = socket(AF_UNIX, SOCK_STREAM, 0);
        return probe_exit(client >= 0 && connect(client, (struct sockaddr *)&address, length) == 0);
    }
    /* Connects again and again to the socket at a path while a second
     * thread flips the address to an abstract one and back: 0 when one
     * connect ever got through, 120 when none did. */
    if (strcmp(op, "flip") == 0) {
        pthread_t flipper;
        int attempt;
        int reached = 0;
        memset(&flipped, 0, sizeof(flipped));
        flipped.sun_family = AF_UNIX;
        strncpy(flipped.sun_path, argv[3], sizeof(flipped.sun_path) - 1);
        flip_byte = flipped.sun_path[0];
        flipping = 1;
        if (pthread_create(&flipper, NULL, flip_address, NULL) != 0) {
            return 124;
        }
        for (attempt = 0; attempt < 300 && !reached; attempt++) {
            fd = socket(AF_UNIX, SOCK_STREAM, 0);
            if (fd < 0) {
                break;
            }
            reached = connect(fd, (struct sockaddr *)&flipped, sizeof(flipped)) == 0;
            close(fd);
        }
        flipping = 0;
        pthread_join(flipper, NULL);
        return reached ? 0 : 120;
    }
    if (strcmp(op, "signal") == 0) {
        return probe_exit(kill(atoi(argv[3]), 0) == 0);
    }
    /* The kernel sends a signal for this process, to the one a socket
     * names as its owner, when the socket can be read. */
    if (strcmp(op, "owner-signal") == 0) {
        int pair[2];
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0) {
            return 121;
        }
        if (fcntl(pair[0], F_SETOWN, atoi(argv[3])) != 0) {
            return errno;
        }
        if (fcntl(pair[0], F_SETSIG, SIGKILL) != 0 || fcntl(pair[0], F_SETFL, O_ASYNC) != 0
            || write(pair[1], "x", 1) != 1) {
            return 121;
        }
        return 0;
    }
    if (strcmp(op, "mode") == 0) {
        return probe_exit(chmod(argv[3], 0640) == 0);
    }
    /* TCP by routes that pass neither connect() nor bind() on a TCP socket. */
    if (strcmp(op, "mptcp") == 0 || strcmp(op, "tfo") == 0 || strcmp(op, "mptcp-tfo") == 0) {
        struct sockaddr_in address;
        memset(&address, 0, sizeof(address));
        address.sin_family = AF_INET;
        address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        address.sin_port = htons((unsigned short)atoi(argv[3]));
        fd = socket(AF_INET, SOCK_STREAM, strcmp(op, "tfo") == 0 ? 0 : IPPROTO_MPTCP);
        if (fd < 0) {
            return errno;
        }
        if (strcmp(op, "mptcp") == 0) {
            return probe_exit(connect(fd, (struct sockaddr *)&address, sizeof(address)) == 0);
        }
        return probe_exit(sendto(fd, "x", 1, MSG_FASTOPEN, (struct sockaddr *)&address, sizeof(address)) == 1);
    }
    /* Listen on 0.0.0.0:0, then reach it: the agent cage narrows the
     * address to loopback and connects the cage to its own listener. */
    if (strcmp(op, "serve") == 0) {
        struct sockaddr_in address;
        socklen_t length = sizeof(address);
        int client;
        int accepted;
        memset(&address, 0, sizeof(address));
        address.sin_family = AF_INET;
        fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0 || bind(fd, (struct sockaddr *)&address, sizeof(address)) != 0 || listen(fd, 1) != 0
            || getsockname(fd, (struct sockaddr *)&address, &length) != 0) {
            return probe_exit(0);
        }
        if (address.sin_addr.s_addr != htonl(INADDR_LOOPBACK)) {
            return 123;
        }
        client = socket(AF_INET, SOCK_STREAM, 0);
        if (client < 0 || connect(client, (struct sockaddr *)&address, sizeof(address)) != 0) {
            return probe_exit(0);
        }
        accepted = accept(fd, NULL, NULL);
        return probe_exit(accepted >= 0 && write(client, "x", 1) == 1 && read(accepted, &byte, 1) == 1);
    }
    if (strcmp(op, "listen") == 0) {
        struct sockaddr_in address;
        socklen_t length = sizeof(address);
        fd = socket(AF_INET, SOCK_STREAM, 0);
        return probe_exit(fd >= 0 && listen(fd, 1) == 0
            && getsockname(fd, (struct sockaddr *)&address, &length) == 0 && address.sin_port != 0);
    }
    /* The port of a listener this host has on an address that is not loopback. */
    if (strcmp(op, "tcp-beyond") == 0) {
        struct sockaddr_in address;
        memset(&address, 0, sizeof(address));
        address.sin_family = AF_INET;
        address.sin_addr.s_addr = inet_addr(BEYOND_ADDRESS);
        address.sin_port = htons((unsigned short)atoi(argv[3]));
        fd = socket(AF_INET, SOCK_STREAM, 0);
        return probe_exit(fd >= 0 && connect(fd, (struct sockaddr *)&address, sizeof(address)) == 0);
    }
    if (strcmp(op, "exit") == 0) {
        return atoi(argv[3]);
    }
    if (strcmp(op, "namespace") == 0) {
        return syscall(SYS_unshare, CLONE_NEWUSER) == 0 ? 0 : errno;
    }
    /* Leaves a process behind in a session of its own, deaf to SIGTERM;
     * its pid is in the file named. */
    if (strcmp(op, "leave") == 0) {
        char text[16];
        int waited;
        if (fork() == 0) {
            if (fork() != 0) {
                _exit(0);
            }
            setsid();
            signal(SIGTERM, SIG_IGN);
            fd = open(argv[3], O_WRONLY | O_CREAT | O_TRUNC, 0600);
            snprintf(text, sizeof(text), "%8d", (int)getpid());
            if (fd < 0 || write(fd, text, strlen(text)) != (ssize_t)strlen(text)) {
                _exit(1);
            }
            for (;;) {
                pause();
            }
        }
        for (waited = 0; waited < 500; waited++) {
            struct stat info;
            if (stat(argv[3], &info) == 0 && info.st_size == 8) {
                return 7;
            }
            usleep(10000);
        }
        return 121;
    }
#if defined(__x86_64__)
    /* getpid through the two other system call tables an x86-64 program
     * can enter: the 32-bit one (int 0x80, number 20) and x32's. A filter
     * that tested only this architecture's numbers would not see them. */
    if (strcmp(op, "int80") == 0) {
        long result;
        __asm__ volatile("int $0x80" : "=a"(result) : "a"(20L) : "r8", "r9", "r10", "r11", "cc", "memory");
        return probe_exit(result == (long)getpid());
    }
    if (strcmp(op, "x32") == 0) {
        return probe_exit(syscall(0x40000000L | 39) == (long)getpid());
    }
#endif
    if (strcmp(op, "socketpair") == 0) {
        int pair[2];
        return probe_exit(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
    }
    /* A datagram pair is made without socket() and can address anyone. */
    if (strcmp(op, "datagram-pair") == 0) {
        struct sockaddr_un address;
        int pair[2];
        memset(&address, 0, sizeof(address));
        address.sun_family = AF_UNIX;
        strncpy(address.sun_path, argv[3], sizeof(address.sun_path) - 1);
        if (socketpair(AF_UNIX, SOCK_DGRAM, 0, pair) != 0) {
            return errno;
        }
        return probe_exit(sendto(pair[0], "x", 1, 0, (struct sockaddr *)&address, sizeof(address)) == 1);
    }
    /* A socket made through io_uring would be one no system-call filter sees. */
    if (strcmp(op, "uring") == 0) {
        char parameters[128];
        memset(parameters, 0, sizeof(parameters));
        return probe_exit(syscall(SYS_io_uring_setup, 4, parameters) >= 0);
    }
    if (strcmp(op, "ioctl") == 0) {
        struct termios modes;
        fd = open(argv[3], O_RDWR);
        if (fd < 0) {
            return errno;
        }
        /* Not a terminal: reaching the driver at all is the access. */
        return probe_exit(ioctl(fd, TCGETS, &modes) == 0 || errno == ENOTTY);
    }
    return 124;
}

/* ---- harness ---------------------------------------------------------- */

static void say(const char *format, ...) {
    va_list args;
    va_start(args, format);
    vprintf(format, args);
    va_end(args);
    fflush(stdout);
}

static void check(int ok, const char *name, const char *format, ...) {
    va_list args;
    checks++;
    if (ok) {
        say("rv-kernel-e2e: PASS %s\n", name);
        return;
    }
    failures++;
    say("rv-kernel-e2e: FAIL %s: ", name);
    va_start(args, format);
    vprintf(format, args);
    va_end(args);
    say("\n");
}

static int exists(const char *path) {
    struct stat st;
    return lstat(path, &st) == 0;
}

static int content_is(const char *path, const char *expected) {
    char buffer[64];
    ssize_t size;
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        return 0;
    }
    size = read(fd, buffer, sizeof(buffer) - 1);
    close(fd);
    if (size < 0) {
        return 0;
    }
    buffer[size] = '\0';
    return strcmp(buffer, expected) == 0;
}

static int copy_file(const char *from, const char *to, mode_t mode) {
    char buffer[65536];
    ssize_t size;
    int ok;
    int in = open(from, O_RDONLY);
    int out = open(to, O_WRONLY | O_CREAT | O_TRUNC, mode);
    ok = in >= 0 && out >= 0;
    while (ok && (size = read(in, buffer, sizeof(buffer))) != 0) {
        ok = size > 0 && write(out, buffer, (size_t)size) == size;
    }
    if (in >= 0) {
        close(in);
    }
    if (out >= 0) {
        close(out);
    }
    return ok;
}

static int seed(const char *path, const char *text) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    ssize_t want = (ssize_t)strlen(text);
    int ok = fd >= 0 && write(fd, text, (size_t)want) == want;
    if (fd >= 0) {
        close(fd);
    }
    return ok;
}

/* Run argv (argv[0] is the program) and return its exit status, or -1 when
 * it did not exit normally. */
static int run(char *const argv[]) {
    int status;
    pid_t pid = fork();
    if (pid < 0) {
        return -1;
    }
    if (pid == 0) {
        execv(argv[0], argv);
        _exit(127);
    }
    if (waitpid(pid, &status, 0) != pid) {
        return -1;
    }
    /* Killed by a signal: past every exit status. */
    if (WIFSIGNALED(status)) {
        return KILLED_BY + WTERMSIG(status);
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

/* rv-isolation-exec --workspace WS -- INNER probe OP A [B] */
static int contained(const char *workspace, const char *op, const char *a, const char *b) {
    char *argv[] = {
        HELPER, "--workspace", (char *)workspace, "--", INNER, "probe",
        (char *)op, (char *)a, (char *)b, NULL,
    };
    return run(argv);
}

/* ABI >= 3 only: below it the helper exits 125 for every argv, so these
 * cases could not tell the argv lock from the ABI refusal. */
static void argv_lock_cases(void) {
    const char *marker = WORKSPACE "/argv-must-not-exec";
    char *no_args[] = {HELPER, NULL};
    char *relative_inner[] = {
        HELPER, "--workspace", WORKSPACE, "--", "init", "probe", "write", (char *)marker, NULL,
    };
    char *missing_separator[] = {
        HELPER, "--workspace", WORKSPACE, SELF, "probe", "write", (char *)marker, NULL,
    };
    int status;

    status = run(no_args);
    check(status == ESTABLISH_FAILED, "argv-empty-exits-125", "exit %d", status);
    status = run(relative_inner);
    check(status == ESTABLISH_FAILED, "argv-relative-inner-exits-125", "exit %d", status);
    status = run(missing_separator);
    check(status == ESTABLISH_FAILED, "argv-missing-separator-exits-125", "exit %d", status);
    status = contained(ROOT "/no-such-workspace", "write", marker, NULL);
    check(status == ESTABLISH_FAILED, "missing-workspace-exits-125", "exit %d", status);
    status = contained(ROOT "/workspace-link", "write", marker, NULL);
    check(status == ESTABLISH_FAILED, "noncanonical-workspace-exits-125", "exit %d", status);
    check(!exists(marker), "rejected-argv-never-execs", "marker exists");
}

/* Landlock absent, disabled, or below ABI 3: the helper must refuse (125)
 * and never exec, rather than run the inner unconfined or with a weaker
 * ruleset that leaves truncate(2) open outside the workspace. */
static void refusal_cases(void) {
    const char *marker = WORKSPACE "/inner-ran";
    const char *outside = OUTSIDE "/written-unconfined";
    int status;

    status = contained(WORKSPACE, "write", marker, NULL);
    check(status == ESTABLISH_FAILED, "valid-argv-refuses-125", "exit %d", status);
    check(!exists(marker), "refusal-never-execs-inner", "inner wrote %s", marker);
    status = contained(WORKSPACE, "write", outside, NULL);
    check(status == ESTABLISH_FAILED && !exists(outside),
        "refusal-no-outside-write", "exit %d, outside exists=%d", status, exists(outside));
    status = contained(WORKSPACE, "truncate", OUTSIDE "/seed.txt", NULL);
    check(status == ESTABLISH_FAILED && content_is(OUTSIDE "/seed.txt", "keep-me\n"),
        "refusal-no-outside-truncate", "exit %d", status);
}

/* ABI >= 3: the helper applies the workspace ruleset, then execs. */
static void enforcement_cases(void) {
    int status;
    int fd;

    status = contained(WORKSPACE, "write", WORKSPACE "/inside.txt", NULL);
    check(status == 0 && exists(WORKSPACE "/inside.txt"), "write-inside-allowed", "exit %d", status);
    status = contained(WORKSPACE, "read", WORKSPACE "/note.txt", NULL);
    check(status == 0, "read-inside-allowed", "exit %d", status);
    status = contained(WORKSPACE, "mkdir", WORKSPACE "/subdir", NULL);
    check(status == 0, "mkdir-inside-allowed", "exit %d", status);

    status = contained(WORKSPACE, "write", OUTSIDE "/outside.txt", NULL);
    check(status == EACCES && !exists(OUTSIDE "/outside.txt"),
        "write-outside-denied", "exit %d", status);
    status = contained(WORKSPACE, "read", OUTSIDE "/seed.txt", NULL);
    check(status == EACCES, "read-outside-denied", "exit %d", status);
    status = contained(WORKSPACE, "readdir", OUTSIDE, NULL);
    check(status == EACCES, "readdir-outside-denied", "exit %d", status);
    status = contained(WORKSPACE, "mkdir", OUTSIDE "/made", NULL);
    check(status == EACCES && !exists(OUTSIDE "/made"), "mkdir-outside-denied", "exit %d", status);
    status = contained(WORKSPACE, "truncate", OUTSIDE "/seed.txt", NULL);
    check(status == EACCES && content_is(OUTSIDE "/seed.txt", "keep-me\n"),
        "truncate-outside-denied", "exit %d", status);
    status = contained(WORKSPACE, "write", WORKSPACE "/escape", NULL);
    check(status == EACCES && !exists(OUTSIDE "/via-link.txt"),
        "symlink-escape-denied", "exit %d", status);
    status = contained(WORKSPACE, "rename", WORKSPACE "/note.txt", OUTSIDE "/moved.txt");
    check((status == EACCES || status == EXDEV) && exists(WORKSPACE "/note.txt")
            && !exists(OUTSIDE "/moved.txt"),
        "rename-out-of-workspace-denied", "exit %d", status);

    status = contained(WORKSPACE, "nnp", "-", NULL);
    check(status == 0, "no-new-privs-set", "exit %d", status);

    /* Descriptors opened before the boundary are closed by the helper, so
     * the inner cannot write through one Landlock never sees. */
    fd = open(OUTSIDE "/fd-target.txt", O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0 && fd != INHERITED_FD) {
        dup2(fd, INHERITED_FD);
        close(fd);
    }
    status = contained(WORKSPACE, "writefd", "7", NULL);
    close(INHERITED_FD);
    check(status == EBADF && content_is(OUTSIDE "/fd-target.txt", ""),
        "inherited-fd-closed", "exit %d", status);

    {
        char *argv[] = {HELPER, "--workspace", WORKSPACE, "--", "/no/such/inner", NULL};
        status = run(argv);
        check(status == EXEC_FAILED, "missing-inner-exits-126", "exit %d", status);
    }
    {
        /* Today's ruleset has no system read-only layer: an inner outside
         * the workspace is not readable, so execve fails after apply. */
        char *argv[] = {
            HELPER, "--workspace", WORKSPACE, "--", SELF, "probe", "write",
            WORKSPACE "/outside-binary-ran", NULL,
        };
        status = run(argv);
        check(status == EXEC_FAILED && !exists(WORKSPACE "/outside-binary-ran"),
            "exec-outside-workspace-denied", "exit %d", status);
    }
}

/* Setup failed before /dev/console was usable: point stdout at the console
 * anyway (creating the node if devtmpfs never mounted) so the FAIL line
 * still reaches the serial log. */
/* ---- MCP server confinement (rv-isolation-exec --confine) -------------- */

/* rv-isolation-exec --confine FLOOR --read WORKSPACE --write SCRATCH
 *     --write NESTED --temp TEMP --temp /dev [--tcp PORT]
 *     -- INNER INNER probe OP A */
static int confined_with(const char *floor, const char *port, const char *flag, const char *value, const char *op,
    const char *a) {
    char *argv[32];
    int count = 0;
    argv[count++] = HELPER;
    argv[count++] = "--confine";
    argv[count++] = (char *)floor;
    argv[count++] = "--read";
    argv[count++] = WORKSPACE;
    argv[count++] = "--write";
    argv[count++] = SCRATCH;
    /* A write root inside a shared one, as the scratch directory is
     * inside the user's cache. Missing below ABI 4, where nothing is
     * applied and the request is refused before it is looked at. */
    if (access(NESTED, F_OK) == 0) {
        argv[count++] = "--write";
        argv[count++] = NESTED;
    }
    argv[count++] = "--temp";
    argv[count++] = TEMP;
    argv[count++] = "--temp";
    argv[count++] = "/dev";
    if (port != NULL) {
        argv[count++] = "--tcp";
        argv[count++] = (char *)port;
    }
    if (flag != NULL) {
        argv[count++] = (char *)flag;
        argv[count++] = (char *)value;
    }
    argv[count++] = "--";
    argv[count++] = INNER;
    argv[count++] = INNER; /* the inner's own argv[0] */
    argv[count++] = "probe";
    argv[count++] = (char *)op;
    argv[count++] = (char *)a;
    argv[count] = NULL;
    return run(argv);
}

static int confined(const char *floor, const char *port, const char *op, const char *a) {
    return confined_with(floor, port, NULL, NULL, op, a);
}

/* A box's agent cage (--box NONCE), with two ports of rv's: the inner's
 * exit status. What the helper wrote to descriptor 3, which rv reads, is
 * in `told`. */
static int boxed(const char *port_a, const char *port_b, const char *nonce, const char *op, const char *a, char *told,
    size_t size) {
    char *argv[] = { HELPER, "--confine", "4", "--read", WORKSPACE, "--write", SCRATCH, "--write", "/dev/null",
        "--tcp", (char *)port_a, "--tcp", (char *)port_b, "--listen", "loopback", "--box", (char *)nonce, "--", INNER,
        INNER, "probe", (char *)op, (char *)a, NULL };
    size_t length = 0;
    ssize_t count;
    int pair[2];
    int status;
    pid_t child;

    told[0] = '\0';
    if (pipe(pair) != 0) {
        return -1;
    }
    child = fork();
    if (child == 0) {
        int null = open("/dev/null", O_RDWR);
        int from = fcntl(pair[1], F_DUPFD, 16);
        if (null < 0 || from < 0 || dup2(from, 3) < 0 || dup2(null, 4) < 0 || dup2(null, 5) < 0) {
            _exit(124);
        }
        execv(argv[0], argv);
        _exit(124);
    }
    close(pair[1]);
    while (length + 1 < size && (count = read(pair[0], told + length, size - length - 1)) > 0) {
        length += (size_t)count;
        told[length] = '\0';
    }
    close(pair[0]);
    if (child < 0 || waitpid(child, &status, 0) != child) {
        return -1;
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : KILLED_BY + WTERMSIG(status);
}

/* The probe with no cage at all: what the kernel does when nothing stops it. */
static int uncaged(const char *op, const char *a) {
    char *argv[] = { INNER, "probe", (char *)op, (char *)a, NULL };
    return run(argv);
}

/* A TCP listener on `host` (and `port`, or any when 0); returns its port, or 0. */
static int tcp_listener_at(const char *host, int port) {
    struct sockaddr_in address;
    socklen_t length = sizeof(address);
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = inet_addr(host);
    address.sin_port = htons((unsigned short)port);
    if (fd < 0 || bind(fd, (struct sockaddr *)&address, sizeof(address)) != 0 || listen(fd, 8) != 0
        || getsockname(fd, (struct sockaddr *)&address, &length) != 0) {
        return 0;
    }
    return ntohs(address.sin_port);
}

static int tcp_listener(void) {
    return tcp_listener_at("127.0.0.1", 0);
}

/* A pathname Unix socket this process holds: a listener, or a datagram one. */
static int unix_socket(const char *path, int type) {
    struct sockaddr_un address;
    int fd = socket(AF_UNIX, type, 0);
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    strcpy(address.sun_path, path);
    return fd >= 0 && bind(fd, (struct sockaddr *)&address, sizeof(address)) == 0
        && (type == SOCK_DGRAM || listen(fd, 8) == 0);
}

static int unix_listener(const char *path) {
    return unix_socket(path, SOCK_STREAM);
}

/* Loopback up, two TCP listeners, four pathname Unix listeners (outside
 * every root, in the --temp root, in the --write root, in the --write
 * root nested in the --temp root), a datagram socket outside every root
 * and one abstract listener, all held by this process, outside any cage. */
static int confine_setup(char *port_a, char *port_b, size_t size) {
    struct ifreq interface;
    struct sockaddr_un address;
    int control = socket(AF_INET, SOCK_DGRAM, 0);
    int fd;
    int a;
    int b;

    memset(&interface, 0, sizeof(interface));
    strcpy(interface.ifr_name, "lo");
    interface.ifr_flags = IFF_UP;
    if (control < 0 || ioctl(control, SIOCSIFFLAGS, &interface) != 0) {
        return 0;
    }
    /* The second address, as an alias of the loopback device. */
    memset(&interface, 0, sizeof(interface));
    strcpy(interface.ifr_name, "lo:1");
    ((struct sockaddr_in *)&interface.ifr_addr)->sin_family = AF_INET;
    ((struct sockaddr_in *)&interface.ifr_addr)->sin_addr.s_addr = inet_addr(BEYOND_ADDRESS);
    if (ioctl(control, SIOCSIFADDR, &interface) != 0) {
        return 0;
    }
    a = tcp_listener();
    b = tcp_listener();
    /* The first listener's port again, on the address that is not loopback. */
    if (a == 0 || tcp_listener_at(BEYOND_ADDRESS, a) != a) {
        return 0;
    }
    if (a == 0 || b == 0 || mkdir(SCRATCH, 0755) != 0 || mkdir(TEMP, 0755) != 0) {
        return 0;
    }
    if (mkdir(NESTED, 0755) != 0) {
        return 0;
    }
    if (!unix_listener(TEMP_SOCKET) || !unix_listener(SCRATCH_SOCKET) || !unix_listener(NESTED_SOCKET)) {
        return 0;
    }
    snprintf(port_a, size, "%d", a);
    snprintf(port_b, size, "%d", b);

    if (!unix_listener(UNIX_SOCKET) || !unix_socket(DATAGRAM_SOCKET, SOCK_DGRAM)) {
        return 0;
    }
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    strcpy(address.sun_path + 1, ABSTRACT_SOCKET);
    fd = socket(AF_UNIX, SOCK_STREAM, 0);
    return fd >= 0
        && bind(fd, (struct sockaddr *)&address,
            (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + strlen(ABSTRACT_SOCKET))) == 0
        && listen(fd, 8) == 0;
}

/* Firecracker's cage (--vsock) with the probe in its place. The probe is
 * rv too: it listens on VMM_SOCKET_5000 and starts the helper. */
static int vmm(const char *op, const char *a, const char *b) {
    char *argv[] = { VMM_INNER, "holder", VMM_SOCKET, VMM_FOLDER "/pid", HELPER, "--confine", "4", "--read",
        VMM_INNER, "--write", VMM_DISK, "--device", "/dev/null", "--vsock", VMM_SOCKET, "--parent", "PARENT", "--",
        VMM_INNER, "vmm_cage_probe", (char *)op, (char *)a, (char *)b, NULL };
    unlink(VMM_SOCKET);
    return run(argv);
}

/* The same on every ABI from 4: the connector and the socket filter
 * decide what Landlock learned to later. */
static void vmm_cases(long abi) {
    static const struct {
        const char *name;
        const char *op;
        const char *a;
        const char *b;
        int want;
    } cases[] = {
        { "vmm-limits", "limits", "-", "-", 0 },
        { "vmm-write-own-disk", "write", VMM_DISK, "-", 0 },
        { "vmm-write-outside-refused", "write", OUTSIDE "/seed.txt", "-", EACCES },
        { "vmm-write-beside-its-socket-refused", "write", VMM_FOLDER "/other", "-", EACCES },
        { "vmm-read-outside-refused", "read", OUTSIDE "/seed.txt", "-", EACCES },
        { "vmm-bind-its-socket", "bind", VMM_SOCKET, "-", 0 },
        { "vmm-bind-elsewhere-refused", "bind", VMM_FOLDER "/other.sock", "-", EACCES },
        { "vmm-bind-abstract-refused", "bind", "@rv-vmm-own", "-", EACCES },
        { "vmm-connect-a-relay", "connect", VMM_SOCKET "_5000", "-", 0 },
        { "vmm-connect-outside-refused", "connect", UNIX_SOCKET, "-", EACCES },
        { "vmm-connect-abstract-refused", "connect", "@" ABSTRACT_SOCKET, "-", EACCES },
        { "vmm-flip-never-reaches-outside", "flip", VMM_SOCKET "_5000", UNIX_SOCKET, 0 },
        { "vmm-tcp-socket-refused", "socket", "2", "1", EACCES },
        { "vmm-vsock-socket-refused", "socket", "40", "1", EACCES },
        { "vmm-datagram-refused", "datagram", VMM_SOCKET, "-", EACCES },
        { "vmm-kick-own-thread", "kick", "-", "-", 0 },
        { "vmm-signal-outside-refused", "kill", "1", "-", EPERM },
        { "vmm-signal-the-helper-refused", "kill-parent", "-", "-", EPERM },
        { "vmm-start-a-thread", "thread", "-", "-", 0 },
        { "vmm-fork-refused", "fork", "-", "-", EACCES },
    };
    size_t index;
    /* From ABI 6 it may name the process, and Landlock stops the signal. */
    int status = vmm("descriptor-owner", "1", "-");
    check(status == (abi >= 6 ? 0 : EPERM), "vmm-owner-signal-outside-by-abi", "abi %ld exit %d", abi, status);
    for (index = 0; index < sizeof(cases) / sizeof(cases[0]); index++) {
        status = vmm(cases[index].op, cases[index].a, cases[index].b);
        check(status == cases[index].want, cases[index].name, "abi %ld exit %d, want %d", abi, status,
            cases[index].want);
    }
}

/* Below ABI 4 nothing is confined and nothing runs. */
static void confine_refusal_cases(void) {
    const char *marker = WORKSPACE "/confine-refusal-ran";
    int status = confined("4", NULL, "write", marker);
    check(status == ESTABLISH_FAILED, "confine-refuses-125", "exit %d", status);
    check(!exists(marker), "confine-refusal-never-execs", "inner wrote %s", marker);
    status = vmm("limits", "-", "-");
    check(status == ESTABLISH_FAILED, "vmm-refuses-125", "exit %d", status);
}

/* ABI 4 and up: files and the network always; Unix sockets not at all
 * below ABI 9 and confined from it; signals and device ioctl open below
 * the ABI that closes them. */
static void confine_cases(long abi) {
    char port_a[16];
    char port_b[16];
    int status;

    if (!confine_setup(port_a, port_b, sizeof(port_a))) {
        check(0, "confine-setup", "errno %d", errno);
        return;
    }
    status = confined("4", NULL, "read", WORKSPACE "/note.txt");
    check(status == 0, "confine-read-allowed", "exit %d", status);
    status = confined("4", NULL, "read", OUTSIDE "/seed.txt");
    check(status == EACCES, "confine-read-outside-denied", "exit %d", status);
    status = confined("4", NULL, "write", SCRATCH "/made.txt");
    check(status == 0 && exists(SCRATCH "/made.txt"), "confine-write-root-allowed", "exit %d", status);
    status = confined("4", NULL, "write", WORKSPACE "/confine-made.txt");
    check(status == EACCES && !exists(WORKSPACE "/confine-made.txt"), "confine-write-elsewhere-denied",
        "exit %d", status);
    status = confined("4", NULL, "nnp", "-");
    check(status == 0, "confine-no-new-privs-set", "exit %d", status);

    status = confined("4", NULL, "tcp", port_a);
    check(status == EACCES, "confine-tcp-denied", "exit %d", status);
    status = confined("4", port_a, "tcp", port_a);
    check(status == 0, "confine-tcp-listed-port-allowed", "exit %d", status);
    status = confined("4", port_a, "tcp", port_b);
    check(status == EACCES, "confine-tcp-other-port-denied", "exit %d", status);
    /* The listed port is the proxy's on loopback, not that port anywhere:
     * the same port answers on another address of this guest, outside
     * the cage only. */
    status = uncaged("tcp-beyond", port_a);
    check(status == 0, "confine-listed-port-elsewhere-works-outside-the-cage", "exit %d", status);
    status = confined("4", port_a, "tcp-beyond", port_a);
    check(status == EACCES, "confine-listed-port-elsewhere-denied", "exit %d", status);
    status = confined("4", NULL, "tcp-beyond", port_a);
    check(status == EACCES, "confine-tcp-elsewhere-denied", "exit %d", status);
    /* The inner is then a child of the helper, and its exit is the helper's. */
    status = confined("4", port_a, "exit", "7");
    check(status == 7, "confine-exit-status-passes-through-the-connector", "exit %d", status);
#if defined(__x86_64__)
    /* A system call by another table's numbers. Where the kernel has the
     * 32-bit table, a caged program that uses it is killed (and the
     * connector dies of the same signal); x32 answers "no such call". */
    {
        int outside = uncaged("int80", "-");
        int inside = confined("4", NULL, "int80", "-");
        int beside = confined("4", port_a, "int80", "-");
        printf("rv-kernel-e2e: INFO foreign-calls abi=%ld int80 outside=%d caged=%d caged-with-port=%d x32 outside=%d\n",
            abi, outside, inside, beside, uncaged("x32", "-"));
        check(outside == 0 ? inside == KILLED_BY + SIGSYS : inside != 0, "confine-32-bit-call-killed", "exit %d", inside);
        check(outside == 0 ? beside == KILLED_BY + SIGSYS : beside != 0, "confine-32-bit-call-killed-with-a-port",
            "exit %d", beside);
        status = confined("4", NULL, "x32", "-");
        check(status == ENOSYS, "confine-x32-call-unsupported", "exit %d", status);
        status = confined("4", port_a, "x32", "-");
        check(status == ENOSYS, "confine-x32-call-unsupported-with-a-port", "exit %d", status);
    }
#endif

    status = confined("999", NULL, "write", SCRATCH "/floor-ran");
    check(status == ESTABLISH_FAILED && !exists(SCRATCH "/floor-ran"), "confine-floor-above-abi-refuses",
        "exit %d", status);
    status = confined("3", NULL, "write", SCRATCH "/low-floor-ran");
    check(status == ESTABLISH_FAILED && !exists(SCRATCH "/low-floor-ran"), "confine-floor-below-4-refuses",
        "exit %d", status);

    /* Another program's socket is never reached. Below ABI 9 the socket
     * filter lets the inner make no Unix socket at all (EACCES from
     * socket()); from ABI 9 Landlock confines the ones it makes: a
     * pathname socket outside its own directories is EACCES at connect,
     * an abstract one outside the cage EPERM. */
    status = confined("4", NULL, "unix", UNIX_SOCKET);
    check(status == EACCES, "confine-pathname-unix-denied", "abi %ld exit %d", abi, status);
    status = confined("4", NULL, "abstract", ABSTRACT_SOCKET);
    check(status == (abi >= 9 ? EPERM : EACCES), "confine-abstract-unix-denied", "abi %ld exit %d", abi, status);
    status = confined("4", NULL, "write", TEMP "/made.txt");
    check(status == 0 && exists(TEMP "/made.txt"), "confine-temp-root-writable", "exit %d", status);
    status = confined("4", NULL, "unix", TEMP_SOCKET);
    check(status == EACCES, "confine-unix-in-temp-denied", "abi %ld exit %d", abi, status);
    /* Its own directories: reachable where Landlock can confine them. */
    status = confined("4", NULL, "unix", SCRATCH_SOCKET);
    check(status == (abi >= 9 ? 0 : EACCES), "confine-unix-in-write-root-by-abi", "abi %ld exit %d", abi, status);
    status = confined("4", NULL, "unix", NESTED_SOCKET);
    check(status == (abi >= 9 ? 0 : EACCES), "confine-unix-in-write-root-inside-temp-by-abi", "abi %ld exit %d", abi,
        status);
    status = confined("4", NULL, "own-unix", TEMP "/made-here.sock");
    check(status == (abi >= 9 ? 0 : EACCES), "confine-own-unix-by-abi", "abi %ld exit %d", abi, status);
    status = confined("4", NULL, "socketpair", "-");
    check(status == 0, "confine-socketpair-allowed", "abi %ld exit %d", abi, status);
    /* Refused at socketpair() below ABI 9, by Landlock at sendto() from it. */
    status = uncaged("datagram-pair", DATAGRAM_SOCKET);
    check(status == 0, "confine-datagram-pair-works-outside-the-cage", "abi %ld exit %d", abi, status);
    status = confined("4", NULL, "datagram-pair", DATAGRAM_SOCKET);
    check(status == EACCES, "confine-datagram-pair-denied", "abi %ld exit %d", abi, status);

    /* What only Landlock mediates follows the ABI. */
    status = confined("4", NULL, "signal", "1");
    check(status == (abi >= 6 ? EPERM : 0), "confine-signal-by-abi", "abi %ld exit %d", abi, status);
    status = confined("4", NULL, "ioctl", "/dev/null");
    check(status == (abi >= 5 ? EACCES : 0), "confine-device-ioctl-by-abi", "abi %ld exit %d", abi, status);

    /* The agent cage's two options: --device carries ioctl on what it
     * names, and --listen loopback lets the cage serve itself and
     * nothing else (Sources/RVIsolation/LinuxAgentCage.swift). */
    status = confined_with("4", NULL, "--device", "/dev/null", "ioctl", "/dev/null");
    check(status == 0, "agent-device-ioctl-allowed", "abi %ld exit %d", abi, status);
    status = confined_with("4", port_a, "--listen", "loopback", "serve", "-");
    check(status == 0, "agent-serve-loopback", "abi %ld exit %d", abi, status);
    status = confined("4", port_a, "serve", "-");
    check(status == EACCES, "agent-serve-needs-listen", "abi %ld exit %d", abi, status);
    status = confined_with("4", port_a, "--listen", "loopback", "tcp", port_b);
    check(status == ECONNREFUSED, "agent-other-loopback-port-refused", "abi %ld exit %d", abi, status);
    status = confined_with("4", port_a, "--listen", "loopback", "tcp", port_a);
    check(status == 0, "agent-proxy-port-allowed", "abi %ld exit %d", abi, status);
    /* Unix sockets through the connector on every ABI: its own, in a
     * write root and in a shared one; another program's never. */
    status = confined_with("4", port_a, "--listen", "loopback", "own-unix", SCRATCH "/agent-own.sock");
    check(status == 0, "agent-own-unix-in-write-root", "abi %ld exit %d", abi, status);
    status = confined_with("4", port_a, "--listen", "loopback", "own-unix", TEMP "/agent-own.sock");
    check(status == 0, "agent-own-unix-in-temp-root", "abi %ld exit %d", abi, status);
    status = confined_with("4", port_a, "--listen", "loopback", "unix", SCRATCH_SOCKET);
    check(status == EACCES, "agent-other-unix-in-write-root-refused", "abi %ld exit %d", abi, status);
    status = confined_with("4", port_a, "--listen", "loopback", "unix", TEMP_SOCKET);
    check(status == EACCES, "agent-other-unix-in-temp-root-refused", "abi %ld exit %d", abi, status);
    /* Abstract names: the cage's own from ABI 6 (where Landlock scopes
     * them), another program's never. The connector connects for the
     * cage with the address it read, so a thread that flips the address
     * to a path in between reaches nothing. */
    status = confined_with("4", port_a, "--listen", "loopback", "own-abstract", "rv-kernel-e2e-own");
    check(status == (abi >= 6 ? 0 : EACCES), "agent-own-abstract-by-abi", "abi %ld exit %d", abi, status);
    status = confined_with("4", port_a, "--listen", "loopback", "abstract", ABSTRACT_SOCKET);
    check(status == EACCES, "agent-other-abstract-refused", "abi %ld exit %d", abi, status);
    status = confined_with("4", port_a, "--listen", "loopback", "flip", UNIX_SOCKET);
    check(status == 120, "agent-unix-flip-never-reaches-outside", "abi %ld exit %d", abi, status);
    /* Signals outside the cage are refused on every ABI: by the
     * connector below 6, by Landlock's scope from it. */
    status = confined_with("4", port_a, "--listen", "loopback", "signal", "1");
    check(status == EPERM, "agent-signal-outside-refused-every-abi", "abi %ld exit %d", abi, status);
    {
        char number[16];
        int alive;
        pid_t target = fork();
        if (target == 0) {
            for (;;) {
                pause();
            }
        }
        snprintf(number, sizeof(number), "%d", (int)target);
        status = confined_with("4", port_a, "--listen", "loopback", "owner-signal", number);
        usleep(100000);
        alive = waitpid(target, NULL, WNOHANG) == 0;
        check(alive && status == (abi >= 6 ? 0 : EPERM), "agent-owner-signal-outside-refused-every-abi",
            "abi %ld exit %d alive %d", abi, status, alive);
        if (alive) {
            uncaged("owner-signal", number);
            usleep(100000);
            check(waitpid(target, NULL, WNOHANG) == target, "agent-owner-signal-kills-uncaged", "abi %ld", abi);
        }
    }
    /* A box: rv's proxy and its secrets gateway, and an end that no
     * process of the cage outlives (Sources/RVIsolation/proxy_connector.c). */
    {
        char told[64];
        char left[32] = "";
        int fd;
        status = boxed(port_a, port_b, "aa11", "tcp", port_a, told, sizeof(told));
        check(status == 0, "box-first-port-allowed", "abi %ld exit %d", abi, status);
        status = boxed(port_a, port_b, "aa11", "tcp", port_b, told, sizeof(told));
        check(status == 0, "box-second-port-allowed", "abi %ld exit %d", abi, status);
        check(strcmp(told, "aa11aa11") == 0, "box-says-when-it-is-over", "abi %ld told %s", abi, told);
        status = boxed(port_a, port_b, "aa11", "leave", SCRATCH "/left", told, sizeof(told));
        check(status == 7, "box-exit-status", "abi %ld exit %d", abi, status);
        fd = open(SCRATCH "/left", O_RDONLY);
        check(fd >= 0 && read(fd, left, sizeof(left) - 1) == 8 && atoi(left) > 1 && kill(atoi(left), 0) != 0
                && errno == ESRCH && strcmp(told, "aa11aa11") == 0,
            "box-ends-what-its-agent-left", "abi %ld pid %s told %s", abi, left, told);
        close(fd);
        status = boxed(port_a, port_b, "aa11", "mode", OUTSIDE "/seed.txt", told, sizeof(told));
        check(status == EACCES, "box-mode-outside-refused", "abi %ld exit %d", abi, status);
        status = boxed(port_a, port_b, "aa11", "mode", SCRATCH "/left", told, sizeof(told));
        check(status == 0, "box-mode-inside-allowed", "abi %ld exit %d", abi, status);
        status = boxed(port_a, port_b, "aa11", "namespace", "user", told, sizeof(told));
        check(status == EPERM && uncaged("namespace", "user") == 0, "box-namespace-refused", "abi %ld exit %d", abi,
            status);
    }
    /* An MCP server with placeholders: rv's proxy and its secrets gateway. */
    status = confined_with("4", port_a, "--tcp", port_b, "tcp", port_a);
    check(status == 0, "confine-first-of-two-ports-allowed", "abi %ld exit %d", abi, status);
    status = confined_with("4", port_a, "--tcp", port_b, "tcp", port_b);
    check(status == 0, "confine-second-port-allowed", "abi %ld exit %d", abi, status);
    status = confined_with("4", port_a, "--tcp", port_a, "write", SCRATCH "/port-twice-ran");
    check(status == ESTABLISH_FAILED && !exists(SCRATCH "/port-twice-ran"), "confine-port-twice-refused", "exit %d",
        status);
    status = confined_with("4", NULL, "--listen", "loopback", "write", SCRATCH "/listen-without-port");
    check(status == ESTABLISH_FAILED && !exists(SCRATCH "/listen-without-port"), "agent-listen-needs-a-port",
        "exit %d", status);

    /* The ways onto the network that Landlock's TCP rules do not cover.
     * Each works here outside the cage; the socket filter refuses each
     * inside it, with no port and with one. */
    {
        static const char *const routes[] = { "mptcp", "tfo", "mptcp-tfo", "listen", "udp", "uring" };
        char name[64];
        size_t index;
        for (index = 0; index < sizeof(routes) / sizeof(routes[0]); index++) {
            const char *route = routes[index];
            int refusal = strcmp(route, "uring") == 0 ? ENOSYS : EACCES;
            int outside = uncaged(route, port_b);
            int inside = confined("4", NULL, route, port_b);
            int beside = confined("4", port_a, route, port_b);
            printf("rv-kernel-e2e: INFO route %s abi=%ld outside=%d caged=%d caged-with-port=%d\n", route, abi, outside,
                inside, beside);
            snprintf(name, sizeof(name), "confine-%s-works-outside-the-cage", route);
            check(outside == 0, name, "abi %ld exit %d", abi, outside);
            snprintf(name, sizeof(name), "confine-%s-refused", route);
            check(inside == refusal, name, "abi %ld exit %d", abi, inside);
            snprintf(name, sizeof(name), "confine-%s-refused-with-a-port", route);
            check(beside == refusal, name, "abi %ld exit %d", abi, beside);
        }
    }
}

static void console_fallback(void) {
    int fd = open("/dev/console", O_WRONLY);
    if (fd < 0 && mknod("/dev/console", S_IFCHR | 0600, makedev(5, 1)) == 0) {
        fd = open("/dev/console", O_WRONLY);
    }
    if (fd >= 0 && fd != 1) {
        dup2(fd, 1);
        close(fd);
    }
}

static long expected_abi(void) {
    char line[4096];
    char *found;
    ssize_t size;
    int fd = open("/proc/cmdline", O_RDONLY);
    if (fd < 0) {
        return -1;
    }
    size = read(fd, line, sizeof(line) - 1);
    close(fd);
    if (size <= 0) {
        return -1;
    }
    line[size] = '\0';
    found = strstr(line, "rv.expect_abi=");
    if (found == NULL) {
        return -1;
    }
    return strtol(found + strlen("rv.expect_abi="), NULL, 10);
}

static int setup(void) {
    int console;
    mkdir("/dev", 0755);
    mkdir("/proc", 0755);
    mkdir(ROOT, 0755);
    if (mount("devtmpfs", "/dev", "devtmpfs", 0, NULL) != 0) {
        return 0;
    }
    console = open("/dev/console", O_RDWR);
    if (console < 0) {
        return 0;
    }
    dup2(console, 0);
    dup2(console, 1);
    dup2(console, 2);
    if (console > 2) {
        close(console);
    }
    if (mount("proc", "/proc", "proc", 0, NULL) != 0
        || mount("tmpfs", ROOT, "tmpfs", 0, "mode=0755") != 0) {
        return 0;
    }
    return mkdir(WORKSPACE, 0755) == 0
        && mkdir(OUTSIDE, 0755) == 0
        && symlink(WORKSPACE, ROOT "/workspace-link") == 0
        && symlink(OUTSIDE "/via-link.txt", WORKSPACE "/escape") == 0
        && copy_file(SELF, INNER, 0755)
        && copy_file(VMM_PROBE, VMM_INNER, 0755)
        && mkdir(VMM_FOLDER, 0755) == 0
        && seed(VMM_DISK, "disk\n")
        && seed(OUTSIDE "/seed.txt", "keep-me\n")
        && seed(WORKSPACE "/note.txt", "inside-note\n");
}

static void finish(long abi, const char *kernel) {
    say("rv-kernel-e2e-result: %s checks=%d failures=%d abi=%ld kernel=%s\n",
        failures == 0 && checks > 0 ? "PASS" : "FAIL", checks, failures, abi, kernel);
    sync();
    reboot(RB_POWER_OFF);
    /* Unreachable unless power-off failed: PID 1 exiting panics the kernel,
     * and panic=-1 with QEMU -no-reboot ends the VM either way. */
    _exit(1);
}

int main(int argc, char **argv) {
    struct utsname uts;
    long expected;
    long live;
    int live_errno;

    if (argc >= 2 && strcmp(argv[1], "probe") == 0) {
        return probe(argc, argv);
    }
    if (getpid() != 1) {
        fprintf(stderr, "guest-init: must run as PID 1 inside the e2e guest\n");
        return 2;
    }
    if (uname(&uts) != 0) {
        strcpy(uts.release, "unknown");
    }
    if (!setup()) {
        int setup_errno = errno;
        if (fcntl(1, F_GETFD) < 0) {
            console_fallback();
        }
        say("rv-kernel-e2e: FAIL setup: errno %d\n", setup_errno);
        failures++;
        finish(-1, uts.release);
    }

    errno = 0;
    live = syscall(SYS_landlock_create_ruleset, NULL, (size_t)0, 1u);
    live_errno = live < 0 ? errno : 0;
    expected = expected_abi();
    say("rv-kernel-e2e: kernel=%s landlock_abi=%ld errno=%d expected_abi=%ld\n",
        uts.release, live, live_errno, expected);
    if (expected < 0) {
        check(0, "expected-abi-on-cmdline", "rv.expect_abi= missing");
        finish(live, uts.release);
    }
    if (expected == 0) {
        check(live < 0 && (live_errno == ENOSYS || live_errno == EOPNOTSUPP),
            "kernel-has-no-landlock", "abi %ld errno %d", live, live_errno);
    } else {
        check(live == expected, "kernel-landlock-abi-matches-lane",
            "live abi %ld errno %d, lane expects %ld", live, live_errno, expected);
    }

    if (live >= 3) {
        argv_lock_cases();
        enforcement_cases();
    } else {
        refusal_cases();
    }
    if (live >= 4) {
        confine_cases(live);
        vmm_cases(live);
    } else {
        confine_refusal_cases();
    }
    finish(live, uts.release);
    return 1;
}
