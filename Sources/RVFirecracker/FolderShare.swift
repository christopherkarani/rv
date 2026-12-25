import Glibc
import RVBoxHost

/// One folder of this host, served into one box as a file system: what
/// virtiofs is on a Mac, which Firecracker has no device for. The guest's
/// kernel speaks FUSE (``FuseWire``), its relay (`rv-guest-relay --share`)
/// carries the messages over vsock, and this answers them from the folder.
///
/// It is a plain file server. It passes on what a program in the box wrote
/// and does not look at it, name it or keep it, and nothing else of rv
/// opens these files.
///
/// The guest may be hostile. It reaches this folder and nothing beside it:
/// every request names a node it was given and a ``FuseName``, links are
/// never followed or made, and it can neither fill the disk nor use up the
/// holder's descriptors. The same folder may be served into other boxes at
/// the same time, so nothing is cached on either side.
struct FolderShare: Sendable {
    /// What one box may have in the folder and hold open.
    struct Limits: Equatable, Sendable {
        /// Files and folders together.
        var entries = 64
        var fileBytes: UInt64 = 1 << 20
        /// Nodes the guest's kernel remembers.
        var nodes = 256
        /// Open files and folders.
        var open = 64
    }

    let path: String
    var limits = Limits()

    /// Answers the guest on `connection` until either side ends it, then
    /// closes it. False when what came was not FUSE.
    @discardableResult
    func serve(_ connection: Int32) -> Bool {
        defer { HostSocket.close(connection) }
        guard let first = readExactly(connection, FuseOwner.bytes), let owner = FuseOwner(first) else { return false }
        guard case .success(let folder) = SharedFolder.open(path, limits: limits, owner: owner) else { return false }
        var server = FolderShareServer(folder: folder)
        while let start = readExactly(connection, 4) {
            do {
                let length = try FuseRequest.length(start)
                guard let rest = readExactly(connection, length - start.count) else { return true }
                guard let answer = try server.answer(FuseRequest(start + rest)) else { continue }
                guard writeAll(connection, answer) else { return true }
            } catch {
                return false
            }
        }
        return true
    }

    /// `count` bytes, or nil when the stream ends first.
    private func readExactly(_ descriptor: Int32, _ count: Int) -> [UInt8]? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(count)
        while bytes.count < count {
            var chunk = [UInt8](repeating: 0, count: count - bytes.count)
            let got = readSome(descriptor, &chunk)
            if got < 0, errno == EINTR { continue }
            guard got > 0 else { return nil }
            bytes += chunk.prefix(got)
        }
        return bytes
    }
}

/// One guest's requests, in order, and their answers.
struct FolderShareServer {
    private var folder: SharedFolder
    private var isInitialized = false

    init(folder: SharedFolder) { self.folder = folder }

    /// The answer to send, nil for a request that takes none.
    mutating func answer(_ request: FuseRequest) throws(FuseWire.Malformed) -> [UInt8]? {
        switch request.operation {
        case .initialize(let major, let minor):
            guard isInitialized == false, major == FuseWire.major, minor >= FuseWire.minor else { throw .handshake }
            isInitialized = true
            return FuseAnswer.message(to: request.unique, .initialized())
        case _ where isInitialized == false:
            throw .handshake
        case .forget(let nodes):
            for one in nodes { folder.forget(one.node, lookups: one.lookups) }
            return nil
        case .interrupt:
            return nil
        default:
            do {
                return FuseAnswer.message(to: request.unique, try folder.perform(request))
            } catch {
                return FuseAnswer.message(to: request.unique, error: error.code)
            }
        }
    }
}
