#if os(Linux)
import Foundation
import Glibc
import RVDomain
import RVIsolationCore
import Synchronization
import Testing
@testable import RVIsolation

/// A box from the launch of its agent to its work in the project (Linux),
/// with a script in place of `rv-microvm`. A real VM does the same in
/// `Scripts/firecracker-box-e2e.sh`.
@Suite("An agent or a command in a Linux box")
struct LinuxBoxLaunchTests {
    @Test func itsWorkComesHomeThroughTheCopy() throws {
        let box = try OpenLinuxBox { fixture in
            try fixture.write("a", "one\n")
            try fixture.write("gone", "one\n")
        }
        let helper = try StandInHelper(for: box, work: """
            echo three > a
            rm gone
            mkdir -p new && echo n > new/n
            """)
        try box.fixture.write("mine", "mine\n")
        let before = ProjectCopyFixture.state(box.fixture.project)
        let running = try helper.launch().get()
        try box.waitForEnd()
        let arguments = helper.arguments
        #expect(helper.value("--workspace") == box.fixture.project)
        #expect(helper.value("--source") == box.root)
        #expect(helper.value("--root") == box.fixture.config.path + "/microvm")
        #expect(helper.value("--box-id") == BoxProjectIdentity.id(forCanonicalProject: box.fixture.project)?.rawValue)
        let command = try #require(arguments.firstIndex(of: "--"))
        #expect(arguments[(command + 1)...].contains("/usr/local/bin/claude") && arguments.last == "--version")
        // The project is as you left it until the box ends.
        #expect(ProjectCopyFixture.state(box.fixture.project) == before)
        #expect(box.text("a") == "three\n" && box.text("new/n") == "n\n")
        #expect(box.text("gone") == nil)
        #expect(box.supervisor.runtimeFacts().map(\.id) == [running.id.rawValue])

        guard case .landed(let record, _) = BoxLanding.run(try box.machine()) else {
            Issue.record("it did not land")
            return
        }
        #expect(record.files == 3 && record.leftInBox == nil)
        #expect(box.fixture.text("a") == "three\n" && box.fixture.text("new/n") == "n\n")
        #expect(box.fixture.text("gone") == nil)
        #expect(box.fixture.text("mine") == "mine\n")
        #expect(box.records.map(\.kind) == [.created, .runtimeStarted, .runtimeEnded, .closed])
    }

    @Test func aTerminalIsTheHelpersOwn() throws {
        let box = try OpenLinuxBox { try $0.write("a", "one\n") }
        let helper = try StandInHelper(for: box, work: "stty size < /dev/tty > size")
        _ = try helper.launch(io: .pseudoTerminal(rows: 33, columns: 99)).get()
        try box.waitForEnd()
        #expect(box.text("size") == "33 99\n")
    }

    /// The helper says why it can't start (125) and never says it began.
    @Test func aVMThatDoesNotStartLeavesTheBoxOpen() throws {
        let box = try OpenLinuxBox { try $0.write("a", "one\n") }
        let helper = try StandInHelper(for: box, starts: false, work: "exit 125")
        guard case .failure = helper.launch() else {
            Issue.record("a box ran without its VM")
            return
        }
        #expect(box.isOpen && box.fixture.text("a") == "one\n" && box.text("a") == "one\n")
        let again = try StandInHelper(for: box, work: "echo three > a")
        _ = try again.launch().get()
        try box.waitForEnd()
        #expect(box.text("a") == "three\n")
    }

    /// A command that is no agent runs in the box as one does, without an
    /// agent's home, and what it deletes is gone from the project too.
    @Test func aCommandRunsThereToo() throws {
        let box = try OpenLinuxBox { fixture in
            try fixture.write("a", "one\n")
            try fixture.write("gone", "one\n")
        }
        let helper = try StandInHelper(for: box, work: "echo two > a\nrm gone")
        _ = try helper.launch(executable: "/bin/bash").get()
        try box.waitForEnd()
        #expect(helper.value("--box-id") == BoxProjectIdentity.id(forCanonicalProject: box.fixture.project)?.rawValue)
        #expect(helper.value("--box-agent") == "shell" && helper.value("--box-home-stage") == nil)
        #expect(box.text("a") == "two\n" && box.text("gone") == nil)
    }

    /// Only rv's own image, and only in a VM.
    @Test func nothingElseRunsThere() throws {
        let box = try OpenLinuxBox { try $0.write("a", "one\n") }
        let helper = try StandInHelper(for: box, work: "echo three > a")
        let refused = helper.launch(image: "alpine:3.20")
        guard case .failure(.apply(.resourceStagingFailed(let why))) = refused else {
            Issue.record("another image ran: \(refused)")
            return
        }
        #expect(why == "this image (on Linux a box boots only rv's own)")
        let command = try #require(IsolatedCommand(executable: "/bin/true"))
        guard case .failure(.apply) = box.supervisor.launchLegacy(
            host: nil, command: command, plan: compileContainedPlan(workspace: box.supervisor.snapshot.policyWorkspace),
            io: .discard, admission: .failClosed, sessionStore: box.sessions)
        else {
            Issue.record("a command ran outside a VM")
            return
        }
        #expect(helper.arguments.isEmpty && box.text("a") == "one\n")
    }

    /// The host of a box nobody is at: once the agent is done, it lands the
    /// work and goes.
    @Test func theHostLandsWhatWasLeft() throws {
        let box = try OpenLinuxBox { try $0.write("a", "one\n") }
        let helper = try StandInHelper(for: box, work: "echo three > a")
        let server = try WorkspaceHostServer.start(
            supervisor: box.supervisor, configurationDirectory: box.fixture.config, sessionStore: box.sessions,
            admission: .failClosed
        ).get()
        defer { server.stop() }
        let options = try #require(MicroVMLaunchOptions(image: BoxAgentImage.current.reference))
        let started = server.launch(WorkspaceControlRequestFrame(payload: .launchRuntime(.init(
            executable: "/usr/local/bin/claude", arguments: ["--version"], microvm: options))))
        try #require(started.ok == true, "\(started)")
        #expect(server.waitForClose(timeout: .now() + 40))
        #expect(box.fixture.text("a") == "three\n" && box.fixture.copies.isEmpty)
        #expect(helper.value("--source") == box.root)
        let record = try #require(BoxLandingLog(configDirectory: box.fixture.config).records().first)
        #expect(record.by == .rv && record.files == 1 && record.project == box.fixture.project && record.stuck == nil)
        #expect(box.records.last?.kind == .closed)
    }

    /// A refused close ends the host all the same: one that stayed would
    /// keep the project from opening again.
    @Test func aRefusedCloseEndsTheHost() throws {
        let box = try OpenLinuxBox { try $0.write("a", "one\n") }
        let server = try WorkspaceHostServer.start(
            supervisor: box.supervisor, configurationDirectory: box.fixture.config, sessionStore: box.sessions,
            admission: .failClosed
        ).get()
        defer { server.stop() }
        try ProjectCopyFixture.write(box.root + "/a", "box\n")
        try box.fixture.write("a", "mine\n")
        let reply = server.close(WorkspaceControlRequestFrame(payload: .closeWorkspace))
        #expect(reply.message.ok == false && reply.message.code == .publishRejected && reply.retire)
        #expect(box.records.last?.kind == .closed && box.fixture.text("a") == "mine\n")
        #expect(box.fixture.copies.count == 1 && box.fixture.copies.first?.hasPrefix("kept-") == true)
    }
}

/// A script that `box` runs in place of `rv-microvm`: it does `work` on a
/// copy of `--source`, as the agent does in the VM, and leaves the tree where
/// the VM's holder leaves it. With `stays` the command goes on after `work`
/// until its box ends, in a holder of its own as the VM has one.
struct StandInHelper {
    let box: OpenLinuxBox
    private let folder: String
    private var said: String { folder + "/arguments" }

    init(for box: OpenLinuxBox, starts: Bool = true, stays: Bool = false, work: String) throws {
        self.box = box
        folder = box.fixture.config.path + "/stand-in-\(UUID().uuidString)"
        let tar = BoxProjectExport.guestArguments(projectPath: "GUEST")
            .map { $0 == "GUEST" ? "\"$guest\"" : "'\($0)'" }.joined(separator: " ")
        try ProjectCopyFixture.write(folder + "/rv-microvm", """
            #!/bin/sh
            set -e
            for argument in "$@"; do printf '%s\\n' "$argument" >> '\(said)'; done
            while [ "$1" != -- ]; do
                case "$1" in
                    --root) root=$2 ;;
                    --source) source=$2 ;;
                    --box-id) id=$2 ;;
                    --nonce) nonce=$2 ;;
                esac
                shift
            done
            if \(stays); then
                setsid '\(folder)/holder' "$root/projects/$id" "$source" > /dev/null 2>&1 &
                while [ ! -e "$root/projects/$id/seats.json" ]; do sleep 0.02; done
                printf %s "$nonce" >&3
                while kill -0 $!; do sleep 0.02; done
                exit 129
            fi
            guest='\(folder)/guest'
            cp -a "$source" "$guest"
            cd "$guest"
            \(starts ? "printf %s \"$nonce\" >&3" : ":")
            \(work)
            home="$root/projects/$id/homecoming"
            mkdir -p "$home"
            \(tar) > "$home/tree.part"
            mv "$home/tree.part" "$home/tree.tar"
            """, mode: 0o755)
        try ProjectCopyFixture.write(folder + "/holder", """
            #!/bin/bash
            set -e
            guest='\(folder)/guest' home=$1/homecoming
            mkdir -p "$home"
            exec 9> "$1/vm.lock"
            flock 9
            cp -a "$2" "$guest"
            cd "$guest"
            leave() {
                kill "$command"
                \(tar) > "$home/tree.part"
                mv "$home/tree.part" "$home/tree.tar"
                cp "$home/session" "$home/tree.session"
                rm "$1/seats.json"
                exit 0
            }
            printf \(String(repeating: "0123456789abcdef", count: 2)) > "$home/session"
            \(work)
            sleep 300 9>&- &
            command=$!
            trap 'leave "$1"' TERM
            printf '{"schema":1,"holderPID":%d,"seats":[{"agent":"claude","ordinal":0,"detached":false}]}' $$ > "$1/seats.part"
            mv "$1/seats.part" "$1/seats.json"
            wait
            """, mode: 0o755)
        box.supervisor.boxHelperBox.withLock { $0 = folder + "/rv-microvm" }
    }

    /// Starts the holder alone, as one that outlived its host.
    func hold() throws {
        let place = try box.layout()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/setsid")
        process.arguments = [folder + "/holder", place.directory, box.root]
        try BoxVMEndingTests.start(process)
        let deadline = Date().addingTimeInterval(30)
        while access(place.seatRoster, F_OK) != 0, Date() < deadline { usleep(20_000) }
        try #require(access(place.seatRoster, F_OK) == 0)
    }

    func launch(
        executable: String = "/usr/local/bin/claude", image: String = BoxAgentImage.current.reference,
        io: IsolatedIO = .discard
    ) -> Result<RunningRuntime, WorkspaceSessionError> {
        guard let command = IsolatedCommand(executable: executable, arguments: ["--version"]),
            let options = MicroVMLaunchOptions(image: image)
        else { return .failure(.apply(.backendMismatch)) }
        return box.supervisor.launchLegacy(
            host: nil, command: command, plan: compileContainedPlan(workspace: box.supervisor.snapshot.policyWorkspace),
            io: io, microVM: options, admission: .failClosed, sessionStore: box.sessions)
    }

    /// What rv ran it with.
    var arguments: [String] {
        ProjectCopyFixture.text(said)?.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
            .map(String.init) ?? []
    }

    func value(_ option: String) -> String? {
        let arguments = arguments
        return arguments.firstIndex(of: option).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
    }
}

extension OpenLinuxBox {
    var sessions: RuntimeSessionStore { .file(WorkspaceHostLocation.runtimeLog(in: fixture.config)) }

    /// Until every run has ended and its work is in the copy. A terminal's
    /// run reads as ended before that.
    func waitForEnd() throws {
        func isOver() -> Bool {
            let records = records
            return records.filter { $0.kind == .runtimeStarted }.allSatisfy { started in
                records.contains { $0.kind == .runtimeEnded && $0.runtime == started.runtime }
            }
        }
        let deadline = Date().addingTimeInterval(30)
        while isOver() == false, Date() < deadline { usleep(20_000) }
        try #require(isOver(), "the agent never ended")
    }
}
#endif
