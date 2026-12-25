import Foundation
import Testing
@testable import RVPresentation
import RVDomain

private let resetHardRule = RuleID(pack: .coreGit, pattern: "reset-hard")

private func sampleRow(
    command: String = "git reset --hard",
    count: Int = 1,
    showsCommand: Bool = false
) -> ScanFindingRow {
    scanFindingRow(
        host: .claude,
        sessionID: "sess-1",
        sourcePath: "/tmp/fixture/session.jsonl",
        occurredAt: Date(timeIntervalSince1970: 1_724_000_000),
        ruleID: resetHardRule,
        matchingView: MatchingView(command),
        count: count,
        lastSeen: Date(timeIntervalSince1970: 1_724_100_000),
        showsCommand: showsCommand
    )
}

@Test func redactMatchingView_firstTokenAndEllipsis() {
    #expect(redactMatchingView(MatchingView("git reset --hard")) == "git …")
    #expect(redactMatchingView(MatchingView("git")) == "git")
    #expect(redactMatchingView(MatchingView("")) == "[redacted]")
    #expect(redactMatchingView(MatchingView("   ")) == "[redacted]")
}

@Test func scanFindingRow_redactsByDefault() {
    let row = sampleRow()
    #expect(row.ruleLabel == "core.git:reset-hard")
    #expect(row.packID == row.ruleID.pack)
    #expect(row.packID == .coreGit)
    #expect(row.commandDisplay == "git …")
    #expect(row.host == .claude)
    #expect(row.count == 1)
}

@Test func scanFindingRow_showCommandUsesMatchingView() {
    let row = sampleRow(showsCommand: true)
    #expect(row.commandDisplay == "git reset --hard")
}

@Test func scanViewModel_summarySaysHowManyOldFilesWereLeftUnread() {
    var vm = ScanViewModel(rows: [sampleRow()], filesScanned: 12, eventsExtracted: 40)
    #expect(vm.summary == "12 files scanned, 40 events, 1 finding")
    vm.olderFilesSkipped = 1
    #expect(vm.summary == "12 files scanned, 40 events, 1 finding, 1 older file skipped")
    vm.olderFilesSkipped = 9
    #expect(vm.summary == "12 files scanned, 40 events, 1 finding, 9 older files skipped")
}
