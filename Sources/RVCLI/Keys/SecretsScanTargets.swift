import Foundation
import RVDomain
import RVIsolation

/// `rv secrets scan [PATH...]` (v6 "Scan a file. Trust the exit code."):
/// files and folders, for editors and lint-staged. Exit 0 clean, 1 a
/// finding, 2 rv could not scan (a path that is not there, not a file or
/// folder, unreadable, over the size cap, past the file limit; secrets.json
/// unreadable), so a failed scan never reads as a leak or as clean. A key
/// rv could not resolve does not fail it: every file was still read and
/// checked for token patterns, and the key is listed as not checked.
enum SecretsScanTargets {
    static let findingExitCode: Int32 = 1
    static let failedExitCode: Int32 = 2

    enum Target: Equatable {
        /// Findings are named relative to the folder, prefixed with `display` when set.
        case directory(URL, display: String?)
        case file(URL, display: String)
    }

    /// Each path as typed, checked before anything is read. A single folder
    /// (or none: the current one) keeps its findings relative to itself, as before.
    static func resolve(_ paths: [String], directory: String) -> Result<[Target], SecretsErrorEnvelope.Detail> {
        let cwd = URL(fileURLWithPath: directory, isDirectory: true)
        guard paths.isEmpty == false else { return .success([.directory(cwd.standardizedFileURL, display: nil)]) }
        var targets: [Target] = []
        for path in paths {
            let url = URL(fileURLWithPath: path, relativeTo: cwd).standardizedFileURL
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                return .failure(.init(code: .pathNotFound, path: path, message: "\(DisplayedText.field(path)) does not exist"))
            }
            if isDirectory.boolValue {
                let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
                targets.append(.directory(url, display: paths.count == 1 ? nil : trimmed))
                continue
            }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else {
                return .failure(.init(
                    code: .notScannable, path: path, message: "\(DisplayedText.field(path)) is not a file or a folder"))
            }
            targets.append(.file(url, display: path))
        }
        return .success(targets)
    }

    /// Why a part of the input went unscanned. Any one fails the scan:
    /// a commit hook must never pass a file rv did not read.
    enum Gap: Equatable {
        case tooLarge(String)
        case unreadable(String)
        case fileLimit(String)

        var path: String {
            switch self {
            case .tooLarge(let path), .unreadable(let path), .fileLimit(let path): path
            }
        }

        var reason: String {
            let shown = DisplayedText.field(path)
            return switch self {
            case .tooLarge:
                "\(shown) is over \(SecretLeakScanner.maximumFileBytes / 1_048_576) MiB, so rv did not scan it"
            case .unreadable: "rv could not read \(shown)"
            case .fileLimit: "rv stopped after \(SecretLeakScanner.maximumFiles) files in \(shown); scan a smaller folder"
            }
        }
    }

    /// The `notScannable` failure for `gaps`, one line: the first reason,
    /// and how many more.
    static func failure(_ gaps: [Gap]) -> SecretsErrorEnvelope.Detail? {
        guard let first = gaps.first else { return nil }
        let more = gaps.count > 1 ? " (and \(gaps.count - 1) more not scanned)" : ""
        return .init(code: .notScannable, path: first.path, message: first.reason + more)
    }

    /// Every target scanned for `values` and the token patterns. Anything
    /// not read (over the size cap, unreadable, past the file limit) fails
    /// with `notScannable`.
    static func scan(
        _ targets: [Target], values: [(name: String, value: SecretValue)], skipped: [String], directory: String,
        fileLimit: Int = SecretLeakScanner.maximumFiles
    ) -> Result<SecretsRun.ScanReport, SecretsErrorEnvelope.Detail> {
        var report = SecretsRun.ScanReport(findings: [], skipped: skipped)
        var gaps: [Gap] = []
        let ignore = SecretLeakIgnore.load(from: URL(fileURLWithPath: directory, isDirectory: true))
        for target in targets {
            switch target {
            case .directory(let url, let display):
                let found = SecretLeakScanner.scan(root: url, secrets: values, fileLimit: fileLimit)
                let prefix = display.map { $0 + "/" } ?? ""
                let root = display ?? "."
                report.findings += found.findings.map { finding in
                    var finding = finding
                    finding.path = prefix + finding.path
                    return finding
                }
                gaps += found.tooLarge.map { .tooLarge(prefix + $0) }
                gaps += found.unreadable.map { .unreadable($0 == "." ? root : prefix + $0) }
                if found.stoppedAtFileLimit { gaps.append(.fileLimit(root)) }
            case .file(let url, let display):
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                guard size <= SecretLeakScanner.maximumFileBytes else {
                    gaps.append(.tooLarge(display))
                    continue
                }
                guard let data = try? Data(contentsOf: url) else {
                    gaps.append(.unreadable(display))
                    continue
                }
                report.findings += SecretLeakScanner.scan(
                    files: [(path: display, bytes: [UInt8](data))], secrets: values, ignore: ignore)
            }
        }
        if let failure = failure(gaps) { return .failure(failure) }
        return .success(report)
    }

    /// `rv secrets scan [PATH...]`. Every failure is exit 2, as the
    /// `--json` envelope or `rv secrets scan: …` on stderr.
    static func run(paths: [String], format: FormatFlags) throws {
        let command = "secrets scan"
        let ctx = CommandContext.current(command: command, format: format)
        let environment = SecretsEnvironment.live(home: try ctx.requireHome())
        let directory = FileManager.default.currentDirectoryPath
        let failed = { (detail: SecretsErrorEnvelope.Detail) throws -> Never in
            try SecretsJSONError.fail(ctx, command: command, listKey: "findings", detail, exitCode: failedExitCode)
        }
        let targets: [Target]
        switch resolve(paths, directory: directory) {
        case .failure(let detail): try failed(detail)
        case .success(let resolved): targets = resolved
        }
        let configuration = try SecretsJSONError.configuration(
            ctx, command: command, listKey: "findings", environment, exitCode: failedExitCode)
        let values: (values: [(name: String, value: SecretValue)], skipped: [String])
        switch SecretsRun.scannableValues(configuration, environment: environment, skippedPrefix: "") {
        case .failure(let failure): try failed(.init(code: .configUnreadable, message: failure.message))
        case .success(let resolved): values = resolved
        }
        let report: SecretsRun.ScanReport
        switch scan(targets, values: values.values, skipped: values.skipped, directory: directory) {
        case .failure(let detail): try failed(detail)
        case .success(let scanned): report = scanned
        }
        let text = ctx.explicitRobot
            ? try RobotJSON.encode(report, options: .pretty)
            : self.text(report, defined: Set(configuration.secrets.map(\.name)))
        if report.findings.isEmpty {
            ctx.writeStdout(text)
        } else {
            try ctx.emit(stdout: text, exitCode: findingExitCode)
        }
    }

    /// v6's lines: `✕ path:line   rule` per finding, files not read, keys
    /// not checked, then one command.
    static func text(_ report: SecretsRun.ScanReport, defined: Set<String>) -> String {
        let locations = report.findings.map { "\(DisplayedText.field($0.path)):\($0.line)" }
        let width = locations.map(\.count).max() ?? 0
        var lines = zip(report.findings, locations).map { finding, location in
            "\(CommandVocabulary.Glyph.stopped.rawValue) " + location.padding(toLength: width + 3, withPad: " ", startingAt: 0)
                + DisplayedText.field(finding.secret)
        }
        if report.findings.isEmpty { lines.append("\(CommandVocabulary.Glyph.done.rawValue) No secrets found.") }
        lines += report.skipped.map { "  could not check \($0)" }
        if let next = next(report.findings, defined: defined) {
            lines.append("\(CommandVocabulary.Glyph.next.rawValue) \(next)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// A token pattern moves into rv; a value rv already keeps is used through it.
    static func next(_ findings: [SecretLeakFinding], defined: Set<String>) -> String? {
        let them = findings.count == 1 ? "it" : "them"
        if let pattern = findings.first(where: { defined.contains($0.secret) == false }) {
            let name = SecretsRun.patternSecretNames[pattern.secret] ?? "NAME"
            return "\(CommandVocabulary.Alias.secretsAdd.invocation) \(name)   moves \(them) out of the file"
        }
        guard let kept = findings.first else { return nil }
        return "rv run --secret \(DisplayedText.field(kept.secret)) -- <command>   uses \(them) without the file"
    }
}
