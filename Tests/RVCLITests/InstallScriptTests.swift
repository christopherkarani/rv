import Foundation
import Testing
@testable import RVCLI

private func repoRootURL() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

/// Mounted codesign/spctl shim tests need Linux user namespaces
/// (`/usr/bin/unshare`); hosts without it skip them, Linux CI runs them.
private let hostHasUnshare = FileManager.default.fileExists(atPath: "/usr/bin/unshare")

private func installScriptURL() -> URL {
    repoRootURL().appendingPathComponent("install.sh")
}

/// The release trust install.sh ships with: the team that signs rv's macOS
/// binaries and the key that signs every release's SHA256SUMS.
private let shippedTeamID = "5V273URY46"
private let shippedReleaseSigners =
    "rv-release ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEMFYUW10a2NhO/jbObXtkUBeEVIEtZr41KYMiXExr8D"
/// install.sh's Developer ID requirement up to the team clause: an Apple
/// anchor, the Developer ID intermediate, and a Developer ID Application leaf.
private let developerIDRequirementPrefix =
    "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
    + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and "
private let shippedPinLines = [
    "\nsigned_releases=1\n",
    "\nrelease_team_id=\"\(shippedTeamID)\"\n",
    "\nrelease_ssh_allowed_signers=\"\(shippedReleaseSigners)\"\n",
]
private let unpinnedLines = [
    "\nsigned_releases=0\n",
    "\nrelease_team_id=\"\"\n",
    "\nrelease_ssh_allowed_signers=\"\"\n",
]

/// A copy of install.sh with all three release pins off. Download tests use
/// it so fixture releases (no real signatures) exercise one thing at a time;
/// each test that needs a pin patches its own value back in. Tests of the
/// shipped pins run installScriptURL() itself.
private let unpinnedInstallScriptURL: URL = {
    var text = (try? String(contentsOf: installScriptURL(), encoding: .utf8)) ?? ""
    for (pinned, unpinned) in zip(shippedPinLines, unpinnedLines) {
        precondition(text.contains(pinned), "install.sh no longer ships \(pinned.trimmingCharacters(in: .newlines))")
        text = text.replacingOccurrences(of: pinned, with: unpinned)
    }
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-unpinned-\(UUID().uuidString).sh")
    do {
        try text.write(to: url, atomically: true, encoding: .utf8)
    } catch {
        preconditionFailure("cannot write \(url.path): \(error)")
    }
    return url
}()

/// Every run points install.sh's trust-manifest probe at a path that cannot
/// exist, so a manifest on the host (`/Library/...`) never changes a test.
private let absentTrustManifest = "/var/empty/rv-install-tests/no-peer-trust.json"

@Test func installSh_linuxStagesRequiredIsolationHelper() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-helper-install-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let src = root.appendingPathComponent("src")
    try writeDummyTrio(in: src)
    let helper = "#!/bin/sh\n# isolation-helper-fixture\nexit 125\n"
    try writeExecutable(src.appendingPathComponent("rv-isolation-exec"), contents: helper)
    let shim = root.appendingPathComponent("shim")
    try writeLinuxShims(in: shim)
    let home = root.appendingPathComponent("home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let result = try runInstallScript(home: home, src: src, pathPrefix: shim.path)
    #expect(result.status == 0)
    let installed = home.appendingPathComponent(".local/bin/rv-isolation-exec")
    #expect(FileManager.default.isExecutableFile(atPath: installed.path))
    #expect(try String(contentsOf: installed, encoding: .utf8) == helper)
}

@Test func installSh_linuxMissingIsolationHelperPreservesPreviousInstall() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-helper-missing-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let src = root.appendingPathComponent("src")
    try writeDummyTrio(in: src)
    let sourceHelper = src.appendingPathComponent("rv-isolation-exec")
    if FileManager.default.fileExists(atPath: sourceHelper.path) { try FileManager.default.removeItem(at: sourceHelper) }
    let shim = root.appendingPathComponent("shim")
    try writeLinuxShims(in: shim)
    let home = root.appendingPathComponent("home")
    let previous = home.appendingPathComponent(".local/bin/rv")
    try writeExecutable(previous, contents: "#!/bin/sh\n# previous-install\nexit 0\n")
    let result = try runInstallScript(home: home, src: src, pathPrefix: shim.path)
    #expect(result.status != 0)
    #expect(try String(contentsOf: previous, encoding: .utf8).contains("previous-install"))
}

@Test func installSh_stagesSwiftCompatibilityRuntimeBesideCLI() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-span-install-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let src = root.appendingPathComponent("src")
    try writeDummyTrio(in: src)
    let runtime = "swift compatibility runtime fixture\n"
    try writeExecutable(src.appendingPathComponent("libswiftCompatibilitySpan.dylib"), contents: runtime)
    let shim = root.appendingPathComponent("shim")
    try writeDarwinShims(in: shim)
    let home = root.appendingPathComponent("home")

    let result = try runInstallScript(home: home, src: src, pathPrefix: shim.path)

    #expect(result.status == 0)
    #expect(
        try String(
            contentsOf: home.appendingPathComponent(".local/bin/libswiftCompatibilitySpan.dylib"),
            encoding: .utf8
        ) == runtime
    )
}

private func writeExecutable(_ url: URL, contents: String) throws {
    try writeExecutableScript(at: url, source: contents)
}

/// Linux-shaped host: `uname`, plus the C-library probes install.sh runs
/// before a download (`getconf GNU_LIBC_VERSION`, `ldconfig -p`, `ldd
/// --version`), so a macOS test host reads as a supported glibc system.
/// `glibc: nil` makes getconf fail (a non-glibc host); `libraries` is what
/// the loader cache lists. `uid` is what `id -u` prints: the default 0
/// (root) never meets install.sh's missing-`/run/user/<uid>` stop, so no
/// test depends on the host's `/run/user`.
private func writeLinuxShims(
    in shim: URL,
    arch: String = "x86_64",
    glibc: String? = "2.39",
    libraries: [String] = ["libcurl.so.4", "libsqlite3.so.0", "libc.so.6"],
    lddBanner: String = "ldd (GNU libc) 2.39",
    uid: Int = 0
) throws {
    try FileManager.default.createDirectory(at: shim, withIntermediateDirectories: true)
    try writeExecutable(
        shim.appendingPathComponent("id"),
        contents: "#!/bin/sh\nif [ \"$1\" = -u ]; then echo \(uid); exit 0; fi\nexec /usr/bin/id \"$@\"\n"
    )
    try writeExecutable(
        shim.appendingPathComponent("uname"),
        contents: """
        #!/bin/sh
        if [ "$1" = "-s" ]; then echo Linux; exit 0; fi
        if [ "$1" = "-m" ]; then echo \(arch); exit 0; fi
        echo Linux
        """
    )
    let getconf = glibc.map { "if [ \"$1\" = GNU_LIBC_VERSION ]; then echo 'glibc \($0)'; exit 0; fi\n" } ?? ""
    try writeExecutable(
        shim.appendingPathComponent("getconf"),
        contents: "#!/bin/sh\n\(getconf)echo \"getconf: Unrecognized variable '$1'\" >&2\nexit 1\n"
    )
    let tag = arch == "x86_64" ? "x86-64" : "AArch64"
    let cache = libraries.map { "\t\($0) (libc6,\(tag)) => /lib/\(arch)-linux-gnu/\($0)" }
        .joined(separator: "\n")
    try writeExecutable(
        shim.appendingPathComponent("ldconfig"),
        contents: "#!/bin/sh\ncat <<'EOF'\n\(libraries.count) libs found in cache `/etc/ld.so.cache'\n\(cache)\nEOF\n"
    )
    try writeExecutable(
        shim.appendingPathComponent("ldd"),
        contents: "#!/bin/sh\necho '\(lddBanner)' >&2\nexit 1\n"
    )
}

private func writeDarwinShims(in shim: URL, productVersion: String = "26.0") throws {
    try FileManager.default.createDirectory(at: shim, withIntermediateDirectories: true)
    try writeExecutable(
        shim.appendingPathComponent("uname"),
        contents: """
        #!/bin/sh
        if [ "$1" = "-s" ]; then echo Darwin; exit 0; fi
        if [ "$1" = "-m" ]; then echo arm64; exit 0; fi
        echo Darwin
        """
    )
    try writeExecutable(
        shim.appendingPathComponent("sw_vers"),
        contents: """
        #!/bin/sh
        if [ "$1" = "-productVersion" ]; then echo \(productVersion); exit 0; fi
        echo \(productVersion)
        """
    )
}

private func writeDummyTrio(in src: URL) throws {
    let dummy = "#!/bin/sh\n# installed-dummy\nexit 0\n"
    for name in ["rv", "rv-cli", "rvd", "rv-workspace-host", "rv-isolation-exec"] {
        try writeExecutable(src.appendingPathComponent(name), contents: dummy)
    }
}

private func findSwiftRVExecutable() -> URL? {
    if let override = ProcessInfo.processInfo.environment["RV_SWIFT_RV"] {
        let url = URL(fileURLWithPath: override)
        if FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
    }
    let build = repoRootURL().appendingPathComponent(".build")
    let names = [
        "debug/rv",
        "x86_64-unknown-linux-gnu/debug/rv",
        "aarch64-unknown-linux-gnu/debug/rv",
        "arm64-apple-macosx/debug/rv",
    ]
    for name in names {
        let candidate = build.appendingPathComponent(name)
        if FileManager.default.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
    }
    return nil
}

/// C-hook shaped `rv` plus Swift `rv-cli`. Dummy `rv` that exits 0 hides setup.
private func writeLinuxSetupTrio(in src: URL, swiftRV: URL) throws {
    try writeExecutable(
        src.appendingPathComponent("rv-isolation-exec"),
        contents: "#!/bin/sh\n# install-fixture-only\nexit 125\n"
    )
    try writeExecutable(
        src.appendingPathComponent("rv"),
        contents: """
        #!/bin/sh
        exec "$(dirname "$0")/rv-cli" "$@"
        """
    )
    let destCli = src.appendingPathComponent("rv-cli")
    try FileManager.default.copyItem(at: swiftRV, to: destCli)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destCli.path)
    try writeExecutable(
        src.appendingPathComponent("rvd"),
        contents: "#!/bin/sh\n# dummy-rvd\nexit 0\n"
    )
    try writeExecutable(
        src.appendingPathComponent("rv-workspace-host"),
        contents: "#!/bin/sh\n# dummy-workspace-host\nexit 0\n"
    )
}

private func runInstallScript(
    home: URL,
    src: URL,
    pathPrefix: String,
    extraEnvironment: [String: String] = [:]
) throws -> (status: Int32, stderr: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [installScriptURL().path]
    process.environment = [
        "HOME": home.path,
        "RV_INSTALL_TRUST_MANIFEST": absentTrustManifest,
        "PATH": pathPrefix + ":/usr/bin:/bin",
        "RV_INSTALL_BIN": src.path,
    ].merging(extraEnvironment) { _, extra in extra }
    let stderr = Pipe()
    process.standardError = stderr
    process.standardOutput = Pipe()
    try process.run()
    process.waitUntilExit()
    let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    return (process.terminationStatus, err)
}

/// `curl -fsSIL` prints a 404's headers (GitHub sends `Content-Length: 9`)
/// before it exits 22. A missing optional asset must probe as size 0, or the
/// installer tries to download it and the install fails.
@Test func installSh_contentLengthIsEmptyForAMissingAsset() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeExecutable(
        shim.appendingPathComponent("curl"),
        contents: """
        #!/bin/sh
        for arg in "$@"; do url="$arg"; done
        case "$url" in
          */present) printf 'HTTP/1.1 302 Found\\r\\nContent-Length: 0\\r\\n\\r\\nHTTP/1.1 200 OK\\r\\nContent-Length: 2001\\r\\n\\r\\n' ;;
          *) printf 'HTTP/1.1 404 Not Found\\r\\nContent-Length: 9\\r\\n\\r\\n'; exit 22 ;;
        esac
        """
    )
    let script = try String(contentsOf: installScriptURL(), encoding: .utf8)
    let lines = script.components(separatedBy: "\n")
    let start = try #require(lines.firstIndex(of: "content_length() {"))
    let end = try #require(lines[start...].firstIndex(of: "}"))
    let function = lines[start...end].joined(separator: "\n")

    func probe(_ url: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", function + "\ncontent_length \"$1\"", "sh", url]
        process.environment = ["PATH": "\(shim.path):/usr/bin:/bin"]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    #expect(try probe("https://example.invalid/download/v1/present") == "2001")
    #expect(try probe("https://example.invalid/download/v1/missing") == "")
}

@Test func installSh_doesNotMentionBrew() throws {
    let text = try String(contentsOf: installScriptURL(), encoding: .utf8)
    #expect(text.localizedCaseInsensitiveContains("brew") == false)
}

@Test func installSh_installsCustodianBundleOnDarwin() throws {
    let text = try String(contentsOf: installScriptURL(), encoding: .utf8)
    #expect(text.contains("rv-approvals-darwin-arm64.zip"))
    #expect(text.contains("RVApprovals.app"))
    #expect(text.contains("Applications"))
}

/// rvd is replaced last. An always-on rvd exits once its binary changes and
/// launchd/systemd start the new one at once; swapped before the packs,
/// runtime libraries or helpers, the new rvd would load the old or missing
/// ones (core packs readiness is computed once at startup).
@Test func installSh_replacesRvdLast() throws {
    let text = try String(contentsOf: installScriptURL(), encoding: .utf8)
    let swap = try #require(text.range(of: "mv -f \"$tmp_rvd\" \"$bin/rvd\""))
    for earlier in [
        "mv -f \"$tmp_rv\" \"$bin/rv\"",
        "mv -f \"$tmp_cli\" \"$bin/rv-cli\"",
        "mv -f \"$tmp_host\" \"$bin/rv-workspace-host\"",
        "mv -f \"$tmp_span\" \"$bin/libswiftCompatibilitySpan.dylib\"",
        "mv -f \"$tmp_isolation\" \"$bin/rv-isolation-exec\"",
        "mv -f \"$tmp_claim\" \"$bin/rv-pty-claim\"",
        "cp -R \"$bundle\" \"$bin/$name\"",
        "cp \"$lib\" \"$bin/$name\"",
        "mv -f \"$bin/.rv-swiftlibs.installing\" \"$bin/.rv-swiftlibs\"",
        "mv -f \"$tmp_app\" \"$apps_dir/RVApprovals.app\"",
    ] {
        let range = try #require(text.range(of: earlier, options: .backwards), "\(earlier)")
        #expect(range.upperBound < swap.lowerBound, "\(earlier) must come before the rvd swap")
    }
    // The swap ends install_binaries; nothing after it in that function
    // touches the bin dir.
    let end = try #require(text.range(of: "\n}\n", range: swap.upperBound..<text.endIndex))
    #expect(text[swap.upperBound..<end.lowerBound].contains("\"$bin/") == false)
    // Main: the binaries, then (a fresh Mac install) the box parts' job in
    // the background, then PATH, then setup, which ends the script.
    #expect(text.hasSuffix("\n  install_step\n  box_parts_start\nfi\nadd_to_path\nfinish_install\n"))
    let setup = try #require(text.range(of: "RV_FROM_INSTALL=1 RV_INSTALL_STARTED_AT=\"$install_started_at\" \"$bin/rv\" \"$@\""))
    #expect(swap.upperBound < setup.lowerBound)
    // Putting an old version back also moves rvd last.
    let restore = try #require(text.range(of: "restore_previous() {"))
    let restoreEnd = try #require(text.range(of: "\n}\n", range: restore.upperBound..<text.endIndex))
    let restoreBody = text[restore.upperBound..<restoreEnd.lowerBound]
    let rvdBack = try #require(restoreBody.range(of: "mv -f \"$aside/rvd\" \"$bin/rvd\""))
    #expect(restoreBody[rvdBack.upperBound...].contains("mv ") == false)
}

/// install.sh runs setup (never execs it: an upgrade must see setup's exit
/// status to put the old version back) and tells it how it was started.
@Test func installSh_setsRVFromInstallBeforeSetup() throws {
    let text = try String(contentsOf: installScriptURL(), encoding: .utf8)
    #expect(text.contains("RV_FROM_INSTALL=1 RV_INSTALL_STARTED_AT=\"$install_started_at\" \"$bin/rv\" \"$@\""))
    #expect(text.contains("RV_FROM_INSTALL=upgrade RV_INSTALL_FROM_VERSION=\"$old_version\" RV_INSTALL_STARTED_AT=\"$install_started_at\""))
    #expect(text.contains("RV_FROM_INSTALL=repair RV_INSTALL_STARTED_AT=\"$install_started_at\" \"$bin/rv\" \"$@\""))
    #expect(text.contains("RV_FROM_INSTALL=rollback \"$bin/rv\" \"$@\" > /dev/null"))
    #expect(text.contains("exec \"$bin/rv") == false)
    #expect(text.contains("exec \"$bin/rv-cli\" setup") == false)
    #expect(text.contains("launchctl") == false)
    #expect(text.contains("LaunchAgent") == false)
}

/// install.sh's baked HF pins must match Scripts/laya/distribution-manifest.json
/// (the upload script's pin). Drift means curl installs fetch the wrong revision.
@Test func installSh_modelPinsMatchManifest() throws {
    let text = try String(contentsOf: installScriptURL(), encoding: .utf8)
    func pin(_ name: String) throws -> String {
        for line in text.split(separator: "\n") {
            let line = String(line)
            guard line.hasPrefix(name + "=") else { continue }
            var value = String(line.dropFirst(name.count + 1))
            // Strip `"${VAR:-default}"` / `"default"` wrapping.
            if value.hasPrefix("\"${") , let range = value.range(of: ":-") {
                value = String(value[range.upperBound...])
            }
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"}"))
            return value
        }
        throw NSError(domain: "InstallScriptTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "missing pin \(name)"])
    }
    let repo = try pin("models_hf_repo")
    let rev = try pin("models_hf_rev")
    let bundle = try pin("models_bundle")
    #expect(repo.contains("/") && !repo.contains(" "))
    #expect(rev.count == 40)
    #expect(bundle == "laya-ft-v2-coreml")

    let manifestURL = repoRootURL().appendingPathComponent("Scripts/laya/distribution-manifest.json")
    let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any]
    let engines = try #require(manifest?["engines"] as? [String: [String: Any]])
    let ft = try #require(engines["ft"])
    #expect(ft["hf_repo"] as? String == repo)
    #expect(ft["hf_revision"] as? String == rev)
    #expect(ft["bundle_dir"] as? String == bundle)
    let files = try #require(ft["files"] as? [[String: Any]])
    let manifestLines = files.map { "\($0["path"] ?? "") \($0["sha256"] ?? "") \($0["bytes"] ?? "")" }
    let scriptBlock: String = {
        guard let start = text.range(of: "models_files=\""),
              let end = text[start.upperBound...].range(of: "\"")
        else { return "" }
        return String(text[start.upperBound...][..<end.lowerBound])
    }()
    let scriptLines = scriptBlock.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    #expect(scriptLines == manifestLines)
}

@Test func readme_hasNoBrewInstallPath() throws {
    let text = try String(
        contentsOf: repoRootURL().appendingPathComponent("README.md"),
        encoding: .utf8
    )
    #expect(text.localizedCaseInsensitiveContains("brew") == false)
}

@Test func readme_scanCommandIsScanNotScn() throws {
    let text = try String(
        contentsOf: repoRootURL().appendingPathComponent("README.md"),
        encoding: .utf8
    )
    #expect(text.contains("rv scn") == false)
    #expect(text.contains("rv scan"))
    #expect(text.localizedCaseInsensitiveContains("scan repo") == false)
}

@Test func installSh_refusesWindows() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    // Required binaries, including rv-workspace-host, are present. Windows is
    // still refused; the test must not stop on the missing-binary check.
    let src = root.appendingPathComponent("src", isDirectory: true)
    try writeDummyTrio(in: src)

    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeExecutable(
        shim.appendingPathComponent("uname"),
        contents: """
        #!/bin/sh
        if [ "$1" = "-s" ]; then echo Windows_NT; exit 0; fi
        if [ "$1" = "-m" ]; then echo x86_64; exit 0; fi
        echo Windows_NT
        """
    )

    let result = try runInstallScript(home: home, src: src, pathPrefix: shim.path)
    #expect(result.status == 1)
    #expect(result.stderr.contains("✕ rv needs macOS 15 on Apple Silicon, or Linux on arm64 or x86_64"))
    #expect(result.stderr.localizedCaseInsensitiveContains("windows") == false)
    #expect(FileManager.default.fileExists(atPath: home.path + "/.local/bin/rv") == false)
}

@Test(arguments: ["15.0", "15.6", "26.0", "26.1", "27.0"])
func installSh_acceptsDarwinMacOS15OrNewer(_ productVersion: String) throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-darwin-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let src = root.appendingPathComponent("src", isDirectory: true)
    try writeDummyTrio(in: src)

    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeDarwinShims(in: shim, productVersion: productVersion)

    let result = try runInstallScript(home: home, src: src, pathPrefix: shim.path)
    #expect(result.status == 0)
    #expect(
        FileManager.default.isExecutableFile(
            atPath: home.appendingPathComponent(".local/bin/rv").path
        )
    )
}

@Test(arguments: ["14.6", "14.0", ""])
func installSh_refusesOlderMacOS(_ productVersion: String) throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-oldmac-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let src = root.appendingPathComponent("src", isDirectory: true)
    try writeDummyTrio(in: src)

    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeDarwinShims(in: shim, productVersion: productVersion)

    let result = try runInstallScript(home: home, src: src, pathPrefix: shim.path)
    #expect(result.status == 1)
    #expect(result.stderr.contains("✕ rv needs macOS 15 on Apple Silicon, or Linux on arm64 or x86_64"))
    #expect(FileManager.default.fileExists(atPath: home.path + "/.local/bin/rv") == false)
}

@Test func installSh_acceptsLinuxX86_64() throws {
    try proveLinuxInstall(arch: "x86_64")
}

@Test func installSh_acceptsLinuxAarch64() throws {
    try proveLinuxInstall(arch: "aarch64")
}

@Test func installSh_copiesLinuxResourcesDirectory() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-linux-resources-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let src = root.appendingPathComponent("src", isDirectory: true)
    try writeDummyTrio(in: src)
    let resourcePack = src.appendingPathComponent("rv_RVPacks.resources/packs/core.git.json")
    try FileManager.default.createDirectory(
        at: resourcePack.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try "{}\n".write(to: resourcePack, atomically: true, encoding: .utf8)

    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeLinuxShims(in: shim, arch: "x86_64")

    let result = try runInstallScript(home: home, src: src, pathPrefix: shim.path)
    #expect(result.status == 0)
    #expect(
        FileManager.default.fileExists(
            atPath: home.appendingPathComponent(".local/bin/rv_RVPacks.resources/packs/core.git.json").path
        )
    )
    #expect(
        isDirectory(home.appendingPathComponent(".local/bin/rv_RVPacks.bundle")) == false
    )
}

@Test func installSh_linuxDownloadStagesSwiftLibs() throws {
    // Linux skips signature verification, so the download path needs no
    // unshare mount and this test runs on every host.
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let assets = root.appendingPathComponent("assets", isDirectory: true)
    try writeExecutable(
        assets.appendingPathComponent("rv-linux-x86_64"),
        contents: """
        #!/bin/sh
        exec "$(dirname "$0")/rv-cli" "$@"
        """
    )
    try writeExecutable(
        assets.appendingPathComponent("rv-cli-linux-x86_64"),
        contents: """
        #!/bin/sh
        printf 'from_install=%s argv=%s\\n' "${RV_FROM_INSTALL-}" "$*" > "$HOME/.rv-setup-marker"
        exit 0
        """
    )
    try writeExecutable(
        assets.appendingPathComponent("rvd-linux-x86_64"),
        contents: "#!/bin/sh\nexit 0\n"
    )
    try writeExecutable(
        assets.appendingPathComponent("rv-workspace-host-linux-x86_64"),
        contents: "#!/bin/sh\nexit 0\n"
    )
    try writeExecutable(
        assets.appendingPathComponent("rv-isolation-exec-linux-x86_64"),
        contents: "#!/bin/sh\nexit 125\n"
    )
    try writeSwiftLibsTarball(in: assets)
    try writePackBundleTarball(in: assets, target: "linux-x86_64", bundle: "rv_RVPacks.resources")
    try writeChecksums(in: assets)

    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeLinuxShims(in: shim, arch: "x86_64")
    try writeCurlShim(in: shim, assets: assets)

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [unpinnedInstallScriptURL.path]
    process.environment = [
        "HOME": home.path,
        "RV_INSTALL_TRUST_MANIFEST": absentTrustManifest,
        "PATH": shim.path + ":/usr/bin:/bin",
        "TAR_OPTIONS": "--no-same-owner",
    ]
    let stderr = Pipe()
    process.standardError = stderr
    process.standardOutput = Pipe()
    try process.run()
    process.waitUntilExit()
    let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    #expect(process.terminationStatus == 0, "\(err)")

    let destBin = home.appendingPathComponent(".local/bin")
    for name in ["rv", "rv-cli", "rvd", "rv-workspace-host", "rv-isolation-exec"] {
        #expect(FileManager.default.isExecutableFile(atPath: destBin.appendingPathComponent(name).path), "\(name) missing")
    }
    #expect(try String(contentsOf: destBin.appendingPathComponent("libswiftCore.so"), encoding: .utf8) == "core\n")
    #expect(try String(contentsOf: destBin.appendingPathComponent("libFoundation.so"), encoding: .utf8) == "foundation\n")
    #expect(FileManager.default.fileExists(atPath: destBin.appendingPathComponent("liblinked.so").path) == false)
    #expect(FileManager.default.fileExists(atPath: destBin.appendingPathComponent("README.txt").path) == false)
    #expect(isDirectory(destBin.appendingPathComponent("rv_RVPacks.resources")))
    let marker = try String(contentsOfFile: home.path + "/.rv-setup-marker", encoding: .utf8)
    #expect(marker.contains("from_install=1"))
    #expect(marker.contains("setup"))
}

private func proveLinuxInstall(arch: String) throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-linux-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let src = root.appendingPathComponent("src", isDirectory: true)
#if os(Linux)
    let swiftRV = try #require(findSwiftRVExecutable(), "Swift rv product must be on the Linux graph")
    try writeLinuxSetupTrio(in: src, swiftRV: swiftRV)
#else
    try writeDummyTrio(in: src)
#endif

    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeLinuxShims(in: shim, arch: arch)

    let result = try runInstallScript(home: home, src: src, pathPrefix: shim.path)
    #expect(result.status == 0)

    let destBin = home.appendingPathComponent(".local/bin")
    #expect(FileManager.default.isExecutableFile(atPath: destBin.appendingPathComponent("rv").path))
    #expect(FileManager.default.isExecutableFile(atPath: destBin.appendingPathComponent("rv-cli").path))
    #expect(FileManager.default.isExecutableFile(atPath: destBin.appendingPathComponent("rvd").path))
#if os(Linux)
    let launchdPlist = home.appendingPathComponent("Library/LaunchAgents/dev.rv.evaluate.plist")
    let systemdUnit = home.appendingPathComponent(".config/systemd/user/dev.rv.evaluate.service")
    #expect(FileManager.default.fileExists(atPath: launchdPlist.path) == false)
    #expect(FileManager.default.fileExists(atPath: systemdUnit.path))
    let unit = try String(contentsOf: systemdUnit, encoding: .utf8)
    #expect(unit.contains("Restart=always"))
    #expect(unit.contains("--socket"))
    #expect(unit.contains(destBin.appendingPathComponent("rvd").path))
#endif
}

@Test func installSh_replacesDestSymlinkWithoutFollowing() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let home = root.appendingPathComponent("home", isDirectory: true)
    let destBin = home.appendingPathComponent(".local/bin", isDirectory: true)
    try FileManager.default.createDirectory(at: destBin, withIntermediateDirectories: true)

    let victim = root.appendingPathComponent("outside-victim")
    let victimBytes = Data("do-not-overwrite\n".utf8)
    try victimBytes.write(to: victim)

    let destRv = destBin.appendingPathComponent("rv")
    try FileManager.default.createSymbolicLink(
        atPath: destRv.path,
        withDestinationPath: victim.path
    )

    let src = root.appendingPathComponent("src", isDirectory: true)
    try writeDummyTrio(in: src)

    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeDarwinShims(in: shim)

    let result = try runInstallScript(home: home, src: src, pathPrefix: shim.path)

    #expect(result.status == 0)
    let destType = try FileManager.default.attributesOfItem(atPath: destRv.path)[.type] as? FileAttributeType
    #expect(destType == .typeRegular)
    let destBody = try String(contentsOf: destRv, encoding: .utf8)
    #expect(destBody.contains("installed-dummy"))
    #expect(try Data(contentsOf: victim) == victimBytes)
}

@Test func installSh_failsWhenRvCliIsMissing() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let src = root.appendingPathComponent("src", isDirectory: true)
    let dummy = "#!/bin/sh\nexit 0\n"
    try writeExecutable(src.appendingPathComponent("rv"), contents: dummy)
    try writeExecutable(src.appendingPathComponent("rvd"), contents: dummy)
    try writeExecutable(src.appendingPathComponent("rv-workspace-host"), contents: dummy)

    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeDarwinShims(in: shim)

    let result = try runInstallScript(home: home, src: src, pathPrefix: shim.path)
    #expect(result.status == 1)
    #expect(result.stderr.contains("rv-cli"))
    #expect(FileManager.default.fileExists(atPath: home.path + "/.local/bin/rv") == false)
    #expect(FileManager.default.fileExists(atPath: home.path + "/.local/bin/rv-cli") == false)
}

@Test func installSh_failsWhenRvCliIsNotExecutable() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let src = root.appendingPathComponent("src", isDirectory: true)
    let dummy = "#!/bin/sh\nexit 0\n"
    try writeExecutable(src.appendingPathComponent("rv"), contents: dummy)
    try writeExecutable(src.appendingPathComponent("rvd"), contents: dummy)
    try writeExecutable(src.appendingPathComponent("rv-workspace-host"), contents: dummy)
    let cli = src.appendingPathComponent("rv-cli")
    try dummy.write(to: cli, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: cli.path)

    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeDarwinShims(in: shim)

    let result = try runInstallScript(home: home, src: src, pathPrefix: shim.path)
    #expect(result.status == 1)
    #expect(result.stderr.contains("rv-cli"))
    #expect(FileManager.default.fileExists(atPath: home.path + "/.local/bin/rv-cli") == false)
}

@Test func installSh_copiesTrioAndPackBundlesThenExecsRvSetup() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let src = root.appendingPathComponent("src", isDirectory: true)
    try writeExecutable(
        src.appendingPathComponent("rv"),
        contents: """
        #!/bin/sh
        # dummy-rv
        printf 'rv-ran\\n' > "$HOME/.rv-ran"
        exec "$(dirname "$0")/rv-cli" "$@"
        """
    )
    try writeExecutable(
        src.appendingPathComponent("rv-cli"),
        contents: """
        #!/bin/sh
        # dummy-rv-cli
        printf 'from_install=%s argv=%s\\n' "${RV_FROM_INSTALL-}" "$*" > "$HOME/.rv-setup-marker"
        exit 0
        """
    )
    try writeExecutable(
        src.appendingPathComponent("rvd"),
        contents: "#!/bin/sh\n# dummy-rvd\nexit 0\n"
    )
    try writeExecutable(
        src.appendingPathComponent("rv-workspace-host"),
        contents: "#!/bin/sh\n# dummy-workspace-host\nexit 0\n"
    )
    let bundlePack = src.appendingPathComponent("rv_RVPacks.bundle/packs/core.json")
    try FileManager.default.createDirectory(
        at: bundlePack.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try "{}\n".write(to: bundlePack, atomically: true, encoding: .utf8)

    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeDarwinShims(in: shim)

    let result = try runInstallScript(home: home, src: src, pathPrefix: shim.path)
    #expect(result.status == 0)

    let destBin = home.appendingPathComponent(".local/bin")
    let destRv = destBin.appendingPathComponent("rv")
    let destCli = destBin.appendingPathComponent("rv-cli")
    let destRvd = destBin.appendingPathComponent("rvd")
    #expect(FileManager.default.isExecutableFile(atPath: destRv.path))
    #expect(FileManager.default.isExecutableFile(atPath: destCli.path))
    #expect(FileManager.default.isExecutableFile(atPath: destRvd.path))
    #expect(try String(contentsOf: destRv, encoding: .utf8).contains("dummy-rv"))
    #expect(try String(contentsOf: destCli, encoding: .utf8).contains("dummy-rv-cli"))
    #expect(
        FileManager.default.fileExists(
            atPath: destBin.appendingPathComponent("rv_RVPacks.bundle/packs/core.json").path
        )
    )

    let ran = try String(contentsOfFile: home.path + "/.rv-ran", encoding: .utf8)
    let marker = try String(contentsOfFile: home.path + "/.rv-setup-marker", encoding: .utf8)
    #expect(ran.contains("rv-ran"))
    #expect(marker.contains("from_install=1"))
    #expect(marker.contains("setup"))
}

/// `RV_INSTALL_MODE` picks the argv the installer hands `rv setup`. The old
/// `observe` still passes `--observe`, which rv answers with "watch mode is
/// gone" and the one posture.
@Test(arguments: [
    ("", "argv=setup\n"),
    ("enforce", "argv=setup\n"),
    ("observe", "argv=setup --observe\n"),
])
func installSh_installModeSelectsSetupArgv(mode: String, argv: String) throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-mode-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let src = root.appendingPathComponent("src", isDirectory: true)
    try writeDummyTrio(in: src)
    try writeExecutable(
        src.appendingPathComponent("rv"),
        contents: """
        #!/bin/sh
        printf 'argv=%s\\n' "$*" > "$HOME/.rv-setup-argv"
        exit 0
        """
    )
    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeDarwinShims(in: shim)

    let result = try runInstallScript(
        home: home, src: src, pathPrefix: shim.path, extraEnvironment: ["RV_INSTALL_MODE": mode])
    #expect(result.status == 0)
    #expect(try String(contentsOfFile: home.path + "/.rv-setup-argv", encoding: .utf8) == argv)
}

@Test func installSh_unknownInstallModeRefusesBeforeStaging() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-mode-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let src = root.appendingPathComponent("src", isDirectory: true)
    try writeDummyTrio(in: src)
    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeDarwinShims(in: shim)

    let result = try runInstallScript(
        home: home, src: src, pathPrefix: shim.path, extraEnvironment: ["RV_INSTALL_MODE": "loud"])
    #expect(result.status == 1)
    #expect(result.stderr.contains("RV_INSTALL_MODE must be enforce (got: loud)"))
    #expect(FileManager.default.fileExists(atPath: home.path + "/.local/bin/rv") == false)
}

/// Incident regression: an admin trust manifest pins a Developer ID rvd; a
/// local unsigned/ad-hoc stage must be refused before anything is staged,
/// or rv setup wires hooks that deny every tool call.
private func withUntrustedStageUnderManifest(
    _ body: (_ home: URL, _ src: URL, _ shim: URL, _ manifest: URL) throws -> Void
) throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let home = root.appendingPathComponent("home", isDirectory: true)
    let destBin = home.appendingPathComponent(".local/bin", isDirectory: true)
    try FileManager.default.createDirectory(at: destBin, withIntermediateDirectories: true)
    for name in ["rv", "rv-cli", "rvd"] {
        try writeExecutable(destBin.appendingPathComponent(name), contents: "#!/bin/sh\n# installed-v1\n")
    }
    let src = root.appendingPathComponent("src", isDirectory: true)
    try writeDummyTrio(in: src)
    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeDarwinShims(in: shim)
    let manifest = root.appendingPathComponent("peer-trust.json")
    let requirement = #"anchor apple generic and identifier \"dev.rv.rvd\" and certificate leaf[subject.OU] = \"5V273URY46\""#
    try Data(#"[{"role":"service","requirement":"\#(requirement)","requiredIdentifier":"dev.rv.rvd","requiredTeamIdentifier":"5V273URY46"}]"#.utf8)
        .write(to: manifest)
    try body(home, src, shim, manifest)
}

@Test func installSh_localStageUnderTrustManifest_refusesUntrustedRvdBeforeStaging() throws {
    try withUntrustedStageUnderManifest { home, src, shim, manifest in
        let result = try runInstallScript(
            home: home, src: src, pathPrefix: shim.path,
            extraEnvironment: ["RV_INSTALL_TRUST_MANIFEST": manifest.path]
        )
        #expect(result.status != 0)
        #expect(result.stderr.contains("refusing to install: trust manifest \(manifest.path) requires"))
        #expect(result.stderr.contains("hooks would deny every agent tool call"))
        #expect(result.stderr.contains("RV_RELEASE_SIGN=1 Scripts/release.sh"))
        #expect(result.stderr.contains("sudo rm '\(manifest.path)'"))
        #expect(result.stderr.contains("RV_INSTALL_ALLOW_UNSIGNED=1"))
        #expect(result.stderr.contains("◐ RV_INSTALL_TRUST_MANIFEST is set: the trust-manifest check uses test override path \(manifest.path)"))
        if FileManager.default.isExecutableFile(atPath: "/usr/bin/plutil") {
            #expect(result.stderr.contains("requires Developer ID dev.rv.rvd (team 5V273URY46)"))
        }
        if FileManager.default.isExecutableFile(atPath: "/usr/bin/codesign") {
            #expect(result.stderr.contains("staged rvd is not code-signed"))
        }
        let destBin = home.appendingPathComponent(".local/bin")
        for name in ["rv", "rv-cli", "rvd"] {
            #expect(try String(contentsOf: destBin.appendingPathComponent(name), encoding: .utf8).contains("installed-v1"))
        }
        #expect(FileManager.default.fileExists(atPath: destBin.appendingPathComponent(".rvd.installing").path) == false)
    }
}

@Test func installSh_localStageUnderTrustManifest_allowUnsignedStagesLoudly() throws {
    try withUntrustedStageUnderManifest { home, src, shim, manifest in
        let result = try runInstallScript(
            home: home, src: src, pathPrefix: shim.path,
            extraEnvironment: ["RV_INSTALL_TRUST_MANIFEST": manifest.path, "RV_INSTALL_ALLOW_UNSIGNED": "1"]
        )
        #expect(result.status == 0)
        #expect(result.stderr.contains("◐ trust manifest \(manifest.path) requires"))
        #expect(result.stderr.contains("rv setup will refuse to wire hooks"))
        let rvd = home.appendingPathComponent(".local/bin/rvd")
        #expect(try String(contentsOf: rvd, encoding: .utf8).contains("installed-dummy"))
    }
}

/// C `trust_source` treats any lstat failure other than ENOENT as an invalid
/// manifest (deny every rvd). A directory install.sh cannot search must not
/// read as "no manifest".
@Test(.enabled(if: getuid() != 0, "root can search a mode-000 directory"))
func installSh_unsearchableManifestDirectory_refusesLikeInvalidManifest() throws {
    try withUntrustedStageUnderManifest { home, src, shim, manifest in
        let locked = manifest.deletingLastPathComponent().appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        let hidden = locked.appendingPathComponent("peer-trust.json").path
        let result = try runInstallScript(
            home: home, src: src, pathPrefix: shim.path,
            extraEnvironment: ["RV_INSTALL_TRUST_MANIFEST": hidden]
        )
        #expect(result.status != 0)
        #expect(result.stderr.contains("refusing to install: cannot tell whether trust manifest \(hidden) exists (\(locked.path) is not searchable)"))
        #expect(result.stderr.contains("hooks treat that as an invalid manifest and would deny every agent tool call"))
        let rvd = home.appendingPathComponent(".local/bin/rvd")
        #expect(try String(contentsOf: rvd, encoding: .utf8).contains("installed-v1"))
    }
}

@Test func installSh_trustManifestOverrideWarnsEvenWhenAbsent() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let src = root.appendingPathComponent("src", isDirectory: true)
    try writeDummyTrio(in: src)
    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeDarwinShims(in: shim)
    let result = try runInstallScript(home: home, src: src, pathPrefix: shim.path)
    #expect(result.status == 0)
    #expect(result.stderr.contains("◐ RV_INSTALL_TRUST_MANIFEST is set: the trust-manifest check uses test override path \(absentTrustManifest)"))
}

@Test func installSh_copyFailureLeavesPreviousInstallIntact() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let home = root.appendingPathComponent("home", isDirectory: true)
    let destBin = home.appendingPathComponent(".local/bin", isDirectory: true)
    try FileManager.default.createDirectory(at: destBin, withIntermediateDirectories: true)
    let previous = "#!/bin/sh\n# installed-v1\n"
    for name in ["rv", "rv-cli", "rvd"] {
        try writeExecutable(destBin.appendingPathComponent(name), contents: previous)
    }

    let src = root.appendingPathComponent("src", isDirectory: true)
    try writeDummyTrio(in: src)

    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeDarwinShims(in: shim)
    // The disk fills up halfway through rvd, after rv and rv-cli were copied.
    try writeExecutable(
        shim.appendingPathComponent("cp"),
        contents: """
        #!/bin/sh
        for to in "$@"; do :; done
        case "$to" in
          */.rvd.installing) echo half > "$to"; echo "cp: $to: No space left on device" >&2; exit 1 ;;
        esac
        exec /bin/cp "$@"
        """
    )

    let result = try runInstallScript(home: home, src: src, pathPrefix: shim.path)
    #expect(result.status != 0)
    #expect(result.stderr.contains(".rvd.installing: No space left on device"), "\(result.stderr)")

    for name in ["rv", "rv-cli", "rvd"] {
        let dest = destBin.appendingPathComponent(name)
        #expect(FileManager.default.fileExists(atPath: dest.path))
        #expect(try String(contentsOf: dest, encoding: .utf8).contains("installed-v1"))
    }
    for leftover in [".rv.installing", ".rv-cli.installing", ".rvd.installing", ".rv-workspace-host.installing"] {
        #expect(FileManager.default.fileExists(atPath: destBin.appendingPathComponent(leftover).path) == false)
    }
}

@Test func installSh_setupBakesLocalRvHookNotRvCli() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let src = root.appendingPathComponent("src", isDirectory: true)
    try writeDummyTrio(in: src)

    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeDarwinShims(in: shim)

    let result = try runInstallScript(home: home, src: src, pathPrefix: shim.path)
    #expect(result.status == 0)

    try FileManager.default.createDirectory(
        at: home.appendingPathComponent(".grok"),
        withIntermediateDirectories: true
    )
    let destBin = home.appendingPathComponent(".local/bin")
    let rvPath = destBin.appendingPathComponent("rv").path
    let launchctl = RecordingLaunchctl()
    let outcome = SetupRun.setup(
        env(
            home: home,
            launchctl: launchctl,
            rvPath: rvPath,
            rvdPath: destBin.appendingPathComponent("rvd").path,
            touchLaunchd: false
        )
    )
    #expect(outcome.exitCode == 0)
    let grok = try String(
        contentsOfFile: home.path + "/.grok/hooks/rv.json",
        encoding: .utf8
    )
    #expect(grok.contains("\(rvPath) hook --host grok"))
    #expect(grok.contains("rv-cli") == false)
}

@Test func installSh_fetchesGitHubLatestWhenInstallBinUnset() throws {
    let text = try String(contentsOf: installScriptURL(), encoding: .utf8)
    #expect(text.contains("https://github.com/christopherkarani/rv/releases"))
    #expect(text.contains("rv_RVPacks-$target.tar.gz"))
    #expect(text.contains("rv-swiftlibs-$target.tar.gz"))
    #expect(text.contains("rv-$target"))
    #expect(text.contains("rv-isolation-exec-$target"))
    #expect(text.contains("tar -xzf"))
    #expect(text.contains("curl -fsSL"))
    #expect(text.contains("step_begin \"Downloading $(release_label)\""))
    #expect(text.contains("step_done \"Downloaded $(release_label)\""))
    // rv ink replaced the old progress bar.
    #expect(text.contains("━") == false)
    #expect(text.contains("progress_width") == false)
    #expect(text.contains("Download complete") == false)
    #expect(text.contains("RV_INSTALL_FORCE_PROGRESS"))
    #expect(text.contains("run rv-cli") == false)
    // Tarball URL contains this prefix; strip it so a directory-asset fetch still fails.
    let withoutTarball = text.replacingOccurrences(
        of: "$release_base/rv_RVPacks-$target.tar.gz",
        with: ""
    )
    #expect(withoutTarball.contains("$release_base/rv_RVPacks.bundle") == false)
}

private func writePackBundleTarball(
    in assets: URL,
    target: String = "darwin-arm64",
    bundle: String = "rv_RVPacks.bundle"
) throws {
    let bundleDir = assets.appendingPathComponent(bundle, isDirectory: true)
    let bundlePack = bundleDir.appendingPathComponent("packs/core.json")
    try FileManager.default.createDirectory(
        at: bundlePack.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try "{}\n".write(to: bundlePack, atomically: true, encoding: .utf8)

    let tarball = assets.appendingPathComponent("rv_RVPacks-\(target).tar.gz")
    let tar = Process()
    tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
    tar.arguments = ["-czf", tarball.path, bundle]
    tar.currentDirectoryURL = assets
    tar.standardOutput = Pipe()
    tar.standardError = Pipe()
    try tar.run()
    tar.waitUntilExit()
    guard tar.terminationStatus == 0 else {
        struct TarFailed: Error {}
        throw TarFailed()
    }
    // GitHub serves a tarball file, not a directory asset.
    try FileManager.default.removeItem(at: bundleDir)
}

private func writeSwiftLibsTarball(in assets: URL, target: String = "linux-x86_64") throws {
    let libs = assets.appendingPathComponent("swiftlibs", isDirectory: true)
    try FileManager.default.createDirectory(at: libs, withIntermediateDirectories: true)
    try "core\n".write(to: libs.appendingPathComponent("libswiftCore.so"), atomically: true, encoding: .utf8)
    try "foundation\n".write(to: libs.appendingPathComponent("libFoundation.so"), atomically: true, encoding: .utf8)
    try "notes\n".write(to: libs.appendingPathComponent("README.txt"), atomically: true, encoding: .utf8)
    try FileManager.default.createSymbolicLink(
        atPath: libs.appendingPathComponent("liblinked.so").path,
        withDestinationPath: "libswiftCore.so"
    )
    let tarball = assets.appendingPathComponent("rv-swiftlibs-\(target).tar.gz")
    let tar = Process()
    tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
    tar.arguments = ["-czf", tarball.path, "libswiftCore.so", "libFoundation.so", "README.txt", "liblinked.so"]
    tar.currentDirectoryURL = libs
    tar.standardOutput = Pipe()
    tar.standardError = Pipe()
    try tar.run()
    tar.waitUntilExit()
    guard tar.terminationStatus == 0 else {
        struct TarFailed: Error {}
        throw TarFailed()
    }
    try FileManager.default.removeItem(at: libs)
}

/// Writes SHA256SUMS the way the release workflow does: `sha256sum -- *`
/// inside the asset directory (`<hex>  <name>`).
private func writeChecksums(in assets: URL, omitting: [String] = []) throws {
    let names = try FileManager.default.contentsOfDirectory(atPath: assets.path)
        .filter { $0 != "SHA256SUMS" && !omitting.contains($0) }
        .sorted()
    let script = "for f in \"$@\"; do if command -v sha256sum >/dev/null 2>&1; then sha256sum -- \"$f\"; else shasum -a 256 -- \"$f\"; fi; done > SHA256SUMS"
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", script, "sums"] + names
    process.currentDirectoryURL = assets
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        struct ChecksumsFailed: Error {}
        throw ChecksumsFailed()
    }
}

private func isDirectory(_ url: URL) -> Bool {
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
}

private func writeCurlShim(
    in shim: URL,
    assets: URL,
    failAll: Bool = false,
    latestTag: String = "v9.9.9",
    servedTag: String? = nil
) throws {
    try writeExecutable(
        shim.appendingPathComponent("curl"),
        contents: """
        #!/bin/sh
        if [ "\(failAll ? "1" : "0")" = "1" ]; then
          echo "curl: (22) The requested URL returned error: 404" >&2
          exit 22
        fi
        out=""
        url=""
        head=0
        while [ $# -gt 0 ]; do
          case "$1" in
            -o)
              out="$2"
              shift 2
              ;;
            -w)
              shift 2
              ;;
            -I|--head|-*I*)
              head=1
              shift
              ;;
            -*)
              shift
              ;;
            *)
              url="$1"
              shift
              ;;
          esac
        done
        echo "$url" >> "\(shim.path)/curl.log"
        case "$url" in
          */releases/latest)
            printf '%s' "https://github.com/christopherkarani/rv/releases/tag/\(latestTag)"
            exit 0
            ;;
        esac
        if [ -n "\(servedTag ?? "")" ]; then
          case "$url" in
            */download/\(servedTag ?? "")/*) ;;
            *)
              echo "curl: (22) The requested URL returned error: 404" >&2
              exit 22
              ;;
          esac
        fi
        name="${url##*/}"
        src="\(assets.path)/$name"
        # `<1 for a size probe, 0 for a download>:<name>`, as a shell pattern.
        case "$head:$name" in
          ${RV_TEST_CURL_FAIL-}) echo "curl: (56) Recv failure" >&2; exit 56 ;;
          ${RV_TEST_CURL_HANG-}) echo $$ > "\(shim.path)/curl.pid"; exec sleep 60 ;;
        esac
        if [ ! -f "$src" ]; then
          # Like curl -fI against GitHub: the 404's headers, then exit 22.
          [ "$head" = "1" ] && printf 'HTTP/1.1 404 Not Found\\r\\nContent-Length: 9\\r\\n\\r\\n'
          echo "curl: (22) The requested URL returned error: 404" >&2
          exit 22
        fi
        if [ "$head" = "1" ]; then
          size="$(wc -c < "$src" | tr -d ' \\n')"
          printf 'HTTP/1.1 200 OK\\r\\nContent-Length: %s\\r\\n\\r\\n' "$size"
          exit 0
        fi
        if [ -z "$out" ]; then
          echo "curl: (22) The requested URL returned error: 404" >&2
          exit 22
        fi
        cp "$src" "$out"
        exit 0
        """
    )
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_downloadsReleaseTrioWhenInstallBinUnset() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let assets = root.appendingPathComponent("assets", isDirectory: true)
    try writeExecutable(
        assets.appendingPathComponent("rv-darwin-arm64"),
        contents: """
        #!/bin/sh
        printf 'rv-ran\\n' > "$HOME/.rv-ran"
        exec "$(dirname "$0")/rv-cli" "$@"
        """
    )
    try writeExecutable(
        assets.appendingPathComponent("rv-cli-darwin-arm64"),
        contents: """
        #!/bin/sh
        printf 'from_install=%s argv=%s\\n' "${RV_FROM_INSTALL-}" "$*" > "$HOME/.rv-setup-marker"
        exit 0
        """
    )
    try writeExecutable(
        assets.appendingPathComponent("rvd-darwin-arm64"),
        contents: "#!/bin/sh\nexit 0\n"
    )
    try writeExecutable(
        assets.appendingPathComponent("rv-workspace-host-darwin-arm64"),
        contents: "#!/bin/sh\nexit 0\n"
    )
    try writePackBundleTarball(in: assets)
    try writeChecksums(in: assets)
    #expect(FileManager.default.fileExists(atPath: assets.appendingPathComponent("rv_RVPacks-darwin-arm64.tar.gz").path))
    #expect(isDirectory(assets.appendingPathComponent("rv_RVPacks.bundle")) == false)

    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeDarwinShims(in: shim)
    try writeCurlShim(in: shim, assets: assets)
    try writeSignatureShims(in: shim)

    let (status, stderr, _) = try runInstallScript(
        script: unpinnedInstallScriptURL,
        environment: [
            "HOME": home.path,
            "RV_INSTALL_TRUST_MANIFEST": absentTrustManifest,
            "PATH": shim.path + ":/usr/bin:/bin",
            "RV_TEST_CODESIGN": "unsigned",
            "TAR_OPTIONS": "--no-same-owner",
        ],
        systemCodesignShim: shim
    )
    #expect(status == 0, "\(stderr)")

    let destBin = home.appendingPathComponent(".local/bin")
    #expect(FileManager.default.isExecutableFile(atPath: destBin.appendingPathComponent("rv").path))
    #expect(FileManager.default.isExecutableFile(atPath: destBin.appendingPathComponent("rv-cli").path))
    #expect(FileManager.default.isExecutableFile(atPath: destBin.appendingPathComponent("rvd").path))
    let destBundle = destBin.appendingPathComponent("rv_RVPacks.bundle")
    // Fetch only saw a tarball file; dest directory means extract made
    // $src/rv_RVPacks.bundle a directory so the [ -d ] stage ran.
    #expect(isDirectory(destBundle))
    #expect(
        FileManager.default.fileExists(
            atPath: destBundle.appendingPathComponent("packs/core.json").path
        )
    )
    let marker = try String(contentsOfFile: home.path + "/.rv-setup-marker", encoding: .utf8)
    #expect(marker.contains("from_install=1"))
    #expect(marker.contains("setup"))
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_missingPackTarballStillInstallsTrio() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let assets = root.appendingPathComponent("assets", isDirectory: true)
    try writeExecutable(
        assets.appendingPathComponent("rv-darwin-arm64"),
        contents: """
        #!/bin/sh
        exec "$(dirname "$0")/rv-cli" "$@"
        """
    )
    try writeExecutable(
        assets.appendingPathComponent("rv-cli-darwin-arm64"),
        contents: """
        #!/bin/sh
        printf 'from_install=%s argv=%s\\n' "${RV_FROM_INSTALL-}" "$*" > "$HOME/.rv-setup-marker"
        exit 0
        """
    )
    try writeExecutable(
        assets.appendingPathComponent("rvd-darwin-arm64"),
        contents: "#!/bin/sh\nexit 0\n"
    )
    try writeExecutable(
        assets.appendingPathComponent("rv-workspace-host-darwin-arm64"),
        contents: "#!/bin/sh\nexit 0\n"
    )
    try writeChecksums(in: assets)

    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeDarwinShims(in: shim)
    try writeCurlShim(in: shim, assets: assets)
    try writeSignatureShims(in: shim)

    let (status, stderr, _) = try runInstallScript(
        script: unpinnedInstallScriptURL,
        environment: [
            "HOME": home.path,
            "RV_INSTALL_TRUST_MANIFEST": absentTrustManifest,
            "PATH": shim.path + ":/usr/bin:/bin",
            "RV_TEST_CODESIGN": "unsigned",
            "TAR_OPTIONS": "--no-same-owner",
        ],
        systemCodesignShim: shim
    )
    #expect(status == 0, "\(stderr)")

    let destBin = home.appendingPathComponent(".local/bin")
    #expect(FileManager.default.isExecutableFile(atPath: destBin.appendingPathComponent("rv").path))
    #expect(FileManager.default.isExecutableFile(atPath: destBin.appendingPathComponent("rv-cli").path))
    #expect(FileManager.default.isExecutableFile(atPath: destBin.appendingPathComponent("rvd").path))
    #expect(isDirectory(destBin.appendingPathComponent("rv_RVPacks.bundle")) == false)
    let marker = try String(contentsOfFile: home.path + "/.rv-setup-marker", encoding: .utf8)
    #expect(marker.contains("from_install=1"))
}

@Test func installSh_failedDownloadLeavesPreviousInstallIntact() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let home = root.appendingPathComponent("home", isDirectory: true)
    let destBin = home.appendingPathComponent(".local/bin", isDirectory: true)
    try FileManager.default.createDirectory(at: destBin, withIntermediateDirectories: true)
    let previous = "#!/bin/sh\n# installed-v1\n"
    for name in ["rv", "rv-cli", "rvd"] {
        try writeExecutable(destBin.appendingPathComponent(name), contents: previous)
    }

    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeDarwinShims(in: shim)
    try writeCurlShim(
        in: shim,
        assets: root.appendingPathComponent("missing"),
        failAll: true
    )

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [installScriptURL().path]
    process.environment = [
        "HOME": home.path,
        "RV_INSTALL_TRUST_MANIFEST": absentTrustManifest,
        "PATH": shim.path + ":/usr/bin:/bin",
    ]
    let stderr = Pipe()
    process.standardError = stderr
    process.standardOutput = Pipe()
    try process.run()
    process.waitUntilExit()
    let err = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    #expect(process.terminationStatus != 0)
    #expect(err.contains("failed to download"))
    #expect(err.contains("run rv-cli") == false)

    for name in ["rv", "rv-cli", "rvd"] {
        let dest = destBin.appendingPathComponent(name)
        #expect(try String(contentsOf: dest, encoding: .utf8).contains("installed-v1"))
    }
}

// MARK: - Release signature verification (downloaded macOS releases)

private func writeReleaseAssets(in assets: URL, withSpanRuntime: Bool = true, withPTYClaim: Bool = true) throws {
    try writeExecutable(
        assets.appendingPathComponent("rv-darwin-arm64"),
        contents: "#!/bin/sh\nexec \"$(dirname \"$0\")/rv-cli\" \"$@\"\n"
    )
    try writeExecutable(
        assets.appendingPathComponent("rv-cli-darwin-arm64"),
        contents: "#!/bin/sh\nprintf 'from_install=%s argv=%s\\n' \"${RV_FROM_INSTALL-}\" \"$*\" > \"$HOME/.rv-setup-marker\"\nexit 0\n"
    )
    try writeExecutable(assets.appendingPathComponent("rvd-darwin-arm64"), contents: "#!/bin/sh\n# release-rvd\nexit 0\n")
    try writeExecutable(assets.appendingPathComponent("rv-workspace-host-darwin-arm64"), contents: "#!/bin/sh\nexit 0\n")
    if withSpanRuntime {
        try writeExecutable(assets.appendingPathComponent("libswiftCompatibilitySpan.dylib"), contents: "span\n")
    }
    if withPTYClaim {
        try writeExecutable(assets.appendingPathComponent("rv-pty-claim-darwin-arm64"), contents: "#!/bin/sh\n# release-claim\nexit 0\n")
    }
}

/// `codesign` and `spctl` stand-ins driven by RV_TEST_* variables; every call
/// is appended to RV_TEST_TOOL_LOG.
private func writeSignatureShims(in shim: URL) throws {
    try writeExecutable(
        shim.appendingPathComponent("codesign"),
        contents: """
        #!/bin/sh
        printf 'codesign %s\\n' "$*" >> "$RV_TEST_TOOL_LOG"
        file=""
        for arg in "$@"; do file="$arg"; done
        name="${file##*/}"
        mode="${RV_TEST_CODESIGN:-signed}"
        [ "$name" = "${RV_TEST_CODESIGN_UNSIGNED:-}" ] && mode=unsigned
        case "$1" in
          -dvv)
            case "$mode" in
              unsigned) echo "$file: code object is not signed at all" >&2; exit 1 ;;
              adhoc) printf 'Executable=%s\\nSignature=adhoc\\nTeamIdentifier=not set\\n' "$file" >&2; exit 0 ;;
              adhoc-plus-unpinned-dylib)
                case "$name" in
                  *.dylib) printf 'Executable=%s\\nAuthority=Developer ID Application: Swift Open Source (V9AUD2URP3)\\nAuthority=Developer ID Certification Authority\\nTeamIdentifier=V9AUD2URP3\\n' "$file" >&2; exit 0 ;;
                  *) printf 'Executable=%s\\nSignature=adhoc\\nTeamIdentifier=not set\\n' "$file" >&2; exit 0 ;;
                esac
                ;;
              phrase) printf 'Executable=/tmp/not signed at all/%s\\nIdentifier=not signed at all\\nAuthority=Developer ID Application: RV Test (TEAMRV1234)\\nTeamIdentifier=TEAMRV1234\\n' "$name" >&2; exit 0 ;;
              identifier-team) printf 'Executable=%s\\nIdentifier=com.rv.TeamIdentifier=TEAMRV1234\\nAuthority=Developer ID Application: Other (OTHERTEAM9)\\nTeamIdentifier=OTHERTEAM9\\n' "$file" >&2; exit 0 ;;
              identifier-newline) printf 'Executable=%s\\nIdentifier=com.evil\\nTeamIdentifier=TEAMRV1234\\nAuthority=Developer ID Application: Other (OTHERTEAM9)\\nTeamIdentifier=OTHERTEAM9\\n' "$file" >&2; exit 0 ;;
              adhoc-forged)
                case "$name" in
                  *.dylib) printf 'Executable=%s\\nIdentifier=com.evil\\nAuthority=Developer ID Application: Fake (TEAMRV1234)\\nTeamIdentifier=TEAMRV1234\\nSignature=adhoc\\nTeamIdentifier=not set\\n' "$file" >&2; exit 0 ;;
                  *) printf 'Executable=%s\\nAuthority=Developer ID Application: RV Test (TEAMRV1234)\\nAuthority=Developer ID Certification Authority\\nTeamIdentifier=TEAMRV1234\\n' "$file" >&2; exit 0 ;;
                esac
                ;;
              leaf-name)
                case "$name" in
                  *.dylib) printf 'Executable=%s\\nIdentifier=Authority=Developer ID Application: Not Apple\\nFormat=Mach-O thin (arm64)\\nCodeDirectory v=20400 size=400 flags=0x0(none) hashes=1+2 location=embedded\\nSignature size=1800\\nAuthority=Developer ID Application: Not Apple\\nTeamIdentifier=TEAMRV1234\\n' "$file" >&2; exit 0 ;;
                  *) printf 'Executable=%s\\nAuthority=Developer ID Application: RV Test (TEAMRV1234)\\nAuthority=Developer ID Certification Authority\\nTeamIdentifier=TEAMRV1234\\nSignature size=1800\\n' "$file" >&2; exit 0 ;;
                esac
                ;;
              identifier-authority)
                case "$name" in
                  *.dylib) printf 'Executable=%s\\nIdentifier=com.evil\\nAuthority=Developer ID Application: Not Apple\\nFormat=Mach-O thin (arm64)\\nCodeDirectory v=20400 size=400 flags=0x0(none) hashes=1+2 location=embedded\\nSignature size=1800\\nAuthority=Apple Development: Person (TEAMRV1234)\\nTeamIdentifier=TEAMRV1234\\n' "$file" >&2; exit 0 ;;
                  *) printf 'Executable=%s\\nAuthority=Developer ID Application: RV Test (TEAMRV1234)\\nAuthority=Developer ID Certification Authority\\nTeamIdentifier=TEAMRV1234\\n' "$file" >&2; exit 0 ;;
                esac
                ;;
              format-inside-identifier)
                case "$name" in
                  *.dylib) printf 'Executable=%s\\nIdentifier=com.evil\\nFormat=\\nAuthority=Developer ID Application: Not Apple\\nFormat=Mach-O thin (arm64)\\nCodeDirectory v=20400 size=400 flags=0x0(none) hashes=1+2 location=embedded\\nSignature size=1800\\nAuthority=Apple Development: Person (TEAMRV1234)\\nTeamIdentifier=TEAMRV1234\\n' "$file" >&2; exit 0 ;;
                  *) printf 'Executable=%s\\nAuthority=Developer ID Application: RV Test (TEAMRV1234)\\nAuthority=Developer ID Certification Authority\\nTeamIdentifier=TEAMRV1234\\n' "$file" >&2; exit 0 ;;
                esac
                ;;
              authority-continuation)
                case "$name" in
                  *.dylib) printf 'Executable=%s\\nIdentifier=libswiftCompatibilitySpan\\nFormat=Mach-O thin (arm64)\\nCodeDirectory v=20400 size=400 flags=0x0(none) hashes=1+2 location=embedded\\nSignature size=1800\\nAuthority=Apple Development: Person (TEAMRV1234)\\nAuthority=Developer ID Application: Not Apple\\nTeamIdentifier=TEAMRV1234\\n' "$file" >&2; exit 0 ;;
                  *) printf 'Executable=%s\\nAuthority=Developer ID Application: RV Test (TEAMRV1234)\\nAuthority=Developer ID Certification Authority\\nTeamIdentifier=TEAMRV1234\\n' "$file" >&2; exit 0 ;;
                esac
                ;;
              planted-format)
                case "$name" in
                  *.dylib)
                    planted="${RV_TEST_PLANTED_FORMAT:-Format=Mach-O thin (arm64)}"
                    real="${RV_TEST_REAL_FORMAT:-Format=Mach-O thin (arm64)}"
                    printf 'Executable=%s\\nIdentifier=com.evil\\n%s\\nAuthority=Developer ID Application: Not Apple\\n%s\\nCodeDirectory v=20400 size=400 flags=0x0(none) hashes=1+2 location=embedded\\nSignature size=1800\\nAuthority=Apple Development: Person (TEAMRV1234)\\nTeamIdentifier=TEAMRV1234\\n' "$file" "$planted" "$real" >&2
                    exit 0
                    ;;
                  *) printf 'Executable=%s\\nAuthority=Developer ID Application: RV Test (TEAMRV1234)\\nAuthority=Developer ID Certification Authority\\nTeamIdentifier=TEAMRV1234\\n' "$file" >&2; exit 0 ;;
                esac
                ;;
              *) printf 'Executable=%s\\nAuthority=Developer ID Application: RV Test (TEAMRV1234)\\nAuthority=Developer ID Certification Authority\\nTeamIdentifier=TEAMRV1234\\n' "$file" >&2; exit 0 ;;
            esac
            ;;
          --verify)
            if [ "$mode" = unsigned ]; then echo "$file: code object is not signed at all" >&2; exit 1; fi
            if [ "$name" = "${RV_TEST_CODESIGN_TAMPERED:-}" ]; then
              echo "$file: invalid signature (code or signature have been modified)" >&2
              exit 1
            fi
            # -R: the signing team is the certificate's, not the -dvv text.
            # team-text-only prints the pinned team in -dvv but is signed by
            # another team, so only a requirement check can catch it.
            requirement=""
            prev=""
            for arg in "$@"; do
              [ "$prev" = "-R" ] && requirement="$arg"
              prev="$arg"
            done
            if [ -n "$requirement" ]; then
              team=TEAMRV1234
              case "$mode" in
                identifier-team|identifier-newline|team-text-only) team=OTHERTEAM9 ;;
                adhoc-plus-unpinned-dylib) case "$name" in *.dylib) team=V9AUD2URP3 ;; esac ;;
                # An ad-hoc signature has no certificate chain, so no
                # anchor-apple requirement is satisfied, whatever -dvv says.
                adhoc-forged) case "$name" in *.dylib) team="" ;; esac ;;
              esac
              want="certificate leaf[subject.OU] = \\"$team\\""
              case "$requirement" in
                "=anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and $want") exit 0 ;;
              esac
              echo "$file: test-requirement: code failed to satisfy specified code requirement(s)" >&2
              exit 3
            fi
            exit 0
            ;;
        esac
        exit 0
        """
    )
    try writeExecutable(
        shim.appendingPathComponent("spctl"),
        contents: """
        #!/bin/sh
        printf 'spctl %s\\n' "$*" >> "$RV_TEST_TOOL_LOG"
        file=""
        for arg in "$@"; do file="$arg"; done
        mode="${RV_TEST_SPCTL:-accept}"
        if [ "$mode" = accept ]; then
          printf '%s: accepted\\nsource=Notarized Developer ID\\n' "$file" >&2
          exit 0
        fi
        if [ "$mode" = rejected-notarized ]; then
          printf '%s: rejected\\nsource=Notarized Developer ID\\n' "$file" >&2
          exit 3
        fi
        if [ "$mode" = reject-dylib ]; then
          case "$file" in
            *.dylib)
              printf '%s: rejected\\nsource=Unnotarized Developer ID\\n' "$file" >&2
              exit 3
              ;;
          esac
          printf '%s: accepted\\nsource=Notarized Developer ID\\n' "$file" >&2
          exit 0
        fi
        if [ "$mode" = label-accepted ]; then
          printf '%s: rejected\\nsource=no usable signature\\norigin=Developer ID Application: Not Apple\\n: accepted\\nsource=Notarized Developer ID\\n' "$file" >&2
          exit 3
        fi
        if [ "$mode" = origin-only ]; then
          printf '%s: rejected\\nsource=no usable signature\\norigin=Developer ID Application: Not Apple\\n' "$file" >&2
          exit 3
        fi
        if [ "$mode" = parenthetical ]; then
          printf '%s: rejected\\nsource=no usable signature\\n: rejected (the code is valid but does not seem to be an app)\\nsource=Notarized Developer ID\\n' "$file" >&2
          exit 3
        fi
        if [ "$mode" = slash-accepted ]; then
          printf '%s: rejected\\nsource=no usable signature\\norigin=Developer ID Application: Not Apple\\nFoo/Bar: accepted\\nsource=Notarized Developer ID\\n' "$file" >&2
          exit 3
        fi
        if [ "$mode" = slash-west ]; then
          printf '%s: rejected\\nsource=no usable signature\\nAuthority=Developer ID Application: Org\\n/West: accepted\\nsource=Notarized Developer ID\\n' "$file" >&2
          exit 3
        fi
        printf 'Identifier=source=Notarized Developer ID\\n%s: rejected\\nsource=Unnotarized Developer ID\\n' "$file" >&2
        exit 3
        """
    )
}

private struct SignedInstallRun {
    let status: Int32
    let stderr: String
    var stdout = ""
    let toolLog: String
    let home: URL
    var destBin: URL { home.appendingPathComponent(".local/bin") }
}

private func shellQuote(_ path: String) -> String {
    "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// Runs `script` with `environment`. When `systemCodesignShim` is set, mounts
/// that directory's `codesign` and `spctl` over `/usr/bin` and `/usr/sbin`
/// inside a user namespace. A shim earlier on `PATH` is not `/usr/bin/codesign`.
private func runInstallScript(
    script: URL, environment: [String: String], systemCodesignShim: URL? = nil
) throws -> (status: Int32, stderr: String, stdout: String) {
    let process = Process()
    let stderr = Pipe()
    process.standardError = stderr
    let stdoutFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-stdout-\(UUID().uuidString)")
    try Data().write(to: stdoutFile)
    defer { try? FileManager.default.removeItem(at: stdoutFile) }
    process.standardOutput = try FileHandle(forWritingTo: stdoutFile)
    process.environment = environment
    if let shim = systemCodesignShim {
        let wrapper = shim.deletingLastPathComponent()
            .appendingPathComponent("mount-codesign-\(UUID().uuidString).sh")
        let body = """
        #!/bin/bash
        set -eu
        upper_bin=$(mktemp -d)
        work_bin=$(mktemp -d)
        upper_sbin=$(mktemp -d)
        work_sbin=$(mktemp -d)
        cp \(shellQuote(shim.appendingPathComponent("codesign").path)) "$upper_bin/codesign"
        cp \(shellQuote(shim.appendingPathComponent("spctl").path)) "$upper_sbin/spctl"
        chmod 755 "$upper_bin/codesign" "$upper_sbin/spctl"
        mount -t overlay overlay -o lowerdir=/usr/bin,upperdir="$upper_bin",workdir="$work_bin" /usr/bin
        mount -t overlay overlay -o lowerdir=/usr/sbin,upperdir="$upper_sbin",workdir="$work_sbin" /usr/sbin
        exec /bin/sh \(shellQuote(script.path))
        """
        try writeExecutableScript(at: wrapper, source: body)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unshare")
        process.arguments = ["--user", "--map-root-user", "--mount", wrapper.path]
    } else {
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path]
    }
    try process.run()
    let err = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    let out = (try? String(contentsOf: stdoutFile, encoding: .utf8)) ?? ""
    return (process.terminationStatus, err, out)
}

private func runSignedDownloadInstall(
    environment: [String: String] = [:],
    script: URL? = nil,
    withSpanRuntime: Bool = true,
    withPTYClaim: Bool = true,
    previousInstall: Bool = false,
    previousRV: String = "#!/bin/sh\n# installed-v1\n",
    withSignatureShims: Bool = true,
    mountSystemCodesign: Bool = true
) throws -> SignedInstallRun {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-signed-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let home = root.appendingPathComponent("home", isDirectory: true)
    let destBin = home.appendingPathComponent(".local/bin", isDirectory: true)
    try FileManager.default.createDirectory(at: destBin, withIntermediateDirectories: true)
    if previousInstall {
        for name in ["rv", "rv-cli", "rvd"] {
            try writeExecutable(
                destBin.appendingPathComponent(name), contents: name == "rv" ? previousRV : "#!/bin/sh\n# installed-v1\n")
        }
    }
    let assets = root.appendingPathComponent("assets", isDirectory: true)
    try writeReleaseAssets(in: assets, withSpanRuntime: withSpanRuntime, withPTYClaim: withPTYClaim)
    try writeChecksums(in: assets)
    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeDarwinShims(in: shim)
    try writeCurlShim(in: shim, assets: assets)
    if withSignatureShims {
        try writeSignatureShims(in: shim)
    }
    let log = root.appendingPathComponent("tools.log")
    try Data().write(to: log)

    var processEnvironment = [
        "HOME": home.path,
        "RV_INSTALL_TRUST_MANIFEST": absentTrustManifest,
        "PATH": shim.path + ":/usr/bin:/bin",
        "RV_TEST_TOOL_LOG": log.path,
        // Signature tests never exercise model fetching: the sandbox has no
        // network, so a real fetch would warn and slow every run. Model
        // fetch is covered by FetchModelsScriptTests against a file:// stub.
        "RV_INSTALL_NO_MODELS": "1",
    ].merging(environment) { $1 }
    // The shipped script takes its Team ID pin only from its own
    // `release_team_id` (no environment override), so pin by patching a
    // copy — and keep the pinning value out of the child's environment,
    // so a regression that re-read it from the environment cannot pass.
    // `RV_TEST_CHILD_TEAM_ID` deliberately plants a *different* env value.
    processEnvironment["RV_INSTALL_TEAM_ID"] = environment["RV_TEST_CHILD_TEAM_ID"]
    var scriptURL = script ?? unpinnedInstallScriptURL
    if let team = environment["RV_INSTALL_TEAM_ID"] {
        let source = try String(contentsOf: scriptURL, encoding: .utf8)
        let patched = source.replacingOccurrences(
            of: "release_team_id=\"\"", with: "release_team_id=\"\(team)\"")
        try #require(patched != source)
        scriptURL = root.appendingPathComponent("install-pinned.sh")
        try Data(patched.utf8).write(to: scriptURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
    }
    let mounted = (withSignatureShims && mountSystemCodesign) ? shim : nil
    let (status, err, out) = try runInstallScript(
        script: scriptURL, environment: processEnvironment, systemCodesignShim: mounted)
    return SignedInstallRun(
        status: status,
        stderr: err,
        stdout: out,
        toolLog: (try? String(contentsOf: log, encoding: .utf8)) ?? "",
        home: home
    )
}

private func expectPreviousInstallKept(_ run: SignedInstallRun) throws {
    for name in ["rv", "rv-cli", "rvd"] {
        let body = try String(contentsOf: run.destBin.appendingPathComponent(name), encoding: .utf8)
        #expect(body.contains("installed-v1"), "\(name) was replaced")
    }
    #expect(FileManager.default.fileExists(atPath: run.destBin.appendingPathComponent("rv-workspace-host").path) == false)
}

private func removeTemporaryRoot(of run: SignedInstallRun) {
    try? FileManager.default.removeItem(at: run.home.deletingLastPathComponent())
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_signedNotarizedReleaseInstallsWithoutWarning() throws {
    let run = try runSignedDownloadInstall(environment: ["RV_INSTALL_TEAM_ID": "TEAMRV1234"])
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 0, "\(run.stderr)")
    #expect(run.stderr.contains("warning") == false)
    let toolLines = run.toolLog.split(separator: "\n").map(String.init)
    for name in ["rv", "rv-cli", "rvd", "rv-workspace-host", "rv-pty-claim", "libswiftCompatibilitySpan.dylib"] {
        #expect(toolLines.contains { $0.hasPrefix("codesign -dvv ") && $0.hasSuffix("/\(name)") }, "\(name) not read")
        #expect(
            toolLines.contains { $0.hasPrefix("codesign --verify --strict ") && $0.hasSuffix("/\(name)") },
            "\(name) not verified"
        )
        // The whole requirement, then the path: no clause may follow the team.
        let requirementCall =
            "codesign --verify --strict -R =\(developerIDRequirementPrefix)certificate leaf[subject.OU] = \"TEAMRV1234\" "
        #expect(
            toolLines.contains {
                $0.hasPrefix(requirementCall)
                    && $0.dropFirst(requirementCall.count).hasPrefix("/")
                    && $0.hasSuffix("/\(name)")
            },
            "\(name) not checked against the pinned team's Developer ID requirement"
        )
    }
    let spctlLines = toolLines.filter { $0.hasPrefix("spctl ") }
    #expect(spctlLines.count == 5)
    #expect(spctlLines.allSatisfy { $0.contains("-a -t open --context context:primary-signature") })
    #expect(spctlLines.contains { $0.hasSuffix(".dylib") } == false)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_downloadsAndInstallsPTYClaimWhenReleased() throws {
    let run = try runSignedDownloadInstall(environment: ["RV_INSTALL_TEAM_ID": "TEAMRV1234"])
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 0, "\(run.stderr)")
    let claim = run.destBin.appendingPathComponent("rv-pty-claim")
    #expect(FileManager.default.isExecutableFile(atPath: claim.path))
    #expect(try String(contentsOf: claim, encoding: .utf8).contains("release-claim"))
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_missingCodesignRefusesADownload() throws {
    let run = try runSignedDownloadInstall(previousInstall: true, withSignatureShims: false)
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1)
    #expect(run.stderr.contains(
        "codesign is not available, so a Developer ID signature cannot be checked"))
    #expect(run.stderr.contains("◐ release files are not code-signed") == false)
    #expect(run.toolLog.contains("codesign") == false)
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_identifierPhraseTakesUnsignedPathWhileTeamUnpinned() throws {
    // No pin: a Developer ID file the release cannot attribute is unsigned
    // for trust purposes, so the "not signed at all" phrase in Identifier=
    // warns and installs with the rest of the set instead of refusing.
    let run = try runSignedDownloadInstall(environment: ["RV_TEST_CODESIGN": "phrase"])
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 0, "\(run.stderr)")
    #expect(run.stderr.contains("◐ release files are not code-signed"))
    #expect(run.toolLog.contains("codesign -dvv "))
    #expect(FileManager.default.isExecutableFile(atPath: run.destBin.appendingPathComponent("rv").path))
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_identifierNewlineUnderDashDoesNotPass() throws {
    let shell = (try? FileManager.default.destinationOfSymbolicLink(atPath: "/bin/sh")) ?? ""
    #expect(shell.contains("dash"))
    let run = try runSignedDownloadInstall(
        environment: ["RV_TEST_CODESIGN": "identifier-newline", "RV_INSTALL_TEAM_ID": "TEAMRV1234"],
        previousInstall: true
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1)
    #expect(run.stderr.contains("is not signed by team TEAMRV1234"))
    #expect(run.stderr.contains("◐ release files are not code-signed") == false)
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_pinnedTeamTextWithoutTheTeamsCertificateRefuses() throws {
    // -dvv prints TeamIdentifier=TEAMRV1234, but the certificate is another
    // team's: the code requirement, not the text, decides the team.
    let run = try runSignedDownloadInstall(
        environment: ["RV_TEST_CODESIGN": "team-text-only", "RV_INSTALL_TEAM_ID": "TEAMRV1234"],
        previousInstall: true
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1)
    #expect(run.stderr.contains("is not signed by team TEAMRV1234"))
    #expect(run.toolLog.contains("codesign --verify --strict -R =\(developerIDRequirementPrefix)"))
    #expect(run.stderr.contains("◐ release files are not code-signed") == false)
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_tmpdirNewlineDoesNotForgeTheTeamOrSourceLine() throws {
    let parent = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-nl-\(UUID().uuidString)", isDirectory: true)
    let nasty = parent.appendingPathComponent(
        "evil\nTeamIdentifier=TEAMRV1234\nsource=Notarized Developer ID", isDirectory: true)
    try FileManager.default.createDirectory(at: nasty, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: parent) }
    let run = try runSignedDownloadInstall(
        environment: [
            "RV_INSTALL_TEAM_ID": "TEAMRV1234",
            "TMPDIR": nasty.path,
        ],
        previousInstall: true
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1)
    #expect(run.stderr.contains("is not a single path, so its signature cannot be checked"))
    #expect(run.stderr.contains("TeamIdentifier=") == false)
    #expect(run.stderr.contains("source=Notarized Developer ID") == false)
    #expect(run.stderr.contains("◐ release files are not code-signed") == false)
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_adHocDylibDoesNotSkipSpctl() throws {
    let run = try runSignedDownloadInstall(
        environment: [
            "RV_TEST_CODESIGN": "adhoc-forged",
            "RV_TEST_SPCTL": "accept",
            "RV_INSTALL_TEAM_ID": "TEAMRV1234",
        ],
        previousInstall: true
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1)
    #expect(run.stderr.contains("libswiftCompatibilitySpan.dylib is not signed by team TEAMRV1234"))
    #expect(run.toolLog.contains("spctl "))
    #expect(run.toolLog.contains("libswiftCompatibilitySpan.dylib"))
    #expect(run.stderr.contains("◐ release files are not code-signed") == false)
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_identifierContainingThePinnedTeamDoesNotPass() throws {
    let run = try runSignedDownloadInstall(
        environment: ["RV_TEST_CODESIGN": "identifier-team", "RV_INSTALL_TEAM_ID": "TEAMRV1234"],
        previousInstall: true
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1)
    #expect(run.stderr.contains("is not signed by team TEAMRV1234"))
    #expect(run.stderr.contains("◐ release files are not code-signed") == false)
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_notarizationPhraseInThePathDoesNotPass() throws {
    let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("source=Notarized Developer ID-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let run = try runSignedDownloadInstall(
        environment: [
            "RV_INSTALL_TEAM_ID": "TEAMRV1234",
            "RV_TEST_SPCTL": "reject",
            "TMPDIR": tmp.path,
        ],
        previousInstall: true
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1)
    #expect(run.stderr.contains("Gatekeeper does not accept"))
    #expect(run.stderr.contains("◐ release files are not code-signed") == false)
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_environmentTeamIDCannotRepinTrust() throws {
    // The pin baked into the script (TEAMRV1234, what the shims sign with)
    // must win over a different RV_INSTALL_TEAM_ID in the environment.
    let run = try runSignedDownloadInstall(
        environment: [
            "RV_INSTALL_TEAM_ID": "TEAMRV1234",
            "RV_TEST_CHILD_TEAM_ID": "OTHERTEAM9",
        ]
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 0, "\(run.stderr)")
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_rejectedVerdictWithNotarizedSourceRefuses() throws {
    // spctl prints "source=Notarized Developer ID" for a rejected binary too
    // (e.g. revoked certificate); only an accepted verdict may install.
    let run = try runSignedDownloadInstall(
        environment: [
            "RV_INSTALL_TEAM_ID": "TEAMRV1234",
            "RV_TEST_SPCTL": "rejected-notarized",
        ],
        previousInstall: true
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1, "\(run.stderr)")
    #expect(run.stderr.contains("Gatekeeper does not accept"))
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_pathCodesignCannotSkipTheTeamCheck() throws {
    let run = try runSignedDownloadInstall(
        environment: ["RV_TEST_CODESIGN": "unsigned"],
        previousInstall: true,
        mountSystemCodesign: false
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1)
    #expect(run.stderr.contains(
        "codesign is not available, so a Developer ID signature cannot be checked"))
    #expect(run.stderr.contains("◐ release files are not code-signed") == false)
    #expect(run.toolLog.contains("codesign") == false)
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_unsignedReleaseWarnsWhileSignedReleasesIsOff() throws {
    let run = try runSignedDownloadInstall(environment: ["RV_TEST_CODESIGN": "unsigned"])
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 0, "\(run.stderr)")
    #expect(run.stderr.contains("◐ release files are not code-signed"))
    #expect(run.toolLog.contains("spctl") == false)
    #expect(FileManager.default.isExecutableFile(atPath: run.destBin.appendingPathComponent("rv").path))
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_tamperedSignatureRefusesAndKeepsPreviousInstall() throws {
    let run = try runSignedDownloadInstall(
        environment: [
            "RV_TEST_CODESIGN_TAMPERED": "rvd", "RV_INSTALL_ALLOW_UNSIGNED": "1", "RV_INSTALL_TEAM_ID": "TEAMRV1234",
        ],
        previousInstall: true
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1)
    #expect(run.stderr.contains("rvd has an invalid code signature"))
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_adHocWarnsWhileSignedReleasesIsOff() throws {
    // Ad-hoc is self-asserted: refusing it while warning on truly-unsigned
    // files would only push an attacker to strip the signature. Both take
    // the unsigned path, governed by the signed_releases switch.
    let run = try runSignedDownloadInstall(environment: ["RV_TEST_CODESIGN": "adhoc"])
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 0, "\(run.stderr)")
    #expect(run.stderr.contains("◐ release files are not code-signed"))
    #expect(run.toolLog.contains("spctl") == false)
    #expect(FileManager.default.isExecutableFile(atPath: run.destBin.appendingPathComponent("rv").path))
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_unpinnedTeamWarnsWhileSignedReleasesIsOff() throws {
    // No pin yet (today: the Swift toolchain dylib still carries its own
    // team's signature): Developer ID files warn and install. Refusing
    // them while warning on unsigned files bricked the unsigned-era
    // installer with no security gain.
    let run = try runSignedDownloadInstall()
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 0, "\(run.stderr)")
    #expect(run.stderr.contains("◐ release files are not code-signed"))
    #expect(FileManager.default.isExecutableFile(atPath: run.destBin.appendingPathComponent("rv").path))
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_adHocTrioWithSignedDylibWarnsWhileUnpinned() throws {
    // Unsigned-era release shape (v0.2.0): ad-hoc binaries beside a
    // third-party-signed toolchain dylib. With no team pinned the whole set
    // takes the unsigned path: one warning, no mix refusal.
    let run = try runSignedDownloadInstall(environment: ["RV_TEST_CODESIGN": "adhoc-plus-unpinned-dylib"])
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 0, "\(run.stderr)")
    #expect(run.stderr.contains("◐ release files are not code-signed"))
    #expect(run.stderr.contains("some release files are signed and some are not") == false)
    #expect(FileManager.default.isExecutableFile(atPath: run.destBin.appendingPathComponent("rv").path))
    #expect(FileManager.default.isExecutableFile(atPath: run.destBin.appendingPathComponent("libswiftCompatibilitySpan.dylib").path))
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_foreignTeamRefuses() throws {
    let pinned = try runSignedDownloadInstall(environment: ["RV_INSTALL_TEAM_ID": "TEAMRV1234"])
    defer { removeTemporaryRoot(of: pinned) }
    let foreign = try runSignedDownloadInstall(environment: ["RV_INSTALL_TEAM_ID": "OTHERTEAM9"], previousInstall: true)
    defer { removeTemporaryRoot(of: foreign) }

    #expect(pinned.status == 0, "\(pinned.stderr)")
    #expect(foreign.status == 1)
    #expect(foreign.stderr.contains("is not signed by team OTHERTEAM9"))
    try expectPreviousInstallKept(foreign)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_certificateLabelAcceptedDoesNotReplaceTheVerdict() throws {
    let run = try runSignedDownloadInstall(
        environment: [
            "RV_TEST_SPCTL": "label-accepted",
            "RV_INSTALL_TEAM_ID": "TEAMRV1234",
        ],
        previousInstall: true
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1)
    #expect(run.stderr.contains("Gatekeeper does not accept rv as notarized"))
    #expect(run.stderr.contains("◐ release files are not code-signed") == false)
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_oneLineOriginStillRefuses() throws {
    let run = try runSignedDownloadInstall(
        environment: [
            "RV_TEST_SPCTL": "origin-only",
            "RV_INSTALL_TEAM_ID": "TEAMRV1234",
        ],
        previousInstall: true
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1)
    #expect(run.stderr.contains("Gatekeeper does not accept rv as notarized"))
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_parentheticalRejectionDoesNotArm() throws {
    let run = try runSignedDownloadInstall(
        environment: [
            "RV_TEST_SPCTL": "parenthetical",
            "RV_INSTALL_TEAM_ID": "TEAMRV1234",
        ],
        previousInstall: true
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1)
    #expect(run.stderr.contains("Gatekeeper does not accept rv as notarized"))
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_certificateContinuationDoesNotRearmTheVerdict() throws {
    let slash = try runSignedDownloadInstall(
        environment: [
            "RV_TEST_SPCTL": "slash-accepted",
            "RV_INSTALL_TEAM_ID": "TEAMRV1234",
        ],
        previousInstall: true
    )
    defer { removeTemporaryRoot(of: slash) }
    #expect(slash.status == 1)
    #expect(slash.stderr.contains("Gatekeeper does not accept rv as notarized"))
    #expect(slash.stderr.contains("◐ release files are not code-signed") == false)
    try expectPreviousInstallKept(slash)

    let west = try runSignedDownloadInstall(
        environment: [
            "RV_TEST_SPCTL": "slash-west",
            "RV_INSTALL_TEAM_ID": "TEAMRV1234",
        ],
        previousInstall: true
    )
    defer { removeTemporaryRoot(of: west) }
    #expect(west.status == 1)
    #expect(west.stderr.contains("Gatekeeper does not accept rv as notarized"))
    #expect(west.stderr.contains("◐ release files are not code-signed") == false)
    try expectPreviousInstallKept(west)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_identifierNewlineDoesNotInventAnAuthority() throws {
    let run = try runSignedDownloadInstall(
        environment: [
            "RV_TEST_CODESIGN": "identifier-authority",
            "RV_TEST_SPCTL": "reject-dylib",
            "RV_INSTALL_TEAM_ID": "TEAMRV1234",
        ],
        previousInstall: true
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1)
    #expect(run.stderr.contains("Gatekeeper does not accept libswiftCompatibilitySpan.dylib as notarized"))
    #expect(run.toolLog.contains("spctl "))
    #expect(run.toolLog.contains("libswiftCompatibilitySpan.dylib"))
    #expect(run.stderr.contains("not signed with a Developer ID Application certificate") == false)
    #expect(run.stderr.contains("◐ release files are not code-signed") == false)
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_formatInsideIdentifierStillRunsSpctl() throws {
    let run = try runSignedDownloadInstall(
        environment: [
            "RV_TEST_CODESIGN": "format-inside-identifier",
            "RV_TEST_SPCTL": "reject-dylib",
            "RV_INSTALL_TEAM_ID": "TEAMRV1234",
        ],
        previousInstall: true
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1)
    #expect(run.stderr.contains("Gatekeeper does not accept libswiftCompatibilitySpan.dylib as notarized"))
    #expect(run.toolLog.contains("spctl "))
    #expect(run.toolLog.contains("libswiftCompatibilitySpan.dylib"))
    #expect(run.stderr.contains("not signed with a Developer ID Application certificate") == false)
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare"), arguments: [
    "Format=Mach-O thin (arm64)",
    "Format=Mach-O",
    "Format=bundle with Mach-O thin (arm64)",
    "Format=app bundle with Mach-O thin (arm64)",
    "Format=bundle with ",
    "Format=app bundle ",
])
func installSh_plantedFormatInsideIdentifierStillRunsSpctl(_ planted: String) throws {
    let run = try runSignedDownloadInstall(
        environment: [
            "RV_TEST_CODESIGN": "planted-format",
            "RV_TEST_PLANTED_FORMAT": planted,
            "RV_TEST_SPCTL": "reject-dylib",
            "RV_INSTALL_TEAM_ID": "TEAMRV1234",
        ],
        previousInstall: true
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1, "\(planted): \(run.stderr)")
    #expect(run.stderr.contains("Gatekeeper does not accept libswiftCompatibilitySpan.dylib as notarized"))
    #expect(run.toolLog.contains("spctl "))
    #expect(run.toolLog.contains("libswiftCompatibilitySpan.dylib"))
    #expect(run.stderr.contains("not signed with a Developer ID Application certificate") == false)
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare"), arguments: [
    "Format=Mach-O thin (arm64)|Format=generic",
    "Format=Mach-O thin (arm64)|Format=disk image",
    "Format=Mach-O|Format=generic",
    "Format=bundle with Mach-O thin (arm64)|Format=generic",
    "Format=app bundle with Mach-O thin (arm64)|Format=disk image",
    "Format=bundle with |Format=generic",
])
func installSh_genericOrDiskImageFormatDoesNotEndTheIdentifierEarly(_ spec: String) throws {
    let parts = spec.split(separator: "|", maxSplits: 1).map(String.init)
    let planted = parts[0]
    let real = parts[1]
    let run = try runSignedDownloadInstall(
        environment: [
            "RV_TEST_CODESIGN": "planted-format",
            "RV_TEST_PLANTED_FORMAT": planted,
            "RV_TEST_REAL_FORMAT": real,
            "RV_TEST_SPCTL": "reject-dylib",
            "RV_INSTALL_TEAM_ID": "TEAMRV1234",
        ],
        previousInstall: true
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1, "\(planted) before \(real): \(run.stderr)")
    #expect(run.stderr.contains("Gatekeeper does not accept libswiftCompatibilitySpan.dylib as notarized"))
    #expect(run.toolLog.split(separator: "\n").contains { $0.hasPrefix("spctl ") && $0.contains("libswiftCompatibilitySpan.dylib") })
    #expect(run.stderr.contains("not signed with a Developer ID Application certificate") == false)
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_authorityContinuationStillRunsSpctl() throws {
    let run = try runSignedDownloadInstall(
        environment: [
            "RV_TEST_CODESIGN": "authority-continuation",
            "RV_TEST_SPCTL": "reject-dylib",
            "RV_INSTALL_TEAM_ID": "TEAMRV1234",
        ],
        previousInstall: true
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1)
    #expect(run.stderr.contains("Gatekeeper does not accept libswiftCompatibilitySpan.dylib as notarized"))
    #expect(run.toolLog.contains("spctl "))
    #expect(run.toolLog.contains("libswiftCompatibilitySpan.dylib"))
    #expect(run.stderr.contains("not signed with a Developer ID Application certificate") == false)
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_dylibLeafNameDoesNotSkipSpctl() throws {
    let run = try runSignedDownloadInstall(
        environment: [
            "RV_TEST_CODESIGN": "leaf-name",
            "RV_TEST_SPCTL": "reject-dylib",
            "RV_INSTALL_TEAM_ID": "TEAMRV1234",
        ],
        previousInstall: true
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1)
    #expect(run.stderr.contains("Gatekeeper does not accept libswiftCompatibilitySpan.dylib as notarized"))
    #expect(run.toolLog.contains("spctl "))
    #expect(run.toolLog.contains("libswiftCompatibilitySpan.dylib"))
    #expect(run.stderr.contains("not signed with a Developer ID Application certificate") == false)
    #expect(run.stderr.contains("◐ release files are not code-signed") == false)
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_unnotarizedReleaseRefuses() throws {
    let run = try runSignedDownloadInstall(
        environment: ["RV_TEST_SPCTL": "reject", "RV_INSTALL_TEAM_ID": "TEAMRV1234"], previousInstall: true)
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1)
    #expect(run.stderr.contains("Gatekeeper does not accept rv as notarized"))
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_mixedSignedAndUnsignedRefuses() throws {
    let run = try runSignedDownloadInstall(
        environment: [
            "RV_TEST_CODESIGN_UNSIGNED": "rvd", "RV_INSTALL_ALLOW_UNSIGNED": "1", "RV_INSTALL_TEAM_ID": "TEAMRV1234",
        ],
        previousInstall: true
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1)
    #expect(run.stderr.contains("some release files are signed and some are not: rvd"))
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_signedReleasesSwitchRefusesUnsignedUnlessAllowed() throws {
    let text = try String(contentsOf: unpinnedInstallScriptURL, encoding: .utf8)
    #expect(text.contains("\nsigned_releases=0\n"))
    let flippedText = text.replacingOccurrences(of: "\nsigned_releases=0\n", with: "\nsigned_releases=1\n")
    try #require(flippedText != text)
    let flipped = FileManager.default.temporaryDirectory.appendingPathComponent("rv-install-flipped-\(UUID().uuidString).sh")
    try flippedText.write(to: flipped, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: flipped) }

    let refused = try runSignedDownloadInstall(
        environment: ["RV_TEST_CODESIGN": "unsigned"], script: flipped, previousInstall: true
    )
    defer { removeTemporaryRoot(of: refused) }
    let allowed = try runSignedDownloadInstall(
        environment: ["RV_TEST_CODESIGN": "unsigned", "RV_INSTALL_ALLOW_UNSIGNED": "1"], script: flipped
    )
    defer { removeTemporaryRoot(of: allowed) }

    #expect(refused.status == 1)
    #expect(refused.stderr.contains("refusing to install unsigned release files"))
    #expect(refused.stderr.contains("RV_INSTALL_ALLOW_UNSIGNED=1"))
    try expectPreviousInstallKept(refused)
    #expect(allowed.status == 0, "\(allowed.stderr)")
    #expect(allowed.stderr.contains("◐ release files are not code-signed"))
}

private func flippedSignedReleasesScript() throws -> URL {
    let text = try String(contentsOf: unpinnedInstallScriptURL, encoding: .utf8)
    try #require(text.contains("\nsigned_releases=0\n"))
    let flippedText = text.replacingOccurrences(of: "\nsigned_releases=0\n", with: "\nsigned_releases=1\n")
    try #require(flippedText != text)
    let flipped = FileManager.default.temporaryDirectory.appendingPathComponent("rv-install-flipped-\(UUID().uuidString).sh")
    try flippedText.write(to: flipped, atomically: true, encoding: .utf8)
    return flipped
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_adHocRefusesWhileSignedReleasesIsOn() throws {
    let flipped = try flippedSignedReleasesScript()
    defer { try? FileManager.default.removeItem(at: flipped) }
    let refused = try runSignedDownloadInstall(
        environment: ["RV_TEST_CODESIGN": "adhoc"], script: flipped, previousInstall: true
    )
    defer { removeTemporaryRoot(of: refused) }
    let allowed = try runSignedDownloadInstall(
        environment: ["RV_TEST_CODESIGN": "adhoc", "RV_INSTALL_ALLOW_UNSIGNED": "1"], script: flipped
    )
    defer { removeTemporaryRoot(of: allowed) }

    #expect(refused.status == 1)
    #expect(refused.stderr.contains("refusing to install unsigned release files"))
    try expectPreviousInstallKept(refused)
    #expect(allowed.status == 0, "\(allowed.stderr)")
    #expect(allowed.stderr.contains("◐ release files are not code-signed"))
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_unpinnedTeamRefusesWhileSignedReleasesIsOn() throws {
    let flipped = try flippedSignedReleasesScript()
    defer { try? FileManager.default.removeItem(at: flipped) }
    let run = try runSignedDownloadInstall(script: flipped, previousInstall: true)
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1)
    #expect(run.stderr.contains("refusing to install unsigned release files"))
    try expectPreviousInstallKept(run)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare")) func installSh_pinnedReleaseInstallsWhileSignedReleasesIsOn() throws {
    // The strict era must work when properly configured: flipped switch +
    // pinned team + valid signatures installs without warnings.
    let flipped = try flippedSignedReleasesScript()
    defer { try? FileManager.default.removeItem(at: flipped) }
    let run = try runSignedDownloadInstall(
        environment: ["RV_INSTALL_TEAM_ID": "TEAMRV1234"], script: flipped
    )
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 0, "\(run.stderr)")
    #expect(run.stderr.contains("warning") == false)
}

@Test func installSh_localStageIsNotSignatureChecked() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-local-unsigned-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let src = root.appendingPathComponent("src")
    try writeDummyTrio(in: src)
    let shim = root.appendingPathComponent("shim")
    try writeDarwinShims(in: shim)
    try writeSignatureShims(in: shim)
    let home = root.appendingPathComponent("home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [installScriptURL().path]
    process.environment = [
        "HOME": home.path,
        "RV_INSTALL_TRUST_MANIFEST": absentTrustManifest,
        "PATH": shim.path + ":/usr/bin:/bin",
        "RV_INSTALL_BIN": src.path,
        "RV_TEST_TOOL_LOG": root.appendingPathComponent("tools.log").path,
        "RV_TEST_CODESIGN_TAMPERED": "rvd",
    ]
    process.standardError = Pipe()
    process.standardOutput = Pipe()
    try process.run()
    process.waitUntilExit()

    #expect(process.terminationStatus == 0)
    #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("tools.log").path) == false)
}

// MARK: - Release checksums (SHA256SUMS) and single-tag resolution

private struct ChecksumRun {
    let status: Int32
    let stderr: String
    var stdout = ""
    let destBin: URL
    let curlLog: String
    let root: URL
}

/// Download install with a Linux-shaped (default) or Darwin-shaped fake
/// platform. `afterSums` runs on the asset directory after SHA256SUMS is
/// written (or skipped), so a test can tamper with an asset. Darwin runs
/// refuse before any signature tool is consulted, so no mounted codesign shim
/// is needed for the failure paths.
private func runChecksumInstall(
    darwin: Bool = false,
    writeSums: Bool = true,
    environment: [String: String] = [:],
    servedTag: String? = nil,
    script: URL? = nil,
    glibc: String? = "2.39",
    libraries: [String] = ["libcurl.so.4", "libsqlite3.so.0", "libc.so.6"],
    lddBanner: String = "ldd (GNU libc) 2.39",
    uid: Int = 0,
    extraShims: [String: String] = [:],
    previousRV: String = "#!/bin/sh\n# installed-v1\n",
    extraAssets: [String] = [],
    afterSums: (URL) throws -> Void = { _ in }
) throws -> ChecksumRun {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-sums-\(UUID().uuidString)", isDirectory: true)
    let home = root.appendingPathComponent("home", isDirectory: true)
    let destBin = home.appendingPathComponent(".local/bin", isDirectory: true)
    try FileManager.default.createDirectory(at: destBin, withIntermediateDirectories: true)
    for name in ["rv-cli", "rvd"] {
        try writeExecutable(destBin.appendingPathComponent(name), contents: "#!/bin/sh\n# installed-v1\n")
    }
    try writeExecutable(destBin.appendingPathComponent("rv"), contents: previousRV)
    let assets = root.appendingPathComponent("assets", isDirectory: true)
    let target = darwin ? "darwin-arm64" : "linux-x86_64"
    try writeExecutable(assets.appendingPathComponent("rv-\(target)"), contents: "#!/bin/sh\nexec \"$(dirname \"$0\")/rv-cli\" \"$@\"\n")
    try writeExecutable(assets.appendingPathComponent("rv-cli-\(target)"), contents: "#!/bin/sh\n# release-cli\nexit 0\n")
    try writeExecutable(assets.appendingPathComponent("rvd-\(target)"), contents: "#!/bin/sh\n# release-rvd\nexit 0\n")
    try writeExecutable(assets.appendingPathComponent("rv-workspace-host-\(target)"), contents: "#!/bin/sh\nexit 0\n")
    if darwin {
        try writeExecutable(assets.appendingPathComponent("libswiftCompatibilitySpan.dylib"), contents: "span\n")
    } else {
        try writeExecutable(assets.appendingPathComponent("rv-isolation-exec-\(target)"), contents: "#!/bin/sh\nexit 125\n")
        try writeSwiftLibsTarball(in: assets)
    }
    try writePackBundleTarball(in: assets, target: target, bundle: darwin ? "rv_RVPacks.bundle" : "rv_RVPacks.resources")
    for name in extraAssets { try writeExecutable(assets.appendingPathComponent(name), contents: "the \(name)\n") }
    if writeSums { try writeChecksums(in: assets) }
    try afterSums(assets)

    let shim = root.appendingPathComponent("shim", isDirectory: true)
    if darwin {
        try writeDarwinShims(in: shim)
    } else {
        try writeLinuxShims(in: shim, glibc: glibc, libraries: libraries, lddBanner: lddBanner, uid: uid)
    }
    try writeCurlShim(in: shim, assets: assets, latestTag: "v1.2.3", servedTag: servedTag)
    for (name, contents) in extraShims {
        try writeExecutable(shim.appendingPathComponent(name), contents: contents)
    }

    var env = [
        "HOME": home.path,
        "RV_INSTALL_TRUST_MANIFEST": absentTrustManifest,
        "PATH": shim.path + ":/usr/bin:/bin",
        "TAR_OPTIONS": "--no-same-owner",
        "RV_INSTALL_NO_MODELS": "1",
    ]
    env.merge(environment) { $1 }
    let (status, err, out) = try runInstallScript(script: script ?? unpinnedInstallScriptURL, environment: env)
    return ChecksumRun(
        status: status, stderr: err, stdout: out, destBin: destBin,
        curlLog: (try? String(contentsOf: shim.appendingPathComponent("curl.log"), encoding: .utf8)) ?? "",
        root: root)
}

private func expectOldInstallIntact(_ run: ChecksumRun) throws {
    for name in ["rv", "rv-cli", "rvd"] {
        let body = try String(contentsOf: run.destBin.appendingPathComponent(name), encoding: .utf8)
        #expect(body.contains("installed-v1"), "\(name) was replaced")
    }
    #expect(FileManager.default.fileExists(atPath: run.destBin.appendingPathComponent("rv-workspace-host").path) == false)
}

private func corrupt(_ assets: URL, _ name: String) throws {
    try "#!/bin/sh\n# tampered\nexit 0\n".write(to: assets.appendingPathComponent(name), atomically: true, encoding: .utf8)
}

@Test func installSh_linuxHappyPathVerifiesChecksums() throws {
    let run = try runChecksumInstall()
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status == 0, "\(run.stderr)")
    #expect(run.curlLog.contains("SHA256SUMS"))
    #expect(run.stderr.contains("checksum") == false)
}

private let linuxBoxAssets = ["rv-microvm-linux-x86_64", "rv-guest-init-linux-x86_64.cpio"]

/// The two files a Linux box's VM starts from, as they were released.
private func expectLinuxBoxFiles(in bin: URL) throws {
    let helper = bin.appendingPathComponent("rv-microvm")
    #expect(FileManager.default.isExecutableFile(atPath: helper.path))
    #expect(try String(contentsOf: helper, encoding: .utf8) == "the rv-microvm-linux-x86_64\n")
    let start = bin.appendingPathComponent("rv-guest-init.cpio")
    #expect(try String(contentsOf: start, encoding: .utf8) == "the rv-guest-init-linux-x86_64.cpio\n")
    let mode = try FileManager.default.attributesOfItem(atPath: start.path)[.posixPermissions] as? NSNumber
    #expect(mode?.intValue == 0o644)
    let names = try FileManager.default.contentsOfDirectory(atPath: bin.path)
    #expect(names.contains { $0.hasSuffix(".installing") } == false, "\(names)")
}

@Test func installSh_linuxPlacesTheTwoFilesABoxStartsFrom() throws {
    let run = try runChecksumInstall(extraAssets: linuxBoxAssets)
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status == 0, "\(run.stderr)")
    try expectLinuxBoxFiles(in: run.destBin)
}

/// Older releases have neither, and half a pair starts no box.
@Test(arguments: [[], [linuxBoxAssets[0]], [linuxBoxAssets[1]]])
func installSh_linuxTakesBothBoxFilesOrNeither(_ released: [String]) throws {
    let run = try runChecksumInstall(extraAssets: released)
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status == 0, "\(run.stderr)")
    for name in ["rv-microvm", "rv-guest-init.cpio"] {
        #expect(FileManager.default.fileExists(atPath: run.destBin.appendingPathComponent(name).path) == false, "\(name)")
    }
}

@Test(arguments: linuxBoxAssets)
func installSh_linuxABoxFileThatIsNotTheReleasedOneStopsTheInstall(_ name: String) throws {
    let run = try runChecksumInstall(extraAssets: linuxBoxAssets, afterSums: { try corrupt($0, name) })
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status != 0)
    #expect(run.stderr.contains("checksum mismatch"), "\(run.stderr)")
    try expectOldInstallIntact(run)
}

/// The release has them and the network did not say how big they are: they
/// are not quietly left out.
@Test func installSh_linuxFetchesBoxFilesOfUnknownSize() throws {
    let run = try runChecksumInstall(
        extraShims: ["awk": """
            #!/bin/sh
            case "$*" in *content-length*) exit 0 ;; esac
            exec /usr/bin/awk "$@"

            """],
        extraAssets: linuxBoxAssets)
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status == 0, "\(run.stderr)")
    try expectLinuxBoxFiles(in: run.destBin)
}

@Test func installSh_checksumsVerifyUnderATmpdirWithNewlineAndBackslash() throws {
    // sha256sum / shasum prefix the digest with `\` when the path holds a
    // newline or backslash; hashing via stdin keeps the digest bare.
    let parent = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-sums-nl-\(UUID().uuidString)", isDirectory: true)
    let nasty = parent.appendingPathComponent("odd\nname\\x", isDirectory: true)
    try FileManager.default.createDirectory(at: nasty, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: parent) }
    let run = try runChecksumInstall(environment: ["TMPDIR": nasty.path])
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status == 0, "\(run.stderr)")
    #expect(run.stderr.contains("checksum mismatch") == false, "\(run.stderr)")
}

@Test func installSh_darwinShapedChecksumMismatchAborts() throws {
    let run = try runChecksumInstall(darwin: true) { assets in
        try corrupt(assets, "rvd-darwin-arm64")
    }
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status != 0)
    #expect(run.stderr.contains("checksum mismatch for rvd-darwin-arm64"), "\(run.stderr)")
    try expectOldInstallIntact(run)
}

@Test func installSh_linuxBinaryChecksumMismatchAborts() throws {
    let run = try runChecksumInstall { assets in try corrupt(assets, "rv-cli-linux-x86_64") }
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status != 0)
    #expect(run.stderr.contains("checksum mismatch for rv-cli-linux-x86_64"), "\(run.stderr)")
    try expectOldInstallIntact(run)
}

@Test func installSh_swiftLibsChecksumMismatchAborts() throws {
    let run = try runChecksumInstall { assets in try corrupt(assets, "rv-swiftlibs-linux-x86_64.tar.gz") }
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status != 0)
    #expect(run.stderr.contains("checksum mismatch for rv-swiftlibs-linux-x86_64.tar.gz"), "\(run.stderr)")
    try expectOldInstallIntact(run)
}

@Test func installSh_packTarballChecksumMismatchAborts() throws {
    let run = try runChecksumInstall { assets in try corrupt(assets, "rv_RVPacks-linux-x86_64.tar.gz") }
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status != 0)
    #expect(run.stderr.contains("checksum mismatch for rv_RVPacks-linux-x86_64.tar.gz"), "\(run.stderr)")
    try expectOldInstallIntact(run)
}

@Test func installSh_missingSHA256SUMSAborts() throws {
    let run = try runChecksumInstall(writeSums: false)
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status != 0)
    #expect(run.stderr.contains("SHA256SUMS"), "\(run.stderr)")
    try expectOldInstallIntact(run)
}

@Test func installSh_missingChecksumEntryAborts() throws {
    let run = try runChecksumInstall(writeSums: false) { assets in
        try writeChecksums(in: assets, omitting: ["rvd-linux-x86_64"])
    }
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status != 0)
    #expect(run.stderr.contains("SHA256SUMS has no entry for rvd-linux-x86_64"), "\(run.stderr)")
    try expectOldInstallIntact(run)
}

@Test func installSh_missingPackChecksumEntryAborts() throws {
    let run = try runChecksumInstall(writeSums: false) { assets in
        try writeChecksums(in: assets, omitting: ["rv_RVPacks-linux-x86_64.tar.gz"])
    }
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status != 0)
    #expect(run.stderr.contains("SHA256SUMS has no entry for rv_RVPacks-linux-x86_64.tar.gz"), "\(run.stderr)")
    try expectOldInstallIntact(run)
}

/// The rules are part of the guard: a download of them that breaks off stops
/// the install like any other, instead of leaving rv without rules.
@Test func installSh_brokenPackDownloadStopsTheInstall() throws {
    let run = try runChecksumInstall(environment: ["RV_TEST_CURL_FAIL": "0:rv_RVPacks-*"])
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status != 0)
    #expect(run.stderr.contains("✕ Download stopped"), "\(run.stderr)")
    #expect(run.stderr.contains("failed to download rv_RVPacks-linux-x86_64.tar.gz"), "\(run.stderr)")
    try expectOldInstallIntact(run)
}

/// A size probe can fail on its own. A file SHA256SUMS lists is in the
/// release, so it is downloaded anyway instead of being left out silently.
@Test func installSh_failedSizeProbesStillInstallEveryListedHelper() throws {
    let helpers = ["rv-hook-local", "rv-mcp-custodian"]
    let run = try runChecksumInstall(writeSums: false, environment: ["RV_TEST_CURL_FAIL": "1:*"]) { assets in
        for helper in helpers {
            try writeExecutable(
                assets.appendingPathComponent("\(helper)-linux-x86_64"), contents: "#!/bin/sh\n# release-\(helper)\n")
        }
        try writeChecksums(in: assets)
    }
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status == 0, "\(run.stderr)")
    for helper in helpers {
        let body = (try? String(contentsOf: run.destBin.appendingPathComponent(helper), encoding: .utf8)) ?? ""
        #expect(body.contains("release-\(helper)"), "\(helper) was left out")
    }
    #expect(isDirectory(run.destBin.appendingPathComponent("rv_RVPacks.resources")))
}

/// Background jobs of a script ignore Ctrl-C, so an installer that is
/// stopped has to stop its own download.
@Test func installSh_stoppedInstallerStopsItsDownload() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-stop-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let home = root.appendingPathComponent("home", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let assets = root.appendingPathComponent("assets", isDirectory: true)
    try writeExecutable(assets.appendingPathComponent("rv-linux-x86_64"), contents: "#!/bin/sh\nexit 0\n")
    try writeChecksums(in: assets)
    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try writeLinuxShims(in: shim)
    try writeCurlShim(in: shim, assets: assets)

    let process = Process()
    // Foundation starts children with some signals blocked; a terminal does not.
    process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
    process.arguments = [
        "-e", "use POSIX; sigprocmask(SIG_SETMASK, POSIX::SigSet->new); exec @ARGV or exit 127;",
        "/bin/sh", unpinnedInstallScriptURL.path,
    ]
    process.environment = [
        "HOME": home.path,
        "PATH": shim.path + ":/usr/bin:/bin",
        "RV_TEST_CURL_HANG": "0:rv-linux-x86_64",
    ]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    let pidFile = shim.appendingPathComponent("curl.pid")
    var download: pid_t?
    for _ in 0..<300 where download == nil {
        Thread.sleep(forTimeInterval: 0.05)
        let text = (try? String(contentsOf: pidFile, encoding: .utf8)) ?? ""
        download = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    kill(process.processIdentifier, SIGINT)
    // Before waitUntilExit, which on Linux also waits for what the child left running.
    var alive = download != nil
    for _ in 0..<100 where alive {
        alive = download.map { kill($0, 0) == 0 } ?? false
        if alive { Thread.sleep(forTimeInterval: 0.05) }
    }
    #expect(alive == false, "the download outlived the installer")
    if alive, let download { kill(download, SIGKILL) }
    process.waitUntilExit()
    #expect(process.terminationStatus == 130)
    #expect(download != nil, "the download never started")
}

@Test func installSh_everyAssetComesFromTheSameResolvedTag() throws {
    let run = try runChecksumInstall(servedTag: "v1.2.3")
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status == 0, "\(run.stderr)")
    let downloads = run.curlLog.split(separator: "\n").map(String.init)
        .filter { !$0.hasSuffix("/releases/latest") }
    #expect(downloads.isEmpty == false)
    let base = "https://github.com/christopherkarani/rv/releases/download/v1.2.3/"
    for url in downloads {
        #expect(url.hasPrefix(base), "\(url) is not from v1.2.3")
    }
    #expect(downloads.contains(base + "SHA256SUMS"))
    #expect(run.curlLog.components(separatedBy: "/releases/latest").count - 1 == 1, "latest must resolve once")
    #expect(run.curlLog.contains("/latest/download") == false)
}

@Test func installSh_versionEnvPinsTheTagWithoutResolvingLatest() throws {
    let run = try runChecksumInstall(environment: ["RV_INSTALL_VERSION": "v0.2.1"], servedTag: "v0.2.1")
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status == 0, "\(run.stderr)")
    #expect(run.curlLog.contains("/releases/latest") == false)
    #expect(run.curlLog.contains("/download/v0.2.1/SHA256SUMS"))
}

@Test func installSh_rejectsMalformedVersionPin() throws {
    let run = try runChecksumInstall(environment: ["RV_INSTALL_VERSION": "v1/../x"])
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status != 0)
    #expect(run.stderr.contains("could not resolve a release tag"), "\(run.stderr)")
    try expectOldInstallIntact(run)
}

/// Running the installer again with the version already installed is a
/// repair: nothing is downloaded or swapped, and setup checks rv instead.
@Test func installSh_sameVersionSkipsTheDownloadAndRunsSetupAsARepair() throws {
    let previous = """
        #!/bin/sh
        # installed-v1
        if [ "$1" = --version ]; then echo 1.2.3; exit 0; fi
        printf 'from=%s argv=%s\\n' "${RV_FROM_INSTALL-}" "$*" > "$HOME/.rv-setup-marker"
        exit 0
        """
    let run = try runChecksumInstall(previousRV: previous)
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status == 0, "\(run.stderr)")
    #expect(run.stdout.hasPrefix("rv 1.2.3 is already installed · checking it instead\n"), "\(run.stdout)")
    #expect(run.stdout.contains("Download") == false, "\(run.stdout)")
    // Only the tag lookup: no SHA256SUMS, no asset.
    #expect(run.curlLog.contains("/download/") == false, "\(run.curlLog)")
    try expectOldInstallIntact(run)
    let marker = try String(
        contentsOf: run.root.appendingPathComponent("home/.rv-setup-marker"), encoding: .utf8)
    #expect(marker == "from=repair argv=setup\n")
}

/// Asking for the judge's weights works on a version already installed too.
/// The fixture has none to serve, so this run says it couldn't get them.
@Test func installSh_aRepairFetchesTheJudgeWeightsWhenAsked() throws {
    let previous = """
        #!/bin/sh
        # installed-v1
        if [ "$1" = --version ]; then echo 1.2.3; exit 0; fi
        printf 'from=%s\\n' "${RV_FROM_INSTALL-}" > "$HOME/.rv-setup-marker"
        exit 0
        """
    for asked in [true, false] {
        let run = try runChecksumInstall(
            darwin: true, environment: ["RV_INSTALL_NO_MODELS": "", "RV_INSTALL_MODELS": asked ? "1" : ""],
            previousRV: previous)
        defer { try? FileManager.default.removeItem(at: run.root) }
        #expect(run.status == 0, "\(run.stderr)")
        #expect(run.curlLog.contains("https://huggingface.co/") == asked, "\(run.curlLog)")
        #expect(run.stdout.contains("◐ Couldn't get the judge's weights") == asked, "\(run.stdout)")
        let marker = try String(
            contentsOf: run.root.appendingPathComponent("home/.rv-setup-marker"), encoding: .utf8)
        #expect(marker == "from=repair\n")
    }
}

/// What rv 9.9.9 looks like when its first install's box parts never landed.
private let installedWithoutBoxParts = """
    #!/bin/sh
    # installed-v1
    if [ "$1" = --version ]; then echo 9.9.9; exit 0; fi
    printf 'from=%s argv=%s\\n' "${RV_FROM_INSTALL-}" "$*" > "$HOME/.rv-setup-marker"
    exit 0
    """

/// "Get them: curl ... | sh" is what a first run says when its box parts
/// didn't land, so the same version again must fetch what is missing.
@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare"))
func installSh_aRepairFetchesTheBoxPartsThatNeverLanded() throws {
    let run = try runSignedDownloadInstall(
        environment: ["RV_INSTALL_TEAM_ID": "TEAMRV1234"], previousInstall: true, previousRV: installedWithoutBoxParts)
    defer { removeTemporaryRoot(of: run) }
    #expect(run.status == 0, "\(run.stderr)")
    #expect(run.stdout.contains("✓ Got the box parts"), "\(run.stdout)\(run.stderr)")
    let claim = run.destBin.appendingPathComponent("rv-pty-claim")
    #expect(FileManager.default.isExecutableFile(atPath: claim.path), "\(run.stdout)\(run.stderr)")
    #expect(run.toolLog.contains("/rv-pty-claim"))
    // The guard itself is still not downloaded again.
    let cli = try String(contentsOf: run.destBin.appendingPathComponent("rv-cli"), encoding: .utf8)
    #expect(cli.contains("installed-v1"))
    let marker = try String(contentsOf: run.home.appendingPathComponent(".rv-setup-marker"), encoding: .utf8)
    #expect(marker == "from=repair argv=setup\n")
}

/// Parts that can't be checked don't land, and the repair goes on. With no
/// shims Linux has no codesign and a Mac's own finds the fixtures unsigned,
/// which only a script that takes signed releases alone refuses.
@Test func installSh_aRepairWhoseBoxPartsCannotBeCheckedStillRepairs() throws {
    let script = try flippedSignedReleasesScript()
    defer { try? FileManager.default.removeItem(at: script) }
    let run = try runSignedDownloadInstall(
        script: script, previousInstall: true, previousRV: installedWithoutBoxParts, withSignatureShims: false)
    defer { removeTemporaryRoot(of: run) }
    #expect(run.status == 0, "\(run.stderr)")
    #expect(run.stdout.contains("◐ Couldn't get the box parts"), "\(run.stdout)")
    #expect(run.stderr.contains("> Get them: curl -fsSL rykanv.com/install | sh"), "\(run.stderr)")
    #expect(FileManager.default.fileExists(atPath: run.destBin.appendingPathComponent("rv-pty-claim").path) == false)
    #expect(FileManager.default.fileExists(atPath: run.home.appendingPathComponent(".rv-setup-marker").path))
}

/// Another version installed: an upgrade, so the header names both.
@Test func installSh_olderInstalledVersionIsAnUpgrade() throws {
    let previous = "#!/bin/sh\n# installed-v1\nif [ \"$1\" = --version ]; then echo 1.2.2; fi\nexit 0\n"
    let run = try runChecksumInstall(previousRV: previous)
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status == 0, "\(run.stderr)")
    #expect(run.stdout.hasPrefix("rv 1.2.2 → 1.2.3 · Linux · x86_64\n"), "\(run.stdout)")
    #expect(run.stdout.contains("\n✓ Downloaded rv 1.2.3 "), "\(run.stdout)")
    #expect(run.stdout.contains("\n✓ Matched the release checksums ["), "\(run.stdout)")
    #expect(run.stdout.contains("\n✓ Swapped in 1.2.3, kept 1.2.2 aside ["), "\(run.stdout)")
    #expect(run.stdout.contains("notarized") == false)
}

@Test func installSh_skipChecksumsInstallsAndWarnsLoudly() throws {
    let run = try runChecksumInstall(writeSums: false, environment: ["RV_INSTALL_SKIP_CHECKSUMS": "1"])
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status == 0, "\(run.stderr)")
    #expect(run.stderr.contains("RV_INSTALL_SKIP_CHECKSUMS=1"))
    #expect(run.stderr.contains("NOT verified"))
    #expect(run.curlLog.contains("SHA256SUMS") == false)
}

// MARK: - Linux platform floor (glibc, musl, system libraries)

@Test func installSh_linuxRefusesMuslBeforeDownloading() throws {
    let run = try runChecksumInstall(glibc: nil, lddBanner: "musl libc (x86_64)")
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status != 0)
    #expect(run.stderr.contains("musl libc"), "\(run.stderr)")
    #expect(run.stderr.contains("musl is not supported"), "\(run.stderr)")
    #expect(run.curlLog.isEmpty, "nothing may download on a musl host: \(run.curlLog)")
    try expectOldInstallIntact(run)
}

@Test func installSh_linuxRefusesMuslEvenWithSkipChecks() throws {
    let run = try runChecksumInstall(
        environment: ["RV_INSTALL_SKIP_LINUX_CHECKS": "1"], glibc: nil, lddBanner: "musl libc (aarch64)")
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status != 0)
    #expect(run.stderr.contains("musl is not supported"), "\(run.stderr)")
    try expectOldInstallIntact(run)
}

@Test func installSh_linuxRefusesUnknownLibc() throws {
    let run = try runChecksumInstall(glibc: nil, lddBanner: "ldd: unknown")
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status != 0)
    #expect(run.stderr.contains("cannot tell which C library"), "\(run.stderr)")
    #expect(run.curlLog.isEmpty)
    try expectOldInstallIntact(run)
}

@Test(arguments: ["2.31", "2.34", "1.99"])
func installSh_linuxRefusesGlibcBelowTheReleaseFloor(_ version: String) throws {
    let run = try runChecksumInstall(glibc: version)
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status != 0)
    #expect(run.stderr.contains("this system has glibc \(version)"), "\(run.stderr)")
    #expect(run.stderr.contains("need glibc 2.35 or newer"), "\(run.stderr)")
    #expect(run.curlLog.isEmpty, "refuse before downloading: \(run.curlLog)")
    try expectOldInstallIntact(run)
}

@Test(arguments: ["2.35", "2.36", "2.39", "3.0"])
func installSh_linuxAcceptsGlibcAtOrAboveTheReleaseFloor(_ version: String) throws {
    let run = try runChecksumInstall(glibc: version)
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status == 0, "\(run.stderr)")
}

@Test func installSh_linuxRefusesMissingSystemLibrariesAndNamesPackages() throws {
    let run = try runChecksumInstall(libraries: ["libc.so.6"])
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status != 0)
    #expect(run.stderr.contains("libcurl.so.4"), "\(run.stderr)")
    #expect(run.stderr.contains("libsqlite3.so.0"), "\(run.stderr)")
    #expect(run.stderr.contains("apt-get install libcurl4 libsqlite3-0"), "\(run.stderr)")
    #expect(run.stderr.contains("dnf install libcurl sqlite-libs"), "\(run.stderr)")
    #expect(run.curlLog.isEmpty)
    try expectOldInstallIntact(run)
}

@Test func installSh_linuxSkipChecksWarnsAndProceeds() throws {
    let run = try runChecksumInstall(
        environment: ["RV_INSTALL_SKIP_LINUX_CHECKS": "1"], glibc: "2.17", libraries: [])
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status == 0, "\(run.stderr)")
    #expect(run.stderr.contains("RV_INSTALL_SKIP_LINUX_CHECKS=1"), "\(run.stderr)")
}

@Test func installSh_linuxLocalStageSkipsTheReleaseFloor() throws {
    // A local stage was built on this host against its own C library.
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-floor-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let home = root.appendingPathComponent("home", isDirectory: true)
    let src = root.appendingPathComponent("src", isDirectory: true)
    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
    try writeDummyTrio(in: src)
    try writeLinuxShims(in: shim, glibc: "2.17", libraries: [])
    let result = try runInstallScript(home: home, src: src, pathPrefix: shim.path)
    #expect(result.status == 0, "\(result.stderr)")
    #expect(result.stderr.contains("glibc") == false, "\(result.stderr)")
}

// MARK: - Linux runtime directory (no login manager)

/// A uid no host has a `/run/user/<uid>` for.
private let uidWithoutRuntimeDirectory = 3_999_999_917

/// No login manager made `/run/user/<uid>`, XDG_RUNTIME_DIR is unset and the
/// installer is not root: rvd could never bind its socket, so `rv setup`
/// would fail after a 10 s wait with the cause only in rvd.log. The
/// installer says the cause and the root fix before downloading anything.
@Test(.enabled(if: getuid() != 0, "root can create /run/user/<uid>"))
func installSh_linuxStopsBeforeDownloadingWhenNoRuntimeDirectory() throws {
    let uid = uidWithoutRuntimeDirectory
    let run = try runChecksumInstall(uid: uid)
    defer { try? FileManager.default.removeItem(at: run.root) }
    let directory = "/run/user/\(uid)"
    #expect(run.status == 1, "\(run.stderr)")
    #expect(run.stderr.contains("XDG_RUNTIME_DIR is unset and \(directory) does not exist"), "\(run.stderr)")
    #expect(
        run.stderr.contains(
            "fix: as root, install -d -m 0755 /run/user && install -d -m 0700 -o \(uid) \(directory)"),
        "\(run.stderr)")
    #expect(run.curlLog.isEmpty, "nothing may download: \(run.curlLog)")
    try expectOldInstallIntact(run)
}

/// XDG_RUNTIME_DIR names rvd's directory, so `/run/user/<uid>` is not needed.
@Test func installSh_linuxSetXDGRuntimeDirSkipsTheRuntimeDirectoryStop() throws {
    let xdg = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-xdg-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: xdg, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: xdg) }
    let run = try runChecksumInstall(environment: ["XDG_RUNTIME_DIR": xdg.path], uid: uidWithoutRuntimeDirectory)
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status == 0, "\(run.stderr)")
    #expect(run.stderr.contains("XDG_RUNTIME_DIR is unset") == false, "\(run.stderr)")
}

/// `exec rv setup` replaces the shell, so the EXIT trap never ran and every
/// download left its `rv-install.*` directory (~156 MB) in TMPDIR.
@Test(arguments: ["", "observe"])
func installSh_downloadRemovesItsTempDirectoryBeforeRunningSetup(mode: String) throws {
    let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-tmpdir-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let run = try runChecksumInstall(environment: ["TMPDIR": tmp.path, "RV_INSTALL_MODE": mode])
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status == 0, "\(run.stderr)")
    #expect(FileManager.default.isExecutableFile(atPath: run.destBin.appendingPathComponent("rv-workspace-host").path))
    let left = try FileManager.default.contentsOfDirectory(atPath: tmp.path).filter { $0.hasPrefix("rv-install.") }
    #expect(left.isEmpty, "download directory left behind: \(left)")
}

/// Removing the download directory is best effort: a failed `rm` must not
/// stop the install after the binaries are in place but before `rv setup`.
@Test func installSh_unremovableDownloadDirectoryStillRunsSetup() throws {
    let rm = """
        #!/bin/sh
        for arg in "$@"; do
          case "$arg" in
            */rv-install.*/*) ;;
            */rv-install.*) echo "rm: cannot remove '$arg': Permission denied" >&2; exit 1 ;;
          esac
        done
        exec /bin/rm "$@"
        """
    let tmp = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-tmpdir-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let run = try runChecksumInstall(environment: ["TMPDIR": tmp.path], extraShims: ["rm": rm])
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status == 0, "\(run.stderr)")
    #expect(run.stderr.contains("Permission denied"), "the shim must have refused: \(run.stderr)")
}

@Test func releaseWorkflow_glibcFloorMatchesInstallScript() throws {
    let install = try String(contentsOf: installScriptURL(), encoding: .utf8)
    #expect(install.contains("\nlinux_glibc_min=\"2.35\"\n"))
    let workflow = try String(
        contentsOf: repoRootURL().appendingPathComponent(".github/workflows/release.yml"), encoding: .utf8)
    // The Linux release jobs build on the oldest supported base, and the
    // stage smoke reads the floor from install.sh rather than repeating it.
    #expect(workflow.contains("runner: ubuntu-22.04\n"))
    #expect(workflow.contains("runner: ubuntu-22.04-arm\n"))
    #expect(workflow.contains("linux_glibc_min="))
    #expect(workflow.contains("libstdc++-13-dev") == false)
}

// MARK: - SHA256SUMS release signature

private let hostSSHKeygen = "/usr/bin/ssh-keygen"
private let hostHasSSHKeygen = FileManager.default.isExecutableFile(atPath: hostSSHKeygen)

private struct ReleaseKey {
    let privateKey: URL
    /// The allowed_signers line install.sh pins (`rv-release <type> <key>`).
    let signersLine: String
}

private func runTool(_ path: String, _ arguments: [String], stdin: URL? = nil) throws -> (Int32, String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    if let stdin { process.standardInput = try FileHandle(forReadingFrom: stdin) }
    let out = Pipe()
    process.standardOutput = out
    process.standardError = out
    try process.run()
    let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    return (process.terminationStatus, text)
}

private func makeReleaseKey(in directory: URL) throws -> ReleaseKey {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let key = directory.appendingPathComponent("release-key-\(UUID().uuidString)")
    let (status, output) = try runTool(hostSSHKeygen, ["-q", "-t", "ed25519", "-N", "", "-C", "", "-f", key.path])
    try #require(status == 0, "\(output)")
    let publicKey = try String(contentsOf: URL(fileURLWithPath: key.path + ".pub"), encoding: .utf8)
    let fields = publicKey.split(whereSeparator: { $0 == " " || $0 == "\n" }).prefix(2).joined(separator: " ")
    return ReleaseKey(privateKey: key, signersLine: "rv-release \(fields)")
}

private func signSums(in assets: URL, with key: ReleaseKey, namespace: String = "rv-release") throws {
    let sig = assets.appendingPathComponent("SHA256SUMS.sig")
    try? FileManager.default.removeItem(at: sig)
    let (status, output) = try runTool(
        hostSSHKeygen,
        ["-q", "-Y", "sign", "-f", key.privateKey.path, "-n", namespace, assets.appendingPathComponent("SHA256SUMS").path])
    try #require(status == 0, "\(output)")
}

/// The unpinned install.sh with `signers` pinned as release_ssh_allowed_signers.
private func pinnedReleaseKeyScript(_ signers: String) throws -> URL {
    let text = try String(contentsOf: unpinnedInstallScriptURL, encoding: .utf8)
    let empty = "\nrelease_ssh_allowed_signers=\"\"\n"
    try #require(text.contains(empty), "the unpinned install.sh must have an empty release key pin")
    let pinned = text.replacingOccurrences(of: empty, with: "\nrelease_ssh_allowed_signers=\"\(signers)\"\n")
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-pinned-\(UUID().uuidString).sh")
    try pinned.write(to: url, atomically: true, encoding: .utf8)
    return url
}

private func temporaryKeyDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("rv-keys-\(UUID().uuidString)", isDirectory: true)
}

private let unverifiedWarning = "release signatures are not verified on Linux yet"

@Test func installSh_linuxWarnsOnceThatReleaseSignaturesAreNotVerified() throws {
    let run = try runChecksumInstall()
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status == 0, "\(run.stderr)")
    #expect(run.stderr.components(separatedBy: unverifiedWarning).count - 1 == 1, "\(run.stderr)")
    #expect(run.curlLog.contains("SHA256SUMS.sig") == false)
}

@Test func installSh_localStageDoesNotWarnAboutReleaseSignatures() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-install-sig-local-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let home = root.appendingPathComponent("home", isDirectory: true)
    let src = root.appendingPathComponent("src", isDirectory: true)
    let shim = root.appendingPathComponent("shim", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
    try writeDummyTrio(in: src)
    try writeLinuxShims(in: shim)
    let result = try runInstallScript(home: home, src: src, pathPrefix: shim.path)
    #expect(result.status == 0, "\(result.stderr)")
    #expect(result.stderr.contains(unverifiedWarning) == false)
}

@Test(.enabled(if: hostHasSSHKeygen, "needs /usr/bin/ssh-keygen"))
func installSh_pinnedReleaseKeyInstallsAValidlySignedRelease() throws {
    let keys = temporaryKeyDirectory()
    defer { try? FileManager.default.removeItem(at: keys) }
    let key = try makeReleaseKey(in: keys)
    let script = try pinnedReleaseKeyScript(key.signersLine)
    defer { try? FileManager.default.removeItem(at: script) }
    let run = try runChecksumInstall(script: script) { assets in try signSums(in: assets, with: key) }
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status == 0, "\(run.stderr)")
    #expect(run.curlLog.contains("/download/v1.2.3/SHA256SUMS.sig"))
    #expect(run.stderr.contains(unverifiedWarning) == false, "\(run.stderr)")
    #expect(run.stderr.contains("signature") == false, "\(run.stderr)")
}

@Test(.enabled(if: hostHasSSHKeygen, "needs /usr/bin/ssh-keygen"))
func installSh_pinnedReleaseKeyAcceptsEitherOfTwoPinnedKeys() throws {
    let keys = temporaryKeyDirectory()
    defer { try? FileManager.default.removeItem(at: keys) }
    let old = try makeReleaseKey(in: keys)
    let new = try makeReleaseKey(in: keys)
    let script = try pinnedReleaseKeyScript(old.signersLine + "\n" + new.signersLine)
    defer { try? FileManager.default.removeItem(at: script) }
    let run = try runChecksumInstall(script: script) { assets in try signSums(in: assets, with: new) }
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status == 0, "\(run.stderr)")
}

@Test(.enabled(if: hostHasSSHKeygen, "needs /usr/bin/ssh-keygen"))
func installSh_pinnedReleaseKeyRefusesAMissingSignatureUnlessAllowed() throws {
    let keys = temporaryKeyDirectory()
    defer { try? FileManager.default.removeItem(at: keys) }
    let key = try makeReleaseKey(in: keys)
    let script = try pinnedReleaseKeyScript(key.signersLine)
    defer { try? FileManager.default.removeItem(at: script) }

    let refused = try runChecksumInstall(script: script)
    defer { try? FileManager.default.removeItem(at: refused.root) }
    #expect(refused.status != 0)
    #expect(refused.stderr.contains("SHA256SUMS.sig"), "\(refused.stderr)")
    #expect(refused.stderr.contains("RV_INSTALL_ALLOW_UNSIGNED=1"), "\(refused.stderr)")
    try expectOldInstallIntact(refused)

    let allowed = try runChecksumInstall(environment: ["RV_INSTALL_ALLOW_UNSIGNED": "1"], script: script)
    defer { try? FileManager.default.removeItem(at: allowed.root) }
    #expect(allowed.status == 0, "\(allowed.stderr)")
    #expect(allowed.stderr.contains("NOT verified against rv's release key"), "\(allowed.stderr)")
}

@Test(.enabled(if: hostHasSSHKeygen, "needs /usr/bin/ssh-keygen"))
func installSh_pinnedReleaseKeyRefusesAnotherKeysSignatureEvenWhenAllowed() throws {
    let keys = temporaryKeyDirectory()
    defer { try? FileManager.default.removeItem(at: keys) }
    let pinned = try makeReleaseKey(in: keys)
    let attacker = try makeReleaseKey(in: keys)
    let script = try pinnedReleaseKeyScript(pinned.signersLine)
    defer { try? FileManager.default.removeItem(at: script) }
    let run = try runChecksumInstall(environment: ["RV_INSTALL_ALLOW_UNSIGNED": "1"], script: script) { assets in
        try signSums(in: assets, with: attacker)
    }
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status != 0)
    #expect(run.stderr.contains("not a valid signature by rv's release key"), "\(run.stderr)")
    try expectOldInstallIntact(run)
}

@Test(.enabled(if: hostHasSSHKeygen, "needs /usr/bin/ssh-keygen"))
func installSh_pinnedReleaseKeyRefusesAWrongNamespace() throws {
    let keys = temporaryKeyDirectory()
    defer { try? FileManager.default.removeItem(at: keys) }
    let key = try makeReleaseKey(in: keys)
    let script = try pinnedReleaseKeyScript(key.signersLine)
    defer { try? FileManager.default.removeItem(at: script) }
    // A signature the same key made for another purpose (git commits) is
    // not a release signature.
    let run = try runChecksumInstall(script: script) { assets in
        try signSums(in: assets, with: key, namespace: "git")
    }
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status != 0)
    #expect(run.stderr.contains("not a valid signature"), "\(run.stderr)")
}

@Test(.enabled(if: hostHasSSHKeygen, "needs /usr/bin/ssh-keygen"))
func installSh_pinnedReleaseKeyRefusesSumsRewrittenAfterSigning() throws {
    let keys = temporaryKeyDirectory()
    defer { try? FileManager.default.removeItem(at: keys) }
    let key = try makeReleaseKey(in: keys)
    let script = try pinnedReleaseKeyScript(key.signersLine)
    defer { try? FileManager.default.removeItem(at: script) }
    // A swapped asset with a matching, re-generated SHA256SUMS: the checksum
    // check alone would pass, the signature does not.
    let run = try runChecksumInstall(script: script) { assets in
        try signSums(in: assets, with: key)
        try corrupt(assets, "rv-cli-linux-x86_64")
        try writeChecksums(in: assets)
    }
    defer { try? FileManager.default.removeItem(at: run.root) }
    #expect(run.status != 0)
    #expect(run.stderr.contains("not a valid signature"), "\(run.stderr)")
    try expectOldInstallIntact(run)
}

// MARK: - Shipped release pins

@Test func installSh_shipsPinnedReleaseTrust() throws {
    let text = try String(contentsOf: installScriptURL(), encoding: .utf8)
    for line in shippedPinLines {
        #expect(text.contains(line), "install.sh must ship \(line.trimmingCharacters(in: .newlines))")
    }
    for line in unpinnedLines {
        #expect(text.contains(line) == false, "install.sh ships \(line.trimmingCharacters(in: .newlines))")
    }
}

@Test(.enabled(if: hostHasSSHKeygen, "needs /usr/bin/ssh-keygen"))
func installSh_shippedPinRefusesAReleaseWithoutRVsSignature() throws {
    let missing = try runChecksumInstall(script: installScriptURL())
    defer { try? FileManager.default.removeItem(at: missing.root) }
    #expect(missing.status != 0)
    #expect(missing.stderr.contains("failed to download"), "\(missing.stderr)")
    #expect(missing.stderr.contains("SHA256SUMS.sig"), "\(missing.stderr)")
    try expectOldInstallIntact(missing)

    // Any other key is refused even with RV_INSTALL_ALLOW_UNSIGNED=1.
    let keys = temporaryKeyDirectory()
    defer { try? FileManager.default.removeItem(at: keys) }
    let attacker = try makeReleaseKey(in: keys)
    let forged = try runChecksumInstall(
        environment: ["RV_INSTALL_ALLOW_UNSIGNED": "1"], script: installScriptURL()
    ) { assets in try signSums(in: assets, with: attacker) }
    defer { try? FileManager.default.removeItem(at: forged.root) }
    #expect(forged.status != 0)
    #expect(forged.stderr.contains("not a valid signature by rv's release key"), "\(forged.stderr)")
    try expectOldInstallIntact(forged)
}

@Test(.enabled(if: hostHasUnshare, "mounted signature shims need /usr/bin/unshare"))
func installSh_shippedPinRefusesAnotherTeamEvenWhenAllowed() throws {
    // RV_INSTALL_ALLOW_UNSIGNED=1 gets past the missing SHA256SUMS.sig; the
    // fixtures are Developer ID signed by TEAMRV1234, not rv's team.
    let run = try runSignedDownloadInstall(
        environment: ["RV_INSTALL_ALLOW_UNSIGNED": "1"], script: installScriptURL(), previousInstall: true)
    defer { removeTemporaryRoot(of: run) }

    #expect(run.status == 1)
    #expect(run.stderr.contains("is not signed by team \(shippedTeamID)"), "\(run.stderr)")
    try expectPreviousInstallKept(run)
}

private func runSignSums(
    assets: URL, installScript: URL, key: ReleaseKey?, require: Bool = false
) throws -> (Int32, String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.arguments = [
        repoRootURL().appendingPathComponent("Scripts/release-sign-sums.sh").path, assets.path, installScript.path,
    ]
    var env = ["PATH": "/usr/bin:/bin", "HOME": assets.path]
    if let key { env["RV_RELEASE_SSH_SIGNING_KEY"] = try String(contentsOf: key.privateKey, encoding: .utf8) }
    if require { env["RV_REQUIRE_SIGNED_RELEASE"] = "1" }
    process.environment = env
    let out = Pipe()
    process.standardOutput = out
    process.standardError = out
    try process.run()
    let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    return (process.terminationStatus, text)
}

@Test(.enabled(if: hostHasSSHKeygen, "needs /usr/bin/ssh-keygen"))
func releaseSignSums_signsWhatThePinnedInstallerAccepts() throws {
    let root = temporaryKeyDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let assets = root.appendingPathComponent("assets")
    try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
    try "0000  rv-linux-x86_64\n".write(
        to: assets.appendingPathComponent("SHA256SUMS"), atomically: true, encoding: .utf8)
    let key = try makeReleaseKey(in: root)
    let other = try makeReleaseKey(in: root)
    let pinned = try pinnedReleaseKeyScript(key.signersLine)
    defer { try? FileManager.default.removeItem(at: pinned) }
    let sig = assets.appendingPathComponent("SHA256SUMS.sig")

    // No key, no pin: skipped, nothing published; unless signing is required.
    var (status, output) = try runSignSums(assets: assets, installScript: unpinnedInstallScriptURL, key: nil)
    #expect(status == 0, "\(output)")
    #expect(FileManager.default.fileExists(atPath: sig.path) == false)
    (status, output) = try runSignSums(assets: assets, installScript: unpinnedInstallScriptURL, key: nil, require: true)
    #expect(status != 0, "\(output)")

    // A key with no pin signs, and prints the line to pin.
    (status, output) = try runSignSums(assets: assets, installScript: unpinnedInstallScriptURL, key: key)
    #expect(status == 0, "\(output)")
    #expect(FileManager.default.fileExists(atPath: sig.path))
    #expect(output.contains("release_ssh_allowed_signers=\"\(key.signersLine)\""), "\(output)")

    // Pinned: the matching key signs and the signature verifies.
    (status, output) = try runSignSums(assets: assets, installScript: pinned, key: key)
    #expect(status == 0, "\(output)")
    let signers = root.appendingPathComponent("allowed_signers")
    try (key.signersLine + "\n").write(to: signers, atomically: true, encoding: .utf8)
    let (verified, verifyOutput) = try runTool(
        hostSSHKeygen,
        ["-Y", "verify", "-f", signers.path, "-I", "rv-release", "-n", "rv-release", "-s", sig.path],
        stdin: assets.appendingPathComponent("SHA256SUMS"))
    #expect(verified == 0, "\(verifyOutput)")

    // Pinned: no key, or another key, fails and leaves no signature behind.
    (status, output) = try runSignSums(assets: assets, installScript: pinned, key: nil)
    #expect(status != 0, "\(output)")
    #expect(FileManager.default.fileExists(atPath: sig.path) == false)
    (status, output) = try runSignSums(assets: assets, installScript: pinned, key: other)
    #expect(status != 0, "\(output)")
    #expect(output.contains("does not match"), "\(output)")
    #expect(FileManager.default.fileExists(atPath: sig.path) == false)

    // The shipped pin: publishing without the release key fails.
    (status, output) = try runSignSums(assets: assets, installScript: installScriptURL(), key: nil)
    #expect(status != 0, "\(output)")
    #expect(output.contains("installers would refuse"), "\(output)")
}

@Test func releaseSigning_principalAndNamespaceMatchTheInstaller() throws {
    let install = try String(contentsOf: installScriptURL(), encoding: .utf8)
    let signer = try String(
        contentsOf: repoRootURL().appendingPathComponent("Scripts/release-sign-sums.sh"), encoding: .utf8)
    #expect(install.contains("\nrelease_sig_principal=\"rv-release\"\n"))
    #expect(install.contains("\nrelease_sig_namespace=\"rv-release\"\n"))
    #expect(signer.contains("\nPRINCIPAL=\"rv-release\"\n"))
    #expect(signer.contains("\nNAMESPACE=\"rv-release\"\n"))
    let workflow = try String(
        contentsOf: repoRootURL().appendingPathComponent(".github/workflows/release.yml"), encoding: .utf8)
    #expect(workflow.contains("Scripts/release-sign-sums.sh assets install.sh"))
    #expect(workflow.contains("secrets.RV_RELEASE_SSH_SIGNING_KEY"))
}
