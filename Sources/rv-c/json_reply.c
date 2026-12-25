#include "json_reply.h"
#include "json_escape.h"

#include <stdlib.h>
#include <string.h>

/*
 * Recursion cap for skipping unknown values: a hostile or broken reply must
 * fail (MISS -> deny) instead of overflowing the hook process stack.
 */
#define RV_JSON_MAX_DEPTH 64

struct Cur {
    const char *p;
    const char *end;
    int err;
};

static void skip_ws(struct Cur *c) {
    while (c->p < c->end) {
        char ch = *c->p;
        if (ch != ' ' && ch != '\t' && ch != '\n' && ch != '\r') {
            break;
        }
        c->p += 1;
    }
}

static int peek(struct Cur *c) {
    skip_ws(c);
    if (c->p >= c->end) {
        return -1;
    }
    return (unsigned char)*c->p;
}

static int eat(struct Cur *c, char ch) {
    if (peek(c) != (unsigned char)ch) {
        c->err = 1;
        return -1;
    }
    c->p += 1;
    return 0;
}

static int skip_string_raw(struct Cur *c) {
    if (eat(c, '"') != 0) {
        return -1;
    }
    while (c->p < c->end) {
        char ch = *c->p;
        c->p += 1;
        if (ch == '"') {
            return 0;
        }
        if (ch == '\\') {
            if (c->p >= c->end) {
                c->err = 1;
                return -1;
            }
            c->p += 1;
        }
    }
    c->err = 1;
    return -1;
}

static int parse_string(struct Cur *c, char **out, size_t *out_len) {
    const char *start;
    size_t raw_len;
    if (eat(c, '"') != 0) {
        return -1;
    }
    start = c->p;
    while (c->p < c->end) {
        char ch = *c->p;
        if (ch == '"') {
            raw_len = (size_t)(c->p - start);
            c->p += 1;
            if (rv_json_unescape(start, raw_len, out, out_len) != 0) {
                c->err = 1;
                return -1;
            }
            return 0;
        }
        c->p += 1;
        if (ch == '\\') {
            if (c->p >= c->end) {
                c->err = 1;
                return -1;
            }
            c->p += 1;
        }
    }
    c->err = 1;
    return -1;
}

static int skip_value(struct Cur *c, int depth);

static int skip_object(struct Cur *c, int depth) {
    if (depth > RV_JSON_MAX_DEPTH || eat(c, '{') != 0) {
        return -1;
    }
    if (peek(c) == '}') {
        c->p += 1;
        return 0;
    }
    for (;;) {
        if (skip_string_raw(c) != 0) {
            return -1;
        }
        if (eat(c, ':') != 0) {
            return -1;
        }
        if (skip_value(c, depth + 1) != 0) {
            return -1;
        }
        skip_ws(c);
        if (peek(c) == ',') {
            c->p += 1;
            continue;
        }
        if (eat(c, '}') != 0) {
            return -1;
        }
        return 0;
    }
}

static int skip_array(struct Cur *c, int depth) {
    if (depth > RV_JSON_MAX_DEPTH || eat(c, '[') != 0) {
        return -1;
    }
    if (peek(c) == ']') {
        c->p += 1;
        return 0;
    }
    for (;;) {
        if (skip_value(c, depth + 1) != 0) {
            return -1;
        }
        skip_ws(c);
        if (peek(c) == ',') {
            c->p += 1;
            continue;
        }
        if (eat(c, ']') != 0) {
            return -1;
        }
        return 0;
    }
}

static int skip_number(struct Cur *c) {
    skip_ws(c);
    if (c->p < c->end && *c->p == '-') {
        c->p += 1;
    }
    int digits = 0;
    while (c->p < c->end && *c->p >= '0' && *c->p <= '9') {
        digits = 1;
        c->p += 1;
    }
    if (c->p < c->end && *c->p == '.') {
        c->p += 1;
        while (c->p < c->end && *c->p >= '0' && *c->p <= '9') {
            digits = 1;
            c->p += 1;
        }
    }
    if (c->p < c->end && (*c->p == 'e' || *c->p == 'E')) {
        c->p += 1;
        if (c->p < c->end && (*c->p == '+' || *c->p == '-')) {
            c->p += 1;
        }
        while (c->p < c->end && *c->p >= '0' && *c->p <= '9') {
            c->p += 1;
        }
    }
    if (!digits) {
        c->err = 1;
        return -1;
    }
    return 0;
}

static int skip_literal(struct Cur *c, const char *lit, size_t n) {
    skip_ws(c);
    if ((size_t)(c->end - c->p) < n || memcmp(c->p, lit, n) != 0) {
        c->err = 1;
        return -1;
    }
    c->p += n;
    return 0;
}

static int skip_value(struct Cur *c, int depth) {
    int ch = peek(c);
    if (ch < 0) {
        c->err = 1;
        return -1;
    }
    if (ch == '"') {
        return skip_string_raw(c);
    }
    if (ch == '{') {
        return skip_object(c, depth + 1);
    }
    if (ch == '[') {
        return skip_array(c, depth + 1);
    }
    if (ch == 't') {
        return skip_literal(c, "true", 4);
    }
    if (ch == 'f') {
        return skip_literal(c, "false", 5);
    }
    if (ch == 'n') {
        return skip_literal(c, "null", 4);
    }
    if (ch == '-' || (ch >= '0' && ch <= '9')) {
        return skip_number(c);
    }
    c->err = 1;
    return -1;
}

static int parse_int32(struct Cur *c, int32_t *out) {
    const char *start;
    char *endptr;
    long v;
    int neg = 0;
    skip_ws(c);
    start = c->p;
    if (c->p < c->end && *c->p == '-') {
        neg = 1;
        c->p += 1;
    }
    if (c->p >= c->end || *c->p < '0' || *c->p > '9') {
        c->err = 1;
        return -1;
    }
    while (c->p < c->end && *c->p >= '0' && *c->p <= '9') {
        c->p += 1;
    }
    if (c->p < c->end && (*c->p == '.' || *c->p == 'e' || *c->p == 'E')) {
        c->err = 1;
        return -1;
    }
    {
        size_t n = (size_t)(c->p - start);
        char buf[32];
        if (n == 0 || n >= sizeof buf) {
            c->err = 1;
            return -1;
        }
        memcpy(buf, start, n);
        buf[n] = '\0';
        v = strtol(buf, &endptr, 10);
        if (endptr == buf || *endptr != '\0') {
            c->err = 1;
            return -1;
        }
        if (neg == 0 && v < 0) {
            c->err = 1;
            return -1;
        }
        if (v < (long)INT32_MIN || v > (long)INT32_MAX) {
            c->err = 1;
            return -1;
        }
        *out = (int32_t)v;
        return 0;
    }
}

static int key_eq(const char *key, size_t n, const char *want) {
    size_t w = strlen(want);
    return n == w && memcmp(key, want, n) == 0;
}

static int next_object_key(struct Cur *c, int *first, char **key, size_t *key_len) {
    skip_ws(c);
    if (*first) {
        if (eat(c, '{') != 0) {
            return -1;
        }
        *first = 0;
        skip_ws(c);
        if (peek(c) == '}') {
            c->p += 1;
            return 1;
        }
    } else {
        skip_ws(c);
        if (peek(c) == ',') {
            c->p += 1;
            skip_ws(c);
        } else {
            if (eat(c, '}') != 0) {
                return -1;
            }
            return 1;
        }
    }
    if (parse_string(c, key, key_len) != 0) {
        return -1;
    }
    if (eat(c, ':') != 0) {
        free(*key);
        *key = NULL;
        return -1;
    }
    return 0;
}

static int parse_hook_evaluate(struct Cur *c, struct RvHookReply *out) {
    int first = 1;
    int saw_stdout = 0;
    int saw_exit = 0;
    int saw_via = 0;
    out->has_service_semver = 0;
    out->service_semver[0] = '\0';
    out->stdout_bytes = NULL;
    out->stdout_len = 0;
    out->exit_code = 0;

    for (;;) {
        char *key = NULL;
        size_t key_len = 0;
        int st = next_object_key(c, &first, &key, &key_len);
        if (st < 0) {
            return -1;
        }
        if (st == 1) {
            break;
        }
        if (key_eq(key, key_len, "stdout")) {
            free(key);
            if (saw_stdout) {
                c->err = 1;
                return -1;
            }
            if (parse_string(c, &out->stdout_bytes, &out->stdout_len) != 0) {
                return -1;
            }
            saw_stdout = 1;
        } else if (key_eq(key, key_len, "exitCode")) {
            free(key);
            if (saw_exit) {
                c->err = 1;
                return -1;
            }
            if (parse_int32(c, &out->exit_code) != 0) {
                return -1;
            }
            saw_exit = 1;
        } else if (key_eq(key, key_len, "via")) {
            char *via = NULL;
            size_t via_len = 0;
            free(key);
            if (saw_via) {
                c->err = 1;
                return -1;
            }
            if (parse_string(c, &via, &via_len) != 0) {
                return -1;
            }
            if (via_len != 3 || memcmp(via, "xpc", 3) != 0) {
                free(via);
                c->err = 1;
                return -1;
            }
            free(via);
            saw_via = 1;
        } else if (key_eq(key, key_len, "serviceSemver")) {
            char *sem = NULL;
            size_t sem_len = 0;
            int ch;
            free(key);
            ch = peek(c);
            if (ch == 'n') {
                if (skip_literal(c, "null", 4) != 0) {
                    return -1;
                }
            } else {
                if (parse_string(c, &sem, &sem_len) != 0) {
                    return -1;
                }
                if (sem_len >= sizeof out->service_semver) {
                    free(sem);
                    c->err = 1;
                    return -1;
                }
                memcpy(out->service_semver, sem, sem_len);
                out->service_semver[sem_len] = '\0';
                out->has_service_semver = 1;
                free(sem);
            }
        } else {
            free(key);
            if (skip_value(c, 0) != 0) {
                return -1;
            }
        }
    }
    if (!saw_stdout || !saw_exit || !saw_via) {
        c->err = 1;
        return -1;
    }
    return 0;
}

static int parse_result(struct Cur *c, struct RvHookReply *out) {
    int first = 1;
    int saw_hook = 0;
    int saw_error = 0;
    for (;;) {
        char *key = NULL;
        size_t key_len = 0;
        int st = next_object_key(c, &first, &key, &key_len);
        if (st < 0) {
            return -1;
        }
        if (st == 1) {
            break;
        }
        if (key_eq(key, key_len, "hookEvaluate")) {
            free(key);
            if (saw_hook) {
                c->err = 1;
                return -1;
            }
            if (parse_hook_evaluate(c, out) != 0) {
                return -1;
            }
            saw_hook = 1;
        } else if (key_eq(key, key_len, "error")) {
            free(key);
            saw_error = 1;
            if (skip_value(c, 0) != 0) {
                return -1;
            }
        } else {
            free(key);
            if (skip_value(c, 0) != 0) {
                return -1;
            }
        }
    }
    if (saw_error || !saw_hook) {
        c->err = 1;
        return -1;
    }
    return 0;
}

void rv_hook_reply_free(struct RvHookReply *reply) {
    if (reply == NULL) {
        return;
    }
    free(reply->stdout_bytes);
    reply->stdout_bytes = NULL;
    reply->stdout_len = 0;
}

enum RvHookReplyKind rv_parse_hook_reply(
    const char *json,
    size_t n,
    struct RvHookReply *out
) {
    struct Cur c;
    int first = 1;
    int saw_protocol = 0;
    int saw_result = 0;
    struct RvHookReply local;
    memset(&local, 0, sizeof local);
    memset(out, 0, sizeof *out);

    if (json == NULL && n > 0) {
        return RV_HOOK_REPLY_MISS;
    }
    c.p = json;
    c.end = json + n;
    c.err = 0;

    for (;;) {
        char *key = NULL;
        size_t key_len = 0;
        int st = next_object_key(&c, &first, &key, &key_len);
        if (st < 0) {
            rv_hook_reply_free(&local);
            return RV_HOOK_REPLY_MISS;
        }
        if (st == 1) {
            break;
        }
        if (key_eq(key, key_len, "protocol")) {
            char *proto = NULL;
            size_t proto_len = 0;
            free(key);
            if (parse_string(&c, &proto, &proto_len) != 0) {
                rv_hook_reply_free(&local);
                return RV_HOOK_REPLY_MISS;
            }
            if (proto_len != 9 || memcmp(proto, "rv.ipc.v1", 9) != 0) {
                free(proto);
                rv_hook_reply_free(&local);
                return RV_HOOK_REPLY_MISS;
            }
            free(proto);
            saw_protocol = 1;
        } else if (key_eq(key, key_len, "id")) {
            char *id = NULL;
            size_t id_len = 0;
            free(key);
            if (local.has_id || parse_string(&c, &id, &id_len) != 0) {
                free(id);
                rv_hook_reply_free(&local);
                return RV_HOOK_REPLY_MISS;
            }
            if (id_len != 36) {
                free(id);
                rv_hook_reply_free(&local);
                return RV_HOOK_REPLY_MISS;
            }
            memcpy(local.id, id, 36);
            local.id[36] = '\0';
            local.has_id = 1;
            free(id);
        } else if (key_eq(key, key_len, "result")) {
            free(key);
            /* A second result would reset and leak the first one's stdout. */
            if (saw_result || parse_result(&c, &local) != 0) {
                rv_hook_reply_free(&local);
                return RV_HOOK_REPLY_MISS;
            }
            saw_result = 1;
        } else {
            free(key);
            if (skip_value(&c, 0) != 0) {
                rv_hook_reply_free(&local);
                return RV_HOOK_REPLY_MISS;
            }
        }
    }
    skip_ws(&c);
    if (c.p != c.end || c.err || !local.has_id || !saw_protocol || !saw_result) {
        rv_hook_reply_free(&local);
        return RV_HOOK_REPLY_MISS;
    }
    *out = local;
    return RV_HOOK_REPLY_OK;
}

/* Guard-mode resolution levels for rv_guard_config_observes. */
#define RV_GUARD_UNSET 0
#define RV_GUARD_ENFORCE 1
#define RV_GUARD_OBSERVE 2

/* ASCII case-insensitive exact match (rvd lowercases before matching). */
static int value_is(const char *v, size_t n, const char *want) {
    size_t i;
    if (n != strlen(want)) {
        return 0;
    }
    for (i = 0; i < n; i++) {
        unsigned char ch = (unsigned char)v[i];
        if (ch >= 'A' && ch <= 'Z') {
            ch = (unsigned char)(ch - 'A' + 'a');
        }
        if (ch != (unsigned char)want[i]) {
            return 0;
        }
    }
    return 1;
}

/* A string value is returned in *str (caller frees); any other value is
 * skipped and *str stays NULL. A non-ASCII string is an error: rvd
 * lowercases Unicode, so ASCII matching here could read such a value
 * differently (KELVIN SIGN lowercases to k). */
static int string_or_skip(struct Cur *c, int depth, char **str, size_t *len) {
    size_t i;
    *str = NULL;
    *len = 0;
    if (peek(c) != '"') {
        return skip_value(c, depth);
    }
    if (parse_string(c, str, len) != 0) {
        return -1;
    }
    for (i = 0; i < *len; i++) {
        if ((unsigned char)(*str)[i] >= 0x80) {
            free(*str);
            *str = NULL;
            c->err = 1;
            return -1;
        }
    }
    return 0;
}

/* guard.mode, nested or flat: empty or non-string is unset; a non-empty
 * value is observe or enforce (unknown values do not fall through). */
static int read_mode_value(struct Cur *c, int depth, int *mode) {
    char *v;
    size_t n;
    if (string_or_skip(c, depth, &v, &n) != 0) {
        return -1;
    }
    if (v != NULL && n > 0) {
        *mode = value_is(v, n, "observe") ? RV_GUARD_OBSERVE : RV_GUARD_ENFORCE;
    }
    free(v);
    return 0;
}

static int read_guard_hosts(struct Cur *c, int depth, const char *host, int *mode) {
    int first = 1;
    int seen = 0;
    for (;;) {
        char *key = NULL;
        size_t key_len = 0;
        int r = next_object_key(c, &first, &key, &key_len);
        int bad = 0;
        if (r != 0) {
            return r < 0 ? -1 : 0;
        }
        if (key_eq(key, key_len, host)) {
            char *v;
            size_t n;
            bad = seen || string_or_skip(c, depth + 1, &v, &n) != 0;
            seen = 1;
            if (!bad && v != NULL) {
                if (value_is(v, n, "block")) {
                    *mode = RV_GUARD_ENFORCE;
                } else if (value_is(v, n, "observe") || value_is(v, n, "off")) {
                    *mode = RV_GUARD_OBSERVE;
                }
            }
            if (!bad) {
                free(v);
            }
        } else {
            bad = skip_value(c, depth + 1) != 0;
        }
        free(key);
        if (bad) {
            return -1;
        }
    }
}

static int read_guard_object(struct Cur *c, int depth, const char *host, int *host_mode, int *nested) {
    int first = 1;
    int seen_mode = 0;
    int seen_hosts = 0;
    for (;;) {
        char *key = NULL;
        size_t key_len = 0;
        int r = next_object_key(c, &first, &key, &key_len);
        int bad = 0;
        if (r != 0) {
            return r < 0 ? -1 : 0;
        }
        if (key_eq(key, key_len, "mode")) {
            bad = seen_mode || read_mode_value(c, depth + 1, nested) != 0;
            seen_mode = 1;
        } else if (key_eq(key, key_len, "hosts")) {
            bad = seen_hosts;
            seen_hosts = 1;
            if (!bad) {
                bad = peek(c) == '{' ? read_guard_hosts(c, depth + 1, host, host_mode) != 0
                                     : skip_value(c, depth + 1) != 0;
            }
        } else {
            bad = skip_value(c, depth + 1) != 0;
        }
        free(key);
        if (bad) {
            return -1;
        }
    }
}

int rv_guard_config_observes(const char *json, size_t n, const char *host) {
    struct Cur c;
    int first = 1;
    int seen_guard = 0;
    int seen_flat = 0;
    int host_mode = RV_GUARD_UNSET;
    int nested = RV_GUARD_UNSET;
    int flat = RV_GUARD_UNSET;
    if (host == NULL || !rv_json_strict_object(json, n)) {
        return 0;
    }
    c.p = json;
    c.end = json + n;
    c.err = 0;
    for (;;) {
        char *key = NULL;
        size_t key_len = 0;
        int r = next_object_key(&c, &first, &key, &key_len);
        int bad = 0;
        if (r < 0) {
            return 0;
        }
        if (r == 1) {
            break;
        }
        if (key_eq(key, key_len, "guard")) {
            bad = seen_guard;
            seen_guard = 1;
            if (!bad) {
                bad = peek(&c) == '{' ? read_guard_object(&c, 1, host, &host_mode, &nested) != 0
                                      : skip_value(&c, 1) != 0;
            }
        } else if (key_eq(key, key_len, "guard.mode")) {
            bad = seen_flat || read_mode_value(&c, 1, &flat) != 0;
            seen_flat = 1;
        } else {
            bad = skip_value(&c, 1) != 0;
        }
        free(key);
        if (bad) {
            return 0;
        }
    }
    skip_ws(&c);
    if (c.p != c.end) {
        return 0;
    }
    if (host_mode != RV_GUARD_UNSET) {
        return host_mode == RV_GUARD_OBSERVE;
    }
    if (nested != RV_GUARD_UNSET) {
        return nested == RV_GUARD_OBSERVE;
    }
    return flat == RV_GUARD_OBSERVE;
}

/* Whether `json` is an object with a top-level `key` whose value is a
 * string (any occurrence). Unreadable input is 0. */
int rv_json_has_top_level_string(const char *json, size_t n, const char *key) {
    struct Cur c;
    int first = 1;
    int found = 0;
    if (json == NULL || key == NULL) {
        return 0;
    }
    c.p = json;
    c.end = json + n;
    c.err = 0;
    for (;;) {
        char *name = NULL;
        size_t name_len = 0;
        int r = next_object_key(&c, &first, &name, &name_len);
        int bad;
        if (r < 0) {
            return 0;
        }
        if (r == 1) {
            return found;
        }
        skip_ws(&c);
        if (key_eq(name, name_len, key) && peek(&c) == '"') {
            found = 1;
        }
        bad = skip_value(&c, 1) != 0;
        free(name);
        if (bad) {
            return 0;
        }
    }
}

/* guard.observe inside the guard object: exactly the string "all" sets
 * *all. A repeated key or a non-ASCII string is an error. */
static int read_guard_observe(struct Cur *c, int depth, int *all) {
    int first = 1;
    int seen = 0;
    for (;;) {
        char *key = NULL;
        size_t key_len = 0;
        int r = next_object_key(c, &first, &key, &key_len);
        int bad = 0;
        if (r != 0) {
            return r < 0 ? -1 : 0;
        }
        if (key_eq(key, key_len, "observe")) {
            char *v = NULL;
            size_t n = 0;
            bad = seen || string_or_skip(c, depth + 1, &v, &n) != 0;
            seen = 1;
            if (!bad) {
                *all = v != NULL && n == 3 && memcmp(v, "all", 3) == 0;
                free(v);
            }
        } else {
            bad = skip_value(c, depth + 1) != 0;
        }
        free(key);
        if (bad) {
            return -1;
        }
    }
}

/*
 * Strict JSON for the observe-all switch. The C hook must never read the
 * switch as on where rv's Swift readers (GuardConfig(validatingJSON:):
 * JSONDuplicateKeys + JSONDecoder) read the file as unreadable, or the hook
 * would overrule every stop while `rv observe` says rv is guarding. So this
 * is at least as strict as they are: RFC 8259 grammar only, valid UTF-8 (no
 * overlong forms, no surrogates), no raw control characters, every escape
 * well formed and no lone surrogate escape, numbers without leading zeros,
 * nesting at most RV_JSON_MAX_DEPTH, no byte order mark, and no key repeated
 * in any object (compared after unescaping). A key that is not ASCII fails:
 * Swift takes two spellings of one text for the same key, and this can't.
 */
struct StrictKey {
    char *bytes;
    size_t len;
};

static int strict_value(struct Cur *c, int depth);

static int strict_hex(const char *p, const char *end, unsigned *out) {
    unsigned v = 0;
    int i;
    if (end - p < 4) {
        return -1;
    }
    for (i = 0; i < 4; i++) {
        char ch = p[i];
        v <<= 4;
        if (ch >= '0' && ch <= '9') {
            v |= (unsigned)(ch - '0');
        } else if (ch >= 'a' && ch <= 'f') {
            v |= (unsigned)(ch - 'a' + 10);
        } else if (ch >= 'A' && ch <= 'F') {
            v |= (unsigned)(ch - 'A' + 10);
        } else {
            return -1;
        }
    }
    *out = v;
    return 0;
}

/* Appends code point cp as UTF-8 to buf (capacity >= len + 4). */
static size_t strict_put_utf8(unsigned char *buf, size_t len, unsigned cp) {
    if (cp < 0x80) {
        buf[len++] = (unsigned char)cp;
    } else if (cp < 0x800) {
        buf[len++] = (unsigned char)(0xC0 | (cp >> 6));
        buf[len++] = (unsigned char)(0x80 | (cp & 0x3F));
    } else if (cp < 0x10000) {
        buf[len++] = (unsigned char)(0xE0 | (cp >> 12));
        buf[len++] = (unsigned char)(0x80 | ((cp >> 6) & 0x3F));
        buf[len++] = (unsigned char)(0x80 | (cp & 0x3F));
    } else {
        buf[len++] = (unsigned char)(0xF0 | (cp >> 18));
        buf[len++] = (unsigned char)(0x80 | ((cp >> 12) & 0x3F));
        buf[len++] = (unsigned char)(0x80 | ((cp >> 6) & 0x3F));
        buf[len++] = (unsigned char)(0x80 | (cp & 0x3F));
    }
    return len;
}

/* One UTF-8 scalar at p: its length, or 0 when it is not well formed. */
static size_t strict_utf8(const unsigned char *p, const unsigned char *end, unsigned *cp) {
    unsigned b = p[0];
    size_t n;
    size_t i;
    unsigned v;
    if (b < 0x80) {
        *cp = b;
        return 1;
    } else if (b >= 0xC2 && b <= 0xDF) {
        n = 2;
        v = b & 0x1F;
    } else if (b >= 0xE0 && b <= 0xEF) {
        n = 3;
        v = b & 0x0F;
    } else if (b >= 0xF0 && b <= 0xF4) {
        n = 4;
        v = b & 0x07;
    } else {
        return 0;
    }
    if ((size_t)(end - p) < n) {
        return 0;
    }
    for (i = 1; i < n; i++) {
        if ((p[i] & 0xC0) != 0x80) {
            return 0;
        }
        v = (v << 6) | (p[i] & 0x3F);
    }
    if ((n == 3 && v < 0x800) || (n == 4 && (v < 0x10000 || v > 0x10FFFF)) ||
        (v >= 0xD800 && v <= 0xDFFF)) {
        return 0;
    }
    *cp = v;
    return n;
}

/* A string token at c->p. When key is not NULL, its unescaped UTF-8 is
 * returned there (caller frees). */
static int strict_string(struct Cur *c, struct StrictKey *key) {
    const unsigned char *p;
    const unsigned char *end = (const unsigned char *)c->end;
    unsigned char *buf = NULL;
    size_t len = 0;
    if (eat(c, '"') != 0) {
        return -1;
    }
    p = (const unsigned char *)c->p;
    if (key != NULL) {
        buf = malloc((size_t)(end - p) + 4);
        if (buf == NULL) {
            return -1;
        }
    }
    while (p < end && *p != '"') {
        unsigned cp = 0;
        if (*p < 0x20) {
            goto fail;
        }
        if (*p == '\\') {
            if (end - p < 2) {
                goto fail;
            }
            switch (p[1]) {
            case '"': cp = '"'; break;
            case '\\': cp = '\\'; break;
            case '/': cp = '/'; break;
            case 'b': cp = 0x08; break;
            case 'f': cp = 0x0C; break;
            case 'n': cp = 0x0A; break;
            case 'r': cp = 0x0D; break;
            case 't': cp = 0x09; break;
            case 'u': {
                unsigned lo = 0;
                if (strict_hex((const char *)p + 2, (const char *)end, &cp) != 0) {
                    goto fail;
                }
                if (cp >= 0xDC00 && cp <= 0xDFFF) {
                    goto fail;
                }
                if (cp >= 0xD800 && cp <= 0xDBFF) {
                    if (end - p < 12 || p[6] != '\\' || p[7] != 'u' ||
                        strict_hex((const char *)p + 8, (const char *)end, &lo) != 0 ||
                        lo < 0xDC00 || lo > 0xDFFF) {
                        goto fail;
                    }
                    cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                    p += 6;
                }
                p += 4;
                break;
            }
            default:
                goto fail;
            }
            p += 2;
        } else {
            size_t n = strict_utf8(p, end, &cp);
            if (n == 0) {
                goto fail;
            }
            p += n;
        }
        if (buf != NULL) {
            if (cp > 0x7F) {
                goto fail;
            }
            len = strict_put_utf8(buf, len, cp);
        }
    }
    if (p >= end) {
        goto fail;
    }
    c->p = (const char *)p + 1;
    if (key != NULL) {
        key->bytes = (char *)buf;
        key->len = len;
    }
    return 0;
fail:
    free(buf);
    c->err = 1;
    return -1;
}

/* Digits from *p: how many, or -1 past max (the cursor stops there). */
static int strict_digits(const char **p, const char *end, int max) {
    int n = 0;
    while (*p < end && **p >= '0' && **p <= '9') {
        if (++n > max) {
            return -1;
        }
        *p += 1;
    }
    return n;
}

/* A number, kept small enough that every Swift reader can hold it as a
 * Double (JSONDecoder refuses 1e400): at most 18 digits before and after
 * the point and a two-digit exponent. No rv config needs more. */
static int strict_number(struct Cur *c) {
    const char *p = c->p;
    if (p < c->end && *p == '-') {
        p++;
    }
    if (p >= c->end) {
        goto fail;
    }
    if (*p == '0') {
        p++;
    } else if (*p < '1' || *p > '9' || strict_digits(&p, c->end, 18) < 1) {
        goto fail;
    }
    if (p < c->end && *p == '.') {
        p++;
        if (strict_digits(&p, c->end, 18) < 1) {
            goto fail;
        }
    }
    if (p < c->end && (*p == 'e' || *p == 'E')) {
        p++;
        if (p < c->end && (*p == '+' || *p == '-')) {
            p++;
        }
        if (strict_digits(&p, c->end, 2) < 1) {
            goto fail;
        }
    }
    c->p = p;
    return 0;
fail:
    c->err = 1;
    return -1;
}

static int strict_object(struct Cur *c, int depth) {
    struct StrictKey *keys = NULL;
    size_t count = 0;
    size_t cap = 0;
    int ok = -1;
    size_t i;
    if (eat(c, '{') != 0) {
        return -1;
    }
    if (peek(c) == '}') {
        c->p += 1;
        return 0;
    }
    for (;;) {
        struct StrictKey key = {NULL, 0};
        if (peek(c) != '"' || strict_string(c, &key) != 0) {
            goto done;
        }
        for (i = 0; i < count; i++) {
            if (keys[i].len == key.len && memcmp(keys[i].bytes, key.bytes, key.len) == 0) {
                free(key.bytes);
                goto done;
            }
        }
        if (count == cap) {
            size_t next = cap == 0 ? 8 : cap * 2;
            struct StrictKey *grown = realloc(keys, next * sizeof(*keys));
            if (grown == NULL) {
                free(key.bytes);
                goto done;
            }
            keys = grown;
            cap = next;
        }
        keys[count++] = key;
        if (eat(c, ':') != 0 || strict_value(c, depth + 1) != 0) {
            goto done;
        }
        if (peek(c) == ',') {
            c->p += 1;
            continue;
        }
        if (eat(c, '}') != 0) {
            goto done;
        }
        ok = 0;
        break;
    }
done:
    for (i = 0; i < count; i++) {
        free(keys[i].bytes);
    }
    free(keys);
    if (ok != 0) {
        c->err = 1;
    }
    return ok;
}

static int strict_array(struct Cur *c, int depth) {
    if (eat(c, '[') != 0) {
        return -1;
    }
    if (peek(c) == ']') {
        c->p += 1;
        return 0;
    }
    for (;;) {
        if (strict_value(c, depth + 1) != 0) {
            return -1;
        }
        if (peek(c) == ',') {
            c->p += 1;
            continue;
        }
        return eat(c, ']');
    }
}

static int strict_value(struct Cur *c, int depth) {
    int ch;
    if (depth > RV_JSON_MAX_DEPTH) {
        c->err = 1;
        return -1;
    }
    ch = peek(c);
    switch (ch) {
    case '{': return strict_object(c, depth);
    case '[': return strict_array(c, depth);
    case '"': return strict_string(c, NULL);
    case 't': return skip_literal(c, "true", 4);
    case 'f': return skip_literal(c, "false", 5);
    case 'n': return skip_literal(c, "null", 4);
    default:
        if (ch == '-' || (ch >= '0' && ch <= '9')) {
            return strict_number(c);
        }
        c->err = 1;
        return -1;
    }
}

int rv_json_strict_object(const char *json, size_t n) {
    struct Cur c;
    if (json == NULL) {
        return 0;
    }
    c.p = json;
    c.end = json + n;
    c.err = 0;
    if (peek(&c) != '{' || strict_value(&c, 1) != 0) {
        return 0;
    }
    skip_ws(&c);
    return c.p == c.end && !c.err;
}

int rv_guard_config_observes_all(const char *json, size_t n) {
    struct Cur c;
    int first = 1;
    int seen_guard = 0;
    int all = 0;
    if (!rv_json_strict_object(json, n)) {
        return 0;
    }
    c.p = json;
    c.end = json + n;
    c.err = 0;
    for (;;) {
        char *key = NULL;
        size_t key_len = 0;
        int r = next_object_key(&c, &first, &key, &key_len);
        int bad = 0;
        if (r < 0) {
            return 0;
        }
        if (r == 1) {
            break;
        }
        if (key_eq(key, key_len, "guard")) {
            bad = seen_guard;
            seen_guard = 1;
            if (!bad) {
                bad = peek(&c) == '{' ? read_guard_observe(&c, 1, &all) != 0
                                      : skip_value(&c, 1) != 0;
            }
        } else {
            bad = skip_value(&c, 1) != 0;
        }
        free(key);
        if (bad) {
            return 0;
        }
    }
    skip_ws(&c);
    if (c.p != c.end || c.err) {
        return 0;
    }
    return all;
}
