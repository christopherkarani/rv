import Foundation
import RVTheme

/// One short answer typed on its own line, in rv ink:
///
///     Where is it used?  api.acme.com  enter for only you
///
/// What is typed is bold, the hint after it grey. ⏎ takes it, Esc leaves.
/// Only where `InkPicker.available` is true.
struct InkField {
    let ink: Ink
    var question: String
    /// Grey, after what is typed.
    var hint = ""
    /// The question's column, so a few fields line up.
    var column = 19
    /// Why an answer can't be used, or nil when it can.
    var refuses: @Sendable (String) -> String? = { _ in nil }

    enum Outcome: Equatable { case keepGoing, answered, left }

    struct State: Equatable {
        var text = ""
        /// Why the last ⏎ was not taken.
        var why: String?

        mutating func apply(_ bytes: [UInt8], refuses: (String) -> String?) -> Outcome {
            if bytes == [27] || bytes == [3] || bytes == [4] { return .left }
            // An arrow key or another sequence is not an answer.
            if bytes.first == 27 { return .keepGoing }
            for byte in bytes {
                why = nil
                switch byte {
                case 13, 10:
                    text = text.trimmingCharacters(in: .whitespaces)
                    why = refuses(text)
                    return why == nil ? .answered : .keepGoing
                case 127, 8: if text.isEmpty == false { text.removeLast() }
                case 21: text = ""
                case 32...126: if text.count < 200 { text.append(Character(UnicodeScalar(byte))) }
                default: continue
                }
            }
            return .keepGoing
        }
    }

    func line(_ state: State, done: Bool = false) -> String {
        let hint = state.why.map { ink.warn($0) } ?? (done && state.text.isEmpty == false || hint.isEmpty ? "" : ink.detail(hint))
        let lead = "  " + MCPGlance.pad(question, column)
        guard hint.isEmpty == false else { return lead + ink.name(state.text) }
        return lead + (state.text.isEmpty ? "" : ink.name(state.text) + "  ") + hint
    }

    /// Asks on this terminal. The line stays, showing the answer. Nil when
    /// the person left.
    func ask() -> String? {
        let write: (String) -> Void = { FileHandle.standardOutput.write(Data($0.utf8)) }
        var state = State()
        let answered = InkRaw.hold(.untilAKey) {
            while true {
                write("\r\u{1B}[2K" + line(state))
                // The cursor sits where the next letter goes.
                write("\r\u{1B}[\(2 + max(column, question.count) + state.text.count)C")
                switch state.apply(InkRaw.read(), refuses: refuses) {
                case .keepGoing: continue
                case .answered: return true
                case .left: return false
                }
            }
        } ?? false
        write("\r\u{1B}[2K" + line(state, done: true) + "\n")
        return answered ? state.text : nil
    }
}
