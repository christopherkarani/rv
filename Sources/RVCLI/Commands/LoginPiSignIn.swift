#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVSecrets
import RVTheme

/// `rv pi`'s first run and `rv auth pi login`: Pi runs on the API keys
/// rv holds, one secret per provider (``PiProviders``). At most one
/// question:
/// 1. Keys in rv's own environment (`ANTHROPIC_API_KEY`, ...) are taken,
///    as `rv agy` takes `GEMINI_API_KEY`.
/// 2. Else, once per Mac and only with a yes: the `api_key` entries of
///    Pi's own `~/.pi/agent/auth.json` (never its sign-ins, never a
///    `!command` key). The file is read for provider names before the
///    question; its keys are taken only after the yes (decided Q2).
/// 3. Else a short provider list, then the key from a hidden prompt.
/// Pi's own sign-ins (`/login` in Pi) happen inside the box; rv holds none.
enum LoginPiSignIn {
    /// One key found for a provider.
    struct Found: Equatable {
        var variable: String
        var name: String
        var value: Data
    }

    /// Pi's own login file, home-relative.
    static let authFile = ".pi/agent/auth.json"
    /// Marks that the auth.json offer was made on this Mac.
    static let offeredFile = "pi-auth-offered"

    static func routes() -> [PiProviders.Route] {
        (try? ProviderCatalog.shipped.get()).map(PiProviders.routes(catalog:)) ?? []
    }

    /// One row per key variable: the provider name the person picks from.
    static func choices(_ routes: [PiProviders.Route]) -> [(variable: String, name: String)] {
        var seen = Set<String>()
        return routes.compactMap { route in
            seen.insert(route.provider.variable).inserted ? (route.provider.variable, route.provider.displayName) : nil
        }
    }

    /// Keys in rv's own environment that look like keys.
    static func fromEnvironment(_ variables: [String: String], routes: [PiProviders.Route]) -> [Found] {
        choices(routes).compactMap { choice in
            guard let raw = variables[choice.variable], let value = BoxAgentLogin.pi.recipe.acceptedValue(raw) else { return nil }
            return Found(variable: choice.variable, name: choice.name, value: Data(value.utf8))
        }
    }

    /// The `api_key` entries of Pi's `auth.json` for providers rv routes.
    /// Sign-ins (`oauth`), `!command` keys and anything not shaped like a
    /// key are skipped. Unreadable JSON gives none.
    static func fromAuthFile(_ data: Data, routes: [PiProviders.Route]) -> [Found] {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        var seen = Set<String>()
        return routes.compactMap { route in
            guard let entry = object[route.provider.piID] as? [String: Any], entry["type"] as? String == "api_key",
                let raw = entry["key"] as? String, raw.hasPrefix("!") == false,
                let value = BoxAgentLogin.pi.recipe.acceptedValue(raw), seen.insert(route.provider.variable).inserted
            else { return nil }
            return Found(variable: route.provider.variable, name: route.provider.displayName, value: Data(value.utf8))
        }
    }

    /// The number typed at the picker, 1-based, or nil (empty, not a number, out of range).
    static func choice(_ raw: String?, count: Int) -> Int? {
        guard let text = raw?.trimmingCharacters(in: .whitespaces), let number = Int(text), (1...count).contains(number)
        else { return nil }
        return number - 1
    }

    /// Whether `y`, `yes` or Enter.
    static func accepts(_ raw: String?) -> Bool {
        guard let raw else { return false }
        return ["", "y", "yes"].contains(raw.trimmingCharacters(in: .whitespaces).lowercased())
    }

    /// Whether rv holds any key Pi can use.
    static func holdsAny(_ configuration: SecretsConfiguration) -> Bool {
        guard case .success(let catalog) = ProviderCatalog.shipped else { return false }
        return PiProviders.heldSecrets(configuration: configuration, catalog: catalog).isEmpty == false
    }

    /// Runs the sign-in. `forced` (`rv auth pi login`) runs it even when
    /// rv already holds a key and offers auth.json again. True when a key
    /// was stored just now. Never fails the launch.
    @discardableResult
    static func run(home: HomeDirectory, forced: Bool, say: (String) -> Void) -> Bool {
        let environment = SecretsEnvironment.live(home: home)
        let atTerminal = isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1
        let configuration: SecretsConfiguration
        switch SecretsRun.configuration(environment) {
        case .success(let loaded): configuration = loaded
        case .failure(let failure):
            if forced { say("\(LoginRun.spelling("pi", "login")): \(failure.message)\n") }
            return false
        }
        if forced == false, atTerminal == false || holdsAny(configuration) { return false }
        let palette = BoxInk.palette(isTerminal: isatty(STDERR_FILENO) == 1, environment: CLIProcess.environment())
        let began = ContinuousClock.now
        let routes = routes()
        func store(_ found: [Found], from origin: String) -> Bool {
            var stored: [String] = []
            for key in found {
                switch LoginRun.connect(provider: key.variable, value: key.value, origin: origin, environment: environment) {
                case .success: stored.append(key.name)
                case .failure(let failure): say(PiLines.notStored(key.name, why: failure.message, palette: palette))
                }
            }
            if stored.isEmpty == false {
                say(PiLines.stored(stored, origin: origin, seconds: PiLines.seconds(since: began), palette: palette))
            }
            return stored.isEmpty == false
        }
        let fromEnvironment = fromEnvironment(ProcessInfo.processInfo.environment, routes: routes)
        if fromEnvironment.isEmpty == false { return store(fromEnvironment, from: "your environment") }
        guard atTerminal else {
            say(PiLines.noKey(palette: palette))
            return false
        }
        let offered = environment.configDirectory.appendingPathComponent(offeredFile)
        let authPath = "\(home.rawValue)/\(authFile)"
        let offerable = forced || FileManager.default.fileExists(atPath: offered.path) == false
        if offerable, let data = BoxHomeStaging.readRegularFile(authPath, relative: authFile) {
            let names = fromAuthFile(data, routes: routes).map(\.name)
            if names.isEmpty == false {
                try? FileManager.default.createDirectory(
                    at: environment.configDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try? Data().write(to: offered)
                say(PiLines.authFileQuestion(names, palette: palette))
                guard accepts(readLine()) else {
                    say(PiLines.noKey(palette: palette))
                    return false
                }
                // Read again after the yes: the keys are taken only now.
                let keys = BoxHomeStaging.readRegularFile(authPath, relative: authFile).map { fromAuthFile($0, routes: routes) } ?? []
                if keys.isEmpty { say(PiLines.noKey(palette: palette)) }
                return store(keys, from: "Pi's auth.json")
            }
        }
        let rows = choices(routes)
        guard rows.isEmpty == false else {
            say(PiLines.noKey(palette: palette))
            return false
        }
        say(PiLines.picker(rows.map(\.name), palette: palette))
        guard let index = choice(readLine(), count: rows.count) else {
            say(PiLines.noKey(palette: palette))
            return false
        }
        let row = rows[index]
        guard let data = SecretsRun.readValue(name: row.variable, stdinIsTTY: true, label: PiLines.pastePrompt(row.name)),
            let text = String(data: data, encoding: .utf8), let value = BoxAgentLogin.pi.recipe.acceptedValue(text)
        else {
            say(PiLines.notStored(row.name, why: "that does not look like an API key; nothing was stored", palette: palette))
            return false
        }
        return store([Found(variable: row.variable, name: row.name, value: Data(value.utf8))], from: "pasted")
    }
}

/// Every line `rv pi` adds, in rv's ink: grey details and times, blue for
/// what the person can type, green `✓`, amber `◐`. One file so the
/// strings are painted with `RVTheme.Ink`.
enum PiLines {

    static func seconds(since began: ContinuousClock.Instant) -> Double {
        let elapsed = began.duration(to: .now).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    }

    static func grey(_ text: String, _ palette: Palette) -> String { Ink(palette).detail(text) }

    static func blue(_ text: String, _ palette: Palette) -> String { Ink(palette).command(text) }

    /// `  > rv auth pi login`
    static func hint(_ command: String, _ palette: Palette) -> String {
        "  " + grey(">", palette) + " " + blue(command, palette) + "\n"
    }

    /// `✓ Pi keys  Anthropic, OpenAI · from your environment  [0.2s]`
    static func stored(_ names: [String], origin: String, seconds: Double, palette: Palette) -> String {
        Ink(palette).done + " Pi \(names.count == 1 ? "key" : "keys")  "
            + grey("\(names.joined(separator: ", ")) · from \(origin)" + (Ink.worthTiming(seconds).map { "  " + $0 } ?? ""), palette) + "\n"
    }

    /// `◐ Anthropic key not stored: why`
    static func notStored(_ name: String, why: String, palette: Palette) -> String {
        Ink(palette).watched + " \(name) key not stored: \(why)\n"
    }

    /// `◐ Pi starts with no key from rv` and the two ways to add one.
    static func noKey(palette: Palette) -> String {
        Ink(palette).watched + " Pi starts with no key from rv  "
            + grey("sign in inside Pi with /login, or later:", palette) + "\n" + hint("rv auth pi login", palette)
    }

    /// The one auth.json question.
    static func authFileQuestion(_ names: [String], palette: Palette) -> String {
        "Use the API keys in Pi's auth.json on \(BoxHost.here.this)? " + grey("(\(names.joined(separator: ", ")); rv holds them, the box gets stand-ins)", palette)
            + " " + blue("[Y/n]", palette) + " "
    }

    /// The provider list.
    static func picker(_ names: [String], palette: Palette) -> String {
        var text = "Pi needs a model key. Which provider? " + grey("(Enter skips; /login inside Pi works too)", palette) + "\n"
        for (index, name) in names.enumerated() {
            text += "  " + blue(String(format: "%2d", index + 1), palette) + "  \(name)\n"
        }
        return text + "  › "
    }

    static func pastePrompt(_ name: String) -> String { "  \(name) API key (hidden): " }
}
