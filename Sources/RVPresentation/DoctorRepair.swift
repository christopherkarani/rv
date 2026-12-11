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
