import Foundation

extension BoxStartFailureNote {
    /// The note the box of `project` left at or after `since`, read from
    /// `home`'s rv state (``MicroVMHelper/stateRoot(home:guest:)``).
    public static func read(home: String, project: String, since: Date) -> String? {
        guard home.hasPrefix("/") else { return nil }
        return read(stateRoot: MicroVMHelper.stateRoot(home: home, guest: .linux), project: project, since: since)
    }

    /// As above, from the folder the box's VM is in.
    package static func read(stateRoot: String, project: String, since: Date) -> String? {
        guard let id = BoxProjectIdentity.id(forCanonicalProject: project) else { return nil }
        return read(directory: BoxProjectVMLayout(stateRoot: stateRoot, project: id).directory, since: since)
    }
}
