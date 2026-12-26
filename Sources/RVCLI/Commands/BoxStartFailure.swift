import Foundation
import RVDomain
import RVIsolation
import RVPresentation

/// Every way a box can fail to start after `BoxPlan` resolved it, as one
/// line why and one fix (v4 Contained, "When it can't start, one line says
/// why"). The workspace host speaks `rv workspace`'s words; this reads
/// them by their opening clause and says the same thing plainly. A message
/// no entry knows gets a generic line and `rv doctor`: the host's own text
/// (which can carry paths and internal names) is shown only with
/// `rv box --verbose`, on a line of its own (`detail`).
///
/// Pure and cross-platform: the macOS shell (`BoxRun.runLaunch`) catches
/// the host's refusal and hands its text here.
enum BoxStartFailure {
    struct Entry: Sendable {
        /// The host message's opening words.
        var prefix: String
        var refusal: BoxRefusal
    }

    static let doctor = "rv doctor"
    private static let leftovers = "clear what it left: rv box tidy"

    /// The trust-pin refusal (v4 Contained). `rv repair` does not exist
    /// yet, so the fix is `rv doctor`, which names the root-owned step.
    static let trustPin = BoxRefusal(
        why: "Boxes can't open on this Mac: the box helper's trust pin doesn't match this rv.",
        fix: "see the fix (it needs an administrator): rv doctor")

    /// A box helper started before the last rv update still holds the
    /// folder. No administrator is needed: once it stops, the next start
    /// recovers the folder.
    static func staleHost(pid: Int32) -> BoxRefusal {
        BoxRefusal(
            why: "A box helper from before your last rv update is still running for this folder.",
            fix: "stop it, then try again: kill \(pid)")
    }

    /// Messages a stale trust pin can also cause: a host this rv refuses
    /// to talk to looks unreachable from here. With a trust reason in
    /// hand (the installed helper fails its peer-trust check), they read
    /// as the trust pin, not as an unreachable helper.
    static let trustSensitivePrefixes = [
        "workspace host is not reachable",
        "unauthorized workspace client",
        "the workspace host was refused",
    ]

    /// The host stopped a start whose processes it could not own as one
    /// group (`IsolationApplyError.lifetimeBoundaryFailed`).
    static let groupNotOwned = BoxRefusal(
        why: "The box helper couldn't take charge of the agent's processes, so rv stopped this start before the agent ran.",
        fix: "run rv box again; if it repeats: rv doctor")

    static func mayBeTrust(_ message: String) -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return trustSensitivePrefixes.contains { trimmed.hasPrefix($0) }
    }

    /// Longest prefixes first, so a specific message wins over a general
    /// one that starts the same way.
    static let entries: [Entry] = [
        // Ensure (`WorkspaceCommandRun.ensureFailureText`).
        Entry(prefix: "the workspace host was refused", refusal: trustPin),
        Entry(prefix: "the workspace host this start launched is still mounting or recovering", refusal: BoxRefusal(
            mark: .setup, why: "The box is still starting in the background.",
            fix: "run rv box again once it is ready: rv box list")),
        Entry(prefix: "the workspace host is still mounting or recovering", refusal: BoxRefusal(
            mark: .setup, why: "The box is still starting in the background.",
            fix: "run rv box again once it is ready: rv box list")),
        Entry(prefix: "the workspace host did not answer", refusal: BoxRefusal(
            why: "The box helper started but never answered, so rv stopped it.", fix: leftovers)),
        Entry(prefix: "workspace host did not become ready and was stopped", refusal: BoxRefusal(
            why: "The box took too long to start, so rv stopped it.", fix: leftovers)),
        Entry(prefix: "workspace host did not become ready in time; the host this start launched was stopped",
              refusal: BoxRefusal(why: "The box took too long to start, so rv stopped it.", fix: leftovers)),
        Entry(prefix: "workspace host did not become ready", refusal: BoxRefusal(
            why: "The box is taking longer than usual to start.", fix: "check on it: rv box list")),
        Entry(prefix: "workspace host executable is missing", refusal: BoxRefusal(
            why: "The box helper (rv-workspace-host) is missing from this install.", fix: "reinstall rv, then: rv doctor")),
        Entry(prefix: "workspace host failed to start", refusal: BoxRefusal(
            why: "The box helper could not start.", fix: doctor)),
        Entry(prefix: "workspace host endpoint is unavailable", refusal: BoxRefusal(
            why: "rv can't find where the box helper listens.", fix: doctor)),
        Entry(prefix: "workspace host failed", refusal: BoxRefusal(
            why: "The box helper quit while the box was starting.", fix: leftovers)),
        Entry(prefix: "workspace path is unusable", refusal: BoxRefusal(
            why: "This project folder can't hold a box.", fix: BoxPlan.elsewhere)),
        Entry(prefix: "home directory cannot be a workspace root", refusal: BoxRefusal(
            why: "Your home folder can't be a box: the box could read all of it.", fix: BoxPlan.elsewhere)),
        Entry(prefix: "workspace host is not reachable", refusal: BoxRefusal(
            why: "The box helper started but rv can't reach it.", fix: "check on it: rv box list")),
        Entry(prefix: "stale endpoint", refusal: BoxRefusal(
            why: "The box helper's address is out of date.", fix: "check again: rv box list")),

        // Recovery the box needs before it can open again.
        Entry(prefix: "recovery blocked: publicationConflict", refusal: BoxRefusal(
            why: "This box's last changes clash with the project and were kept apart.",
            fix: "see it: rv box list")),
        Entry(prefix: "recovery blocked: missingVolume", refusal: BoxRefusal(
            why: "This box lost its disk in a logout or restart. Its last changes are safe in a disk image.",
            fix: "put the folder back and keep that image: rv box close")),
        // rv lost track of which run owned the box (its host died without
        // an end, 22 Dec 2026, ~/rv_test). Once no box helper serves the
        // folder, closing it puts the person's files back and keeps the
        // box's copy as a disk image (`WorkspaceRecovery.abandon`).
        Entry(prefix: "recovery blocked: ambiguousOwnership", refusal: BoxRefusal(
            why: "rv lost track of this box's last session. Your files are safe, and so is the box's copy.",
            fix: "put your files back and keep the box's copy as a disk image: rv box close")),
        Entry(prefix: "recovery blocked", refusal: BoxRefusal(
            why: "This box's last session can't be recovered safely, so rv left both copies alone.",
            fix: "see what rv found: rv doctor")),
        Entry(prefix: "workspace recovery is required", refusal: BoxRefusal(
            why: "This box's last session never finished and must be recovered first.",
            fix: "see it: rv box list")),

        // Launch (`WorkspaceCommandRun.text(WorkspaceClientFailure)`).
        // rv writes the box's profile on every start, so a profile that
        // doesn't serve this folder is rv's to mend on the next start,
        // never the person's to write (`rv init` is not an everyday word).
        Entry(prefix: "runtime resource profile '", refusal: outdatedProfile),
        Entry(prefix: "runtime resource profile is unavailable", refusal: outdatedProfile),
        Entry(prefix: "runtime resource staging failed", refusal: BoxRefusal(
            why: "A file or key this box takes along could not be copied into it.",
            fix: "see your keys: rv keys")),
        Entry(prefix: "incompatible workspace protocol", refusal: BoxRefusal(
            why: "The running box helper is from another rv version.",
            fix: "close it, then run rv box again: rv box close")),
        Entry(prefix: "unauthorized workspace client", refusal: trustPin),
        Entry(prefix: "workspace is closing", refusal: BoxRefusal(
            mark: .setup, why: "This box is closing.", fix: "run rv box again in a moment: rv box list")),
        Entry(prefix: "workspace is closed", refusal: BoxRefusal(
            mark: .setup, why: "This box just closed.", fix: "run rv box again in a moment: rv box list")),
        Entry(prefix: "workspace runtime limit reached", refusal: BoxRefusal(
            why: "This box already runs as many agents as it can.", fix: "see what runs there: rv box list")),
        Entry(prefix: "workspace host client queue is overloaded", refusal: BoxRefusal(
            why: "The box helper is too busy to take this start.", fix: "run rv box again in a moment: rv box list")),
        Entry(prefix: "workspace host timed out", refusal: BoxRefusal(
            why: "The box helper did not answer in time.", fix: "check on it: rv box list")),
        Entry(prefix: "workspace host disconnected", refusal: BoxRefusal(
            why: "The box helper hung up while the box was starting.", fix: "check on it: rv box list")),
        Entry(prefix: "workspace host rejected the request", refusal: BoxRefusal(
            why: "The box helper did not understand this start.", fix: doctor)),
        Entry(prefix: "invalid workspace request", refusal: BoxRefusal(
            why: "The box helper did not understand this start.", fix: doctor)),
        // The host could not hold the agent's processes as one group it
        // owns, so it stopped the start before the agent ran (24 Dec 2026,
        // ~/CodingProjects/rv: rv opencode on a busy Mac; rv claude a
        // minute later started). Nothing is wrong with the install, so
        // the fix is a fresh start, not `rv doctor`.
        Entry(prefix: "invalid workspace request: apply(the process group could not be owned)",
              refusal: groupNotOwned),
        Entry(prefix: "invalid workspace request: apply(RVIsolation.IsolationApplyError.lifetimeBoundaryFailed)",
              refusal: groupNotOwned),
        Entry(prefix: "command exceeds the workspace control limit", refusal: BoxRefusal(
            why: "That command line is too long for a box.", fix: "shorten it, or put it in a script: rv box -- ./script.sh",
            exitCode: 64)),
        // From a box start this is the host's second fence: the box
        // already runs an agent that came through an owner review, and
        // only that review's launch may drive it (docs/security/box-permits.md).
        Entry(prefix: "operator permits not yet available", refusal: BoxRefusal(
            why: "This box already runs an agent that was started with an owner review, and rv box can't attach to it.",
            fix: "see what runs there: rv box list")),
        Entry(prefix: "runtime teardown failed", refusal: BoxRefusal(
            why: "An earlier agent in this box did not stop cleanly.", fix: "check on it: rv box list")),
        Entry(prefix: "runtime not found", refusal: BoxRefusal(
            why: "The agent quit before its terminal opened.", fix: "run rv box again; if it repeats: rv doctor")),
        Entry(prefix: "runtime has no terminal", refusal: BoxRefusal(
            why: "The agent started without a terminal.", fix: "run rv box again; if it repeats: rv doctor")),
        Entry(prefix: "terminal input is owned by another client", refusal: BoxRefusal(
            why: "Another window is already typing into this box.", fix: "use that window, or close it: rv box close")),
        Entry(prefix: "terminal subscriber limit reached", refusal: BoxRefusal(
            why: "Too many windows are watching this box.", fix: "close one, then run rv box again: rv box list")),
        Entry(prefix: "terminal input was partially written", refusal: BoxRefusal(
            why: "The box stopped mid-keystroke.", fix: "run rv box again; if it repeats: rv doctor")),
        Entry(prefix: "terminal client fell behind", refusal: BoxRefusal(
            why: "This window could not keep up with the box's output.", fix: "run rv box again; if it repeats: rv doctor")),
        Entry(prefix: "terminal output closed", refusal: BoxRefusal(
            why: "The box's terminal closed before the agent started.", fix: "run rv box again; if it repeats: rv doctor")),
        Entry(prefix: "terminal size is out of range", refusal: BoxRefusal(
            why: "This window is too small or too large for a box.", fix: "resize it, then run rv box again: rv box")),
        Entry(prefix: "contained workspace host is unavailable", refusal: BoxPlan.linuxHostRefusal),
        Entry(prefix: "contained runtime is macOS-only today", refusal: BoxPlan.linuxHostRefusal),
    ].sorted { $0.prefix.count > $1.prefix.count }

    /// The refusal for a host message. `hostTrustReason`: why the
    /// installed box helper fails its peer-trust check, when it does
    /// (`WorkspaceCommandRun.currentHostTrustReason`).
    /// `staleHostPID`: the live host's pid when it runs a build an rv
    /// update has since replaced on disk (`WorkspaceHostStaleBuild`); this
    /// rv refuses such a host, and stopping it is the whole fix.
    static func refusal(_ message: String, hostTrustReason: String? = nil, staleHostPID: Int32? = nil) -> BoxRefusal {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if let staleHostPID, mayBeTrust(trimmed) { return staleHost(pid: staleHostPID) }
        if hostTrustReason != nil, mayBeTrust(trimmed) { return trustPin }
        if let secret = secretRefusal(trimmed) { return secret }
        if neverCheckedIn(trimmed) { return notReadyInTime }
        if let entry = entries.first(where: { trimmed.hasPrefix($0.prefix) }) { return entry.refusal }
        return fallback
    }

    /// A fixed code for `message`, for analytics (`box_start`'s
    /// `failure`): which of rv's own known host words it starts with,
    /// spelled with underscores, or `secret`, `not_ready_in_time`,
    /// `other`. Never the message itself, which can name a key or a path.
    static func code(_ message: String) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if secretRefusal(trimmed) != nil { return "secret" }
        if neverCheckedIn(trimmed) { return "not_ready_in_time" }
        guard let entry = entries.first(where: { trimmed.hasPrefix($0.prefix) }) else { return "other" }
        return String(entry.prefix.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "_" })
            .trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    }

    /// A box that stopped while starting and left its reason
    /// (``BoxStartFailureNote``): plain words on the first line, the box's
    /// own words on the next, and a fresh start as the fix.
    static func stoppedWhileStarting(_ reason: String) -> (refusal: BoxRefusal, detail: String) {
        if reason.contains("did not answer on") { return (notReadyInTime, "") }
        return (BoxRefusal(why: "The box stopped while it was starting.", fix: "start it again: rv box"),
         "  box said: \(DisplayedText.field(reason))\n")
    }

    /// The box helper's own last words when it quit while the box was
    /// starting (`workspace host failed: …`, ``WorkspaceHostSaid``), as a
    /// detail line; nil for any other message.
    static func helperSaid(_ message: String) -> String? {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        // A helper that refused this start (22 Dec 2026: Pantaa_Website
        // showed only "did not understand this start") says what it could
        // not do, too.
        guard let prefix = ["workspace host failed: ", "invalid workspace request: "]
            .first(where: { trimmed.hasPrefix($0) }) else { return nil }
        let said = String(trimmed.dropFirst(prefix.count))
        guard said.isEmpty == false else { return nil }
        return "  box helper said: \(DisplayedText.field(said))\n"
    }

    /// Whether `message` is the host's word for a box that never checked
    /// in: the case a note from the box explains.
    static func neverCheckedIn(_ message: String) -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("invalid workspace request") && trimmed.contains("seatbeltNotEstablished")
    }

    /// The box's own start never checked in with the helper
    /// (`apply(seatbeltNotEstablished)`) and left no reason, or its
    /// holder never answered: on a Mac busy with other work the box can
    /// miss its moment, so the fix is to start again, not `rv doctor`.
    /// It does not claim the Mac was busy: on 21 Dec that guess was wrong.
    /// A start into a box that already runs agents never checked in
    /// (22 Dec 2026, Pantaa_Website: a Claude whose window was gone kept
    /// both of the box's CPUs busy for an hour, and every new start for
    /// the folder gave up after 45 s as "did not understand this start").
    static func couldNotJoin(_ message: String) -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return neverCheckedIn(trimmed)
            || (trimmed.hasPrefix("invalid workspace request") && trimmed.hasSuffix("IsolationApplyError.cancelled)"))
    }

    /// Why a start couldn't join its folder's box: the agents already in
    /// it, those whose window is gone first. Nil when there are none.
    static func busyBox(windowless: [String], elsewhere: [(agent: String, tty: String?)]) -> BoxRefusal? {
        func named(_ agents: [String]) -> String {
            let unique = agents.reduce(into: [String]()) { if $0.contains($1) == false { $0.append($1) } }
            return unique.map(DisplayedText.field).joined(separator: " and ")
        }
        if windowless.isEmpty == false {
            return BoxRefusal(
                why: "This folder's box still runs \(named(windowless)) from a window that's gone, so this start couldn't get in.",
                fix: "end it, its work lands: rv box done")
        }
        guard let first = elsewhere.first else { return nil }
        let place = first.tty.map { " in \(DisplayedText.field($0))" } ?? ""
        return BoxRefusal(
            why: "This folder's box is busy with \(named(elsewhere.map(\.agent)))\(place), so this start couldn't get in.",
            fix: "start it again in a moment, or end that one: rv box done")
    }

    static let notReadyInTime = BoxRefusal(
        why: "The box didn't get going in time.",
        fix: "start it again: rv box")

    static let outdatedProfile = BoxRefusal(
        why: "The settings rv keeps for this folder's box are out of date.",
        fix: "run rv box again; if it repeats: rv doctor")

    /// A start that failed on one key (`… staging failed: secret NAME: …`,
    /// the lease's words): that key and its own fix, never the profile.
    /// rv's ChatGPT sign-in names `rv auth codex login`; a key whose
    /// provider didn't answer is a connection to try again; any other key
    /// is named so the person can find it in `rv keys`.
    static func secretRefusal(_ message: String) -> BoxRefusal? {
        guard message.hasPrefix("runtime resource"),
            let marker = message.range(of: "staging failed: secret ")
        else { return nil }
        let rest = message[marker.upperBound...]
        let name = String(rest.prefix { $0.isLetter || $0.isNumber || $0 == "_" })
        guard name.isEmpty == false else { return nil }
        let unreachable = rest.contains(": provider unavailable:") || rest.contains(": timed out:")
        if name == CodexChatGPTLogin.secretName {
            return unreachable
                ? BoxRefusal(
                    why: "rv couldn't reach ChatGPT to renew your sign-in for this box.",
                    fix: "check your connection, then run rv box again")
                : BoxRefusal(
                    why: "ChatGPT no longer accepts the sign-in rv holds, so this box can't use it.",
                    fix: "sign in once more: rv auth codex login")
        }
        let shown = DisplayedText.field(name)
        return unreachable
            ? BoxRefusal(
                why: "rv couldn't reach where your key \(shown) is kept.",
                fix: "check your connection, then run rv box again")
            : BoxRefusal(
                why: "rv couldn't read your key \(shown) for this box.",
                fix: "see your keys: rv keys")
    }

    /// Boxes can't open because box helpers from an older rv are still
    /// running (2026-12-11): their files were replaced by an update, so
    /// peer trust refuses them. Not the trust pin, and no administrator.
    static func staleHelperRefusal(_ count: Int) -> BoxRefusal {
        BoxRefusal(why: "Boxes can't open: \(BoxHelperWords.stillRunning(count)).", fix: doctor)
    }

    /// The refusal, when a scan found `staleHelpers` box helpers from an
    /// older rv: a trust-shaped message then reads as those helpers, not
    /// as the trust pin. With none found, the message's own refusal.
    static func refusal(_ message: String, hostTrustReason: String?, staleHelpers: Int) -> BoxRefusal {
        if staleHelpers > 0, mayBeTrust(message) { return staleHelperRefusal(staleHelpers) }
        return refusal(message, hostTrustReason: hostTrustReason)
    }

    /// `  Stop them and start Claude? [Y/n] `; `the box` for plain `rv box`.
    static func stopQuestion(count: Int, agent: String?) -> String {
        "  Stop \(count == 1 ? "it" : "them") and start \(agent ?? "the box")? [Y/n] "
    }

    /// The refusal as this launch says it: the command the person typed
    /// (`rv pi`, not `rv box`), and, once the agent had started, that it
    /// stopped rather than never started.
    static func said(_ refusal: BoxRefusal, again: String, agentStarted: Bool, agent: String?) -> BoxRefusal {
        var said = refusal
        said.fix = said.fix?.replacingOccurrences(of: "run rv box again", with: "run \(again) again")
        if let fix = said.fix, fix.hasSuffix(": rv box") {
            said.fix = String(fix.dropLast("rv box".count)) + again
        }
        guard agentStarted else { return said }
        let why = said.why.replacingOccurrences(of: " before the agent started", with: "")
        said.why = "\(agent ?? "The agent")'s box stopped talking to this window. \(why)"
        return said
    }

    /// A message no entry knows: never its text, which can carry paths,
    /// ids and commands meant for `rv workspace`.
    static let fallback = BoxRefusal(why: "The box could not start.", fix: doctor)

    /// `rv box --verbose`: the host's own words, on one line, with control
    /// characters made visible.
    static func detail(_ message: String) -> String {
        let oneLine = message.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isNewline).joined(separator: " ")
        return "  host said: \(DisplayedText.field(oneLine))\n"
    }
}
