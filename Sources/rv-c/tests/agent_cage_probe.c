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
