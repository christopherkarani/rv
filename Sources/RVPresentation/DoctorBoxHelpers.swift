import RVDomain

/// One running box helper as doctor shows it.
public struct DoctorBoxHelper: Equatable, Sendable {
    /// What the scan read, start time included: the stop re-checks it.
    public var facts: BoxHelperFacts
    /// Its project folder, home-relative (`rv_test`); nil when unknown.
    public var place: String?
    /// The day it started (`9 Dec`), only when that is not today.
    public var since: String?

    public init(facts: BoxHelperFacts, place: String? = nil, since: String? = nil) {
        self.facts = facts
        self.place = place
        self.since = since
    }

    public var pid: Int32 { facts.pid }

    /// `pid 30590 (rv_test)`, `pid 60269 (rv_test, from 9 Dec)`, `pid 7`.
    public var label: String {
        let notes = [place, since.map { "from \($0)" }].compactMap { $0 }
        return notes.isEmpty ? "pid \(pid)" : "pid \(pid) (\(notes.joined(separator: ", ")))"
    }

    /// Stale, but something may run in it: the person closes it.
    public var needsPerson: Bool { facts.verdict.isStale && facts.attached != false }
}

/// Running box helpers, when doctor looked.
public enum DoctorBoxHelpersView: Equatable, Sendable {
    /// No box helpers on this platform.
    case notApplicable
    /// The scan could not run; never a fix target and never "healthy".
    case unknown(String)
    /// Every helper found, and how many processes could not be read.
    case checked([DoctorBoxHelper], unreadable: Int)

    public var helpers: [DoctorBoxHelper] {
        guard case .checked(let helpers, _) = self else { return [] }
        return helpers
    }

    /// Helpers rv won't trust.
    public var stale: [DoctorBoxHelper] { helpers.filter { $0.facts.verdict.isStale } }

    /// Stale with nothing attached: what one yes stops.
    public var stoppable: [DoctorBoxHelper] { helpers.filter { $0.facts.isBatchStoppable } }

    /// Stale with an agent attached, or attachment unknown.
    public var needPerson: [DoctorBoxHelper] { helpers.filter(\.needsPerson) }
}

/// The words for stale box helpers, shared by `rv doctor` and a refused
/// `rv box` / `rv claude` start.
public enum BoxHelperWords {
    /// `1 box helper is` / `2 box helpers are`.
    public static func helpers(_ count: Int) -> String {
        count == 1 ? "1 box helper is" : "\(count) box helpers are"
    }

    /// `2 box helpers are still running an older rv`.
    public static func stillRunning(_ count: Int) -> String {
        "\(helpers(count)) still running an older rv"
    }

    /// `pid 1 (a)`, `pid 1 (a) and pid 2 (b)`, `pid 1, pid 2 and pid 3`.
    public static func list(_ labels: [String]) -> String {
        guard let last = labels.last else { return "" }
        return labels.count == 1 ? last : labels.dropLast().joined(separator: ", ") + " and " + last
    }

    /// Why rv won't trust them, and that no password is needed.
    public static func why(_ helpers: [DoctorBoxHelper]) -> String {
        let one = helpers.count == 1
        let updated = helpers.contains { helper in
            if case .stale(let reasons) = helper.facts.verdict {
                return reasons.contains(.replaced) || reasons.contains(.signatureInvalid)
            }
            return false
        }
        let cause = updated
            ? "The update replaced \(one ? "its" : "their") files, so rv can't trust \(one ? "it" : "them")."
            : "\(one ? "It comes" : "They come") from another rv install, so rv can't trust \(one ? "it" : "them")."
        return "\(list(helpers.map(\.label))). \(cause) No password needed."
    }

    /// `rv_test's box`, `the boxes in rv_test and site`, `2 boxes`.
    public static func boxes(_ helpers: [DoctorBoxHelper]) -> String {
        let places = helpers.compactMap(\.place)
        guard places.count == helpers.count, places.isEmpty == false else {
            return helpers.count == 1 ? "the box" : "\(helpers.count) boxes"
        }
        return places.count == 1 ? "\(places[0])'s box" : "the boxes in \(list(places))"
    }

    /// The question for helpers with an agent in them (the approved doctor
    /// mockup): `Close rv_test's box (its files are kept) and stop the old
    /// helper?`.
    public static func closeQuestion(_ helpers: [DoctorBoxHelper]) -> String {
        let one = helpers.count == 1
        return "Close \(boxes(helpers)) (\(one ? "its" : "their") files are kept) and stop the old "
            + (one ? "helper?" : "helpers?")
    }

    /// `Turn off rv_test's box VM? If anyone is in it, they stop; its files stay`.
    public static func closeVMQuestion(_ places: [String]) -> String {
        let one = places.count == 1
        return "Turn off " + (one ? "\(places[0])'s box VM?" : "the box VMs of \(list(places))?")
            + " If anyone is in " + (one ? "it, they stop; its files stay" : "them, they stop; their files stay")
    }

    /// `Stop 2 old box helpers`.
    public static func stopAction(_ count: Int) -> String {
        count == 1 ? "Stop 1 old box helper" : "Stop \(count) old box helpers"
    }

    /// `Stopped 2 old box helpers · rv_test's files kept`.
    public static func stopped(_ count: Int, places: [String]) -> String {
        var seen: [String] = []
        for place in places where seen.contains(place) == false { seen.append(place) }
        let kept = switch seen.count {
        case 1: "\(seen[0])'s files kept"
        case 2: "\(seen[0])'s and \(seen[1])'s files kept"
        default: count == 1 ? "its files kept" : "their files kept"
        }
        return "Stopped \(count == 1 ? "1 old box helper" : "\(count) old box helpers") · \(kept)"
    }

    /// The spinner while a yes to closing runs: `Closing rv_test's box`.
    public static func closing(_ helpers: [DoctorBoxHelper]) -> String {
        "Closing \(boxes(helpers))"
    }

    /// After it: `Closed rv_test's box · its changes are kept for review`.
    public static func closed(_ helpers: [DoctorBoxHelper]) -> String {
        "Closed \(boxes(helpers)) · \(helpers.count == 1 ? "its" : "their") changes are kept for review"
    }

    /// Text wrapped to `width` columns on spaces.
    public static func wrap(_ text: String, width: Int) -> [String] {
        var lines: [String] = []
        var line = ""
        for word in text.split(separator: " ") {
            if line.isEmpty {
                line = String(word)
            } else if line.count + 1 + word.count <= width {
                line += " " + word
            } else {
                lines.append(line)
                line = String(word)
            }
        }
        if line.isEmpty == false { lines.append(line) }
        return lines
    }
}
