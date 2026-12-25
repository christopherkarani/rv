/*
 * What the agent cage's tests run inside it (agent_cage_test.sh). One
 * operation per run; the exit status is 0 when it worked and the errno
 * when it did not, so the test reads the kernel's (or the connector's)
 * answer directly.
 *
 *   write PATH          create PATH
 *   read PATH           open PATH for reading
 *   connect PORT        TCP connect to 127.0.0.1:PORT
 *   connect6 PORT       TCP connect to [::1]:PORT
 *   serve ADDRESS       bind ADDRESS:0 (IPv4), listen, connect to the
 *                       port it got, accept, pass one byte; exit 0 when
 *                       the byte arrived and the bound address is loopback
 *   serve6              the same on [::]:0 over IPv6
 *   bind ADDRESS        bind ADDRESS:0 (IPv4) only
 *   listen-unbound      listen on a socket never bound
 *   reuseport           set SO_REUSEPORT
 *   udp                 make a UDP socket
 *   pty                 open a new terminal pair and read its settings
 *   pty-child           open a new terminal pair, and its other end in a
 *                       child that has closed the first; what one end is
 *                       told comes out at the other
 *   pty-library         the same by openpty(), and by /dev/pts's name
 *                       without close-on-exec, which must stay off
 *   terminal FILE       (not caged) make a terminal, write its name to
 *                       FILE, and type into it for ever
 *   terminal-open PATH  open the terminal PATH for reading and writing, for
 *                       each alone, and by openat2
 *   terminal-run WORDS...  (not caged) run WORDS on a terminal of its own,
 *                       and exit as it did
 *   own-terminal        open the terminal of standard input by its name,
 *                       and by /dev/tty
 *   unix-serve PATH     listen on a Unix socket at PATH, connect to it,
 *                       accept, pass one byte
 *   unix-connect PATH   connect to the Unix socket at PATH
 *   unix-outside PATH   (not caged) listen on a Unix socket at PATH, accept
 *                       forever
 *   unix-serve-abstract NAME  unix-serve on the abstract name NAME, with a
 *                       non-blocking client that must stay non-blocking
 *   unix-connect-abstract NAME  connect to the abstract name NAME
 *   unix-outside-abstract NAME  (not caged) unix-outside on an abstract name
 *   unix-flip PATH      connect again and again to an address whose first
 *                       byte another thread flips between NUL (abstract)
 *                       and PATH's own: exit 0 if one connect ever reached
 *                       the socket at PATH, 210 if none did
 *   pidfd-signal PID    pidfd_send_signal(pidfd_open(PID), 0)
 *   pidfd-signal-child  start a child, SIGKILL it through a pidfd, reap it
 *   pidfd-flip PID      send SIGUSR1 again and again through one descriptor
 *                       number that another thread keeps pointing at a
 *                       child's pidfd, then at PID's; exit 0
 *   catcher FILE        (not caged) create FILE.ready, then FILE on SIGUSR1
 *   signal PID          kill(PID, 0)
 *   owner-signal PID    make PID the one a socket's signals go to, by
 *                       F_SETOWN: exit 0 or the errno
 *   owner-signal-own    the same with itself, with its group and with
 *                       nobody, then the ways that name the process in
 *                       memory: exit 0 when only those were refused
 *   signal-group        kill(0, 0): this process's group
 *   signal-everyone     kill(-1, 0)
 *   signal-child        start a child, SIGKILL it, reap it
 *   signal-orphan       leave a grandchild orphaned, then SIGKILL it
 *   setpgid-group       move into a group of its own, then kill(0, 0)
 *   no-descriptors      exit 0 when nothing above standard error is open
 *   leave FILE          leave a process behind that has a session of its
 *                       own and ignores SIGTERM and SIGHUP; its pid is in
 *                       FILE. Exit 7
 *   stay FILE           the same, then stay too, ignoring both signals
 *   hop FILE            leave processes behind that hop: each starts one
 *                       in its place, in a new session, and exits. Exit 7
 *   box HOW OUT HELPER WORDS...  (not caged) what rv's host does for a box:
 *                       run HELPER WORDS with descriptors 3 to 5, collect
 *                       in OUT what it writes to descriptor 3, exit as it
 *                       did (128 + signal). HOW: `wait`; or, once FILE
 *                       is there, `term=FILE` or `hup=FILE` to send it
 *                       that signal, and `gone=FILE` to stop reading, as
 *                       when rv dies
 *   kernel WHAT         use a part of the kernel a box does without, as
 *                       WHAT names it: unshare-user (and -net, -time),
 *                       clone-user, clone3, setns, bpf, perf, userfaultfd,
 *                       add-key, request-key, keyctl, log, fanotify, shm,
 *                       sem, msg, mq, limits (of its parent) or old-times
 *   own-limits          read its own limits by the call `kernel limits` uses
 *   mode PATH           make PATH's mode 0640 by every route: chmod, chmod
 *                       relative to a folder and to the current one, chmod
 *                       of a descriptor's name in /proc. Exit 0 when each
 *                       worked, the errno all of them had, or 208
 *   mode-one PATH       chmod it to 0640, once
 *   mode-open PATH      open PATH for reading, then fchmod it to 0640
 *   mode-missing PATH   chmod of PATH, which is not there, and of no path
 *                       at all: exit 0 when the kernel's errors came back
 *   mode-flip PATH IN   chmod again and again of a path another thread
 *                       flips between PATH and IN (the same length); exit 0
 *   times PATH          set PATH's times by every route, as `mode` does
 *   times-open PATH     open PATH for reading, then set its times to now
 *   watch PATH          watch the folder PATH: exit 0 when a file made in
 *                       it was heard of, or the errno
 *   watch-only PATH     watch PATH, and make nothing
 *   owner PATH ID       chown PATH to group ID, by every route
 *   attribute PATH      write an extended attribute on PATH
 *   threads             start a thread and a child, and wait for both
 *   outside PORTFILE    (not caged) listen on 127.0.0.1:0, write the port
 *                       to PORTFILE, accept forever
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <pthread.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <termios.h>
#include <signal.h>
#include <poll.h>
#include <pty.h>
#include <sys/inotify.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <time.h>
#include <sys/wait.h>
#include <unistd.h>

static int fail(void) { return errno == 0 ? 255 : errno; }

static int connect_to(int family, const char *port_text) {
    int sock = socket(family, SOCK_STREAM, 0);
    if (sock < 0) return fail();
    if (family == AF_INET) {
        struct sockaddr_in to = { .sin_family = AF_INET, .sin_port = htons((unsigned short)atoi(port_text)) };
        to.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (connect(sock, (struct sockaddr *)&to, sizeof(to)) != 0) return fail();
    } else {
        struct sockaddr_in6 to = { .sin6_family = AF_INET6, .sin6_port = htons((unsigned short)atoi(port_text)) };
        to.sin6_addr = in6addr_loopback;
        if (connect(sock, (struct sockaddr *)&to, sizeof(to)) != 0) return fail();
    }
    return 0;
}

static int serve(int family, const char *address) {
    struct sockaddr_storage bound;
    socklen_t size = sizeof(bound);
    int server = socket(family, SOCK_STREAM, 0);
    int client;
    int accepted;
    char byte = 0;
    unsigned short port;
    int loopback;

    if (server < 0) return fail();
    if (family == AF_INET) {
        struct sockaddr_in at = { .sin_family = AF_INET };
        inet_pton(AF_INET, address, &at.sin_addr);
        if (bind(server, (struct sockaddr *)&at, sizeof(at)) != 0) return fail();
    } else {
        struct sockaddr_in6 at = { .sin6_family = AF_INET6 };
        at.sin6_addr = in6addr_any;
        if (bind(server, (struct sockaddr *)&at, sizeof(at)) != 0) return fail();
    }
    if (listen(server, 4) != 0) return fail();
    if (getsockname(server, (struct sockaddr *)&bound, &size) != 0) return fail();
    if (family == AF_INET) {
        struct sockaddr_in *at = (struct sockaddr_in *)&bound;
        port = ntohs(at->sin_port);
        loopback = (ntohl(at->sin_addr.s_addr) >> 24) == 127;
    } else {
        struct sockaddr_in6 *at = (struct sockaddr_in6 *)&bound;
        port = ntohs(at->sin6_port);
        loopback = IN6_IS_ADDR_LOOPBACK(&at->sin6_addr);
    }
    if (!loopback) return 200;
    client = socket(family, SOCK_STREAM, 0);
    if (client < 0) return fail();
    if (family == AF_INET) {
        struct sockaddr_in to = { .sin_family = AF_INET, .sin_port = htons(port) };
        to.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (connect(client, (struct sockaddr *)&to, sizeof(to)) != 0) return fail();
    } else {
        struct sockaddr_in6 to = { .sin6_family = AF_INET6, .sin6_port = htons(port) };
        to.sin6_addr = in6addr_loopback;
        if (connect(client, (struct sockaddr *)&to, sizeof(to)) != 0) return fail();
    }
    accepted = accept(server, NULL, NULL);
    if (accepted < 0) return fail();
    if (write(client, "x", 1) != 1 || read(accepted, &byte, 1) != 1) return fail();
    return byte == 'x' ? 0 : 201;
}

static struct sockaddr_un unix_address(const char *path) {
    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    strncpy(address.sun_path, path, sizeof(address.sun_path) - 1);
    return address;
}

/* An abstract address for NAME, and its length. */
static socklen_t abstract_address(const char *name, struct sockaddr_un *address) {
    memset(address, 0, sizeof(*address));
    address->sun_family = AF_UNIX;
    strncpy(address->sun_path + 1, name, sizeof(address->sun_path) - 2);
    return (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + strlen(name));
}

static struct sockaddr_un flipped;
static volatile int flipping = 1;
static char flip_byte;

static void *flip_address(void *unused) {
    (void)unused;
    while (flipping) {
        /* volatile: the first store is not dead to the other thread. */
        ((volatile char *)flipped.sun_path)[0] = '\0';
        ((volatile char *)flipped.sun_path)[0] = flip_byte;
    }
    return NULL;
}

static int pidfd_open_of(pid_t pid) { return (int)syscall(SYS_pidfd_open, pid, 0u); }
static int pidfd_signal(int fd, int number) { return (int)syscall(SYS_pidfd_send_signal, fd, number, NULL, 0u); }

static int flip_number;
static int flip_child_pidfd;
static int flip_outside_pidfd;

static void *flip_pidfd(void *unused) {
    (void)unused;
    while (flipping) {
        dup2(flip_child_pidfd, flip_number);
        dup2(flip_outside_pidfd, flip_number);
    }
    return NULL;
}

static const char *catcher_file;
static void caught(int number) {
    (void)number;
    close(open(catcher_file, O_WRONLY | O_CREAT, 0600));
}

/* Leaves `count` processes behind, each in a session of its own and deaf
 * to SIGTERM and SIGHUP; with `hop` each is soon another process. The
 * first one's pid is in FILE. */
static int leave_behind(const char *path, int count, int hop) {
    int made;
    int hops;
    for (made = 0; made < count; made++) {
        pid_t child = fork();
        if (child < 0) return fail();
        if (child == 0) {
            if (fork() != 0) _exit(0);
            setsid();
            signal(SIGTERM, SIG_IGN);
            signal(SIGHUP, SIG_IGN);
            if (made == 0) {
                char partial[4096];
                FILE *file;
                snprintf(partial, sizeof(partial), "%s.partial", path);
                file = fopen(partial, "w");
                if (file != NULL) {
                    fprintf(file, "%d", (int)getpid());
                    fclose(file);
                    rename(partial, path);
                }
            }
            /* None outlives a helper that ends nothing for long, and the
             * hops are few: where nobody waits for the dead (a container
             * without an init) each one keeps its pid. */
            for (hops = 0; hop && hops < 1000; hops++) {
                if (fork() != 0) _exit(0);
                setsid();
                usleep(500);
            }
            alarm(20);
            for (;;) pause();
        }
        while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {}
    }
    for (made = 0; made < 500 && access(path, F_OK) != 0; made++) usleep(10000);
    return access(path, F_OK) == 0 ? 7 : fail();
}

/* `box HOW OUT HELPER WORDS...` */
static int watch_box(char **argv) {
    const char *how = argv[2];
    int out = open(argv[3], O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    int told[2];
    int number;
    int status;
    char bytes[256];
    ssize_t count;
    pid_t helper;

    if (out < 0 || pipe(told) != 0) return fail();
    helper = fork();
    if (helper < 0) return fail();
    if (helper == 0) {
        int null = open("/dev/null", O_RDWR);
        int from = fcntl(told[1], F_DUPFD, 16);
        if (null < 0 || from < 0 || dup2(from, 3) < 0) _exit(125);
        for (number = 4; number <= 5; number++) {
            if (dup2(null, number) < 0) _exit(125);
        }
        closefrom(6);
        execv(argv[4], &argv[4]);
        _exit(126);
    }
    close(told[1]);
    count = read(told[0], bytes, sizeof(bytes));
    if (count > 0 && write(out, bytes, (size_t)count) != count) return fail();
    if (count > 0 && strchr(how, '=') != NULL) {
        for (number = 0; number < 500 && access(strchr(how, '=') + 1, F_OK) != 0; number++) usleep(10000);
    }
    if (strncmp(how, "gone=", 5) == 0) {
        close(told[0]);
    } else {
        if (strncmp(how, "term=", 5) == 0) kill(helper, SIGTERM);
        if (strncmp(how, "hup=", 4) == 0) kill(helper, SIGHUP);
        while ((count = read(told[0], bytes, sizeof(bytes))) > 0) {
            if (write(out, bytes, (size_t)count) != count) return fail();
        }
    }
    if (waitpid(helper, &status, 0) != helper) return fail();
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

static int no_descriptors(void) {
    int number;
    for (number = 3; number < 1024; number++) {
        if (fcntl(number, F_GETFD) >= 0) return number;
    }
    return 0;
}

/* One errno for several routes to the same end: 0 when every one worked,
 * the errno when every one failed alike, 208 otherwise. */
static int agree(const int *results, int count) {
    int index;
    for (index = 1; index < count; index++) {
        if (results[index] != results[0]) {
            fprintf(stderr, "route %d: %d, route 0: %d\n", index, results[index], results[0]);
            return 208;
        }
    }
    return results[0];
}

static int got(long result) {
    return result == 0 ? 0 : errno;
}

/* The folder of `path`, held open, and the name in it. */
static int parent_of(const char *path, char *folder, size_t size, const char **name) {
    const char *slash = strrchr(path, '/');
    snprintf(folder, size, "%.*s", (int)(slash - path), path);
    *name = slash + 1;
    return open(folder, O_PATH | O_DIRECTORY | O_CLOEXEC);
}

static int change_mode(const char *path) {
    char folder[4096];
    char own[64];
    const char *name;
    int results[7];
    int file = open(path, O_PATH | O_CLOEXEC);
    int base = parent_of(path, folder, sizeof(folder), &name);
    if (file < 0 || base < 0) return 206;
    snprintf(own, sizeof(own), "/proc/self/fd/%d", file);
    results[0] = got(chmod(path, 0640));
    results[1] = got(syscall(SYS_fchmodat, AT_FDCWD, path, 0640));
    results[2] = got(syscall(SYS_fchmodat, base, name, 0640));
    results[3] = got(syscall(452 /* fchmodat2 */, base, name, 0640, AT_SYMLINK_NOFOLLOW));
    results[4] = got(syscall(452, file, "", 0640, AT_EMPTY_PATH));
    results[5] = got(chmod(own, 0640));
    if (chdir(folder) != 0) return 206;
    results[6] = got(chmod(name, 0640));
    return agree(results, 7);
}

static int change_times(const char *path) {
    const struct timespec times[2] = { { 86400, 0 }, { 86400, 5 } };
    struct stat info;
    char folder[4096];
    char own[64];
    const char *name;
    int results[5];
    int file = open(path, O_PATH | O_CLOEXEC);
    int base = parent_of(path, folder, sizeof(folder), &name);
    int result;
    if (file < 0 || base < 0) return 206;
    snprintf(own, sizeof(own), "/proc/self/fd/%d", file);
    results[0] = got(utimensat(AT_FDCWD, path, NULL, 0));
    results[1] = got(utimensat(base, name, NULL, AT_SYMLINK_NOFOLLOW));
    results[2] = got(syscall(SYS_utimensat, file, "", NULL, AT_EMPTY_PATH));
    results[3] = got(utimensat(AT_FDCWD, own, NULL, 0));
    results[4] = got(utimensat(AT_FDCWD, path, times, 0));
    result = agree(results, 5);
    if (result != 0) return result;
    return stat(path, &info) == 0 && info.st_mtim.tv_sec == 86400 && info.st_mtim.tv_nsec == 5 ? 0 : 209;
}

static int watch(const char *path, int only) {
    char text[4096];
    char event[4096];
    struct pollfd ready;
    int watches = inotify_init1(IN_CLOEXEC);
    int number = watches < 0 ? -1 : inotify_add_watch(watches, path, IN_CREATE);
    if (number < 0) return fail();
    if (only) return 0;
    snprintf(text, sizeof(text), "%s/heard", path);
    unlink(text);
    if (open(text, O_WRONLY | O_CREAT, 0600) < 0) return fail();
    ready.fd = watches;
    ready.events = POLLIN;
    if (poll(&ready, 1, 2000) != 1 || read(watches, event, sizeof(event)) <= 0) return 210;
    return ((struct inotify_event *)event)->wd == number ? 0 : 211;
}

static char flipped_path[4096];
static const char *flip_to[2];
static void *flip_path(void *unused) {
    size_t length = strlen(flip_to[0]) + 1;
    for (;;) {
        memcpy(flipped_path, flip_to[0], length);
        memcpy(flipped_path, flip_to[1], length);
    }
    return unused;
}

static void *answer(void *unused) {
    return unused;
}

/* One use of a part of the kernel that `--box` keeps out of reach. The
 * calls that would work are given what they need, so 0 means it is open. */
static int kernel_part(const char *what) {
    long made = -1;
    errno = 0;
    if (strcmp(what, "unshare-user") == 0) made = syscall(SYS_unshare, CLONE_NEWUSER);
    else if (strcmp(what, "unshare-net") == 0) made = syscall(SYS_unshare, CLONE_NEWUSER | CLONE_NEWNET);
    else if (strcmp(what, "unshare-time") == 0) made = syscall(SYS_unshare, 0x80);
    else if (strcmp(what, "clone-user") == 0) {
        made = syscall(SYS_clone, (unsigned long)(CLONE_NEWUSER | SIGCHLD), 0UL, 0UL, 0UL, 0UL);
        if (made == 0) _exit(0);
    } else if (strcmp(what, "clone3") == 0) {
        made = syscall(435, NULL, 0UL);
    } else if (strcmp(what, "setns") == 0) {
        int own = open("/proc/self/ns/user", O_RDONLY | O_CLOEXEC);
        if (own < 0) return 206;
        made = syscall(SYS_setns, own, 0);
    } else if (strcmp(what, "bpf") == 0) {
        made = syscall(SYS_bpf, 0, NULL, 0U);
    } else if (strcmp(what, "perf") == 0) {
        made = syscall(SYS_perf_event_open, NULL, 0, -1, -1, 0UL);
    } else if (strcmp(what, "userfaultfd") == 0) {
        made = syscall(SYS_userfaultfd, O_CLOEXEC);
    } else if (strcmp(what, "add-key") == 0) {
        made = syscall(SYS_add_key, "user", "rv-probe", "x", 1UL, -2);
    } else if (strcmp(what, "request-key") == 0) {
        made = syscall(SYS_request_key, "user", "rv-probe-missing", NULL, 0);
    } else if (strcmp(what, "keyctl") == 0) {
        made = syscall(SYS_keyctl, 0, -2, 0, 0, 0);
    } else if (strcmp(what, "log") == 0) {
        made = syscall(SYS_syslog, 10 /* the size of the buffer */, NULL, 0);
    } else if (strcmp(what, "fanotify") == 0) {
        made = syscall(SYS_fanotify_init, 0x200 /* names */, 0);
    } else if (strcmp(what, "shm") == 0) {
        made = syscall(SYS_shmget, 0, 4096UL, 0600);
    } else if (strcmp(what, "sem") == 0) {
        made = syscall(SYS_semget, 0, 1, 0600);
    } else if (strcmp(what, "msg") == 0) {
        made = syscall(SYS_msgget, 0, 0600);
    } else if (strcmp(what, "mq") == 0) {
        made = syscall(SYS_mq_open, "rv-probe", O_RDWR | O_CREAT, 0600, NULL);
    } else if (strcmp(what, "limits") == 0) {
        char limit[16];
        made = syscall(SYS_prlimit64, getppid(), 7 /* open files */, NULL, limit);
#ifdef SYS_utimes
    } else if (strcmp(what, "old-times") == 0) {
        made = syscall(SYS_utimes, "/", NULL);
#endif
    } else {
        return 207;
    }
    return made < 0 ? fail() : 0;
}

int main(int argc, char **argv) {
    const char *op = argc > 1 ? argv[1] : "";
    const char *arg = argc > 2 ? argv[2] : "";
    errno = 0;
    if (strcmp(op, "write") == 0) {
        int fd = open(arg, O_WRONLY | O_CREAT | O_TRUNC, 0600);
        return fd < 0 ? fail() : 0;
    }
    if (strcmp(op, "read") == 0) {
        int fd = open(arg, O_RDONLY);
        return fd < 0 ? fail() : 0;
    }
    if (strcmp(op, "connect") == 0) return connect_to(AF_INET, arg);
    if (strcmp(op, "connect6") == 0) return connect_to(AF_INET6, arg);
    if (strcmp(op, "serve") == 0) return serve(AF_INET, arg);
    if (strcmp(op, "serve6") == 0) return serve(AF_INET6, "::");
    if (strcmp(op, "bind") == 0) {
        struct sockaddr_in at = { .sin_family = AF_INET };
        int sock = socket(AF_INET, SOCK_STREAM, 0);
        if (sock < 0) return fail();
        inet_pton(AF_INET, arg, &at.sin_addr);
        return bind(sock, (struct sockaddr *)&at, sizeof(at)) == 0 ? 0 : fail();
    }
    if (strcmp(op, "listen-unbound") == 0) {
        int sock = socket(AF_INET, SOCK_STREAM, 0);
        if (sock < 0) return fail();
        return listen(sock, 1) == 0 ? 0 : fail();
    }
    if (strcmp(op, "reuseport") == 0) {
        int on = 1;
        int sock = socket(AF_INET, SOCK_STREAM, 0);
        if (sock < 0) return fail();
        return setsockopt(sock, SOL_SOCKET, SO_REUSEPORT, &on, sizeof(on)) == 0 ? 0 : fail();
    }
    if (strcmp(op, "box") == 0 && argc > 5) return watch_box(argv);
    if (strcmp(op, "no-descriptors") == 0) return no_descriptors();
    if (strcmp(op, "leave") == 0) return leave_behind(arg, 3, 0);
    if (strcmp(op, "hop") == 0) return leave_behind(arg, 4, 1);
    if (strcmp(op, "stay") == 0) {
        int left;
        signal(SIGTERM, SIG_IGN);
        signal(SIGHUP, SIG_IGN);
        left = leave_behind(arg, 3, 0);
        while (left == 7) pause();
        return left;
    }
    if (strcmp(op, "kernel") == 0) {
        return kernel_part(arg);
    }
    if (strcmp(op, "owner-signal") == 0 || strcmp(op, "owner-signal-own") == 0) {
        int pair[2];
        struct { int type; pid_t pid; } owner = { 1 /* a process */, getpid() };
        int own = getpid();
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0) return 206;
        if (strcmp(op, "owner-signal") == 0) return got(fcntl(pair[0], F_SETOWN, atoi(arg)));
        if (setpgid(0, 0) != 0) return 206;
        if (fcntl(pair[0], F_SETOWN, own) != 0 || fcntl(pair[0], F_GETOWN) != own) return fail();
        if (fcntl(pair[0], F_SETOWN, -own) != 0 || fcntl(pair[0], F_SETOWN, 0) != 0) return fail();
        if (fcntl(pair[0], F_SETOWN, -1) == 0 || errno != EPERM) return 212;
        if (fcntl(pair[0], F_SETOWN_EX, &owner) == 0 || errno != EPERM) return 213;
        if (ioctl(pair[0], 0x8901 /* FIOSETOWN */, &own) == 0 || errno != EPERM) return 214;
        if (ioctl(pair[0], 0x8902 /* SIOCSPGRP */, &own) == 0 || errno != EPERM) return 215;
        return 0;
    }
    if (strcmp(op, "own-limits") == 0) {
        char limit[16];
        return syscall(SYS_prlimit64, 0, 7, NULL, limit) == 0 ? 0 : fail();
    }
    if (strcmp(op, "mode") == 0) {
        return change_mode(arg);
    }
    if (strcmp(op, "times") == 0) {
        return change_times(arg);
    }
    if (strcmp(op, "mode-one") == 0) {
        return got(chmod(arg, 0640));
    }
    if (strcmp(op, "mode-open") == 0 || strcmp(op, "times-open") == 0) {
        int file = open(arg, O_RDONLY | O_CLOEXEC);
        if (file < 0) return 206;
        return got(strcmp(op, "mode-open") == 0 ? fchmod(file, 0640) : futimens(file, NULL));
    }
    if (strcmp(op, "mode-missing") == 0) {
        static char longest[8192];
        memset(longest, 'x', sizeof(longest) - 1);
        if (chmod(arg, 0640) == 0 || errno != ENOENT) return 212;
        if (chmod("", 0640) == 0 || errno != ENOENT) return 213;
        if (chmod(longest, 0640) == 0 || errno != ENAMETOOLONG) return 214;
        if (syscall(SYS_fchmodat, AT_FDCWD, NULL, 0640) == 0 || errno != EFAULT) return 215;
        if (syscall(SYS_fchmodat, 777, "x", 0640) == 0 || errno != EBADF) return 216;
        if (fchmod(777, 0640) == 0 || errno != EBADF) return 217;
        if (syscall(452, AT_FDCWD, arg, 0640, 0x4000) == 0 || errno != EINVAL) return 218;
        return 0;
    }
    if (strcmp(op, "mode-flip") == 0) {
        pthread_t flipper;
        int attempt;
        if (argc < 4 || strlen(arg) != strlen(argv[3])) return 207;
        flip_to[0] = arg;
        flip_to[1] = argv[3];
        strcpy(flipped_path, arg);
        if (pthread_create(&flipper, NULL, flip_path, NULL) != 0) return fail();
        for (attempt = 0; attempt < 4000; attempt++) chmod(flipped_path, 0640);
        return 0;
    }
    if (strcmp(op, "watch") == 0 || strcmp(op, "watch-only") == 0) {
        return watch(arg, strcmp(op, "watch-only") == 0);
    }
    if (strcmp(op, "owner") == 0) {
        int results[4];
        int file = open(arg, O_PATH | O_CLOEXEC);
        gid_t group = argc < 4 ? (gid_t)-1 : (gid_t)atoi(argv[3]);
        if (file < 0) return 206;
        results[0] = got(chown(arg, (uid_t)-1, group));
        results[1] = got(lchown(arg, geteuid(), group));
        results[2] = got(fchownat(file, "", (uid_t)-1, group, AT_EMPTY_PATH));
        file = open(arg, O_RDONLY | O_CLOEXEC);
        results[3] = file < 0 ? results[0] : got(fchown(file, (uid_t)-1, group));
        return agree(results, 4);
    }
    if (strcmp(op, "attribute") == 0) {
        return got(setxattr(arg, "user.rv-probe", "x", 1, 0));
    }
    if (strcmp(op, "threads") == 0) {
        pthread_t thread;
        int status = 0;
        pid_t child;
        if (pthread_create(&thread, NULL, answer, NULL) != 0) return fail();
        if (pthread_join(thread, NULL) != 0) return fail();
        child = fork();
        if (child < 0) return fail();
        if (child == 0) _exit(0);
        return waitpid(child, &status, 0) == child && status == 0 ? 0 : 205;
    }
    if (strcmp(op, "udp") == 0) {
        return socket(AF_INET, SOCK_DGRAM, 0) < 0 ? fail() : 0;
    }
    if (strcmp(op, "pty") == 0) {
        struct termios settings;
        int master = posix_openpt(O_RDWR | O_NOCTTY);
        int slave;
        if (master < 0 || grantpt(master) != 0 || unlockpt(master) != 0) return fail();
        slave = open(ptsname(master), O_RDWR | O_NOCTTY);
        if (slave < 0) return fail();
        return tcgetattr(slave, &settings) == 0 ? 0 : fail();
    }
    if (strcmp(op, "pty-child") == 0) {
        char name[64];
        char text[8] = "";
        int status = 0;
        int back[2];
        int master = posix_openpt(O_RDWR | O_NOCTTY);
        pid_t child;
        if (master < 0 || unlockpt(master) != 0 || ptsname_r(master, name, sizeof(name)) != 0) return fail();
        if (pipe(back) != 0) return 206;
        child = fork();
        if (child == 0) {
            int slave;
            close(master);
            slave = open(name, O_RDWR | O_NOCTTY | O_CLOEXEC);
            if (slave < 0) _exit(fail());
            if ((fcntl(slave, F_GETFD) & FD_CLOEXEC) == 0 || !isatty(slave)) _exit(212);
            if (write(back[1], "r", 1) != 1 || read(slave, text, 3) != 3) _exit(213);
            _exit(memcmp(text, "ok\n", 3) == 0 ? 0 : 214);
        }
        close(back[1]);
        if (read(back[0], text, 1) == 1 && write(master, "ok\n", 3) != 3) return 215;
        return waitpid(child, &status, 0) == child && WIFEXITED(status) ? WEXITSTATUS(status) : 216;
    }
    if (strcmp(op, "pty-library") == 0) {
        char name[64];
        int master;
        int slave;
        int again;
        if (openpty(&master, &slave, name, NULL, NULL) != 0) return fail();
        again = open(name, O_RDWR | O_NOCTTY);
        if (again < 0) return fail();
        return isatty(slave) && isatty(again) && (fcntl(again, F_GETFD) & FD_CLOEXEC) == 0 ? 0 : 212;
    }
    if (strcmp(op, "terminal") == 0) {
        char name[64];
        int out;
        int master;
        int slave;
        if (openpty(&master, &slave, name, NULL, NULL) != 0) return fail();
        out = open(arg, O_WRONLY | O_CREAT | O_TRUNC, 0600);
        if (out < 0 || write(out, name, strlen(name)) < 0) return fail();
        close(out);
        for (;;) {
            if (write(master, "secret\n", 7) < 0) return fail();
            tcflush(slave, TCIFLUSH);
            usleep(100000);
        }
    }
    if (strcmp(op, "terminal-open") == 0) {
        struct { unsigned long long flags, mode, resolve; } how = { O_RDWR | O_NOCTTY, 0, 0 };
        int results[6];
        results[0] = got(open(arg, O_RDWR | O_NOCTTY) < 0 ? -1 : 0);
        results[1] = got(open(arg, O_RDWR) < 0 ? -1 : 0);
        results[2] = got(open(arg, O_RDONLY | O_NOCTTY) < 0 ? -1 : 0);
        results[3] = got(open(arg, O_WRONLY | O_NOCTTY) < 0 ? -1 : 0);
        results[4] = got(syscall(437 /* openat2 */, AT_FDCWD, arg, &how, sizeof(how)) < 0 ? -1 : 0);
        results[5] = got(openat(open("/dev", O_PATH), arg + 5, O_RDWR | O_NOCTTY) < 0 ? -1 : 0);
        return agree(results, 6);
    }
    if (strcmp(op, "terminal-run") == 0) {
        char text[256];
        int master;
        int status;
        pid_t child = forkpty(&master, NULL, NULL, NULL);
        if (child < 0) return fail();
        if (child == 0) {
            execv(argv[2], &argv[2]);
            _exit(126);
        }
        while (read(master, text, sizeof(text)) > 0) {}
        return waitpid(child, &status, 0) == child && WIFEXITED(status) ? WEXITSTATUS(status) : 216;
    }
    if (strcmp(op, "own-terminal") == 0) {
        struct termios settings;
        const char *name = ttyname(STDIN_FILENO);
        int own = name == NULL ? -1 : open(name, O_RDWR);
        int tty = open("/dev/tty", O_RDWR);
        if (own < 0 || tty < 0) return fail();
        return tcgetattr(own, &settings) == 0 && tcgetattr(tty, &settings) == 0 ? 0 : fail();
    }
    if (strcmp(op, "unix-serve") == 0 || strcmp(op, "unix-outside") == 0) {
        struct sockaddr_un address = unix_address(arg);
        int server = socket(AF_UNIX, SOCK_STREAM, 0);
        int client;
        int accepted;
        char byte = 0;
        if (server < 0) return fail();
        if (bind(server, (struct sockaddr *)&address, sizeof(address)) != 0) return fail();
        if (listen(server, 4) != 0) return fail();
        if (strcmp(op, "unix-outside") == 0) {
            for (;;) {
                accepted = accept(server, NULL, NULL);
                if (accepted >= 0) close(accepted);
            }
        }
        client = socket(AF_UNIX, SOCK_STREAM, 0);
        if (client < 0) return fail();
        if (connect(client, (struct sockaddr *)&address, sizeof(address)) != 0) return fail();
        accepted = accept(server, NULL, NULL);
        if (accepted < 0) return fail();
        if (write(client, "x", 1) != 1 || read(accepted, &byte, 1) != 1) return fail();
        return byte == 'x' ? 0 : 201;
    }
    if (strcmp(op, "unix-connect") == 0) {
        struct sockaddr_un address = unix_address(arg);
        int sock = socket(AF_UNIX, SOCK_STREAM, 0);
        if (sock < 0) return fail();
        return connect(sock, (struct sockaddr *)&address, sizeof(address)) == 0 ? 0 : fail();
    }
    if (strcmp(op, "unix-serve-abstract") == 0 || strcmp(op, "unix-outside-abstract") == 0) {
        struct sockaddr_un address;
        socklen_t length = abstract_address(arg, &address);
        int server = socket(AF_UNIX, SOCK_STREAM, 0);
        int client;
        int accepted;
        char byte = 0;
        if (server < 0) return fail();
        if (bind(server, (struct sockaddr *)&address, length) != 0) return fail();
        if (listen(server, 4) != 0) return fail();
        if (strcmp(op, "unix-outside-abstract") == 0) {
            for (;;) {
                accepted = accept(server, NULL, NULL);
                if (accepted >= 0) close(accepted);
            }
        }
        client = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0);
        if (client < 0) return fail();
        if (connect(client, (struct sockaddr *)&address, length) != 0) return fail();
        if ((fcntl(client, F_GETFL) & O_NONBLOCK) == 0) return 204;
        accepted = accept(server, NULL, NULL);
        if (accepted < 0) return fail();
        if (write(client, "x", 1) != 1 || read(accepted, &byte, 1) != 1) return fail();
        return byte == 'x' ? 0 : 201;
    }
    if (strcmp(op, "unix-connect-abstract") == 0) {
        struct sockaddr_un address;
        socklen_t length = abstract_address(arg, &address);
        int sock = socket(AF_UNIX, SOCK_STREAM, 0);
        if (sock < 0) return fail();
        return connect(sock, (struct sockaddr *)&address, length) == 0 ? 0 : fail();
    }
    if (strcmp(op, "unix-flip") == 0) {
        pthread_t flipper;
        int attempt;
        int reached = 0;
        flipped = unix_address(arg);
        flip_byte = flipped.sun_path[0];
        if (pthread_create(&flipper, NULL, flip_address, NULL) != 0) return fail();
        for (attempt = 0; attempt < 4000 && !reached; attempt++) {
            int sock = socket(AF_UNIX, SOCK_STREAM, 0);
            if (sock < 0) return fail();
            reached = connect(sock, (struct sockaddr *)&flipped, sizeof(flipped)) == 0;
            close(sock);
        }
        flipping = 0;
        pthread_join(flipper, NULL);
        return reached ? 0 : 210;
    }
    if (strcmp(op, "pidfd-signal") == 0) {
        int fd = pidfd_open_of((pid_t)atoi(arg));
        if (fd < 0) return fail();
        return pidfd_signal(fd, 0) == 0 ? 0 : fail();
    }
    if (strcmp(op, "pidfd-signal-child") == 0) {
        int status;
        int fd;
        pid_t child = fork();
        if (child < 0) return fail();
        if (child == 0) {
            pause();
            _exit(0);
        }
        fd = pidfd_open_of(child);
        if (fd < 0 || pidfd_signal(fd, SIGKILL) != 0) return fail();
        return waitpid(child, &status, 0) == child && WIFSIGNALED(status) ? 0 : 202;
    }
    if (strcmp(op, "pidfd-flip") == 0) {
        pthread_t flipper;
        int attempt;
        pid_t child = fork();
        if (child < 0) return fail();
        if (child == 0) {
            signal(SIGUSR1, SIG_IGN);
            pause();
            _exit(0);
        }
        flip_child_pidfd = pidfd_open_of(child);
        flip_outside_pidfd = pidfd_open_of((pid_t)atoi(arg));
        if (flip_child_pidfd < 0 || flip_outside_pidfd < 0) return fail();
        flip_number = dup(flip_child_pidfd);
        if (pthread_create(&flipper, NULL, flip_pidfd, NULL) != 0) return fail();
        for (attempt = 0; attempt < 4000; attempt++) {
            (void)pidfd_signal(flip_number, SIGUSR1);
        }
        flipping = 0;
        pthread_join(flipper, NULL);
        kill(child, SIGKILL);
        waitpid(child, NULL, 0);
        return 0;
    }
    if (strcmp(op, "catcher") == 0) {
        char ready[4096];
        catcher_file = arg;
        signal(SIGUSR1, caught);
        snprintf(ready, sizeof(ready), "%s.ready", arg);
        close(open(ready, O_WRONLY | O_CREAT, 0600));
        for (;;) pause();
    }
    if (strcmp(op, "signal") == 0) return kill((pid_t)atoi(arg), 0) == 0 ? 0 : fail();
    if (strcmp(op, "signal-group") == 0) return kill(0, 0) == 0 ? 0 : fail();
    if (strcmp(op, "signal-everyone") == 0) return kill(-1, 0) == 0 ? 0 : fail();
    if (strcmp(op, "setpgid-group") == 0) {
        if (setpgid(0, 0) != 0) return fail();
        return kill(0, 0) == 0 ? 0 : fail();
    }
    if (strcmp(op, "signal-child") == 0) {
        int status;
        pid_t child = fork();
        if (child < 0) return fail();
        if (child == 0) {
            pause();
            _exit(0);
        }
        if (kill(child, SIGKILL) != 0) return fail();
        return waitpid(child, &status, 0) == child && WIFSIGNALED(status) ? 0 : 202;
    }
    if (strcmp(op, "signal-orphan") == 0) {
        int pipe_fds[2];
        pid_t orphan = 0;
        pid_t child;
        if (pipe(pipe_fds) != 0) return fail();
        child = fork();
        if (child < 0) return fail();
        if (child == 0) {
            pid_t grandchild = fork();
            if (grandchild == 0) {
                close(pipe_fds[1]);
                sleep(30);
                _exit(0);
            }
            if (write(pipe_fds[1], &grandchild, sizeof(grandchild)) != sizeof(grandchild)) _exit(1);
            _exit(0);
        }
        close(pipe_fds[1]);
        if (read(pipe_fds[0], &orphan, sizeof(orphan)) != sizeof(orphan)) return 203;
        waitpid(child, NULL, 0);
        /* Now the grandchild's parent is the connector (a subreaper). */
        return kill(orphan, SIGKILL) == 0 ? 0 : fail();
    }
    if (strcmp(op, "outside") == 0) {
        struct sockaddr_in at = { .sin_family = AF_INET };
        socklen_t size = sizeof(at);
        int server = socket(AF_INET, SOCK_STREAM, 0);
        FILE *out;
        at.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (server < 0 || bind(server, (struct sockaddr *)&at, sizeof(at)) != 0 || listen(server, 16) != 0
            || getsockname(server, (struct sockaddr *)&at, &size) != 0) return fail();
        out = fopen(arg, "w");
        if (out == NULL) return fail();
        fprintf(out, "%d\n", ntohs(at.sin_port));
        fclose(out);
        for (;;) {
            int accepted = accept(server, NULL, NULL);
            if (accepted >= 0) close(accepted);
        }
    }
    return 254;
}
