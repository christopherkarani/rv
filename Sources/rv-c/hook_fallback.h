#ifndef RV_HOOK_FALLBACK_H
#define RV_HOOK_FALLBACK_H

#include <stddef.h>

/*
 * What the C hook prints when it cannot get a verdict from rvd. Pure:
 * no I/O, no environment reads; rv.c passes getenv(RV_HOOK_WHEN_DOWN_ENV)
 * through rv_when_down_parse and writes the rendered bytes itself.
 *
 * - INPUT (unreadable / oversized / NUL / invalid UTF-8 stdin, request
 *   build failure), UNTRUSTED (daemon identity verification failed or
 *   HelloAck refused) and PROTOCOL (malformed reply): always the host's
 *   deny shape and deny exit code. Impersonation must never soften.
 * - UNREACHABLE / TIMEOUT / CONNECTION / STOPPED (rvd down or hung: absent,
 *   slow, dropped, or stopped/crashed): RV_HOOK_WHEN_DOWN selects the
 *   rendering.
 *     unset (or any value but "ask" and "deny"): RV_WHEN_DOWN_ALLOW, the
 *       host's allow wire plus a stderr notice; rv.c leaves a miss note so
 *       rv can show how long it wasn't checking (SPEC build 29, "rvd down
 *       or hung"). This is the loosest rendering, so no value of the
 *       variable can loosen anything further.
 *     ask: opt-in, stricter. For UNREACHABLE only, Claude, Cursor, Pi and
 *       OpenCode get their native ask wire (exit 0) so the human decides in
 *       the host; every other class and hosts without an ask primitive get
 *       their deny shape. A slow, dropped or stopped rvd may be
 *       mid-decision, so it never falls back to a prompt the requester
 *       answers.
 *     deny: opt-in, strictest: the host's deny shape, and observe never
 *       steps aside.
 *   RV_WHEN_DOWN_OBSERVE (the host's allow wire, plus a stderr notice) is
 *   never parsed from the environment: rv.c selects it only under an
 *   explicit "ask" when the owner's config.json puts the host in observe
 *   mode (observe_gate.h). It applies to UNREACHABLE only, which rv.c
 *   reports solely for a connect that fails before any request byte is
 *   sent: on Linux ENOENT or ECONNREFUSED on the uid-derived socket
 *   (/run/user/<uid>), on Darwin an invalid (unregistered) discovery
 *   connection. TIMEOUT and CONNECTION under it render as ask.
 *   Even then rv.c steps aside only when the rvd state marker allows it
 *   (rvd_state.h); otherwise it reports STOPPED, which renders as ask/deny.
 *   Any other enum value (out of range) renders the deny shape: only the
 *   exact ALLOW or OBSERVE value allows.
 * Every case carries a distinct, actionable message. Mirrored by
 * `RVCLI/Service/HookDaemonFallback.swift`.
 */

#define RV_HOOK_WHEN_DOWN_ENV "RV_HOOK_WHEN_DOWN"

enum RvHookFailure {
    RV_HOOK_FAIL_INPUT = 1,
    RV_HOOK_FAIL_UNREACHABLE = 2,
    RV_HOOK_FAIL_TIMEOUT = 3,
    RV_HOOK_FAIL_UNTRUSTED = 4,
    RV_HOOK_FAIL_PROTOCOL = 5,
    RV_HOOK_FAIL_CONNECTION = 6,
    /* UNREACHABLE under owner observe mode with RV_HOOK_WHEN_DOWN=ask, but
     * the rvd state marker (rvd_state.h) says rvd ran and was stopped or
     * crashed without an announced restart: rendered per RV_HOOK_WHEN_DOWN
     * (allow by default, deny under ask or deny), never the observe
     * step-aside. */
    RV_HOOK_FAIL_STOPPED = 7
};

enum RvWhenDown {
    RV_WHEN_DOWN_ASK = 0,
    RV_WHEN_DOWN_DENY = 1,
    RV_WHEN_DOWN_OBSERVE = 2,
    /* RV_HOOK_WHEN_DOWN unset or unrecognized: rvd down or hung runs,
     * with a miss note. */
    RV_WHEN_DOWN_ALLOW = 3
};

#define RV_HOOK_FALLBACK_OUT_MAX 1024
#define RV_HOOK_FALLBACK_ERR_MAX 512

struct RvHookFallback {
    char out[RV_HOOK_FALLBACK_OUT_MAX];
    char err[RV_HOOK_FALLBACK_ERR_MAX];
    int exit_code;
};

/* Exactly "deny" is deny, exactly "ask" is ask; NULL, empty, or anything
 * else is allow (the default). */
enum RvWhenDown rv_when_down_parse(const char *value);

/* Constant, JSON-safe `why` for the failure class, under ten words
 * (never NULL). */
const char *rv_hook_failure_message(enum RvHookFailure failure);

/* Constant rule id of the failure class (`rv.hook/unreachable`). */
const char *rv_hook_failure_rule(enum RvHookFailure failure);

/* Constant rv command the owner runs for the failure class (`rv doctor`). */
const char *rv_hook_failure_fix(enum RvHookFailure failure);

/* Constant `again` line for the failure class, or NULL: only UNREACHABLE
 * and TIMEOUT (rvd down or slow) say the stop is temporary and to retry in
 * about 5 seconds. Used by the opt-in ask/deny renderings only. */
const char *rv_hook_failure_again(enum RvHookFailure failure);

/* Longest first name printed, in bytes (`OwnerName.maxBytes`). */
#define RV_OWNER_NAME_MAX 32

/* Longest plain stop text. */
#define RV_HOOK_STOP_TEXT_MAX 384

/* The first word of `gecos`'s first comma field into `out` when it is a
 * plain name (`OwnerName` in RVDomain: 1-32 bytes, uppercase first
 * letter, ASCII or Latin-1/Latin Extended letters, `-` or `'` only between
 * letters). 0 on a name; -1 (and `out` empty) otherwise. Pure. */
int rv_owner_first_name(const char *gecos, char *out, size_t cap);

/* The plain stop text for `failure` (B1 shape, real newlines):
 * `✕ rv stopped this · <why>`, then for a down or slow rvd `<again> If it stops
 * again, ask <owner> to run  <fix>.`, else `Don't retry it yet. Ask
 * <owner> to run  <fix>.`
 * `owner` must already be a first name the rule accepts; NULL or anything
 * else says "your user". 0 on success, -1 when `cap` is too small. */
int rv_hook_stop_text(enum RvHookFailure failure, const char *owner, char *out, size_t cap);

/* 1 when the hook stops or runs the command unchecked because of rvd
 * itself (down, slow, dropped, stopped, untrusted, unreadable reply) and
 * so leaves a miss note (rvd_state.h): every class but INPUT, unless the
 * rendering is the observe step-aside or a native ask (the person
 * decides). The default down allow is always noted. Pure. */
int rv_hook_fallback_notes_miss(const char *host, enum RvHookFailure failure, enum RvWhenDown mode);

/* Fills `out` (stdout text, stderr text, exit code). 0 on success, -1 on
 * a NULL argument or a buffer overflow (callers then fail closed). */
int rv_hook_fallback_render(
    const char *host,
    enum RvHookFailure failure,
    enum RvWhenDown mode,
    struct RvHookFallback *out
);

/* `rv_hook_fallback_render` with the owner's first name in the `who` line
 * (rv.c reads it from passwd, never the environment). NULL says "your user". */
int rv_hook_fallback_render_for(
    const char *host,
    enum RvHookFailure failure,
    enum RvWhenDown mode,
    const char *owner,
    struct RvHookFallback *out
);

/* `rv observe on`: the host's allow wire (exit 0) with a one-line stderr
 * notice: rvd answered with a stop the hook let run (`rvd_answered` 1), or
 * gave no verdict at all (0). 0 on success, -1 on a NULL argument. */
int rv_hook_observe_all_render(const char *host, int rvd_answered, struct RvHookFallback *out);

/* 1 when rvd's reply stops the call or asks about it: a non-zero exit, or
 * a "deny", "ask" or "block" decision value (or "continue":false) in
 * stdout. Pure. */
int rv_hook_reply_stops(const char *stdout_bytes, size_t len, int exit_code);

#endif
