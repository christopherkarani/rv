import Foundation
import RVHistory
import RVIsolationCore

/// rvd's side of the first save (C5): when a decision row is the first
/// real stop, claim `first-save.json` and say so once. Runs on the
/// recorder's detached task, never on the hook reply's path.
package enum FirstSaveNotice {
    /// Claims the first save for `record` when it qualifies and none exists
    /// yet; posts the one notification when this call made the claim.
    @discardableResult
    package static func consider(
        _ record: DecisionRecord, configDirectory: URL,
        post: (String) -> Void = DesktopNotice.post
    ) -> Bool {
        guard let save = FirstSaveRecord(record) else { return false }
        let store = FirstSaveStore(configDirectory: configDirectory)
        // Cheap check first: after the first save every stop ends here.
        guard FileManager.default.fileExists(atPath: store.fileURL.path) == false else { return false }
        guard store.claim(save) else { return false }
        post(save.notificationText)
        return true
    }
}
