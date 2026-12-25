#ifndef RV_LANDLOCK_APPLY_H
#define RV_LANDLOCK_APPLY_H

#ifdef __cplusplus
extern "C" {
#endif

/*
 * First-slice Landlock apply. Invoked only by rv-isolation-exec in that
 * process. IsolationBackends.apply / run must never call this —
 * landlock_restrict_self would jail the caller (tests, later rvd).
 * Fork-from-Swift is unsafe; this exists so restrict_self + exec happen
 * in a fresh helper, the way Darwin uses /usr/bin/sandbox-exec.
 *
 * Returns 0 after NO_NEW_PRIVS + ABI ≥ 3 + restrict_self. Nonzero means
 * the trampoline must exit 125 and must not exec. ABI 2 is fail-closed
 * because it cannot handle TRUNCATE (truncate(2) / O_TRUNC would stay
 * allowed outside the workspace).
 *
 * Phase 6 handles read+write FS bits beneath the workspace. The system
 * read-only layer, EXECUTE, network, and process controls are still not
 * installed, so Swift refuses contained before exec and this entry point
 * stays unreachable from production launch.
 */
int rv_landlock_restrict_self_to_workspace(const char *workspace);

/*
 * MCP server confinement (landlock_confine.c). Applies the ruleset argv
 * describes to this process and returns the index of the executable to
 * exec, or -1 after printing why nothing was applied. On success it also
 * reports the Landlock ABI applied and how many loopback TCP ports the
 * cage's connector may connect it to, which decide the socket filter
 * that follows.
 */
int rv_landlock_confine(int argc, char **argv, int *kernel_abi, int *tcp_ports);

/* How many ports of rv's one cage may reach: a box, and an MCP server
 * (rv's proxy, and the secrets gateway for its placeholders). */
#define RV_CONFINE_PORTS 4
#define RV_CONFINE_SERVER_PORTS 2

/* The ports the request names, into `ports` (room for RV_CONFINE_PORTS):
 * how many, 0 for none, -1 when malformed. More than
 * RV_CONFINE_SERVER_PORTS needs --listen. */
int rv_landlock_confine_ports(int argc, char **argv, unsigned short *ports);

/* Whether the request asks for loopback listening (--listen loopback):
 * 1, 0, or -1 when malformed or asked without a --tcp port. */
int rv_landlock_confine_listens(int argc, char **argv);

/* Whether the request asks the connector to judge signals on every
 * kernel (--signals connector): 1, 0, or -1 when asked without --listen
 * or --vsock. */
int rv_landlock_confine_signals(int argc, char **argv);

/* The box the request is for (--box NONCE): 1 with its nonce, 0 when it is
 * for none, -1 when malformed or asked without --listen. */
int rv_landlock_confine_box(int argc, char **argv, const char **nonce);

/* The VM's vsock socket and the pid that starts it (--vsock SOCKET
 * --parent PID): 1, 0 when neither is asked for, -1 when malformed. */
int rv_landlock_confine_vsock(int argc, char **argv, const char **socket, int *parent);

/* The running kernel's Landlock ABI; 0 when it has none. */
int rv_landlock_abi(void);

#ifdef __cplusplus
}
#endif

#endif
