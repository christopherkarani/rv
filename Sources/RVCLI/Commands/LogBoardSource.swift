import Foundation
import RVDomain
import RVHistory
import RVPresentation

/// rvd's decision log as `rv log`'s day board reads it: every call in the
/// window, allowed ones too, each sorted into ran / stopped / kept a copy /
/// would stop, and rv's own proof calls set apart from agents' calls.
enum LogBoardSource {
    /// The calls under `configDirectory` from the last `RVHistory.maxAge`,
    /// or nil when there is no decision log to read.
    static func activity(
        configDirectory: URL, home: HomePath?, now: Date, observing: Bool
    ) -> [LogActivity]? {
        guard DecisionLog.isEnabled(inConfigDirectory: configDirectory) else { return nil }
        let log = DecisionLog(configDirectory: configDirectory)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: log.directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return nil }
        let records = log.records(since: now.addingTimeInterval(-RVHistory.maxAge), now: now)
        // A week holds thousands of rows but a few dozen folders: each is
        // redacted once (20 Dec: 3 s of a 6,000-row read went here).
        var folders: [String: String] = [:]
        for cwd in Set(records.compactMap(\.cwd)) { folders[cwd] = DecisionRedaction.path(cwd, home: home) }
        return records.map { activity($0, home: home, observing: observing, folders: folders) }
    }

    /// One decision row as a call. A would-stop that guarding would have
    /// asked about ran after a copy while guarding (rv undo takes it back),
    /// the same reading rv term gives it; in observe mode it is a would-stop.
    /// Lean cuts and judge notes ran with nothing to say.
    static func activity(
        _ record: DecisionRecord, home: HomePath?, observing: Bool, folders: [String: String] = [:]
    ) -> LogActivity {
        let kind: LogActivity.Kind
        let rule: String?
        switch (record.verdict, record.wouldBe) {
        case (.denied, _), (.refused, _):
            kind = .stopped
            rule = record.rule
        case (.allowed, let wouldBe?) where wouldBe.verdict != .allowed && wouldBe.lean != true
            && wouldBe.rule.hasPrefix(PackID.coreJudge.rawValue + ":") == false:
            kind = wouldBe.ask && observing == false ? .copied : .wouldStop
            rule = wouldBe.rule
        case (.allowed, _):
            kind = .ran
            rule = nil
        }
        let command: String?
        if kind == .ran {
            // A plain run shows only as its program (`git ×12`): no need to
            // redact what is never printed, which is most of the log.
            command = LogBoard.program(record.command)
        } else if let text = record.command, text.isEmpty == false {
            // Redacted when printed (`LogBoardRenderer.shown`): a week can
            // hold a thousand would-stops and only a few are shown.
            command = text
        } else if let path = record.path, path.isEmpty == false {
            command = record.tool.rawValue + " " + DecisionRedaction.path(path, home: home)
        } else {
            command = nil
        }
        return LogActivity(
            time: record.time,
            agent: record.host.rawValue,
            session: record.session,
            cwd: record.cwd.map { folders[$0] ?? DecisionRedaction.path($0, home: home) },
            command: command,
            kind: kind,
            rule: rule,
            origin: isRVCheck(record) ? .rvCheck : .agent
        )
    }

    /// rv doctor's timing probe (tagged) and the install/doctor proof call
    /// (`HookProof`: a `rv-proof-` session), and doctor's older untagged
    /// `rv-doctor` speed rows, as rv term counts them.
    static func isRVCheck(_ record: DecisionRecord) -> Bool {
        if record.tag == DecisionRecord.doctorTag || record.command == "echo rv-doctor-speed-check" { return true }
        guard let session = record.session else { return false }
        return session.hasPrefix(HookProof.sessionPrefix) || session.hasPrefix("rv-doctor")
    }
}
