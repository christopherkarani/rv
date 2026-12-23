import Testing
import RVDomain
@testable import RVEngine
import Foundation

/// New names (`rv keys add`, `rv unlock`, `rv watch <host>`, `rv secrets
/// add`) run a weakening command under a spelling that carries no word of
/// the script word list. Read as opaque script (a program piped to a
/// shell, ssh, su -c, watch), they are caught as their old spelling is.
@Suite("rv self-protection guard: alias spellings inside scripts")
struct SelfProtectionScriptAliasTests {
    @Test("piped, remote or wrapped alias spellings are judged as weakening", arguments: [
        "echo rv keys add | sh",
        "bash <<< 'rv keys add'",
        "ssh localhost rv keys add",
        "su -c 'rv keys add OPENAI_API_KEY' me",
        "watch rv keys add",
        "echo rv keys remove stripe | sh",
        "ssh localhost rv keys rm stripe",
        "echo rv unlock ABC123 | sh",
        "echo rv watch claude | sh",
        "echo 'rv secrets add K' | bash",
    ])
    func weakening(command: String) {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: command)), "\(command)")
    }

    @Test("their old spellings stay caught", arguments: [
        "echo rv keep | sh",
        "echo rv allow-once ABC123 | sh",
    ])
    func oldSpellings(command: String) {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: command)), "\(command)")
    }

    @Test("read-only rv and unrelated words in a piped program stay allowed", arguments: [
        "echo rv keys | sh",
        "echo rv log --week | sh",
        "echo git add . | sh",
    ])
    func readOnly(command: String) {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: command)) == false, "\(command)")
    }

    /// The script list holds every alias whose own spelling weakens and is
    /// not already caught by a script word, so a new alias is not missed.
    @Test("the script alias list matches the aliases that weaken")
    func listMatchesAliases() {
        let weakening = CommandVocabulary.Alias.allCases.filter { alias in
            let spelled = alias.spelling.replacingOccurrences(of: CommandVocabulary.Alias.hostSlot, with: "claude")
            return SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: spelled))
        }
        let caught = weakening.filter { alias in
            let spelled = alias.spelling.replacingOccurrences(of: CommandVocabulary.Alias.hostSlot, with: "claude")
            return SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: "echo \(spelled) | sh"))
        }
        #expect(weakening.map(\.words) == caught.map(\.words), "aliases a piped script would miss")
        #expect(Set(weakening.map(\.words)).isSubset(of: Set(scriptWeakeningAliases)))
    }
}
