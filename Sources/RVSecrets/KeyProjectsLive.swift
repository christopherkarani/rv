import Foundation
import RVHistory

/// `rv keys stripe live` and `rv keys stripe test`: whether agents in a
/// project get a key's live value. Live loosens, so it needs the owner's
/// word (`ChangeAuthority.owner`); test tightens. Each change is a
/// `config.changed` event (`keys.live`), written before the file.
extension KeyProjects {
    package static let liveSetting = "keys.live"

    package enum LiveWriteError: Error, Equatable {
        /// key-projects.json is there and cannot be read.
        case unreadable
        /// The audit log refused it, or nobody approved a loosening.
        case unrecorded(ConfigChangeUnrecorded)
        case unwritable
    }

    /// Agents in `root` get the live value of `base` (`on`), or the test
    /// one. Nothing is written or recorded when it is already so.
    package static func setLive(
        _ on: Bool, key base: String, in root: String, _ configDirectory: URL, now: Date = Date(),
        by authority: borrowing ChangeAuthority
    ) throws(LiveWriteError) {
        guard var projects = load(configDirectory) else { throw .unreadable }
        var noted = projects.projects[root] ?? Project(seen: now)
        let was = noted.live.contains(base)
        guard was != on else { return }
        noted.live.removeAll { $0 == base }
        if on { noted.live.append(base) }
        projects.projects[root] = noted
        let event = ConfigChangeAudit.setting(
            liveSetting, from: was ? "live" : "test", to: on ? "live" : "test",
            direction: on ? .loosening : .tightening,
            detail: ["key": base, "workspace": ConfigChangeAudit.redacted(root, configDirectory: configDirectory)],
            time: now)
        do {
            try ConfigChangeAudit.commit(event, by: authority, configDirectory: configDirectory) {
                guard save(projects, configDirectory) else { throw LiveWriteError.unwritable }
            }
        } catch let unrecorded as ConfigChangeUnrecorded {
            throw .unrecorded(unrecorded)
        } catch {
            throw .unwritable
        }
    }
}
