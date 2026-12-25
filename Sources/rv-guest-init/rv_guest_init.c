/*
 * rv-guest-init: PID 1 of an rv box under Firecracker on Linux.
 *
 * The VM's initramfs holds this program and rv-guest-relay and nothing
 * else, so the agent image boots as it was published, on x86-64 and arm64
 * alike. It:
 *
 *   1. refuses to go on when the VM has any network interface but `lo`;
 *   2. makes the root file system: the agent image (/dev/vda, EROFS,
 *      read-only, one file for every box on the host) under a scratch disk
 *      (/dev/vde) that it formats at every boot, so what a box changes in
 *      the image is gone when the VM ends; and puts the relay in it, at
 *      /.rv/rv-guest-relay, where the Mac micro-VM has it too;
 *   3. runs commands the host asks for over vsock, each on a connection of
 *      its own, with pipes or a terminal.
 *
 * The other disks are the plan's to mount (BoxGuestDevices.firecracker).
 * /rv/stage is a folder on the scratch disk that only root can enter, for
 * files on their way in.
 *
 * It takes the place vminitd has in the Mac micro-VM. vminitd is published
 * for arm64 only and speaks gRPC to Apple's Containerization library.
 *
 * Any failure before step 3 prints one line on the console and resets the
 * VM, which ends the Firecracker process: a box never runs half set up.
 *
 * Wire. The host connects to vsock port RV_GUEST_PORT; only the host (CID 2)
 * is answered. Both ways carry frames: one type byte, a 4-byte big-endian
 * length (at most RV_FRAME_MAX), then that many bytes.
 *
 *   host to guest, first          then, while the command runs
 *     A  one argument (repeat)      I  bytes for stdin
 *     E  one NAME=value (repeat)    C  close stdin
 *     D  working directory          W  terminal size, as T
 *     U  user name (default root)   S  one byte: a signal for the group
 *     T  terminal: 2-byte rows, 2-byte columns
 *     G  go
 *     P  (alone) flush the disks and end the VM
 *
 *   guest to host
 *     R  the command runs: its exec worked. Before any O.
 *     O  stdout, or the terminal    X  stderr
 *     K  4 bytes: this many more stdin bytes were taken, or dropped because
 *        the command closed its stdin
 *     Q  one byte: exit status, 128+n when a signal ended it. Last frame.
 *        With no R before it nothing ran, and X says why.
 *     F  why nothing ran. Last frame.
 *
 * A host that keeps less than RV_STDIN_MAX bytes of stdin without a K is
 * always read, so its signals arrive even when the command reads nothing.
 *
 * A connection that closes early hangs up its command's process group.
 * After a last frame the host closes the connection, not the guest.
 *
 * Not an SPM target: Scripts/build-guest-init.sh builds it statically.
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <mntent.h>
#include <net/if.h>
#include <poll.h>
#include <pwd.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/reboot.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>
/* After sys/socket.h, which it needs. */
#include <linux/vm_sockets.h>

#define RV_GUEST_PORT 29302u
#define RV_FRAME_MAX (1024u * 1024u)
#define RV_WORDS_MAX 4096
/* All arguments and environment of one request together. */
#define RV_REQUEST_MAX (4u * 1024u * 1024u)
/* Stdin held for a command that is not reading. */
#define RV_STDIN_MAX (2u * 1024u * 1024u)
/* At most 32 KiB: the guest kernel splits a larger vsock write in two, and
 * QEMU's vhost-device-vsock drops the halves and stalls. Firecracker takes
 * either. */
#define RV_CHUNK 32768

/* ---- small helpers ---- */

static void say(const char *what) {
    (void)dprintf(STDERR_FILENO, "rv-guest-init: %s\n", what);
}

/* The VM ends when the guest resets (`reboot=k`). */
static void __attribute__((noreturn)) end_vm(void) {
    sync();
    // The host reads why from the console; a reset drops what it still holds.
    (void)tcdrain(STDERR_FILENO);
    (void)reboot(RB_AUTOBOOT);
    for (;;) {
        pause();
    }
}

static void __attribute__((noreturn)) fail(const char *what) {
    (void)dprintf(STDERR_FILENO, "rv-guest-init: FAILED %s: %s\n", what, strerror(errno));
    end_vm();
}

static int write_all(int fd, const void *bytes, size_t length) {
    const char *next = bytes;
    while (length > 0) {
        ssize_t wrote = write(fd, next, length);
        if (wrote < 0 && errno == EINTR) {
            continue;
        }
        if (wrote <= 0) {
            return -1;
        }
        next += wrote;
        length -= (size_t)wrote;
    }
    return 0;
}

static int read_all(int fd, void *bytes, size_t length) {
    char *next = bytes;
    while (length > 0) {
        ssize_t got = read(fd, next, length);
        if (got < 0 && errno == EINTR) {
            continue;
        }
        if (got <= 0) {
            return -1;
        }
        next += got;
        length -= (size_t)got;
    }
    return 0;
}

static int send_frame(int fd, char type, const void *bytes, size_t length) {
    unsigned char header[5] = {(unsigned char)type, (unsigned char)(length >> 24), (unsigned char)(length >> 16),
                               (unsigned char)(length >> 8), (unsigned char)length};
    return write_all(fd, header, sizeof(header)) != 0 ? -1 : write_all(fd, bytes, length);
}

/* After the last frame. Firecracker drops what the host has not read yet
 * two seconds after the guest closes, so the host closes first. */
static void await_close(int fd) {
    char rest[4096];
    struct pollfd host = {fd, POLLIN, 0};
    for (;;) {
        ssize_t got = read(fd, rest, sizeof(rest));
        if (got == 0 || (got < 0 && errno != EINTR && errno != EAGAIN)) {
            return;
        }
        if (got < 0) {
            (void)poll(&host, 1, -1);
        }
    }
}

static void __attribute__((noreturn)) refuse(int fd, const char *why) {
    if (send_frame(fd, 'F', why, strlen(why)) == 0) {
        await_close(fd);
    }
    _exit(1);
}

/* Reads one whole frame. The payload is NUL-terminated and the caller's to
 * free. Returns -1 at end of stream, on an error or an oversize frame. */
static int read_frame(int fd, char *type, char **payload, size_t *length) {
    unsigned char header[5];
    if (read_all(fd, header, sizeof(header)) != 0) {
        return -1;
    }
    size_t size = ((size_t)header[1] << 24) | ((size_t)header[2] << 16) | ((size_t)header[3] << 8) | header[4];
    if (size > RV_FRAME_MAX) {
        return -1;
    }
    char *bytes = malloc(size + 1);
    if (bytes == NULL) {
        return -1;
    }
    if (read_all(fd, bytes, size) != 0) {
        free(bytes);
        return -1;
    }
    bytes[size] = '\0';
    *type = (char)header[0];
    *payload = bytes;
    *length = size;
    return 0;
}

/* ---- boot ---- */

static void mount_or_fail(const char *source, const char *target, const char *type, unsigned long flags,
                          const char *options) {
    if (mkdir(target, 0755) != 0 && errno != EEXIST) {
        fail(target);
    }
    if (mount(source, target, type, flags, options) != 0) {
        fail(target);
    }
}

/* The wall is the missing network card, so the guest checks it too. */
static void require_no_network(void) {
    DIR *interfaces = opendir("/sys/class/net");
    if (interfaces == NULL) {
        fail("/sys/class/net");
    }
    struct dirent *entry;
    while ((entry = readdir(interfaces)) != NULL) {
        if (entry->d_name[0] != '.' && strcmp(entry->d_name, "lo") != 0) {
            errno = EPERM;
            fail("the VM has a network interface");
        }
    }
    closedir(interfaces);
}

static void raise_loopback(void) {
    struct ifreq request;
    memset(&request, 0, sizeof(request));
    memcpy(request.ifr_name, "lo", 3);
    int fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    if (fd < 0 || ioctl(fd, SIOCGIFFLAGS, &request) != 0) {
        fail("loopback");
    }
    request.ifr_flags |= IFF_UP | IFF_RUNNING;
    if (ioctl(fd, SIOCSIFFLAGS, &request) != 0) {
        fail("loopback");
    }
    close(fd);
}

/* Virtio disks appear a moment after boot; a missing one fails its mount. */
static void wait_for_disk(const char *device) {
    struct timespec tick = {0, 10 * 1000 * 1000};
    for (int i = 0; access(device, F_OK) != 0 && i < 300; i++) {
        nanosleep(&tick, NULL);
    }
}

/* The scratch disk arrives blank. The image's own mkfs.ext4 formats it:
 * the initramfs has none. */
static void format_scratch(void) {
    pid_t child = fork();
    if (child == 0) {
        char *const argv[] = {"mkfs.ext4", "-q", "-F", "-E", "lazy_itable_init=1,lazy_journal_init=1,nodiscard",
                              "-O", "^has_journal", "/dev/vde", NULL};
        char *const envp[] = {"PATH=/usr/sbin:/usr/bin:/sbin:/bin", NULL};
        if (chroot("/lower") != 0 || chdir("/") != 0) {
            _exit(126);
        }
        execve("/usr/sbin/mkfs.ext4", argv, envp);
        _exit(127);
    }
    int status = -1;
    while (child > 0 && waitpid(child, &status, 0) < 0 && errno == EINTR) {
    }
    if (child < 0 || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        fail("format the scratch disk");
    }
}

static void make_directory(const char *path, mode_t mode) {
    if (mkdir(path, mode) != 0 && errno != EEXIST) {
        fail(path);
    }
}

/* The relay belongs to this rv, not to the image, which may be older. */
static void install_relay(void) {
    static char chunk[RV_CHUNK];
    int from = open("/rv-guest-relay", O_RDONLY | O_CLOEXEC);
    make_directory("/root/.rv", 0755);
    int to = open("/root/.rv/rv-guest-relay", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0755);
    if (from < 0 || to < 0) {
        fail("/.rv/rv-guest-relay");
    }
    ssize_t got;
    while ((got = read(from, chunk, sizeof(chunk))) > 0) {
        if (write_all(to, chunk, (size_t)got) != 0) {
            fail("/.rv/rv-guest-relay");
        }
    }
    if (got < 0 || fchmod(to, 0755) != 0 || close(to) != 0) {
        fail("/.rv/rv-guest-relay");
    }
    close(from);
}

/* The image is attached read-only and shared by every box on the host;
 * what a box writes to it goes to its own scratch disk, gone at the end. */
static void enter_root(void) {
    make_directory("/root", 0755);
    make_directory("/lower", 0755);
    make_directory("/scratch", 0700);
    wait_for_disk("/dev/vda");
    wait_for_disk("/dev/vde");
    if (mount("/dev/vda", "/lower", "erofs", MS_RDONLY | MS_NOATIME, NULL) != 0) {
        fail("mount /dev/vda");
    }
    if (mount("/dev", "/lower/dev", NULL, MS_BIND, NULL) != 0) {
        fail("/lower/dev");
    }
    format_scratch();
    if (umount("/lower/dev") != 0) {
        fail("/lower/dev");
    }
    if (mount("/dev/vde", "/scratch", "ext4", MS_NOATIME, NULL) != 0) {
        fail("mount /dev/vde");
    }
    make_directory("/scratch/upper", 0755);
    make_directory("/scratch/work", 0700);
    make_directory("/scratch/stage", 0700);
    if (mount("overlay", "/root", "overlay", MS_NOATIME,
              "lowerdir=/lower,upperdir=/scratch/upper,workdir=/scratch/work") != 0) {
        fail("overlay");
    }
    install_relay();
    const char *moved[] = {"/dev", "/proc", "/sys"};
    for (size_t i = 0; i < sizeof(moved) / sizeof(moved[0]); i++) {
        char target[16];
        (void)snprintf(target, sizeof(target), "/root%s", moved[i]);
        if ((mkdir(target, 0755) != 0 && errno != EEXIST) || mount(moved[i], target, NULL, MS_MOVE, NULL) != 0) {
            fail(target);
        }
    }
    make_directory("/root/rv", 0755);
    make_directory("/root/rv/stage", 0700);
    if (mount("/scratch/stage", "/root/rv/stage", NULL, MS_BIND, NULL) != 0) {
        fail("/rv/stage");
    }
    /* An initramfs cannot be pivoted away from: move the root over it. */
    if (chdir("/root") != 0 || mount(".", "/", NULL, MS_MOVE, NULL) != 0 || chroot(".") != 0 || chdir("/") != 0) {
        fail("enter the root file system");
    }
}

/* A docker export leaves /etc/hosts empty. */
static void name_loopback(void) {
    struct stat info;
    if (stat("/etc/hosts", &info) == 0 && info.st_size > 0) {
        return;
    }
    int fd = open("/etc/hosts", O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, 0644);
    if (fd >= 0) {
        (void)dprintf(fd, "127.0.0.1 localhost rv-box\n::1 localhost\n");
        close(fd);
    }
}

static void boot(void) {
    mount_or_fail("dev", "/dev", "devtmpfs", MS_NOSUID, NULL);
    int console = open("/dev/console", O_RDWR | O_CLOEXEC);
    if (console >= 0) {
        for (int fd = 0; fd < 3; fd++) {
            (void)dup2(console, fd);
        }
        if (console > 2) {
            close(console);
        }
    }
    mount_or_fail("proc", "/proc", "proc", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL);
    mount_or_fail("sys", "/sys", "sysfs", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL);
    require_no_network();
    raise_loopback();
    enter_root();
    mount_or_fail("devpts", "/dev/pts", "devpts", MS_NOSUID | MS_NOEXEC, "mode=0620,ptmxmode=0666,gid=5");
    mount_or_fail("shm", "/dev/shm", "tmpfs", MS_NOSUID | MS_NODEV, "mode=1777");
    mount_or_fail("run", "/run", "tmpfs", MS_NOSUID | MS_NODEV, "mode=0755");
    mount_or_fail("cgroup", "/sys/fs/cgroup", "cgroup2", MS_NOSUID | MS_NODEV | MS_NOEXEC, NULL);
    /* devtmpfs makes its own ptmx; programs must get the mount above. */
    (void)unlink("/dev/ptmx");
    if (symlink("pts/ptmx", "/dev/ptmx") != 0) {
        fail("/dev/ptmx");
    }
    (void)symlink("/proc/self/fd", "/dev/fd");
    (void)symlink("/proc/self/fd/0", "/dev/stdin");
    (void)symlink("/proc/self/fd/1", "/dev/stdout");
    (void)symlink("/proc/self/fd/2", "/dev/stderr");
    if (sethostname("rv-box", 6) != 0) {
        fail("host name");
    }
    name_loopback();
}

/* ---- one command ---- */

struct request {
    char *argv[RV_WORDS_MAX + 1];
    char *envp[RV_WORDS_MAX + 1];
    size_t argc;
    size_t envc;
    const char *directory;
    const char *user;
    int terminal;
    struct winsize size;
};

static int parse_size(const char *bytes, size_t length, struct winsize *size) {
    if (length != 4) {
        return -1;
    }
    const unsigned char *b = (const unsigned char *)bytes;
    memset(size, 0, sizeof(*size));
    size->ws_row = (unsigned short)((b[0] << 8) | b[1]);
    size->ws_col = (unsigned short)((b[2] << 8) | b[3]);
    return 0;
}

/* Reads the request up to `G`. Payloads stay allocated: the process that
 * reads them execs or exits. */
static void read_request(int fd, struct request *request) {
    memset(request, 0, sizeof(*request));
    request->directory = "/";
    request->user = "root";
    size_t total = 0;
    for (;;) {
        char type;
        char *bytes;
        size_t length;
        if (read_frame(fd, &type, &bytes, &length) != 0) {
            _exit(1);
        }
        total += length;
        if (total > RV_REQUEST_MAX) {
            refuse(fd, "the request is too large");
        }
        if (strchr("AEDU", type) != NULL && type != '\0' && strlen(bytes) != length) {
            refuse(fd, "the request holds a NUL byte");
        }
        switch (type) {
        case 'A':
            if (request->argc == RV_WORDS_MAX) {
                refuse(fd, "too many arguments");
            }
            request->argv[request->argc++] = bytes;
            break;
        case 'E':
            if (request->envc == RV_WORDS_MAX) {
                refuse(fd, "too many environment entries");
            }
            request->envp[request->envc++] = bytes;
            break;
        case 'D':
            request->directory = bytes;
            break;
        case 'U':
            request->user = bytes;
            break;
        case 'T':
            if (parse_size(bytes, length, &request->size) != 0) {
                refuse(fd, "bad terminal size");
            }
            request->terminal = 1;
            break;
        case 'P':
            /* PID 1 flushes and resets. */
            (void)kill(1, SIGTERM);
            _exit(0);
        case 'G':
            if (request->argc == 0 || request->argv[0][0] != '/') {
                refuse(fd, "the command must be an absolute path");
            }
            return;
        default:
            refuse(fd, "unknown request");
        }
    }
}

/* Tells the parent that no command will run (an exec closes the pipe
 * without a byte), then exits. */
static void __attribute__((noreturn)) give_up(int began, int code) {
    (void)!write(began, "", 1);
    _exit(code);
}

/* In the child: become the user, then the command. Errors go to stderr,
 * which the host already reads, and exit 126 or 127 as a shell would. */
static void __attribute__((noreturn)) become(const struct request *request, const struct passwd *user, int began) {
    if (user->pw_uid != 0) {
        if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) {
            say("cannot set no_new_privs");
            give_up(began, 126);
        }
    }
    const char *step = "set the groups";
    int failed = initgroups(user->pw_name, user->pw_gid);
    if (failed == 0) {
        step = "set the group";
        failed = setgid(user->pw_gid);
    }
    if (failed == 0) {
        step = "set the user";
        failed = setuid(user->pw_uid);
    }
    if (failed != 0) {
        (void)dprintf(STDERR_FILENO, "rv-guest-init: cannot %s: %s\n", step, strerror(errno));
        give_up(began, 126);
    }
    if (chdir(request->directory) != 0) {
        (void)dprintf(STDERR_FILENO, "rv-guest-init: cannot enter %s: %s\n", request->directory, strerror(errno));
        give_up(began, 126);
    }
    execve(request->argv[0], request->argv, request->envp);
    int code = errno == ENOENT ? 127 : 126;
    (void)dprintf(STDERR_FILENO, "rv-guest-init: cannot run %s: %s\n", request->argv[0], strerror(errno));
    give_up(began, code);
}

/* The host's frames while a command runs, taken apart as bytes arrive so a
 * slow sender never holds up the command's output. */
struct intake {
    unsigned char header[5];
    size_t header_length;
    char *payload;
    size_t length;
    size_t filled;
};

struct stdin_queue {
    char *bytes;
    size_t start;
    size_t end;
    int closing;
};

static int queue_stdin(struct stdin_queue *queue, const char *bytes, size_t length) {
    if (queue->start > 0) {
        memmove(queue->bytes, queue->bytes + queue->start, queue->end - queue->start);
        queue->end -= queue->start;
        queue->start = 0;
    }
    if (length > RV_STDIN_MAX + RV_FRAME_MAX - queue->end) {
        return -1;
    }
    memcpy(queue->bytes + queue->end, bytes, length);
    queue->end += length;
    return 0;
}

struct session {
    int host;
    pid_t child;
    int terminal; /* the pty's main side, or -1 */
    int input;    /* where stdin goes, or -1 once closed */
    struct stdin_queue queue;
    size_t taken; /* stdin bytes the host is owed a K for */
    struct intake intake;
};

/* Returns -1 for a frame that has no place here. */
static int take_frame(struct session *session, char type, const char *bytes, size_t length) {
    struct winsize size;
    switch (type) {
    case 'I':
        if (session->queue.closing) {
            session->taken += length;
            return 0;
        }
        return queue_stdin(&session->queue, bytes, length);
    case 'C':
        session->queue.closing = 1;
        return 0;
    case 'W':
        if (session->terminal < 0 || parse_size(bytes, length, &size) != 0) {
            return -1;
        }
        (void)ioctl(session->terminal, TIOCSWINSZ, &size);
        return 0;
    case 'S':
        if (length != 1 || bytes[0] < 1 || bytes[0] > 31) {
            return -1;
        }
        (void)kill(-session->child, bytes[0]);
        return 0;
    default:
        return -1;
    }
}

/* One read from the host. Returns -1 when the connection is over. */
static int take_host_bytes(struct session *session) {
    struct intake *intake = &session->intake;
    if (intake->header_length < sizeof(intake->header)) {
        ssize_t got = read(session->host, intake->header + intake->header_length,
                           sizeof(intake->header) - intake->header_length);
        if (got <= 0) {
            return got < 0 && (errno == EINTR || errno == EAGAIN) ? 0 : -1;
        }
        intake->header_length += (size_t)got;
        if (intake->header_length < sizeof(intake->header)) {
            return 0;
        }
        const unsigned char *h = intake->header;
        intake->length = ((size_t)h[1] << 24) | ((size_t)h[2] << 16) | ((size_t)h[3] << 8) | h[4];
        intake->filled = 0;
        if (intake->length > RV_FRAME_MAX) {
            return -1;
        }
        if (intake->length > 0) {
            return 0;
        }
    } else {
        ssize_t got = read(session->host, intake->payload + intake->filled, intake->length - intake->filled);
        if (got <= 0) {
            return got < 0 && (errno == EINTR || errno == EAGAIN) ? 0 : -1;
        }
        intake->filled += (size_t)got;
        if (intake->filled < intake->length) {
            return 0;
        }
    }
    intake->header_length = 0;
    return take_frame(session, (char)intake->header[0], intake->payload, intake->length);
}

static void feed_stdin(struct session *session) {
    struct stdin_queue *queue = &session->queue;
    if (session->input >= 0 && queue->start < queue->end) {
        ssize_t wrote = write(session->input, queue->bytes + queue->start, queue->end - queue->start);
        if (wrote > 0) {
            queue->start += (size_t)wrote;
            session->taken += (size_t)wrote;
        } else if (wrote < 0 && errno != EINTR && errno != EAGAIN) {
            /* The command closed its stdin: the rest has no reader. */
            session->taken += queue->end - queue->start;
            queue->start = queue->end;
            queue->closing = 1;
        }
    }
    if (session->input >= 0 && queue->closing && queue->start == queue->end) {
        if (session->terminal >= 0) {
            /* A terminal has no end of file but its own ^D. */
            char eof = 4;
            (void)!write(session->terminal, &eof, 1);
        } else {
            close(session->input);
        }
        session->input = -1;
    }
}

static int acknowledge_stdin(struct session *session) {
    size_t taken = session->taken;
    if (taken == 0) {
        return 0;
    }
    session->taken = 0;
    unsigned char count[4] = {(unsigned char)(taken >> 24), (unsigned char)(taken >> 16), (unsigned char)(taken >> 8),
                              (unsigned char)taken};
    return send_frame(session->host, 'K', count, sizeof(count));
}

static volatile sig_atomic_t child_changed = 0;

static void note_child(int signal_number) {
    (void)signal_number;
    child_changed = 1;
}

static void on_signal(int number, void (*handler)(int)) {
    struct sigaction action;
    memset(&action, 0, sizeof(action));
    action.sa_handler = handler;
    sigemptyset(&action.sa_mask);
    (void)sigaction(number, &action, NULL);
}

/* Sends what is there now. Returns 0 at end of file, -1 when the host is gone. */
static int pass_output(int host, char type, int fd) {
    static char chunk[RV_CHUNK];
    ssize_t got = read(fd, chunk, sizeof(chunk));
    if (got > 0) {
        return send_frame(host, type, chunk, (size_t)got) == 0 ? 1 : -1;
    }
    /* A terminal whose last program exited answers EIO. */
    return got < 0 && (errno == EINTR || errno == EAGAIN) ? 1 : 0;
}

static void __attribute__((noreturn)) hang_up(pid_t child) {
    (void)kill(-child, SIGHUP);
    (void)kill(-child, SIGCONT);
    struct timespec tick = {0, 50 * 1000 * 1000};
    for (int i = 0; i < 40 && kill(-child, 0) == 0; i++) {
        (void)waitpid(child, NULL, WNOHANG);
        nanosleep(&tick, NULL);
    }
    (void)kill(-child, SIGKILL);
    _exit(0);
}

static long elapsed_ms(const struct timespec *since) {
    struct timespec now;
    (void)clock_gettime(CLOCK_MONOTONIC, &now);
    return (now.tv_sec - since->tv_sec) * 1000 + (now.tv_nsec - since->tv_nsec) / 1000000;
}

/* Carries bytes both ways until the command ends, then its status. What a
 * background process left behind still holds the pipes: output is drained
 * until it is quiet for a moment, not until they close. */
static void __attribute__((noreturn)) carry(struct session *session, int out, int err, const sigset_t *waiting) {
    int status = 0;
    int ended = 0;
    struct timespec ended_at = {0, 0};
    for (;;) {
        if (child_changed && !ended) {
            child_changed = 0;
            if (waitpid(session->child, &status, WNOHANG) == session->child) {
                ended = 1;
                (void)clock_gettime(CLOCK_MONOTONIC, &ended_at);
            }
        }
        struct pollfd fds[4] = {
            {session->host, 0, 0}, {out, POLLIN, 0}, {err, POLLIN, 0}, {session->input, 0, 0}};
        if (session->queue.end - session->queue.start < RV_STDIN_MAX) {
            fds[0].events = POLLIN;
        }
        if (session->queue.start < session->queue.end) {
            fds[3].events = POLLOUT;
        } else {
            fds[3].fd = -1;
        }
        struct timespec quiet = {0, 50 * 1000 * 1000};
        int ready = ppoll(fds, 4, ended ? &quiet : NULL, waiting);
        if (ready < 0) {
            if (errno == EINTR) {
                continue;
            }
            hang_up(session->child);
        }
        if (ended && ((ready == 0) || (out < 0 && err < 0) || elapsed_ms(&ended_at) > 2000)) {
            break;
        }
        int lost = 0;
        if (out >= 0 && fds[1].revents != 0) {
            int passed = pass_output(session->host, 'O', out);
            lost |= passed < 0;
            out = passed == 0 ? -1 : out;
        }
        if (err >= 0 && fds[2].revents != 0) {
            int passed = pass_output(session->host, 'X', err);
            lost |= passed < 0;
            err = passed == 0 ? -1 : err;
        }
        if (fds[0].revents != 0 && take_host_bytes(session) != 0) {
            lost = 1;
        }
        if (lost) {
            hang_up(session->child);
        }
        feed_stdin(session);
        if (acknowledge_stdin(session) != 0) {
            hang_up(session->child);
        }
    }
    unsigned char code = WIFEXITED(status) ? (unsigned char)WEXITSTATUS(status)
                                           : (unsigned char)(128 + WTERMSIG(status));
    if (send_frame(session->host, 'Q', &code, 1) == 0) {
        await_close(session->host);
    }
    _exit(0);
}

static void __attribute__((noreturn)) serve(int host) {
    static struct request request;
    read_request(host, &request);
    const struct passwd *user = getpwnam(request.user);
    if (user == NULL) {
        refuse(host, "no such user in the image");
    }
    int in[2] = {-1, -1}, out[2] = {-1, -1}, err[2] = {-1, -1};
    int terminal = -1, side = -1;
    if (request.terminal) {
        terminal = posix_openpt(O_RDWR | O_NOCTTY | O_CLOEXEC);
        const char *name = terminal < 0 || grantpt(terminal) != 0 || unlockpt(terminal) != 0 ? NULL : ptsname(terminal);
        side = name == NULL ? -1 : open(name, O_RDWR | O_NOCTTY | O_CLOEXEC);
        if (side < 0 || ioctl(terminal, TIOCSWINSZ, &request.size) != 0 || fchown(side, user->pw_uid, (gid_t)-1) != 0) {
            refuse(host, "cannot open a terminal");
        }
    } else if (pipe2(in, O_CLOEXEC) != 0 || pipe2(out, O_CLOEXEC) != 0 || pipe2(err, O_CLOEXEC) != 0) {
        refuse(host, "cannot open pipes");
    }
    int began[2];
    if (pipe2(began, O_CLOEXEC) != 0) {
        refuse(host, "cannot open pipes");
    }
    static struct session session;
    session.host = host;
    session.terminal = terminal;
    session.queue.bytes = malloc(RV_STDIN_MAX + RV_FRAME_MAX);
    session.intake.payload = malloc(RV_FRAME_MAX);
    if (session.queue.bytes == NULL || session.intake.payload == NULL) {
        refuse(host, "out of memory");
    }
    /* SIGCHLD only ever lands inside ppoll, so an exit is never missed. */
    sigset_t block, waiting;
    sigemptyset(&block);
    sigaddset(&block, SIGCHLD);
    (void)sigprocmask(SIG_BLOCK, &block, &waiting);
    (void)sigdelset(&waiting, SIGCHLD);
    on_signal(SIGCHLD, note_child);
    pid_t child = fork();
    if (child < 0) {
        refuse(host, "cannot fork");
    }
    if (child == 0) {
        (void)setsid();
        if (request.terminal) {
            (void)ioctl(side, TIOCSCTTY, 0);
        }
        (void)dup2(request.terminal ? side : in[0], STDIN_FILENO);
        (void)dup2(request.terminal ? side : out[1], STDOUT_FILENO);
        (void)dup2(request.terminal ? side : err[1], STDERR_FILENO);
        on_signal(SIGCHLD, SIG_DFL);
        on_signal(SIGPIPE, SIG_DFL);
        sigset_t none;
        sigemptyset(&none);
        (void)sigprocmask(SIG_SETMASK, &none, NULL);
        become(&request, user, began[1]);
    }
    session.child = child;
    close(began[1]);
    char failed;
    ssize_t told;
    while ((told = read(began[0], &failed, 1)) < 0 && errno == EINTR) {
    }
    close(began[0]);
    if (told == 0 && send_frame(host, 'R', "", 0) != 0) {
        hang_up(child);
    }
    if (request.terminal) {
        close(side);
        session.input = terminal;
    } else {
        close(in[0]);
        close(out[1]);
        close(err[1]);
        session.input = in[1];
    }
    (void)fcntl(session.input, F_SETFL, O_NONBLOCK | fcntl(session.input, F_GETFL));
    carry(&session, request.terminal ? terminal : out[0], request.terminal ? -1 : err[0], &waiting);
}

/* ---- PID 1 ---- */

static volatile sig_atomic_t ending = 0;

static void note_end(int signal_number) {
    (void)signal_number;
    ending = 1;
}

/* Reaps until nothing is left, or for about two seconds. */
static void reap_all(void) {
    struct timespec tick = {0, 20 * 1000 * 1000};
    for (int i = 0; i < 100; i++) {
        pid_t reaped;
        while ((reaped = waitpid(-1, NULL, WNOHANG)) > 0) {
        }
        if (reaped < 0 && errno == ECHILD) {
            return;
        }
        nanosleep(&tick, NULL);
    }
}

/* The pinned kernels have no sysrq, so each disk is made read-only by
 * name: that writes its journal out and marks it clean. */
static void settle_disks(void) {
    FILE *mounts = setmntent("/proc/self/mounts", "r");
    if (mounts == NULL) {
        say("cannot list the mounts");
        return;
    }
    struct mntent *entry;
    while ((entry = getmntent(mounts)) != NULL) {
        if (strcmp(entry->mnt_type, "ext4") == 0 &&
            mount(NULL, entry->mnt_dir, NULL, MS_REMOUNT | MS_RDONLY, NULL) != 0) {
            (void)dprintf(STDERR_FILENO, "rv-guest-init: %s was still busy: %s\n", entry->mnt_dir, strerror(errno));
        }
    }
    (void)endmntent(mounts);
}

static void __attribute__((noreturn)) shut_down(void) {
    (void)kill(-1, SIGTERM);
    reap_all();
    (void)kill(-1, SIGKILL);
    reap_all();
    sync();
    settle_disks();
    say("ended");
    end_vm();
}

int main(void) {
    if (getpid() != 1) {
        say("runs only as PID 1 of an rv box");
        return 64;
    }
    boot();
    int listener = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    struct sockaddr_vm address;
    memset(&address, 0, sizeof(address));
    address.svm_family = AF_VSOCK;
    address.svm_cid = VMADDR_CID_ANY;
    address.svm_port = RV_GUEST_PORT;
    if (listener < 0 || bind(listener, (struct sockaddr *)&address, sizeof(address)) != 0 ||
        listen(listener, 64) != 0) {
        fail("vsock");
    }
    sigset_t block, waiting;
    sigemptyset(&block);
    sigaddset(&block, SIGCHLD);
    sigaddset(&block, SIGTERM);
    (void)sigprocmask(SIG_BLOCK, &block, &waiting);
    on_signal(SIGCHLD, note_child);
    on_signal(SIGTERM, note_end);
    on_signal(SIGPIPE, SIG_IGN);
    say("ready");
    for (;;) {
        struct pollfd poller = {listener, POLLIN, 0};
        (void)ppoll(&poller, 1, NULL, &waiting);
        if (ending) {
            shut_down();
        }
        while (waitpid(-1, NULL, WNOHANG) > 0) {
        }
        struct sockaddr_vm peer;
        socklen_t length = sizeof(peer);
        int host = accept4(listener, (struct sockaddr *)&peer, &length, SOCK_CLOEXEC);
        if (host < 0) {
            continue;
        }
        if (peer.svm_cid == VMADDR_CID_HOST && fork() == 0) {
            close(listener);
            (void)sigprocmask(SIG_SETMASK, &waiting, NULL);
            on_signal(SIGCHLD, SIG_DFL);
            on_signal(SIGTERM, SIG_DFL);
            serve(host);
        }
        close(host);
    }
}
