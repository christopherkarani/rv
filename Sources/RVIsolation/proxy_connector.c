/*
 * The connector of the MCP server cage
 * (docs/security/mcp-linux-sandbox.md). Compiled only into
 * rv-isolation-exec, which includes this file after socket_filter.c.
 *
 * With `sandbox.hosts` a caged server may open TCP connections to one
 * place: rv's allowlist proxy, on loopback. Landlock can name a port but
 * not an address, so a port rule would leave that port open on every
 * host. Instead the server never carries out a `connect` on an internet
 * socket itself:
 *
 *   - Landlock allows no TCP connection at all;
 *   - the socket filter hands each `connect` the cage makes to this
 *     process, the server's parent, outside the cage (a seccomp user
 *     notification);
 *   - this process takes its own copy of the socket and connects it to
 *     the proxy on 127.0.0.1, or answers EACCES.
 *
 * The address the server asked for is read only to refuse what is not
 * the proxy. It is never used, so a server that changes it after it was
 * read gains nothing: the connection made is this process's, to an
 * address this process chose. A `connect` on a socket that is not an
 * internet socket is handed back to the kernel, where Landlock decides
 * it; if the server puts an internet socket under that number in
 * between, the kernel's own `connect` is the one Landlock refuses.
 *
 * In the agent cage (--listen loopback) this process also carries out
 * the cage's `bind` and `listen`, so that a dev server or a test server
 * can listen on loopback and the cage can reach it:
 *
 *   - `bind` on an internet socket: this process binds its own copy to
 *     the loopback address of the asked family (a wildcard address is
 *     narrowed to loopback; any other address is refused), and records
 *     the socket's inode;
 *   - `listen`: on an internet socket only one this process bound, still
 *     on loopback; a Unix socket listens as asked;
 *   - `connect` to loopback on a port other than the proxy's: made only
 *     when the socket listening there (read from /proc/net/tcp and tcp6)
 *     is one this process bound for the cage, and made to that socket's
 *     own address. A port the cage closed and another program took is
 *     not the cage's any more, so it is refused.
 *
 * Unix sockets in the agent cage go through this process too, on every
 * kernel (Landlock confines them only from ABI 9, and even then by the
 * path used, so a hard link to another program's socket made inside a
 * write root would pass):
 *
 *   - `listen` on one: this process listens on its copy and records it;
 *   - `connect` to a path: made only when the socket bound there is
 *     listening and is one this process listened on for the cage (the
 *     kernel's socket diagnostics map the path's inode to the socket),
 *     through an O_PATH descriptor of that inode, so the path cannot be
 *     swapped in between;
 *   - an abstract address: handed to the kernel from ABI 6, where
 *     Landlock scopes abstract sockets to the cage, refused below it.
 *
 * Below Landlock ABI 6, which scopes signals to the cage, the agent
 * cage's signals come here too (`kill`, `tkill`, `tgkill`,
 * `rt_sigqueueinfo`, `rt_tgsigqueueinfo`, `pidfd_send_signal`). One
 * aimed at a process descended from this process (a subreaper, so an
 * orphan of the cage stays one) is handed back to the kernel; one aimed
 * at a process group passes only when every member is the cage's; `-1`
 * (everyone) and anything else answer EPERM, as Landlock's scope does.
 * The target is a number, so what was judged is what the kernel gets,
 * short of the target exiting and its pid being reused in between.
 *
 * A `bind` on a socket that is not an internet socket is handed back to
 * the kernel (Landlock decides where a socket file may be made), as an
 * MCP server's Unix `connect` is. A `listen` never is: an unbound
 * internet socket swapped in under that number would pick a port on
 * every address.
 *
 * The gateway holds this process, not the server: it relays the
 * server's exit and the signals sent to it, kills a server that outlives
 * SIGTERM, and the server is killed if this process is.
 */
#ifdef __linux__

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <linux/seccomp.h>
#include <linux/sock_diag.h>
#include <linux/unix_diag.h>
#include <stddef.h>
#include <sys/sysmacros.h>
#include <sys/un.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/resource.h>
#include <sys/signalfd.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#ifndef SECCOMP_GET_NOTIF_SIZES
#define SECCOMP_GET_NOTIF_SIZES 3
#endif

/* How long a server may outlive a SIGTERM sent to this process. The
 * gateway kills what it holds a second after its own SIGTERM, and that
 * would be this process, not the server. */
#define RV_CONNECTOR_GRACE_MILLISECONDS 500

/* Sends descriptor `fd` over the Unix socket `channel`. 0 or -1. */
static int rv_connector_send(int channel, int fd) {
    char byte = 'l';
    struct iovec data = { .iov_base = &byte, .iov_len = 1 };
    union {
        struct cmsghdr header;
        char space[CMSG_SPACE(sizeof(int))];
    } control;
    struct msghdr message;
    struct cmsghdr *header;

    memset(&control, 0, sizeof(control));
    memset(&message, 0, sizeof(message));
    message.msg_iov = &data;
    message.msg_iovlen = 1;
    message.msg_control = control.space;
    message.msg_controllen = sizeof(control.space);
    header = CMSG_FIRSTHDR(&message);
    header->cmsg_level = SOL_SOCKET;
    header->cmsg_type = SCM_RIGHTS;
    header->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(header), &fd, sizeof(int));
    return sendmsg(channel, &message, MSG_NOSIGNAL) == 1 ? 0 : -1;
}

/* The descriptor sent over `channel`, or -1 when the other end closed
 * without sending one. */
static int rv_connector_receive(int channel) {
    char byte = 0;
    struct iovec data = { .iov_base = &byte, .iov_len = 1 };
    union {
        struct cmsghdr header;
        char space[CMSG_SPACE(sizeof(int))];
    } control;
    struct msghdr message;
    struct cmsghdr *header;
    ssize_t count;
    int fd = -1;

    memset(&control, 0, sizeof(control));
    memset(&message, 0, sizeof(message));
    message.msg_iov = &data;
    message.msg_iovlen = 1;
    message.msg_control = control.space;
    message.msg_controllen = sizeof(control.space);
    do {
        count = recvmsg(channel, &message, MSG_CMSG_CLOEXEC);
    } while (count < 0 && errno == EINTR);
    if (count != 1 || (message.msg_flags & MSG_CTRUNC) != 0) {
        return -1;
    }
    header = CMSG_FIRSTHDR(&message);
    if (header == NULL || header->cmsg_level != SOL_SOCKET || header->cmsg_type != SCM_RIGHTS
        || header->cmsg_len != CMSG_LEN(sizeof(int))) {
        return -1;
    }
    memcpy(&fd, CMSG_DATA(header), sizeof(int));
    return fd;
}

/* The process (thread group) that thread `thread` belongs to, from
 * /proc; 0 when it cannot be read. */
static pid_t rv_connector_process(pid_t thread) {
    char path[64];
    char text[2048];
    char *line;
    ssize_t count;
    int fd;

    snprintf(path, sizeof(path), "/proc/%d/status", (int)thread);
    fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return 0;
    }
    count = read(fd, text, sizeof(text) - 1);
    close(fd);
    if (count <= 0) {
        return 0;
    }
    text[count] = '\0';
    line = strstr(text, "\nTgid:");
    return line == NULL ? 0 : (pid_t)strtol(line + 6, NULL, 10);
}

/* This process's own copy of descriptor `number` of `process`, or -1.
 * `listener` and `id`, when given, are the notification this is for: the
 * process is checked to be the one still waiting on it, so that a pid
 * reused since the notification is not read from. */
static int rv_connector_take(pid_t process, int number, int listener, const __u64 *id) {
    int handle = (int)syscall(SYS_pidfd_open, process, 0u);
    int copy = -1;
    int failure;

    if (handle < 0) {
        return -1;
    }
    if (id != NULL && ioctl(listener, SECCOMP_IOCTL_NOTIF_ID_VALID, id) != 0) {
        failure = ENOENT;
    } else {
        copy = (int)syscall(SYS_pidfd_getfd, handle, number, 0u);
        failure = errno;
    }
    close(handle);
    errno = failure;
    return copy;
}

/* Whether this process can do for `server` what a connection needs:
 * find its process in /proc and copy a descriptor from it. A host that
 * forbids either (no /proc, kernel.yama.ptrace_scope 2 or 3, a container
 * that filters the calls) has errno set and gets no server. */
static int rv_connector_can_serve(pid_t server) {
    int copy;

    if (rv_connector_process(server) != server) {
        errno = ENOENT;
        return 0;
    }
    copy = rv_connector_take(server, STDIN_FILENO, -1, NULL);
    if (copy >= 0) {
        close(copy);
        return 1;
    }
    /* A server started with no standard input has nothing to copy. */
    return errno == EBADF;
}


/* How many sockets the cage may have bound through this process that
 * are still known; the oldest is forgotten first, and a connection to a
 * forgotten one is refused. */
#define RV_CONNECTOR_BOUND_LIMIT 1024

struct rv_connector_state {
    unsigned short proxy_port;
    int loopback_listen;
    /* The kernel's Landlock ABI: abstract Unix sockets are scoped from 6. */
    int abi;
    /* Inodes of the sockets bound for the cage, a ring. */
    unsigned long bound[RV_CONNECTOR_BOUND_LIMIT];
    size_t bound_count;
    size_t bound_next;
};

static void rv_connector_remember(struct rv_connector_state *state, unsigned long inode) {
    state->bound[state->bound_next] = inode;
    state->bound_next = (state->bound_next + 1) % RV_CONNECTOR_BOUND_LIMIT;
    if (state->bound_count < RV_CONNECTOR_BOUND_LIMIT) {
        state->bound_count++;
    }
}

static int rv_connector_remembers(const struct rv_connector_state *state, unsigned long inode) {
    size_t index;
    for (index = 0; index < state->bound_count; index++) {
        if (state->bound[index] == inode) {
            return 1;
        }
    }
    return 0;
}

static unsigned long rv_connector_inode(int sock) {
    struct stat info;
    return fstat(sock, &info) == 0 ? (unsigned long)info.st_ino : 0;
}

static int rv_connector_is_loopback4(const struct sockaddr_in *address) {
    return (ntohl(address->sin_addr.s_addr) >> 24) == IN_LOOPBACKNET;
}

static int rv_connector_is_loopback6(const struct sockaddr_in6 *address) {
    return IN6_IS_ADDR_LOOPBACK(&address->sin6_addr)
        || (IN6_IS_ADDR_V4MAPPED(&address->sin6_addr) && address->sin6_addr.s6_addr[12] == IN_LOOPBACKNET);
}

/* One hex digit's value, or -1. */
static int rv_connector_hex(char digit) {
    if (digit >= '0' && digit <= '9') {
        return digit - '0';
    }
    if (digit >= 'A' && digit <= 'F') {
        return digit - 'A' + 10;
    }
    if (digit >= 'a' && digit <= 'f') {
        return digit - 'a' + 10;
    }
    return -1;
}

/* Parses a /proc/net/tcp{,6} address ("0100007F:1F90"): `bytes` raw
 * address bytes as the kernel prints them (each 32-bit word in host
 * order), then the port. 0 or -1. */
static int rv_connector_parse_address(const char *text, unsigned char *raw, size_t bytes, unsigned short *port) {
    size_t index;
    unsigned int value = 0;
    for (index = 0; index < bytes * 2; index++) {
        int high = rv_connector_hex(text[index]);
        if (high < 0) {
            return -1;
        }
        if (index % 2 == 1) {
            raw[index / 2] = (unsigned char)((rv_connector_hex(text[index - 1]) << 4) | high);
        }
    }
    if (text[bytes * 2] != ':') {
        return -1;
    }
    for (index = bytes * 2 + 1; index < bytes * 2 + 5; index++) {
        int digit = rv_connector_hex(text[index]);
        if (digit < 0) {
            return -1;
        }
        value = (value << 4) | (unsigned int)digit;
    }
    *port = (unsigned short)value;
    return 0;
}

/* The address of the listening socket on loopback port `port` that this
 * process bound for the cage, from /proc/net/tcp (`family` AF_INET) or
 * tcp6. 1 when found, 0 when not. Each 32-bit word of the printed
 * address is in host order; this process runs on the host it reads. */
static int rv_connector_find_listener(
    const struct rv_connector_state *state, int family, unsigned short port, struct sockaddr_storage *found) {
    const char *path = family == AF_INET ? "/proc/net/tcp" : "/proc/net/tcp6";
    const size_t bytes = family == AF_INET ? 4 : 16;
    char line[512];
    FILE *table = fopen(path, "re");
    int result = 0;

    if (table == NULL) {
        return 0;
    }
    /* The header line. */
    if (fgets(line, sizeof(line), table) == NULL) {
        fclose(table);
        return 0;
    }
    while (result == 0 && fgets(line, sizeof(line), table) != NULL) {
        unsigned char raw[16];
        unsigned short local_port;
        unsigned long inode;
        char local[64];
        char remote[64];
        char status[8];
        uint32_t word;
        size_t index;

        if (sscanf(line, " %*s %63s %63s %7s %*s %*s %*s %*s %*s %lu", local, remote, status, &inode) != 4) {
            continue;
        }
        if (strcmp(status, "0A") != 0 || rv_connector_parse_address(local, raw, bytes, &local_port) != 0
            || local_port != port || !rv_connector_remembers(state, inode)) {
            continue;
        }
        /* The kernel prints each word with %08X of its in-memory value. */
        for (index = 0; index < bytes; index += 4) {
            word = ((uint32_t)raw[index] << 24) | ((uint32_t)raw[index + 1] << 16) | ((uint32_t)raw[index + 2] << 8)
                | (uint32_t)raw[index + 3];
            memcpy(&raw[index], &word, 4);
        }
        memset(found, 0, sizeof(*found));
        if (family == AF_INET) {
            struct sockaddr_in *address = (struct sockaddr_in *)found;
            address->sin_family = AF_INET;
            address->sin_port = htons(port);
            memcpy(&address->sin_addr, raw, 4);
            result = rv_connector_is_loopback4(address);
        } else {
            struct sockaddr_in6 *address = (struct sockaddr_in6 *)found;
            address->sin6_family = AF_INET6;
            address->sin6_port = htons(port);
            memcpy(&address->sin6_addr, raw, 16);
            result = rv_connector_is_loopback6(address);
        }
    }
    fclose(table);
    return result;
}

/* Reads what `connect` or `bind` (fd, address, length) asked for, into
 * `asked`. 0, or a negative errno. */
static int rv_connector_read_address(
    pid_t process, const struct seccomp_notif *request, struct sockaddr_storage *asked, size_t *length) {
    struct iovec local;
    struct iovec remote;

    if ((int)request->data.args[2] < (int)sizeof(sa_family_t)) {
        return -EINVAL;
    }
    *length = (size_t)(int)request->data.args[2];
    if (*length > sizeof(*asked)) {
        *length = sizeof(*asked);
    }
    memset(asked, 0, sizeof(*asked));
    local.iov_base = asked;
    local.iov_len = *length;
    remote.iov_base = (void *)(unsigned long)request->data.args[1];
    remote.iov_len = *length;
    if (process_vm_readv(process, &local, 1, &remote, 1, 0) != (ssize_t)*length) {
        return -EFAULT;
    }
    return 0;
}


/* The socket inode (sockfs) of the listening Unix socket bound at the
 * file `dev`/`ino`, from the kernel's socket diagnostics; 0 when none is
 * listening there or the diagnostics cannot be read. */
static unsigned long rv_connector_unix_listener(dev_t dev, ino_t ino) {
    struct {
        struct nlmsghdr header;
        struct unix_diag_req request;
    } ask;
    struct sockaddr_nl kernel;
    /* The kernel's own encoding of a device number, as diagnostics print it. */
    const unsigned int wanted_dev = (major(dev) << 20) | minor(dev);
    unsigned long found = 0;
    long buffer[8192 / sizeof(long)];
    int done = 0;
    int link = socket(AF_NETLINK, SOCK_DGRAM | SOCK_CLOEXEC, NETLINK_SOCK_DIAG);

    if (link < 0) {
        return 0;
    }
    memset(&ask, 0, sizeof(ask));
    ask.header.nlmsg_len = sizeof(ask);
    ask.header.nlmsg_type = SOCK_DIAG_BY_FAMILY;
    ask.header.nlmsg_flags = NLM_F_REQUEST | NLM_F_DUMP;
    ask.request.sdiag_family = AF_UNIX;
    ask.request.udiag_states = 1u << 10; /* TCP_LISTEN */
    ask.request.udiag_show = UDIAG_SHOW_VFS;
    memset(&kernel, 0, sizeof(kernel));
    kernel.nl_family = AF_NETLINK;
    if (sendto(link, &ask, sizeof(ask), 0, (struct sockaddr *)&kernel, sizeof(kernel)) != (ssize_t)sizeof(ask)) {
        close(link);
        return 0;
    }
    while (!done) {
        ssize_t count = recv(link, buffer, sizeof(buffer), 0);
        struct nlmsghdr *header = (struct nlmsghdr *)buffer;
        if (count <= 0) {
            break;
        }
        for (; NLMSG_OK(header, (unsigned int)count); header = NLMSG_NEXT(header, count)) {
            struct unix_diag_msg *message;
            struct rtattr *attribute;
            unsigned int left;
            if (header->nlmsg_type == NLMSG_DONE || header->nlmsg_type == NLMSG_ERROR) {
                done = 1;
                break;
            }
            message = NLMSG_DATA(header);
            left = header->nlmsg_len - NLMSG_LENGTH(sizeof(*message));
            for (attribute = (struct rtattr *)(message + 1); RTA_OK(attribute, left);
                 attribute = RTA_NEXT(attribute, left)) {
                struct unix_diag_vfs vfs;
                if (attribute->rta_type != UNIX_DIAG_VFS || RTA_PAYLOAD(attribute) < (int)sizeof(vfs)) {
                    continue;
                }
                memcpy(&vfs, RTA_DATA(attribute), sizeof(vfs));
                if (vfs.udiag_vfs_ino == (unsigned int)ino && vfs.udiag_vfs_dev == wanted_dev && found == 0) {
                    found = message->udiag_ino;
                }
            }
        }
    }
    close(link);
    return found;
}

/* `connect` on the cage's Unix socket `sock` to what it asked for. */
static int rv_connector_connect_unix(const struct rv_connector_state *state, pid_t process, int sock,
    const struct sockaddr_storage *asked, size_t length) {
    const struct sockaddr_un *address = (const struct sockaddr_un *)asked;
    const size_t path_offset = offsetof(struct sockaddr_un, sun_path);
    char path[sizeof(address->sun_path) + 64];
    char through[64];
    struct sockaddr_un target;
    struct stat info;
    size_t size;
    int handle;
    int result;

    if (asked->ss_family != AF_UNIX || length <= path_offset) {
        return -EINVAL;
    }
    size = length - path_offset;
    if (address->sun_path[0] == '\0') {
        /* Abstract: Landlock keeps the cage to its own from ABI 6. */
        return state->abi >= 6 ? 1 : -EACCES;
    }
    if (memchr(address->sun_path, '\0', size) != NULL) {
        size = strlen(address->sun_path);
    }
    if (address->sun_path[0] == '/') {
        memcpy(path, address->sun_path, size);
        path[size] = '\0';
    } else {
        int prefix = snprintf(path, sizeof(path), "/proc/%d/cwd/", (int)process);
        memcpy(path + prefix, address->sun_path, size);
        path[prefix + size] = '\0';
    }
    /* A link to a socket is followed, as connect follows it; what is
     * checked is the socket found. */
    handle = open(path, O_PATH | O_CLOEXEC);
    if (handle < 0) {
        return -errno;
    }
    if (fstat(handle, &info) != 0 || !S_ISSOCK(info.st_mode)) {
        close(handle);
        return -ECONNREFUSED;
    }
    if (!rv_connector_remembers(state, rv_connector_unix_listener(info.st_dev, info.st_ino))) {
        close(handle);
        return -EACCES;
    }
    memset(&target, 0, sizeof(target));
    target.sun_family = AF_UNIX;
    snprintf(through, sizeof(through), "/proc/self/fd/%d", handle);
    memcpy(target.sun_path, through, strlen(through));
    result = connect(sock, (const struct sockaddr *)&target, sizeof(target));
    result = result == 0 ? 0 : -errno;
    close(handle);
    return result;
}

/* `bind` on the cage's internet socket `sock`: to loopback only. */
static int rv_connector_bind(struct rv_connector_state *state, int sock, int domain,
    const struct sockaddr_storage *asked, size_t length) {
    struct sockaddr_in to4;
    struct sockaddr_in6 to6;
    const struct sockaddr_in *asked4 = (const struct sockaddr_in *)asked;
    const struct sockaddr_in6 *asked6 = (const struct sockaddr_in6 *)asked;
    int result;

    if (domain == AF_INET && asked->ss_family == AF_INET && length >= sizeof(*asked4)) {
        memset(&to4, 0, sizeof(to4));
        to4.sin_family = AF_INET;
        to4.sin_port = asked4->sin_port;
        if (asked4->sin_addr.s_addr == htonl(INADDR_ANY)) {
            to4.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        } else if (rv_connector_is_loopback4(asked4)) {
            to4.sin_addr = asked4->sin_addr;
        } else {
            return -EACCES;
        }
        result = bind(sock, (const struct sockaddr *)&to4, sizeof(to4));
    } else if (domain == AF_INET6 && asked->ss_family == AF_INET6 && length >= sizeof(*asked6)) {
        memset(&to6, 0, sizeof(to6));
        to6.sin6_family = AF_INET6;
        to6.sin6_port = asked6->sin6_port;
        if (IN6_IS_ADDR_UNSPECIFIED(&asked6->sin6_addr)) {
            to6.sin6_addr = in6addr_loopback;
        } else if (rv_connector_is_loopback6(asked6)) {
            to6.sin6_addr = asked6->sin6_addr;
        } else {
            return -EACCES;
        }
        result = bind(sock, (const struct sockaddr *)&to6, sizeof(to6));
    } else {
        return -EACCES;
    }
    if (result != 0) {
        return -errno;
    }
    rv_connector_remember(state, rv_connector_inode(sock));
    return 0;
}

/* `listen` on the cage's socket `sock`. */
static int rv_connector_listen(struct rv_connector_state *state, int sock, int domain, int backlog) {
    struct sockaddr_storage bound;
    socklen_t size = sizeof(bound);

    if (domain == AF_INET || domain == AF_INET6) {
        memset(&bound, 0, sizeof(bound));
        if (getsockname(sock, (struct sockaddr *)&bound, &size) != 0) {
            return -errno;
        }
        if (!rv_connector_remembers(state, rv_connector_inode(sock))) {
            return -EACCES;
        }
        if (bound.ss_family == AF_INET) {
            const struct sockaddr_in *address = (const struct sockaddr_in *)&bound;
            if (address->sin_port == 0 || !rv_connector_is_loopback4(address)) {
                return -EACCES;
            }
        } else if (bound.ss_family == AF_INET6) {
            const struct sockaddr_in6 *address = (const struct sockaddr_in6 *)&bound;
            if (address->sin6_port == 0 || !rv_connector_is_loopback6(address)) {
                return -EACCES;
            }
        } else {
            return -EACCES;
        }
    } else if (domain != AF_UNIX) {
        return -EACCES;
    }
    if (listen(sock, backlog) != 0) {
        return -errno;
    }
    if (domain == AF_UNIX) {
        /* The one a connect from the cage may reach. */
        rv_connector_remember(state, rv_connector_inode(sock));
    }
    return 0;
}

/* `connect` to loopback `port` that is not the proxy's: to a socket this
 * process bound for the cage, at that socket's own address. */
static int rv_connector_connect_local(const struct rv_connector_state *state, int sock, int domain, unsigned short port) {
    struct sockaddr_storage target;
    struct sockaddr_in6 mapped;

    if (domain == AF_INET) {
        if (!rv_connector_find_listener(state, AF_INET, port, &target)) {
            return -ECONNREFUSED;
        }
        return connect(sock, (const struct sockaddr *)&target, sizeof(struct sockaddr_in)) == 0 ? 0 : -errno;
    }
    if (rv_connector_find_listener(state, AF_INET6, port, &target)) {
        return connect(sock, (const struct sockaddr *)&target, sizeof(struct sockaddr_in6)) == 0 ? 0 : -errno;
    }
    if (rv_connector_find_listener(state, AF_INET, port, &target)) {
        /* An IPv6 socket reaches an IPv4 listener at ::ffff:127.x.y.z. */
        memset(&mapped, 0, sizeof(mapped));
        mapped.sin6_family = AF_INET6;
        mapped.sin6_port = htons(port);
        mapped.sin6_addr.s6_addr[10] = 0xff;
        mapped.sin6_addr.s6_addr[11] = 0xff;
        memcpy(&mapped.sin6_addr.s6_addr[12], &((const struct sockaddr_in *)&target)->sin_addr, 4);
        return connect(sock, (const struct sockaddr *)&mapped, sizeof(mapped)) == 0 ? 0 : -errno;
    }
    return -ECONNREFUSED;
}

/* The parent of process `pid`, from /proc; 0 when it cannot be read. */
static pid_t rv_connector_parent(pid_t pid) {
    char path[64];
    char text[1024];
    char *after;
    ssize_t count;
    int fd;

    snprintf(path, sizeof(path), "/proc/%d/stat", (int)pid);
    fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return 0;
    }
    count = read(fd, text, sizeof(text) - 1);
    close(fd);
    if (count <= 0) {
        return 0;
    }
    text[count] = '\0';
    /* "pid (comm) state ppid ...": comm may hold spaces and parentheses. */
    after = strrchr(text, ')');
    if (after == NULL) {
        return 0;
    }
    return (pid_t)strtol(after + 4, NULL, 10);
}

/* Whether process `pid` descends from this process (and is not it). */
static int rv_connector_in_cage(pid_t pid) {
    const pid_t self = getpid();
    int steps;

    if (pid <= 1 || pid == self) {
        return 0;
    }
    for (steps = 0; steps < 4096 && pid > 1; steps++) {
        pid = rv_connector_parent(pid);
        if (pid == self) {
            return 1;
        }
    }
    return 0;
}

/* Whether process group `group` is the cage's alone: 1 when every
 * member is, 0 when one is not, -ESRCH when it has none. */
static int rv_connector_group_in_cage(pid_t group) {
    DIR *processes = opendir("/proc");
    struct dirent *entry;
    int members = 0;
    int result = 1;

    if (processes == NULL) {
        return 0;
    }
    while (result == 1 && (entry = readdir(processes)) != NULL) {
        char *end;
        long pid = strtol(entry->d_name, &end, 10);
        if (*end != '\0' || pid <= 0) {
            continue;
        }
        if (getpgid((pid_t)pid) != group) {
            continue;
        }
        members++;
        if (!rv_connector_in_cage((pid_t)pid)) {
            result = 0;
        }
    }
    closedir(processes);
    return result == 1 && members == 0 ? -ESRCH : result;
}

/* The answer to a signal the cage sends: 1 to hand it to the kernel, or
 * a negative errno. */
static int rv_connector_signal(int listener, const struct seccomp_notif *request, pid_t caller) {
    const int nr = request->data.nr;
    const pid_t first = (pid_t)(int)request->data.args[0];
    pid_t target;
    int group;

    if (nr == SYS_pidfd_send_signal) {
        char path[64];
        char text[512];
        char *line;
        ssize_t count;
        int copy = rv_connector_take(caller, (int)first, listener, &request->id);
        int fd;
        if (copy < 0) {
            return errno == EBADF ? -EBADF : -EPERM;
        }
        snprintf(path, sizeof(path), "/proc/self/fdinfo/%d", copy);
        fd = open(path, O_RDONLY | O_CLOEXEC);
        close(copy);
        if (fd < 0) {
            return -EPERM;
        }
        count = read(fd, text, sizeof(text) - 1);
        close(fd);
        text[count > 0 ? count : 0] = '\0';
        line = strstr(text, "\nPid:");
        if (line == NULL) {
            /* Not a pidfd: the kernel says so. */
            return 1;
        }
        target = (pid_t)strtol(line + 5, NULL, 10);
        return target <= 0 ? -ESRCH : (rv_connector_in_cage(target) ? 1 : -EPERM);
    }
    if (nr == SYS_tkill) {
        target = rv_connector_process(first);
        return target == caller || rv_connector_in_cage(target) ? 1 : -EPERM;
    }
    if (nr == SYS_tgkill || nr == SYS_rt_tgsigqueueinfo) {
        return first == caller || rv_connector_in_cage(first) ? 1 : -EPERM;
    }
    /* kill and rt_sigqueueinfo: a process, a group, or everyone. */
    if (first > 0) {
        return first == caller || rv_connector_in_cage(first) ? 1 : -EPERM;
    }
    if (first == -1) {
        return -EPERM;
    }
    group = rv_connector_group_in_cage(first == 0 ? getpgid(caller) : -first);
    return group == 1 ? 1 : (group < 0 ? group : -EPERM);
}

/* The answer to one `connect`, `bind` or `listen` the cage made. */
static void rv_connector_answer(int listener, const struct seccomp_notif *request,
    struct seccomp_notif_resp *answer, struct rv_connector_state *state) {
    const unsigned short port = state->proxy_port;
    struct sockaddr_storage asked;
    struct sockaddr_in to_proxy;
    struct sockaddr_in6 to_proxy6;
    struct sockaddr unspecified;
    const struct sockaddr_in *asked4 = (const struct sockaddr_in *)&asked;
    const struct sockaddr_in6 *asked6 = (const struct sockaddr_in6 *)&asked;
    socklen_t size = sizeof(int);
    size_t length;
    pid_t process;
    int domain = 0;
    int result;
    int sock;
    const int nr = request->data.nr;

    answer->id = request->id;
    answer->val = 0;
    answer->flags = 0;
    answer->error = -EACCES;
    if (state->loopback_listen
        && (nr == SYS_kill || nr == SYS_tkill || nr == SYS_tgkill || nr == SYS_rt_sigqueueinfo
            || nr == SYS_rt_tgsigqueueinfo || nr == SYS_pidfd_send_signal)) {
        process = rv_connector_process((pid_t)request->pid);
        result = process > 0 ? rv_connector_signal(listener, request, process) : -EPERM;
        if (result == 1) {
            answer->error = 0;
            answer->flags = SECCOMP_USER_NOTIF_FLAG_CONTINUE;
        } else {
            answer->error = result;
        }
        return;
    }
    if (nr != SYS_connect && !(state->loopback_listen && (nr == SYS_bind || nr == SYS_listen))) {
        return;
    }
    process = rv_connector_process((pid_t)request->pid);
    if (process <= 0) {
        return;
    }
    sock = rv_connector_take(process, (int)request->data.args[0], listener, &request->id);
    if (sock < 0) {
        if (errno == EBADF) {
            answer->error = -EBADF;
        }
        return;
    }
    if (getsockopt(sock, SOL_SOCKET, SO_DOMAIN, &domain, &size) != 0) {
        answer->error = -ENOTSOCK;
        close(sock);
        return;
    }
    if (nr == SYS_listen) {
        answer->error = rv_connector_listen(state, sock, domain, (int)request->data.args[1]);
        close(sock);
        return;
    }
    if (domain == AF_UNIX && state->loopback_listen) {
        result = rv_connector_read_address(process, request, &asked, &length);
        if (result == 0 && nr == SYS_bind) {
            /* Landlock decides where a socket file is made; an abstract
             * name is the cage's own only from ABI 6. */
            const struct sockaddr_un *address = (const struct sockaddr_un *)&asked;
            result = asked.ss_family == AF_UNIX && length > offsetof(struct sockaddr_un, sun_path)
                    && address->sun_path[0] == '\0' && state->abi < 6
                ? -EACCES
                : 1;
        } else if (result == 0) {
            result = rv_connector_connect_unix(state, process, sock, &asked, length);
        }
        if (result == 1) {
            answer->error = 0;
            answer->flags = SECCOMP_USER_NOTIF_FLAG_CONTINUE;
        } else {
            answer->error = result;
        }
        close(sock);
        return;
    }
    if (domain != AF_INET && domain != AF_INET6) {
        /* The kernel carries it out, and Landlock decides it there. */
        answer->error = 0;
        answer->flags = SECCOMP_USER_NOTIF_FLAG_CONTINUE;
        close(sock);
        return;
    }

    /* connect(fd, address, length): what was asked for, to refuse what
     * is not the proxy. */
    result = rv_connector_read_address(process, request, &asked, &length);
    if (result != 0) {
        answer->error = result;
        close(sock);
        return;
    }
    if (nr == SYS_bind) {
        answer->error = rv_connector_bind(state, sock, domain, &asked, length);
        close(sock);
        return;
    }
    if (asked.ss_family == AF_UNSPEC) {
        /* Dissolves a connection; it makes none. */
        memset(&unspecified, 0, sizeof(unspecified));
        unspecified.sa_family = AF_UNSPEC;
        result = connect(sock, &unspecified, sizeof(unspecified));
    } else if (domain == AF_INET && asked.ss_family == AF_INET && length >= sizeof(*asked4)
        && asked4->sin_port == htons(port) && (ntohl(asked4->sin_addr.s_addr) >> 24) == IN_LOOPBACKNET) {
        memset(&to_proxy, 0, sizeof(to_proxy));
        to_proxy.sin_family = AF_INET;
        to_proxy.sin_port = htons(port);
        to_proxy.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        result = connect(sock, (const struct sockaddr *)&to_proxy, sizeof(to_proxy));
    } else if (domain == AF_INET6 && asked.ss_family == AF_INET6 && length >= sizeof(*asked6)
        && asked6->sin6_port == htons(port)
        && (IN6_IS_ADDR_LOOPBACK(&asked6->sin6_addr)
            || (IN6_IS_ADDR_V4MAPPED(&asked6->sin6_addr) && asked6->sin6_addr.s6_addr[12] == IN_LOOPBACKNET))) {
        /* The proxy listens on 127.0.0.1: reached from an IPv6 socket as
         * ::ffff:127.0.0.1. */
        memset(&to_proxy6, 0, sizeof(to_proxy6));
        to_proxy6.sin6_family = AF_INET6;
        to_proxy6.sin6_port = htons(port);
        to_proxy6.sin6_addr.s6_addr[10] = 0xff;
        to_proxy6.sin6_addr.s6_addr[11] = 0xff;
        to_proxy6.sin6_addr.s6_addr[12] = IN_LOOPBACKNET;
        to_proxy6.sin6_addr.s6_addr[15] = 1;
        result = connect(sock, (const struct sockaddr *)&to_proxy6, sizeof(to_proxy6));
    } else if (state->loopback_listen && domain == AF_INET && asked.ss_family == AF_INET && length >= sizeof(*asked4)
        && rv_connector_is_loopback4(asked4)) {
        answer->error = rv_connector_connect_local(state, sock, domain, ntohs(asked4->sin_port));
        close(sock);
        return;
    } else if (state->loopback_listen && domain == AF_INET6 && asked.ss_family == AF_INET6
        && length >= sizeof(*asked6) && rv_connector_is_loopback6(asked6)) {
        answer->error = rv_connector_connect_local(state, sock, domain, ntohs(asked6->sin6_port));
        close(sock);
        return;
    } else {
        close(sock);
        return;
    }
    answer->error = result == 0 ? 0 : -errno;
    close(sock);
}

/* Ends this process the way the server ended. */
static int rv_connector_finish(int status) {
    struct rlimit none = { 0, 0 };
    sigset_t unblocked;
    int number;

    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    number = WIFSIGNALED(status) ? WTERMSIG(status) : SIGKILL;
    /* Die of the same signal, without a core file of our own. */
    setrlimit(RLIMIT_CORE, &none);
    signal(number, SIG_DFL);
    sigemptyset(&unblocked);
    sigaddset(&unblocked, number);
    sigprocmask(SIG_UNBLOCK, &unblocked, NULL);
    raise(number);
    return 128 + number;
}

static long rv_connector_now(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (long)now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

/* The signals this process passes on to the server, and SIGCHLD. The
 * caller blocks them before the server exists, so none is lost. */
static void rv_connector_signals(sigset_t *signals) {
    sigemptyset(signals);
    sigaddset(signals, SIGCHLD);
    sigaddset(signals, SIGTERM);
    sigaddset(signals, SIGINT);
    sigaddset(signals, SIGHUP);
    sigaddset(signals, SIGQUIT);
}

/* Serves the cage's connections until `server` ends; returns the exit
 * status for this process (or dies of the signal the server died of). */
static int rv_connector_serve(int listener, pid_t server, unsigned short port, int loopback_listen) {
    static struct rv_connector_state state;
    struct seccomp_notif_sizes sizes;
    struct seccomp_notif *request;
    struct seccomp_notif_resp *answer;
    struct signalfd_siginfo heard;
    struct pollfd watched[2];
    sigset_t signals;
    size_t request_size;
    size_t answer_size;
    long kill_at = 0;
    int signal_fd;
    int status;
    int ready;
    int wait;

    memset(&state, 0, sizeof(state));
    state.proxy_port = port;
    state.loopback_listen = loopback_listen;
    state.abi = rv_landlock_abi();
    rv_connector_signals(&signals);
    signal_fd = signalfd(-1, &signals, SFD_CLOEXEC);
    request_size = sizeof(*request);
    answer_size = sizeof(*answer);
    if (syscall(SYS_seccomp, SECCOMP_GET_NOTIF_SIZES, 0u, &sizes) == 0) {
        request_size = sizes.seccomp_notif > request_size ? sizes.seccomp_notif : request_size;
        answer_size = sizes.seccomp_notif_resp > answer_size ? sizes.seccomp_notif_resp : answer_size;
    }
    request = calloc(1, request_size);
    answer = calloc(1, answer_size);
    if (signal_fd < 0 || request == NULL || answer == NULL) {
        kill(server, SIGKILL);
        return 125;
    }
    for (;;) {
        wait = -1;
        if (kill_at != 0) {
            long left = kill_at - rv_connector_now();
            if (left <= 0) {
                kill(server, SIGKILL);
                kill_at = 0;
            } else {
                wait = (int)left;
            }
        }
        watched[0].fd = listener;
        watched[0].events = POLLIN;
        watched[0].revents = 0;
        watched[1].fd = signal_fd;
        watched[1].events = POLLIN;
        watched[1].revents = 0;
        ready = poll(watched, 2, wait);
        if (ready < 0 && errno != EINTR) {
            kill(server, SIGKILL);
            return 125;
        }
        if (ready <= 0) {
            continue;
        }
        if ((watched[1].revents & POLLIN) != 0 && read(signal_fd, &heard, sizeof(heard)) == (ssize_t)sizeof(heard)) {
            if (heard.ssi_signo == SIGCHLD) {
                pid_t ended;
                int other;
                if (waitpid(server, &status, WNOHANG) == server) {
                    return rv_connector_finish(status);
                }
                /* Orphans of the cage this process adopted (a subreaper). */
                do {
                    ended = waitpid(-1, &other, WNOHANG);
                } while (ended > 0 && ended != server);
                if (ended == server) {
                    return rv_connector_finish(other);
                }
            } else {
                kill(server, (int)heard.ssi_signo);
                if (heard.ssi_signo == SIGTERM && kill_at == 0) {
                    kill_at = rv_connector_now() + RV_CONNECTOR_GRACE_MILLISECONDS;
                }
            }
        }
        if ((watched[0].revents & POLLIN) != 0) {
            memset(request, 0, request_size);
            memset(answer, 0, answer_size);
            if (ioctl(listener, SECCOMP_IOCTL_NOTIF_RECV, request) == 0) {
                rv_connector_answer(listener, request, answer, &state);
                /* A caller that is gone by now has no use for the answer. */
                (void)ioctl(listener, SECCOMP_IOCTL_NOTIF_SEND, answer);
            }
        } else if ((watched[0].revents & (POLLHUP | POLLERR | POLLNVAL)) != 0) {
            /* Nothing in the cage is left to ask; the server's exit follows. */
            listener = -1;
        }
    }
}

#endif
