#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif

#include "json_escape.h"
#include "json_reply.h"
#include "evaluation_route.h"
#include "daemon_trust.h"
#include "hook_fallback.h"
#include "local_eval.h"
#include "observe_gate.h"
#include "rvd_state.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pwd.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <time.h>
#include <unistd.h>
#include <sys/wait.h>
#ifdef __APPLE__
#include <dispatch/dispatch.h>
#include <mach-o/dyld.h>
#include <xpc/xpc.h>
#else
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#endif

extern char **environ;

/* ManagedPolicyLocation.installedDirectory. Test builds may pin this and
 * the config path to fixtures at compile time; release builds never do,
 * and neither is ever read from the environment. */
#ifndef RV_HOOK_MANAGED_POLICY_DIR
#ifdef __APPLE__
#define RV_HOOK_MANAGED_POLICY_DIR "/Library/Application Support/RV/managed"
#else
#define RV_HOOK_MANAGED_POLICY_DIR "/etc/rv/managed"
#endif
#endif

/* A test build that pins the observe config must pin the rvd state marker
 * too, so the operator's own marker never leaks into fixture runs. */
#if defined(RV_HOOK_OBSERVE_CONFIG_PATH) && !defined(RV_HOOK_RVD_STATE_PATH)
#error "RV_HOOK_OBSERVE_CONFIG_PATH requires RV_HOOK_RVD_STATE_PATH"
#endif

/* systemd's per-user runtime root: rvd's unit gets
 * XDG_RUNTIME_DIR=/run/user/<uid> and binds <that>/rv/evaluate.sock; an rvd
 * started without XDG_RUNTIME_DIR binds the same uid-derived path
 * (UnixSocketPath.production). Test builds may pin a fixture root; release
 * builds never do, and it is never read from the environment. */
#ifndef RV_HOOK_USER_RUNTIME_ROOT
#define RV_HOOK_USER_RUNTIME_ROOT "/run/user"
#endif

/* Release builds never override this; Scripts/observe-stop-proof-macos.sh
 * pins a throwaway label so it can boot out a real launchd job without
 * touching the installed rvd. */
#ifndef RV_MACH_SERVICE
#define RV_MACH_SERVICE "dev.rv.evaluate"
#endif
#define RV_IPC_KEY "rv.ipc"
#define RV_STDIN_KEY "rv.stdin"
#define RV_CLIENT_SEMVER "1.0.0"
#define RV_STDIN_XPC_MAX 1048576
/* Hello covers launchd (re)starting rvd; hookEvaluate covers a
 * cold judge load (the daemon enforces its own shorter deadline). */
/* Set once, before rvd is asked, when the owner turned on `rv observe on`
 * (observe_gate.h): no call is ever stopped, so rvd gets short budgets and
 * a call it cannot answer in time runs unchecked, with a miss note. */
static int rv_observe_all = 0;

/* rv doctor's proof call (a top-level "rv_proof" in the hook input): it
 * proves the hook stops, so rvd down or hung renders the deny shape for it
 * instead of the default allow, as under `rv observe on`. */
static int rv_proof_call = 0;
#define RV_HELLO_TIMEOUT_MS 3000
#define RV_EVALUATE_TIMEOUT_MS 8000
#define RV_OBSERVE_ALL_HELLO_TIMEOUT_MS 1000
#define RV_OBSERVE_ALL_EVALUATE_TIMEOUT_MS 2500
#define RV_OBSERVE_ALL_SEND_CUTOFF_MS 1500
#define RV_HOOK_RETRY_DELAY_MS 200
/* The evaluate request is never sent later than this after the process
 * started. rvd's own budget (HookDeadline, 7 s) runs from when the request
 * arrives, so this cutoff bounds when rvd can still spend a grant:
 * 5 s + 7 s < the 15 s host shim. Without it, two 3 s hellos plus the one
 * retry could deliver the request about 12 s in, and rvd could spend an
 * allow-once grant after the host had already given up. Past the cutoff the
 * hook fails closed without sending anything. */
#define RV_EVALUATE_SEND_CUTOFF_MS 5000
/* The budgets in force: shorter while observing every call. */
#define HELLO_MS (rv_observe_all ? RV_OBSERVE_ALL_HELLO_TIMEOUT_MS : RV_HELLO_TIMEOUT_MS)
#define EVALUATE_MS (rv_observe_all ? RV_OBSERVE_ALL_EVALUATE_TIMEOUT_MS : RV_EVALUATE_TIMEOUT_MS)
#define SEND_CUTOFF_MS (rv_observe_all ? RV_OBSERVE_ALL_SEND_CUTOFF_MS : RV_EVALUATE_SEND_CUTOFF_MS)
/* The hook-local door runs only after rvd failed to answer, and only when
 * its whole RV_LOCAL_DEADLINE_MS still ends this long after the process
 * started: inside the 15 s host shim with a margin for the reply. A door
 * it cannot finish is not started (the evaluator's write deadline assumes
 * the full second), and the call takes rvd's fallback. */
#define RV_LOCAL_DOOR_LATEST_END_MS 14000

struct ByteBuf {
    unsigned char *p;
    size_t len;
    size_t cap;
    int has_nul;
};

enum BufferReadResult {
    BUF_READ_ERROR = -1,
    BUF_READ_OK = 0,
    BUF_READ_LIMIT = 1
};

static int buf_grow_to(struct ByteBuf *b, size_t add, size_t max_cap) {
    size_t need;
    size_t ncap;
    unsigned char *np;
    if (add > (size_t)-1 - b->len) {
        return -1;
    }
    need = b->len + add;
    if (need > max_cap) {
        return -1;
    }
    if (need <= b->cap) {
        return 0;
    }
    ncap = b->cap == 0 ? 4096 : b->cap;
    if (ncap > max_cap) {
        ncap = max_cap;
    }
    while (ncap < need) {
        if (ncap > max_cap / 2) {
            ncap = max_cap;
            break;
        }
        ncap *= 2;
    }
    np = (unsigned char *)realloc(b->p, ncap);
    if (np == NULL) {
        return -1;
    }
    b->p = np;
    b->cap = ncap;
    return 0;
}

static int buf_read_fd_limited(struct ByteBuf *b, int fd, size_t limit) {
    const size_t max_cap = limit == SIZE_MAX ? SIZE_MAX : limit + 1;
    for (;;) {
        size_t room;
        ssize_t r;

        if (b->len == limit) {
            unsigned char extra;
            do {
                r = read(fd, &extra, 1);
            } while (r < 0 && errno == EINTR);
            if (r < 0) {
                return BUF_READ_ERROR;
            }
            if (r == 0) {
                return BUF_READ_OK;
            }
            if (buf_grow_to(b, 1, max_cap) != 0) {
                return BUF_READ_ERROR;
            }
            b->p[b->len] = extra;
            if (extra == 0) {
                b->has_nul = 1;
            }
            b->len += 1;
            return BUF_READ_LIMIT;
        }

        room = limit - b->len;
        if (room > 4096) {
            room = 4096;
        }
        if (buf_grow_to(b, room, max_cap) != 0) {
            return BUF_READ_ERROR;
        }
        r = read(fd, b->p + b->len, room);
        if (r < 0) {
            if (errno == EINTR) {
                continue;
            }
            return BUF_READ_ERROR;
        }
        if (r == 0) {
            return BUF_READ_OK;
        }
        if (memchr(b->p + b->len, 0, (size_t)r) != NULL) {
            b->has_nul = 1;
        }
        b->len += (size_t)r;
    }
}

static int write_all(int fd, const void *p, size_t n) {
    const unsigned char *b = (const unsigned char *)p;
    while (n > 0) {
        ssize_t w = write(fd, b, n);
        if (w < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        if (w == 0) {
            return -1;
        }
        b += (size_t)w;
        n -= (size_t)w;
    }
    return 0;
}

/* `--adapter <python> <adapter>` (AdapterCommand.renderThroughRv): the host
 * runs rv first and its Python adapter only when there is something to say.
 * An allow (exit 0, no output) for input rv's strict JSON reader accepts
 * ends here, without starting Python. Every other answer goes to the
 * adapter with the host's own input (hand_over), so each stop, ask, odd
 * reply and refused input reads exactly as when Python asked rv itself.
 * Off (NULL) for a plain `rv hook`. */
static const char *rv_adapter_python = NULL;
static const char *rv_adapter_path = NULL;

/* What rv would have printed, held for the adapter (rv_adapter_python). */
static struct ByteBuf rv_held_out;
/* The host's input as read so far, for the adapter to read again. */
static const struct ByteBuf *rv_held_in = NULL;
#define RV_HELD_OUT_MAX (8 * 1048576)
/* Longer than every rvd budget above and the local door (14 s), and the
 * same 15 s the Python adapter gives rv: SIGALRM ends rv, and the hook
 * command's `||` half reports the timeout as a stop. */
#define RV_ADAPTER_LIMIT_S 15
#define RV_ANSWER_FD 3

static int hook_write_out(const void *p, size_t n) {
    if (rv_adapter_python == NULL) {
        return write_all(STDOUT_FILENO, p, n);
    }
    if (n == 0) {
        return 0;
    }
    if (buf_grow_to(&rv_held_out, n, RV_HELD_OUT_MAX) != 0) {
        return -1;
    }
    memcpy(rv_held_out.p + rv_held_out.len, p, n);
    rv_held_out.len += n;
    return 0;
}

/* The adapter says what broke itself; Python never showed rv's stderr. */
static void hook_write_err(const void *p, size_t n) {
    if (rv_adapter_python == NULL) {
        (void)write_all(STDERR_FILENO, p, n);
    }
}

/* A pipe whose ends are both above RV_ANSWER_FD, so neither is lost when
 * the read ends move to 0 and 3. */
static int pipe_above(int fds[2]) {
    int low[2];
    if (pipe(low) != 0) {
        return -1;
    }
    fds[0] = fcntl(low[0], F_DUPFD, RV_ANSWER_FD + 1);
    fds[1] = fcntl(low[1], F_DUPFD, RV_ANSWER_FD + 1);
    close(low[0]);
    close(low[1]);
    return fds[0] < 0 || fds[1] < 0 ? -1 : 0;
}

/* Becomes the Python adapter. `code` >= 0 passes rv's answer: its output on
 * fd 3 and its exit code. -1 passes none, and the adapter asks rv itself.
 * `rest` >= 0 is a host input not read to its end: the writer copies it on.
 * A child writes the pipes (the input can be larger than a pipe holds): it
 * only writes, copies and exits, so nothing that dislikes fork runs in it.
 * Any failure exits non-zero, and the hook command's `||` half stops the
 * call. */
static void hand_over(int code, int rest) {
    int in[2];
    int out[2];
    char number[16];
    char *plain[] = {(char *)rv_adapter_python, "-I", "-S", (char *)rv_adapter_path, NULL, NULL, NULL};
    pid_t writer;

    (void)alarm(0);
    if (pipe_above(in) != 0 || pipe_above(out) != 0) {
        _exit(1);
    }
    writer = fork();
    if (writer < 0) {
        _exit(1);
    }
    if (writer == 0) {
        int source = rest >= 0 ? fcntl(rest, F_DUPFD, RV_ANSWER_FD + 1) : -1;
        /* Never hold the host's pipes open: it waits for their end. */
        close(STDIN_FILENO);
        close(STDOUT_FILENO);
        close(STDERR_FILENO);
        close(in[0]);
        close(out[0]);
        /* The adapter reads its input to the end before the answer. */
        if (rv_held_in == NULL || write_all(in[1], rv_held_in->p, rv_held_in->len) == 0) {
            char chunk[4096];
            while (source >= 0) {
                ssize_t n = read(source, chunk, sizeof chunk);
                if (n < 0 && errno == EINTR) {
                    continue;
                }
                if (n <= 0 || write_all(in[1], chunk, (size_t)n) != 0) {
                    break;
                }
            }
        }
        close(in[1]);
        (void)write_all(out[1], rv_held_out.p, rv_held_out.len);
        _exit(0);
    }
    if (dup2(in[0], STDIN_FILENO) < 0 || dup2(out[0], RV_ANSWER_FD) < 0) {
        _exit(1);
    }
    close(in[0]);
    close(in[1]);
    close(out[0]);
    close(out[1]);
    if (code >= 0) {
        (void)snprintf(number, sizeof number, "%d", code);
        plain[4] = "--answered";
        plain[5] = number;
    } else {
        close(RV_ANSWER_FD);
    }
    /* A disposition of ignored survives exec; Python sets its own. */
    signal(SIGPIPE, SIG_DFL);
    execv(rv_adapter_python, plain);
    _exit(1);
}

/* Ends the hook. With an adapter, only a plain allow ends here. */
static void hook_exit(int code) {
    if (rv_adapter_python == NULL) {
        _exit(code);
    }
    if (code == 0 && rv_held_out.len == 0 && rv_held_in != NULL && !rv_held_in->has_nul
        && rv_json_strict_object((const char *)rv_held_in->p, rv_held_in->len))
    {
        _exit(0);
    }
    hand_over(code & 0xff, -1);
}

static int bytes_contain(const struct ByteBuf *b, const char *needle) {
    size_t n = strlen(needle);
    size_t i;
    for (i = 0; i + n <= b->len; i++) {
        if (b->p[i] == (unsigned char)needle[0] && memcmp(b->p + i, needle, n) == 0) {
            return 1;
        }
    }
    return 0;
}

static int is_help_flag(const char *s) {
    return strcmp(s, "-h") == 0 || strcmp(s, "--help") == 0;
}

static int is_valid_host(const char *s) {
    return strcmp(s, "grok") == 0
        || strcmp(s, "pi") == 0
        || strcmp(s, "opencode") == 0
        || strcmp(s, "claude") == 0
        || strcmp(s, "openclaw") == 0
        || strcmp(s, "hermes") == 0
        || strcmp(s, "codex") == 0
        || strcmp(s, "cursor") == 0
        || strcmp(s, "antigravity") == 0
        || strcmp(s, "muse") == 0;
}

/* 0 = pipe, 1 = exec rv-cli with the same argv. */
static int parse_hook_argv(int argc, char **argv, const char **host_out) {
    int i;
    const char *host = "grok";
    for (i = 1; i < argc; i++) {
        if (is_help_flag(argv[i])) {
            return 1;
        }
    }
    if (argc < 2 || strcmp(argv[1], "hook") != 0) {
        return 1;
    }
    for (i = 2; i < argc; i++) {
        const char *a = argv[i];
        if (strcmp(a, "--host") == 0) {
            if (i + 1 >= argc) {
                return 1;
            }
            i += 1;
            host = argv[i];
            continue;
        }
        if (strncmp(a, "--host=", 7) == 0) {
            host = a + 7;
            continue;
        }
        if (strcmp(a, "--adapter") == 0) {
            if (i + 2 >= argc || argv[i + 1][0] != '/' || argv[i + 2][0] != '/') {
                return 1;
            }
            rv_adapter_python = argv[i + 1];
            rv_adapter_path = argv[i + 2];
            i += 2;
            continue;
        }
        return 1;
    }
    /* Only Claude reads an empty exit 0 as allow and has an adapter that
     * takes rv's answer (`--answered`). */
    if (!is_valid_host(host) || (rv_adapter_python != NULL && strcmp(host, "claude") != 0)) {
        return 1;
    }
    *host_out = host;
    return 0;
}

static char g_cli_path[PATH_MAX];

/* `<dir of the running executable>/<name>`, when it is executable. */
static int find_sibling(const char *name, char *out, size_t cap) {
    char executable[PATH_MAX];
    char resolved[PATH_MAX];
    /* argv[0], PATH and HOME are not an authority for locating trusted code. */
#ifdef __APPLE__
    uint32_t capacity = sizeof executable;
    if (_NSGetExecutablePath(executable, &capacity) != 0) {
        return 0;
    }
#else
    ssize_t size = readlink("/proc/self/exe", executable, sizeof executable - 1);
    if (size < 0 || size >= (ssize_t)sizeof executable - 1) {
        return 0;
    }
    executable[size] = '\0';
#endif
    if (realpath(executable, resolved) != NULL) {
        char *slash = strrchr(resolved, '/');
        if (slash != NULL) {
            *slash = '\0';
            int n = snprintf(out, cap, "%s/%s", resolved, name);
            if (n > 0 && (size_t)n < cap && access(out, X_OK) == 0) {
                return 1;
            }
        }
    }
    return 0;
}

static const char *find_rv_cli(void) {
    return find_sibling("rv-cli", g_cli_path, sizeof g_cli_path) ? g_cli_path : NULL;
}

static void exec_same_argv(char **argv) {
    const char *cli = find_rv_cli();
    if (cli == NULL) {
        /*
         * Operator argv (doctor, packs, status, help) must not die silently:
         * silence makes `rv doctor` unreachable in exactly the broken state
         * it exists to diagnose. Hook miss paths never come through here;
         * they emit an explicit host-compatible denial.
         */
        fprintf(stderr,
                "rv: rv-cli not found next to the running executable (%s)\n",
                argv[0] != NULL ? argv[0] : "rv");
        _exit(2);
    }
    execve(cli, argv, environ);
    fprintf(stderr, "rv: cannot exec %s: %s\n", cli, strerror(errno));
    _exit(2);
}

/* The owner's config.json puts this host in observe mode (observe_gate.h).
 * The home comes from the passwd entry, never $HOME: hook environment can
 * come from project-scoped host config an agent writes. */
static int owner_chose_observe(const char *host) {
#ifdef RV_HOOK_OBSERVE_CONFIG_PATH
    return rv_observe_gate_applies(RV_HOOK_OBSERVE_CONFIG_PATH, RV_HOOK_MANAGED_POLICY_DIR, host);
#else
    char path[PATH_MAX];
    struct passwd *pw = getpwuid(getuid());
    int n;
    if (pw == NULL || pw->pw_dir == NULL || pw->pw_dir[0] != '/') {
        return 0;
    }
    n = snprintf(path, sizeof path, "%s/.config/rv/config.json", pw->pw_dir);
    if (n <= 0 || (size_t)n >= sizeof path) {
        return 0;
    }
    return rv_observe_gate_applies(path, RV_HOOK_MANAGED_POLICY_DIR, host);
#endif
}

/* The owner's `rv observe on` (observe_gate.h), read from config.json
 * under the passwd home, never the environment. */
static int owner_observes_all(void) {
#ifdef RV_HOOK_OBSERVE_CONFIG_PATH
    return rv_observe_all_gate_applies(RV_HOOK_OBSERVE_CONFIG_PATH, RV_HOOK_MANAGED_POLICY_DIR);
#else
    char path[PATH_MAX];
    struct passwd *pw = getpwuid(getuid());
    int n;
    if (pw == NULL || pw->pw_dir == NULL || pw->pw_dir[0] != '/') {
        return 0;
    }
    n = snprintf(path, sizeof path, "%s/.config/rv/config.json", pw->pw_dir);
    if (n <= 0 || (size_t)n >= sizeof path) {
        return 0;
    }
    return rv_observe_all_gate_applies(path, RV_HOOK_MANAGED_POLICY_DIR);
#endif
}

/* Whether the rvd state marker (rvd_state.h) lets observe mode step aside:
 * rvd never ran here, or a restart was announced and is still due. Same
 * passwd-home derivation as owner_chose_observe. */
static int rvd_state_allows_observe(void) {
    long long now = (long long)time(NULL);
#ifdef RV_HOOK_RVD_STATE_PATH
    return rv_rvd_state_allows_observe(rv_rvd_state_read(RV_HOOK_RVD_STATE_PATH, now));
#else
    char path[PATH_MAX];
    struct passwd *pw = getpwuid(getuid());
    int n;
    if (pw == NULL || pw->pw_dir == NULL || pw->pw_dir[0] != '/') {
        return 0;
    }
    n = snprintf(path, sizeof path, "%s/.config/rv/rvd-state", pw->pw_dir);
    if (n <= 0 || (size_t)n >= sizeof path) {
        return 0;
    }
    return rv_rvd_state_allows_observe(rv_rvd_state_read(path, now));
#endif
}

/* The owner's first name for the stop's `who` line, from this account's
 * passwd full name (gecos), never the environment an agent sets. Empty
 * when the name is not one plain word (the stop then says "your user"). */
static void owner_first_name(char *out, size_t cap) {
    struct passwd entry;
    struct passwd *found = NULL;
    char buf[4096];
    out[0] = '\0';
    if (getpwuid_r(getuid(), &entry, buf, sizeof buf, &found) != 0 || found == NULL) {
        return;
    }
    (void)rv_owner_first_name(entry.pw_gecos, out, cap);
}

static long long rv_started_ms = -1;
static long long monotonic_ms(void);

/* One miss note (rvd_state.h) for a stop rvd caused: time, agent and the
 * rule id only, never the request. Best effort and bounded; the stop is
 * rendered the same whether or not the note lands. A test build that pins
 * the rvd state marker writes notes only to its own pinned path. */
static void note_hook_miss_rule(const char *host, const char *rule) {
    char line[RV_HOOK_MISS_LINE_MAX];
    long long now = (long long)time(NULL);
    long long waited = rv_started_ms < 0 ? -1 : monotonic_ms() - rv_started_ms;
    if (rv_hook_miss_line(now, host, rule, waited, line, sizeof line) != 0) {
        return;
    }
#if defined(RV_HOOK_MISS_PATH)
    (void)rv_hook_miss_append(RV_HOOK_MISS_PATH, line, now);
#elif defined(RV_HOOK_RVD_STATE_PATH)
    (void)line;
#else
    {
        char path[PATH_MAX];
        struct passwd *pw = getpwuid(getuid());
        int n;
        if (pw == NULL || pw->pw_dir == NULL || pw->pw_dir[0] != '/') {
            return;
        }
        n = snprintf(path, sizeof path, "%s/.config/rv/hook-misses.jsonl", pw->pw_dir);
        if (n <= 0 || (size_t)n >= sizeof path) {
            return;
        }
        (void)rv_hook_miss_append(path, line, now);
    }
#endif
}

static void note_hook_miss(const char *host, enum RvHookFailure failure) {
    note_hook_miss_rule(host, rv_hook_failure_rule(failure));
}

/* `rv observe on`: the call runs. The host's allow wire is written first,
 * then the miss note (`rule`: why it ran without rvd's allow). Exits 0. */
static void observe_all_run(const char *host, int rvd_answered, const char *rule) {
    struct RvHookFallback fallback;
    if (rv_hook_observe_all_render(host, rvd_answered, &fallback) != 0) {
        hook_exit(0);
    }
    (void)hook_write_out(fallback.out, strlen(fallback.out));
    hook_write_err(fallback.err, strlen(fallback.err));
    note_hook_miss_rule(host, rule);
    hook_exit(0);
}

/* No CLI replay. Renders the classified fallback (hook_fallback.h): input,
 * untrusted and protocol failures always deny; rvd down or hung
 * (unreachable, timeout, connection, stopped) follows RV_HOOK_WHEN_DOWN:
 * by default the call runs and leaves a miss note (SPEC build 29). Under
 * the owner's opt-in "ask", an unreachable daemon steps aside when the
 * owner chose observe mode and the rvd state marker allows it. rv doctor's
 * proof call keeps guarding (it proves the hook stops), as under
 * `rv observe on`. */
static void fail_hook(const char *host, enum RvHookFailure failure) {
    struct RvHookFallback fallback;
    char owner[RV_OWNER_NAME_MAX + 1];
    enum RvWhenDown mode;
    /* The owner chose that nothing stops: every class runs, noted. */
    if (rv_observe_all) {
        observe_all_run(host, 0, rv_hook_failure_rule(failure));
    }
    mode = rv_when_down_parse(getenv(RV_HOOK_WHEN_DOWN_ENV));
    if (mode == RV_WHEN_DOWN_ALLOW && rv_proof_call) {
        mode = RV_WHEN_DOWN_DENY;
    }
    /* Only an absent daemon (a slow one would still enforce rv's
     * self-protection), and only under the opt-in ask: the default already
     * runs the call, and an explicit deny is stricter and wins. */
    if (mode == RV_WHEN_DOWN_ASK && failure == RV_HOOK_FAIL_UNREACHABLE
        && owner_chose_observe(host)) {
        /* ... and only when rvd never ran here or announced its restart:
         * an rvd that was stopped or crashed keeps the ask/deny fallback,
         * so stopping rvd is not a way around rv. */
        if (rvd_state_allows_observe()) {
            mode = RV_WHEN_DOWN_OBSERVE;
        } else {
            failure = RV_HOOK_FAIL_STOPPED;
        }
    }
    owner_first_name(owner, sizeof owner);
    if (rv_hook_fallback_render_for(host, failure, mode, owner[0] != '\0' ? owner : NULL, &fallback) != 0) {
        /* Unreachable for valid hosts; exit 2 blocks on Claude and Codex. */
        hook_exit(2);
    }
    (void)hook_write_out(fallback.out, strlen(fallback.out));
    hook_write_err(fallback.err, strlen(fallback.err));
    /* The stop is written before the note's file I/O (security review S5):
     * a hung filesystem under rv's config dir can delay the exit, never
     * the stop the host already has. */
    if (rv_hook_fallback_notes_miss(host, failure, mode)) {
        note_hook_miss(host, failure);
    }
    hook_exit(fallback.exit_code);
}

static long long monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0;
    }
    return (long long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* True once the evaluate request may no longer be sent (see
 * RV_EVALUATE_SEND_CUTOFF_MS). A missing start time never blocks. */
static int past_evaluate_send_cutoff(void) {
    if (rv_started_ms < 0) {
        return 0;
    }
    return monotonic_ms() - rv_started_ms > SEND_CUTOFF_MS;
}

static void sleep_ms(long ms) {
    struct timespec ts;
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = (ms % 1000) * 1000000L;
    while (nanosleep(&ts, &ts) != 0 && errno == EINTR) {
    }
}

/* RFC 4122 UUID v4 from /dev/urandom. Not Apple-only; not libuuid. */
static int rv_uuid_v4(char out[37]) {
    unsigned char b[16];
    size_t got = 0;
    int fd = open("/dev/urandom", O_RDONLY);
    if (fd < 0) {
        return -1;
    }
    while (got < sizeof b) {
        ssize_t n = read(fd, b + got, sizeof b - got);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            close(fd);
            return -1;
        }
        if (n == 0) {
            close(fd);
            return -1;
        }
        got += (size_t)n;
    }
    close(fd);
    b[6] = (unsigned char)((b[6] & 0x0f) | 0x40);
    b[8] = (unsigned char)((b[8] & 0x3f) | 0x80);
    (void)snprintf(
        out,
        37,
        "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
        b[0],
        b[1],
        b[2],
        b[3],
        b[4],
        b[5],
        b[6],
        b[7],
        b[8],
        b[9],
        b[10],
        b[11],
        b[12],
        b[13],
        b[14],
        b[15]
    );
    return 0;
}

static const char kIdPrefix[] = "{\"id\":\"";
static const char kAfterId[] =
    "\",\"method\":{\"hookEvaluate\":{\"clientSemver\":\"1.0.0\",\"host\":\"";
#ifdef __APPLE__
/* stdin travels as xpc_data `rv.stdin`, not a JSON string. */
static const char kAfterHost[] = "\"}},\"protocol\":\"rv.ipc.v1\"}";
#else
static const char kAfterHost[] = "\",\"stdin\":\"";
static const char kSuffix[] = "\"}},\"protocol\":\"rv.ipc.v1\"}";
#endif

static char *build_request(
    const char *host,
    const unsigned char *stdin_bytes,
    size_t stdin_len,
    size_t *out_len,
    char request_id[37]
) {
    char uuid[37];
    size_t host_len;
    size_t total;
    char *json;
    char *w;
#ifndef __APPLE__
    size_t esc_len = 0;
    size_t wrote = 0;

    if (rv_json_escape(stdin_bytes, stdin_len, NULL, 0, &esc_len) != 0) {
        return NULL;
    }
#else
    (void)stdin_bytes;
    (void)stdin_len;
#endif
    if (rv_uuid_v4(uuid) != 0) {
        return NULL;
    }
    memcpy(request_id, uuid, sizeof uuid);
    host_len = strlen(host);
#ifdef __APPLE__
    total = (sizeof kIdPrefix - 1) + 36 + (sizeof kAfterId - 1) + host_len
        + (sizeof kAfterHost - 1);
#else
    total = (sizeof kIdPrefix - 1) + 36 + (sizeof kAfterId - 1) + host_len
        + (sizeof kAfterHost - 1) + esc_len + (sizeof kSuffix - 1);
#endif
    json = (char *)malloc(total + 1);
    if (json == NULL) {
        return NULL;
    }
    w = json;
    memcpy(w, kIdPrefix, sizeof kIdPrefix - 1);
    w += sizeof kIdPrefix - 1;
    memcpy(w, uuid, 36);
    w += 36;
    memcpy(w, kAfterId, sizeof kAfterId - 1);
    w += sizeof kAfterId - 1;
    memcpy(w, host, host_len);
    w += host_len;
    memcpy(w, kAfterHost, sizeof kAfterHost - 1);
    w += sizeof kAfterHost - 1;
#ifndef __APPLE__
    if (rv_json_escape(stdin_bytes, stdin_len, w, esc_len + 1, &wrote) != 0) {
        free(json);
        return NULL;
    }
    w += wrote;
    memcpy(w, kSuffix, sizeof kSuffix - 1);
    w += sizeof kSuffix - 1;
#endif
    *w = '\0';
    *out_len = (size_t)(w - json);
    return json;
}

#ifdef __APPLE__
struct XpcWait {
    dispatch_semaphore_t sem;
    xpc_object_t reply;
};

/* One XPC request/reply round trip. Returns a retained, sender-verified
 * reply dictionary, or NULL with *failure set (and *retryable set when
 * the failure is transient: timeout, connection invalid/interrupted).
 *
 * UNREACHABLE (the only class observe mode may step aside for) is
 * reported only when `discovery` is set and launchd refuses the Mach
 * service connection (XPC_ERROR_CONNECTION_INVALID: not registered for
 * this user), so nothing reached rvd. Every other connection error is
 * CONNECTION: an interrupted discovery means a live rvd went away, and
 * after discovery the daemon's identity is verified, so a drop there may
 * be rvd draining (which an agent can trigger), never proof of absence. */
static xpc_object_t xpc_exchange(
    xpc_connection_t conn,
    const void *json,
    size_t json_len,
    const void *stdin_bytes,
    size_t stdin_len,
    int64_t timeout_ms,
    int discovery,
    enum RvHookFailure *failure,
    int *retryable
) {
    xpc_object_t msg;
    struct XpcWait *wait;
    long timed_out;
    xpc_object_t reply;

    *failure = RV_HOOK_FAIL_CONNECTION;
    *retryable = 0;
    wait = (struct XpcWait *)calloc(1, sizeof *wait);
    if (wait == NULL) {
        return NULL;
    }
    wait->sem = dispatch_semaphore_create(0);
    if (wait->sem == NULL) {
        free(wait);
        return NULL;
    }

    msg = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_data(msg, RV_IPC_KEY, json, json_len);
    xpc_dictionary_set_data(
        msg,
        RV_STDIN_KEY,
        stdin_bytes != NULL ? stdin_bytes : "",
        stdin_len
    );
    xpc_connection_send_message_with_reply(
        conn,
        msg,
        dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0),
        ^(xpc_object_t event) {
            if (event != NULL) {
                wait->reply = xpc_retain(event);
            }
            dispatch_semaphore_signal(wait->sem);
        }
    );
    xpc_release(msg);

    timed_out = dispatch_semaphore_wait(
        wait->sem,
        dispatch_time(DISPATCH_TIME_NOW, timeout_ms * (int64_t)NSEC_PER_MSEC)
    );
    if (timed_out != 0) {
        /*
         * Intentional orphan on timeout: the reply block may still fire
         * once and write wait->reply, so freeing `wait` here would race
         * that block. The struct and its semaphore live until process
         * exit (_exit), bounded to one small allocation per timed-out
         * exchange (at most two per invocation: one retry).
         */
        *failure = RV_HOOK_FAIL_TIMEOUT;
        *retryable = 1;
        return NULL;
    }
    reply = wait->reply;
    dispatch_release(wait->sem);
    free(wait);
    if (reply == NULL) {
        return NULL;
    }
    if (xpc_get_type(reply) == XPC_TYPE_ERROR) {
        /* Not registered / launchd refused (INVALID) or rvd exited
         * mid-exchange (INTERRUPTED, e.g. a crash or a replaced binary). */
        *retryable = reply == XPC_ERROR_CONNECTION_INVALID
            || reply == XPC_ERROR_CONNECTION_INTERRUPTED;
        if (discovery && reply == XPC_ERROR_CONNECTION_INVALID) {
            *failure = RV_HOOK_FAIL_UNREACHABLE;
        }
        xpc_release(reply);
        return NULL;
    }
    if (xpc_get_type(reply) != XPC_TYPE_DICTIONARY) {
        *failure = RV_HOOK_FAIL_PROTOCOL;
        xpc_release(reply);
        return NULL;
    }
    /* A Mach service name is not server identity. Do not consume
     * authority-bearing results from an unverified daemon. */
    if (!rv_verify_daemon_reply(reply)) {
        *failure = RV_HOOK_FAIL_UNTRUSTED;
        /* A stale rvd (binary replaced by an upgrade) answers once and then
         * exits; launchd starts the new binary on the next connect. Callers
         * zero this after the hookEvaluate exchange, so it only retries
         * Hellos. */
        *retryable = 1;
        xpc_release(reply);
        return NULL;
    }
    return reply;
}

/* Strict HelloAck-ok scan: `"ok":true` outside strings, and no
 * `"skewReason"` outside strings. Anything else fails closed. */
static int hello_ack_ok(const char *p, size_t n) {
    size_t i = 0;
    int saw_ok_true = 0;
    while (i < n) {
        char c = p[i];
        if (c == '"') {
            size_t start = i + 1;
            size_t j = start;
            while (j < n && p[j] != '"') {
                if (p[j] == '\\' && j + 1 < n) {
                    j += 2;
                } else {
                    j++;
                }
            }
            if (j >= n) {
                return 0;
            }
            if (j - start == 10 && memcmp(p + start, "skewReason", 10) == 0) {
                return 0;
            }
            if (j - start == 2 && memcmp(p + start, "ok", 2) == 0) {
                size_t k = j + 1;
                while (k < n && (p[k] == ' ' || p[k] == '\t'
                                 || p[k] == '\n' || p[k] == '\r'))
                {
                    k++;
                }
                if (k < n && p[k] == ':') {
                    k++;
                    while (k < n && (p[k] == ' ' || p[k] == '\t'
                                     || p[k] == '\n' || p[k] == '\r'))
                    {
                        k++;
                    }
                    if (k + 4 <= n && memcmp(p + k, "true", 4) == 0) {
                        saw_ok_true = 1;
                    }
                }
            }
            i = j + 1;
        } else {
            i++;
        }
    }
    return saw_ok_true;
}

#define RV_ACTION_ENDPOINT_KEY "rv.action-endpoint"
static const char kHelloJson[] =
    "{\"protocol\":\"rv.ipc.v1\",\"clientSemver\":\"1.0.0\"}";

/* Mach-service discovery, then action-endpoint evaluation. Mirrors
 * XPCEvaluateClient.perform: Hello on the Mach service, Hello again on
 * the pinned endpoint, then the hook request. The Mach service answers
 * discovery only; anything else there is authorizationDenied.
 *
 * Every reply's sender is verified in xpc_exchange (daemon_trust.h)
 * before any field is consumed, exactly like the Swift client.
 *
 * Returns 0, or the failure class. *retryable is set only for transient
 * failures that happen before the hookEvaluate request is sent: once it
 * is sent the daemon may have acted on it, so it is never resent. */
static int xpc_hook_evaluate(
    const void *json,
    size_t json_len,
    const void *stdin_bytes,
    size_t stdin_len,
    char **reply_json,
    size_t *reply_len,
    int *retryable
) {
    xpc_connection_t discovery = NULL;
    xpc_connection_t actions = NULL;
    xpc_object_t reply = NULL;
    xpc_object_t endpoint_obj = NULL;
    const void *data;
    size_t n = 0;
    char *copy;
    enum RvHookFailure failure = RV_HOOK_FAIL_CONNECTION;
    int ok = 0;

    *retryable = 0;
    discovery = xpc_connection_create_mach_service(RV_MACH_SERVICE, NULL, 0);
    if (discovery == NULL) {
        return RV_HOOK_FAIL_CONNECTION;
    }
    xpc_connection_set_event_handler(discovery, ^(xpc_object_t event) {
        (void)event;
    });
    xpc_connection_resume(discovery);

    reply = xpc_exchange(
        discovery, kHelloJson, sizeof kHelloJson - 1, NULL, 0,
        HELLO_MS, 1, &failure, retryable);
    if (reply == NULL) {
        goto out;
    }
    data = xpc_dictionary_get_data(reply, RV_IPC_KEY, &n);
    if (data == NULL || n == 0) {
        failure = RV_HOOK_FAIL_PROTOCOL;
        goto out;
    }
    if (!hello_ack_ok((const char *)data, n)) {
        failure = RV_HOOK_FAIL_UNTRUSTED;
        *retryable = 1;
        goto out;
    }
    endpoint_obj = xpc_dictionary_get_value(reply, RV_ACTION_ENDPOINT_KEY);
    if (endpoint_obj == NULL
        || xpc_get_type(endpoint_obj) != XPC_TYPE_ENDPOINT)
    {
        failure = RV_HOOK_FAIL_PROTOCOL;
        goto out;
    }
    actions = xpc_connection_create_from_endpoint(endpoint_obj);
    xpc_release(reply);
    reply = NULL;
    if (actions == NULL) {
        failure = RV_HOOK_FAIL_CONNECTION;
        goto out;
    }
    xpc_connection_set_event_handler(actions, ^(xpc_object_t event) {
        (void)event;
    });
    xpc_connection_resume(actions);

    reply = xpc_exchange(
        actions, kHelloJson, sizeof kHelloJson - 1, NULL, 0,
        HELLO_MS, 0, &failure, retryable);
    if (reply == NULL) {
        goto out;
    }
    data = xpc_dictionary_get_data(reply, RV_IPC_KEY, &n);
    if (data == NULL || n == 0) {
        failure = RV_HOOK_FAIL_PROTOCOL;
        goto out;
    }
    if (!hello_ack_ok((const char *)data, n)) {
        failure = RV_HOOK_FAIL_UNTRUSTED;
        *retryable = 1;
        goto out;
    }
    xpc_release(reply);
    reply = NULL;

    if (past_evaluate_send_cutoff()) {
        /* Too late for rvd to finish before the host gives up. */
        failure = RV_HOOK_FAIL_TIMEOUT;
        *retryable = 0;
        goto out;
    }
    /* Point of no return: from here on nothing is retried. */
    reply = xpc_exchange(actions, json, json_len, stdin_bytes, stdin_len,
                         EVALUATE_MS, 0, &failure, retryable);
    *retryable = 0;
    if (reply == NULL) {
        goto out;
    }
    data = xpc_dictionary_get_data(reply, RV_IPC_KEY, &n);
    if (data == NULL || n == 0) {
        failure = RV_HOOK_FAIL_PROTOCOL;
        goto out;
    }
    copy = (char *)malloc(n + 1);
    if (copy == NULL) {
        failure = RV_HOOK_FAIL_PROTOCOL;
        goto out;
    }
    memcpy(copy, data, n);
    copy[n] = '\0';
    *reply_json = copy;
    *reply_len = n;
    ok = 1;

out:
    if (reply != NULL) {
        xpc_release(reply);
    }
    if (actions != NULL) {
        xpc_connection_cancel(actions);
        xpc_release(actions);
    }
    if (discovery != NULL) {
        xpc_connection_cancel(discovery);
        xpc_release(discovery);
    }
    return ok ? 0 : (int)failure;
}
#else

#define RV_UNIX_PATH_MAX 108
#define RV_FRAME_MAX 1048576

/* Milliseconds left before the send cutoff, at least 1 (0 would mean
 * "no timeout" to SO_SNDTIMEO). */
static long remaining_send_ms(void) {
    long long left;
    if (rv_started_ms < 0) {
        return EVALUATE_MS;
    }
    left = SEND_CUTOFF_MS - (monotonic_ms() - rv_started_ms);
    if (left < 1) {
        return 1;
    }
    return left > EVALUATE_MS ? EVALUATE_MS : (long)left;
}

/* Sends all of `p`, or fails with EAGAIN once the send cutoff passes: the
 * cutoff bounds when the whole request has arrived, not just when sending
 * began. A frame cut short is never evaluated by rvd. */
static int send_nosig(int fd, const void *p, size_t n) {
    const unsigned char *b = (const unsigned char *)p;
    while (n > 0) {
        if (past_evaluate_send_cutoff()) {
            errno = EAGAIN;
            return -1;
        }
        ssize_t w = send(fd, b, n, MSG_NOSIGNAL);
        if (w < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        if (w == 0) {
            errno = ECONNRESET;
            return -1;
        }
        b += (size_t)w;
        n -= (size_t)w;
    }
    return 0;
}

static int recv_exact(int fd, void *p, size_t n) {
    unsigned char *b = (unsigned char *)p;
    while (n > 0) {
        ssize_t r = recv(fd, b, n, 0);
        if (r < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        if (r == 0) {
            /* EOF: the peer closed. recv leaves errno untouched here, so set
             * it, or io_failure would classify a stale value. */
            errno = ECONNRESET;
            return -1;
        }
        b += (size_t)r;
        n -= (size_t)r;
    }
    return 0;
}

static void write_be32(unsigned char out[4], uint32_t v) {
    out[0] = (unsigned char)(v >> 24);
    out[1] = (unsigned char)(v >> 16);
    out[2] = (unsigned char)(v >> 8);
    out[3] = (unsigned char)v;
}

static uint32_t read_be32(const unsigned char in[4]) {
    return ((uint32_t)in[0] << 24) | ((uint32_t)in[1] << 16)
        | ((uint32_t)in[2] << 8) | (uint32_t)in[3];
}

/* rvd's socket: $XDG_RUNTIME_DIR/rv/evaluate.sock, or the uid-derived
 * RV_HOOK_USER_RUNTIME_ROOT/<uid>/rv/evaluate.sock when XDG_RUNTIME_DIR is
 * unset. *owner_derived is 1 only when the directory is the uid-derived
 * one (XDG unset, or exactly equal to it): only a miss there may count as
 * an absent daemon. An agent can set XDG_RUNTIME_DIR through
 * project-scoped host config, so a miss under any other directory proves
 * nothing about rvd. Returns -1 (fail closed) when XDG is set but empty,
 * or the path does not fit sockaddr_un. */
static int unix_socket_path(char *out, size_t cap, int *owner_derived) {
    const char *xdg = getenv("XDG_RUNTIME_DIR");
    char owner_dir[RV_UNIX_PATH_MAX];
    const char *dir;
    int n;
    *owner_derived = 0;
    n = snprintf(owner_dir, sizeof owner_dir, "%s/%lu",
                 RV_HOOK_USER_RUNTIME_ROOT, (unsigned long)getuid());
    if (n <= 0 || (size_t)n >= sizeof owner_dir) {
        return -1;
    }
    if (xdg == NULL) {
        dir = owner_dir;
    } else if (xdg[0] == '\0') {
        return -1;
    } else {
        dir = xdg;
    }
    n = snprintf(out, cap, "%s/rv/evaluate.sock", dir);
    if (n <= 0 || (size_t)n >= cap || (size_t)n + 1 > RV_UNIX_PATH_MAX) {
        return -1;
    }
    *owner_derived = strcmp(dir, owner_dir) == 0;
    return 0;
}

static void set_socket_timeouts(int fd, long ms) {
    struct timeval tv;
    tv.tv_sec = ms / 1000;
    tv.tv_usec = (ms % 1000) * 1000;
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
}

/* errno after a failed send/recv on a verified daemon: a socket timeout is
 * TIMEOUT, anything else (reset, EOF, broken pipe) is CONNECTION. Never
 * UNREACHABLE: the daemon was there, and rvd deliberately drops in-flight
 * requests while draining, which an agent can trigger. */
static int io_failure(void) {
    return (errno == EAGAIN || errno == EWOULDBLOCK)
        ? RV_HOOK_FAIL_TIMEOUT
        : RV_HOOK_FAIL_CONNECTION;
}

/* Returns 0, or the failure class. *retryable is set only for transient
 * failures before any request byte is sent (missing socket, refused,
 * connect timeout); once sent the request is never resent. UNREACHABLE
 * only for ENOENT / ECONNREFUSED on the uid-derived socket; every other
 * failure keeps the ask/deny fallback (CONNECTION, TIMEOUT, UNTRUSTED,
 * PROTOCOL). */
static int unix_hook_evaluate(
    const void *json,
    size_t json_len,
    char **reply_json,
    size_t *reply_len,
    int *retryable
) {
    char path[RV_UNIX_PATH_MAX];
    int fd;
    struct sockaddr_un addr;
    unsigned char header[4];
    uint32_t n;
    char *copy;
    int failure;
    int owner_derived;

    *retryable = 0;
    if (json_len == 0 || json_len > RV_FRAME_MAX) {
        return RV_HOOK_FAIL_INPUT;
    }
    if (unix_socket_path(path, sizeof path, &owner_derived) != 0) {
        return RV_HOOK_FAIL_CONNECTION;
    }

    fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) {
        return RV_HOOK_FAIL_CONNECTION;
    }
    set_socket_timeouts(fd, HELLO_MS);

    memset(&addr, 0, sizeof addr);
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, path, strlen(path) + 1);
    if (connect(fd, (struct sockaddr *)&addr, sizeof addr) != 0) {
        int err = errno;
        close(fd);
        if (err == ENOENT || err == ECONNREFUSED) {
            *retryable = 1;
            return owner_derived ? RV_HOOK_FAIL_UNREACHABLE : RV_HOOK_FAIL_CONNECTION;
        }
        if (err == EAGAIN || err == EWOULDBLOCK || err == ETIMEDOUT || err == EINPROGRESS) {
            *retryable = 1;
            return RV_HOOK_FAIL_TIMEOUT;
        }
        return RV_HOOK_FAIL_CONNECTION;
    }
    /* A socket path is not server identity. Verify the connected peer
     * is the sibling rvd before sending any action bytes. */
    if (!rv_verify_unix_daemon(fd)) {
        close(fd);
        /* Nothing sent yet; a stale rvd drains and exits on its own. */
        *retryable = 1;
        return RV_HOOK_FAIL_UNTRUSTED;
    }

    if (past_evaluate_send_cutoff()) {
        /* Too late for rvd to finish before the host gives up. */
        close(fd);
        *retryable = 0;
        return RV_HOOK_FAIL_TIMEOUT;
    }
    /* Point of no return: from here on nothing is retried. Each blocking
     * send waits at most until the cutoff (send_nosig also checks it
     * between partial sends); the reply then gets the full budget. */
    set_socket_timeouts(fd, remaining_send_ms());
    write_be32(header, (uint32_t)json_len);
    if (send_nosig(fd, header, 4) != 0 || send_nosig(fd, json, json_len) != 0) {
        failure = io_failure();
        close(fd);
        return failure;
    }
    set_socket_timeouts(fd, EVALUATE_MS);
    if (recv_exact(fd, header, 4) != 0) {
        failure = io_failure();
        close(fd);
        return failure;
    }
    n = read_be32(header);
    if (n == 0 || n > RV_FRAME_MAX) {
        close(fd);
        return RV_HOOK_FAIL_PROTOCOL;
    }
    copy = (char *)malloc((size_t)n + 1);
    if (copy == NULL) {
        close(fd);
        return RV_HOOK_FAIL_PROTOCOL;
    }
    if (recv_exact(fd, copy, (size_t)n) != 0) {
        failure = io_failure();
        free(copy);
        close(fd);
        return failure;
    }
    close(fd);
    copy[n] = '\0';
    *reply_json = copy;
    *reply_len = (size_t)n;
    return 0;
}
#endif

/* One retry, only for transient failures before the hookEvaluate request
 * left this process (launchd (re)starting rvd, an exit race). A daemon that
 * answered the first attempt in any way (untrusted, interrupted, slow) was
 * live, so a retry that then finds none is not proof of absence: the first
 * such failure is reported instead of UNREACHABLE. Something that failed
 * the identity check (UNTRUSTED) or sent an unreadable reply (PROTOCOL)
 * keeps that class whatever the retry finds: rvd down or hung runs by
 * default, so an impostor that answers once and then vanishes must not
 * turn into a down rvd. */
static int hook_evaluate(
    const char *request,
    size_t request_len,
    const struct ByteBuf *stdin_buf,
    char **reply_json,
    size_t *reply_len
) {
    int attempt;
    int failure = RV_HOOK_FAIL_CONNECTION;
    int seen_live = 0;
    for (attempt = 0; attempt < 2; attempt++) {
        int retryable = 0;
#ifdef __APPLE__
        failure = xpc_hook_evaluate(
            request, request_len, stdin_buf->p, stdin_buf->len,
            reply_json, reply_len, &retryable);
#else
        (void)stdin_buf;
        failure = unix_hook_evaluate(
            request, request_len, reply_json, reply_len, &retryable);
#endif
        if (failure == RV_HOOK_FAIL_UNREACHABLE && seen_live != 0) {
            failure = seen_live;
        } else if (failure != 0
                   && (seen_live == RV_HOOK_FAIL_UNTRUSTED || seen_live == RV_HOOK_FAIL_PROTOCOL)) {
            failure = seen_live;
        } else if (failure != 0 && failure != RV_HOOK_FAIL_UNREACHABLE && seen_live == 0) {
            seen_live = failure;
        }
        if (failure == 0 || !retryable) {
            break;
        }
        if (attempt == 0) {
            sleep_ms(RV_HOOK_RETRY_DELAY_MS);
        }
    }
    return failure;
}

/* A reply this hook may deliver: it parses, answers this request id, and
 * comes from a major-compatible service. 0 on success; on failure *reply
 * holds nothing. */
static int accept_reply(
    const char *json,
    size_t len,
    const char *request_id,
    struct RvHookReply *reply
) {
    memset(reply, 0, sizeof *reply);
    if (rv_parse_hook_reply(json, len, reply) != RV_HOOK_REPLY_OK) {
        return -1;
    }
    if (!reply->has_id || strcasecmp(reply->id, request_id) != 0
        || rv_should_miss_replay(
            RV_CLIENT_SEMVER,
            reply->has_service_semver ? reply->service_semver : NULL))
    {
        rv_hook_reply_free(reply);
        return -1;
    }
    return 0;
}

/* Writes an accepted reply's host wire and exits with its code. */
static void deliver_reply(const char *host, struct RvHookReply *reply) {
    int32_t code;
    /* `rv observe on`: rvd decides as it would guarding and lets a stop
     * run itself; a stop it still sends (the budget stop, an older build,
     * its own deadline, a full queue) is overruled here, with a note. */
    if (rv_observe_all && rv_hook_reply_stops(reply->stdout_bytes, reply->stdout_len, reply->exit_code)) {
        rv_hook_reply_free(reply);
        observe_all_run(host, 1, "rv.observe/ran");
    }
    if (hook_write_out(reply->stdout_bytes, reply->stdout_len) != 0) {
        rv_hook_reply_free(reply);
        rv_held_out.len = 0;
        /* A verdict the host could not receive must never degrade to
         * allow-mode silence: the always-deny class keeps the deny exit. */
        fail_hook(host, RV_HOOK_FAIL_INPUT);
    }
    code = reply->exit_code;
    rv_hook_reply_free(reply);
    hook_exit((int)code);
}

/* 1 when rvd's failure class is one the hook-local door may answer for:
 * rvd absent, slow, or its connection dropped. Never INPUT (the request
 * itself is bad), UNTRUSTED (something answered as rvd and failed its
 * identity check) or PROTOCOL (an unreadable reply): those always deny, as
 * impersonation must never soften. Pure. */
static int local_door_covers(int failure) {
    return failure == RV_HOOK_FAIL_UNREACHABLE
        || failure == RV_HOOK_FAIL_TIMEOUT
        || failure == RV_HOOK_FAIL_CONNECTION;
}

/* 1 when the door's full deadline still ends inside the host's budget
 * (RV_LOCAL_DOOR_LATEST_END_MS). A missing start time never blocks. */
static int local_door_has_time(void) {
    if (rv_started_ms < 0) {
        return 1;
    }
    return monotonic_ms() - rv_started_ms + RV_LOCAL_DEADLINE_MS <= RV_LOCAL_DOOR_LATEST_END_MS;
}

/* The hook-local door (local_eval.h, docs/architecture/hook-local-decide.md).
 * Runs only when rvd did not answer (local_door_covers). Delivers and exits
 * only when the trusted sibling evaluator returned a final verdict that is
 * a valid reply to this request. Anything else (no evaluator, untrusted,
 * slow, crashed, escalated, malformed, too little time left) returns, and
 * the caller renders rvd's failure exactly as it does without this door: a
 * local failure is never an answer, and never a fallback class either.
 * Home and user come from the passwd entry, never the environment. */
static void try_local_door(const char *host, const char *request_id, struct ByteBuf *stdin_buf) {
    char path[PATH_MAX];
    char reason[64];
    char *json = NULL;
    size_t len = 0;
    struct passwd *pw;
    struct RvHookReply reply;

    if (!local_door_has_time() || !find_sibling(RV_EVALUATOR_NAME, path, sizeof path)) {
        return;
    }
    pw = getpwuid(getuid());
    if (pw == NULL || pw->pw_dir == NULL || pw->pw_dir[0] != '/' || pw->pw_name == NULL) {
        return;
    }
    if (rv_local_evaluate(path, host, request_id, pw->pw_dir, pw->pw_name,
            stdin_buf->p, stdin_buf->len, RV_LOCAL_DEADLINE_MS, rv_verify_local_evaluator,
            &json, &len, reason, sizeof reason) != RV_LOCAL_FINAL) {
        return;
    }
    if (accept_reply(json, len, request_id, &reply) != 0) {
        free(json);
        return;
    }
    free(json);
    deliver_reply(host, &reply);
}

int main(int argc, char **argv) {
    const char *host = NULL;
    struct ByteBuf stdin_buf;
    char *request = NULL;
    size_t request_len = 0;
    char *reply_json = NULL;
    size_t reply_len = 0;
    char request_id[37];
    struct RvHookReply reply;
    int failure;

    rv_started_ms = monotonic_ms();
    /* Broken output pipes must not terminate RV before its denial path. */
    signal(SIGPIPE, SIG_IGN);

    if (parse_hook_argv(argc, argv, &host) != 0) {
        exec_same_argv(argv);
    }
    if (rv_adapter_python != NULL) {
        (void)alarm(RV_ADAPTER_LIMIT_S);
    }
    rv_observe_all = owner_observes_all();

    /* Action bytes go only to a verified daemon: Darwin verifies every
     * reply's sender in xpc_exchange, Linux verifies the connected peer
     * in unix_hook_evaluate (daemon_trust.h). Every failure below exits
     * through fail_hook with its class: malformed input, an untrusted
     * daemon and a garbled reply always deny; an unavailable or slow
     * daemon renders per RV_HOOK_WHEN_DOWN (hook_fallback.h; runs, noted,
     * by default). Nothing replays to rv-cli. */

    memset(&stdin_buf, 0, sizeof stdin_buf);
    int stdin_read = buf_read_fd_limited(&stdin_buf, STDIN_FILENO, RV_STDIN_XPC_MAX);
    rv_held_in = &stdin_buf;
    if (rv_adapter_python != NULL && stdin_read != BUF_READ_ERROR
        && (stdin_read == BUF_READ_LIMIT || bytes_contain(&stdin_buf, "\"SessionStart\"")))
    {
        /* The session hello has its own 2 s limit in the adapter, and an
         * input over rv's limit is still the adapter's to read whole. */
        hand_over(-1, stdin_read == BUF_READ_LIMIT ? STDIN_FILENO : -1);
    }
    if (stdin_read == BUF_READ_ERROR) {
        fail_hook(host, RV_HOOK_FAIL_INPUT);
    }

    if (stdin_read == BUF_READ_LIMIT) {
        fail_hook(host, RV_HOOK_FAIL_INPUT);
    }

    if (stdin_buf.has_nul
        || stdin_buf.len > RV_STDIN_XPC_MAX
        || !rv_utf8_is_valid(stdin_buf.p, stdin_buf.len))
    {
        fail_hook(host, RV_HOOK_FAIL_INPUT);
    }

    /* rv doctor's proof call (HookProof.markerKey at the top level, which
     * only rv writes) is checked as guarding: it proves the hook would
     * stop, and a stop is never the unsafe direction. */
    rv_proof_call = rv_json_has_top_level_string((const char *)stdin_buf.p, stdin_buf.len, "rv_proof");
    if (rv_observe_all && rv_proof_call) {
        rv_observe_all = 0;
    }

    request = build_request(host, stdin_buf.p, stdin_buf.len, &request_len, request_id);
    if (request == NULL) {
        fail_hook(host, RV_HOOK_FAIL_INPUT);
    }

    failure = hook_evaluate(request, request_len, &stdin_buf, &reply_json, &reply_len);
    free(request);
    if (failure != 0) {
        /* rvd did not answer. The hook-local door decides with rvd's own
         * code when it can (it exits with that verdict); what it cannot
         * decide still takes rvd's fallback below. */
        if (local_door_covers(failure) && !rv_observe_all) {
            try_local_door(host, request_id, &stdin_buf);
        }
        fail_hook(host, (enum RvHookFailure)failure);
    }

    if (accept_reply(reply_json, reply_len, request_id, &reply) != 0) {
        free(reply_json);
        fail_hook(host, RV_HOOK_FAIL_PROTOCOL);
    }
    free(reply_json);
    deliver_reply(host, &reply);
}
