import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import RVDomain
import RVIsolation

/// `rv connect`: link this machine to an rv Console with a short code, like
/// signing in to a TV app (N1). The console's side is an OAuth 2.0 device
/// authorization grant (RFC 8628): rv asks for a code, a console admin
/// confirms it at `/connect`, and rv's poll receives an ingest token bound
/// to this one machine.
///
/// This file is the functional core: the console's address, the answers
/// of its two endpoints, the poll's next step, and the words rv prints.
/// `ConnectCommand.swift` is the shell that talks to the network, the
/// secret store and launchd.
enum ConnectRun {
    /// The secret the token is stored under, as `rv audit forward` headers name it.
    static let tokenSecret = "RV_CONSOLE_TOKEN"
    /// Where rv connects when no console is named. `RV_CONSOLE_URL` changes it.
    static let defaultConsole = "https://console.rykanv.com"
    static let consoleVariable = "RV_CONSOLE_URL"

    // MARK: The console

    /// A console's base URL (with any base path, like `https://rykanv.com/console`).
    struct Console: Equatable, Sendable {
        let base: URL

        /// https, or plain http to this machine; no credentials, query or
        /// fragment (the same rule as `rv audit forward --to`). A bare host
        /// name gets https.
        static func parse(_ raw: String) -> Result<Console, CommandFailure> {
            var text = raw.trimmingCharacters(in: .whitespaces)
            if text.contains("://") == false { text = "https://" + text }
            while text.hasSuffix("/") { text.removeLast() }
            switch AuditForwardRun.destination(text) {
            case .failure(let failure):
                return .failure(CommandFailure(failure.message.replacingOccurrences(of: "--to", with: "the console URL")))
            case .success(let url):
                guard url.query == nil else { return .failure("the console URL must not have a query") }
                return .success(Console(base: url))
            }
        }

        /// The console to use: the one typed, else the one this machine is
        /// connected to (console.json), else `RV_CONSOLE_URL`, else
        /// `defaultConsole`. The environment is anyone's to set, so it never
        /// moves a connected machine: when it names another console than
        /// console.json, rv refuses and asks for the URL to be typed.
        static func choose(typed: String?, environment: [String: String], previous: String?) -> Result<Console, CommandFailure> {
            if let typed { return parse(typed) }
            let variable = environment[ConnectRun.consoleVariable].flatMap { $0.isEmpty ? nil : $0 }
            guard let previous else { return parse(variable ?? ConnectRun.defaultConsole) }
            let connected = parse(previous)
            if let variable, case .success(let current) = connected {
                guard case .success(let named) = parse(variable), named == current else {
                    return .failure(CommandFailure(
                        "$\(ConnectRun.consoleVariable) names \(DisplayedText.field(variable)), but this machine is connected to "
                            + "\(current.shownHost); to switch consoles, type it: rv connect \(DisplayedText.field(variable))"))
                }
            }
            return connected
        }

        private func path(_ suffix: String) -> URL {
            URL(string: base.absoluteString + suffix) ?? base
        }

        var deviceEndpoint: URL { path("/api/v1/connect/device") }
        var tokenEndpoint: URL { path("/api/v1/connect/token") }
        var ingest: URL { path("/api/v1/ingest") }
        var connectPage: URL { path("/connect") }

        /// The page rv opens: built here from the typed console, never taken
        /// from the console's answer, so rv only ever opens the console's own page.
        func connectPage(code: String) -> URL { path("/connect?code=\(code)") }

        /// `console.rykanv.com/connect`: what the person sees in the browser bar.
        var shownPage: String { Self.shown(connectPage) }
        var shownHost: String { Self.shown(base) }

        private static func shown(_ url: URL) -> String {
            var text = url.absoluteString
            for scheme in ["https://", "http://"] where text.hasPrefix(scheme) { text.removeFirst(scheme.count) }
            return text
        }
    }

    /// This machine's name in the console: the host name without `.local`.
    /// Nil when it is not a plain host name (the console would refuse it).
    static func deviceName(hostName: String) -> String? {
        var name = hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.lowercased().hasSuffix(".local") { name.removeLast(".local".count) }
        guard let first = name.unicodeScalars.first, name.count <= 253,
            CharacterSet.alphanumerics.contains(first), first.isASCII,
            name.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) })
        else { return nil }
        return name
    }

    // MARK: Step 1, the code

    struct DeviceGrant: Equatable, Sendable {
        var deviceCode: String
        var userCode: String
        var expiresIn: TimeInterval
        var interval: TimeInterval

        /// `QX74KD` as `QX7 · 4KD`.
        var shownCode: String {
            let half = userCode.index(userCode.startIndex, offsetBy: userCode.count / 2)
            return "\(userCode[..<half]) · \(userCode[half...])"
        }
    }

    private struct DeviceAnswer: Decodable {
        var device_code: String
        var user_code: String
        var expires_in: Double
        var interval: Double?
    }

    private struct ErrorAnswer: Decodable {
        var error: String
        var error_description: String?
        var interval: Double?
    }

    static func deviceRequestBody(deviceName: String) -> Data {
        let object = ["device_name": deviceName, "client": "rv/\(ProductVersion.semver)"]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    /// The console's answer to step 1. The user code must be short and plain:
    /// rv prints it, so it may not carry terminal control text.
    static func deviceGrant(status: Int, body: Data) -> Result<DeviceGrant, CommandFailure> {
        guard (200..<300).contains(status) else { return .failure(CommandFailure(refusal(status: status, body: body))) }
        guard let answer = try? JSONDecoder().decode(DeviceAnswer.self, from: body),
            answer.device_code.isEmpty == false, answer.device_code.count <= 512,
            (4...12).contains(answer.user_code.count),
            answer.user_code.unicodeScalars.allSatisfy({ $0.isASCII && CharacterSet.alphanumerics.contains($0) })
        else { return .failure("the console's answer is not a connect code; is this an rv Console?") }
        let expires = min(max(answer.expires_in, 30), 3600)
        let interval = min(max(answer.interval ?? 5, 1), 60)
        return .success(DeviceGrant(
            deviceCode: answer.device_code, userCode: answer.user_code, expiresIn: expires, interval: interval))
    }

    // MARK: Step 3, the poll

    /// What the console handed over once the code was confirmed.
    struct Grant: Equatable, Sendable {
        var token: String
        var organization: String
        var device: String
    }

    enum PollAnswer: Equatable, Sendable {
        case granted(Grant)
        case pending
        /// Poll slower; the console may name the new interval.
        case slowDown(TimeInterval?)
        case refused
        case expired
        /// Not a device-flow answer: the poll stops.
        case failed(String)
    }

    private struct TokenAnswer: Decodable {
        var access_token: String
        var organization: String?
        var device: String?
    }

    static func tokenRequestBody(deviceCode: String) -> Data {
        let object = ["grant_type": "urn:ietf:params:oauth:grant-type:device_code", "device_code": deviceCode]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    static func pollAnswer(status: Int, body: Data, deviceName: String) -> PollAnswer {
        if (200..<300).contains(status) {
            guard let answer = try? JSONDecoder().decode(TokenAnswer.self, from: body),
                answer.access_token.isEmpty == false, answer.access_token.count <= 4096,
                answer.access_token.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 0x20 && $0.value < 0x7F })
            else { return .failed("the console's answer has no usable token") }
            return .granted(Grant(
                token: answer.access_token,
                organization: DisplayedText.field(answer.organization ?? "the organization"),
                device: DisplayedText.field(answer.device ?? deviceName)))
        }
        guard let error = try? JSONDecoder().decode(ErrorAnswer.self, from: body) else {
            return .failed(refusal(status: status, body: body))
        }
        switch error.error {
        case "authorization_pending": return .pending
        case "slow_down": return .slowDown(error.interval)
        case "access_denied": return .refused
        case "expired_token": return .expired
        default: return .failed(refusal(status: status, body: body))
        }
    }

    /// A console answer that is not 2xx, in one line.
    static func refusal(status: Int, body: Data) -> String {
        let said = (try? JSONDecoder().decode(ErrorAnswer.self, from: body)).map { $0.error_description ?? $0.error }
        return "the console answered HTTP \(status)" + (said.map { ": \(DisplayedText.field($0))" } ?? "")
    }

    // MARK: The words

    enum Text {
        private typealias Glyph = CommandVocabulary.Glyph

        static func opening(_ console: Console) -> String { "  Opening \(console.shownPage) …\n\n" }

        static func noBrowser(_ page: URL) -> String { "  Open \(page.absoluteString) in your browser.\n\n" }

        static func code(_ grant: DeviceGrant) -> String { "  Your code   \(grant.shownCode)\n" }

        /// `●○○`, `○●○`, `○○●`, one step per tick.
        static func waiting(tick: Int) -> String {
            let dots = (0..<3).map { $0 == tick % 3 ? "●" : "○" }.joined()
            return "  Waiting for you to confirm \(dots)"
        }

        static func connected(_ grant: Grant) -> String {
            "  \(Glyph.done.rawValue) Connected to \(grant.organization) as \(grant.device)\n"
        }

        static let flowing = "  ● events flowing, every \(AuditForwardInstall.interval / 60) min\n"

        static func firstSendFailed(_ message: String) -> String {
            "  \(Glyph.stopped.rawValue) first send failed: \(message)\n"
        }

        /// Linux: systemd stops a person's timers when they log out.
        static let untilLogout =
            "    until you log out; to keep sending then too, run \(AuditForwardInstall.lingerCommand)\n"

        /// Linux with no systemd user manager: sent once; cron keeps it
        /// going once the owner adds the line.
        static func sentOnce(crontab line: String) -> String {
            "  ● events sent; to send every \(AuditForwardInstall.interval / 60) min, add this line with crontab -e:\n" + crontab(line)
        }

        static func crontab(_ line: String) -> String { "    \(line)\n" }

        static let notRecorded =
            "  \(Glyph.stopped.rawValue) could not save which console this is, so rv connect status can't show it; run rv connect again\n"

        static func notScheduled(_ message: String) -> String {
            "  \(Glyph.stopped.rawValue) not scheduled: \(message)\n"
        }

        static var next: String {
            "\n  \(Glyph.next.rawValue) \(statusInvocation)   last sent, lag, errors\n"
        }

        static var statusInvocation: String { "\(CommandVocabulary.Command.connect.invocation) status" }

        static let refused = "the code was refused in the console; nothing changed"
        static var expired: String {
            "the code expired before it was confirmed; run \(CommandVocabulary.Command.connect.invocation) for a new one"
        }
    }
}
