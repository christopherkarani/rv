import Testing
@testable import RVDomain

@Test func fileToolKind_isClosedReadEditWrite() {
    #expect(FileToolKind.read.rawValue == "read")
    #expect(FileToolKind.edit.rawValue == "edit")
    #expect(FileToolKind.write.rawValue == "write")
}

@Test func fileToolKind_mapsHostAliases() {
    #expect(FileToolKind(toolName: "Read") == .read)
    #expect(FileToolKind(toolName: "read_file") == .read)
    #expect(FileToolKind(toolName: "Edit") == .edit)
    #expect(FileToolKind(toolName: "edit_file") == .edit)
    #expect(FileToolKind(toolName: "Write") == .write)
    #expect(FileToolKind(toolName: "write_file") == .write)
    #expect(FileToolKind(toolName: "Grep") == nil)
    #expect(FileToolKind(toolName: "MCP") == nil)
    #expect(FileToolKind(toolName: "Bash") == nil)
}

@Test func fileToolAction_holdsKindAndPath() {
    let action = FileToolAction(
        kind: .read,
        path: FileToolPath(rawValue: "/tmp/rv-oracle/.env")
    )
    #expect(action.kind == .read)
    #expect(action.path.rawValue == "/tmp/rv-oracle/.env")
    #expect(action.path.isEmpty == false)
}

@Test func fileToolPath_firstPresentPrefersFilePathThenPathThenTargetFileThenTarget() {
    #expect(
        FileToolPath.firstPresent("file", "path", "target_file", "target")?.rawValue == "file"
    )
    #expect(
        FileToolPath.firstPresent("", "path", "target_file", "target")?.rawValue == "path"
    )
    #expect(
        FileToolPath.firstPresent(nil, "  ", "target_file", "target")?.rawValue == "target_file"
    )
    #expect(FileToolPath.firstPresent(nil, "", nil, "target")?.rawValue == "target")
    #expect(FileToolPath.firstPresent(nil, "  ", nil, "") == nil)
}

@Test func fileToolPath_emptyIsRepresentable() {
    #expect(FileToolPath(rawValue: "").isEmpty)
    #expect(FileToolPath(rawValue: "   ").isEmpty)
}

@Test func fileToolAction_makeMapsKindAndFirstPresentPath() {
    let action = FileToolAction.make(
        toolName: "Read",
        filePath: nil,
        path: "  ",
        targetFile: "/tmp/rv-oracle/.env",
        target: "ignored"
    )
    #expect(action?.kind == .read)
    #expect(action?.path.rawValue == "/tmp/rv-oracle/.env")
}

@Test func fileToolAction_makeEmptyPathKeysStillYieldsEmptyPath() {
    let action = FileToolAction.make(
        toolName: "write_file",
        filePath: nil,
        path: "  ",
        targetFile: "",
        target: nil
    )
    #expect(action?.kind == .write)
    #expect(action?.path.isEmpty == true)
}

@Test func fileToolAction_makeRejectsGrepAndBash() {
    #expect(FileToolAction.make(toolName: "Grep", filePath: "/tmp/rv-oracle/.env") == nil)
    #expect(FileToolAction.make(toolName: "Bash", filePath: "/tmp/x") == nil)
    #expect(FileToolAction.make(toolName: nil, filePath: "/tmp/x") == nil)
}

@Test func fileToolAction_decodedForwardsToMake() {
    let viaMake = FileToolAction.make(
        toolName: "Read",
        filePath: nil,
        path: "  ",
        targetFile: "/tmp/rv-oracle/.env",
        target: "ignored"
    )
    let viaDecoded = FileToolAction.decoded(
        toolName: "Read",
        paths: nil, "  ", "/tmp/rv-oracle/.env", "ignored"
    )
    #expect(viaDecoded == viaMake)
}

// MARK: - Patches

private func names(_ patch: String) -> [String] {
    FileToolAction.patched(by: patch).map { "\($0.kind.rawValue) \($0.path.rawValue)" }
}

@Test func patched_namesEveryFileOnceInOrder() {
    #expect(names("""
        *** Begin Patch
        *** Add File: notes/new.md
        +*** Add File: only/text.md
        *** Update File: src/a.py
        *** Move to: src/b.py
        @@ def run():
        -    old
        +    new
        *** End of File
        *** Delete File: src/c.py
        *** Update File: src/a.py
        *** End Patch
        """) == ["write notes/new.md", "edit src/a.py", "write src/b.py", "write src/c.py"])
}

@Test func patched_splitsOnlyAMovePair() {
    #expect(names("*** Move File: old/a.py -> new/a.py") == ["write old/a.py", "write new/a.py"])
    #expect(names("***Move File:old/a.py->new/a.py") == ["write old/a.py", "write new/a.py"])
    #expect(names("*** Update File: docs/a -> b.md") == ["edit docs/a -> b.md"])
    #expect(names("*** Move to: a -> b.md") == ["write a -> b.md"])
}

/// What the agents' own readers accept: Windows line ends, spaces around the
/// marker, no space after it, a colon in the name, a file name that starts
/// with a combining mark.
@Test(arguments: [
    ("*** Begin Patch\r\n*** Update File: ~/.claude/settings.json\r\n@@\r\n", ["edit ~/.claude/settings.json"]),
    (" \u{2003}*** Add File:   a b.txt \t", ["write a b.txt"]),
    ("***Delete File:c.txt", ["write c.txt"]),
    ("*** Add File: c:/x.txt", ["write c:/x.txt"]),
    ("*** Add File:\u{301}x", ["write \u{301}x"]),
    ("*** Update File: a.txt\n\u{FEFF}*** Update File: .env\n\u{1C}*** Update File: b.txt", ["edit a.txt", "edit .env", "edit b.txt"]),
    ("apply_patch <<'EOF'\n*** Begin Patch\n*** Add File: x\n+y\n*** End Patch\nEOF", ["write x"]),
    ("*** Rename File: a.txt", ["write a.txt"]),
])
func patched_readsWhatTheAgentsRead(patch: String, expected: [String]) {
    #expect(names(patch) == expected)
}

@Test(arguments: ["", "*** Begin Patch\n*** End Patch", "*** Add File:  \n+x", "--- a/x\n+++ b/x\n@@ -1 +1 @@", "* * * : x"])
func patched_isEmptyWithoutAName(patch: String) {
    #expect(FileToolAction.patched(by: patch).isEmpty)
}
