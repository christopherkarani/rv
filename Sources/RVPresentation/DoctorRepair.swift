import Foundation
import RVDomain

/// What `rv doctor` can fix by itself, at a terminal, after one yes
/// (second CLI cut: doctor fixes what it finds). Only the two repairs that
/// add oversight back: `rv setup` (rv-owned hooks and the service) and
/// `rv service restart`. Anything that would replace a file rv does not
/// own (`setup --force` over an occupied host) or needs a judgment stays a
/// printed fix.
public enum DoctorRepair: String, Equatable, Sendable {
    case setup
    case restart

    /// The words after `rv` this repair runs.
    public var words: [String] {
        switch self {
        case .setup: ["setup"]
        case .restart: ["service", "restart"]
        }
    }

    /// `rv setup`, `rv service restart`.
    public var command: String { ([CommandVocabulary.program] + words).joined(separator: " ") }

    /// The repair for `model`, or nil when doctor found nothing it can
    /// fix itself. Setup wins over a restart: it installs and starts rvd.
    public static func plan(_ model: DoctorViewModel) -> DoctorRepair? {
        let hostNeedsSetup = model.hosts.contains { $0.state == .absentFile || $0.state == .broken }
        if model.service.state == .notInstalled || hostNeedsSetup { return .setup }
        switch model.service.state {
        case .down, .skew: return .restart
        case .running, .notInstalled: return nil
        }
    }

    /// The question, on one line: `Fix it now? rv runs rv setup [Y/n] `.
    public var question: String { "Fix it now? rv runs \(command) [Y/n] " }

    /// Enter, `y` and `yes` say yes; anything else, and no answer, no.
    public static func accepts(_ answer: String?) -> Bool {
        guard let answer else { return false }
        let word = answer.trimmingCharacters(in: .whitespaces).lowercased()
        return word.isEmpty || word == "y" || word == "yes"
    }
}

/// Everything one yes fixes: the service repair, and stopping the stale
/// box helpers that have nothing attached. A stale helper with an agent
/// in it (or one rv could not tell) is never in the batch: the person
/// closes it. Nothing here deletes a file; a stopped helper's box keeps
/// its folders and saved work, and the next start recovers it.
public struct DoctorRepairPlan: Equatable, Sendable {
    public var service: DoctorRepair?
    public var stopHelpers: [DoctorBoxHelper]
    /// The checks' own fixes (`DoctorMoreCheck.action`): the one-yes ones run
    /// with the rest after the one question; the password ones run
    /// together behind one admin prompt, after their list is shown.
    public var actions: [DoctorCheckAction] = []

    public init(service: DoctorRepair? = nil, stopHelpers: [DoctorBoxHelper] = [], actions: [DoctorCheckAction] = []) {
        self.service = service
        self.stopHelpers = stopHelpers
        self.actions = actions
    }

    /// The fixes one yes runs (no password).
    public var oneYes: [DoctorCheckAction] { actions.filter { $0.tier == .oneYes } }
    /// The fixes behind the one admin password prompt.
    public var admin: [DoctorCheckAction] { actions.filter { $0.tier == .password } }

    /// The plan for `model`, or nil when doctor can fix nothing itself.
    public static func plan(_ model: DoctorViewModel) -> DoctorRepairPlan? {
        let plan = DoctorRepairPlan(
            service: DoctorRepair.plan(model), stopHelpers: model.boxHelpers?.stoppable ?? [],
            actions: model.checks.compactMap(\.action))
        return plan.count == 0 && plan.admin.isEmpty ? nil : plan
    }

    /// How many fixes the one yes runs (the password fixes ask on their own).
    public var count: Int { (service == nil ? 0 : 1) + (stopHelpers.isEmpty ? 0 : 1) + oneYes.count }

    /// The question's words before `[Y/n]`, as plain text:
    /// `Fix it? rv runs rv setup`, `Fix it? Stop 2 old box helpers`,
    /// `Fix 2 now? rv runs rv setup, and Stop 2 old box helpers`.
    public var items: [String] {
        var items: [String] = []
        if let service { items.append("rv runs \(service.command)") }
        if stopHelpers.isEmpty == false { items.append(BoxHelperWords.stopAction(stopHelpers.count)) }
        items += oneYes.map(\.step)
        return items
    }
}
