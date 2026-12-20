#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain

/// How much of a project a box copies: every name but the folders no box
/// copy holds (``BoxGuestPlan/copySkippedFolders``, at any depth), what is
/// inside other checkouts (``BoxGuestPlan/isLinkedWorktreeMarker(_:)``) and
/// the volume's own bookkeeping at the top. Links are never followed and only
/// regular files count. Read before the copy, to warn about a huge one.
package struct BoxCopySize: Equatable, Sendable {
    package var bytes: UInt64
    package var files: Int
    /// False when the walk stopped at ``maxNames`` (or a folder could not
    /// be read): `bytes` is then a lower bound.
    package var complete: Bool

    package init(bytes: UInt64, files: Int, complete: Bool) {
        self.bytes = bytes
        self.files = files
        self.complete = complete
    }

    /// Names read before the size is taken as large enough to say.
    package static let maxNames = 400_000

    package static func measure(_ root: String, maxNames: Int = maxNames) -> BoxCopySize {
        var size = BoxCopySize(bytes: 0, files: 0, complete: true)
        var pending = [""]
        var seen = 0
        while let relative = pending.popLast() {
            let directory = relative.isEmpty ? root : root + "/" + relative
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
                size.complete = false
                continue
            }
            let listed = Set(names)
            // Another checkout inside the project: the copy holds the folder alone.
            if relative.isEmpty == false, BoxHomecomingScan.isLinkedWorktree(directory, listed: listed) { continue }
            for name in names {
                if BoxGuestPlan.skipsInCopy(
                    name, isDirectory: { BoxHomecomingScan.isRealDirectory(root + "/" + (relative.isEmpty ? name : relative + "/" + name)) },
                    hasSibling: listed.contains)
                {
                    continue
                }
                if relative.isEmpty, WorkspaceFilesystemMetadata.isBookkeepingName(name) { continue }
                seen += 1
                guard seen <= maxNames else {
                    size.complete = false
                    return size
                }
                let child = relative.isEmpty ? name : relative + "/" + name
                var info = stat()
                guard lstat(root + "/" + child, &info) == 0 else { continue }
                switch info.st_mode & S_IFMT {
                case S_IFREG:
                    size.bytes &+= UInt64(max(0, info.st_size))
                    size.files += 1
                case S_IFDIR:
                    pending.append(child)
                default:
                    break
                }
            }
        }
        return size
    }
}

/// Item 4: before rv copies a project into a box, a copy over
/// ``warnBytes`` (after the skipped folders) is said, with its size, and
/// asked about once at a terminal (default yes). Pure: the caller measures,
/// reads what the owner accepted before, and asks.
package enum BoxLargeCopy {
    /// 2 GB. A box copy is made at every start (the cage's copy of the
    /// folder, which also feeds the VM), at a few hundred MB/s for real
    /// trees of many small files: past 2 GB that is tens of seconds and as
    /// many GB of disk each time. The source of a real project, without
    /// its dependencies and build output, is well under that; the bound is
    /// also rv's existing ceiling for one `rv workspace upload`
    /// (`WorkspaceTransferLimits.standard`, 2 GiB).
    package static let warnBytes: UInt64 = 2_000_000_000

    package enum Decision: Equatable, Sendable {
        /// Small enough: say nothing.
        case proceed
        /// Say it and go on (no terminal to ask at, or asked before).
        case warn(String)
        /// Say it, then ask `question`; ``accepts(_:)`` reads the answer.
        case ask(warning: String, question: String)
    }

    /// `acceptedBytes`: the size the owner said yes to for this project
    /// before, if any. A copy that has since more than doubled asks again.
    package static func decide(_ size: BoxCopySize, isTerminal: Bool, acceptedBytes: UInt64?) -> Decision {
        guard size.bytes > warnBytes else { return .proceed }
        let warning = warningLine(size)
        if let acceptedBytes, size.bytes / 2 <= acceptedBytes { return .warn(warning) }
        guard isTerminal else { return .warn(warning) }
        return .ask(warning: warning, question: "Copy it into the box? [Y/n] ")
    }

    /// The default is yes: an empty line or `y`/`yes`. End of input (nil)
    /// or anything else is no, so a stray key never starts a 27 GB copy.
    package static func accepts(_ answer: String?) -> Bool {
        guard let answer else { return false }
        let word = answer.trimmingCharacters(in: .whitespaces).lowercased()
        return word.isEmpty || word == "y" || word == "yes"
    }

    package static func warningLine(_ size: BoxCopySize) -> String {
        let amount = BoxPreflight.bytes(size.bytes) + (size.complete ? "" : " or more")
        return "rv: this project is \(amount) to copy into its box, even without node_modules, .build, target "
            + "and other build folders; each start copies it, which takes a while and as much disk"
    }

    /// A size as the warning spells it (`27 GB`).
    package static func shown(_ bytes: UInt64) -> String { BoxPreflight.bytes(bytes) }

    // MARK: What the owner accepted

    /// `<config>/box-copy/<project id>`: the size accepted, in bytes.
    package static func recordPath(configDirectory: URL, project: String) -> String? {
        guard let id = BoxProjectIdentity.id(forCanonicalProject: project) else { return nil }
        return configDirectory.appendingPathComponent("box-copy", isDirectory: true)
            .appendingPathComponent(id.rawValue).path
    }

    package static func acceptedBytes(configDirectory: URL, project: String) -> UInt64? {
        guard let path = recordPath(configDirectory: configDirectory, project: project),
            let data = BoxFileRead.contents(path, limit: 64),
            let text = String(data: data, encoding: .utf8)
        else { return nil }
        return UInt64(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Best effort: a record that can't be written only means asking again.
    package static func recordAccepted(_ size: BoxCopySize, configDirectory: URL, project: String) {
        guard let path = recordPath(configDirectory: configDirectory, project: project) else { return }
        let folder = (path as NSString).deletingLastPathComponent
        guard (try? FileManager.default.createDirectory(
            atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil
        else { return }
        let temporary = folder + "/.\(UUID().uuidString).new"
        guard FileManager.default.createFile(
            atPath: temporary, contents: Data("\(size.bytes)\n".utf8), attributes: [.posixPermissions: 0o600])
        else { return }
        if rename(temporary, path) != 0 { unlink(temporary) }
    }
}
