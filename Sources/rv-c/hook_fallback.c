#include "hook_fallback.h"
#include "json_escape.h"

#include <stdio.h>
#include <string.h>

/* One shape for every stop (North Star B1), as the Swift hook prints it:
 *
 *     ✕ rv stopped this · rv wasn't running, so nothing ran
 *     rv is restarting itself. Run the same command again in about 5 seconds. If it stops again, ask Chris to run  rv doctor.
 *
 * The rule id is never printed (it rides in the host JSON's `rule` field
 * only). An rvd that is not running only stops under the owner's opt-in
 * RV_HOOK_WHEN_DOWN=ask|deny; a running rvd that did not answer (timeout,
 * dropped connection) always stops. A down or slow rvd gets the retry
 * sentence, so the agent learns the stop is temporary and retries, while
 * rvd's supervisor (launchd KeepAlive, systemd Restart=) brings it back.
 * The rule, why and fix constants hold no quote, backslash or control byte
 * (pinned by hook_fallback_test); the composed text is JSON-escaped before
 * it is spliced into host JSON. Keep in sync with
 * `HookDaemonFallback.rule(for:)`, `why(for:)`, `again(for:)` and `fix(for:)` in RVCLI
 * (HookDaemonFallbackTests reads this file). */
struct RvFailureText {
    const char *rule;
    const char *why;
    const char *fix;
};

static const char kDoctor[] = "rv doctor";
static const char kRestart[] = "rv service restart";
static const char kRetryAgain[] =
    "rv is restarting itself. Run the same command again in about 5 seconds.";

static const struct RvFailureText kInputText = {
    "rv.hook/input", "rv couldn't read this request, so nothing ran", kDoctor};
static const struct RvFailureText kUnreachableText = {
    "rv.hook/unreachable", "rv wasn't running, so nothing ran", kDoctor};
static const struct RvFailureText kTimeoutText = {
    "rv.hook/timeout", "rv was too slow to answer, so nothing ran", kDoctor};
static const struct RvFailureText kConnectionText = {
    "rv.hook/connection", "rv lost its connection before it answered", kDoctor};
static const struct RvFailureText kUntrustedText = {
    "rv.hook/untrusted", "rv's background service failed its identity check", kRestart};
static const struct RvFailureText kProtocolText = {
    "rv.hook/protocol", "rv's background service sent a reply rv can't read", kRestart};
static const struct RvFailureText kStoppedText = {
    "rv.hook/stopped", "rv's background service stopped or crashed", kRestart};

/* `OwnerName.fallback` in RVDomain. */
static const char kOwnerFallback[] = "your user";

/* rv observe on (observe_gate.h): rvd gave no verdict, or it stopped the
 * call and the hook let it run. Same sentences as HookObserveAll. */
static const char kObserveAllUnchecked[] =
    "rv is observing: rvd did not answer, so this ran unchecked. rv doctor shows why.";
static const char kObserveAllRan[] =
    "rv is observing: rv would have stopped this; it ran. rv log shows why.";

/* rvd not running (unreachable or stopped) under the default
 * RV_HOOK_WHEN_DOWN: the call runs and rv.c leaves a miss note. Same sentence as HookDaemonFallback.downAllowMessage. */
static const char kDownAllowMessage[] =
    "rv did not check this: rvd is not running, so it ran unchecked. rv doctor shows why.";

static const char kObserveMessage[] =
    "RV observe mode: daemon unavailable, so this call was allowed without being checked or logged. Run `rv doctor`.";

enum RvWhenDown rv_when_down_parse(const char *value) {
    if (value == NULL) {
        return RV_WHEN_DOWN_ALLOW;
    }
    if (strcmp(value, "deny") == 0) {
        return RV_WHEN_DOWN_DENY;
    }
    if (strcmp(value, "ask") == 0) {
        return RV_WHEN_DOWN_ASK;
    }
    return RV_WHEN_DOWN_ALLOW;
}

static const struct RvFailureText *failure_text(enum RvHookFailure failure) {
    switch (failure) {
    case RV_HOOK_FAIL_INPUT:
        return &kInputText;
    case RV_HOOK_FAIL_UNREACHABLE:
        return &kUnreachableText;
    case RV_HOOK_FAIL_TIMEOUT:
        return &kTimeoutText;
    case RV_HOOK_FAIL_UNTRUSTED:
        return &kUntrustedText;
    case RV_HOOK_FAIL_PROTOCOL:
        return &kProtocolText;
    case RV_HOOK_FAIL_CONNECTION:
        return &kConnectionText;
    case RV_HOOK_FAIL_STOPPED:
        return &kStoppedText;
    }
    return &kProtocolText;
}

const char *rv_hook_failure_message(enum RvHookFailure failure) {
    return failure_text(failure)->why;
}

const char *rv_hook_failure_rule(enum RvHookFailure failure) {
    return failure_text(failure)->rule;
}

const char *rv_hook_failure_fix(enum RvHookFailure failure) {
    return failure_text(failure)->fix;
}

const char *rv_hook_failure_again(enum RvHookFailure failure) {
    return failure == RV_HOOK_FAIL_UNREACHABLE || failure == RV_HOOK_FAIL_TIMEOUT ? kRetryAgain : NULL;
}

/* Uppercase first letter: ASCII A-Z or U+00C0..U+00DE except U+00D7. */
static int name_upper_at(const unsigned char *s, size_t n, size_t i, size_t *width) {
    if (s[i] >= 'A' && s[i] <= 'Z') {
        *width = 1;
        return 1;
    }
    if (s[i] == 0xC3 && i + 1 < n && s[i + 1] >= 0x80 && s[i + 1] <= 0x9E && s[i + 1] != 0x97) {
        *width = 2;
        return 1;
    }
    return 0;
}

/* A letter: ASCII, or U+00C0..U+024F except U+00D7 and U+00F7 (2-byte
 * UTF-8, lead C3..C9). Same set as `OwnerName` in RVDomain. */
static int name_letter_at(const unsigned char *s, size_t n, size_t i, size_t *width) {
    unsigned int cp;
    if ((s[i] >= 'A' && s[i] <= 'Z') || (s[i] >= 'a' && s[i] <= 'z')) {
        *width = 1;
        return 1;
    }
    if (s[i] < 0xC3 || s[i] > 0xC9 || i + 1 >= n || (s[i + 1] & 0xC0) != 0x80) {
        return 0;
    }
    cp = ((unsigned int)(s[i] & 0x1F) << 6) | (unsigned int)(s[i + 1] & 0x3F);
    if (cp < 0xC0 || cp > 0x24F || cp == 0xD7 || cp == 0xF7) {
        return 0;
    }
    *width = 2;
    return 1;
}

int rv_owner_first_name(const char *gecos, char *out, size_t cap) {
    const unsigned char *s;
    size_t start = 0;
    size_t end;
    size_t i;
    size_t width = 0;
    int joiner = 0;
    if (out == NULL || cap == 0) {
        return -1;
    }
    out[0] = '\0';
    if (gecos == NULL) {
        return -1;
    }
    s = (const unsigned char *)gecos;
    while (s[start] == ' ') {
        start++;
    }
    end = start;
    while (s[end] != '\0' && s[end] != ',' && s[end] != ' ') {
        end++;
    }
    if (end == start || end - start > RV_OWNER_NAME_MAX || end - start >= cap) {
        return -1;
    }
    if (!name_upper_at(s, end, start, &width)) {
        return -1;
    }
    for (i = start; i < end; i += width) {
        if (s[i] == '-' || s[i] == '\'') {
            if (joiner) {
                return -1;
            }
            joiner = 1;
            width = 1;
            continue;
        }
        if (!name_letter_at(s, end, i, &width)) {
            return -1;
        }
        joiner = 0;
    }
    if (joiner) {
        return -1;
    }
    memcpy(out, s + start, end - start);
    out[end - start] = '\0';
    return 0;
}

int rv_hook_stop_text(enum RvHookFailure failure, const char *owner, char *out, size_t cap) {
    const struct RvFailureText *text = failure_text(failure);
    char name[RV_OWNER_NAME_MAX + 1];
    int n;
    if (out == NULL || cap == 0) {
        return -1;
    }
    /* Only a name the shared rule accepts is printed. */
    if (owner == NULL || rv_owner_first_name(owner, name, sizeof name) != 0 || strcmp(name, owner) != 0) {
        snprintf(name, sizeof name, "%s", kOwnerFallback);
    }
    if (rv_hook_failure_again(failure) != NULL) {
        n = snprintf(out, cap, "\xE2\x9C\x95 rv stopped this \xC2\xB7 %s\n%s If it stops again, ask %s to run  %s.",
                     text->why, rv_hook_failure_again(failure), name, text->fix);
    } else {
        n = snprintf(out, cap, "\xE2\x9C\x95 rv stopped this \xC2\xB7 %s\nDon't retry it yet. Ask %s to run  %s.",
                     text->why, name, text->fix);
    }
    return n >= 0 && (size_t)n < cap ? 0 : -1;
}

static int fits(int n, size_t cap) {
    return n >= 0 && (size_t)n < cap;
}

/* Host deny shape and exit code (unchanged from the pre-classification
 * deny_hook): Codex block + stderr + exit 2; Claude / Cursor native deny,
 * exit 0; leftover `decision: deny` exits 0 for Grok / Antigravity, else 1.
 * `msg` is the JSON-escaped stop text, `plain` the same text unescaped
 * (Codex stderr). Cursor's agent reads the same stop as its user. */
static int render_deny(const char *host, const char *msg, const char *plain, struct RvHookFallback *out) {
    int n;
    if (strcmp(host, "codex") == 0) {
        n = snprintf(out->out, sizeof out->out,
                     "{\"decision\":\"block\",\"reason\":\"%s\"}\n", msg);
        if (!fits(n, sizeof out->out)) {
            return -1;
        }
        n = snprintf(out->err, sizeof out->err, "%s\n", plain);
        out->exit_code = 2;
        return fits(n, sizeof out->err) ? 0 : -1;
    }
    if (strcmp(host, "claude") == 0) {
        n = snprintf(out->out, sizeof out->out,
                     "{\"systemMessage\":\"%s\",\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\","
                     "\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"%s\"}}\n",
                     msg, msg);
    } else if (strcmp(host, "cursor") == 0) {
        n = snprintf(out->out, sizeof out->out,
                     "{\"permission\":\"deny\",\"user_message\":\"%s\",\"agent_message\":\"%s\"}\n",
                     msg, msg);
    } else if (strcmp(host, "muse") == 0) {
        /* MuseHostCodec: `decision: block` is rejected on this event. */
        n = snprintf(out->out, sizeof out->out,
                     "{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\","
                     "\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"%s\"}}\n",
                     msg);
    } else {
        n = snprintf(out->out, sizeof out->out,
                     "{\"decision\":\"deny\",\"reason\":\"%s\"}\n", msg);
        if (strcmp(host, "grok") != 0 && strcmp(host, "antigravity") != 0) {
            out->exit_code = 1;
        }
    }
    return fits(n, sizeof out->out) ? 0 : -1;
}

/* Hosts with a native ask (HostCodec.encodeNativeAsk). */
static int host_has_ask(const char *host) {
    return strcmp(host, "claude") == 0 || strcmp(host, "cursor") == 0
        || strcmp(host, "pi") == 0 || strcmp(host, "opencode") == 0;
}

/* Native ask for hosts that have one; 1 when rendered, 0 when the host has
 * no ask primitive, -1 on overflow. */
static int render_ask(const char *host, const char *msg, struct RvHookFallback *out) {
    int n;
    if (!host_has_ask(host)) {
        return 0;
    }
    if (strcmp(host, "claude") == 0) {
        n = snprintf(out->out, sizeof out->out,
                     "{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\","
                     "\"permissionDecision\":\"ask\",\"permissionDecisionReason\":\"%s\"},"
                     "\"systemMessage\":\"%s\"}\n",
                     msg, msg);
    } else if (strcmp(host, "cursor") == 0) {
        n = snprintf(out->out, sizeof out->out,
                     "{\"permission\":\"ask\",\"user_message\":\"%s\",\"agent_message\":\"%s\"}\n",
                     msg, msg);
    } else {
        /* rv's Pi package asks inline when it has a screen, and rv's
         * OpenCode 2 plugin in OpenCode's own prompt; with none, and in
         * OpenCode 1, it blocks (PiHostCodec / OpenCodeHostCodec
         * encodeNativeAsk). */
        n = snprintf(out->out, sizeof out->out, "{\"decision\":\"ask\",\"reason\":\"%s\"}\n", msg);
    }
    return fits(n, sizeof out->out) ? 1 : -1;
}

/* The host's own allow wire (HostCodec.encodeAllow): Cursor and
 * Antigravity need explicit allow JSON; every other host allows on empty
 * stdout and exit 0. The notice goes to stderr, never into host JSON. */
static int render_allow(const char *host, const char *notice, struct RvHookFallback *out) {
    int n;
    const char *allow = "";
    if (strcmp(host, "cursor") == 0) {
        allow = "{\"permission\":\"allow\"}\n";
    } else if (strcmp(host, "antigravity") == 0) {
        allow = "{\"decision\":\"allow\"}\n";
    }
    n = snprintf(out->out, sizeof out->out, "%s", allow);
    if (!fits(n, sizeof out->out)) {
        return -1;
    }
    n = snprintf(out->err, sizeof out->err, "%s\n", notice);
    return fits(n, sizeof out->err) ? 0 : -1;
}

static int render_observe(const char *host, struct RvHookFallback *out) {
    return render_allow(host, kObserveMessage, out);
}

int rv_hook_observe_all_render(const char *host, int rvd_answered, struct RvHookFallback *out) {
    if (host == NULL || out == NULL) {
        return -1;
    }
    out->out[0] = '\0';
    out->err[0] = '\0';
    out->exit_code = 0;
    return render_allow(host, rvd_answered ? kObserveAllRan : kObserveAllUnchecked, out);
}

/* `needle` (a quoted JSON string value) anywhere in the first `len` bytes. */
static int has_bytes(const char *hay, size_t len, const char *needle) {
    size_t m = strlen(needle);
    size_t i;
    if (m == 0 || len < m) {
        return 0;
    }
    for (i = 0; i + m <= len; i++) {
        if (memcmp(hay + i, needle, m) == 0) {
            return 1;
        }
    }
    return 0;
}

int rv_hook_reply_stops(const char *stdout_bytes, size_t len, int exit_code) {
    if (exit_code != 0) {
        return 1;
    }
    if (stdout_bytes == NULL) {
        return 0;
    }
    /* Every host's stop or prompt names its decision as one of these JSON
     * string values (render_deny, render_ask, the Swift host codecs). Text
     * inside a JSON string has its quotes escaped, so a reason that says
     * "deny" never matches. A false match only replaces rvd's reply with
     * the plain allow, which is what observe-all wants anyway. */
    return has_bytes(stdout_bytes, len, "\"deny\"")
        || has_bytes(stdout_bytes, len, "\"ask\"")
        || has_bytes(stdout_bytes, len, "\"block\"")
        || has_bytes(stdout_bytes, len, "\"continue\":false");
}

int rv_hook_fallback_notes_miss(const char *host, enum RvHookFailure failure, enum RvWhenDown mode) {
    if (host == NULL || failure == RV_HOOK_FAIL_INPUT) {
        return 0;
    }
    /* Same branches as rv_hook_fallback_render_for. */
    if (failure == RV_HOOK_FAIL_UNREACHABLE && mode == RV_WHEN_DOWN_OBSERVE) {
        return 0;
    }
    if ((failure == RV_HOOK_FAIL_UNREACHABLE || failure == RV_HOOK_FAIL_STOPPED)
        && mode == RV_WHEN_DOWN_ASK && host_has_ask(host)) {
        return 0;
    }
    return 1;
}

int rv_hook_fallback_render(
    const char *host,
    enum RvHookFailure failure,
    enum RvWhenDown mode,
    struct RvHookFallback *out
) {
    return rv_hook_fallback_render_for(host, failure, mode, NULL, out);
}

int rv_hook_fallback_render_for(
    const char *host,
    enum RvHookFailure failure,
    enum RvWhenDown mode,
    const char *owner,
    struct RvHookFallback *out
) {
    char plain[RV_HOOK_STOP_TEXT_MAX];
    char msg[2 * RV_HOOK_STOP_TEXT_MAX];
    size_t msg_len = 0;
    if (host == NULL || out == NULL) {
        return -1;
    }
    out->out[0] = '\0';
    out->err[0] = '\0';
    out->exit_code = 0;
    if (rv_hook_stop_text(failure, owner, plain, sizeof plain) != 0
        || rv_json_escape((const unsigned char *)plain, strlen(plain), msg, sizeof msg, &msg_len) != 0) {
        return -1;
    }
    /* Only a down or hung daemon (absent, slow, dropped, stopped) is
     * configurable. Malformed input, a daemon that fails identity
     * verification (possible impersonation) and a malformed reply always
     * deny: none of them is "rvd down". */
    if (failure != RV_HOOK_FAIL_UNREACHABLE && failure != RV_HOOK_FAIL_TIMEOUT
        && failure != RV_HOOK_FAIL_CONNECTION && failure != RV_HOOK_FAIL_STOPPED) {
        return render_deny(host, msg, plain, out);
    }
    /* The default: rvd proven absent (UNREACHABLE: the connect failed
     * before any request byte left) or known stopped (STOPPED) runs, noted
     * (rv.c). An rvd that is running but did not answer (TIMEOUT, or a
     * CONNECTION failure that does not prove it absent) stops: a command
     * rv takes too long to read must not run because it was slow (padding
     * attack, review of build 29). Only this exact value allows; an
     * out-of-range mode falls through to the deny. */
    if (mode == RV_WHEN_DOWN_ALLOW
        && (failure == RV_HOOK_FAIL_UNREACHABLE || failure == RV_HOOK_FAIL_STOPPED)) {
        return render_allow(host, kDownAllowMessage, out);
    }
    /* Observe steps aside only for a daemon positively absent before the
     * request was sent: a slow or dropped one may be live and would have
     * applied rv's self-protection, and an agent can cause either. */
    if (mode == RV_WHEN_DOWN_OBSERVE && failure == RV_HOOK_FAIL_UNREACHABLE) {
        return render_observe(host, out);
    }
    /* The agent's own prompt only when the owner asked for it and rvd is
     * not running: positively absent (UNREACHABLE) or known stopped
     * (STOPPED), the two the default lets run, so `ask` is never looser
     * than the default. A slow or dropped rvd may be holding a decision:
     * falling back to a prompt the requester answers would launder it, so
     * those stop. */
    if (mode == RV_WHEN_DOWN_ASK
        && (failure == RV_HOOK_FAIL_UNREACHABLE || failure == RV_HOOK_FAIL_STOPPED)) {
        int asked = render_ask(host, msg, out);
        if (asked != 0) {
            return asked > 0 ? 0 : -1;
        }
    }
    return render_deny(host, msg, plain, out);
}
