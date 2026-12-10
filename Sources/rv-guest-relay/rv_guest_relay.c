/*
 * rv-guest-relay: loopback TCP to unix-socket relay inside an rv micro-VM.
 *
 * The guest has no network interface. rv's egress proxy and secret gateway
 * listen on host loopback, and rv-microvm relays each of them into the guest
 * as a unix socket. This program binds guest 127.0.0.1:<port> for each pair
 * and forwards every accepted connection to the matching unix socket, so the
 * agent's HTTPS_PROXY and gateway URLs keep their host values.
 *
 *   rv-guest-relay [<port>=<absolute unix socket path> ...]
 *                  [pub:<port>=<absolute unix socket path> ...]
 *
 * A `pub:` pair runs the other way, for Mac-to-box ports: the relay listens
 * on the unix socket (rv-microvm relays the Mac's 127.0.0.1:<port> to it)
 * and forwards every connection to guest 127.0.0.1:<port>, where the
 * agent's dev server listens. Both kinds share RV_RELAY_MAX_PAIRS.
 *
 *                  [fwd=<absolute unix socket path>]
 *
 * At most one `fwd=` socket, outside RV_RELAY_MAX_PAIRS, for box ports
 * found while the VM runs (BoxPortForward.swift). The relay listens on the
 * socket (mode 0600, root's) and reads one line per connection: `list`
 * answers with /proc/net/tcp and /proc/net/tcp6 as they are, then closes;
 * a port number joins the connection to guest 127.0.0.1:<port> (::1 when
 * that refuses). Anything else, or a connect nobody answers, closes.
 *
 * It is the container's init process. With no pairs it only idles, so a
 * launch without relayed services still has a long-lived init.
 *
 *   rv-guest-relay --exec-sized <absolute path> [args...]
 *
 * Second role, for terminal launches: wait (at most 2 s) until stdin's pty
 * has a window size, then exec the command. vminitd creates the guest pty
 * at 0x0 and rv-microvm can only resize it after the process starts.
 *
 *   rv-guest-relay --exec-group <absolute path> [args...]
 *
 * Third role, for launches without a terminal: run the command in its own
 * process group and forward SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGUSR1,
 * SIGUSR2 and SIGWINCH to the whole group, so a Ctrl-C on the Mac reaches
 * `npm test` and every child it started, not only the first process. Exits
 * with the command's status (128+n when a signal ended it).
 *
 * Prints "ready\n" on stdout once every listener is bound. Setup failures
 * exit 1 before "ready". Not an SPM target: built statically for Linux by
 * Scripts/build-guest-relay.sh and natively by tests/run.sh.
 */
#define _POSIX_C_SOURCE 200809L
/* struct winsize and TIOCGWINSZ for the native macOS test build. */
#define _DARWIN_C_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define RV_RELAY_MAX_PAIRS 8
#define RV_RELAY_BUFFER 65536

struct relay_pair {
    int port;
    char path[sizeof(((struct sockaddr_un *)0)->sun_path)];
    int listener;
    /* 1 for a pub: pair: listen on the unix socket, connect to the port. */
    int publish;
};

static int parse_pair(const char *argument, struct relay_pair *pair) {
    int publish = 0;
    if (strncmp(argument, "pub:", 4) == 0) {
        publish = 1;
        argument += 4;
    }
    const char *equals = strchr(argument, '=');
    if (equals == NULL || equals == argument) {
        return -1;
    }
    char *end = NULL;
    errno = 0;
    long port = strtol(argument, &end, 10);
    if (errno != 0 || end != equals || port < 1 || port > 65535) {
        return -1;
    }
    const char *path = equals + 1;
    size_t length = strlen(path);
    if (path[0] != '/' || length >= sizeof(pair->path)) {
        return -1;
    }
    pair->port = (int)port;
    memcpy(pair->path, path, length + 1);
    pair->listener = -1;
    pair->publish = publish;
    return 0;
}

static int bind_loopback(int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_port = htons((unsigned short)port);
    /* 127.0.0.1. INADDR_LOOPBACK is hidden by strict POSIX headers on Darwin. */
    address.sin_addr.s_addr = htonl(0x7f000001u);
    if (bind(fd, (struct sockaddr *)&address, sizeof(address)) != 0 || listen(fd, 64) != 0) {
        close(fd);
        return -1;
    }
    (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
    return fd;
}

/* Listens on a fresh unix socket at `path`, replacing a stale one. */
static int bind_unix(const char *path) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }
    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    memcpy(address.sun_path, path, strlen(path) + 1);
    (void)unlink(path);
    if (bind(fd, (struct sockaddr *)&address, sizeof(address)) != 0 || chmod(path, 0600) != 0 ||
        listen(fd, 64) != 0) {
        close(fd);
        return -1;
    }
    (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
    return fd;
}

static int connect_loopback(int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }
    struct sockaddr_in address;
    memset(&address, 0, sizeof(address));
    address.sin_family = AF_INET;
    address.sin_port = htons((unsigned short)port);
    address.sin_addr.s_addr = htonl(0x7f000001u);
    if (connect(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static int connect_unix(const char *path) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }
    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    memcpy(address.sun_path, path, strlen(path) + 1);
    if (connect(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static int write_all(int fd, const char *buffer, ssize_t length) {
    while (length > 0) {
        ssize_t written = write(fd, buffer, (size_t)length);
        if (written < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        buffer += written;
        length -= written;
    }
    return 0;
}

/*
 * One direction of a full-duplex copy. Reads from `from` only while the
 * buffer is empty and writes to `to` only while it holds bytes, so a peer
 * that stops reading never stalls the other direction.
 */
struct direction {
    int from;
    int to;
    char buffer[RV_RELAY_BUFFER];
    size_t start;
    size_t end;
    int eof;
    int done;
};

static void direction_init(struct direction *d, int from, int to) {
    d->from = from;
    d->to = to;
    d->start = 0;
    d->end = 0;
    d->eof = 0;
    d->done = 0;
}

/* Returns -1 when the connection must be torn down. */
static int direction_step(struct direction *d, short from_events, short to_events) {
    if (d->done) {
        return 0;
    }
    if (d->start == d->end && d->eof == 0 && (from_events & (POLLIN | POLLHUP | POLLERR)) != 0) {
        ssize_t got = read(d->from, d->buffer, sizeof(d->buffer));
        if (got > 0) {
            d->start = 0;
            d->end = (size_t)got;
        } else if (got == 0) {
            d->eof = 1;
        } else if (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
            return -1;
        }
    }
    if (d->start < d->end && (to_events & (POLLOUT | POLLERR | POLLHUP)) != 0) {
        ssize_t sent = write(d->to, d->buffer + d->start, d->end - d->start);
        if (sent > 0) {
            d->start += (size_t)sent;
        } else if (sent < 0 && errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) {
            return -1;
        }
    }
    if (d->eof && d->start == d->end) {
        (void)shutdown(d->to, SHUT_WR);
        d->done = 1;
    }
    return 0;
}

static short direction_read_events(const struct direction *d) {
    return (d->done == 0 && d->eof == 0 && d->start == d->end) ? POLLIN : 0;
}

static short direction_write_events(const struct direction *d) {
    return (d->done == 0 && d->start < d->end) ? POLLOUT : 0;
}

/* Copy both directions until both reach EOF or either side fails. */
static void splice_pair(int a, int b) {
    static struct direction up;
    static struct direction down;
    if (fcntl(a, F_SETFL, fcntl(a, F_GETFL) | O_NONBLOCK) != 0 ||
        fcntl(b, F_SETFL, fcntl(b, F_GETFL) | O_NONBLOCK) != 0) {
        return;
    }
    direction_init(&up, a, b);
    direction_init(&down, b, a);
    while (up.done == 0 || down.done == 0) {
        struct pollfd fds[2];
        fds[0].fd = a;
        fds[0].events = (short)(direction_read_events(&up) | direction_write_events(&down));
        fds[1].fd = b;
        fds[1].events = (short)(direction_read_events(&down) | direction_write_events(&up));
        fds[0].revents = 0;
        fds[1].revents = 0;
        if (poll(fds, 2, -1) < 0) {
            if (errno == EINTR) {
                continue;
            }
            return;
        }
        if (direction_step(&up, fds[0].revents, fds[1].revents) != 0 ||
            direction_step(&down, fds[1].revents, fds[0].revents) != 0) {
            return;
        }
    }
}

static void serve_connection(int client, const struct relay_pair *pair) {
    int upstream = pair->publish ? connect_loopback(pair->port) : connect_unix(pair->path);
    if (upstream < 0) {
        close(client);
        _exit(0);
    }
    splice_pair(client, upstream);
    close(upstream);
    close(client);
    _exit(0);
}

static int connect_loopback6(int port) {
    int fd = socket(AF_INET6, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }
    struct sockaddr_in6 address;
    memset(&address, 0, sizeof(address));
    address.sin6_family = AF_INET6;
    address.sin6_port = htons((unsigned short)port);
    address.sin6_addr.s6_addr[15] = 1;
    if (connect(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

/* Reads one line of at most 15 bytes, byte by byte so nothing after the
 * newline is consumed. Returns its length without the newline, or -1. */
static int read_request_line(int fd, char *line, size_t capacity) {
    size_t used = 0;
    while (used + 1 < capacity) {
        char c;
        ssize_t got = read(fd, &c, 1);
        if (got < 0 && errno == EINTR) {
            continue;
        }
        if (got != 1) {
            return -1;
        }
        if (c == '\n') {
            line[used] = '\0';
            return (int)used;
        }
        line[used++] = c;
    }
    return -1;
}

static void copy_file_to(const char *path, int to) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return;
    }
    char buffer[8192];
    for (;;) {
        ssize_t got = read(fd, buffer, sizeof(buffer));
        if (got < 0 && errno == EINTR) {
            continue;
        }
        if (got <= 0 || write_all(to, buffer, got) != 0) {
            break;
        }
    }
    close(fd);
}

/* One connection on the fwd= socket (child process). */
static void serve_forward(int client) {
    struct timeval wait = {5, 0};
    (void)setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &wait, sizeof(wait));
    char line[16];
    int length = read_request_line(client, line, sizeof(line));
    if (length <= 0) {
        close(client);
        _exit(0);
    }
    if (strcmp(line, "list") == 0) {
        copy_file_to("/proc/net/tcp", client);
        copy_file_to("/proc/net/tcp6", client);
        close(client);
        _exit(0);
    }
    char *end = NULL;
    errno = 0;
    long port = strtol(line, &end, 10);
    if (errno != 0 || end == line || *end != '\0' || port < 1 || port > 65535) {
        close(client);
        _exit(0);
    }
    struct timeval forever = {0, 0};
    (void)setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &forever, sizeof(forever));
    int upstream = connect_loopback((int)port);
    if (upstream < 0) {
        upstream = connect_loopback6((int)port);
    }
    if (upstream < 0) {
        close(client);
        _exit(0);
    }
    splice_pair(client, upstream);
    close(upstream);
    close(client);
    _exit(0);
}

static int exec_when_sized(int argc, char **argv) {
    if (argc < 1 || argv[0][0] != '/') {
        fprintf(stderr, "usage: rv-guest-relay --exec-sized <absolute path> [args...]\n");
        return 1;
    }
    if (isatty(STDIN_FILENO)) {
        struct timespec tick = {0, 10 * 1000 * 1000};
        for (int i = 0; i < 200; i++) {
            struct winsize size;
            if (ioctl(STDIN_FILENO, TIOCGWINSZ, &size) == 0 && size.ws_col > 0 && size.ws_row > 0) {
                break;
            }
            nanosleep(&tick, NULL);
        }
    }
    execv(argv[0], argv);
    fprintf(stderr, "rv-guest-relay: cannot execute %s: %s\n", argv[0], strerror(errno));
    return 127;
}

static volatile sig_atomic_t group_leader = 0;

static void forward_to_group(int signal_number) {
    if (group_leader > 0) {
        (void)kill(-(pid_t)group_leader, signal_number);
    }
}

static const int forwarded_signals[] = {SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGUSR1, SIGUSR2, SIGWINCH};
#define FORWARDED_COUNT ((int)(sizeof(forwarded_signals) / sizeof(forwarded_signals[0])))

static int exec_in_group(int argc, char **argv) {
    if (argc < 1 || argv[0][0] != '/') {
        fprintf(stderr, "usage: rv-guest-relay --exec-group <absolute path> [args...]\n");
        return 1;
    }
    /* Block the forwarded signals across fork, so one that arrives before
     * the child exists is held and then forwarded, never lost or fatal. */
    sigset_t forwarded;
    sigset_t previous;
    sigemptyset(&forwarded);
    for (int i = 0; i < FORWARDED_COUNT; i++) {
        sigaddset(&forwarded, forwarded_signals[i]);
    }
    if (sigprocmask(SIG_BLOCK, &forwarded, &previous) != 0) {
        return 1;
    }
    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_handler = forward_to_group;
    sigemptyset(&action.sa_mask);
    action.sa_flags = SA_RESTART;
    for (int i = 0; i < FORWARDED_COUNT; i++) {
        (void)sigaction(forwarded_signals[i], &action, NULL);
    }
    pid_t child = fork();
    if (child < 0) {
        fprintf(stderr, "rv-guest-relay: cannot fork: %s\n", strerror(errno));
        return 127;
    }
    if (child == 0) {
        (void)setpgid(0, 0);
        struct sigaction reset;
        memset(&reset, 0, sizeof(reset));
        reset.sa_handler = SIG_DFL;
        sigemptyset(&reset.sa_mask);
        for (int i = 0; i < FORWARDED_COUNT; i++) {
            (void)sigaction(forwarded_signals[i], &reset, NULL);
        }
        (void)sigprocmask(SIG_SETMASK, &previous, NULL);
        execv(argv[0], argv);
        fprintf(stderr, "rv-guest-relay: cannot execute %s: %s\n", argv[0], strerror(errno));
        _exit(127);
    }
    /* Both sides set the group, so neither order of scheduling races. */
    (void)setpgid(child, child);
    group_leader = (sig_atomic_t)child;
    (void)sigprocmask(SIG_SETMASK, &previous, NULL);
    int status = 0;
    while (waitpid(child, &status, 0) < 0) {
        if (errno != EINTR) {
            return 1;
        }
    }
    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    if (WIFSIGNALED(status)) {
        return 128 + WTERMSIG(status);
    }
    return 1;
}

int main(int argc, char **argv) {
    if (argc >= 2 && strcmp(argv[1], "--exec-sized") == 0) {
        return exec_when_sized(argc - 2, argv + 2);
    }
    if (argc >= 2 && strcmp(argv[1], "--exec-group") == 0) {
        return exec_in_group(argc - 2, argv + 2);
    }
    /* The one fwd= socket, pulled out before the pairs are counted. */
    const char *forward_path = NULL;
    int kept = 1;
    for (int i = 1; i < argc; i++) {
        if (strncmp(argv[i], "fwd=", 4) == 0) {
            const char *path = argv[i] + 4;
            if (forward_path != NULL || path[0] != '/' ||
                strlen(path) >= sizeof(((struct sockaddr_un *)0)->sun_path)) {
                fprintf(stderr, "rv-guest-relay: invalid relay %s\n", argv[i]);
                return 1;
            }
            forward_path = path;
            continue;
        }
        argv[kept++] = argv[i];
    }
    argc = kept;
    if (argc < 1 || argc - 1 > RV_RELAY_MAX_PAIRS) {
        fprintf(stderr, "usage: rv-guest-relay [[pub:]<port>=<unix socket path> ...] (at most %d)\n",
                RV_RELAY_MAX_PAIRS);
        return 1;
    }
    struct relay_pair pairs[RV_RELAY_MAX_PAIRS];
    int count = argc - 1;
    for (int i = 0; i < count; i++) {
        if (parse_pair(argv[i + 1], &pairs[i]) != 0) {
            fprintf(stderr, "rv-guest-relay: invalid relay %s\n", argv[i + 1]);
            return 1;
        }
        for (int j = 0; j < i; j++) {
            if (pairs[j].port == pairs[i].port || strcmp(pairs[j].path, pairs[i].path) == 0) {
                fprintf(stderr, "rv-guest-relay: duplicate port %d or socket %s\n", pairs[i].port,
                        pairs[i].path);
                return 1;
            }
        }
    }
    /* Children are not waited for. A peer that closes early is not fatal. */
    signal(SIGCHLD, SIG_IGN);
    signal(SIGPIPE, SIG_IGN);
    for (int i = 0; i < count; i++) {
        if (pairs[i].publish) {
            pairs[i].listener = bind_unix(pairs[i].path);
            if (pairs[i].listener < 0) {
                fprintf(stderr, "rv-guest-relay: cannot listen on %s: %s\n", pairs[i].path, strerror(errno));
                return 1;
            }
            continue;
        }
        pairs[i].listener = bind_loopback(pairs[i].port);
        if (pairs[i].listener < 0) {
            fprintf(stderr, "rv-guest-relay: cannot listen on 127.0.0.1:%d: %s\n", pairs[i].port,
                    strerror(errno));
            return 1;
        }
    }
    int forward_listener = -1;
    if (forward_path != NULL) {
        for (int i = 0; i < count; i++) {
            if (strcmp(pairs[i].path, forward_path) == 0) {
                fprintf(stderr, "rv-guest-relay: duplicate socket %s\n", forward_path);
                return 1;
            }
        }
        forward_listener = bind_unix(forward_path);
        if (forward_listener < 0) {
            fprintf(stderr, "rv-guest-relay: cannot listen on %s: %s\n", forward_path, strerror(errno));
            return 1;
        }
    }
    if (write_all(STDOUT_FILENO, "ready\n", 6) != 0) {
        return 1;
    }
    if (count == 0 && forward_listener < 0) {
        for (;;) {
            pause();
        }
    }
    struct pollfd fds[RV_RELAY_MAX_PAIRS + 1];
    for (int i = 0; i < count; i++) {
        fds[i].fd = pairs[i].listener;
        fds[i].events = POLLIN;
    }
    /* A negative fd is ignored by poll. */
    fds[count].fd = forward_listener;
    fds[count].events = POLLIN;
    fds[count].revents = 0;
    for (;;) {
        if (poll(fds, (nfds_t)count + 1, -1) < 0) {
            if (errno == EINTR) {
                continue;
            }
            fprintf(stderr, "rv-guest-relay: poll failed: %s\n", strerror(errno));
            return 1;
        }
        for (int i = 0; i < count; i++) {
            if ((fds[i].revents & POLLIN) == 0) {
                continue;
            }
            int client = accept(pairs[i].listener, NULL, NULL);
            if (client < 0) {
                continue;
            }
            pid_t child = fork();
            if (child == 0) {
                for (int j = 0; j < count; j++) {
                    close(pairs[j].listener);
                }
                serve_connection(client, &pairs[i]);
            }
            close(client);
        }
        if (forward_listener >= 0 && (fds[count].revents & POLLIN) != 0) {
            int client = accept(forward_listener, NULL, NULL);
            if (client >= 0) {
                pid_t child = fork();
                if (child == 0) {
                    for (int j = 0; j < count; j++) {
                        close(pairs[j].listener);
                    }
                    close(forward_listener);
                    serve_forward(client);
                }
                close(client);
            }
        }
    }
}
