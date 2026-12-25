/*
 * What Firecracker's cage is tested with (vmm_cage_test.sh). As `holder`
 * it is rv: it listens on SOCKET_5000 and starts the helper. Every other
 * operation runs inside the cage, in Firecracker's place: it exits 0 when
 * the operation went through, with errno when it was refused, or with a
 * number of its own from 200.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <pthread.h>
#include <signal.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define FAILED(what) (fprintf(stderr, "%s: %s\n", what, strerror(errno)), errno)

/* `name` beginning with '@' is abstract. */
static socklen_t address_of(const char *name, struct sockaddr_un *address) {
    memset(address, 0, sizeof(*address));
    address->sun_family = AF_UNIX;
    snprintf(address->sun_path, sizeof(address->sun_path), "%s", name);
    if (name[0] == '@') {
        address->sun_path[0] = '\0';
    }
    return (socklen_t)(offsetof(struct sockaddr_un, sun_path) + strlen(name) + (name[0] == '@' ? 0 : 1));
}

static int bound(const char *name, int type) {
    struct sockaddr_un address;
    socklen_t size = address_of(name, &address);
    int fd = socket(AF_UNIX, type | SOCK_CLOEXEC, 0);
    if (fd < 0) {
        return -1;
    }
    return bind(fd, (struct sockaddr *)&address, size) == 0 && (type == SOCK_DGRAM || listen(fd, 8) == 0) ? fd : -1;
}

static int connected(const char *name, int type) {
    struct sockaddr_un address;
    socklen_t size = address_of(name, &address);
    int fd = socket(AF_UNIX, type | SOCK_CLOEXEC, 0);
    if (fd < 0) {
        return -1;
    }
    return connect(fd, (struct sockaddr *)&address, size) == 0 ? fd : -1;
}

static void *greet(void *argument) {
    int fd = *(int *)argument;
    for (;;) {
        int client = accept(fd, NULL, NULL);
        if (client < 0) {
            return NULL;
        }
        if (write(client, "hello", 5) == 5) {
            close(client);
        }
    }
}

/* holder SOCKET PIDFILE HELPER [ARG...]: PARENT among the arguments
 * becomes this pid. Runs the helper to its end. */
static int holder(int argc, char **argv) {
    char name[128];
    char self[16];
    static int listener;
    pthread_t thread;
    FILE *pids;
    pid_t child;
    int status;
    int index;

    snprintf(name, sizeof(name), "%s_5000", argv[0]);
    unlink(name);
    listener = bound(name, SOCK_STREAM);
    if (listener < 0 || pthread_create(&thread, NULL, greet, &listener) != 0) {
        return 240;
    }
    snprintf(self, sizeof(self), "%d", (int)getpid());
    for (index = 2; index < argc; index++) {
        if (strcmp(argv[index], "PARENT") == 0) {
            argv[index] = self;
        }
    }
    child = fork();
    if (child == 0) {
        execv(argv[2], &argv[2]);
        _exit(241);
    }
    pids = fopen(argv[1], "w");
    if (pids != NULL) {
        fprintf(pids, "%d\n", (int)child);
        fclose(pids);
    }
    if (waitpid(child, &status, 0) != child) {
        return 242;
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}

static void *nothing(void *argument) { return argument; }

static struct sockaddr_un flipping;
static volatile int flip_stop;

static void *flip(void *argument) {
    const char *const *names = argument;
    while (!flip_stop) {
        memcpy(flipping.sun_path, names[0], strlen(names[0]) + 1);
        memcpy(flipping.sun_path, names[1], strlen(names[1]) + 1);
    }
    return NULL;
}

/* 0 when every connection that came through greets as rv's listener
 * does, 201 when none came through, 202 when another was reached. */
static int flips(const char *own, const char *other) {
    const char *names[2] = { own, other };
    struct timespec began;
    struct timespec now;
    pthread_t thread;
    int through = 0;

    flipping.sun_family = AF_UNIX;
    pthread_create(&thread, NULL, flip, names);
    clock_gettime(CLOCK_MONOTONIC, &began);
    do {
        char text[8] = "";
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (connect(fd, (struct sockaddr *)&flipping, sizeof(flipping)) == 0) {
            if (read(fd, text, 5) != 5 || strcmp(text, "hello") != 0) {
                return 202;
            }
            through++;
        }
        close(fd);
        clock_gettime(CLOCK_MONOTONIC, &now);
    } while (now.tv_sec - began.tv_sec < 2);
    flip_stop = 1;
    pthread_join(thread, NULL);
    return through > 0 ? 0 : 201;
}

int main(int argc, char **argv) {
    const char *op = argc > 1 ? argv[1] : "";
    const char *a = argc > 2 ? argv[2] : "";
    const char *b = argc > 3 ? argv[3] : "";
    char text[8] = "";
    int fd;

    if (strcmp(op, "holder") == 0) {
        return holder(argc - 2, argv + 2);
    }
    /* Outside the cage: another program of the user's. */
    if (strcmp(op, "outside") == 0) {
        fd = bound(a, SOCK_STREAM);
        while (fd >= 0) {
            int client = accept(fd, NULL, NULL);
            if (client < 0 || write(client, "other", 5) != 5) {
                return 1;
            }
            close(client);
        }
        return 1;
    }
    if (strcmp(op, "bind") == 0) {
        return bound(a, SOCK_STREAM) >= 0 ? 0 : FAILED("bind");
    }
    if (strcmp(op, "bind-private") == 0) {
        struct stat info;
        fd = bound(a, SOCK_STREAM);
        if (fd < 0) {
            return FAILED("bind");
        }
        /* rv alone may connect to it. */
        return stat(a, &info) == 0 && (info.st_mode & 077) != 0 ? 203 : 0;
    }
    if (strcmp(op, "connect") == 0) {
        fd = connected(a, SOCK_STREAM);
        if (fd < 0) {
            return FAILED("connect");
        }
        return read(fd, text, 5) == 5 && strcmp(text, "hello") == 0 ? 0 : 202;
    }
    if (strcmp(op, "connect-kept") == 0) {
        /* Blocking and close-on-exec are the caller's, before and after. */
        fd = connected(a, SOCK_STREAM);
        if (fd < 0) {
            return FAILED("connect");
        }
        return (fcntl(fd, F_GETFL) & O_NONBLOCK) == 0 && (fcntl(fd, F_GETFD) & FD_CLOEXEC) != 0 ? 0 : 204;
    }
    if (strcmp(op, "connect-seqpacket") == 0) {
        return connected(a, SOCK_SEQPACKET) >= 0 ? 0 : FAILED("connect");
    }
    if (strcmp(op, "datagram") == 0) {
        return bound(a, SOCK_DGRAM) >= 0 ? 0 : FAILED("datagram");
    }
    if (strcmp(op, "socket") == 0) {
        return socket(atoi(a), atoi(b), 0) >= 0 ? 0 : FAILED("socket");
    }
    if (strcmp(op, "listen-unbound") == 0) {
        fd = socket(AF_UNIX, SOCK_STREAM, 0);
        return listen(fd, 1) == 0 ? 0 : FAILED("listen");
    }
    if (strcmp(op, "flip") == 0) {
        return flips(a, b);
    }
    if (strcmp(op, "read") == 0) {
        fd = open(a, O_RDONLY);
        return fd >= 0 && read(fd, text, 1) >= 0 ? 0 : FAILED("read");
    }
    if (strcmp(op, "write") == 0) {
        fd = open(a, O_WRONLY | O_CREAT, 0600);
        return fd >= 0 && write(fd, "x", 1) == 1 ? 0 : FAILED("write");
    }
    if (strcmp(op, "unlink") == 0) {
        return unlink(a) == 0 ? 0 : FAILED("unlink");
    }
    if (strcmp(op, "exec") == 0) {
        execl(a, a, (char *)NULL);
        return FAILED("exec");
    }
    if (strcmp(op, "kill") == 0) {
        return kill((pid_t)atoi(a), 0) == 0 ? 0 : FAILED("kill");
    }
    if (strcmp(op, "kill-parent") == 0) {
        return kill(getppid(), 0) == 0 ? 0 : FAILED("kill");
    }
    if (strcmp(op, "descriptor-owner") == 0) {
        /* The process the kernel signals when the socket can be read. */
        int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
        return fd >= 0 && fcntl(fd, F_SETOWN, atoi(a)) == 0 ? 0 : FAILED("fcntl");
    }
    if (strcmp(op, "kick") == 0) {
        /* A thread of its own, as Firecracker stops a vCPU. */
        signal(SIGUSR1, SIG_IGN);
        return syscall(SYS_tkill, (pid_t)syscall(SYS_gettid), SIGUSR1) == 0 ? 0 : FAILED("tkill");
    }
    if (strcmp(op, "thread") == 0) {
        pthread_t thread;
        errno = pthread_create(&thread, NULL, nothing, NULL);
        return errno == 0 && pthread_join(thread, NULL) == 0 ? 0 : FAILED("thread");
    }
    if (strcmp(op, "fork") == 0 || strcmp(op, "vfork") == 0 || strcmp(op, "clone3") == 0) {
        /* CLONE_PARENT_SETTID and so on aside, `clone` with SIGCHLD alone
         * is a fork. */
        long child = op[0] == 'c' ? syscall(SYS_clone3, NULL, 0) : syscall(SYS_clone, SIGCHLD, 0, 0, 0, 0);
#ifdef SYS_vfork
        if (op[0] == 'v') {
            child = vfork();
        }
#endif
        if (child == 0) {
            _exit(0);
        }
        return child > 0 ? 0 : FAILED("fork");
    }
    if (strcmp(op, "limits") == 0) {
        struct rlimit core;
        if (getrlimit(RLIMIT_CORE, &core) != 0 || core.rlim_cur != 0 || core.rlim_max != 0) {
            return 205;
        }
        return prctl(PR_GET_NO_NEW_PRIVS, 0, 0, 0, 0) == 1 ? 0 : 206;
    }
    if (strcmp(op, "descriptors") == 0) {
        for (fd = 3; fd < 256; fd++) {
            if (fcntl(fd, F_GETFD) >= 0) {
                return 207;
            }
        }
        return 0;
    }
    if (strcmp(op, "run") == 0) {
        /* Says its pid, then runs until it is ended. */
        fprintf(stderr, "%d\n", (int)getpid());
        sleep(60);
        return 208;
    }
    if (strcmp(op, "ignore-term") == 0) {
        signal(SIGTERM, SIG_IGN);
        fprintf(stderr, "%d\n", (int)getpid());
        for (;;) {
            pause();
        }
    }
    fprintf(stderr, "vmm_cage_probe: unknown operation %s\n", op);
    return 239;
}
