#if canImport(AppKit)
import AppKit
import Foundation

/// macOS only: the general pasteboard. The value is read as plain text;
/// `wipe` clears the pasteboard only while its text is still that value
/// and nothing was copied since the read (`changeCount`).
extension KeepClipboard {
    static var pasteboard: KeepClipboard {
        let stamp = PasteboardStamp()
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
                guard board.changeCount == stamp.get(), let text = board.string(forType: .string) else { return false }
                var data = Data(text.utf8)
                while let last = data.last, last == 10 || last == 13 { data.removeLast() }
                guard data == value.bytes else { return false }
                board.clearContents()
                return true
            })
    }
}

/// The pasteboard's `changeCount` at the read.
private final class PasteboardStamp: @unchecked Sendable {
    private let lock = NSLock()
    private var count = -1

    func set(_ value: Int) {
        lock.lock()
        count = value
        lock.unlock()
    }

    func get() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}
#endif
