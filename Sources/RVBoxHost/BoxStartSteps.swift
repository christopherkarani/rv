import Foundation

/// One start's steps and how long each took, for holder.log:
/// `2026-12-23T16:40:31Z start claude: boot 21.4 s, seat 0.0 s, home 18.2 s, exec failed 5.1 s`.
struct BoxStartSteps {
    private let agent: String
    private let began = ContinuousClock.now
    private var last = ContinuousClock.now
    private var marks: [String] = []

    init(agent: String) { self.agent = agent }

    mutating func mark(_ step: String) {
        let now = ContinuousClock.now
        let seconds = Double((now - last).components.attoseconds) / 1e18 + Double((now - last).components.seconds)
        marks.append("\(step) \((seconds * 10).rounded() / 10) s")
        last = now
    }

    var line: String {
        let total = ContinuousClock.now - began
        let seconds = Double(total.components.seconds) + Double(total.components.attoseconds) / 1e18
        return "\(ISO8601DateFormatter().string(from: Date())) start \(agent): " + marks.joined(separator: ", ")
            + " (\((seconds * 10).rounded() / 10) s in the holder)"
    }
}
