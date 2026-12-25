#ifndef RV_JSON_REPLY_H
#define RV_JSON_REPLY_H

#include <stddef.h>
#include <stdint.h>

enum RvHookReplyKind {
    RV_HOOK_REPLY_OK = 0,
    RV_HOOK_REPLY_MISS = 1
};

struct RvHookReply {
    int has_id;
    char id[37];
    char *stdout_bytes;
    size_t stdout_len;
    int32_t exit_code;
    int has_service_semver;
    char service_semver[64];
};

void rv_hook_reply_free(struct RvHookReply *reply);

/* Decode an IPCResponse JSON body. Unexpected shape, result.error,
 * missing via, or via != "xpc" is MISS. Caller frees stdout_bytes on OK.
 */
enum RvHookReplyKind rv_parse_hook_reply(
    const char *json,
    size_t n,
    struct RvHookReply *out
);

/* 1 when config.json bytes put `host` in observe mode, by rvd's
 * resolution (GuardModeResolution.resolve) minus the environment:
 * guard.hosts.<host> (block = enforce; observe / off = observe), then a
 * non-empty nested guard.mode, then a non-empty flat "guard.mode", then
 * enforce. JSON that rv_json_strict_object refuses (malformed, or
 * any key repeated), NULL arguments or anything else rvd would not read
 * as observe is 0 (enforce). */
int rv_guard_config_observes(const char *json, size_t n, const char *host);

/* 1 when config.json bytes hold the owner's `rv observe on`: a nested
 * guard.observe of exactly "all" (GuardConfig.observesAll). The hook then
 * never stops a call. Malformed JSON, a repeated guard or observe key, a
 * non-ASCII value or NULL is 0. */
/* 1 only for a JSON object that rv's strictest Swift reader also accepts:
 * RFC 8259 grammar, valid UTF-8, no repeated key in any object. */
int rv_json_strict_object(const char *json, size_t n);
int rv_guard_config_observes_all(const char *json, size_t n);

/* Whether `json` is an object with a top-level `key` whose value is a
 * string. rv's doctor proof call carries `rv_proof` there (HookProof
 * .markerKey); hosts build that level themselves, agents never do. */
int rv_json_has_top_level_string(const char *json, size_t n, const char *key);

#endif
