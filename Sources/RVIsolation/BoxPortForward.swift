/// Dev servers in the box, opened on this computer (plan piece 1.9, run time):
/// a server the agent starts on guest 127.0.0.1 or 0.0.0.0 is found while
/// the VM runs, the owner is asked once per port per project, and a yes
/// opens the same port on the Mac's 127.0.0.1 into the guest's. A Mac asks
/// in a dialog; Linux asks in the terminal of an agent that runs in the box
/// (``BoxPortPrompt``), which works over SSH too.
///
/// Boot-time `--publish-port` (``BoxRunRequest/publishPorts``) is the
/// owner's own flag and needs no question. These are ports nobody named, so
/// each one asks. The answers live in ``BoxVMRecord`` beside the boxToMac
/// ones and outlast the VM.
///
/// Compiled into two modules like `BoxVMBoot.swift`:
/// `Packages/rv-microvm/Sources/RVMicroVMCore/BoxPortForward.swift` is a
/// symlink to this file. Keep it pure: no imports, no I/O, no clock reads.

// MARK: - What the guest is listening on

/// Reads the guest's `/proc/net/tcp` and `/proc/net/tcp6` text (the guest
/// relay sends both, unparsed, on a `list` request).
package enum BoxGuestListeners {
    /// TCP state LISTEN in `/proc/net/tcp*`.
    static let listenState = "0A"

    /// Ports in LISTEN on an address the Mac can be bridged to: guest
    /// loopback (127/8, ::1, v4-mapped 127/8) or any address (0.0.0.0, ::).
    /// The guest has no network card, so nothing else is reachable anyway;
    /// any other bound address is skipped. Lines that do not parse are
    /// skipped, never fatal.
    package static func ports(procNet text: String) -> Set<Int> {
        var out = Set<Int>()
        for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            // "sl local_address rem_address st ..."
            guard fields.count >= 4, fields[0].hasSuffix(":"), fields[3] == Substring(listenState) else { continue }
            let local = fields[1].split(separator: ":")
            guard local.count == 2, let port = Int(local[1], radix: 16), BoxPortGrants.isPort(port),
                isBridgeable(address: local[0])
            else { continue }
            out.insert(port)
        }
        return out
    }

    /// `address` as `/proc/net/tcp*` prints it: one or four 32-bit words in
    /// hex, each in the kernel's (little-endian) byte order.
    static func isBridgeable(address: Substring) -> Bool {
        let hex = address.uppercased()
        guard hex.allSatisfy({ $0.isHexDigit }) else { return false }
        switch hex.count {
        case 8:
            return hex == "00000000" || hex.hasSuffix("7F")
        case 32:
            if hex == String(repeating: "0", count: 32) { return true }
            if hex == "00000000000000000000000001000000" { return true }
            // ::ffff:a.b.c.d: words 0,0,0000FFFF (as FFFF0000), then the IPv4 word.
            let mapped = "0000000000000000FFFF0000"
            guard hex.hasPrefix(mapped) else { return false }
            let ipv4 = String(hex.dropFirst(mapped.count))
            return ipv4 == "00000000" || ipv4.hasSuffix("7F")
        default:
            return false
        }
    }
}

// MARK: - The wire to the guest relay

/// One guest unix socket (`fwd=` in the guest relay, root only), relayed
/// out to the holder. Each connection starts with one line: `list` gets the
/// guest's `/proc/net/tcp` and `tcp6` text and is closed; a port number
/// (`3000`) is joined to guest 127.0.0.1:3000 (::1 when that refuses) and
/// carries the browser's bytes from then on. A refused connect closes.
package enum BoxPortForwardWire {
    package static let guestSocket = "/run/rv/fwd.sock"
    package static let hostSocketName = "fwd.sock"
    package static let listRequest = "list\n"
    /// A `list` answer larger than this is cut and read as what arrived.
    package static let maxListBytes = 1 << 20

    /// The guest relay argument for the forward socket.
    package static func guestArgument(socket: String = guestSocket) -> String { "fwd=\(socket)" }

    /// The first line of a forwarded connection, nil for a port that is not one.
    package static func connectRequest(port: Int) -> String? {
        BoxPortGrants.isPort(port) ? "\(port)\n" : nil
    }
}

// MARK: - The owner's answers

extension BoxVMRecord {
    /// Answers about box ports opened on the Mac (asked once per port).
    package var forwardGrants: BoxPortGrants {
        BoxPortGrants(allowed: Set(forwardAllowed ?? []), refused: Set(forwardRefused ?? []))
    }

    /// Records the owner's one answer about box port `port`.
    package mutating func recordForward(_ port: Int, yes: Bool) {
        var grants = forwardGrants
        grants.record(port, yes: yes)
        forwardAllowed = grants.allowed.sorted()
        forwardRefused = grants.refused.sorted()
    }
}

/// What the owner said about one port.
package enum BoxPortAnswer: UInt16, Equatable, Sendable {
    /// Nothing: no question was put, or it went unanswered. Opens nothing
    /// and records nothing.
    case none
    case yes
    case no

    package var allows: Bool? {
        switch self {
        case .none: nil
        case .yes: true
        case .no: false
        }
    }
}

/// Why a listening box port is not offered to the Mac.
package enum BoxForwardSkip: Equatable, Sendable {
    /// Below 1024: the Mac side would need privileges rv never takes.
    case privileged
    /// One of rv's own relayed ports (its proxy, gateway, MCP bridge), or a
    /// port already published at boot: the guest relay listens there itself.
    case rvPort
    /// The owner said no for this project.
    case refused
}

package enum BoxForwardDecision: Equatable, Sendable {
    case open
    case ask
    case skip(BoxForwardSkip)
}

package enum BoxPortForward {
    package static let lowestPort = 1024

    /// What to do about box port `port`. `reserved` are rv's relayed ports
    /// and the ports published at boot.
    package static func decide(_ port: Int, grants: BoxPortGrants, reserved: Set<Int>) -> BoxForwardDecision {
        guard BoxPortGrants.isPort(port), port >= lowestPort else { return .skip(.privileged) }
        guard reserved.contains(port) == false else { return .skip(.rvPort) }
        if grants.allowed.contains(port) { return .open }
        if grants.refused.contains(port) { return .skip(.refused) }
        return .ask
    }

    /// The guest kernel's default `ip_local_port_range`. A listener here
    /// took a port the kernel picked, as a sign-in's OAuth callback does,
    /// not a dev server's chosen one: its `/` is usually a blank page.
    package static let ephemeralPorts = 32768...60999

    package static func isEphemeral(_ port: Int) -> Bool { ephemeralPorts.contains(port) }

    /// Whether a yes opens the browser at the port: a dev server's yes
    /// does; an ephemeral listener waits for the browser to come back to it.
    package static func shouldBrowse(port: Int) -> Bool { isEphemeral(port) == false }

    package static func url(port: Int) -> String { "http://localhost:\(port)" }

    /// What the lines call the computer rv runs on.
    #if os(macOS)
    package static let here = "this Mac"
    #else
    package static let here = "this computer"
    #endif

    /// The line attached sessions see when a port opens.
    package static func openedLine(port: Int, on here: String = here) -> String {
        "box port \(port) is open on \(here): \(url(port: port))"
    }

    package static func busyLine(port: Int, on here: String = here) -> String {
        "box port \(port) is serving, but \(here) already uses \(port); not opened"
    }

    package static func refusedLine(port: Int) -> String {
        "box port \(port) stays in the box (you said no for this project)"
    }

    /// A question on a terminal that got no answer.
    package static func laterLine(port: Int) -> String {
        "box port \(port) stays in the box; rv asks again the next time this box starts"
    }

    /// The question, asked once per port per project. The project name and
    /// port travel as `argv`, never inside the script.
    package static let askScript = """
        on run argv
          set p to item 2 of argv
          set q to "An agent in the box for " & item 1 of argv & " is serving on port " & p & ¬
            "." & return & return & "Open it at http://localhost:" & p & " on this Mac? rv remembers your answer for this project."
          try
            set r to display dialog q with title "rv" buttons {"Don't Allow", "Allow"} ¬
              default button "Allow" cancel button "Don't Allow" giving up after 120
          on error number -128
            return "no"
          end try
          if gave up of r then return "none"
          if button returned of r is "Allow" then return "yes"
          return "no"
        end run
        """

    /// The question for an ephemeral port (``isEphemeral(_:)``), with the
    /// same arguments and answers as ``askScript``.
    package static let listenerAskScript = """
        on run argv
          set p to item 2 of argv
          set q to "A program in the box for " & item 1 of argv & " is listening on port " & p & ¬
            ", often a sign-in page waiting for your browser to come back." & return & return & ¬
            "Let this Mac reach it at http://localhost:" & p & "? rv remembers your answer for this project."
          try
            set r to display dialog q with title "rv" buttons {"Don't Allow", "Allow"} ¬
              default button "Allow" cancel button "Don't Allow" giving up after 120
          on error number -128
            return "no"
          end try
          if gave up of r then return "none"
          if button returned of r is "Allow" then return "yes"
          return "no"
        end run
        """

    /// argv for `/usr/bin/osascript` that asks about `port`.
    package static func askArguments(projectName: String, port: Int) -> [String] {
        let name = projectName.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7f }
        let script = isEphemeral(port) ? listenerAskScript : askScript
        return ["-e", script, "--", String(String.UnicodeScalarView(name).prefix(80)), String(port)]
    }

    /// The dialog's answer: true for yes, false for no, nil for anything
    /// else (it gave up, failed, or printed something unexpected). Nil
    /// opens nothing and records nothing.
    package static func answer(osascriptOutput: String, exitStatus: Int32) -> Bool? {
        guard exitStatus == 0 else { return nil }
        switch osascriptOutput.trimmedASCIISpace() {
        case "yes": return true
        case "no": return false
        default: return nil
        }
    }
}

extension String {
    fileprivate func trimmedASCIISpace() -> String {
        let set: Set<Character> = [" ", "\n", "\r", "\t", "\r\n"]
        var view = Substring(self)
        while let first = view.first, set.contains(first) { view.removeFirst() }
        while let last = view.last, set.contains(last) { view.removeLast() }
        return String(view)
    }
}

// MARK: - The page

/// What `rv-microvm run` writes to its terminal when a dev server's page
/// should open: `rv`, which has the person's desktop, reads it there. A
/// private OSC, as ``BoxSteppedAway``: a terminal that sees one ignores it.
/// Only the run may write one, so ``Guard`` breaks any the box prints.
package enum BoxPageMark {
    static let privateOSC = Array("\u{1B}]6973;".utf8)
    private static let opening = privateOSC + Array("rv-open-port;".utf8)
    private static let end: UInt8 = 0x07

    package static func mark(port: Int) -> [UInt8] {
        opening + Array(String(port).utf8) + [end]
    }

    /// Finds the marks in what `rv` reads. The bytes themselves go on.
    package struct Scanner: Sendable {
        private var matched = 0
        private var digits: [UInt8] = []

        package init() {}

        /// The ports whose marks end in `chunk`.
        package mutating func feed(_ chunk: some Sequence<UInt8>) -> [Int] {
            var ports: [Int] = []
            for byte in chunk {
                guard matched == opening.count else {
                    matched = byte == opening[matched] ? matched + 1 : (byte == opening[0] ? 1 : 0)
                    continue
                }
                if (0x30...0x39).contains(byte), digits.count < 5 {
                    digits.append(byte)
                    continue
                }
                if byte == end, let port = Int(String(decoding: digits, as: UTF8.self)), BoxPortGrants.isPort(port) {
                    ports.append(port)
                }
                digits = []
                matched = byte == opening[0] ? 1 : 0
            }
            return ports
        }
    }

    /// Breaks rv's private marks in what the box prints, also one split
    /// over several writes: a cancel byte goes in before its last byte, where
    /// a terminal drops the sequence.
    package struct Guard: Sendable {
        private static let cancel: UInt8 = 0x18
        private var matched = 0

        package init() {}

        package mutating func pass(_ chunk: [UInt8]) -> [UInt8] {
            var breaks: [Int] = []
            for (index, byte) in chunk.enumerated() {
                guard byte == privateOSC[matched] else {
                    matched = byte == privateOSC[0] ? 1 : 0
                    continue
                }
                matched += 1
                if matched == privateOSC.count {
                    breaks.append(index)
                    matched = 0
                }
            }
            guard breaks.isEmpty == false else { return chunk }
            var out = chunk
            for index in breaks.reversed() { out.insert(Self.cancel, at: index) }
            return out
        }
    }
}

// MARK: - The watch

/// One boot's view of the guest's listening ports. A value: the holder
/// feeds it each `list` answer and the owner's answers, and performs the
/// actions it returns.
///
/// At most one question is open at a time, each port is asked at most once
/// per boot (an unanswered question is not asked again until the next boot),
/// and at most ``maxAsks`` questions are asked per boot, so an agent that
/// opens many ports cannot flood the owner with dialogs. A Mac listener
/// closes once its guest port has been gone for ``closeAfterMisses`` lists
/// in a row, so a dev server restarting does not flap.
package struct BoxPortWatch: Equatable, Sendable {
    package static let maxAsks = 16
    package static let maxOpen = 32
    package static let closeAfterMisses = 3

    package enum Action: Equatable, Sendable {
        /// Bind the Mac's 127.0.0.1:port into the guest's. `browse` is true
        /// right after the owner's yes to a dev-server port (the holder
        /// opens the browser), never for an ephemeral one.
        case open(Int, browse: Bool)
        case ask(Int)
        case close(Int)
        /// One line for the attached sessions.
        case note(String)
    }

    /// rv's relayed and published ports at boot.
    package let reserved: Set<Int>
    /// The ports joining runs' relay lanes listen on (``BoxSeatLanes``),
    /// rv's own as long as their lane is open.
    package private(set) var laneReserved: Set<Int> = []
    package private(set) var open: Set<Int> = []
    package private(set) var asked: Set<Int> = []
    package private(set) var pending: Int?
    /// Box ports whose Mac port was taken; tried again once the guest port
    /// goes away and comes back.
    package private(set) var busy: Set<Int> = []
    package private(set) var listening: Set<Int> = []
    private var misses: [Int: Int] = [:]
    private var noted: Set<Int> = []

    package init(reserved: Set<Int>) {
        self.reserved = reserved
    }

    private var rvPorts: Set<Int> { reserved.union(laneReserved) }

    /// A relay lane opened on `ports`: they are rv's, never offered, and
    /// one already opened on the Mac closes.
    package mutating func reserveLane(_ ports: [Int]) -> [Action] {
        laneReserved.formUnion(ports)
        var actions: [Action] = []
        for port in ports.sorted() where open.remove(port) != nil {
            misses[port] = nil
            actions.append(.close(port))
        }
        return actions
    }

    /// The lane on `ports` closed; they may be offered again.
    package mutating func releaseLane(_ ports: [Int]) {
        laneReserved.subtract(ports.filter { !reserved.contains($0) })
    }

    /// A fresh `list` answer.
    package mutating func observe(_ ports: Set<Int>, grants: BoxPortGrants) -> [Action] {
        var actions: [Action] = []
        for port in open.sorted() where !ports.contains(port) {
            let count = (misses[port] ?? 0) + 1
            if count >= Self.closeAfterMisses {
                open.remove(port)
                misses[port] = nil
                actions.append(.close(port))
            } else {
                misses[port] = count
            }
        }
        for port in ports where open.contains(port) { misses[port] = nil }
        busy.formIntersection(ports)
        listening = ports
        for port in ports.sorted() where !open.contains(port) && !busy.contains(port) {
            switch BoxPortForward.decide(port, grants: grants, reserved: rvPorts) {
            case .skip(.refused):
                if noted.insert(port).inserted { actions.append(.note(BoxPortForward.refusedLine(port: port))) }
            case .skip:
                continue
            case .open:
                guard open.count < Self.maxOpen else { continue }
                open.insert(port)
                actions.append(.open(port, browse: false))
            case .ask:
                guard pending == nil, !asked.contains(port), asked.count < Self.maxAsks else { continue }
                pending = port
                asked.insert(port)
                actions.append(.ask(port))
            }
        }
        return actions
    }

    /// The owner's answer to the open question about `port`: true, false,
    /// or nil when there was none (the dialog gave up or failed). The
    /// caller records a true or false in ``BoxVMRecord`` and passes the
    /// updated grants to the next ``observe(_:grants:)``.
    package mutating func answered(_ port: Int, yes: Bool?) -> [Action] {
        guard pending == port else { return [] }
        pending = nil
        guard yes == true, listening.contains(port), !open.contains(port), open.count < Self.maxOpen,
            BoxPortForward.decide(port, grants: BoxPortGrants(allowed: [port]), reserved: rvPorts) == .open
        else { return [] }
        open.insert(port)
        return [.open(port, browse: BoxPortForward.shouldBrowse(port: port))]
    }

    /// The open question, while its port still listens. One whose port has
    /// gone is dropped, and its port asked about again if it comes back: a
    /// terminal question can wait long for someone to come.
    package mutating func question() -> Int? {
        guard let port = pending, listening.contains(port) == false else { return pending }
        pending = nil
        asked.remove(port)
        return nil
    }

    /// The Mac port was taken: the box port stays in the box until it
    /// comes back.
    package mutating func openFailed(_ port: Int) -> [Action] {
        guard open.remove(port) != nil else { return [] }
        misses[port] = nil
        busy.insert(port)
        return [.note(BoxPortForward.busyLine(port: port))]
    }
}
