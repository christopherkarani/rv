import Foundation
import RVDomain
import RVPresentation
import RVTUI

/// A fix the keeper makes on its own: only the page's "Heals itself" rows.
/// Each one only puts protection back. None turns a rule off, adds an
/// allow, changes watch mode, asks for a password or touches an open box
/// or a run that never came home.
enum KeeperHeal: Equatable, Sendable {
    /// rvd isn't answering, or is a different version: restart it.
    case restartRvd
    /// rvd is slow, or two run / a socket no rvd owns: `DoctorSpeedFix`.
    case speed(DoctorSpeedRepair)
    /// Put back, or rewrite to this rv, the hook of an agent rv wired.
    case rewireHook(HookHost)
    /// Stop box helpers from an older rv with nothing attached.
    case stopHelpers([DoctorBoxHelper])
    /// The judge is on but its pool isn't answering.
    case restartJudge
    /// A box volume mounted over a folder with no box: `hdiutil detach`,
    /// never forced, nothing deleted.
    case detachVolume(device: String)
    /// Box VMs an earlier rv left on with no helper: SIGTERM each hold,
    /// read again first; nothing is attached and the disks stay.
    case stopVMs([DoctorVMOn])
    /// Folders rv's own tests left in /tmp that no test uses any more: to
    /// rv's 7-day trash, with their box disks.
    case clearTestLeftovers(count: Int)

    /// The healed line: `Put Claude Code's hook back · proved`.
    var healedWords: String {
        switch self {
        case .restartRvd: "Restarted rvd"
        case .speed(.restart): "Restarted rvd"
        case .speed(.cleanup): "Stopped the extra rvd and restarted it"
        case .rewireHook(let host): "Put \(host.agentName)'s hook back · proved"
        case .stopHelpers(let helpers):
            helpers.count == 1 ? "Stopped 1 old box helper" : "Stopped \(helpers.count) old box helpers"
        case .restartJudge: "Restarted the judge pool"
        case .detachVolume: "Detached the box volume · nothing deleted"
        case .stopVMs(let vms): vms.count == 1 ? "Turned off 1 box VM · files kept" : "Turned off \(vms.count) box VMs · files kept"
        case .clearTestLeftovers(let count):
            "Moved \(BoxRows.leftoverName(count)) of rv's own tests to the 7-day trash"
        }
    }
}

/// One thing the keeper found: a check id, the words for `broke`, and its
/// heal, or nil when it needs the person.
struct KeeperItem: Equatable, Sendable {
    var check: String
    var words: String
    var heal: KeeperHeal?
}

/// A box volume left mounted with no box (`BoxRun.strandedMounts`).
struct KeeperStrandedVolume: Equatable, Sendable {
    var device: String
    /// The next box start detaches it and puts the folder back: that is
    /// box recovery's job, so the keeper leaves it.
    var restoresOnStart: Bool
}

/// Doctor's findings in, the keeper's list out. Pure.
enum KeeperPlan {
    /// The only check action the keeper may run: restarting the judge
    /// pool. Every other action (a re-pin, RVApprovals, clearing image
    /// files, an image download) waits for doctor and the person's yes.
    static func mayHeal(_ action: DoctorCheckAction, tier: DoctorFixTier) -> Bool {
        guard tier == .oneYes else { return false }
        if case .restartJudge = action { return true }
        return false
    }

    /// Everything doctor found that fails, in heal order: rvd first (hooks
    /// need it), then hooks, box helpers, the judge, stranded volumes, then
    /// what needs the person. `remembered` is rv's wired-agent memory and
    /// `offHosts` the agents the person turned rv off for.
    static func items(
        _ model: DoctorViewModel, remembered: Set<HookHost>, offHosts: Set<HookHost> = [],
        stranded: [KeeperStrandedVolume] = [], testLeftovers: Int = 0
    ) -> [KeeperItem] {
        var heals: [KeeperItem] = []
        var needs: [KeeperItem] = []
        var restarting = false
        switch model.service.state {
        case .down:
            heals.append(KeeperItem(check: "rvd-down", words: "rvd stopped answering", heal: .restartRvd))
            restarting = true
        case .skew:
            heals.append(KeeperItem(check: "rvd-version", words: "rvd was a different version than rv", heal: .restartRvd))
            restarting = true
        case .notInstalled:
            needs.append(KeeperItem(check: "rv-setup", words: "rv isn't set up", heal: nil))
        case .running:
            break
        }
        switch model.speed?.repair {
        // Slow now, not only a stop in the last hour: a restart stops the
        // commands in flight, so the keeper restarts only an rvd it timed slow.
        case .restart where restarting == false && model.speed?.isSlow == true:
            heals.append(KeeperItem(check: "rvd-slow", words: "rvd was slow", heal: .speed(.restart)))
        case .cleanup(let stop, let socket):
            heals.append(KeeperItem(
                check: "rvd-extra", words: "Two rvds were running, or a stale socket",
                heal: .speed(.cleanup(stop: stop, socket: socket))))
        default:
            break
        }
        for view in model.hosts where offHosts.contains(view.host) == false {
            let name = view.host.agentName
            switch view.state {
            case .broken:
                heals.append(KeeperItem(
                    check: "hook-old-\(view.host.rawValue)", words: "\(name)'s hook pointed at an old rv",
                    heal: .rewireHook(view.host)))
            case .absentFile where remembered.contains(view.host):
                heals.append(KeeperItem(
                    check: "hook-lost-\(view.host.rawValue)",
                    words: "\(name) lost rv's hook · its settings file was rewritten", heal: .rewireHook(view.host)))
            case .occupied where remembered.contains(view.host) && model.occupiedHosts.contains(view.host):
                needs.append(KeeperItem(
                    check: "hook-taken-\(view.host.rawValue)", words: "Another tool holds \(name)'s hook slot", heal: nil))
            case .absentFile, .occupied, .missing, .wired:
                break
            }
        }
        for host in model.lostHooks where offHosts.contains(host) == false {
            heals.append(KeeperItem(
                check: "hook-lost-\(host.rawValue)", words: "\(host.agentName) lost rv's hook · its settings were removed",
                heal: .rewireHook(host)))
        }
        for proof in model.failedProofs {
            needs.append(KeeperItem(
                check: "hook-proof-\(proof.host.rawValue)",
                words: "\(proof.host.agentName)'s hook didn't pass rv's proof", heal: nil))
        }
        if let helpers = model.boxHelpers {
            let stoppable = helpers.stoppable
            if stoppable.isEmpty == false {
                let count = stoppable.count == 1 ? "1 box helper" : "\(stoppable.count) box helpers"
                heals.append(KeeperItem(
                    check: "box-helper-old", words: "Boxes couldn't open · \(count) from an older rv kept running",
                    heal: .stopHelpers(stoppable)))
            }
            // A helper with a box open, or one rv can't tell: the person's.
            if helpers.needPerson.isEmpty == false {
                needs.append(KeeperItem(
                    check: "box-helper-open", words: "A box helper from an older rv has a box open", heal: nil))
            }
        }
        // 19 Dec (box-ending design, choice 8): box VMs an earlier rv left
        // on are rv's to tidy, with one history line.
        if model.vmsLeftOn.isEmpty == false {
            let count = model.vmsLeftOn.count == 1 ? "A box VM" : "\(model.vmsLeftOn.count) box VMs"
            heals.append(KeeperItem(
                check: "box-vm-left-on", words: "\(count) from an earlier rv stayed on with nobody in it",
                heal: .stopVMs(model.vmsLeftOn)))
        }
        for check in model.checks {
            if let action = check.action, mayHeal(action, tier: check.tier) {
                heals.append(KeeperItem(check: safeID(check.id), words: "Judge wasn't answering", heal: .restartJudge))
            } else if check.severity == .fail {
                needs.append(KeeperItem(check: safeID(check.id), words: safeWords(check.what), heal: nil))
            }
        }
        for volume in stranded {
            heals.append(KeeperItem(
                check: "box-volume-stranded", words: "A box volume was left mounted with no box",
                heal: volume.restoresOnStart ? nil : .detachVolume(device: volume.device)))
        }
        if testLeftovers > 0 {
            heals.append(KeeperItem(
                check: "box-test-leftovers", words: "rv's own tests left box folders behind",
                heal: .clearTestLeftovers(count: testLeftovers)))
        }
        switch model.packs.registry {
        case .broken:
            needs.append(KeeperItem(check: "rules-load", words: "rv's rules didn't load", heal: nil))
        case .ready where model.packs.missingDayOne.isEmpty == false:
            needs.append(KeeperItem(check: "rules-off", words: "Day-one rules are off", heal: nil))
        case .ready:
            break
        }
        if model.config == .unreadable {
            needs.append(KeeperItem(check: "settings-unreadable", words: "rv can't read its settings", heal: nil))
        }
        for problem in model.problems where problem.severity == .fail {
            needs.append(KeeperItem(check: safeID(problem.id), words: safeWords(problem.summary), heal: nil))
        }
        // One story per check.
        var seen: Set<String> = []
        return (heals + needs).filter { seen.insert($0.check).inserted }
    }

    /// A check id in the history's closed vocabulary.
    static func safeID(_ id: String) -> String {
        let mapped = String(id.lowercased().map { character -> Character in
            character.isASCII && (character.isLetter || character.isNumber || character == "." || character == "_")
                ? character : "-"
        }.prefix(48))
        return DoctorHistoryEvent.checkIsSafe(mapped) ? mapped : "doctor-check"
    }

    /// Doctor's words when they hold no path or shell text, else plain ones.
    static func safeWords(_ words: String) -> String {
        DoctorHistoryEvent.wordsAreSafe(words) ? words : "rv found a problem it can't fix alone"
    }
}

/// What one heal did.
enum KeeperOutcome: Equatable, Sendable {
    case healed
    /// It didn't finish: `why` goes after the broke words.
    case failed(String)
    /// Out of time this run; the next run tries again. Nothing is written.
    case skipped
}

/// The history the keeper writes for a run. Pure.
enum KeeperHistory {
    /// The events for `results` against `history`: a heal writes `broke`
    /// (unless its story is already open) and `healed`; a failed heal or a
    /// need writes `needs-you`, at most once per check per day while its
    /// story is open. An open story that waits on the person and whose
    /// check is no longer found is closed as fixed by the person.
    static func events(
        _ results: [(KeeperItem, KeeperOutcome?)], history: [DoctorHistoryEvent], now: Int64,
        sameDay: (Int64, Int64) -> Bool
    ) -> [DoctorHistoryEvent] {
        let stories = DoctorHistoryStories.stories(history)
        var open: [String: DoctorHistoryStory] = [:]
        for story in stories where story.closed == nil { open[story.check] = story }
        var out: [DoctorHistoryEvent] = []
        for (item, outcome) in results {
            let story = open[item.check]
            switch outcome {
            case .skipped:
                continue
            case .healed:
                if story == nil {
                    out.append(DoctorHistoryEvent(at: now, kind: .broke, check: item.check, words: item.words))
                }
                if let heal = item.heal {
                    out.append(DoctorHistoryEvent(at: now, kind: .healed, check: item.check, words: heal.healedWords))
                }
            case .failed, .none:
                var words = item.words
                if case .failed(let why) = outcome {
                    let joined = item.words + " · " + KeeperPlan.safeWords(why)
                    if DoctorHistoryEvent.wordsAreSafe(joined) { words = joined }
                }
                let lastAsk = history.last { $0.check == item.check && $0.kind == .needsYou }
                if story != nil, let lastAsk, sameDay(lastAsk.at, now) { continue }
                out.append(DoctorHistoryEvent(at: now, kind: .needsYou, check: item.check, words: words))
            }
        }
        let found = Set(results.map(\.0.check))
        for story in stories where story.closed == nil && story.waits && found.contains(story.check) == false {
            out.append(DoctorHistoryEvent(at: now, kind: .fixedByYou, check: story.check, words: "No longer found"))
        }
        return out
    }

    /// The events `rv doctor` writes once the person's yes fixed things:
    /// for each check found before and gone after, `broke` (unless its
    /// story is open) and `fixed-by-you`.
    static func fixedByYou(
        before: [KeeperItem], after: [KeeperItem], history: [DoctorHistoryEvent], now: Int64
    ) -> [DoctorHistoryEvent] {
        let open = Set(DoctorHistoryStories.stories(history).filter { $0.closed == nil }.map(\.check))
        let still = Set(after.map(\.check))
        var out: [DoctorHistoryEvent] = []
        for item in before where still.contains(item.check) == false {
            if open.contains(item.check) == false {
                out.append(DoctorHistoryEvent(at: now, kind: .broke, check: item.check, words: item.words))
            }
            let words = item.heal.map { "rv doctor " + DoctorHistoryRenderer.lowerFirst($0.healedWords) }
                ?? "Fixed with rv doctor"
            out.append(DoctorHistoryEvent(
                at: now, kind: .fixedByYou, check: item.check,
                words: DoctorHistoryEvent.wordsAreSafe(words) ? words : "Fixed with rv doctor"))
        }
        return out
    }
}
