#ifndef RV_RVD_STATE_H
#define RV_RVD_STATE_H

/*
 * The rvd state marker (`~/.config/rv/rvd-state`): whether rvd ever ran on
 * this account, and whether its absence right now was announced.
 *
 * Observe mode lets a hook step aside when rvd is unreachable, so that a
 * fresh install or an upgrade does not block the agent. Without this marker
 * that also let an agent bypass rv by stopping rvd (`launchctl bootout`,
 * `systemctl --user stop`, deleting the socket) or crashing it. The marker
 * narrows the step-aside to the cases that are not an attack:
 *
 *   absent              rvd never ran here (fresh install): step aside.
 *   "restarting <t>\n"  rv announced a restart (rv setup, rv service
 *                       restart, rvd exiting for an upgraded binary) and
 *                       `now <= t <= now + RV_RVD_STATE_RESTART_WINDOW_S`:
 *                       step aside.
 *   "armed\n"           rvd ran and no restart was announced: it was
 *                       stopped or crashed. Fail closed.
 *   anything else       expired or far-future restart, any other content,
 *                       a symlink, not a regular file, another owner,
 *                       group/world-writable, over RV_RVD_STATE_MAX bytes,
 *                       unreadable: fail closed.
 *
 * Writers (Swift, `RVDStateMarker`): rvd writes "armed" at startup and on
 * its stale-check tick (leaving a pending restart alone), and
 * "restarting" once it sees its binary replaced; `rv setup` and
 * `rv service restart` write "restarting" before they bounce rvd;
 * `rv uninstall` removes it. A stop or crash writes nothing.
 *
 * The marker can only take away the observe step-aside, never grant
 * anything: rv.c consults it only where observe would already allow.
 * Mirrored by `HookObserveFallback` in RVCLI.
 */

#include <stddef.h>

#define RV_RVD_STATE_MAX 64
#define RV_RVD_STATE_RESTART_WINDOW_S 120

enum RvRvdState {
    RV_RVD_STATE_ABSENT = 0,
    RV_RVD_STATE_RESTARTING = 1,
    RV_RVD_STATE_ARMED = 2,
    RV_RVD_STATE_RESTART_EXPIRED = 3,
    RV_RVD_STATE_INVALID = 4
};

/* Classifies marker contents (`len` bytes, need not be NUL-terminated)
 * at wall-clock `now` (seconds since the epoch). Never ABSENT. */
enum RvRvdState rv_rvd_state_parse(const char *buf, size_t len, long long now);

/* Reads and classifies the marker at `path`. ABSENT only when open fails
 * with ENOENT; every other failure is INVALID. */
enum RvRvdState rv_rvd_state_read(const char *path, long long now);

/* 1 for ABSENT and RESTARTING (observe may step aside), else 0. */
int rv_rvd_state_allows_observe(enum RvRvdState state);

/*
 * Hook miss notes (`~/.config/rv/hook-misses.jsonl`): one line each time a
 * hook stopped a command because rvd was down, slow or untrusted, so that
 * `rv doctor` can say how often rvd failed the agents. A did-not-answer
 * stop used to leave no trace.
 *
 *   {"at":<epoch s>,"agent":"<host>","reason":"<rv.hook/... rule>","waited_ms":<n>}
 *
 * Never the command, its arguments, the cwd or any other request byte.
 * Written under an exclusive flock on `<path>.lock` (the sidecar
 * `JSONLAppendLog` uses, so the Swift fallback's writes exclude these),
 * O_APPEND | O_NOFOLLOW, 0600, regular file owned by this uid. The lock
 * wait is bounded (RV_HOOK_MISS_LOCK_TRIES non-blocking attempts). When an
 * append would take the file past RV_HOOK_MISS_MAX_BYTES, rows older than
 * RV_HOOK_MISS_KEEP_S are dropped and the newest rows kept within half the
 * cap (temp file + rename, under the same lock). A failed write is
 * ignored: it never changes the stop. Mirrored by `HookMissNotes` in
 * RVService.
 */
#define RV_HOOK_MISS_MAX_BYTES (64 * 1024)
#define RV_HOOK_MISS_KEEP_S (7 * 24 * 60 * 60)
#define RV_HOOK_MISS_LINE_MAX 192
#define RV_HOOK_MISS_LOCK_TRIES 20

/* The note line (with its newline) for a stop at `now`. `agent` and
 * `reason` must be 1..48 bytes of [a-z0-9./_-]; `waited_ms` < 0 is left
 * out. 0 on success, -1 on a bad field or a short buffer. Pure. */
int rv_hook_miss_line(long long now, const char *agent, const char *reason, long long waited_ms,
                      char *out, size_t cap);

/* Copies into `out` (at least `len` bytes) the rows of `buf` that are
 * whole note lines from the last RV_HOOK_MISS_KEEP_S seconds (and not
 * more than a minute ahead of `now`), dropping the oldest until the rest
 * fit in `budget` bytes. Returns the bytes kept. Pure. */
size_t rv_hook_miss_retain(const char *buf, size_t len, long long now, size_t budget, char *out);

/* Appends `line` to the notes file at `path` as described above. 0 when
 * it landed, -1 otherwise (lock busy, not a regular file, another owner,
 * a symlink, I/O). Never creates a directory. */
int rv_hook_miss_append(const char *path, const char *line, long long now);

#endif
