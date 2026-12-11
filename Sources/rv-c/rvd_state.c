#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include "rvd_state.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

#ifndef O_CLOEXEC
#define O_CLOEXEC 0
#endif

static const char kArmed[] = "armed\n";
static const char kRestartingPrefix[] = "restarting ";

enum RvRvdState rv_rvd_state_parse(const char *buf, size_t len, long long now) {
    size_t prefix = sizeof kRestartingPrefix - 1;
    size_t i;
    long long deadline = 0;
    if (buf == NULL) {
        return RV_RVD_STATE_INVALID;
    }
    if (len == sizeof kArmed - 1 && memcmp(buf, kArmed, len) == 0) {
        return RV_RVD_STATE_ARMED;
    }
    /* "restarting " + 1..18 digits + "\n": no sign, no leading zero, no
     * other whitespace. 18 digits cannot overflow a long long. */
    if (len < prefix + 2 || len > prefix + 19 || memcmp(buf, kRestartingPrefix, prefix) != 0
        || buf[len - 1] != '\n' || buf[prefix] == '0') {
        return RV_RVD_STATE_INVALID;
    }
    for (i = prefix; i < len - 1; i++) {
        if (buf[i] < '0' || buf[i] > '9') {
            return RV_RVD_STATE_INVALID;
        }
        deadline = deadline * 10 + (buf[i] - '0');
    }
    if (deadline < now || deadline > now + RV_RVD_STATE_RESTART_WINDOW_S) {
        return RV_RVD_STATE_RESTART_EXPIRED;
    }
    return RV_RVD_STATE_RESTARTING;
}

enum RvRvdState rv_rvd_state_read(const char *path, long long now) {
    struct stat st;
    char buf[RV_RVD_STATE_MAX + 1];
    size_t got = 0;
    int fd;
    if (path == NULL) {
        return RV_RVD_STATE_INVALID;
    }
    fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) {
        return errno == ENOENT ? RV_RVD_STATE_ABSENT : RV_RVD_STATE_INVALID;
    }
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != getuid()
        || (st.st_mode & (S_IWGRP | S_IWOTH)) != 0
        || st.st_size < 0 || st.st_size > RV_RVD_STATE_MAX) {
        close(fd);
        return RV_RVD_STATE_INVALID;
    }
    /* Read to EOF (one byte past the cap) so a file that grew after fstat
     * is refused rather than parsed from a prefix. */
    for (;;) {
        ssize_t n = read(fd, buf + got, sizeof buf - got);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n < 0) {
            close(fd);
            return RV_RVD_STATE_INVALID;
        }
        if (n == 0) {
            break;
        }
        got += (size_t)n;
        if (got > RV_RVD_STATE_MAX) {
            close(fd);
            return RV_RVD_STATE_INVALID;
        }
    }
    close(fd);
    return rv_rvd_state_parse(buf, got, now);
}

int rv_rvd_state_allows_observe(enum RvRvdState state) {
    return state == RV_RVD_STATE_ABSENT || state == RV_RVD_STATE_RESTARTING;
}

/* ── Hook miss notes ─────────────────────────────────────────────────── */

static int miss_field_ok(const char *s) {
    size_t i;
    if (s == NULL || s[0] == '\0') {
        return 0;
    }
    for (i = 0; s[i] != '\0'; i++) {
        char c = s[i];
        if (i >= 48 || !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
                         || c == '.' || c == '/' || c == '_' || c == '-')) {
            return 0;
        }
    }
    return 1;
}

int rv_hook_miss_line(long long now, const char *agent, const char *reason, long long waited_ms,
                      char *out, size_t cap) {
    int n;
    if (out == NULL || cap == 0) {
        return -1;
    }
    out[0] = '\0';
    if (now < 0 || !miss_field_ok(agent) || !miss_field_ok(reason)) {
        return -1;
    }
    if (waited_ms >= 0) {
        n = snprintf(out, cap, "{\"at\":%lld,\"agent\":\"%s\",\"reason\":\"%s\",\"waited_ms\":%lld}\n",
                     now, agent, reason, waited_ms);
    } else {
        n = snprintf(out, cap, "{\"at\":%lld,\"agent\":\"%s\",\"reason\":\"%s\"}\n", now, agent, reason);
    }
    if (n < 0 || (size_t)n >= cap) {
        out[0] = '\0';
        return -1;
    }
    return 0;
}

/* The `at` of a note line `line[0..len)` (no newline), or -1. */
static long long miss_line_at(const char *line, size_t len) {
    static const char prefix[] = "{\"at\":";
    size_t p = sizeof prefix - 1;
    long long at = 0;
    size_t digits = 0;
    if (len < p + 2 || memcmp(line, prefix, p) != 0 || line[len - 1] != '}') {
        return -1;
    }
    while (p < len && line[p] >= '0' && line[p] <= '9' && digits < 18) {
        at = at * 10 + (line[p] - '0');
        p++;
        digits++;
    }
    if (digits == 0 || p >= len || line[p] != ',') {
        return -1;
    }
    return at;
}

size_t rv_hook_miss_retain(const char *buf, size_t len, long long now, size_t budget, char *out) {
    size_t start = 0;
    size_t kept = 0;
    size_t first;
    if (buf == NULL || out == NULL) {
        return 0;
    }
    /* Pass 1: whole, recent lines, in order. */
    while (start < len) {
        const char *nl = memchr(buf + start, '\n', len - start);
        size_t end;
        long long at;
        if (nl == NULL) {
            break; /* a torn last line is dropped */
        }
        end = (size_t)(nl - buf);
        at = miss_line_at(buf + start, end - start);
        if (at >= 0 && at >= now - RV_HOOK_MISS_KEEP_S && at <= now + 60) {
            memmove(out + kept, buf + start, end - start + 1);
            kept += end - start + 1;
        }
        start = end + 1;
    }
    /* Pass 2: drop the oldest whole lines until the rest fit. */
    first = 0;
    while (kept - first > budget) {
        const char *nl = memchr(out + first, '\n', kept - first);
        if (nl == NULL) {
            first = kept;
            break;
        }
        first = (size_t)(nl - out) + 1;
    }
    if (first > 0) {
        memmove(out, out + first, kept - first);
        kept -= first;
    }
    return kept;
}

static int miss_write_all(int fd, const char *data, size_t len) {
    size_t off = 0;
    int interrupts = 0;
    while (off < len) {
        ssize_t n = write(fd, data + off, len - off);
        if (n > 0) {
            off += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR && interrupts++ < 16) {
            continue;
        }
        return -1;
    }
    return 0;
}

static int miss_owned_regular(int fd) {
    struct stat st;
    /* st_nlink == 1: a hard link to another owner-only file must never
     * get rv's lines appended (security review S4). */
    return fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == getuid()
        && st.st_nlink == 1 && (st.st_mode & (S_IRWXG | S_IRWXO)) == 0;
}

/* Rewrites the notes at `path` (open as `fd`) with only what
 * rv_hook_miss_retain keeps. Runs under the sidecar lock. */
static int miss_compact(const char *path, int fd, long long now) {
    char tmp[4096];
    char *buf;
    char *kept;
    size_t got = 0;
    size_t keep;
    size_t cap = 2 * (size_t)RV_HOOK_MISS_MAX_BYTES;
    int out;
    int n = snprintf(tmp, sizeof tmp, "%s.tmp", path);
    if (n <= 0 || (size_t)n >= sizeof tmp) {
        return -1;
    }
    buf = malloc(cap);
    kept = malloc(cap);
    if (buf == NULL || kept == NULL) {
        free(buf);
        free(kept);
        return -1;
    }
    /* The newest `cap` bytes: an oversized file is cut from its start. */
    {
        off_t end = lseek(fd, 0, SEEK_END);
        off_t from = end > (off_t)cap ? end - (off_t)cap : 0;
        if (end < 0 || lseek(fd, from, SEEK_SET) < 0) {
            free(buf);
            free(kept);
            return -1;
        }
    }
    for (;;) {
        ssize_t r = read(fd, buf + got, cap - got);
        if (r < 0 && errno == EINTR) {
            continue;
        }
        if (r < 0) {
            free(buf);
            free(kept);
            return -1;
        }
        if (r == 0 || (got += (size_t)r) == cap) {
            break;
        }
    }
    keep = rv_hook_miss_retain(buf, got, now, RV_HOOK_MISS_MAX_BYTES / 2, kept);
    free(buf);
    (void)unlink(tmp);
    out = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (out < 0) {
        free(kept);
        return -1;
    }
    if (miss_write_all(out, kept, keep) != 0 || fsync(out) != 0 || close(out) != 0
        || rename(tmp, path) != 0) {
        free(kept);
        (void)unlink(tmp);
        return -1;
    }
    free(kept);
    return 0;
}

static void miss_sleep_ms(long ms) {
    struct timespec ts;
    ts.tv_sec = 0;
    ts.tv_nsec = ms * 1000000L;
    while (nanosleep(&ts, &ts) != 0 && errno == EINTR) {
    }
}

int rv_hook_miss_append(const char *path, const char *line, long long now) {
    char lock_path[4096];
    size_t len;
    int lock_fd;
    int fd;
    int tries;
    int rc = -1;
    struct stat st;
    int n;
    if (path == NULL || line == NULL || (len = strlen(line)) == 0 || len > RV_HOOK_MISS_LINE_MAX
        || line[len - 1] != '\n') {
        return -1;
    }
    n = snprintf(lock_path, sizeof lock_path, "%s.lock", path);
    if (n <= 0 || (size_t)n >= sizeof lock_path) {
        return -1;
    }
    lock_fd = open(lock_path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0600);
    if (lock_fd < 0) {
        return -1;
    }
    if (!miss_owned_regular(lock_fd)) {
        close(lock_fd);
        return -1;
    }
    for (tries = 0; tries < RV_HOOK_MISS_LOCK_TRIES; tries++) {
        if (flock(lock_fd, LOCK_EX | LOCK_NB) == 0) {
            break;
        }
        if (errno != EWOULDBLOCK && errno != EINTR) {
            tries = RV_HOOK_MISS_LOCK_TRIES;
            break;
        }
        miss_sleep_ms(5);
    }
    if (tries >= RV_HOOK_MISS_LOCK_TRIES) {
        close(lock_fd);
        return -1;
    }
    fd = open(path, O_RDWR | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0600);
    if (fd >= 0 && miss_owned_regular(fd) && fstat(fd, &st) == 0) {
        if (st.st_size + (off_t)len > RV_HOOK_MISS_MAX_BYTES) {
            if (miss_compact(path, fd, now) == 0) {
                close(fd);
                fd = open(path, O_RDWR | O_APPEND | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
                if (fd >= 0 && !miss_owned_regular(fd)) {
                    close(fd);
                    fd = -1;
                }
            } else {
                close(fd);
                fd = -1;
            }
        }
        if (fd >= 0 && fstat(fd, &st) == 0 && st.st_size + (off_t)len <= RV_HOOK_MISS_MAX_BYTES) {
            /* Close a torn last line first so this row stays whole. */
            char last = '\n';
            if (st.st_size > 0 && pread(fd, &last, 1, st.st_size - 1) != 1) {
                last = '\n';
            }
            if ((last == '\n' || miss_write_all(fd, "\n", 1) == 0) && miss_write_all(fd, line, len) == 0) {
                rc = 0;
            }
        }
    }
    if (fd >= 0) {
        close(fd);
    }
    (void)flock(lock_fd, LOCK_UN);
    close(lock_fd);
    return rc;
}
