/// A quick no for paths no rule can match, read from the path's bytes. Built
/// from the rules themselves: a rule matches only a path that holds the
/// rule's names as whole components in a row, or a component that starts
/// with `.env.`. It says no only when it has seen that none is there. A path
/// or a rule it cannot read that plainly goes to the rules: a byte outside
/// ASCII (Unicode folds and compares in its own ways), an empty component
/// inside the path, or a rule with an empty, slashed or non-ASCII name.
struct SecretPathGate: Sendable {
    /// Each rule's components joined by `/`, in lower case, listed under
    /// their first byte. ASCII case never counts here, so one table serves
    /// file systems that ignore it and those that do not.
    private var runs = [[[UInt8]]](repeating: [], count: 128)
    private var asksRulesAlways = false

    init(_ rules: [SecretPathRule]) {
        for rule in rules {
            switch rule.kind {
            case .basename(let name): add([name])
            case .envVariant: add([".env."])
            case .homeSuffix(let parts), .hostAuth(let parts): add(parts)
            }
        }
    }

    private mutating func add(_ parts: [String]) {
        let isPlain = parts.allSatisfy { part in
            part.isEmpty == false && part.utf8.allSatisfy { $0 < 0x80 && $0 != Self.slash }
        }
        guard isPlain, let first = parts.first?.utf8.first else {
            asksRulesAlways = true
            return
        }
        let run = parts.joined(separator: "/").utf8.map(Self.lowered)
        if runs[Int(Self.lowered(first))].contains(run) == false { runs[Int(Self.lowered(first))].append(run) }
    }

    /// False only when no rule matches `path`. True says nothing.
    func mayMatch(_ path: String) -> Bool {
        if asksRulesAlways { return true }
        let bytes = Array(path.utf8)
        var startsComponent = true
        for index in bytes.indices {
            let byte = bytes[index]
            guard byte < 0x80 else { return true }
            guard byte != Self.slash else {
                if startsComponent, index > 0 { return true }
                startsComponent = true
                continue
            }
            guard startsComponent else { continue }
            startsComponent = false
            for run in runs[Int(Self.lowered(byte))] where Self.holds(bytes, at: index, run) { return true }
        }
        return false
    }

    /// Whether `run` stands at `start`, whole components of it, or as the
    /// start of a component when it ends in a dot (`.env.`).
    private static func holds(_ bytes: [UInt8], at start: Int, _ run: [UInt8]) -> Bool {
        let end = start + run.count
        guard end <= bytes.count else { return false }
        for offset in run.indices where lowered(bytes[start + offset]) != run[offset] { return false }
        return end == bytes.count || bytes[end] == slash || run.last == UInt8(ascii: ".")
    }

    private static let slash = UInt8(ascii: "/")

    private static func lowered(_ byte: UInt8) -> UInt8 {
        byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z") ? byte | 0x20 : byte
    }
}
