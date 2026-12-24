#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVMicroVMCore

/// `rv-microvm hold`: binds the project's socket, tells its starter it is
/// ready on `readyDescriptor`, then serves until the VM stops.
package struct BoxHolderMain {
    let options: BoxHoldOptions
    let readyDescriptor: Int32?
    let boot: BoxBoot

    package init(options: BoxHoldOptions, readyDescriptor: Int32?, boot: @escaping BoxBoot) {
        self.options = options
        self.readyDescriptor = readyDescriptor
        self.boot = boot
    }

    package func run() async -> Int32 {
        signal(SIGPIPE, SIG_IGN)
        let uid = getuid()
        let directory = BoxHolderPaths.directory(uid: uid)
        let socketPath = BoxHolderPaths.socket(uid: uid, project: options.id)
        guard Self.ownPrivateDirectory(directory) else {
            tellStarter("error: \(directory) is not a private directory of this user")
            return 1
        }
        // One holder per project: the lock beside the disks decides.
        let boxLayout = options.boxLayout
        do {
            try FileManager.default.createDirectory(
                atPath: boxLayout.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            tellStarter("error: cannot create \(boxLayout.directory): \(error)")
            return 1
        }
        let lock = open(boxLayout.lockFile, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else {
            tellStarter("error: cannot open \(boxLayout.lockFile): \(String(cString: strerror(errno)))")
            return 1
        }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            close(lock)
            tellStarter("busy")
            return 0
        }
        defer { close(lock) }
        guard let listener = Self.listen(at: socketPath) else {
            tellStarter("error: cannot listen on \(socketPath): \(String(cString: strerror(errno)))")
            return 1
        }
        defer {
            unlink(socketPath)
            close(listener)
        }

        // Heard before anything boots: SIGTERM brings the agents' work home.
        guard let stream = HostSignals.stream([SIGTERM, SIGINT, SIGHUP]) else {
            tellStarter("error: cannot listen for signals: \(String(cString: strerror(errno)))")
            return 1
        }
        let done = OneShot()
        let holder = BoxHolder(options: options, done: done, boot: boot)
        holder.activity.onWake { Task { await holder.wake() } }
        let watcher = Task {
            for await number in stream {
                if number == SIGTERM { await holder.endAll() } else { await holder.shutdown() }
                return
            }
        }
        defer { watcher.cancel() }
        let stopped = ListenerStop()
        Thread.detachNewThread {
            Self.acceptLoop(listener: listener, uid: uid, holder: holder, stopped: stopped)
        }
        tellStarter("ready")
        _ = await done.wait()
        stopped.fire()
        return 0
    }

    private func tellStarter(_ line: String) {
        guard let readyDescriptor else {
            if line != "ready" { report(line) }
            return
        }
        _ = writeAll(readyDescriptor, Array("\(line)\n".utf8))
        close(readyDescriptor)
    }

    private static func acceptLoop(listener: Int32, uid: uid_t, holder: BoxHolder, stopped: ListenerStop) {
        while stopped.waitForConnection(listener) {
            let client = accept(listener, nil, nil)
            if client < 0 { continue }
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            guard HostSocket.peerUser(client) == uid else {
                close(client)
                continue
            }
            let connection = BoxConnection(fd: client)
            Thread.detachNewThread { connection.readLoop(holder: holder) }
        }
    }

    /// `/tmp/rvbox-<uid>`: created 0700 if missing; otherwise it must be a
    /// real directory (not a link) owned by this user with no group or
    /// other access.
    static func ownPrivateDirectory(_ path: String) -> Bool {
        if mkdir(path, 0o700) != 0, errno != EEXIST { return false }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { return false }
        if info.st_mode & 0o077 != 0 { return chmod(path, 0o700) == 0 }
        return true
    }

    private static func listen(at path: String) -> Int32? {
        guard let address = HostSocket.unixAddress(path) else { return nil }
        let fd = HostSocket.make(AF_UNIX)
        guard fd >= 0 else { return nil }
        // The lock is held: a socket file left here is a dead holder's.
        unlink(path)
        guard HostSocket.bind(fd, to: address), chmod(path, 0o600) == 0, HostSocket.listen(fd, backlog: 16) else {
            close(fd)
            unlink(path)
            return nil
        }
        return fd
    }
}

/// The memory log's file (``BoxMemoryLog``): owner-only, appended a line
/// at a time, its newer half kept once it passes ``BoxMemoryLog/maxBytes``.
enum BoxMemoryLogFile {
    static func append(_ line: Data, to path: String) {
        var info = stat()
        if stat(path, &info) == 0, Int(info.st_size) > BoxMemoryLog.maxBytes { trim(path) }
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = writeAll(fd, Array(line))
    }

    private static func trim(_ path: String) {
        guard let data = FileManager.default.contents(atPath: path) else { return }
        let half = data.suffix(BoxMemoryLog.maxBytes / 2)
        // From the first whole line on.
        guard let newline = half.firstIndex(of: 0x0a) else { return }
        try? writeAtomically(String(decoding: half[half.index(after: newline)...], as: UTF8.self), to: path)
    }
}
