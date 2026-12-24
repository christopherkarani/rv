import Foundation
import RVDomain
import RVIsolation
import RVSecrets
import RVTheme

/// The questions `rv keys add` asks about a key rv can't place: whose it
/// is, where it is used, and what agents may do with it. The answers are
/// the key's gateway: agents can use it at that one site and nowhere else.
enum KeyAddQuestions {
    /// The questions' own column.
    static let column = 19

    /// `Whose is it?  acme`. Nil when the person left.
    static func whose(ink: Ink, field: (InkField) -> String?) -> (service: KeyService, name: String?)? {
        let answer = field(InkField(ink: ink, question: "Whose is it?", column: column, refuses: { text in
            if text.isEmpty { return "a name, like acme" }
            return KeyBook.find(text) == nil && KeyBook.name(for: text) == nil ? "letters, digits and dashes, like acme" : nil
        }))
        guard let answer else { return nil }
        if let known = KeyBook.find(answer) { return (known, nil) }
        return KeyBook.name(for: answer).map { (KeyBook.service(named: $0), $0) }
    }

    /// Asks where `target` is used and what agents may do there. Nil when
    /// the person left; the same target when only they are to use it.
    static func place(
        _ target: KeyAddRun.Target, kept: [SecretDefinition], ink: Ink, field: (InkField) -> String?, ask: (InkChoice) -> Int
    ) -> KeyAddRun.Target? {
        let project = KeySupabase.projectNames.contains(KeyPair.base(target.name))
        var site = target.site
        if site == nil {
            let hint = project ? "your project's address, like abc.supabase.co · enter for only you" : "enter for only you"
            let answer = field(InkField(ink: ink, question: "Where is it used?", hint: hint, column: column, refuses: { text in
                text.isEmpty || upstream(text) != nil ? nil : "a web address, like \(project ? "abc.supabase.co" : "api.acme.com")"
            }))
            guard let answer else { return nil }
            site = answer
        }
        guard let site, let upstream = upstream(site) else { return target }
        let answers = ["read", "read and send", "nothing, only me"]
        let may = ask(InkChoice(ink: ink, question: MCPGlance.pad("Agents may", column - 2), answers: answers))
        guard may < 2 else { return target }
        let wanted = baseURLEnv(target.name)
        var placed = target
        placed.definition = .gateway(
            upstream: upstream, baseURLEnv: KeyAddRun.taken(wanted, kept) ? "\(target.name)_BASE_URL" : wanted, placeholderPrefix: "",
            allow: may == 0 ? [.preset(.readOnly)] : sends)
        placed.agents = []
        return placed
    }

    /// `read and send`: never replace or delete.
    private static let sends = [GatewayAllowance("GET,HEAD,POST /**")].compactMap(\.self)

    /// `https://api.acme.com` for `api.acme.com`. Nil for anything that is
    /// not one site on the web: no plain http, no address on this Mac.
    static func upstream(_ typed: String) -> String? {
        let text = typed.contains("://") ? typed : "https://" + typed
        guard let parts = URLComponents(string: text), parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(),
            parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil, text.contains("\\") == false,
            host.contains("."), host.hasPrefix(".") == false, host.hasSuffix(".") == false, host.contains("..") == false,
            host.split(separator: ".").last?.contains(where: \.isLetter) == true, host.hasSuffix(".local") == false,
            host.hasSuffix(".localhost") == false,
            host.utf8.allSatisfy({ KeyFingerprint.alnum($0) || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: ".") })
        else { return nil }
        return text
    }

    /// `ACME_BASE_URL` for `ACME_API_KEY`; Supabase's own libraries read
    /// `SUPABASE_URL`.
    static func baseURLEnv(_ name: String) -> String {
        if KeySupabase.projectNames.contains(name) { return "SUPABASE_URL" }
        for ending in ["_API_KEY", "_API_TOKEN", "_ACCESS_TOKEN", "_AUTH_TOKEN", "_SECRET_KEY", "_TOKEN", "_KEY"]
        where name.hasSuffix(ending) && name.count > ending.count {
            return name.dropLast(ending.count) + "_BASE_URL"
        }
        return name + "_BASE_URL"
    }
}
