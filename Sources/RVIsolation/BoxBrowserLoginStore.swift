import Foundation

/// The website logins one project's box browser holds: a folder of its own
/// (``BoxBrowser/loginsFolder(stateRoot:project:)``) with a file per site,
/// which is what that site alone keeps in the browser, as the service in
/// the box wrote it. Only this user can read them, and no agent on the Mac
/// or in the box is let near them.
///
/// Compiled into two modules: the holder writes them as sites renew their
/// logins (`Packages/rv-microvm/Sources/RVMicroVMCore/BoxBrowserLoginStore.swift`
/// is a symlink to this file), and `rv browser forget` takes a site out
/// when no box runs. Foundation only.
package struct BoxBrowserLoginStore: Sendable {
    package let folder: String

    package init(folder: String) { self.folder = folder }

    package init(stateRoot: String, project: BoxProjectID) {
        self.init(folder: BoxBrowser.loginsFolder(stateRoot: stateRoot, project: project))
    }

    private func path(_ site: String) -> String { "\(folder)/\(site).json" }

    /// The sites signed in, in order; none when the folder is missing.
    package var sites: [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return names.filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.filter { BoxBrowser.site($0) == $0 }.sorted()
    }

    /// One site's login; nil when there is none or it is too large to be one.
    package func login(_ site: String) -> Data? {
        guard BoxBrowser.site(site) == site, let data = FileManager.default.contents(atPath: path(site)),
            data.count <= BoxBrowser.maximumLoginBytes
        else { return nil }
        return data
    }

    /// Keeps `login` for `site`, or deletes it when nil. False when that
    /// did not happen.
    @discardableResult
    package func set(_ site: String, login: Data?) -> Bool {
        guard BoxBrowser.site(site) == site else { return false }
        guard let login else { return unlink(path(site)) == 0 || errno == ENOENT }
        let owner: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        for place in [URL(fileURLWithPath: folder).deletingLastPathComponent().path, folder] {
            guard (try? FileManager.default.createDirectory(atPath: place, withIntermediateDirectories: true, attributes: owner)) != nil,
                chmod(place, 0o700) == 0
            else { return false }
        }
        let fresh = "\(folder)/.\(site).new"
        unlink(fresh)
        let fd = open(fresh, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard (try? file.write(contentsOf: login)) != nil, (try? file.close()) != nil, rename(fresh, path(site)) == 0 else {
            unlink(fresh)
            return false
        }
        return true
    }
}
