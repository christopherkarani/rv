#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIsolation
import RVSecrets
import RVTheme

/// One look while rv waits for a key: what came in through the terminal,
/// if anything did, or that rv has waited long enough.
enum KeyArrival: Equatable, Sendable {
    case quiet
    case typed([UInt8])
    case ended
}

/// A key pasted or typed straight into the terminal while rv waits. Only
/// dots show.
struct KeyTyping: Equatable, Sendable {
    enum Outcome: Equatable {
        case keepGoing
        case take(String)
        case left
        /// Ctrl-C: the command ends, as it would anywhere else.
        case quit
    }

    private(set) var bytes: [UInt8] = []
    /// A pasted setup runs over several lines; a key never does.
    var takesLines = false

    /// A burst this long is a paste, and a paste needs no ⏎.
    private static let paste = 16

    mutating func apply(_ read: [UInt8]) -> Outcome {
        if read == [27] || read == [4] { return .left }
        if read == [3] { return .quit }
        var read = read
        for marker in [Array("\u{1B}[200~".utf8), Array("\u{1B}[201~".utf8)] {
            while let at = read.firstRange(of: marker) { read.removeSubrange(at) }
        }
        if read.first == 27 { return .keepGoing }
        for byte in read {
            switch byte {
            case 13 where takesLines && read.count >= Self.paste, 10 where takesLines && read.count >= Self.paste: bytes.append(10)
            case 13, 10: if bytes.isEmpty == false { return taken() }
            case 127, 8: if bytes.isEmpty == false { bytes.removeLast() }
            case 21: bytes = []
            case 0x20...0x7E: if bytes.count < SecretValue.maximumBytes { bytes.append(byte) }
            default: continue
            }
        }
        return read.count >= Self.paste ? taken() : .keepGoing
    }

    private mutating func taken() -> Outcome {
        let text = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        bytes = []
        return .take(text)
    }

    /// `••••••••  ⏎ to use it`, once something was typed.
    static func shown(_ count: Int, ink: Ink) -> String? {
        count == 0 ? nil : String(repeating: "•", count: min(count, 32)) + "  " + ink.detail("⏎ to use it")
    }
}

/// Waits for a key: copied anywhere on this Mac, or pasted here.
struct KeyWait {
    enum Verdict { case take, keepWaiting(String?) }
    enum End: Equatable {
        case taken(pasted: Bool)
        case left, quit, tooLong
    }

    var clipboard: KeepClipboard
    var next: @Sendable () -> KeyArrival
    /// `Copy the key there, or paste it here`.
    var words: String
    /// `esc to stop`.
    var under: String
    /// What a paste that is no use gets as its answer.
    var refusal = "That doesn't look like a key"
    /// See `KeyTyping.takesLines`.
    var takesLines = false

    /// Every value that arrives goes to `look`, with whether it was pasted
    /// here; `look` takes it or says why
    /// not in a line of its own; rv then goes on waiting. The step is left
    /// open when one was taken: the caller's next line ends it.
    func run(_ steps: inout InkSteps, stamp first: Int, look: (FoundKeyValue, _ pasted: Bool) -> Verdict) -> End {
        InkRaw.hold(.tenths(1)) { wait(&steps, stamp: first, look: look) } ?? wait(&steps, stamp: first, look: look)
    }

    private func wait(_ steps: inout InkSteps, stamp first: Int, look: (FoundKeyValue, _ pasted: Bool) -> Verdict) -> End {
        let typed = Locked(0)
        let ink = steps.ink, words = words, refusal = refusal
        func begin(_ steps: inout InkSteps) {
            steps.begin(live: { KeyTyping.shown(typed.value, ink: ink) ?? words }, under: under)
        }
        var typing = KeyTyping(), stamp = first
        typing.takesLines = takesLines
        begin(&steps)
        func offer(_ value: FoundKeyValue, _ steps: inout InkSteps, pasted: Bool) -> Bool {
            switch look(value, pasted) {
            case .take: return true
            // Something else was copied, which is the person's own business.
            case .keepWaiting(nil) where pasted == false: return false
            case .keepWaiting(let said):
                let why = said ?? refusal
                steps.finish { _ in .plain("  \(ink.warn(KeysBoard.triangle)) \(why)") }
                begin(&steps)
                return false
            }
        }
        while true {
            switch next() {
            case .ended:
                return .tooLong
            case .typed(let bytes):
                switch typing.apply(bytes) {
                case .left: return .left
                case .quit: return .quit
                case .take(let text):
                    typed.set(0)
                    if offer(FoundKeyValue(text), &steps, pasted: true) { return .taken(pasted: true) }
                case .keepGoing: typed.set(typing.bytes.count)
                }
            case .quiet:
                let now = clipboard.stamp()
                guard now != stamp else { continue }
                stamp = now
                if case .value(let value) = clipboard.read(), offer(value, &steps, pasted: false) { return .taken(pasted: false) }
            }
        }
    }

    /// The terminal and the clock: a look every tenth of a second, for ten
    /// minutes at most. Without a terminal to read it only watches the
    /// clipboard.
    static func live(limit: TimeInterval = 10 * 60) -> @Sendable () -> KeyArrival {
        let deadline = Date().addingTimeInterval(limit)
        return {
            guard Date() < deadline else { return .ended }
            guard isatty(STDIN_FILENO) == 1 else {
                Thread.sleep(forTimeInterval: 0.35)
                return .quiet
            }
            // `run` holds the terminal so a read waits a tenth of a second.
            var all = InkRaw.read()
            // A long paste comes in pieces.
            while all.isEmpty == false, all.count < SecretValue.maximumBytes {
                let more = InkRaw.read()
                if more.isEmpty { break }
                all += more
            }
            return all.isEmpty ? .quiet : .typed(all)
        }
    }
}
