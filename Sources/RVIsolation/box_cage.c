/*
 * What the cage of a box (`--box`, a lighter box) closes beyond the agent
 * cage, and how the agent cage opens terminals. Compiled only into rv-isolation-exec, which includes this file
 * after proxy_connector.c.
 *
 * A lighter box shares this machine's kernel, and Landlock leaves parts
 * of it open to a caged program (docs/security/mcp-linux-sandbox.md,
 * "Known limits"). Two things close them here.
 *
 * A second filter (`rv_box_filter_install`) refuses the calls that builds
 * and agents do without, about as a container's default profile does. For
 * each call the kernel takes the stricter answer of the two filters.
 *
 *   namespaces  `unshare`, `clone` and `setns`. In a user namespace of
 *             its own a program is root, and reaches code of the kernel's
 *             meant for root alone. `clone3`, whose flags are in memory,
 *             answers ENOSYS, after which libraries use `clone`
 *   the kernel  `bpf`, `perf_event_open`, `userfaultfd`, the keyrings,
 *             the kernel's log and `fanotify_init`
 *   other programs' memory  System V shared memory, semaphores and
 *             messages, and POSIX message queues: they belong to the user,
 *             not to a box, so a program could open another's
 *   other programs' limits  `prlimit64` on a process other than the caller
 *   owners      a file's owner and group stay as they are
 *   attributes  no extended attribute is written: an access list is one
 *
 * The connector carries out (`rv_box_file`) the calls that builds need and
 * that Landlock covers on no kernel: changing a file's mode or times, and
 * watching a folder. It finds the file as the program would, from the
 * program's folder and descriptors, holds it open, and acts on the file it
 * holds: only one in a folder the box may write (or, to watch, read). What
 * the program does to the name or the path in the meantime changes nothing.
 *
 * Terminals (`rv_cage_terminal`), in every agent cage: /dev/pts has the
 * user's own terminals, and who opens one reads what is typed in it. So no
 * rule names that folder. A program that makes a terminal (/dev/ptmx) and
 * opens its other end by name gets it from the connector, which asks the
 * kernel for the other end of that very terminal, through the cage's own
 * descriptor of it: a name decides nothing.
 */
#if defined(__linux__) && (defined(__x86_64__) || defined(__aarch64__))

#include <sched.h>
#include <termios.h>
#include <sys/inotify.h>

#ifndef CLONE_NEWTIME
#define CLONE_NEWTIME 0x00000080
#endif
#ifndef TIOCGPTPEER
#define TIOCGPTPEER 0x5441
#endif
#ifndef SYS_openat2
#define SYS_openat2 437
#endif
#ifndef SYS_setxattrat
#define SYS_setxattrat 463
#endif
#ifndef SYS_removexattrat
#define SYS_removexattrat 466
#endif
#ifndef SYS_file_setattr
#define SYS_file_setattr 469
#endif

#define RV_NEW_NAMESPACES \
    (CLONE_NEWNS | CLONE_NEWCGROUP | CLONE_NEWUTS | CLONE_NEWIPC | CLONE_NEWUSER | CLONE_NEWPID | CLONE_NEWNET)
#define RV_SECCOMP_NO_ATTRIBUTES (SECCOMP_RET_ERRNO | EOPNOTSUPP)

/* The calls a box is refused whatever their arguments. */
static const struct {
    unsigned int number;
    unsigned int verdict;
} rv_box_refused[] = {
    { SYS_setns, RV_SECCOMP_NOT_PERMITTED },
    { SYS_clone3, RV_SECCOMP_UNSUPPORTED },
    { SYS_bpf, RV_SECCOMP_NOT_PERMITTED },
    { SYS_perf_event_open, RV_SECCOMP_NOT_PERMITTED },
    { SYS_userfaultfd, RV_SECCOMP_NOT_PERMITTED },
    { SYS_add_key, RV_SECCOMP_NOT_PERMITTED },
    { SYS_request_key, RV_SECCOMP_NOT_PERMITTED },
    { SYS_keyctl, RV_SECCOMP_NOT_PERMITTED },
    { SYS_syslog, RV_SECCOMP_NOT_PERMITTED },
    { SYS_fanotify_init, RV_SECCOMP_NOT_PERMITTED },
    { SYS_shmget, RV_SECCOMP_UNSUPPORTED },
    { SYS_shmat, RV_SECCOMP_UNSUPPORTED },
    { SYS_shmctl, RV_SECCOMP_UNSUPPORTED },
    { SYS_semget, RV_SECCOMP_UNSUPPORTED },
    { SYS_semop, RV_SECCOMP_UNSUPPORTED },
    { SYS_semtimedop, RV_SECCOMP_UNSUPPORTED },
    { SYS_semctl, RV_SECCOMP_UNSUPPORTED },
    { SYS_msgget, RV_SECCOMP_UNSUPPORTED },
    { SYS_msgsnd, RV_SECCOMP_UNSUPPORTED },
    { SYS_msgrcv, RV_SECCOMP_UNSUPPORTED },
    { SYS_msgctl, RV_SECCOMP_UNSUPPORTED },
    { SYS_mq_open, RV_SECCOMP_UNSUPPORTED },
    { SYS_mq_unlink, RV_SECCOMP_UNSUPPORTED },
    { SYS_setxattr, RV_SECCOMP_NO_ATTRIBUTES },
    { SYS_lsetxattr, RV_SECCOMP_NO_ATTRIBUTES },
    { SYS_fsetxattr, RV_SECCOMP_NO_ATTRIBUTES },
    { SYS_setxattrat, RV_SECCOMP_NO_ATTRIBUTES },
    { SYS_removexattr, RV_SECCOMP_NO_ATTRIBUTES },
    { SYS_lremovexattr, RV_SECCOMP_NO_ATTRIBUTES },
    { SYS_fremovexattr, RV_SECCOMP_NO_ATTRIBUTES },
    { SYS_removexattrat, RV_SECCOMP_NO_ATTRIBUTES },
    { SYS_file_setattr, RV_SECCOMP_UNSUPPORTED },
#if defined(__x86_64__)
    /* Libraries use `utimensat`, which the connector carries out. */
    { SYS_utime, RV_SECCOMP_UNSUPPORTED },
    { SYS_utimes, RV_SECCOMP_UNSUPPORTED },
    { SYS_futimesat, RV_SECCOMP_UNSUPPORTED },
#endif
};

#define RV_BOX_REFUSED (sizeof(rv_box_refused) / sizeof(rv_box_refused[0]))

/* Installs the second filter on this process. 0, or -1 with errno set. */
static int rv_box_filter_install(void) {
    const unsigned int uid = (unsigned int)geteuid();
    const unsigned int gid = (unsigned int)getegid();
    const struct sock_filter first[] = {
        RV_LOAD(offsetof(struct seccomp_data, arch)),
        RV_IF_EQUAL(RV_AUDIT_ARCH, 1, 0),
        RV_RETURN(RV_SECCOMP_FOREIGN),
        RV_LOAD(offsetof(struct seccomp_data, nr)),
    };
    const struct sock_filter last[] = {
        /* unshare(flags); in clone(flags, ...) CLONE_NEWTIME's bit is part
         * of a signal's number. */
        RV_IF_EQUAL(SYS_unshare, 0, 4),
        RV_LOAD(RV_SECCOMP_ARG(0)),
        BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, RV_NEW_NAMESPACES | CLONE_NEWTIME, 0, 1),
        RV_RETURN(RV_SECCOMP_NOT_PERMITTED),
        RV_RETURN(RV_SECCOMP_ALLOW),
        RV_IF_EQUAL(SYS_clone, 0, 4),
        RV_LOAD(RV_SECCOMP_ARG(0)),
        BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, RV_NEW_NAMESPACES, 0, 1),
        RV_RETURN(RV_SECCOMP_NOT_PERMITTED),
        RV_RETURN(RV_SECCOMP_ALLOW),
        /* prlimit64(process, ...): 0 is the caller. */
        RV_IF_EQUAL(SYS_prlimit64, 0, 4),
        RV_LOAD(RV_SECCOMP_ARG(0)),
        RV_IF_EQUAL(0, 1, 0),
        RV_RETURN(RV_SECCOMP_NOT_PERMITTED),
        RV_RETURN(RV_SECCOMP_ALLOW),
        /* fchownat(folder, path, user, group, flags); then the calls with
         * chown(path, user, group)'s arguments. -1 is "as it is". */
        RV_IF_EQUAL(SYS_fchownat, 0, 8),
        RV_LOAD(RV_SECCOMP_ARG(2)),
        RV_IF_EQUAL((unsigned int)-1, 1, 0),
        RV_IF_EQUAL(uid, 0, 4),
        RV_LOAD(RV_SECCOMP_ARG(3)),
        RV_IF_EQUAL((unsigned int)-1, 1, 0),
        RV_IF_EQUAL(gid, 0, 1),
        RV_RETURN(RV_SECCOMP_ALLOW),
        RV_RETURN(RV_SECCOMP_NOT_PERMITTED),
#if defined(__x86_64__)
        RV_IF_EQUAL(SYS_chown, 2, 0),
        RV_IF_EQUAL(SYS_lchown, 1, 0),
#endif
        RV_IF_EQUAL(SYS_fchown, 0, 8),
        RV_LOAD(RV_SECCOMP_ARG(1)),
        RV_IF_EQUAL((unsigned int)-1, 1, 0),
        RV_IF_EQUAL(uid, 0, 4),
        RV_LOAD(RV_SECCOMP_ARG(2)),
        RV_IF_EQUAL((unsigned int)-1, 1, 0),
        RV_IF_EQUAL(gid, 0, 1),
        RV_RETURN(RV_SECCOMP_ALLOW),
        RV_RETURN(RV_SECCOMP_NOT_PERMITTED),
        RV_RETURN(RV_SECCOMP_ALLOW),
    };
    struct sock_filter program[sizeof(first) / sizeof(first[0]) + 2 * RV_BOX_REFUSED + sizeof(last) / sizeof(last[0])];
    struct sock_fprog filter = { .len = (unsigned short)(sizeof(program) / sizeof(program[0])), .filter = program };
    struct sock_filter *next = program;
    size_t index;

    memcpy(next, first, sizeof(first));
    next += sizeof(first) / sizeof(first[0]);
    for (index = 0; index < RV_BOX_REFUSED; index++) {
        const struct sock_filter refusal[] = {
            RV_IF_EQUAL(rv_box_refused[index].number, 0, 1),
            RV_RETURN(rv_box_refused[index].verdict),
        };
        memcpy(next, refusal, sizeof(refusal));
        next += sizeof(refusal) / sizeof(refusal[0]);
    }
    memcpy(next, last, sizeof(last));
    return prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &filter, 0, 0);
}

/* The folders of a box's request, by the names the kernel has for them. */
struct rv_box_folders {
    struct rv_box_folder {
        char *path;
        size_t length;
        int writable;
    } *folder;
    size_t count;
};

/* Reads the folders of a request. One that is gone is left out: what is in
 * it is refused. 0, or -1 when there is no memory for them. */
static int rv_box_read_folders(int argc, char **argv, struct rv_box_folders *folders) {
    int index;

    folders->count = 0;
    folders->folder = calloc((size_t)argc, sizeof(*folders->folder));
    if (folders->folder == NULL) {
        return -1;
    }
    for (index = 3; index + 1 < argc && strcmp(argv[index], "--") != 0; index += 2) {
        const int writable = strcmp(argv[index], "--write") == 0 || strcmp(argv[index], "--temp") == 0;
        struct rv_box_folder *next = &folders->folder[folders->count];
        if (!writable && strcmp(argv[index], "--read") != 0) {
            continue;
        }
        next->path = realpath(argv[index + 1], NULL);
        if (next->path != NULL) {
            next->length = strlen(next->path);
            next->writable = writable;
            folders->count++;
        }
    }
    return 0;
}

/* Whether the box may change (`writing`) or watch the file this process
 * holds open as `file`. */
static int rv_box_holds(const struct rv_box_folders *folders, int file, int writing) {
    char link[64];
    char path[PATH_MAX + 1];
    struct stat info;
    ssize_t length;
    size_t index;

    /* No folder has it: a pipe, a socket, memory with a name, a file that
     * was deleted. Only who holds it can reach it. */
    if (fstat(file, &info) != 0) {
        return 0;
    }
    snprintf(link, sizeof(link), "/proc/self/fd/%d", file);
    length = readlink(link, path, sizeof(path) - 1);
    if (length <= 0 || (size_t)length >= sizeof(path) - 1) {
        return 0;
    }
    path[length] = '\0';
    if (info.st_nlink == 0 || path[0] != '/') {
        return 1;
    }
    for (index = 0; index < folders->count; index++) {
        const struct rv_box_folder *folder = &folders->folder[index];
        if ((!writing || folder->writable) && strncmp(path, folder->path, folder->length) == 0
            && (path[folder->length] == '\0' || path[folder->length] == '/')) {
            return 1;
        }
    }
    return 0;
}

/* The path at `address` in the memory of `process`: 0 or a negative errno. */
static int rv_box_read_path(pid_t process, __u64 address, char *path, size_t size) {
    const size_t page = 4096;
    const size_t head = page - (size_t)(address % page);
    struct iovec local = { .iov_base = path, .iov_len = size };
    /* Two parts: the page after the path's may not exist. */
    struct iovec remote[2] = {
        { .iov_base = (void *)(unsigned long)address, .iov_len = head < size ? head : size },
        { .iov_base = (void *)(unsigned long)(address + head), .iov_len = head < size ? size - head : 0 },
    };
    ssize_t count = address == 0 ? -1 : process_vm_readv(process, &local, 1, remote, head < size ? 2 : 1, 0);

    if (count <= 0) {
        return -EFAULT;
    }
    if (memchr(path, '\0', (size_t)count) == NULL) {
        return (size_t)count == size ? -ENAMETOOLONG : -EFAULT;
    }
    return 0;
}

/* The descriptor of the caller's that `path` is a name of, or -1: in this
 * process /proc/self is another. */
static int rv_box_own_descriptor(const char *path, pid_t process) {
    static const char *const names[] = { "/proc/self/fd/", "/proc/thread-self/fd/", "/dev/fd/" };
    char own[64];
    const char *digits = NULL;
    char *end;
    long number;
    size_t index;

    snprintf(own, sizeof(own), "/proc/%d/fd/", (int)process);
    if (strncmp(path, own, strlen(own)) == 0) {
        digits = path + strlen(own);
    }
    for (index = 0; digits == NULL && index < sizeof(names) / sizeof(names[0]); index++) {
        if (strncmp(path, names[index], strlen(names[index])) == 0) {
            digits = path + strlen(names[index]);
        }
    }
    if (digits == NULL || *digits < '0' || *digits > '9') {
        return -1;
    }
    number = strtol(digits, &end, 10);
    return *end == '\0' && number <= INT_MAX ? (int)number : -1;
}

/* Holds open the file the caller means by `folder` (a descriptor or
 * AT_FDCWD) and the path at `address`, as an O_PATH descriptor of this
 * process's: that descriptor or a negative errno. `empty`: an empty path is
 * `folder` itself. */
static int rv_box_open(int listener, const struct seccomp_notif *request, pid_t process, int folder, __u64 address,
    int follow, int empty) {
    struct {
        __u64 flags;
        __u64 mode;
        __u64 resolve;
    } how = { .flags = O_PATH | O_CLOEXEC | (follow ? 0 : O_NOFOLLOW), .mode = 0, .resolve = 0x02 /* no magic links */ };
    char path[PATH_MAX];
    char current[64];
    int base = -1;
    int file = rv_box_read_path(process, address, path, sizeof(path));

    if (file < 0) {
        return file;
    }
    if (path[0] == '\0' && !empty) {
        return -ENOENT;
    }
    file = rv_box_own_descriptor(path, process);
    if (file >= 0) {
        file = rv_connector_take(process, file, listener, &request->id);
        return file >= 0 ? file : (errno == EBADF ? -ENOENT : -EACCES);
    }
    if (folder != AT_FDCWD && path[0] != '/') {
        base = rv_connector_take(process, folder, listener, &request->id);
        if (base < 0) {
            return errno == EBADF ? -EBADF : -EACCES;
        }
    } else {
        /* The thread's own: threads can have folders of their own. */
        snprintf(current, sizeof(current), "/proc/%d/cwd", (int)request->pid);
        base = open(current, O_PATH | O_DIRECTORY | O_CLOEXEC);
        if (base < 0) {
            return -EACCES;
        }
    }
    if (path[0] == '\0') {
        return base;
    }
    file = (int)syscall(SYS_openat2, base, path, &how, sizeof(how));
    file = file >= 0 ? file : -errno;
    close(base);
    /* The caller's memory and folder were read by its number. */
    if (file >= 0 && ioctl(listener, SECCOMP_IOCTL_NOTIF_ID_VALID, &request->id) != 0) {
        close(file);
        return -ENOENT;
    }
    return file;
}

/* The other end of terminal `wanted`, through the descriptor that `process`
 * has of the end that made it: a descriptor of this process's, or -1. */
static int rv_cage_terminal_of(pid_t process, unsigned int wanted, int flags) {
    char folder[64];
    char link[320];
    char target[32];
    struct dirent *entry;
    int other = -1;
    DIR *numbers;

    snprintf(folder, sizeof(folder), "/proc/%d/fd", (int)process);
    numbers = opendir(folder);
    if (numbers == NULL) {
        return -1;
    }
    while (other < 0 && (entry = readdir(numbers)) != NULL) {
        unsigned int made;
        ssize_t length;
        int copy;
        snprintf(link, sizeof(link), "%s/%s", folder, entry->d_name);
        length = readlink(link, target, sizeof(target) - 1);
        target[length > 0 ? length : 0] = '\0';
        if (strcmp(target, "/dev/ptmx") != 0 && strcmp(target, "/dev/pts/ptmx") != 0) {
            continue;
        }
        copy = rv_connector_take(process, (int)strtol(entry->d_name, NULL, 10), -1, NULL);
        if (copy >= 0 && ioctl(copy, TIOCGPTN, &made) == 0 && made == wanted) {
            other = ioctl(copy, TIOCGPTPEER, flags);
        }
        if (copy >= 0) {
            close(copy);
        }
    }
    closedir(numbers);
    return other;
}

/* The cage's `open` of a terminal by name: 0, with the caller's new
 * descriptor in `value`, when the cage made that terminal; 1 when this is
 * for the kernel to decide; or a negative errno. */
static int rv_cage_terminal(int listener, const struct seccomp_notif *request, pid_t process, __s64 *value) {
    static const char pts[] = "/dev/pts/";
    const int at = request->data.nr == SYS_openat ? 1 : 0;
    const int asked = (int)request->data.args[at + 1];
    const int flags = O_RDWR | O_NOCTTY | (asked & (O_NONBLOCK | O_CLOEXEC));
    struct seccomp_notif_addfd install;
    struct dirent *entry;
    char path[PATH_MAX];
    char *end;
    long wanted;
    DIR *processes;
    int other;
    int number;

    if (rv_box_read_path(process, request->data.args[at], path, sizeof(path)) != 0
        || strncmp(path, pts, sizeof(pts) - 1) != 0 || path[sizeof(pts) - 1] < '0' || path[sizeof(pts) - 1] > '9') {
        return 1;
    }
    wanted = strtol(path + sizeof(pts) - 1, &end, 10);
    if (*end != '\0' || wanted > INT_MAX) {
        return 1;
    }
    other = rv_cage_terminal_of(process, (unsigned int)wanted, flags);
    processes = other < 0 ? opendir("/proc") : NULL;
    while (processes != NULL && other < 0 && (entry = readdir(processes)) != NULL) {
        const pid_t next = (pid_t)strtol(entry->d_name, &end, 10);
        if (*end == '\0' && next != process && rv_connector_in_cage(next)) {
            other = rv_cage_terminal_of(next, (unsigned int)wanted, flags);
        }
    }
    if (processes != NULL) {
        closedir(processes);
    }
    if (other < 0) {
        return 1;
    }
    memset(&install, 0, sizeof(install));
    install.id = request->id;
    install.srcfd = (__u32)other;
    install.newfd_flags = (__u32)(asked & O_CLOEXEC);
    number = ioctl(listener, SECCOMP_IOCTL_NOTIF_ADDFD, &install);
    number = number >= 0 ? number : -errno;
    close(other);
    if (number < 0) {
        return number;
    }
    *value = number;
    return 0;
}

/* A box's `chmod`, `utimensat` or `inotify_add_watch`, carried out here:
 * 0, with what the call returns in `value`, or a negative errno. */
static int rv_box_file(int listener, const struct seccomp_notif *request, pid_t process,
    const struct rv_box_folders *folders, __s64 *value) {
    const __u64 *args = request->data.args;
    const int nr = request->data.nr;
    int flags = 0;
    int watches = -1;
    int file;
    int result;
    char name[64];

    if (nr == SYS_fchmod || (nr == SYS_utimensat && args[1] == 0)) {
        if (nr == SYS_utimensat && ((int)args[0] == AT_FDCWD || args[3] != 0)) {
            return (int)args[0] == AT_FDCWD ? -EFAULT : -EINVAL;
        }
        file = rv_connector_take(process, (int)args[0], listener, &request->id);
        file = file >= 0 ? file : (errno == EBADF ? -EBADF : -EACCES);
#if defined(__x86_64__)
    } else if (nr == SYS_chmod) {
        file = rv_box_open(listener, request, process, AT_FDCWD, args[0], 1, 0);
#endif
    } else if (nr == SYS_fchmodat || nr == SYS_fchmodat2 || nr == SYS_utimensat) {
        flags = nr == SYS_fchmodat ? 0 : (int)args[3];
        if ((flags & ~(AT_SYMLINK_NOFOLLOW | AT_EMPTY_PATH)) != 0) {
            return -EINVAL;
        }
        file = rv_box_open(listener, request, process, (int)args[0], args[1], (flags & AT_SYMLINK_NOFOLLOW) == 0,
            (flags & AT_EMPTY_PATH) != 0);
    } else if (nr == SYS_inotify_add_watch) {
        file = rv_box_open(listener, request, process, AT_FDCWD, args[1], (args[2] & IN_DONT_FOLLOW) == 0, 0);
    } else {
        return -ENOSYS;
    }
    if (file < 0) {
        return file;
    }
    if (!rv_box_holds(folders, file, nr != SYS_inotify_add_watch)) {
        close(file);
        return -EACCES;
    }
    /* The file this process holds, by a name nothing can point elsewhere. */
    snprintf(name, sizeof(name), "/proc/self/fd/%d", file);
    if (nr == SYS_utimensat) {
        struct timespec times[2];
        struct iovec local = { .iov_base = times, .iov_len = sizeof(times) };
        struct iovec remote = { .iov_base = (void *)(unsigned long)args[2], .iov_len = sizeof(times) };
        if (args[2] != 0 && process_vm_readv(process, &local, 1, &remote, 1, 0) != (ssize_t)sizeof(times)) {
            close(file);
            return -EFAULT;
        }
        result = utimensat(AT_FDCWD, name, args[2] != 0 ? times : NULL, 0);
    } else if (nr == SYS_inotify_add_watch) {
        watches = rv_connector_take(process, (int)args[0], listener, &request->id);
        result = watches < 0 ? -1 : inotify_add_watch(watches, name, (uint32_t)args[2] & ~(uint32_t)IN_DONT_FOLLOW);
    } else {
        result = chmod(name, (mode_t)args[nr == SYS_fchmodat || nr == SYS_fchmodat2 ? 2 : 1] & 07777);
    }
    if (result >= 0) {
        *value = result;
        result = 0;
    } else {
        result = -errno;
    }
    if (watches >= 0) {
        close(watches);
    }
    close(file);
    return result;
}

#endif
