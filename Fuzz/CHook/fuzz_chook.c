/* libFuzzer harness for the C hook's parsers: the bytes rvd sends back, the
 * config.json the daemon-down fallback reads, JSON string escaping, and the
 * passwd name the stop text quotes. The first byte picks the target; the
 * rest is its input. Traps on a crash (ASan/UBSan) or a broken invariant.
 *
 * Build: Fuzz/CHook/build.sh  (clang -fsanitize=fuzzer,address,undefined)
 */
#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "hook_fallback.h"
#include "json_escape.h"
#include "json_reply.h"

#define CHECK(cond) do { if (!(cond)) __builtin_trap(); } while (0)

static void fuzz_reply(const uint8_t *data, size_t n) {
    struct RvHookReply reply;
    memset(&reply, 0, sizeof reply);
    if (rv_parse_hook_reply((const char *)data, n, &reply) == RV_HOOK_REPLY_OK) {
        /* Fixed-size fields stay NUL-terminated inside their arrays. */
        if (reply.has_id) CHECK(memchr(reply.id, 0, sizeof reply.id) != NULL);
        if (reply.has_service_semver)
            CHECK(memchr(reply.service_semver, 0, sizeof reply.service_semver) != NULL);
        CHECK(reply.stdout_len == 0 || reply.stdout_bytes != NULL);
        rv_hook_reply_free(&reply);
    }
}

static void fuzz_escape(const uint8_t *data, size_t n) {
    size_t want = rv_json_escaped_len(data, n);
    int valid = rv_utf8_is_valid(data, n);
    CHECK((want == SIZE_MAX) == !valid);
    if (!valid) return;
    char *buf = malloc(want + 1);
    CHECK(buf != NULL);
    size_t got = 0;
    CHECK(rv_json_escape(data, n, buf, want + 1, &got) == 0);
    CHECK(got == want);
    /* Escaped text holds no raw control byte, bare quote or lone backslash. */
    for (size_t i = 0; i < got; i++) {
        CHECK((unsigned char)buf[i] >= 0x20 && buf[i] != '"');
        if (buf[i] == '\\') CHECK(++i < got && (unsigned char)buf[i] >= 0x20);
    }
    /* A destination one byte short is refused, never truncated. */
    if (want > 0) {
        size_t short_len = 0;
        CHECK(rv_json_escape(data, n, buf, want, &short_len) == -1);
        CHECK(rv_json_escape(data, n, buf, want + 1, &got) == 0);
    }
    /* Round trip: unescape(escape(x)) == x. */
    char *back = NULL;
    size_t back_len = 0;
    CHECK(rv_json_unescape(buf, got, &back, &back_len) == 0);
    CHECK(back_len == n);
    CHECK(n == 0 || memcmp(back, data, n) == 0);
    free(back);
    free(buf);
}

static void fuzz_unescape(const uint8_t *data, size_t n) {
    char *out = NULL;
    size_t out_len = 0;
    if (rv_json_unescape((const char *)data, n, &out, &out_len) == 0) {
        CHECK(out != NULL);
        CHECK(out[out_len] == '\0');
        free(out);
    }
}

static void fuzz_guard_config(const uint8_t *data, size_t n) {
    static const char *hosts[] = { "claude", "codex", "grok", "pi", "opencode", "" };
    for (size_t i = 0; i < sizeof hosts / sizeof hosts[0]; i++) {
        int r = rv_guard_config_observes((const char *)data, n, hosts[i]);
        CHECK(r == 0 || r == 1);
    }
    CHECK(rv_guard_config_observes((const char *)data, n, NULL) == 0);
}

static void fuzz_owner_name(const uint8_t *data, size_t n) {
    char *gecos = malloc(n + 1);
    CHECK(gecos != NULL);
    memcpy(gecos, data, n);
    gecos[n] = '\0';
    char name[64];
    memset(name, 'x', sizeof name);
    if (rv_owner_first_name(gecos, name, sizeof name) == 0) {
        size_t len = strnlen(name, sizeof name);
        CHECK(len >= 1 && len <= 32);
        CHECK(memchr(name, ',', len) == NULL && memchr(name, ' ', len) == NULL);
        char text[RV_HOOK_STOP_TEXT_MAX * 2];
        CHECK(rv_hook_stop_text(RV_HOOK_FAIL_UNREACHABLE, name, text, sizeof text) == 0);
    } else {
        CHECK(name[0] == '\0');
    }
    free(gecos);
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if (size == 0) return 0;
    const uint8_t *rest = data + 1;
    size_t n = size - 1;
    switch (data[0] % 5) {
    case 0: fuzz_reply(rest, n); break;
    case 1: fuzz_escape(rest, n); break;
    case 2: fuzz_unescape(rest, n); break;
    case 3: fuzz_guard_config(rest, n); break;
    default: fuzz_owner_name(rest, n); break;
    }
    return 0;
}
