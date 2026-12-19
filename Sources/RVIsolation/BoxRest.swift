/// Resting boxes (19 Dec 2026, "Lighter rv boxes" item 3): a box whose
/// agents are all waiting on the person pauses its VM, and the first key
/// in any of its tabs wakes it with no message.
///
/// A box rests only when, for ``quietSeconds``:
/// - no key, paste, resize or signal reached any of its agents,
/// - no agent printed anything (a working agent's spinner prints),
/// - no byte crossed any of its ports (published or forwarded dev servers,
///   and rv's own relays), and
/// - the guest's programs used under ``busyShareOfCore`` of one core over
///   the readings taken in that time (a test run or build with no output).
///
/// Anything that cannot be read (no reading, a counter that went back)
/// keeps the box awake: resting is a saving, never a risk to work.
///
/// Compiled into two modules like `BoxProjectVM.swift`:
/// `Packages/rv-microvm/Sources/RVMicroVMCore/BoxRest.swift` is a symlink
/// to this file. Keep it pure: no imports, no I/O, no clock reads.
package enum BoxRest {
    /// How long a box is quiet before it rests.
    package static let quietSeconds: Double = 300
    /// The guest's CPU over the quiet time must stay under this share of
    /// one core. An agent at its prompt uses well under 1%.
    package static let busyShareOfCore: Double = 0.03
    /// The readings must cover at least this much of the quiet time.
    package static let minimumWindowSeconds: Double = 240
    /// How often the holder reads the guest's CPU and memory while awake.
    package static let readingSeconds: Double = 60

    /// The guest's CPU counter at one moment on the holder's clock.
    package struct CPUReading: Equatable, Sendable {
        package var at: Double
        /// Total CPU time the guest's programs used, in microseconds.
        package var usedMicros: UInt64

        package init(at: Double, usedMicros: UInt64) {
            self.at = at
            self.usedMicros = usedMicros
        }
    }

    /// What the holder knows when a reading comes in.
    package struct Look: Equatable, Sendable {
        /// Agents in the box (attached or stepped away).
        package var agents: Int
        /// A VM is up and not starting, stopping or already resting.
        package var awake: Bool
        /// The last key, output or port byte, on the holder's clock.
        package var lastActivity: Double
        /// CPU readings, oldest first.
        package var readings: [CPUReading]

        package init(agents: Int, awake: Bool, lastActivity: Double, readings: [CPUReading]) {
            self.agents = agents
            self.awake = awake
            self.lastActivity = lastActivity
            self.readings = readings
        }
    }

    /// Whether the box rests now.
    package static func shouldRest(_ look: Look, now: Double) -> Bool {
        guard look.agents > 0, look.awake, now - look.lastActivity >= quietSeconds else { return false }
        // Only readings taken after the last activity speak for the quiet.
        let quiet = look.readings.filter { $0.at >= look.lastActivity && $0.at <= now }
        guard let first = quiet.first, let last = quiet.last else { return false }
        let window = last.at - first.at
        guard window >= minimumWindowSeconds, last.usedMicros >= first.usedMicros else { return false }
        // Each step too: a counter that went back is a different guest.
        for (earlier, later) in zip(quiet, quiet.dropFirst()) where later.usedMicros < earlier.usedMicros {
            return false
        }
        let used = Double(last.usedMicros - first.usedMicros) / 1_000_000
        return used / window < busyShareOfCore
    }

    /// The readings worth keeping: those inside the longest window a
    /// decision can use, so the list never grows.
    package static func kept(_ readings: [CPUReading], now: Double) -> [CPUReading] {
        readings.filter { now - $0.at <= quietSeconds + 2 * readingSeconds }
    }
}

// MARK: - The list's words

package enum BoxRestLines {
    /// The word `rv box list` uses for a resting box.
    package static let word = "resting"
    /// The dim mark in front of a resting row.
    package static let mark = "☾"
    /// The hint under a list that has a resting box.
    package static let hint = "resting boxes use no CPU · any key in their tab wakes them"
}

// MARK: - rv term and rv undo while a box rests

extension BoxRest {
    /// Whether a resting box may answer `verb` from the answer it gave
    /// while awake, after its last activity (nothing in a paused guest can
    /// have changed since). rv term asks every few seconds: those reads
    /// must not wake the box. Anything that changes the tree wakes it.
    package static func answersFromCache(_ verb: BoxTurnVerb) -> Bool {
        switch verb {
        case .list, .now, .log, .runs, .steps, .diff, .stat, .preview: true
        case .undo, .start, .restore, .rewind, .redo: false
        }
    }

    /// How many recent answers a holder keeps for that.
    package static let cachedAnswers = 32
}
