import Foundation

extension BoxStartFailureNote {
    /// The note the box of `project` left at or after `since`, read from
    /// `home`'s rv state (``MicroVMHelper/stateRoot(home:guest:)``).
    public static func read(home: String, project: String, since: Date) -> String? {
        guard home.hasPrefix("/"), let id = BoxProjectIdentity.id(forCanonicalProject: project) else { return nil }
        let layout = BoxProjectVMLayout(stateRoot: MicroVMHelper.stateRoot(home: home, guest: .linux), project: id)
        return read(directory: layout.directory, since: since)
    }
}
