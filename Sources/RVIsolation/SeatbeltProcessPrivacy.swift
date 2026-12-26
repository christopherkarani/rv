/// Box-first plan 7.1: another process's arguments and environment can't be
/// read from the cage (R4 in docs/security/runtime-boundary.md).
///
/// A same-user process's argv and environment come back through
/// `sysctl({CTL_KERN, KERN_PROCARGS2, pid})` (and the older
/// `KERN_PROCARGS`). Exported API keys live there. Measured on Darwin 27
/// (T9, `SeatbeltPerMIBExperimentTests`): the kernel lets that read through
/// when EITHER the `sysctl-read` check OR the `process-info-pidinfo` check
/// passes, so both have to refuse a process outside the box.
///
/// The rules are the ones rv's MCP cage already ships and measured on
/// macOS 27 (`MCPSandbox.swift`, "`KERN_PROCARGS2` hands a same-uid caller
/// the exec-time arguments and environment"): the sysctl name carries the
/// pid, so only a prefix matches, and `(target others)` alone did not
/// refuse the read. Outside rv:
///
/// - `process-info*` is not covered by `(deny default)`: WebKit's
///   WebContent profile says so in as many words (";;; process-info*
///   defaults to allow; deny it and then allow operations we actually
///   need.", com.apple.WebProcess.sb.in), and Chromium's renderer scopes it
///   (`(allow process-info-pidinfo (target self))`,
///   sandbox/policy/mac/common.sb).
/// - Pid-carrying sysctl names are matched by prefix in production
///   Seatbelt policies: Codex allows `(sysctl-name-prefix "kern.proc.pid.")`
///   (openai/codex, codex-rs/sandboxing/src/seatbelt_base_policy.sbpl).
///   `"kern.procargs"` covers both `kern.procargs` and `kern.procargs2`.
///
/// The sysctl half is a prefix deny on top of the coarse
/// `(allow sysctl-read)` toolchains need, never a deny-first allowlist: the
/// T9 cutover denied every sysctl and broke `ld`, `zsh` and `xargs`, and
/// was reverted. SBPL is last-match, so the deny overrides the earlier
/// allow and every other name reads exactly as before. The pidinfo half
/// keeps the cage's own processes readable (`target same-sandbox`): T9
/// measured that scoping with a green toolchain smoke (sh, git, python3,
/// curl, clang, xcrun, swift, node), and `rv-pty-claim`'s watchdog, which
/// reads pidinfo, runs outside the sandbox. `pidfdinfo` and `rusage` of an
/// outside process (its open files and sockets) are refused the same way,
/// as in the MCP cage.
///
/// Left as before, on purpose: the process table (`KERN_PROC_ALL`, pid and
/// command name, no arguments) and `proc_listpids`. Seeing that a process
/// exists is the accepted part of R4; its arguments and environment are not.
///
/// Proven from the outside by `Scripts/box-door-proof.py`
/// (`breakout-read-host-process-arguments`), on every PR that touches the
/// box and nightly on main, and from the inside by
/// `SeatbeltLoopbackTests.containedProcessListSeesHostButCannotSignalIt`.
enum SeatbeltProcessPrivacy {
    /// Sysctl name prefixes whose values hold another process's argv and
    /// environment.
    static let argumentSysctlPrefixes: [String] = ["kern.procargs"]

    /// SBPL that refuses process arguments and per-process detail for any
    /// process outside this sandbox. Emitted after the sysctl posture.
    static func sbplRules() -> String {
        let prefixes = argumentSysctlPrefixes
            .map { "(sysctl-name-prefix \"\($0)\")" }
            .joined(separator: " ")
        return """
        ;; 7.1 / R4: other processes' arguments and environment stay
        ;; unreadable. KERN_PROCARGS2 passes if the sysctl check OR the
        ;; pidinfo check passes, so both refuse processes outside the box.
        (deny sysctl-read \(prefixes))
        (deny process-info-pidinfo (require-not (target same-sandbox)))
        (deny process-info-pidfdinfo process-info-rusage (require-not (target same-sandbox)))
        """
    }
}
