import Foundation
@testable import RVCLI
import Testing

/// Fake box helpers need setsid and perl (to set argv), as on Linux CI.
private let canFakeBoxHelpers = FileManager.default.isExecutableFile(atPath: "/usr/bin/setsid")
    && FileManager.default.isExecutableFile(atPath: "/usr/bin/perl")
    && FileManager.default.fileExists(atPath: "/proc/self")

private func processArguments() -> [String] {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/ps")
    process.arguments = ["-A", "-o", "args="]
    let pipe = Pipe()
    process.standardOutput = pipe
    guard (try? process.run()) != nil else { return [] }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
}

/// install.sh in rv ink: the header, the steps' finished lines, motion only
/// on a terminal, the upgrade's kept copy and rollback, the PATH line, and
/// the idle box helper stop. Fixture stages print a version and log every
/// `rv setup` they run (with its RV_FROM_INSTALL contract) to $HOME/setup.log.
@Suite struct InstallScriptInkTests {
    private static let script: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("install.sh")
    private static let absentTrustManifest = "/var/empty/rv-install-tests/no-peer-trust.json"

    struct Sandbox {
        let root: URL
        var home: URL { root.appendingPathComponent("home") }
        var bin: URL { home.appendingPathComponent(".local/bin") }
        var shim: URL { root.appendingPathComponent("shim") }
        var setupLog: String { (try? String(contentsOf: home.appendingPathComponent("setup.log"), encoding: .utf8)) ?? "" }
        /// The RV_INSTALL_* contract the last `rv setup` was given, sorted.
        var setupEnvironment: String { (try? String(contentsOf: home.appendingPathComponent("setup.env"), encoding: .utf8)) ?? "" }

        /// Where rvd's socket goes on Linux; a Mac has none.
        let runtime: URL?

        init(darwin: Bool = true) throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("rv-install-ink-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("home"), withIntermediateDirectories: true)
            runtime = darwin ? nil : root.appendingPathComponent("runtime")
            if let runtime {
                try FileManager.default.createDirectory(
                    at: runtime, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            let os = darwin ? "Darwin" : "Linux"
            let arch = darwin ? "arm64" : "x86_64"
            try writeExecutableScript(
                at: shim.appendingPathComponent("uname"),
                source: "#!/bin/sh\nif [ \"$1\" = -s ]; then echo \(os); exit 0; fi\nif [ \"$1\" = -m ]; then echo \(arch); exit 0; fi\necho \(os)\n")
            try writeExecutableScript(at: shim.appendingPathComponent("sw_vers"), source: "#!/bin/sh\necho 26.0\n")
        }

        /// A local stage whose `rv --version` prints `version` and whose
        /// `rv setup` logs its contract and exits `setupExit` (or `rollbackExit`
        /// when RV_FROM_INSTALL=rollback). `rv upgrade --rehearse` logs and
        /// exits `rehearseExit`. `extra` names more helpers to ship.
        func stage(_ version: String, setupExit: Int = 0, rollbackExit: Int = 0, rehearseExit: Int = 0, extra: [String] = []) throws -> URL {
            let src = root.appendingPathComponent("stage-\(version)-\(UUID().uuidString)")
            try writeExecutableScript(
                at: src.appendingPathComponent("rv"),
                source: """
                #!/bin/sh
                if [ "$1" = --version ]; then echo "\(version)"; exit 0; fi
                if [ "$1" = upgrade ]; then
                  printf 'v=\(version) from=%s lead=[%s] argv=%s\\n' "${RV_INSTALL_FROM_VERSION-}" "${RV_INSTALL_LEAD-}" "$*" >> "$HOME/rehearse.log"
                  exit \(rehearseExit)
                fi
                printf 'v=\(version) from=%s fromver=%s started=%s argv=%s\\n' "${RV_FROM_INSTALL-}" "${RV_INSTALL_FROM_VERSION-}" "${RV_INSTALL_STARTED_AT-}" "$*" >> "$HOME/setup.log"
                env | grep -E '^RV_INSTALL_(PAINTED|NEW_VERSION|PLATFORM|PATH_ADDED|BOX_PARTS)=' | sort > "$HOME/setup.env"
                if [ -n "${RV_INSTALL_BOX_PARTS-}" ]; then
                  while [ ! -f "$RV_INSTALL_BOX_PARTS/status" ]; do sleep 0.05; done
                  cat "$RV_INSTALL_BOX_PARTS/status" > "$HOME/box.status"
                fi
                if [ "${RV_FROM_INSTALL-}" = rollback ]; then exit \(rollbackExit); fi
                exit \(setupExit)

                """)
            for name in ["rv-cli", "rvd", "rv-workspace-host", "rv-isolation-exec"] + extra {
                try writeExecutableScript(at: src.appendingPathComponent(name), source: "#!/bin/sh\n# \(name) \(version)\nexit 0\n")
            }
            return src
        }

        func run(_ src: URL, _ environment: [String: String] = [:]) throws -> (status: Int32, stdout: String, stderr: String, seconds: Double) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [InstallScriptInkTests.script.path]
            process.environment = [
                "HOME": home.path,
                "PATH": shim.path + ":/usr/bin:/bin",
                "RV_INSTALL_BIN": src.path,
                "RV_INSTALL_TRUST_MANIFEST": InstallScriptInkTests.absentTrustManifest,
            ].merging(runtime.map { ["XDG_RUNTIME_DIR": $0.path] } ?? [:]) { $1 }.merging(environment) { $1 }
            let out = root.appendingPathComponent("stdout-\(UUID().uuidString)")
            let err = root.appendingPathComponent("stderr-\(UUID().uuidString)")
            try Data().write(to: out)
            try Data().write(to: err)
            process.standardOutput = try FileHandle(forWritingTo: out)
            process.standardError = try FileHandle(forWritingTo: err)
            let started = Date()
            try process.run()
            process.waitUntilExit()
            let seconds = Date().timeIntervalSince(started)
            return (
                process.terminationStatus,
                (try? String(contentsOf: out, encoding: .utf8)) ?? "",
                (try? String(contentsOf: err, encoding: .utf8)) ?? "",
                seconds
            )
        }

        func body(_ name: String) -> String {
            (try? String(contentsOf: bin.appendingPathComponent(name), encoding: .utf8)) ?? ""
        }
    }

    // MARK: Output

    /// What an agent running `curl | sh` sees: finished lines only, no
    /// escapes, no spinner, no carriage returns, no blank lines.
    @Test func nonTerminalOutputHasNoEscapesOrSpinner() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        let run = try box.run(try box.stage("0.4.0"), ["TERM": "xterm-256color"])
        #expect(run.status == 0, "\(run.stderr)")
        let lines = run.stdout.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.first == "rv install · 0.4.0 · macOS 26 · Apple Silicon", "\(run.stdout)")
        #expect(run.stdout.contains("\n  ✓ Got the guard           0.0 MB · local build ["), "\(run.stdout)")
        for text in [run.stdout, run.stderr] {
            #expect(text.contains("\u{1B}") == false, "\(text)")
            #expect(text.contains("\r") == false, "\(text)")
            #expect(text.contains("\n\n") == false, "\(text)")
            for frame in ["⠋", "⠙", "⠹", "…"] {
                #expect(text.contains(frame) == false, "\(text)")
            }
        }
        #expect(run.stderr.contains("◐ RV_INSTALL_TRUST_MANIFEST is set"))
    }

    /// With motion every step's spinner stays at least 450 ms, the ✓ lands
    /// grey then green, and the colours are Palette.swift's dark theme.
    @Test func motionHoldsEachStepAndPopsTheCheck() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        let run = try box.run(try box.stage("0.4.0"), ["RV_INSTALL_FORCE_PROGRESS": "1", "TERM": "xterm-256color"])
        #expect(run.status == 0, "\(run.stderr)")
        #expect(run.seconds >= 0.45)
        #expect(run.stdout.contains("\r\u{1B}[2K  \u{1B}[38;5;75m⠋\u{1B}[0m Getting the guard\u{1B}[38;5;244m…\u{1B}[0m"), "\(run.stdout.debugDescription)")
        let grey = try #require(run.stdout.range(of: "  \u{1B}[38;5;244m✓\u{1B}[0m Got the guard"))
        let green = try #require(run.stdout.range(of: "  \u{1B}[1;32m✓\u{1B}[0m Got the guard"))
        #expect(grey.upperBound < green.lowerBound)
        // The bold header: the badge, the word, the version, the machine
        // pushed right, 66 wide.
        let header = try #require(run.stdout.split(separator: "\n").first.map(String.init))
        #expect(header.hasPrefix("\u{1B}[1;7m rv \u{1B}[0m  \u{1B}[1minstall\u{1B}[0m  \u{1B}[38;5;244m0.4.0\u{1B}[0m "), "\(header.debugDescription)")
        #expect(header.hasSuffix("\u{1B}[38;5;244mmacOS 26 · Apple Silicon\u{1B}[0m"), "\(header.debugDescription)")
        #expect(InkSteps.stripEscapes(header).count == 66, "\(header.debugDescription)")
    }

    @Test func noColorKeepsMotionWithoutColour() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        let run = try box.run(try box.stage("0.4.0"), ["RV_INSTALL_FORCE_PROGRESS": "1", "NO_COLOR": "1"])
        #expect(run.status == 0, "\(run.stderr)")
        #expect(run.stdout.contains("\r\u{1B}[2K  ⠋ Getting the guard…"), "\(run.stdout.debugDescription)")
        #expect(run.stdout.contains("\u{1B}[3") == false)
        #expect(run.stdout.contains("\u{1B}[1;") == false)
        #expect(run.stdout.contains("✓ Got the guard"))
    }

    // MARK: The bold look (fresh installs)

    /// rv takes the screen after the guard: install.sh tells it what it
    /// drew (header, blank line, one step) so rv can fold that step into
    /// its verdict and give the header its pill.
    @Test func freshInstallTellsRvWhatItDrew() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        let run = try box.run(try box.stage("0.4.0"), ["SHELL": "/bin/zsh"])
        #expect(run.status == 0, "\(run.stderr)")
        let contract = box.setupEnvironment
        #expect(contract.contains("RV_INSTALL_PAINTED=3,1\n"), "\(contract)")
        #expect(contract.contains("RV_INSTALL_NEW_VERSION=0.4.0\n"), "\(contract)")
        #expect(contract.contains("RV_INSTALL_PLATFORM=macOS 26 · Apple Silicon\n"), "\(contract)")
        // An upgrade keeps its own look and gets none of it.
        #expect(try box.run(try box.stage("0.4.1")).status == 0)
        #expect(box.setupEnvironment.isEmpty, "\(box.setupEnvironment)")
    }

    /// Box parts come after the guard (B2): they land in the background
    /// while rv runs, rv sees their progress and status, and the installer
    /// waits for them before it ends.
    @Test func boxPartsLandInTheBackgroundWhileRvRuns() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        let parts = ["rv-pty-claim", "rv-microvm", "rv-guest-relay", "rv-macvm", "rv-macvm-agent"]
        let run = try box.run(try box.stage("0.4.0", extra: parts))
        #expect(run.status == 0, "\(run.stderr)")
        for part in parts {
            #expect(box.body(part).contains("\(part) 0.4.0"), "\(part)")
        }
        let status = (try? String(contentsOf: box.home.appendingPathComponent("box.status"), encoding: .utf8)) ?? ""
        #expect(status.hasPrefix("ok "), "\(status)")
        let contract = box.setupEnvironment
        let line = try #require(contract.split(separator: "\n").first { $0.hasPrefix("RV_INSTALL_BOX_PARTS=/") })
        // The job's directory is gone once the installer ends.
        #expect(FileManager.default.fileExists(atPath: String(line.dropFirst("RV_INSTALL_BOX_PARTS=".count))) == false)
        // The guard's step doesn't count them.
        #expect(run.stdout.contains("✓ Got the guard"), "\(run.stdout)")
    }

    /// A copy that stops part-way (a full disk) is no box part: the job says
    /// it failed, and the short file never takes the part's name.
    @Test func aBoxPartThatCannotBeCopiedIsNotPlaced() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        try writeExecutableScript(at: box.shim.appendingPathComponent("cp"), source: """
        #!/bin/sh
        for last in "$@"; do :; done
        case "$last" in
          */.rv-microvm.installing) printf 'short' > "$last"; exit 1 ;;
        esac
        exec /bin/cp "$@"

        """)
        let run = try box.run(try box.stage("0.4.0", extra: ["rv-pty-claim", "rv-microvm", "rv-guest-relay"]))
        #expect(run.status == 0, "\(run.stderr)")
        let status = (try? String(contentsOf: box.home.appendingPathComponent("box.status"), encoding: .utf8)) ?? ""
        #expect(status == "failed\n", "\(status)")
        let left = (try? FileManager.default.contentsOfDirectory(atPath: box.bin.path)) ?? []
        #expect(left.contains("rv-microvm") == false, "\(left)")
        #expect(left.contains(".rv-microvm.installing") == false, "\(left)")
    }

    /// A copy that fails stops the install and leaves no half-written file.
    @Test(arguments: ["rv-judge", "rv-pty-claim", "rv-microvm", "RVApprovals.app"])
    func aFailedCopyLeavesNoHalfWrittenFile(name: String) throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        #expect(try box.run(try box.stage("0.3.0")).status == 0)
        let src = try box.stage("0.4.0", extra: ["rv-judge", "rv-pty-claim", "rv-microvm", "rv-guest-relay"])
        try FileManager.default.createDirectory(
            at: src.appendingPathComponent("RVApprovals.app/Contents"), withIntermediateDirectories: true)
        try writeExecutableScript(at: box.shim.appendingPathComponent("cp"), source: """
        #!/bin/sh
        for last in "$@"; do :; done
        case "$last" in
          */.\(name).installing) printf 'short' > "$last"; exit 1 ;;
        esac
        exec /bin/cp "$@"

        """)
        let run = try box.run(src)
        #expect(run.status != 0)
        for directory in [box.bin, box.home.appendingPathComponent("Applications")] {
            let left = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            #expect(left.contains { $0.hasSuffix(".installing") } == false, "\(left)")
        }
    }

    /// Linux has no box parts to fetch later: nothing waits.
    @Test func linuxFreshInstallHasNoBoxPartsJob() throws {
        let box = try Sandbox(darwin: false)
        defer { try? FileManager.default.removeItem(at: box.root) }
        let run = try box.run(try box.stage("0.4.0"))
        #expect(run.status == 0, "\(run.stderr)")
        #expect(box.setupEnvironment.contains("RV_INSTALL_BOX_PARTS=\n"), "\(box.setupEnvironment)")
    }

    // MARK: Upgrade

    @Test func upgradeSwapsKeepsTheOldCopyAsideAndDropsItOnceSetupWorks() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        #expect(try box.run(try box.stage("0.3.0")).status == 0)
        let run = try box.run(try box.stage("0.4.0"))
        #expect(run.status == 0, "\(run.stderr)")
        #expect(run.stdout.hasPrefix("rv 0.3.0 → 0.4.0 · macOS 26 · Apple Silicon\n"), "\(run.stdout)")
        #expect(run.stdout.contains("✓ Swapped in 0.4.0, kept 0.3.0 aside ["), "\(run.stdout)")
        #expect(box.body("rvd").contains("rvd 0.4.0"))
        #expect(FileManager.default.fileExists(atPath: box.bin.appendingPathComponent(".rv-previous").path) == false)
        let log = box.setupLog.split(separator: "\n")
        #expect(log.count == 2, "\(box.setupLog)")
        #expect(log.last?.hasPrefix("v=0.4.0 from=upgrade fromver=0.3.0 started=") == true, "\(box.setupLog)")
        let started = log.last.flatMap { $0.split(separator: " ").first { $0.hasPrefix("started=") } }
        let seconds = started.flatMap { Double($0.dropFirst("started=".count)) }
        #expect((seconds ?? 0) > 1_700_000_000, "\(box.setupLog)")
    }

    /// Setup exits 75 when the new rvd does not answer: the old binaries go
    /// back (rvd last), the old setup restarts the old rvd, and rv says so.
    @Test func upgradePutsTheOldVersionBackWhenRvdDoesNotAnswer() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        #expect(try box.run(try box.stage("0.3.0")).status == 0)
        let run = try box.run(try box.stage("0.4.0", setupExit: 75, extra: ["rv-judge"]))
        #expect(run.status == 75, "\(run.stderr)")
        for name in ["rv-cli", "rvd", "rv-workspace-host"] {
            #expect(box.body(name).contains("\(name) 0.3.0"), "\(name): \(box.body(name))")
        }
        #expect(box.body("rv").contains("echo \"0.3.0\""))
        // rv-judge came with 0.4.0 only, so it goes with it.
        #expect(FileManager.default.fileExists(atPath: box.bin.appendingPathComponent("rv-judge").path) == false)
        #expect(FileManager.default.fileExists(atPath: box.bin.appendingPathComponent(".rv-previous").path) == false)
        #expect(run.stdout.contains("✓ Put 0.3.0 back, rvd is answering ["), "\(run.stdout)")
        #expect(run.stdout.contains("◆ rv 0.3.0 is still guarding this Mac. Nothing was lost.\n> What went wrong: rv doctor\n"), "\(run.stdout)")
        let log = box.setupLog
        #expect(log.contains("v=0.4.0 from=upgrade fromver=0.3.0"), "\(log)")
        #expect(log.contains("v=0.3.0 from=rollback fromver= started= argv=setup\n"), "\(log)")
    }

    /// A full disk between the first and the last file: the old version comes
    /// back whole, and no setup runs on a mix of two versions.
    @Test func anUpgradeThatStopsHalfwayPutsTheOldVersionBack() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        let rules = "rv_RVPacks.bundle"
        func stage(_ version: String, extra: [String] = []) throws -> URL {
            let src = try box.stage(version, extra: extra)
            let packs = src.appendingPathComponent(rules)
            try FileManager.default.createDirectory(at: packs, withIntermediateDirectories: true)
            try Data("rules \(version)\n".utf8).write(to: packs.appendingPathComponent("core.json"))
            return src
        }
        #expect(try box.run(try stage("0.3.0")).status == 0)
        let src = try stage("0.4.0", extra: ["rv-judge"])
        try writeExecutableScript(at: box.shim.appendingPathComponent("cp"), source: """
        #!/bin/sh
        for last in "$@"; do :; done
        case "$last" in
          */.local/bin/\(rules)) mkdir -p "$last"; echo "cp: No space left on device" >&2; exit 1 ;;
        esac
        exec /bin/cp "$@"

        """)
        let run = try box.run(src)
        #expect(run.status != 0)
        #expect(run.stderr.contains("The upgrade stopped halfway. rv 0.3.0 is back in place."), "\(run.stderr)")
        #expect(box.body("rv").contains("echo \"0.3.0\""))
        for name in ["rv-cli", "rvd", "rv-workspace-host"] {
            #expect(box.body(name).contains("\(name) 0.3.0"), "\(name): \(box.body(name))")
        }
        #expect(box.body("\(rules)/core.json") == "rules 0.3.0\n")
        for name in ["rv-judge", ".rv-previous"] {
            #expect(FileManager.default.fileExists(atPath: box.bin.appendingPathComponent(name).path) == false, "\(name)")
        }
        #expect(box.setupLog.contains("0.4.0") == false, "\(box.setupLog)")
    }

    /// macOS's bash 3.2 can read a letter beyond ASCII as part of the name
    /// before it, and `set -u` then stops the installer: `${name}◐`.
    @Test func variablesBeforeOtherLettersAreBraced() throws {
        let text = try String(contentsOf: Self.script, encoding: .utf8)
        let glued = text.matches(of: /\$[A-Za-z_][A-Za-z0-9_]*[^\x00-\x7F]/).map { String($0.output) }
        #expect(glued == [], "write ${name} there")
    }

    /// The runtime libraries a new version brought leave with it, also when
    /// the old install had no list of its own. One that was already there
    /// goes back to what it was.
    @Test func rollbackTakesTheNewVersionsLibrariesOut() throws {
        let box = try Sandbox(darwin: false)
        defer { try? FileManager.default.removeItem(at: box.root) }
        // A Linux install needs rvd's runtime directory; a macOS runner has no /run/user.
        let runtime = box.root.appendingPathComponent("runtime")
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let env = ["XDG_RUNTIME_DIR": runtime.path]
        #expect(try box.run(try box.stage("0.3.0"), env).status == 0)
        try Data("mine\n".utf8).write(to: box.bin.appendingPathComponent("libFoundation.so"))
        let src = try box.stage("0.4.0", setupExit: 75, extra: ["libswiftCore.so", "libFoundation.so"])
        let run = try box.run(src, env)
        #expect(run.status == 75, "\(run.stderr)")
        for name in ["libswiftCore.so", ".rv-swiftlibs"] {
            #expect(FileManager.default.fileExists(atPath: box.bin.appendingPathComponent(name).path) == false, "\(name)")
        }
        #expect(box.body("libFoundation.so") == "mine\n")
    }

    /// Setup exits 70 when the new rvd answers but lets the test stop
    /// through: that version is not guarding either, so the old one goes
    /// back the same way (never switch on a fail).
    @Test func upgradePutsTheOldVersionBackWhenTheTestStopGetsThrough() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        #expect(try box.run(try box.stage("0.3.0")).status == 0)
        let run = try box.run(try box.stage("0.4.0", setupExit: 70))
        #expect(run.status == 75, "\(run.stderr)")
        for name in ["rv-cli", "rvd", "rv-workspace-host"] {
            #expect(box.body(name).contains("\(name) 0.3.0"), "\(name): \(box.body(name))")
        }
        #expect(run.stdout.contains("◆ rv 0.3.0 is still guarding this Mac. Nothing was lost."), "\(run.stdout)")
        #expect(box.setupLog.contains("v=0.3.0 from=rollback"), "\(box.setupLog)")
    }

    /// A Mac upgrade rehearses with the new version before anything is
    /// placed: 70 (a core stop would get through) switches nothing.
    @Test func upgradeNeverSwitchesWhenTheRehearsalLosesACoreStop() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        #expect(try box.run(try box.stage("0.3.0")).status == 0)
        let run = try box.run(try box.stage("0.4.0", rehearseExit: 70))
        #expect(run.status == 70, "\(run.stderr)")
        for name in ["rv-cli", "rvd", "rv-workspace-host"] {
            #expect(box.body(name).contains("\(name) 0.3.0"), "\(name): \(box.body(name))")
        }
        let rehearsed = (try? String(contentsOf: box.home.appendingPathComponent("rehearse.log"), encoding: .utf8)) ?? ""
        #expect(rehearsed == "v=0.4.0 from=0.3.0 lead=[] argv=upgrade --rehearse\n", "\(rehearsed)")
        #expect(box.setupLog.contains("v=0.4.0") == false, "\(box.setupLog)")
    }

    /// The version an upgrade replaced stays on the shelf, flat like a
    /// stage, and only the two newest stay (bold pass B8).
    @Test func upgradeKeepsTheVersionItReplaced() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        for version in ["0.3.0", "0.4.0", "0.5.0", "0.6.0"] {
            let run = try box.run(try box.stage(version))
            #expect(run.status == 0, "\(version): \(run.stderr)")
        }
        let shelf = box.bin.appendingPathComponent(".rv-versions")
        let kept = (try? FileManager.default.contentsOfDirectory(atPath: shelf.path))?.sorted() ?? []
        #expect(kept == ["0.4.0", "0.5.0"], "\(kept)")
        let cli = (try? String(contentsOf: shelf.appendingPathComponent("0.5.0/rv-cli"), encoding: .utf8)) ?? ""
        #expect(cli.contains("rv-cli 0.5.0"), "\(cli)")
        #expect(FileManager.default.fileExists(atPath: box.bin.appendingPathComponent(".rv-previous").path) == false)
    }

    /// A rehearsal that can't run leaves the decision to the test stop.
    @Test func upgradeGoesOnWhenTheRehearsalCannotRun() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        #expect(try box.run(try box.stage("0.3.0")).status == 0)
        let run = try box.run(try box.stage("0.4.0", rehearseExit: 64))
        #expect(run.status == 0, "\(run.stderr)")
        #expect(box.body("rvd").contains("rvd 0.4.0"))
        #expect((run.stdout + run.stderr).contains("Couldn't rehearse 0.4.0; the test stop decides"), "\(run.stdout)")
    }

    /// The hook-local door ships beside the hook on both systems, is
    /// replaced on upgrade, and leaves with the version that brought it.
    @Test(arguments: [true, false]) func hookLocalDoorInstallsBesideTheHook(darwin: Bool) throws {
        let box = try Sandbox(darwin: darwin)
        defer { try? FileManager.default.removeItem(at: box.root) }
        // A Linux install needs rvd's runtime directory; a macOS runner has no /run/user.
        let runtime = box.root.appendingPathComponent("runtime")
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let env = darwin ? [:] : ["XDG_RUNTIME_DIR": runtime.path]
        #expect(try box.run(try box.stage("0.3.0"), env).status == 0)
        #expect(FileManager.default.fileExists(atPath: box.bin.appendingPathComponent("rv-hook-local").path) == false)
        let upgrade = try box.run(try box.stage("0.4.0", extra: ["rv-hook-local"]), env)
        #expect(upgrade.status == 0, "\(upgrade.stderr)")
        #expect(box.body("rv-hook-local").contains("rv-hook-local 0.4.0"), "\(box.body("rv-hook-local"))")
        #expect(FileManager.default.fileExists(atPath: box.bin.appendingPathComponent(".rv-hook-local.installing").path) == false)
        let failed = try box.run(try box.stage("0.5.0", setupExit: 75, extra: ["rv-hook-local"]), env)
        #expect(failed.status == 75, "\(failed.stderr)")
        #expect(box.body("rv-hook-local").contains("rv-hook-local 0.4.0"), "\(box.body("rv-hook-local"))")
    }

    @Test func upgradeSaysSoWhenTheOldVersionCannotComeBack() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        #expect(try box.run(try box.stage("0.3.0", rollbackExit: 1)).status == 0)
        let run = try box.run(try box.stage("0.4.0", setupExit: 75))
        #expect(run.status != 0)
        #expect(run.status != 75)
        #expect(run.stderr.contains("✕ Couldn't put 0.3.0 back\n> rv doctor\n"), "\(run.stderr)")
        #expect(run.stdout.contains("still guarding") == false)
    }

    @Test func freshInstallLeavesSetupsRefusalAlone() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        let run = try box.run(try box.stage("0.4.0", setupExit: 75))
        #expect(run.status == 75)
        #expect(box.body("rvd").contains("rvd 0.4.0"))
        #expect(run.stdout.contains("Put ") == false)
        #expect(run.stderr.contains("✕") == false, "\(run.stderr)")
        #expect(box.setupLog.contains("v=0.4.0 from=1 "))
    }

    /// Any other setup failure passes through: no rollback, nothing printed.
    @Test func otherSetupFailuresPassThrough() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        #expect(try box.run(try box.stage("0.3.0")).status == 0)
        let run = try box.run(try box.stage("0.4.0", setupExit: 3))
        #expect(run.status == 3)
        #expect(box.body("rvd").contains("rvd 0.4.0"))
        #expect(box.setupLog.contains("from=rollback") == false)
        // The kept copy stays until a setup works; the next install replaces it.
        #expect(FileManager.default.fileExists(atPath: box.bin.appendingPathComponent(".rv-previous/rvd").path))
        #expect(run.stderr.contains("✕") == false, "\(run.stderr)")
    }

    // MARK: PATH

    @Test func pathLineIsAddedOnceWithTheMarker() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        let src = try box.stage("0.4.0")
        let first = try box.run(src, ["SHELL": "/bin/zsh"])
        #expect(first.status == 0, "\(first.stderr)")
        // The bold look adds it quietly: rv's one next step says to open a new tab.
        #expect(first.stdout.contains("✓ Got the guard") && first.stdout.contains("PATH") == false, "\(first.stdout)")
        #expect(box.setupEnvironment.contains("RV_INSTALL_PATH_ADDED=1\n"), "\(box.setupEnvironment)")
        let second = try box.run(src, ["SHELL": "/bin/zsh"])
        #expect(second.status == 0, "\(second.stderr)")
        #expect(second.stdout.contains("PATH") == false, "\(second.stdout)")
        #expect(box.setupEnvironment.contains("RV_INSTALL_PATH_ADDED=0\n"), "\(box.setupEnvironment)")
        let zshrc = try String(contentsOf: box.home.appendingPathComponent(".zshrc"), encoding: .utf8)
        #expect(zshrc == "export PATH=\"$HOME/.local/bin:$PATH\" # added by rv installer\n", "\(zshrc)")
    }

    @Test func pathLineKeepsTheShellFilesOwnLines() throws {
        let box = try Sandbox(darwin: false)
        defer { try? FileManager.default.removeItem(at: box.root) }
        let bashrc = box.home.appendingPathComponent(".bashrc")
        try "alias ll='ls -l'".write(to: bashrc, atomically: true, encoding: .utf8)
        let run = try box.run(try box.stage("0.4.0"), ["SHELL": "/usr/bin/bash"])
        #expect(run.status == 0, "\(run.stderr)")
        #expect(run.stdout.hasPrefix("rv install · 0.4.0 · Linux · x86_64\n"), "\(run.stdout)")
        #expect(box.setupEnvironment.contains("RV_INSTALL_PATH_ADDED=1\n"), "\(box.setupEnvironment)")
        #expect(try String(contentsOf: bashrc, encoding: .utf8)
            == "alias ll='ls -l'\nexport PATH=\"$HOME/.local/bin:$PATH\" # added by rv installer\n")
    }

    @Test(arguments: [
        ("/bin/bash", ".bash_profile", "export PATH=\"$HOME/.local/bin:$PATH\""),
        ("/opt/homebrew/bin/fish", ".config/fish/conf.d/rv.fish", "set -gx PATH \"$HOME/.local/bin\" $PATH"),
    ])
    func pathLineGoesInTheLoginShellsFile(shell: String, file: String, line: String) throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        let run = try box.run(try box.stage("0.4.0"), ["SHELL": shell])
        #expect(run.status == 0, "\(run.stderr)")
        #expect(box.setupEnvironment.contains("RV_INSTALL_PATH_ADDED=1\n"), "\(box.setupEnvironment)")
        let text = try String(contentsOf: box.home.appendingPathComponent(file), encoding: .utf8)
        #expect(text == line + " # added by rv installer\n", "\(text)")
    }

    @Test func pathStepIsSkippedOnRequestOrWhenAlreadyOnPath() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        let src = try box.stage("0.4.0")
        let skipped = try box.run(src, ["SHELL": "/bin/zsh", "RV_INSTALL_NO_PATH": "1"])
        #expect(skipped.status == 0)
        #expect(skipped.stdout.contains("PATH") == false, "\(skipped.stdout)")
        let onPath = try box.run(src, ["SHELL": "/bin/zsh", "PATH": box.shim.path + ":" + box.bin.path + ":/usr/bin:/bin"])
        #expect(onPath.status == 0)
        #expect(onPath.stdout.contains("PATH") == false, "\(onPath.stdout)")
        #expect(FileManager.default.fileExists(atPath: box.home.appendingPathComponent(".zshrc").path) == false)
    }

    @Test func unknownShellGetsTheLineToAddByHand() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        let run = try box.run(try box.stage("0.4.0"), ["SHELL": "/bin/tcsh"])
        #expect(run.status == 0)
        #expect(run.stdout.contains("  ◐ rv isn't on your PATH yet\n    add this line to your shell file:\n    export PATH=\"$HOME/.local/bin:$PATH\"\n"), "\(run.stdout)")
        // A line rv can't count above its own: nothing up there is rewritten.
        #expect(box.setupEnvironment.contains("RV_INSTALL_PAINTED=0,0\n"), "\(box.setupEnvironment)")
    }

    @Test(.enabled(if: getuid() != 0, "root writes a read-only file"))
    func readOnlyShellFileGetsTheLineToAddByHand() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        let zshrc = box.home.appendingPathComponent(".zshrc")
        try "# mine\n".write(to: zshrc, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: zshrc.path)
        let run = try box.run(try box.stage("0.4.0"), ["SHELL": "/bin/zsh"])
        #expect(run.status == 0)
        #expect(run.stdout.contains("  ◐ rv isn't on your PATH yet\n    ~/.zshrc is read-only; add this line to your shell file:\n"), "\(run.stdout)")
        #expect(try String(contentsOf: zshrc, encoding: .utf8) == "# mine\n")
    }

    // MARK: Box helpers

    /// A process whose argv reads like a box helper rv launched for `workspace`.
    private func fakeHost(bin: URL, workspace: String, busy: Bool) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/setsid")
        // Like rv-workspace-host, it resets the signal mask it inherited
        // (Foundation spawns with SIGTERM blocked), so SIGTERM stops it.
        let reset = "use POSIX; sigprocmask(SIG_SETMASK, POSIX::SigSet->new); $SIG{TERM} = 'DEFAULT'; $0 = shift; "
        let body = reset + (busy ? "if (fork()) { sleep 30 } else { sleep 30 }" : "sleep 30")
        process.arguments = ["/usr/bin/perl", "-e", body, bin.path + "/rv-workspace-host --workspace " + workspace]
        try process.run()
        return process
    }

    /// Before an upgrade's swap, helpers that serve no box stop; a helper
    /// with a child keeps running and is named.
    @Test(.enabled(if: canFakeBoxHelpers, "needs setsid, perl and /proc"))
    func upgradeStopsIdleBoxHelpersAndNamesTheBusyOne() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        #expect(try box.run(try box.stage("0.3.0")).status == 0)
        let prefix = box.bin.path + "/rv-workspace-host --workspace "
        let workspaces = [box.root.path + "/a", box.root.path + "/b", box.home.path + "/rv"]
        var launched: [Process] = []
        defer {
            for process in launched where process.isRunning { process.terminate() }
            if let pkill = try? Process.run(URL(fileURLWithPath: "/usr/bin/pkill"), arguments: ["-f", prefix]) {
                pkill.waitUntilExit()
            }
        }
        launched.append(try fakeHost(bin: box.bin, workspace: workspaces[0], busy: false))
        launched.append(try fakeHost(bin: box.bin, workspace: workspaces[1], busy: false))
        launched.append(try fakeHost(bin: box.bin, workspace: workspaces[2], busy: true))
        Thread.sleep(forTimeInterval: 0.5)
        try #require(workspaces.allSatisfy { w in processArguments().contains(prefix + w) })
        let run = try box.run(try box.stage("0.4.0"))
        #expect(run.status == 0, "\(run.stderr)")
        #expect(run.stdout.contains("✓ Stopped 2 idle box helpers ["), "\(run.stdout)")
        #expect(run.stdout.contains("\n  your box in ~/rv keeps 0.3.0 until you exit it\n"), "\(run.stdout)")
        let left = processArguments()
        #expect(left.contains(prefix + workspaces[0]) == false)
        #expect(left.contains(prefix + workspaces[1]) == false)
        #expect(left.contains(prefix + workspaces[2]))
    }

    /// rv on Linux refuses a box helper from before an update, so the box
    /// could not bring its changes home: nothing is replaced while one is open.
    @Test(.enabled(if: canFakeBoxHelpers, "needs setsid, perl and /proc"), arguments: [false, true])
    func aLinuxUpgradeWaitsForAnOpenBox(busy: Bool) throws {
        let box = try Sandbox(darwin: false)
        defer { try? FileManager.default.removeItem(at: box.root) }
        #expect(try box.run(try box.stage("0.3.0")).status == 0)
        let workspace = box.home.path + "/my app"
        let host = try fakeHost(bin: box.bin, workspace: workspace, busy: busy)
        let prefix = box.bin.path + "/rv-workspace-host --workspace "
        func stop() throws {
            if host.isRunning { host.terminate() }
            try Process.run(URL(fileURLWithPath: "/usr/bin/pkill"), arguments: ["-f", prefix]).waitUntilExit()
        }
        defer { try? stop() }
        Thread.sleep(forTimeInterval: 0.5)
        try #require(processArguments().contains(prefix + workspace))

        let refused = try box.run(try box.stage("0.4.0"))
        #expect(refused.status == 1)
        #expect(refused.stderr.contains("A box is open in ~/my app. Nothing was installed."), "\(refused.stderr)")
        #expect(refused.stderr.contains("> Close it, then try again: rv box close --all"), "\(refused.stderr)")
        #expect(box.body("rvd").contains("0.3.0"))
        #expect(processArguments().contains(prefix + workspace), "the installer stopped the box")

        try stop()
        #expect(try box.run(try box.stage("0.4.0")).status == 0)
        #expect(box.body("rvd").contains("0.4.0"))
    }

    /// The two files a Linux box starts from come and go as a pair, with the
    /// version they were built with.
    @Test func aLinuxUpgradeThatFailsPutsTheOldBoxFilesBack() throws {
        let box = try Sandbox(darwin: false)
        defer { try? FileManager.default.removeItem(at: box.root) }
        let pair = ["rv-microvm", "rv-guest-init.cpio"]
        #expect(try box.run(try box.stage("0.3.0", extra: pair)).status == 0)
        for name in pair { #expect(box.body(name).contains("0.3.0"), "\(name)") }
        let failed = try box.run(try box.stage("0.4.0", setupExit: 75, extra: pair))
        #expect(failed.status != 0)
        for name in pair + ["rvd"] { #expect(box.body(name).contains("0.3.0"), "\(name)") }
        #expect(try box.run(try box.stage("0.4.0", extra: pair)).status == 0)
        for name in pair + ["rvd"] { #expect(box.body(name).contains("0.4.0"), "\(name)") }
    }

    @Test func freshInstallAndNoHelpersPrintNoHelperStep() throws {
        let box = try Sandbox()
        defer { try? FileManager.default.removeItem(at: box.root) }
        #expect(try box.run(try box.stage("0.3.0")).status == 0)
        let run = try box.run(try box.stage("0.4.0"))
        #expect(run.stdout.contains("box helper") == false, "\(run.stdout)")
    }
}
