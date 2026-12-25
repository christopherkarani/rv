/* Linux test double for run.sh, installed as the sibling `rvd` so the
 * hook's peer check (SO_PEERCRED + /proc/<pid>/exe) accepts it.
 *
 *   fake_rvd drop  <socket> <record>  accept one connection, unlink the
 *       socket (so a retry finds no daemon), read the whole request frame,
 *       write its byte count to <record>, then close without replying: a
 *       verified daemon dropping an in-flight request (rvd does this while
 *       draining). Run from a non-sibling path, the hook refuses the peer and
 *       sends nothing; the record is then never written.
 *   fake_rvd stale <socket>           bind and exit without listening: the
 *       socket file stays and connect gets ECONNREFUSED.
 *   fake_rvd hold  <socket> <seconds> bind and listen but never accept for
 *       <seconds>, then unlink and exit: rvd during its startup backoff
 *       wait. connect lands in the backlog and the reply never comes.
 *   fake_rvd answer <socket> <record> like drop, but replies to the
 *       request's id with a well-formed hookEvaluate reply whose stdout is
 *       RVD-ANSWER-MARKER: a live rvd that answered.
 *   fake_rvd skew   <socket> <record> like answer, from another major version.
 */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static int bind_at(const char *path) {
    struct sockaddr_un addr;
    int fd;
    if (strlen(path) >= sizeof addr.sun_path) {
        return -1;
    }
    fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        return -1;
    }
    memset(&addr, 0, sizeof addr);
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, path, strlen(path) + 1);
    if (bind(fd, (struct sockaddr *)&addr, sizeof addr) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static int read_exact(int fd, unsigned char *p, size_t n) {
    while (n > 0) {
        ssize_t r = read(fd, p, n);
        if (r < 0 && errno == EINTR) {
            continue;
        }
        if (r <= 0) {
            return -1;
        }
        p += r;
        n -= (size_t)r;
    }
    return 0;
}

static int write_all(int fd, const char *p, size_t n) {
    while (n > 0) {
        ssize_t w = write(fd, p, n);
        if (w < 0 && errno == EINTR) {
            continue;
        }
        if (w <= 0) {
            return -1;
        }
        p += w;
        n -= (size_t)w;
    }
    return 0;
}

/* Replies to the request id (the first "id":"<36 chars>" in the frame). */
static int answer(int conn, const unsigned char *body, uint32_t len, int deny, const char *semver) {
    static const char key[] = "\"id\":\"";
    char id[37];
    char reply[512];
    unsigned char header[4];
    const char *at = memmem(body, len, key, sizeof key - 1);
    int n;
    if (at == NULL || (size_t)(at - (const char *)body) + (sizeof key - 1) + 36 > len) {
        return -1;
    }
    memcpy(id, at + sizeof key - 1, 36);
    id[36] = '\0';
    n = snprintf(reply, sizeof reply,
        "{\"id\":\"%s\",\"protocol\":\"rv.ipc.v1\",\"result\":{\"hookEvaluate\":"
        "{\"exitCode\":0,\"serviceSemver\":\"%s\",\"stdout\":\"%s\",\"via\":\"xpc\"}}}",
        id, semver,
        deny ? "{\\\"hookSpecificOutput\\\":{\\\"hookEventName\\\":\\\"PreToolUse\\\","
               "\\\"permissionDecision\\\":\\\"deny\\\",\\\"permissionDecisionReason\\\":\\\"RVD-DENY-MARKER\\\"}}\\n"
             : "RVD-ANSWER-MARKER\\n");
    if (n <= 0 || (size_t)n >= sizeof reply) {
        return -1;
    }
    header[0] = (unsigned char)((unsigned)n >> 24);
    header[1] = (unsigned char)((unsigned)n >> 16);
    header[2] = (unsigned char)((unsigned)n >> 8);
    header[3] = (unsigned char)n;
    return write_all(conn, (const char *)header, 4) != 0 || write_all(conn, reply, (size_t)n) != 0 ? -1 : 0;
}

int main(int argc, char **argv) {
    unsigned char header[4];
    unsigned char *body = NULL;
    uint32_t len;
    int server = -1;
    int conn = -1;
    int status = 1;
    FILE *record;

    if (argc == 3 && strcmp(argv[1], "stale") == 0) {
        /* Closing keeps the bound socket file; nothing listens on it. */
        server = bind_at(argv[2]);
        if (server < 0) {
            return 1;
        }
        close(server);
        return 0;
    }
    if (argc == 4 && strcmp(argv[1], "hold") == 0) {
        alarm(60); /* never hang the suite */
        server = bind_at(argv[2]);
        if (server < 0 || listen(server, 8) != 0) {
            return 1;
        }
        sleep((unsigned)atoi(argv[3]));
        unlink(argv[2]);
        close(server);
        return 0;
    }
    if (argc != 4 || (strcmp(argv[1], "drop") != 0 && strcmp(argv[1], "answer") != 0
                      && strcmp(argv[1], "deny") != 0 && strcmp(argv[1], "skew") != 0)) {
        fprintf(stderr, "usage: fake_rvd drop|answer|deny|skew <socket> <record> | stale <socket> | hold <socket> <seconds>\n");
        return 2;
    }
    alarm(20); /* never hang the suite */
    server = bind_at(argv[2]);
    if (server < 0 || listen(server, 1) != 0) {
        goto out;
    }
    conn = accept(server, NULL, NULL);
    unlink(argv[2]);
    if (conn < 0 || read_exact(conn, header, 4) != 0) {
        goto out;
    }
    len = ((uint32_t)header[0] << 24) | ((uint32_t)header[1] << 16)
        | ((uint32_t)header[2] << 8) | (uint32_t)header[3];
    body = malloc(len == 0 ? 1 : len);
    if (body == NULL || read_exact(conn, body, len) != 0) {
        goto out;
    }
    record = fopen(argv[3], "w");
    if (record == NULL) {
        goto out;
    }
    fprintf(record, "%lu\n", (unsigned long)len + 4);
    fclose(record);
    if (strcmp(argv[1], "drop") != 0
        && answer(conn, body, len, strcmp(argv[1], "deny") == 0,
                  strcmp(argv[1], "skew") == 0 ? "2.0.0" : "1.0.0") != 0) {
        goto out;
    }
    status = 0;
out:
    free(body);
    if (conn >= 0) {
        close(conn);
    }
    if (server >= 0) {
        close(server);
    }
    return status;
}
