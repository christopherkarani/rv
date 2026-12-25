#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVFileStore

/// Correlates secret use without storing the value: the first 16 hex digits
/// of HMAC-SHA256 under a per-install key (`~/.config/rv/audit.key`, 0600).
/// Two events with the same fingerprint used the same value; the key never
/// leaves the machine, so the fingerprint cannot be brute-forced offline.
public struct SecretFingerprinter: Sendable {
    public static let keyFileName = "audit.key"

    let key: [UInt8]

    func fingerprint(_ value: SecretValue) -> String {
        Self.hmacSHA256(key: key, message: value.bytes).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func hmacSHA256(key: [UInt8], message: [UInt8]) -> [UInt8] {
        RVDigest.hmacSHA256(key: key, message: message)
    }

    /// Loads the install key, creating it (32 random bytes, 0600) if absent.
    public static func load(configDirectory: URL) -> SecretFingerprinter? {
        installKey(configDirectory: configDirectory, fileName: keyFileName).map(SecretFingerprinter.init(key:))
    }

    /// A per-install key in `configDirectory/fileName` (32 random bytes,
    /// 0600, owned by this user), created if absent. The file appears whole or
    /// not at all, and one an earlier rv left unfinished (a full disk) is made
    /// again. Creators take turns, so they all return the same key.
    package static func installKey(configDirectory: URL, fileName: String) -> [UInt8]? {
        let url = configDirectory.appendingPathComponent(fileName, isDirectory: false)
        if let key = readKey(url) { return key }
        try? FileManager.default.createDirectory(
            at: configDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = configDirectory.appendingPathComponent(fileName + ".lock", isDirectory: false)
        return try? ExclusiveFileLock.withLock(at: lock) { () -> [UInt8]? in
            if let key = readKey(url) { return key }
            guard isAbsentOrUnfinished(url) else { return nil }
            var key = [UInt8](repeating: 0, count: 32)
            var generator = SystemRandomNumberGenerator()
            for index in key.indices { key[index] = generator.next() }
            return OwnerOnlyFile.replace(Data(key), at: url) == .notReplaced ? nil : key
        }
    }

    /// Nothing there, or this user's own file with less than a whole key in
    /// it. Anything else (a link, another user's file, a readable key) is left
    /// alone and refused.
    private static func isAbsentOrUnfinished(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return errno == ENOENT }
        return (info.st_mode & S_IFMT) == S_IFREG && info.st_uid == getuid() && info.st_size < 32
    }

    private static func readKey(_ url: URL) -> [UInt8]? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
            (info.st_mode & 0o077) == 0, info.st_size == 32
        else { return nil }
        var key = [UInt8](repeating: 0, count: 32)
        let count = key.withUnsafeMutableBytes { read(fd, $0.baseAddress, 32) }
        return count == 32 ? key : nil
    }
}
