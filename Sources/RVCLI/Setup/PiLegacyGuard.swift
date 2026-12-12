import Foundation

/// rv's single-file Pi guard from before the rv package
/// (`~/.pi/agent/extensions/rv-guard.ts`). Setup and uninstall remove it
/// only when it is rv's: every version spawned `rv hook --host pi`
/// through `["hook", "--host", …]` and carried the rv decision renderer.
enum PiLegacyGuard {
    static func isRVs(_ data: Data?) -> Bool {
        guard let data, let text = String(data: data, encoding: .utf8) else { return false }
        return text.contains("[\"hook\", \"--host\"") && text.contains("rv-decision")
    }
}
