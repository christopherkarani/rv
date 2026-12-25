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
 * A Firecracker VM shares no unix sockets with its host, only vsock. There
 * `vsock:<port>` stands wherever a unix socket path does above: the relay
 * connects to that port of the host, or listens on it in the guest and
 * answers the host alone. At most one more argument, outside the limit too,
 * gives other programs in the guest a unix socket that leads to the host:
 *
 *                  [sock:<absolute unix socket path>=vsock:<port>]
 *
 * Firecracker turns a host that stops sending into one that hung up, never
 * tells the host that the guest stopped, and drops what is on its way to a
 * slow host two seconds after the guest closes. So bytes on vsock travel in
 * frames: a 4-byte big-endian length, at most RV_FRAME_MAX, then that many
 * bytes. Length 0 means this side sends nothing more. A connection that
 * closes without it was cut off. The guest closes after the host has.
 * `framed:<absolute unix socket path>` is the same on a unix socket, for
 * tests/run.sh.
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
 *   rv-guest-relay --share <user> <absolute folder> <endpoint>
 *
 * Fourth role, under Firecracker, which has no virtiofs: mount a folder of
 * the host at <absolute folder>, for <user>. The guest's kernel speaks FUSE,
 * and this carries its messages to rv on the host (`FolderShare`), which
 * answers them; it reads none of them. The connection starts with the
 * user's and the group's number, 4 bytes little-endian each. FUSE messages
 * begin with their own length, so there are no frames on this one, and it
 * lasts as long as the VM.
 *
 * Prints "ready\n" on stdout once every listener is bound, or the folder
 * answers. Setup failures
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
#ifdef __linux__
#include <linux/vm_sockets.h>
#include <pwd.h>
#include <sys/mount.h>
#endif

#define RV_RELAY_MAX_PAIRS 8
#define RV_RELAY_BUFFER 65536
#define RV_FRAME_HEADER 4
#define RV_FRAME_MAX 32768

/* The end of a relay that leads out of the guest. */
struct endpoint {
    char path[sizeof(((struct sockaddr_un *)0)->sun_path)];
    /* The port instead of a path, which is then empty. */
    unsigned int vsock;
    int framed;
};

enum relay_kind {
    /* Listen on guest loopback, connect to the endpoint. */
    RELAY_LOOPBACK,
    /* pub: listen on the endpoint, connect to guest loopback. */
    RELAY_PUBLISH,
    /* sock: listen on a unix socket, connect to the endpoint. */
    RELAY_SOCKET,
    /* fwd: listen on the endpoint, connect where each connection says. */
    RELAY_FORWARD
};

struct relay_pair {
    enum relay_kind kind;
    /* The loopback port; 0 where there is none. */
    int port;
    struct endpoint end;
    /* sock: where the guest's programs connect. */
    struct endpoint local;
    int listener;
};

static int parse_path(const char *path, struct endpoint *end) {
    size_t length = strlen(path);
    if (path[0] != '/' || length >= sizeof(end->path)) {
        return -1;
    }
    memcpy(end->path, path, length + 1);
    return 0;
}

static int parse_endpoint(const char *text, struct endpoint *end) {
    memset(end, 0, sizeof(*end));
    if (strncmp(text, "framed:", 7) == 0) {
        end->framed = 1;
        return parse_path(text + 7, end);
    }
#ifdef __linux__
    if (strncmp(text, "vsock:", 6) == 0) {
        char *rest = NULL;
        errno = 0;
        unsigned long port = strtoul(text + 6, &rest, 10);
        if (errno != 0 || text[6] < '1' || text[6] > '9' || *rest != '\0' || port >= VMADDR_PORT_ANY) {
            return -1;
        }
        end->framed = 1;
        end->vsock = (unsigned int)port;
        return 0;
    }
#endif
    return parse_path(text, end);
}

static int same_endpoint(const struct endpoint *a, const struct endpoint *b) {
    return a->vsock == b->vsock && strcmp(a->path, b->path) == 0;
}

static int parse_pair(const char *argument, struct relay_pair *pair) {
    memset(pair, 0, sizeof(*pair));
    pair->listener = -1;
    if (strncmp(argument, "fwd=", 4) == 0) {
        pair->kind = RELAY_FORWARD;
        return parse_endpoint(argument + 4, &pair->end);
    }
    const char *equals = strchr(argument, '=');
    if (equals == NULL) {
        return -1;
    }
    if (strncmp(argument, "sock:", 5) == 0) {
        char path[sizeof(pair->local.path)];
        size_t length = (size_t)(equals - argument) - 5;
        if (length >= sizeof(path)) {
            return -1;
        }
        memcpy(path, argument + 5, length);
        path[length] = '\0';
        pair->kind = RELAY_SOCKET;
        return parse_path(path, &pair->local) != 0 ? -1 : parse_endpoint(equals + 1, &pair->end);
    }
    if (strncmp(argument, "pub:", 4) == 0) {
        pair->kind = RELAY_PUBLISH;
        argument += 4;
    }
    if (equals == argument) {
        return -1;
    }
    char *end = NULL;
    errno = 0;
    long port = strtol(argument, &end, 10);
    if (errno != 0 || end != equals || port < 1 || port > 65535) {
        return -1;
    }
    pair->port = (int)port;
    return parse_endpoint(equals + 1, &pair->end);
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
static int bind_unix(const char *path, mode_t mode) {
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }
    struct sockaddr_un address;
    memset(&address, 0, sizeof(address));
    address.sun_family = AF_UNIX;
    memcpy(address.sun_path, path, strlen(path) + 1);
    (void)unlink(path);
    if (bind(fd, (struct sockaddr *)&address, sizeof(address)) != 0 || chmod(path, mode) != 0 ||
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

#ifdef __linux__
static int vsock_socket(unsigned int cid, unsigned int port, struct sockaddr_vm *address) {
    memset(address, 0, sizeof(*address));
    address->svm_family = AF_VSOCK;
    address->svm_cid = cid;
    address->svm_port = port;
    return socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
}
#endif

static int listen_on(const struct endpoint *end) {
#ifdef __linux__
    if (end->vsock != 0) {
        struct sockaddr_vm address;
        int fd = vsock_socket(VMADDR_CID_ANY, end->vsock, &address);
        if (fd >= 0 && (bind(fd, (struct sockaddr *)&address, sizeof(address)) != 0 || listen(fd, 64) != 0)) {
            close(fd);
            fd = -1;
        }
        return fd;
    }
#endif
    return bind_unix(end->path, 0600);
}

static int connect_to(const struct endpoint *end) {
#ifdef __linux__
    if (end->vsock != 0) {
        struct sockaddr_vm address;
        int fd = vsock_socket(VMADDR_CID_HOST, end->vsock, &address);
        if (fd >= 0 && connect(fd, (struct sockaddr *)&address, sizeof(address)) != 0) {
            close(fd);
            fd = -1;
        }
        return fd;
    }
#endif
    return connect_unix(end->path);
}

/* The next connection, or -1. On vsock only the host is answered: any
 * program in the guest can connect there too. */
static int accept_from(const struct relay_pair *pair) {
#ifdef __linux__
    if ((pair->kind == RELAY_PUBLISH || pair->kind == RELAY_FORWARD) && pair->end.vsock != 0) {
        struct sockaddr_vm peer;
        socklen_t length = sizeof(peer);
        int client = accept(pair->listener, (struct sockaddr *)&peer, &length);
        if (client >= 0 && (length != sizeof(peer) || peer.svm_cid != VMADDR_CID_HOST)) {
            close(client);
            client = -1;
        }
        return client;
    }
#endif
    return accept(pair->listener, NULL, NULL);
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
    /* Whether `from` sends frames, and whether `to` wants them. */
    int unframes;
    int frames;
    unsigned char header[RV_FRAME_HEADER];
    size_t header_read;
    /* What is still to come of the frame being read. */
    size_t frame_left;
    char buffer[RV_RELAY_BUFFER];
    size_t start;
    size_t end;
    int eof;
    int done;
};

static void direction_init(struct direction *d, int from, int unframes, int to, int frames) {
    memset(d, 0, sizeof(*d));
    d->from = from;
    d->to = to;
    d->unframes = unframes;
    d->frames = frames;
}

/* Returns -1 unless reading again later may still work. */
static int read_failed(void) { return errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK ? 0 : -1; }

/* The length in front of the next frame. */
static int read_header(struct direction *d) {
    ssize_t got = read(d->from, d->header + d->header_read, sizeof(d->header) - d->header_read);
    if (got <= 0) {
        return got == 0 ? -1 : read_failed();
    }
    d->header_read += (size_t)got;
    if (d->header_read < sizeof(d->header)) {
        return 0;
    }
    d->header_read = 0;
    d->frame_left = ((size_t)d->header[0] << 24) | ((size_t)d->header[1] << 16) | ((size_t)d->header[2] << 8) |
                    d->header[3];
    d->eof = d->frame_left == 0;
    return d->frame_left > RV_FRAME_MAX ? -1 : 0;
}

/* Fills the empty buffer with what may go to `to` as it is. Returns -1 when
 * `from` broke off. */
static int direction_fill(struct direction *d) {
    if (d->unframes && d->frame_left == 0) {
        return read_header(d);
    }
    size_t space = sizeof(d->buffer);
    size_t front = 0;
    if (d->unframes && d->frame_left < space) {
        space = d->frame_left;
    } else if (d->frames) {
        /* The header too: QEMU's vsock device, which Scripts/ can boot a
         * box with, loses what is written past 32 KB at once. */
        front = RV_FRAME_HEADER;
        space = RV_FRAME_MAX - RV_FRAME_HEADER;
    }
    ssize_t got = read(d->from, d->buffer + front, space);
    if (got < 0 || (got == 0 && d->unframes)) {
        return got == 0 ? -1 : read_failed();
    }
    d->eof = got == 0;
    d->start = 0;
    d->end = front + (size_t)got;
    if (d->unframes) {
        d->frame_left -= (size_t)got;
    }
    if (d->frames) {
        d->buffer[0] = (char)((size_t)got >> 24);
        d->buffer[1] = (char)((size_t)got >> 16);
        d->buffer[2] = (char)((size_t)got >> 8);
        d->buffer[3] = (char)got;
    }
    return 0;
}

/* Returns -1 when the connection must be torn down. */
static int direction_step(struct direction *d, short from_events, short to_events) {
    if (d->done) {
        return 0;
    }
    if (d->start == d->end && d->eof == 0 && (from_events & (POLLIN | POLLHUP | POLLERR)) != 0 &&
        direction_fill(d) != 0) {
        return -1;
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
        /* A framed end was told with the empty frame. */
        if (d->frames == 0) {
            (void)shutdown(d->to, SHUT_WR);
        }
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

/* Waits for the peer to close, whatever it still sends. */
static void wait_for_close(int fd) {
    char rest[256];
    for (;;) {
        struct pollfd wait = {fd, POLLIN, 0};
        if (poll(&wait, 1, -1) < 0 && errno != EINTR) {
            return;
        }
        ssize_t got = read(fd, rest, sizeof(rest));
        if (got == 0 || (got < 0 && read_failed() != 0)) {
            return;
        }
    }
}

/* Copies both directions until both reach EOF. Returns -1 when either side
 * broke off before that. `b_framed`: b's end speaks frames; a's never does. */
static int splice_pair(int a, int b, int b_framed) {
    static struct direction up;
    static struct direction down;
    if (fcntl(a, F_SETFL, fcntl(a, F_GETFL) | O_NONBLOCK) != 0 ||
        fcntl(b, F_SETFL, fcntl(b, F_GETFL) | O_NONBLOCK) != 0) {
        return -1;
    }
    direction_init(&up, a, 0, b, b_framed);
    direction_init(&down, b, b_framed, a, 0);
    while (up.done == 0 || down.done == 0) {
        struct pollfd fds[2];
        fds[0].events = (short)(direction_read_events(&up) | direction_write_events(&down));
        fds[1].events = (short)(direction_read_events(&down) | direction_write_events(&up));
        /* A host that said its end has only its close left to send. */
        const int only_close = b_framed && down.eof;
        if (only_close) {
            fds[1].events |= POLLIN;
        }
        /* A closed end this waits for nothing from would end every poll. */
        fds[0].fd = fds[0].events == 0 ? -1 : a;
        fds[1].fd = fds[1].events == 0 ? -1 : b;
        fds[0].revents = 0;
        fds[1].revents = 0;
        if (poll(fds, 2, -1) < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        if (only_close && (fds[1].revents & (POLLIN | POLLHUP | POLLERR)) != 0) {
            return -1;
        }
        if (direction_step(&up, fds[0].revents, fds[1].revents) != 0 ||
            direction_step(&down, fds[1].revents, fds[0].revents) != 0) {
            return -1;
        }
    }
    if (b_framed) {
        wait_for_close(b);
    }
    return 0;
}

/* Joins a connection in the guest to one that leads out of it. */
static void __attribute__((noreturn)) join(int inside, int outside, int framed) {
    if (inside >= 0 && outside >= 0 && splice_pair(inside, outside, framed) != 0) {
        /* A reset, so that what was cut off does not look complete. */
        struct linger reset = {1, 0};
        (void)setsockopt(inside, SOL_SOCKET, SO_LINGER, &reset, sizeof(reset));
    }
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

/* The plain end of a framed connection: another process copies between. */
static int unframed(int framed) {
    int ends[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, ends) != 0) {
        return -1;
    }
    pid_t child = fork();
    if (child == 0) {
        close(ends[0]);
        join(ends[1], framed, 1);
    }
    close(ends[1]);
    close(framed);
    if (child < 0) {
        close(ends[0]);
        return -1;
    }
    return ends[0];
}

/* One connection on the fwd= socket (child process). */
static void __attribute__((noreturn)) serve_forward(int client) {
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
    join(upstream, client, 0);
}

static void __attribute__((noreturn)) serve(int client, const struct relay_pair *pair) {
    switch (pair->kind) {
    case RELAY_LOOPBACK:
    case RELAY_SOCKET:
        join(client, connect_to(&pair->end), pair->end.framed);
    case RELAY_PUBLISH:
        join(connect_loopback(pair->port), client, pair->end.framed);
    case RELAY_FORWARD:
        break;
    }
    int plain = pair->end.framed ? unframed(client) : client;
    if (plain < 0) {
        _exit(0);
    }
    serve_forward(plain);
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

#ifdef __linux__
/* The longest FUSE message either way: `FuseWire.maximumMessage`. The kernel
 * hands out no message that is longer than the buffer it reads into, and
 * refuses one that is too short for a write of `FuseWire.maximumData`. */
#define RV_SHARE_DATA_MAX 16384
#define RV_SHARE_MESSAGE_MAX (40 + 40 + RV_SHARE_DATA_MAX)

/* The kernel's requests, one whole message a read, to the host. */
static void share_requests(int kernel, int host) {
    static char message[RV_SHARE_MESSAGE_MAX];
    for (;;) {
        ssize_t got = read(kernel, message, sizeof(message));
        /* ENOENT: the program that asked was stopped meanwhile. */
        if (got < 0 && (errno == EINTR || errno == EAGAIN || errno == ENOENT)) {
            continue;
        }
        if (got <= 0 || write_all(host, message, got) != 0) {
            return;
        }
    }
}

static int read_exactly(int fd, char *buffer, size_t length) {
    while (length > 0) {
        ssize_t got = read(fd, buffer, length);
        if (got < 0 && errno == EINTR) {
            continue;
        }
        if (got <= 0) {
            return -1;
        }
        buffer += got;
        length -= (size_t)got;
    }
    return 0;
}

/* The host's answers, one whole message a write, to the kernel. */
static void share_answers(int host, int kernel) {
    static char message[RV_SHARE_MESSAGE_MAX];
    for (;;) {
        unsigned int length;
        if (read_exactly(host, message, sizeof(length)) != 0) {
            return;
        }
        memcpy(&length, message, sizeof(length));
        if (length < sizeof(length) || length > sizeof(message) ||
            read_exactly(host, message + sizeof(length), length - sizeof(length)) != 0) {
            return;
        }
        ssize_t wrote;
        do {
            wrote = write(kernel, message, length);
        } while (wrote < 0 && errno == EINTR);
        /* ENOENT, as above. */
        if (wrote != (ssize_t)length && errno != ENOENT) {
            return;
        }
    }
}

static int share_failed(const char *what) {
    fprintf(stderr, "rv-guest-relay: cannot share %s: %s\n", what, strerror(errno));
    return 1;
}

static int share(int argc, char **argv) {
    struct endpoint end;
    if (argc != 3 || argv[1][0] != '/' || parse_endpoint(argv[2], &end) != 0) {
        fprintf(stderr, "usage: rv-guest-relay --share <user> <absolute folder> <endpoint>\n");
        return 1;
    }
    const char *folder = argv[1];
    const struct passwd *user = getpwnam(argv[0]);
    if (user == NULL) {
        return share_failed(argv[0]);
    }
    unsigned int owner[2] = {user->pw_uid, user->pw_gid};
    (void)signal(SIGPIPE, SIG_IGN);
    int kernel = open("/dev/fuse", O_RDWR | O_CLOEXEC);
    int host = connect_to(&end);
    if (kernel < 0 || host < 0 || write_all(host, (const char *)owner, sizeof(owner)) != 0) {
        return share_failed(folder);
    }
    if (mkdir(folder, 0700) != 0 && errno != EEXIST) {
        return share_failed(folder);
    }
    char options[160];
    (void)snprintf(options, sizeof(options),
                   "fd=%d,rootmode=40700,user_id=%u,group_id=%u,default_permissions,allow_other,max_read=%d", kernel,
                   owner[0], owner[1], RV_SHARE_DATA_MAX);
    if (mount("rv", folder, "fuse", MS_NOSUID | MS_NODEV | MS_NOEXEC | MS_NOATIME, options) != 0) {
        return share_failed(folder);
    }
    pid_t requests = fork();
    if (requests == 0) {
        share_requests(kernel, host);
        /* The other half reads the end of the connection. */
        (void)shutdown(host, SHUT_RDWR);
        _exit(0);
    }
    pid_t answers = requests < 0 ? -1 : fork();
    if (answers == 0) {
        share_answers(host, kernel);
        /* Nothing answers any more: programs must not wait for it. */
        (void)umount2(folder, MNT_FORCE | MNT_DETACH);
        _exit(0);
    }
    if (answers < 0) {
        return share_failed(folder);
    }
    close(kernel);
    close(host);
    /* Waits for the host's first answers; fails when it gives none. */
    struct stat info;
    if (stat(folder, &info) != 0) {
        return share_failed(folder);
    }
    if (write_all(STDOUT_FILENO, "ready\n", 6) != 0) {
        return 1;
    }
    while (waitpid(answers, NULL, 0) < 0 && errno == EINTR) {
    }
    fprintf(stderr, "rv-guest-relay: %s is no longer shared\n", folder);
    return 1;
}
#endif

int main(int argc, char **argv) {
#ifdef __linux__
    if (argc >= 2 && strcmp(argv[1], "--share") == 0) {
        return share(argc - 2, argv + 2);
    }
#endif
    if (argc >= 2 && strcmp(argv[1], "--exec-sized") == 0) {
        return exec_when_sized(argc - 2, argv + 2);
    }
    if (argc >= 2 && strcmp(argv[1], "--exec-group") == 0) {
        return exec_in_group(argc - 2, argv + 2);
    }
    /* One fwd= and one sock: beside the counted pairs. */
    struct relay_pair pairs[RV_RELAY_MAX_PAIRS + 2];
    int count = 0;
    int counted[RELAY_FORWARD + 1] = {0};
    for (int i = 1; i < argc; i++) {
        struct relay_pair pair;
        if (parse_pair(argv[i], &pair) != 0) {
            fprintf(stderr, "rv-guest-relay: invalid relay %s\n", argv[i]);
            return 1;
        }
        counted[pair.kind]++;
        if (counted[RELAY_LOOPBACK] + counted[RELAY_PUBLISH] > RV_RELAY_MAX_PAIRS ||
            counted[RELAY_FORWARD] > 1 || counted[RELAY_SOCKET] > 1) {
            fprintf(stderr,
                    "usage: rv-guest-relay [[pub:]<port>=<socket> ...] [fwd=<socket>] [sock:<path>=<socket>] "
                    "(at most %d ports)\n",
                    RV_RELAY_MAX_PAIRS);
            return 1;
        }
        for (int j = 0; j < count; j++) {
            if ((pair.port != 0 && pairs[j].port == pair.port) || same_endpoint(&pairs[j].end, &pair.end)) {
                fprintf(stderr, "rv-guest-relay: duplicate port or socket in %s\n", argv[i]);
                return 1;
            }
        }
        pairs[count++] = pair;
    }
    /* Children are not waited for. A peer that closes early is not fatal. */
    signal(SIGCHLD, SIG_IGN);
    signal(SIGPIPE, SIG_IGN);
    for (int i = 0; i < count; i++) {
        switch (pairs[i].kind) {
        case RELAY_LOOPBACK:
            pairs[i].listener = bind_loopback(pairs[i].port);
            break;
        case RELAY_SOCKET:
            /* The guest's user runs what connects here. */
            pairs[i].listener = bind_unix(pairs[i].local.path, 0666);
            break;
        case RELAY_PUBLISH:
        case RELAY_FORWARD:
            pairs[i].listener = listen_on(&pairs[i].end);
            break;
        }
        if (pairs[i].listener < 0) {
            fprintf(stderr, "rv-guest-relay: cannot listen for %s: %s\n", argv[i + 1], strerror(errno));
            return 1;
        }
    }
    if (write_all(STDOUT_FILENO, "ready\n", 6) != 0) {
        return 1;
    }
    if (count == 0) {
        for (;;) {
            pause();
        }
    }
    struct pollfd fds[RV_RELAY_MAX_PAIRS + 2];
    for (int i = 0; i < count; i++) {
        fds[i].fd = pairs[i].listener;
        fds[i].events = POLLIN;
    }
    for (;;) {
        if (poll(fds, (nfds_t)count, -1) < 0) {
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
            int client = accept_from(&pairs[i]);
            if (client < 0) {
                continue;
            }
            pid_t child = fork();
            if (child == 0) {
                for (int j = 0; j < count; j++) {
                    close(pairs[j].listener);
                }
                serve(client, &pairs[i]);
            }
            close(client);
        }
    }
}
