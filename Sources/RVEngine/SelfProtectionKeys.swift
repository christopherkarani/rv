import RVDomain

// MARK: - The keys and sign-ins rv holds
//
// Every command that picks, replaces or deletes one is the owner's, under
// whatever name: an agent that defines, signs in or imports a key chooses
// which real value reaches a cage, or which host the gateway sends it to (a
// Varlock `@proxy(domain=...)`). `rv keep` and `rv keys forget` are judged
// by their verb alone, in `isWeakeningVerb`.

/// Every secrets.json or Keychain write under `rv secrets`.
func changesSecrets(sub: String, third: String?, flags: Set<String>) -> Bool {
    switch sub {
    // `add` is `set`'s new name; matched here too for `rv secrets --x add`.
    case "set", CommandVocabulary.Alias.secretsAdd.words[1], "remove", "oauth-reset": true
    // `edit` widens or narrows a key's allow rules.
    case "edit": true
    case "import": flags.contains("--dry-run") == false
    case "hook": third.map { $0 == "uninstall" || isUnmodelledWord($0) } == true
    default: false
    }
}

/// `login connect <app>` stores a key and `login logout <app>` deletes one,
/// as `secrets set` and `secrets remove` do: the owner's. The bare listing,
/// `list` and `check` only read, and with no app rv refuses the command. An
/// option before the word may take a value, so any later word could be the
/// one. A variable may carry it too (`rv auth github $VERB`), but only
/// after a literal rv: `$DOCKER login $HOST` is another tool's.
func changesSignIn(_ rest: ArraySlice<String>, literalRV: Bool) -> Bool {
    if let first = rest.first, signInReads.contains(first) { return false }
    if literalRV, rest.contains(where: isUnmodelledWord) { return true }
    return rest.contains(where: signInWrites.contains) && rest.filter { $0.hasPrefix("-") == false }.count > 1
}

private let signInReads: Set<String> = ["list", "check"]
private let signInWrites: Set<String> = ["connect", "logout"]

/// `init --varlock <file>` is `secrets import` by another name: the file
/// says which real value a box gets and which host it is sent to. Without
/// it `init` only wires keys the owner already gave rv. After a literal rv
/// a variable may carry the flag; `$GIT init $DIR` is another tool's.
func importsKeys(_ rest: ArraySlice<String>, literalRV: Bool) -> Bool {
    rest.contains { $0.hasPrefix("--varlock") || (literalRV && isUnmodelledWord($0)) } && rest.contains("--dry-run") == false
}

/// `mcp connect <server> --forget` deletes the sign-in rv holds for a
/// server, as `secrets oauth-reset` does. Without it the command signs in,
/// which takes a person at the browser.
func forgetsServerSignIn(_ tail: ArraySlice<String>, literalRV: Bool) -> Bool {
    tail.contains { $0 == "--forget" || (literalRV && isUnmodelledWord($0)) }
}
