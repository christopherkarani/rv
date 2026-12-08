/// A git object name as it appears in a push: 40 hex digits (SHA-1) or 64
/// (SHA-256), kept lowercase. All zeros means "no object": the ref is being
/// created (old) or deleted (new).
public struct GitObjectName: Hashable, Sendable, CustomStringConvertible {
    public let hex: String

    /// Nil unless `text` is 40 or 64 hex digits. Git reads either case,
    /// so uppercase is accepted and stored lowercase.
    public init?(_ text: some StringProtocol) {
        let bytes = Array(text.utf8).map { ($0 >= UInt8(ascii: "A") && $0 <= UInt8(ascii: "F")) ? $0 | 0x20 : $0 }
        guard bytes.count == 40 || bytes.count == 64, bytes.allSatisfy(Self.isLowerHex) else { return nil }
        hex = String(decoding: bytes, as: UTF8.self)
    }

    public var isZero: Bool { hex.utf8.allSatisfy { $0 == UInt8(ascii: "0") } }

    /// The first 12 digits, for one-line summaries.
    public var short: String { String(hex.prefix(12)) }

    public var description: String { hex }

    static func isLowerHex(_ byte: UInt8) -> Bool {
        (byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")) || (byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "f"))
    }
}

/// One ref update command from a push: `old new refname`.
public struct GitRefUpdate: Hashable, Sendable {
    public enum Kind: String, Sendable, Hashable {
        /// Old is zero: the ref does not exist on the remote yet.
        case create
        /// New is zero: the push deletes the ref.
        case delete
        /// Both set. Whether this is a fast-forward or a force-push is not
        /// in the request: it depends on whether `old` is an ancestor of
        /// `new`, which only the object graph can answer. The command
        /// carries the remote's current value as `old`, so a rewrite and a
        /// fast-forward look the same here.
        case update
    }

    public let old: GitObjectName
    public let new: GitObjectName
    /// The full ref name, such as `refs/heads/main` or `refs/tags/v1.2.0`.
    public let ref: String

    public var kind: Kind {
        if old.isZero { return .create }
        if new.isZero { return .delete }
        return .update
    }

    /// `main` for `refs/heads/main`, nil for any other namespace.
    public var branch: String? { ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : nil }

    /// `v1.2.0` for `refs/tags/v1.2.0`, nil for any other namespace.
    public var tag: String? { ref.hasPrefix("refs/tags/") ? String(ref.dropFirst("refs/tags/".count)) : nil }

    public init(old: GitObjectName, new: GitObjectName, ref: String) {
        self.old = old
        self.new = new
        self.ref = ref
    }
}

/// The command section of a git smart-HTTP `git-receive-pack` request
/// body (protocol v0/v1, which every git push uses): the ref updates, the
/// client's capabilities and any push options. The pack data that follows
/// is not read. Reads only the first ``maximumCommandBytes`` of the body,
/// so the cost is bounded however large the push is.
///
/// What the body does not tell: whether an update is a force-push (see
/// ``GitRefUpdate/Kind/update``), and which files the pushed commits
/// change (they are zlib-compressed, often deltified, inside the pack).
public struct GitReceivePackRequest: Hashable, Sendable {
    public var updates: [GitRefUpdate]
    /// From the first command line, after its NUL: `report-status`,
    /// `side-band-64k`, `push-options`, `object-format=sha256`, ...
    public var capabilities: [String]
    public var pushOptions: [String]
    /// The commands came inside a signed push certificate.
    public var signed: Bool

    public static let maximumCommandBytes = 256 * 1024
    public static let maximumUpdates = 512
    static let maximumRefBytes = 1024

    public enum Failure: Error, Equatable, Sendable {
        /// The body ended inside the command section.
        case truncated
        /// A pkt-line length that is not four hex digits, or too short.
        case badLength
        /// A line that is not `old new ref` (or `shallow <id>` before them).
        case badCommand
        /// No ref update before the flush.
        case noCommands
        /// More than ``maximumUpdates`` commands, or a command section past ``maximumCommandBytes``.
        case tooLarge
        /// A gzip or other encoded body; the caller must decode it first or refuse.
        case encoded
    }

    public var reportsStatus: Bool { capabilities.contains("report-status") || capabilities.contains("report-status-v2") }
    public var usesSideBand: Bool { capabilities.contains("side-band-64k") || capabilities.contains("side-band") }

    public init(updates: [GitRefUpdate], capabilities: [String] = [], pushOptions: [String] = [], signed: Bool = false) {
        self.updates = updates
        self.capabilities = capabilities
        self.pushOptions = pushOptions
        self.signed = signed
    }

    /// Reads the command section of `body`. Pure and total: any input
    /// returns a request or a failure, never traps, and reads at most
    /// ``maximumCommandBytes``.
    public static func parse(_ body: some Collection<UInt8>) -> Result<GitReceivePackRequest, Failure> {
        let bytes = Array(body.prefix(maximumCommandBytes + 4))
        if bytes.count >= 2, bytes[0] == 0x1F, bytes[1] == 0x8B { return .failure(.encoded) }
        var reader = PktLineReader(bytes: bytes, limit: maximumCommandBytes)
        var request = GitReceivePackRequest(updates: [])
        var first = true
        var inCertificate = false
        var certificate: [UInt8] = []
        while true {
            let packet: PktLineReader.Packet
            switch reader.next() {
            case .failure(let failure): return .failure(failure)
            case .success(let next): packet = next
            }
            guard case .data(var line) = packet else {
                // A flush (or delim) ends the command list. Inside a
                // certificate the certificate's own end marker comes first.
                if inCertificate { return .failure(.badCommand) }
                break
            }
            if inCertificate {
                // Git joins the certificate's packets and reads it as one
                // text; it ends at exactly `push-cert-end\n`.
                if line == Array("push-cert-end\n".utf8) {
                    inCertificate = false
                    guard let updates = certificateUpdates(certificate) else { return .failure(.badCommand) }
                    guard updates.count <= maximumUpdates else { return .failure(.tooLarge) }
                    request.updates = updates
                    continue
                }
                // Git copies each packet as a C string: a NUL would cut it.
                guard line.contains(0) == false else { return .failure(.badCommand) }
                certificate += line
                continue
            }
            // Git refuses unsigned commands after a certificate.
            if request.signed { return .failure(.badCommand) }
            if line.last == UInt8(ascii: "\n") { line.removeLast() }
            if first, let nul = line.firstIndex(of: 0) {
                request.capabilities = String(decoding: line[(nul + 1)...], as: UTF8.self)
                    .split(separator: " ").map(String.init)
                line = Array(line[..<nul])
            }
            if first, line == Array("push-cert".utf8) {
                first = false
                inCertificate = true
                request.signed = true
                continue
            }
            // A shallow client lists its shallow roots before its commands.
            if request.updates.isEmpty, line.starts(with: Array("shallow ".utf8)) {
                guard GitObjectName(String(decoding: line.dropFirst(8), as: UTF8.self)) != nil else {
                    return .failure(.badCommand)
                }
                continue
            }
            guard let update = Self.update(line) else { return .failure(.badCommand) }
            guard request.updates.count < maximumUpdates else { return .failure(.tooLarge) }
            request.updates.append(update)
            first = false
        }
        guard request.updates.isEmpty == false else { return .failure(.noCommands) }
        if request.capabilities.contains("push-options") {
            while case .success(.data(var option)) = reader.next() {
                if option.last == UInt8(ascii: "\n") { option.removeLast() }
                request.pushOptions.append(String(decoding: option, as: UTF8.self))
                guard request.pushOptions.count <= maximumUpdates else { return .failure(.tooLarge) }
            }
        }
        return .success(request)
    }

    /// The commands of a push certificate, read as git's
    /// `queue_commands_from_cert` does: the text after the first blank line
    /// up to the signature, split on every `\n`, each piece a command. Nil
    /// when any piece is not a command (git dies there) or the certificate
    /// has no blank line. The signature starts at the last line that begins
    /// `-----BEGIN `: git looks for the last line in a known signature
    /// format, which is never later, so every line git reads as a command
    /// rv reads too.
    static func certificateUpdates(_ text: [UInt8]) -> [GitRefUpdate]? {
        let newline = UInt8(ascii: "\n")
        guard let blank = text.indices.dropLast().first(where: { text[$0] == newline && text[$0 + 1] == newline }) else {
            return nil
        }
        let begin = Array("-----BEGIN ".utf8)
        var signature = text.count
        for index in text.indices where (index == 0 || text[index - 1] == newline) && text[index...].starts(with: begin) {
            signature = index
        }
        var updates: [GitRefUpdate] = []
        var start = blank + 2
        while start < signature {
            let end = text[start..<signature].firstIndex(of: newline) ?? signature
            guard let update = update(Array(text[start..<end])), updates.count <= maximumUpdates else { return nil }
            updates.append(update)
            start = end + 1
        }
        return updates
    }

    /// `old SP new SP ref`, with each part well formed.
    static func update(_ line: [UInt8]) -> GitRefUpdate? {
        let parts = line.split(separator: UInt8(ascii: " "), maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3,
            let old = GitObjectName(String(decoding: parts[0], as: UTF8.self)),
            let new = GitObjectName(String(decoding: parts[1], as: UTF8.self)),
            old.hex.utf8.count == new.hex.utf8.count,
            old.isZero == false || new.isZero == false,
            isRefName(parts[2])
        else { return nil }
        return GitRefUpdate(old: old, new: new, ref: String(decoding: parts[2], as: UTF8.self))
    }

    /// A conservative subset of `git check-ref-format`: starts `refs/`,
    /// printable ASCII without space, `~^:?*[\`, no `..`, `@{`, `//`, no
    /// trailing `/`, `.` or `.lock`.
    static func isRefName(_ bytes: some Collection<UInt8>) -> Bool {
        let text = String(decoding: bytes, as: UTF8.self)
        guard text.hasPrefix("refs/"), (6...maximumRefBytes).contains(bytes.count),
            bytes.allSatisfy({ $0 > 32 && $0 < 127 && "~^:?*[\\".utf8.contains($0) == false }),
            text.contains("..") == false, text.contains("@{") == false, text.contains("//") == false,
            text.hasSuffix("/") == false, text.hasSuffix(".") == false, text.hasSuffix(".lock") == false
        else { return false }
        return text.split(separator: "/").allSatisfy { $0.hasPrefix(".") == false }
    }
}

/// Reads pkt-lines: four hex digits of length (counting themselves), then
/// the payload. `0000` is flush, `0001` delim, `0002` response-end.
struct PktLineReader {
    enum Packet: Equatable {
        case data([UInt8])
        case flush
    }

    let bytes: [UInt8]
    let limit: Int
    var offset = 0

    init(bytes: [UInt8], limit: Int) {
        self.bytes = bytes
        self.limit = limit
    }

    mutating func next() -> Result<Packet, GitReceivePackRequest.Failure> {
        guard offset + 4 <= bytes.count else { return .failure(offset >= limit ? .tooLarge : .truncated) }
        var length = 0
        for byte in bytes[offset..<(offset + 4)] {
            guard let digit = Self.hexValue(byte) else { return .failure(.badLength) }
            length = length * 16 + digit
        }
        if length <= 2 {
            offset += 4
            return .success(.flush)
        }
        guard length > 4 else { return .failure(.badLength) }
        let end = offset + length
        guard end <= limit else { return .failure(.tooLarge) }
        guard end <= bytes.count else { return .failure(.truncated) }
        let payload = Array(bytes[(offset + 4)..<end])
        offset = end
        return .success(.data(payload))
    }

    static func hexValue(_ byte: UInt8) -> Int? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): Int(byte - UInt8(ascii: "0"))
        case UInt8(ascii: "a")...UInt8(ascii: "f"): Int(byte - UInt8(ascii: "a")) + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): Int(byte - UInt8(ascii: "A")) + 10
        default: nil
        }
    }
}

/// The bytes the gateway answers a held or refused push with, in git's own
/// protocol, so `git push` prints a plain line instead of "HTTP 403":
///
///     remote: rv: waiting for your OK to push main (abc123..def456)
///      ! [remote rejected] main -> main (rv: not approved yet; approve it in rv, then run git push again)
///
/// Pure: the caller writes them as a `200` with content type
/// `application/x-git-receive-pack-result`.
public enum GitReceivePackReply {
    public static let contentType = "application/x-git-receive-pack-result"

    /// `messages` go to the user as `remote:` lines (side band 2) when the
    /// client asked for a side band; every ref in `request` is reported
    /// rejected with `reason` when it asked for status.
    public static func rejection(of request: GitReceivePackRequest, reason: String, messages: [String]) -> [UInt8] {
        let reason = printable(reason, limit: 200)
        var status: [UInt8] = []
        status += pktLine(Array("unpack ok\n".utf8))
        for update in request.updates {
            status += pktLine(Array("ng \(update.ref) \(reason)\n".utf8))
        }
        status += flush
        guard request.usesSideBand else {
            // No side band: no `remote:` lines, only the report.
            return request.reportsStatus ? status : []
        }
        var out: [UInt8] = []
        for message in messages {
            out += pktLine([2] + Array("rv: \(printable(message, limit: 400))\n".utf8))
        }
        if request.reportsStatus {
            // Side band 1 carries the report-status stream; chunk to the pkt limit.
            var rest = status[...]
            while rest.isEmpty == false {
                let chunk = rest.prefix(65_515)
                out += pktLine([1] + Array(chunk))
                rest = rest.dropFirst(chunk.count)
            }
        }
        return out + flush
    }

    static let flush = Array("0000".utf8)

    static func pktLine(_ payload: [UInt8]) -> [UInt8] {
        let length = payload.count + 4
        let digits = Array("0123456789abcdef".utf8)
        let head = [12, 8, 4, 0].map { digits[(length >> $0) & 0xF] }
        return head + payload
    }

    /// Printable ASCII only, so nothing in a reason can steer the terminal.
    static func printable(_ text: String, limit: Int) -> String {
        String(String(text.unicodeScalars.filter { $0.value >= 32 && $0.value < 127 }.map(Character.init)).prefix(limit))
    }
}
