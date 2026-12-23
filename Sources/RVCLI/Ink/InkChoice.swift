#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVTheme

/// One question answered on its own line, in rv ink:
///
///     Keep all 9?  Yes  let me pick · no
///
/// The answer under the cursor is bold, the rest grey. ← → (or tab) move,
/// ⏎ takes it, a letter jumps to the answer it starts, Esc is the last
/// answer, which always means no. Only where `InkPicker.available` is true.
struct InkChoice {
    let ink: Ink
    var question: String
    var answers: [String]
    /// What the line opens with: two spaces, or a bar.
    var lead = "  "

    enum Key: Equatable { case left, right, enter, cancel, letter(Character), other }

    /// The line with `selected` in bold.
    func line(selected: Int) -> String {
        var text = lead + question + "  "
        for (index, answer) in answers.enumerated() {
            if index == 1 { text += "  " } else if index > 1 { text += ink.detail(" · ") }
            text += index == selected ? ink.name(answer) : ink.detail(answer)
        }
        return text
    }

    /// The next selection, or the answer when the key settles it.
    func apply(_ key: Key, selected: Int) -> (selected: Int, answered: Bool) {
        switch key {
        case .left: ((selected + answers.count - 1) % answers.count, false)
        case .right: ((selected + 1) % answers.count, false)
        case .enter: (selected, true)
        case .cancel: (answers.count - 1, true)
        case .letter(let letter):
            (answers.firstIndex { $0.lowercased().hasPrefix(String(letter).lowercased()) } ?? selected, false)
        case .other: (selected, false)
        }
    }

    static func key(_ bytes: [UInt8]) -> Key {
        switch bytes {
        case [27, 91, 68], [27, 79, 68]: return .left
        case [27, 91, 67], [27, 79, 67], [9]: return .right
        case [13], [10]: return .enter
        case [27], [3], [4]: return .cancel
        default:
            guard bytes.count == 1, let byte = bytes.first, byte > 32, byte < 127 else { return .other }
            return .letter(Character(UnicodeScalar(byte)))
        }
    }

    /// Asks on this terminal. The line stays, showing the answer taken; Esc
    /// takes the last answer.
    func ask() -> Int { settle(cancelling: answers.count - 1) ?? max(0, answers.count - 1) }

    /// `ask`, where leaving with Esc is no answer at all.
    func choose() -> Int? { settle(cancelling: nil) }

    private func settle(cancelling: Int?) -> Int? {
        var original = termios()
        guard answers.isEmpty == false, tcgetattr(STDIN_FILENO, &original) == 0 else { return nil }
        var raw = original
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
        MCPTerminalPicker.setControl(&raw, VMIN, 1)
        MCPTerminalPicker.setControl(&raw, VTIME, 0)
        guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else { return nil }
        defer { _ = tcsetattr(STDIN_FILENO, TCSANOW, &original) }
        let write: (String) -> Void = { FileHandle.standardOutput.write(Data($0.utf8)) }
        write("\u{1B}[?25l")
        defer { write("\u{1B}[?25h") }
        var state = (selected: 0, answered: false)
        while true {
            write("\r\u{1B}[2K" + line(selected: state.selected))
            guard state.answered == false else { break }
            var buffer = [UInt8](repeating: 0, count: 16)
            let count = read(STDIN_FILENO, &buffer, buffer.count)
            let key = count > 0 ? Self.key(Array(buffer.prefix(count))) : .cancel
            if key == .cancel, cancelling == nil {
                write("\n")
                return nil
            }
            state = apply(key, selected: state.selected)
        }
        write("\n")
        return state.selected
    }
}
