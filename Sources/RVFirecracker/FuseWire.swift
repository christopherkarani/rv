/// The part of the Linux kernel's FUSE protocol that ``FolderShare``
/// speaks: requests of the guest's kernel in, answers out. Every number is
/// little-endian and every layout is `linux/fuse.h`'s for version 7.31.
///
/// What arrives is the guest's to choose, all of it. A message that does not
/// read as FUSE throws, and the share ends. No I/O here.
enum FuseWire {
    static let major: UInt32 = 7
    /// The version rv answers with. The pinned guest kernels speak a newer
    /// one and accept this.
    static let minor: UInt32 = 31
    static let headerBytes = 40
    /// The most bytes one read or write carries. A whole message then stays
    /// under the 32 KiB that a guest's vsock sends in one piece.
    static let maximumData = 16_384
    /// The longest message: a write of ``maximumData`` bytes.
    static let maximumMessage = headerBytes + 40 + maximumData

    enum Malformed: Error, Equatable, Sendable {
        /// The header says a length no message has.
        case length(Int)
        /// The body of the operation of this number is cut short, or its
        /// file name does not end.
        case body(UInt32)
        /// Something before `INIT`, a second `INIT`, or a kernel too old.
        case handshake
    }
}

/// Which file a request is about. The kernel only ever repeats numbers it
/// was given, but a guest can make up any.
struct FuseNode: Hashable, Sendable {
    var id: UInt64
    /// `FUSE_ROOT_ID`.
    static let root = FuseNode(id: 1)
}

/// A name in a folder: never a path, so it cannot lead out of the folder.
struct FuseName: Equatable, Sendable {
    let text: String

    /// Nil for what no file of a shared folder is called.
    init?(_ bytes: some Collection<UInt8>) {
        guard (1...255).contains(bytes.count), bytes.contains(0) == false, bytes.contains(UInt8(ascii: "/")) == false,
            let text = String(validating: bytes, as: UTF8.self), text != ".", text != ".."
        else { return nil }
        self.text = text
    }
}

/// One message of the guest's kernel.
struct FuseRequest: Equatable, Sendable {
    /// What `SETATTR` is to change; nil leaves it.
    struct Changes: Equatable, Sendable {
        var size: UInt64?
        var accessed: FuseTime?
        var modified: FuseTime?
        /// The mode, the owner or the group.
        var permissions = false
    }

    enum Operation: Equatable, Sendable {
        case initialize(major: UInt32, minor: UInt32)
        case lookup(FuseName)
        /// How often the kernel drops each node it looked up.
        case forget([Forgotten])
        case attributes
        case change(Changes)
        case makeFolder(FuseName)
        case remove(FuseName)
        case removeFolder(FuseName)
        /// `replaces`: a file with the new name goes.
        case rename(FuseName, to: FuseNode, FuseName, replaces: Bool)
        case open(flags: UInt32)
        case create(FuseName, flags: UInt32)
        case read(file: UInt64, offset: UInt64, count: Int)
        case write(file: UInt64, offset: UInt64, [UInt8])
        case sync(file: UInt64)
        case close(file: UInt64)
        case openFolder
        case list(file: UInt64, offset: UInt64, count: Int)
        case syncFolder
        case closeFolder(file: UInt64)
        case space
        /// The kernel gave up on a request that is answered already.
        case interrupt
        /// A name that ``FuseName`` refuses.
        case badName
        /// A link, a device, a pipe: a shared folder has files and folders.
        case notAFile
        /// Anything else. Linux takes "not implemented" for an answer.
        case other(UInt32)
    }

    struct Forgotten: Equatable, Sendable {
        var node: FuseNode
        var lookups: UInt64
    }

    var unique: UInt64
    var node: FuseNode
    var operation: Operation
}

enum FuseTime: Equatable, Sendable {
    case now
    case at(seconds: Int64, nanoseconds: Int64)
}

extension FuseRequest {
    /// The length of the message whose first four bytes these are.
    static func length(_ first: some Collection<UInt8>) throws(FuseWire.Malformed) -> Int {
        var reader = FuseReader(Array(first))
        let length = Int(reader.word() ?? 0)
        guard (FuseWire.headerBytes...FuseWire.maximumMessage).contains(length) else { throw .length(length) }
        return length
    }

    /// `message`: one whole message, header and all.
    init(_ message: [UInt8]) throws(FuseWire.Malformed) {
        var reader = FuseReader(message)
        guard let length = reader.word(), let code = reader.word(), let unique = reader.long(), let node = reader.long(),
            // The user, group and process that ask, and the length of extensions rv never agrees to.
            reader.skip(16), Int(length) == message.count
        else { throw .length(message.count) }
        self.unique = unique
        self.node = FuseNode(id: node)
        guard let operation = Self.operation(code, &reader, node: self.node) else { throw .body(code) }
        self.operation = operation
    }

    /// Nil when the body is not one that `code` has.
    private static func operation(_ code: UInt32, _ body: inout FuseReader, node: FuseNode) -> Operation? {
        switch code {
        case 1: named(body.name(), Operation.lookup)
        case 2: body.long().map { .forget([Forgotten(node: node, lookups: $0)]) }
        case 3: .attributes
        case 4: changes(&body).map(Operation.change)
        case 6, 8, 13: .notAFile  // SYMLINK, MKNOD, LINK
        case 9: body.skip(8) ? named(body.name(), Operation.makeFolder) : nil
        case 10: named(body.name(), Operation.remove)
        case 11: named(body.name(), Operation.removeFolder)
        case 12: body.long().flatMap { rename(&body, to: $0, flags: 0) }
        case 14: body.word().map(Operation.open(flags:))
        case 15: span(&body).map { .read(file: $0.file, offset: $0.offset, count: $0.count) }
        case 16: write(&body)
        case 17: .space
        case 18: body.long().map(Operation.close(file:))
        case 20: body.long().map(Operation.sync(file:))
        case 26: body.word().flatMap { major in body.word().map { .initialize(major: major, minor: $0) } }
        case 27: .openFolder
        case 28: span(&body).map { .list(file: $0.file, offset: $0.offset, count: $0.count) }
        case 29: body.long().map(Operation.closeFolder(file:))
        case 30: .syncFolder
        case 35:
            body.word().flatMap { flags in
                body.skip(12) ? named(body.name()) { .create($0, flags: flags) } : nil
            }
        case 36: .interrupt
        case 42: forgotten(&body).map(Operation.forget)
        case 45:
            body.long().flatMap { folder in
                body.word().flatMap { flags in body.skip(4) ? rename(&body, to: folder, flags: flags) : nil }
            }
        default: .other(code)
        }
    }

    private static func named(_ bytes: ArraySlice<UInt8>?, _ operation: (FuseName) -> Operation) -> Operation? {
        guard let bytes else { return nil }
        return FuseName(bytes).map(operation) ?? .badName
    }

    private static func rename(_ body: inout FuseReader, to folder: UInt64, flags: UInt32) -> Operation? {
        guard let old = body.name(), let new = body.name() else { return nil }
        // RENAME_NOREPLACE is 1. An exchange or a whiteout is not offered.
        guard flags <= 1 else { return .notAFile }
        guard let old = FuseName(old), let new = FuseName(new) else { return .badName }
        return .rename(old, to: FuseNode(id: folder), new, replaces: flags == 0)
    }

    private static func span(_ body: inout FuseReader) -> (file: UInt64, offset: UInt64, count: Int)? {
        guard let file = body.long(), let offset = body.long(), let count = body.word() else { return nil }
        return (file, offset, Int(count))
    }

    private static func write(_ body: inout FuseReader) -> Operation? {
        guard let span = span(&body), body.skip(20), body.rest.count == span.count else { return nil }
        return .write(file: span.file, offset: span.offset, Array(body.rest))
    }

    private static func changes(_ body: inout FuseReader) -> Changes? {
        guard let valid = body.word(), body.skip(12), let size = body.long(), body.skip(8), let accessed = body.long(),
            let modified = body.long(), body.skip(8), let accessedPart = body.word(), let modifiedPart = body.word(),
            body.skip(24)
        else { return nil }
        func has(_ bit: UInt32) -> Bool { valid & bit != 0 }
        func time(_ set: UInt32, _ now: UInt32, _ seconds: UInt64, _ part: UInt32) -> FuseTime? {
            guard has(set) else { return nil }
            return has(now) ? .now : .at(seconds: Int64(bitPattern: seconds), nanoseconds: Int64(part))
        }
        return Changes(
            size: has(1 << 3) ? size : nil, accessed: time(1 << 4, 1 << 7, accessed, accessedPart),
            modified: time(1 << 5, 1 << 8, modified, modifiedPart), permissions: valid & 0b111 != 0)
    }

    private static func forgotten(_ body: inout FuseReader) -> [Forgotten]? {
        guard let count = body.word(), body.skip(4), body.rest.count == Int(count) * 16 else { return nil }
        var list: [Forgotten] = []
        while let node = body.long(), let lookups = body.long() {
            list.append(Forgotten(node: FuseNode(id: node), lookups: lookups))
        }
        return list
    }
}

/// Takes little-endian numbers and names off the front of a message.
private struct FuseReader {
    private(set) var rest: ArraySlice<UInt8>

    init(_ bytes: [UInt8]) { rest = bytes[...] }

    mutating func skip(_ count: Int) -> Bool {
        guard rest.count >= count else { return false }
        rest = rest.dropFirst(count)
        return true
    }

    mutating func word() -> UInt32? { number(4).map(UInt32.init(truncatingIfNeeded:)) }
    mutating func long() -> UInt64? { number(8) }

    private mutating func number(_ count: Int) -> UInt64? {
        guard rest.count >= count else { return nil }
        let value = rest.prefix(count).reversed().reduce(0 as UInt64) { $0 << 8 | UInt64($1) }
        rest = rest.dropFirst(count)
        return value
    }

    /// The bytes before the next zero byte, which goes too; nil without one.
    mutating func name() -> ArraySlice<UInt8>? {
        guard let end = rest.firstIndex(of: 0) else { return nil }
        let name = rest[..<end]
        rest = rest[(end + 1)...]
        return name
    }
}

/// What the guest is told about a file or folder. Everything in a share is
/// its owner's alone, whatever mode the guest asked for.
struct FuseAttributes: Equatable, Sendable {
    var inode: UInt64
    var isFolder: Bool
    var size: UInt64
    var accessed: (seconds: Int64, nanoseconds: Int64) = (0, 0)
    var modified: (seconds: Int64, nanoseconds: Int64) = (0, 0)
    var changed: (seconds: Int64, nanoseconds: Int64) = (0, 0)

    static func == (a: Self, b: Self) -> Bool {
        a.inode == b.inode && a.isFolder == b.isFolder && a.size == b.size && a.accessed == b.accessed
            && a.modified == b.modified && a.changed == b.changed
    }
}

/// Who owns the share in the guest, as the guest's relay says first.
struct FuseOwner: Equatable, Sendable {
    var user: UInt32
    var group: UInt32

    static let bytes = 8

    init(user: UInt32, group: UInt32) { (self.user, self.group) = (user, group) }

    /// Two little-endian numbers.
    init?(_ bytes: [UInt8]) {
        var reader = FuseReader(bytes)
        guard let user = reader.word(), let group = reader.word(), reader.rest.isEmpty else { return nil }
        self.init(user: user, group: group)
    }
}

/// Builds the answer to one request.
struct FuseAnswer: Sendable {
    private var body: [UInt8] = []

    init() {}

    /// The whole message; `error` is a positive `errno`, 0 for none, and
    /// goes without a body.
    static func message(to unique: UInt64, error: Int32 = 0, _ answer: FuseAnswer = FuseAnswer()) -> [UInt8] {
        let body = error == 0 ? answer.body : []
        var header = FuseAnswer()
        header.word(UInt32(16 + body.count))
        header.word(UInt32(bitPattern: -error))
        header.long(unique)
        return header.body + body
    }

    private mutating func short(_ value: UInt16) { append(UInt64(value), 2) }
    private mutating func word(_ value: UInt32) { append(UInt64(value), 4) }
    private mutating func long(_ value: UInt64) { append(value, 8) }
    private mutating func append(_ value: UInt64, _ count: Int) {
        for shift in 0..<count { body.append(UInt8(truncatingIfNeeded: value >> (8 * UInt64(shift)))) }
    }

    static func initialized() -> FuseAnswer {
        var answer = FuseAnswer()
        [FuseWire.major, FuseWire.minor, 0].forEach { answer.word($0) }
        // FUSE_BIG_WRITES: a write may be longer than a page.
        answer.word(1 << 5)
        // Requests on their way at once, and when the kernel slows down.
        [16, 12].forEach { answer.short($0) }
        answer.word(UInt32(FuseWire.maximumData))
        // Times to the nanosecond; the rest is for what rv does not offer.
        answer.word(1)
        answer.body += [UInt8](repeating: 0, count: 64 - answer.body.count)
        return answer
    }

    /// Nothing is kept in the guest: another box may have changed it since.
    static func entry(_ node: FuseNode, _ attributes: FuseAttributes, _ owner: FuseOwner) -> FuseAnswer {
        var answer = FuseAnswer()
        // The node, its generation, and how long both answers hold.
        [node.id, 0, 0, 0, 0].forEach { answer.long($0) }
        answer.add(attributes, owner)
        return answer
    }

    static func attributes(_ attributes: FuseAttributes, _ owner: FuseOwner) -> FuseAnswer {
        var answer = FuseAnswer()
        [0, 0].forEach { answer.long($0) }
        answer.add(attributes, owner)
        return answer
    }

    static func opened(_ file: UInt64) -> FuseAnswer {
        var answer = FuseAnswer()
        answer.long(file)
        // FOPEN_DIRECT_IO: every read asks, for the reason above.
        answer.word(1)
        answer.word(0)
        return answer
    }

    static func created(
        _ node: FuseNode, _ attributes: FuseAttributes, _ owner: FuseOwner, file: UInt64
    ) -> FuseAnswer {
        var answer = entry(node, attributes, owner)
        answer.body += opened(file).body
        return answer
    }

    static func data(_ bytes: [UInt8]) -> FuseAnswer {
        var answer = FuseAnswer()
        answer.body = bytes
        return answer
    }

    static func written(_ count: Int) -> FuseAnswer {
        var answer = FuseAnswer()
        answer.word(UInt32(count))
        answer.word(0)
        return answer
    }

    static func space(blocks: UInt64, files: UInt64) -> FuseAnswer {
        var answer = FuseAnswer()
        [blocks, blocks, blocks, files, files].forEach { answer.long($0) }
        [4096, 255, 4096].forEach { answer.word($0) }
        answer.body += [UInt8](repeating: 0, count: 28)
        return answer
    }

    private mutating func add(_ attributes: FuseAttributes, _ owner: FuseOwner) {
        long(attributes.inode)
        long(attributes.size)
        long((attributes.size + 511) / 512)
        let times = [attributes.accessed, attributes.modified, attributes.changed]
        times.forEach { long(UInt64(bitPattern: $0.seconds)) }
        times.forEach { word(UInt32(truncatingIfNeeded: $0.nanoseconds)) }
        // S_IFDIR and S_IFREG.
        word(attributes.isFolder ? 0o040_700 : 0o100_600)
        word(attributes.isFolder ? 2 : 1)
        word(owner.user)
        word(owner.group)
        // No device; blocks of 4 KiB; no flags.
        [0, 4096, 0].forEach { word($0) }
    }

    /// Adds one entry of a folder unless `limit` bytes are not enough.
    /// `next`: the offset that asks for the entry after it.
    mutating func add(name: String, inode: UInt64, isFolder: Bool, next: UInt64, limit: Int) -> Bool {
        let name = Array(name.utf8)
        let padded = (24 + name.count + 7) / 8 * 8
        guard body.count + padded <= limit else { return false }
        long(inode)
        long(next)
        word(UInt32(name.count))
        // DT_DIR and DT_REG.
        word(isFolder ? 4 : 8)
        body += name + [UInt8](repeating: 0, count: padded - 24 - name.count)
        return true
    }
}
