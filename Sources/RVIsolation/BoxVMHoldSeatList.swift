import Foundation

extension BoxVMHold {
    /// The hold's seat list is not there at all. A hold from an rv before
    /// 19 Dec deleted it when its last agent left (newer holds keep an
    /// empty list until they stop), so `rv box close` reads a missing list,
    /// with no box helper for the folder, as nobody in it. False when the
    /// hold names no root or folder.
    package func seatListMissing(workspace: String) -> Bool {
        guard let root, let id = BoxProjectIdentity.id(forCanonicalProject: workspace) else { return false }
        return FileManager.default.fileExists(atPath: BoxProjectVMLayout(stateRoot: root, project: id).seatRoster) == false
    }
}
