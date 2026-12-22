import Foundation
import RVMCP

enum FileOpsError: Error, Equatable, Sendable {
    case symbolicLink
    case writeFailed
}

struct FileOps {
    var fileManager: FileManager

    func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return fileManager.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    func fileExists(_ path: String) -> Bool {
        fileManager.fileExists(atPath: path)
    }

    func readData(_ path: String) -> Data? {
        fileManager.contents(atPath: path)
    }

    func write(_ contents: String, to path: String) throws {
        try createDirectory(atPath: (path as NSString).deletingLastPathComponent)
        try contents.write(toFile: path, atomically: true, encoding: .utf8)
    }

    /// Atomically replaces a shared user config. Different bytes already
    /// there are first kept by `ConfigBackup.preserve`. Returns that backup
    /// path, or nil when nothing was replaced.
    @discardableResult
    func writeData(_ data: Data, to path: String) throws -> String? {
        try createDirectory(atPath: (path as NSString).deletingLastPathComponent)
        if isSymbolicLink(path) {
            throw FileOpsError.symbolicLink
        }
        let mode = posixMode(at: path) ?? 0o600
        let backup = try ConfigBackup.preserve(path, before: data, fileManager: fileManager)
        try Self.replace(path, with: data, mode: mode)
        return backup
    }

    /// Writes `data` beside `path` created with `mode` from the start, then
    /// renames it over `path`: a 0600 config holding keys is never readable
    /// by others, not even between the write and a later chmod.
    static func replace(_ path: String, with data: Data, mode: Int) throws {
        let directory = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let temporary = (directory as NSString).appendingPathComponent(".\(name).rv-\(UUID().uuidString)")
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(mode))
        guard descriptor >= 0 else { throw FileOpsError.writeFailed }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            // The umask may have narrowed it; keep the file's own mode.
            guard fchmod(descriptor, mode_t(mode)) == 0 else { throw FileOpsError.writeFailed }
            try handle.close()
        } catch {
            try? handle.close()
            unlink(temporary)
            throw error
        }
        guard rename(temporary, path) == 0 else {
            unlink(temporary)
            throw FileOpsError.writeFailed
        }
    }

    func isSymbolicLink(_ path: String) -> Bool {
        (try? fileManager.destinationOfSymbolicLink(atPath: path)) != nil
    }

    private func posixMode(at path: String) -> Int? {
        guard let raw = (try? fileManager.attributesOfItem(atPath: path))?[.posixPermissions] as? NSNumber else {
            return nil
        }
        return raw.intValue & 0o777
    }

    func createDirectory(atPath path: String) throws {
        try fileManager.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    func removeFile(atPath path: String) {
        guard fileManager.fileExists(atPath: path) else { return }
        try? fileManager.removeItem(atPath: path)
    }

    func removeDirectoryIfEmpty(atPath path: String) {
        guard isDirectory(path) else { return }
        guard let contents = try? fileManager.contentsOfDirectory(atPath: path), contents.isEmpty else {
            return
        }
        try? fileManager.removeItem(atPath: path)
    }

    /// Moves an occupied owned path aside (`path.bak`) so setup can rewrite it.
    /// Symlinks are removed without a backup (nothing useful to restore as bytes).
    func backupAndClearOwnedPath(_ path: String) throws {
        if isSymbolicLink(path) {
            try fileManager.removeItem(atPath: path)
            return
        }
        guard fileManager.fileExists(atPath: path) else { return }
        let backup = path + ".bak"
        if fileManager.fileExists(atPath: backup) {
            try fileManager.removeItem(atPath: backup)
        }
        try fileManager.moveItem(atPath: path, toPath: backup)
    }
}
