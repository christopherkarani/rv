/// The two views of rv term, in tab order. The number is the key that
/// opens the view; the deep-link name is what `rv term --view` and the
/// menu bar app pass.
///
/// v5c cut v5b's six views to three: Watched is Stream's would-stop
/// filter, Week is `rv week`, Posture is the console (and `rv report`).
/// The plain stop (18 Dec) cut Needs you: rv asks nothing in the free
/// product, so a stop is a red line in Stream with its card under it.
public enum TermView: Int, CaseIterable, Equatable, Hashable, Sendable {
    case glance = 1
    case stream

    /// The digit key that opens this view, 1...2.
    public var number: Int { rawValue }

    /// Tab label.
    public var title: String {
        switch self {
        case .glance: "Glance"
        case .stream: "Stream"
        }
    }

    /// `rv term --view <name>`.
    public var deepLinkName: String {
        switch self {
        case .glance: "glance"
        case .stream: "stream"
        }
    }

    public init?(number: Int) {
        self.init(rawValue: number)
    }

    /// Case-insensitive. `watched` (a v5b view) and `needs-you` (cut with
    /// the plain stop) open Stream, where the stops live. `week` and
    /// `posture` are not views: the command prints `rv week` or `rv report`
    /// for them.
    public init?(deepLinkName: String) {
        let key = deepLinkName.lowercased().filter { $0 != "-" && $0 != "_" }
        if key == "watched" || key == "needsyou" {
            self = .stream
            return
        }
        guard let view = Self.allCases.first(where: { $0.deepLinkName.filter { $0 != "-" } == key }) else {
            return nil
        }
        self = view
    }
}
