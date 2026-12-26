#if canImport(AppKit)
import AppKit
import Foundation
import RVDomain

/// macOS only: the general pasteboard. The value is read as plain text;
/// `wipe` clears the pasteboard only while its text is still that value
/// and nothing was copied since the read (`changeCount`).
extension KeepClipboard {
    static var pasteboard: KeepClipboard {
        // The pasteboard's `changeCount` at the read.
        let stamp = Locked(-1)
        return KeepClipboard(
            read: {
                let board = NSPasteboard.general
                stamp.set(board.changeCount)
                guard let text = board.string(forType: .string) else { return .empty }
                var data = Data(text.utf8)
                while let last = data.last, last == 10 || last == 13 { data.removeLast() }
                return data.isEmpty ? .empty : .value(FoundKeyValue(bytes: data))
            },
            wipe: { value in
                let board = NSPasteboard.general
                guard board.changeCount == stamp.value, let text = board.string(forType: .string) else { return false }
                var data = Data(text.utf8)
                while let last = data.last, last == 10 || last == 13 { data.removeLast() }
                guard data == value.bytes else { return false }
                board.clearContents()
                return true
            },
            stamp: { NSPasteboard.general.changeCount },
            write: { value in
                guard let text = String(data: value.bytes, encoding: .utf8) else { return false }
                let board = NSPasteboard.general
                board.clearContents()
                // Clipboard managers that keep a history leave these out of it.
                for mark in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"] {
                    board.setString("", forType: NSPasteboard.PasteboardType(mark))
                }
                return board.setString(text, forType: .string)
            })
    }
}
#endif
