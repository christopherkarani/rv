#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain

/// Whether `rv observe on` is in force, read the one way every reader
/// agrees on: the C hook (`rv_observe_all_gate_applies`), the Swift hook
/// client, rvd and `rv observe` itself. With nothing stopping while it is
/// on, the switch counts only in a file no one else could have written:
///
/// - no organization policy directory at all (valid or not, present
///   turns it off),
/// - config.json opened without following a symlink, a regular file owned
///   by this user, not group- or other-writable, within the size cap,
/// - text `GuardConfig(validatingJSON:)` accepts (the C hook is at least
///   as strict), holding exactly `guard.observe = "all"`.
public enum ObserveAllSwitch {
    public static let configMaxBytes = 1024 * 1024

    /// The config bytes when every file check holds; nil otherwise.
    public static func ownerConfig(configFile: String, managedDirectory: String) -> Data? {
        var info = stat()
        guard lstat(managedDirectory, &info) != 0, errno == ENOENT else { return nil }
        let fd = open(configFile, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard fstat(fd, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_uid == getuid(),
              (info.st_mode & mode_t(S_IWGRP | S_IWOTH)) == 0,
              info.st_size >= 0, info.st_size <= configMaxBytes,
              // swallow: a read that fails is nil, which reads as off (guarding)
              let data = try? handle.readToEnd(), data.count == Int(info.st_size)
        else { return nil }
        return data
    }

    /// The validated config under those checks, or nil.
    public static func config(configFile: String, managedDirectory: String) -> GuardConfig? {
        ownerConfig(configFile: configFile, managedDirectory: managedDirectory)
            .flatMap { GuardConfig(validatingJSON: $0) }
    }

    /// True only when the switch is on under every check above.
    public static func isOn(configFile: String, managedDirectory: String) -> Bool {
        config(configFile: configFile, managedDirectory: managedDirectory)?.observesAll ?? false
    }

    /// `isOn` for a home's config.json and the installed policy directory.
    public static func isOn(home: HomeDirectory) -> Bool {
        isOn(configFile: configFile(home: home), managedDirectory: ManagedPolicyLocation.installedDirectory)
    }

    public static func configFile(home: HomeDirectory) -> String {
        RVPolicyPaths.configDirectory(home: home).appendingPathComponent("config.json").path
    }
}

extension ObservingState {
    /// `home`'s config.json, read the way rvd and the hooks read it.
    /// `pinnedByOrganization`: a policy keeps rv guarding, whatever the
    /// config says.
    public static func read(home: HomeDirectory, pinnedByOrganization: Bool) -> ObservingState {
        guard pinnedByOrganization == false else { return .off }
        return ObservingState(config: GuardConfig.read(home: home), everything: ObserveAllSwitch.isOn(home: home))
    }
}
