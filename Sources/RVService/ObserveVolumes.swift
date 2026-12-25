import Foundation
import RVDomain
import RVEngine
import RVPolicy

/// The commands that delete or shrink a volume (`zfs destroy`, `lvremove`:
/// `DiskRuleClass.volumeLoss`), which observe stops as it does a disk wipe.
///
/// A line can write such a command down without running it: a commit message, a
/// note, a script for later. The floor reads every line of a heredoc as a
/// command, which is right for a disk wipe and wrong for these everyday words.
/// So a heredoc's text is taken out of the line, and each command in it that
/// loses a volume is put back as the only one there: if guarding stops that
/// line (`sudo bash <<EOF`), the command runs, and if not (`cat > notes.md
/// <<EOF`) it is only written. What guarding lets run on its own, observe lets
/// run beside another stop.
struct ObserveVolumes {
    /// The whole command `withoutMessageText`, which `onlyNamesProgram` reads.
    let line: String
    /// Guarding found nothing in the line, so only what a shell reads from its
    /// input is new to it (`timeout 60 bash - <<EOF`, a program rv calls unread).
    var allowed = false
    let verdict: (ShellCommand) -> EvaluationResult
    let inTime: () -> Bool

    enum Search {
        case none
        /// A command that loses a volume, and guarding's verdict for it.
        case found(EvaluationResult)
        /// The budget ran out, or the text nests too deep to read.
        case tooLong
    }

    /// A lost volume behind another stop, in `line`.
    func search() -> Search {
        switch losses(in: line, depth: 0) {
        case nil: .tooLong
        case let losses?: losses.first.map { .found($0.verdict) } ?? .none
        }
    }

    private struct Loss {
        var command: String
        var verdict: EvaluationResult
    }

    /// The commands of `text`, read as shell, that lose a volume. nil: the
    /// budget ran out, or one of the nine is named four texts deep.
    private func losses(in text: String, depth: Int) -> [Loss]? {
        guard Self.mayName(text) else { return [] }
        guard depth < 4 else { return nil }
        var text = withoutComments(text)
        var parsed = ShellSyntax.parse(text)
        // Text the shells may split differently: any line may be a command.
        func isReadable() -> Bool { parsed.ambiguous == false && parsed.unresolved.contains { $0.site == .limit } == false }
        var found: [Loss] = []
        if isReadable() {
            let files = Self.outputFiles(text, parsed.script)
            // What stands in the name runs first: `> ~/$(date +%F).log`.
            for file in files where file.contains("$(") || file.contains("`") {
                guard inTime(), let inner = losses(in: ": " + file, depth: depth + 1) else { return nil }
                found += inner
            }
            // Nothing else on the line can run what one command alone writes.
            let alone = Self.isOneCommand(parsed.script) ? LeanStops.withoutOutputRedirects(text) : nil
            text = alone?.trimmingCharacters(in: .whitespaces) ?? Self.moving(files, in: text)
            parsed = ShellSyntax.parse(text)
        }
        let readable = isReadable()
        let heredocs = readable ? Self.heredocs(text, parsed.script) : []
        for script in readable ? Self.pipelines(in: parsed.script).flatMap(\.shellInputs) : [] {
            guard inTime(), let inner = losses(in: script, depth: depth + 1) else { return nil }
            found += inner
        }
        if allowed, depth == 0 { return found }
        let bare = Self.taking(heredocs.map(\.span), outOf: text)
        guard let commands = ObserveFloor.catastropheSegments(ShellCommand(rawValue: bare), inTime: inTime) else { return nil }
        for written in [bare] + commands where Self.mayName(written) {
            // A payload has redirects of its own: `bash -c 'lvremove … > ~/a.log'`.
            let command = written == bare ? bare : Self.moving(Self.outputFiles(written, ShellSyntax.parse(written).script), in: written)
            let read = verdict(ShellCommand(rawValue: command))
            if isLost(read) {
                found.append(Loss(command: command, verdict: read))
                continue
            }
            for word in ObserveFloor.shellWords(command, read) {
                guard inTime(), let inner = losses(in: word, depth: depth + 1) else { return nil }
                found += inner
            }
        }
        for heredoc in heredocs where Self.mayName(heredoc.body) {
            // The shell runs what stands in `$(…)`, wherever the text goes.
            if heredoc.expands {
                guard inTime(), let inner = losses(in: heredocSubstitutionLines(heredoc.body), depth: depth + 1) else { return nil }
                found += inner
            }
            // The packs read the first heredoc of a line as text, and any other
            // as commands (`cat > up.sh <<EOF`, then `cat > down.sh <<EOF`).
            if heredocs.count > 1, isOnlyWritten(heredoc, of: heredocs, in: text, parsed.script) { continue }
            guard let loss = run(heredoc, in: text, depth: depth) else { return nil }
            found += loss
        }
        return found
    }

    /// Whether a command on the line itself writes `heredoc` down, and nothing in
    /// `text` can run the file: the packs see no command that does, and the line
    /// names it again only where it is read or made executable.
    private func isOnlyWritten(
        _ heredoc: Heredoc, of heredocs: [Heredoc], in text: String, _ script: ShellSyntax.Script
    ) -> Bool {
        guard let writer = heredoc.writer else { return false }
        let others = heredocs.filter { $0.span != heredoc.span }.map(\.body)
        let after = ([Self.taking(heredocs.map(\.span), outOf: text)] + others).joined(separator: "\n")
        guard runsWrittenFile(header: writer.text, after: after) == false else { return false }
        let utf8 = Array(text.utf8)
        func named(_ text: String) -> Bool { writer.files.contains { text.contains($0) } }
        return others.contains(where: named) == false && Self.pipelines(in: script).allSatisfy { pipeline in
            pipeline.commands.allSatisfy { command in
                let span = command.span.utf8
                guard writer.starts.contains(span.lowerBound) == false, named(String(decoding: utf8[span], as: UTF8.self)) else { return true }
                guard pipeline.commands.count == 1 else { return false }
                // The commands of a group or a loop are pipelines of their own.
                guard case .simple(let simple) = command else { return command.redirects.isEmpty }
                let words = simple.words.map { $0.staticText ?? "$" }
                return (words.first == "chmod" || readsItsWords(words)) && Self.outputs(of: command).allSatisfy { $0.staticText == "/dev/null" }
            }
        }
    }

    /// The loss in the body of `heredoc`, if guarding stops one there: at most
    /// one, the line that holds it. nil: as `losses`. A heredoc in another is no
    /// command line of its own, so there only one plainly written down is let go.
    private func run(_ heredoc: Heredoc, in text: String, depth: Int) -> [Loss]? {
        for place in [quiet(text, around: heredoc.span)] + heredoc.places {
            guard inTime() else { return nil }
            func read(_ body: String) -> EvaluationResult { verdict(ShellCommand(rawValue: place.holding(body))) }
            let probe = read(Self.anyLoss)
            // The packs, which read before the file rules, saw nothing run `anyLoss`.
            let isWritten = Self.isAllowedOrWrites(probe.decision)
            if heredoc.writes, isWritten { return [] }
            if isLost(probe) == false, Self.runs(probe.decision) == false {
                // Stopped for another part of the line, not for the volume?
                guard Self.runs(read("true").decision) else { continue }
            }
            // On a line of its own, what guarding lets run needs no reading.
            let isRead = isWritten == false || depth > 0
            guard let inner = isRead ? losses(in: heredoc.body, depth: depth + 1) : [] else { return nil }
            if let first = inner.first {
                let lost = inner.map(\.command).joined(separator: "\n")
                let alone = read(lost)
                if alone.decision == .allow {
                    if depth > 0 { return [Loss(command: place.holding(lost), verdict: first.verdict)] }
                } else if Self.runs(alone.decision) == false || runsUnread(lost, in: place) {
                    // Not `alone` where that names a write beside the volume.
                    return [Loss(command: place.holding(lost), verdict: isLost(alone) ? alone : first.verdict)]
                }
            }
            // A program of another language (`python3 - <<EOF`) has no shell
            // commands to find: its body as written.
            let whole = read(heredoc.body)
            return isLost(whole) ? [Loss(command: place.holding(heredoc.body), verdict: whole)] : []
        }
        return []
    }

    /// A command guarding stops wherever something may run it.
    private static let anyLoss = "zfs destroy -r pool/any"

    /// Whether a line with this verdict can run while rv guards: what rv cannot
    /// read, or a write outside the project, runs when nothing else in it stops
    /// (`LeanStops`).
    private static func runs(_ decision: Decision) -> Bool {
        guard case .deny(let deny) = decision else { return decision == .allow || LeanStops.isUnread(decision) }
        return ObserveFloor.isWatchedClass(deny.ruleID)
    }

    /// Whether guarding lets the line run, or stops it only for a file it writes
    /// (`cat > ~/notes.md`), which it does once no pack rule matched.
    private static func isAllowedOrWrites(_ decision: Decision) -> Bool {
        guard case .deny(let deny) = decision else { return decision == .allow }
        return LeanStops.isWriteRule(deny.ruleID)
    }

    /// Whether guarding stops `lost` in such a line: for a shell part of it, or
    /// on the scan of its text (`LeanStops.cantCheckCopies`).
    private func runsUnread(_ lost: String, in place: Place) -> Bool {
        let line = place.holding(lost)
        for view in [LeanStops.segmentsView(line), maskNonExecutingHeredocBodies(line)] {
            guard let parts = ObserveFloor.catastropheSegments(ShellCommand(rawValue: view), inTime: inTime) else { return true }
            if parts.contains(where: { isLost(verdict(ShellCommand(rawValue: $0))) }) { return true }
        }
        return HardStopScan.hit(in: lost) != nil
    }

    private struct Heredoc {
        /// Where the body stands, its delimiter line left out.
        var span: Range<Int>
        var body: String
        /// The pipelines around the heredoc, the widest first, each with all
        /// that follows it and alone.
        var places: [Place]
        /// Read by one command that runs none of it (`cat > notes.md`, `tee`).
        var writes: Bool
        /// What writes the body to files, when that is a command of the line
        /// itself, not of a group or a loop, whose output may go to a shell.
        var writer: Writer?
        /// The delimiter is not quoted, so the shell reads the body first.
        var expands: Bool
    }

    private struct Writer {
        /// Where it starts, and the commands it is piped on to.
        var starts: Set<Int>
        /// A command that writes the same files, as `runsWrittenFile` reads one.
        var text: String
        /// The names of the files it writes, without their folders.
        var files: [String]
    }

    private struct Place: Hashable {
        var before: String
        var after: String

        func holding(_ body: String) -> String {
            before + body + (body.hasSuffix("\n") ? "" : "\n") + after
        }
    }

    /// The whole of `text` around the heredoc body at `span`, with `true` for
    /// each command guarding stops, those in other heredocs too. So `cat > x.sh
    /// <<EOF && git reset --hard`, then `sh x.sh`, shows what runs the body.
    private func quiet(_ text: String, around span: Range<Int>) -> Place {
        let (utf8, edits) = (Array(text.utf8), quieting(text, except: [span], depth: 0))
        return Place(
            before: Self.applying(edits, to: utf8, in: 0..<span.lowerBound),
            after: Self.applying(edits, to: utf8, in: span.upperBound..<utf8.count))
    }

    private struct Edit {
        var range: Range<Int>
        var text: String
    }

    /// `utf8` within `bounds`, with every one of `edits` that lies in it made: of
    /// two that overlap, the one that starts first, or else the longer.
    private static func applying(_ edits: [Edit], to utf8: [UInt8], in bounds: Range<Int>) -> String {
        var out: [UInt8] = []
        var next = bounds.lowerBound
        let ordered = edits.sorted { ($0.range.lowerBound, $1.range.upperBound) < ($1.range.lowerBound, $0.range.upperBound) }
        for edit in ordered where edit.range.lowerBound >= next && edit.range.upperBound <= bounds.upperBound {
            out += utf8[next..<edit.range.lowerBound] + Array(edit.text.utf8)
            next = edit.range.upperBound
        }
        return String(decoding: out + utf8[next..<bounds.upperBound], as: UTF8.self)
    }

    /// The edits that leave only what guarding lets run in `text`, the heredoc
    /// bodies at `spans` left as they are.
    private func quieting(_ text: String, except spans: [Range<Int>], depth: Int) -> [Edit] {
        let (utf8, script) = (Array(text.utf8), ShellSyntax.parse(text).script)
        var edits: [Edit] = []
        for heredoc in Self.heredocs(text, script) where spans.contains(heredoc.span) == false {
            // A body that is no shell text, or nests too deep, is left out.
            let body = String(decoding: utf8[heredoc.span], as: UTF8.self)
            let stops = depth < 3 ? quieting(body, except: [], depth: depth + 1) : [Edit(range: 0..<body.utf8.count, text: "")]
            edits += stops.map { Edit(range: heredoc.span.lowerBound + $0.range.lowerBound..<heredoc.span.lowerBound + $0.range.upperBound, text: $0.text) }
        }
        for command in Self.pipelines(in: script).flatMap(\.commands) {
            guard case .simple(let simple) = command, simple.redirects.contains(where: { $0.heredoc != nil }) == false else { continue }
            let range = simple.span.utf8
            let alone = verdict(ShellCommand(rawValue: String(decoding: utf8[range], as: UTF8.self)))
            if Self.runs(alone.decision) == false { edits.append(Edit(range: range, text: rest(of: simple, depth: depth))) }
        }
        return edits
    }

    /// `true` for `simple`, a command guarding stops. With what its
    /// substitutions run, and the command itself where only one of those stops:
    /// `echo $(git reset --hard; sh x.sh)` still runs `x.sh`.
    private func rest(of simple: ShellSyntax.SimpleCommand, depth: Int) -> String {
        let inner = ShellSyntax.Command.simple(simple).innerScripts.map { ShellSyntax.render($0) }
        guard inner.isEmpty == false, depth < 3, inner.contains(where: { $0.contains("\n") }) == false else { return "true" }
        let words = ShellSyntax.SimpleCommand(words: simple.words, span: simple.span)
        let own = ShellSyntax.render(.init(lists: [.init(first: .init(commands: [.simple(words)]))])) { word in
            word.staticText == nil ? "rv-word" : nil
        }
        let ownRest = Self.runs(verdict(ShellCommand(rawValue: own)).decision) ? own : "true"
        let innerRest = inner.map { text in
            let utf8 = Array(text.utf8)
            return Self.applying(quieting(text, except: [], depth: depth + 1), to: utf8, in: 0..<utf8.count)
        }
        return ([ownRest] + innerRest).joined(separator: "; ")
    }

    /// Whether `script` is one simple command that reads no heredoc.
    private static func isOneCommand(_ script: ShellSyntax.Script) -> Bool {
        let commands = script.topLevelCommands
        guard commands.count == 1, case .simple(let only) = commands[0] else { return false }
        return only.redirects.contains { $0.heredoc != nil } == false
    }

    /// The files outside the project and the temp folder that `text` writes its
    /// output to, as written, the longest first.
    private static func outputFiles(_ text: String, _ script: ShellSyntax.Script) -> [String] {
        let utf8 = Array(text.utf8)
        let files = pipelines(in: script).flatMap(\.commands).flatMap(outputs).map { String(decoding: utf8[$0.span.utf8], as: UTF8.self) }
        return Set(files).filter { file in
            let bare = file.drop { "\"'".contains($0) }
            if file.contains("$(") || file.contains("`") { return true }
            return bare.count > 2 && "~$/".contains(bare.first ?? " ") && bare.hasPrefix("/dev/") == false && bare.hasPrefix("/tmp/") == false
        }.sorted { ($0.count, $0) > ($1.count, $1) }
    }

    /// `text` with `files` moved to a temp folder, wherever it names them: `cat >
    /// ~/x.sh <<EOF`, then `sh ~/x.sh`. A file in the home or a system folder is
    /// a stop of its own, which hides the command before it (`sudo lvremove -f
    /// vg0/x > ~/out.log`).
    private static func moving(_ files: [String], in text: String) -> String {
        files.enumerated().reduce(text) { text, file in
            let name = String(file.element.split(separator: "/").last ?? "").filter { $0.isLetter || $0.isNumber || ".-_".contains($0) }
            return text.replacing(file.element, with: "/tmp/rv-moved-\(file.offset)/\(name)")
        }
    }

    /// The files `command` itself writes its output to.
    private static func outputs(of command: ShellSyntax.Command) -> [ShellSyntax.Word] {
        let writes: Set<ShellSyntax.RedirectOp> = [.output, .append, .clobber, .readWrite, .outputAndError, .appendOutputAndError]
        return command.redirects.filter { writes.contains($0.op) }.compactMap(\.target)
    }

    private static func heredocs(_ text: String, _ script: ShellSyntax.Script) -> [Heredoc] {
        let utf8 = Array(text.utf8)
        func string(_ range: Range<Int>) -> String { String(decoding: utf8[range], as: UTF8.self) }
        let topLevel = Set(script.lists.flatMap(\.pipelines).compactMap { $0.commands.first?.span.utf8.lowerBound })
        var found: [Range<Int>: Heredoc] = [:]
        for pipeline in pipelines(in: script) {
            guard let start = pipeline.commands.first?.span.utf8.lowerBound,
                  let end = pipeline.commands.last?.span.utf8.upperBound else { continue }
            for command in pipeline.commands {
                for heredoc in command.redirects.compactMap(\.heredoc) {
                    guard let span = heredoc.bodySpan?.utf8, start < span.lowerBound, span.upperBound <= utf8.count else { continue }
                    var places = [Place(before: string(start..<span.lowerBound), after: string(span.upperBound..<utf8.count))]
                    if end < span.lowerBound { places.append(Place(before: string(start..<end) + "\n", after: heredoc.delimiter + "\n")) }
                    var writes = false
                    if case .simple(let reader) = command, pipeline.commands.count == 1 {
                        let words = reader.words.map { $0.staticText ?? "$" }
                        writes = readsItsWords(words) || teeFiles(reader.words) != nil
                    }
                    let writer = topLevel.contains(start) ? Self.writer(pipeline, in: utf8) : nil
                    found[span] = Heredoc(
                        span: span, body: heredoc.body, places: places, writes: writes,
                        writer: writer, expands: heredoc.quoted == false)
                }
            }
        }
        return found.values.sorted { $0.span.lowerBound < $1.span.lowerBound }
    }

    /// `cat > notes.md`, `cat | tee notes.md`: `pipeline`, when none of its
    /// commands runs what it reads.
    private static func writer(_ pipeline: ShellSyntax.Pipeline, in utf8: [UInt8]) -> Writer? {
        var files: [ShellSyntax.Word] = []
        for command in pipeline.commands {
            guard case .simple(var simple) = command else { return nil }
            files += outputs(of: command)
            if let named = teeFiles(simple.words) { files += named }
            else if readsItsWords(simple.words.map { $0.staticText ?? "$" }) == false { return nil }
            // `tee >(sh)` runs it. `tee "$(date +%F).md"` only makes a name.
            simple.redirects.removeAll { $0.heredoc != nil }
            let inner = ShellSyntax.Command.simple(simple).substitutionBodies.flatMap(pipelines).flatMap(\.commands)
            guard inner.allSatisfy(makesName) else { return nil }
        }
        let names = files.flatMap { names(of: $0, written: String(decoding: utf8[$0.span.utf8], as: UTF8.self)) }
        return Writer(
            starts: Set(pipeline.commands.map(\.span.utf8.lowerBound)),
            text: (["cat"] + names.map { "> " + ShellSyntax.quoted($0) }).joined(separator: " "), files: names)
    }

    /// Whether `command` prints a word and runs nothing it reads.
    private static func makesName(_ command: ShellSyntax.Command) -> Bool {
        guard case .simple(let simple) = command, let program = simple.words.first?.staticText else { return false }
        return ["basename", "cut", "date", "dirname", "echo", "git", "hostname", "mktemp", "printf", "pwd", "tr", "uname", "whoami"].contains(program)
    }

    /// The names a later command could give `file`, without its folder: as
    /// written, and with each variable's braces put on or left out.
    private static func names(of file: ShellSyntax.Word, written: String) -> [String] {
        if let name = file.staticText ?? file.dynamicPathBasename { return [name.split(separator: "/").last.map(String.init) ?? name] }
        let name = written.filter { $0 != "\"" }.split(separator: "/").last.map(String.init) ?? written
        let bare = name.replacing(#/\$\{(\w+)\}/#) { "$\($0.output.1)" }
        return [bare, bare.replacing(#/\$(\w+)/#) { "${\($0.output.1)}" }]
    }

    /// The files `tee` or `sudo tee` writes. nil: another command.
    private static func teeFiles(_ words: [ShellSyntax.Word]) -> [ShellSyntax.Word]? {
        let texts = words.map(\.staticText)
        guard texts.first == "tee" || texts.starts(with: ["sudo", "tee"]) else { return nil }
        return words.dropFirst(texts.first == "tee" ? 1 : 2).filter { $0.staticText?.hasPrefix("-") != true }
    }

    private static func taking(_ spans: [Range<Int>], outOf text: String) -> String {
        guard spans.isEmpty == false else { return text }
        var utf8 = Array(text.utf8)
        for span in spans.reversed() { utf8.removeSubrange(span) }
        return String(decoding: utf8, as: UTF8.self)
    }

    /// Every pipeline of `script`, those in groups, loops and `$(…)` too.
    private static func pipelines(in script: ShellSyntax.Script) -> [ShellSyntax.Pipeline] {
        script.lists.flatMap(\.pipelines).flatMap { [$0] + $0.commands.flatMap(\.innerScripts).flatMap(pipelines) }
    }

    /// Whether a rule for a lost volume could match in `text`: a long note
    /// without one of these names is not read again.
    private static func mayName(_ text: String) -> Bool {
        if text.contains("$'") { return true }
        let bare = text.contains { "\\'\"".contains($0) } ? text.filter { "\\'\"".contains($0) == false } : text
        return ["zfs", "btrfs", "pvremove", "vgremove", "lvremove", "lvreduce", "lvresize", "mdadm", "dmsetup"].contains { bare.contains($0) }
    }

    /// Whether `result`, the verdict for a part of `line`, stops a command that
    /// loses a volume, not one that only names the program (`rg lvremove`). The
    /// whole line says which: `grep lvremove a.sh > x.sh; sh x.sh` runs it.
    func isLost(_ result: EvaluationResult) -> Bool {
        guard case .deny(let deny) = result.decision, DiskRuleClass.of(deny.ruleID) == .volumeLoss else { return false }
        return Self.onlyNames(deny.ruleID, in: line) == false
    }

    /// Whether `ruleID` stops `line` for the name of its program alone.
    static func onlyNames(_ ruleID: RuleID, in line: String) -> Bool {
        bareNameRules.contains(ruleID) && onlyNamesProgram(ruleID.pattern, in: line)
    }

    /// The rules that match their program's name anywhere in the text, so a
    /// branch or a search with it hits them too.
    private static let bareNameRules: Set<RuleID> = Set(["pvremove", "vgremove", "lvremove", "lvreduce"].map {
        RuleID(pack: .systemDisk, pattern: $0)
    })
}
