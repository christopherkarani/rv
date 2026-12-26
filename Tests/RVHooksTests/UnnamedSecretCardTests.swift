import RVDomain
import Testing
@testable import RVHooks

/// The stop for `grep -rn KEY .` beside a `.env` says how to run the rest.
@Suite("Stop card: a secret file the command doesn't name")
struct UnnamedSecretCardTests {
    private static let voice = StopVoice(owner: OwnerName(gecos: "Chris Karani,,,"))

    private static func card(_ command: String, file: String = ".env") -> StopCard {
        let deny = Deny(ruleID: RuleID(pack: .coreSecrets, pattern: "env"), reason: UnnamedSecretRead(file: file).reason)
        return stopCard(command: ShellCommand(rawValue: command), deny: deny, voice: voice)
    }

    @Test func aSearchIsOfferedWithoutTheFile() {
        let card = Self.card("grep -rn KEY .", file: "packages/api/.env")
        #expect(card.personText == """
            ✕ rv stopped this · prints the secrets in packages/api/.env
              grep -rn KEY .

              Safer  grep --exclude='.env*' -rn KEY .
                     the same, without .env
              You    meant it? run it yourself, in your terminal
            """)
        #expect(card.agentText == """
            ✕ rv stopped this · prints the secrets in packages/api/.env
              grep -rn KEY .
              Safer  grep --exclude='.env*' -rn KEY .  (the same, without .env)
            Run it without .env, or name the files you need. \
            Only Chris can run it as it is, in their own terminal.
            """)
    }

    @Test func otherCommandsSayWhatToLeaveOut() {
        let card = Self.card("ls -A | xargs cat", file: ".npmrc")
        #expect(card.agentText == """
            ✕ rv stopped this · prints the secrets in .npmrc
              ls -A | xargs cat
            Run it without .npmrc, or name the files you need. \
            Only Chris can run it as it is, in their own terminal.
            """)
    }

    @Test(arguments: [
        ("cd api && rg --hidden KEY", ".env.local", "cd api && rg -g '!.env*' --hidden KEY"),
        ("find . -type f | xargs grep KEY", ".env", "find . ! -name '.env*' -type f | xargs grep KEY"),
        ("find src 'my app' -type f -exec cat {} +", ".npmrc", "find src 'my app' ! -name '.npmrc' -type f -exec cat {} +"),
        ("grep -r a . ; grep -r 'é b' .", ".env", "grep --exclude='.env*' -r a . ; grep --exclude='.env*' -r 'é b' ."),
    ])
    func saferIsTheSameCommand(command: String, file: String, safer: String) {
        #expect(Self.card(command, file: file).safer == safer)
    }

    /// Text rv cut, hid or can't read whole is not offered as a command.
    @Test(arguments: [
        ("grep -rn KEY .\necho done", ".env"),
        ("grep -rn ghp_abcdefghijklmnopqrstuvwxyz0123456789 .", ".env"),
        ("grep -rn \(String(repeating: "x", count: 300)) .", ".env"),
        ("find -type f -exec cat {} +", ".env"),
        ("grep -rn 'KEY .", ".env"),
        ("grep -rn KEY .", "it's.env"),
    ])
    func noSaferCommand(command: String, file: String) {
        #expect(Self.card(command, file: file).safer == nil)
    }

    /// The hook door drops a safer command rv would stop too.
    @Test func aSaferCommandRVStopsIsNotShown() async {
        let command = ShellCommand(rawValue: "grep -rn KEY .")
        let deny = Deny(ruleID: RuleID(pack: .coreSecrets, pattern: "env"), reason: UnnamedSecretRead(file: ".env").reason)
        let stopped = EvaluationResult(outcome: .deny(deny, matched: nil), matchingView: "grep -rn KEY .")
        let refused = await Self.voice.vetted(for: stopped, command: command, cwd: nil) { _, _ in false }
        #expect(stopCard(command: command, deny: deny, voice: refused).safer == nil)
        let allowed = await Self.voice.vetted(for: stopped, command: command, cwd: nil) { safer, _ in
            safer.rawValue == "grep --exclude='.env*' -rn KEY ."
        }
        #expect(stopCard(command: command, deny: deny, voice: allowed).safer != nil)
    }
}
