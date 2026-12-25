import Foundation
import RVDomain
import Testing
@testable import RVIsolation

// Which values each wire field may hold. The rows were recorded from the
// codec that spelled every field by hand, before payload structs became the
// wire format, so a limit that moves or disappears fails here.

private struct FieldRow: Sendable, CustomTestStringConvertible {
    var key: String
    /// The op whose frame carries the field.
    var op = "ping"
    var accepted: [String]
    var refused: [String]
    var testDescription: String { key }

    static let text = ["7", #""a\u0000b""#]
    static let id = #""6F9619FF-8B86-D011-B42D-00C04FC964FF""#
    static func quoted(_ count: Int) -> String { "\"" + String(repeating: "a", count: count) + "\"" }
    static func list(_ item: String, _ count: Int) -> String {
        "[" + Array(repeating: item, count: count).joined(separator: ",") + "]"
    }
    static func bounded(_ key: String, bytes: Int) -> FieldRow {
        FieldRow(key: key, accepted: ["null", #""""#, quoted(bytes)], refused: text + [quoted(bytes + 1)])
    }
    static func identifier(_ key: String) -> FieldRow {
        FieldRow(key: key, accepted: ["null", id], refused: ["5", #""nope""#, #""""#])
    }
    static func flag(_ key: String) -> FieldRow {
        FieldRow(key: key, accepted: ["null", "true", "false"], refused: ["1", #""true""#])
    }
    static func number(_ key: String, _ range: ClosedRange<Int>) -> FieldRow {
        FieldRow(
            key: key, accepted: ["null", "\(range.lowerBound)", "\(range.upperBound)"],
            refused: ["\(range.lowerBound - 1)", "\(range.upperBound + 1)", "1.5", #""3""#])
    }
}

private let runtimeFact = #""runtime":\#(FieldRow.id),"running":true"#

private let fieldRows: [FieldRow] = [
    .identifier("id"), .identifier("token"), .identifier("runtime"), .identifier("workspace"),
    .identifier("host"), .identifier("batch"),
    .flag("ok"), .flag("running"), .flag("truncated"), .flag("terminal"), .flag("input"), .flag("created"),
    .bounded("executable", bytes: 1_024), .bounded("hook", bytes: 32), .bounded("error", bytes: 64),
    .bounded("detail", bytes: 256), .bounded("phase", bytes: 32), .bounded("project", bytes: 1_024),
    .number("rows", 1...512), .number("cols", 1...512), .number("attached", 0...32),
    .number("replayLength", 0...TerminalStreamLimits.replayBytes),
    FieldRow(key: "sequence", accepted: ["null", "0", "9223372036854775807"], refused: ["-1", "9223372036854775808"]),
    FieldRow(key: "exit", accepted: ["null", "-1", "2147483647"], refused: ["2147483648", #""0""#]),
    FieldRow(
        key: "timeout", op: "launchRuntime",
        accepted: ["null", "\(RuntimeProcessLimits.timeoutSecondsRange.lowerBound)", "\(RuntimeProcessLimits.timeoutSecondsRange.upperBound)"],
        refused: ["0", "-1", "\(RuntimeProcessLimits.timeoutSecondsRange.upperBound + 1)", #""60""#]),
    FieldRow(
        key: "timedOutAfter", op: "runtimeExited",
        accepted: ["null", "\(RuntimeProcessLimits.timeoutSecondsRange.upperBound)"],
        refused: ["0", "\(RuntimeProcessLimits.timeoutSecondsRange.upperBound + 1)"]),
    // A deadline never rides an op that would ignore it.
    FieldRow(key: "timeout", op: "ensureTerminalRuntime", accepted: ["null"], refused: ["60"]),
    FieldRow(key: "timedOutAfter", op: "launchRuntime", accepted: ["null"], refused: ["60"]),
    FieldRow(key: "io", accepted: ["null", #""discard""#, #""terminal""#], refused: [#""""#, #""pipe""#, "1"]),
    FieldRow(key: "bytes", accepted: ["null", #""""#, #""aGk=""#], refused: [#""not base64!""#, "1"]),
    FieldRow(
        key: "resourceProfileID", accepted: ["null", #""rust.dev-1_x""#, FieldRow.quoted(64)],
        refused: [#""""#, #""a b""#, #""a/b""#, FieldRow.quoted(65)]),
    FieldRow(key: "agentDefinitionID", accepted: ["null", #""codex""#], refused: [#""""#, #""../x""#, "7"]),
    FieldRow(
        key: "customDefinitionDigest", accepted: ["null", FieldRow.quoted(64)],
        refused: [FieldRow.quoted(63), "\"" + String(repeating: "A", count: 64) + "\"", #""""#]),
    FieldRow(
        key: "arguments",
        accepted: ["null", "[]", FieldRow.list(#""a""#, 64), "[" + FieldRow.quoted(8_192) + "]"],
        refused: [FieldRow.list(#""a""#, 65), "[" + FieldRow.quoted(8_193) + "]", #"["a\u0000"]"#, "[1]"]),
    FieldRow(
        key: "features", accepted: ["null", "[]", FieldRow.list(FieldRow.quoted(64), 32)],
        refused: [FieldRow.list(#""f""#, 33), "[" + FieldRow.quoted(65) + "]"]),
    FieldRow(
        key: "microvm", op: "launchRuntime", accepted: ["null", #"{"image":"rv"}"#],
        refused: ["{}", #"{"image":"-x"}"#, #"{"image":"rv","extra":1}"#]),
    FieldRow(key: "agentCage", op: "launchRuntime", accepted: ["null", "true", "false"], refused: ["1", #""yes""#]),
    // A wall never rides an op that would ignore it.
    FieldRow(key: "agentCage", op: "ensureTerminalRuntime", accepted: ["null"], refused: ["true", "false"]),
    FieldRow(
        key: "runtimes",
        accepted: [
            "null", "[]", FieldRow.list("{\(runtimeFact)}", 64),
            #"[{\#(runtimeFact),"terminal":true,"rows":24,"cols":80,"input":true,"hook":"codex"}]"#,
        ],
        refused: [
            FieldRow.list("{\(runtimeFact)}", 65), #"[{"running":true}]"#, "[{\(runtimeFact),\"rows\":0}]",
            "[{\(runtimeFact),\"cols\":513}]", "[{\(runtimeFact),\"created\":true}]",
            "[{\(runtimeFact),\"hook\":\(FieldRow.quoted(33))}]",
        ]),
    FieldRow(key: "unknownKey", accepted: [], refused: ["null", "1"]),
]

@Test(arguments: fieldRows)
private func controlFieldHoldsOnlyItsRecordedValues(_ row: FieldRow) {
    func isFrame(_ value: String) -> [Bool] {
        let data = Data(#"{"v":1,"op":"\#(row.op)","\#(row.key)":\#(value)}"#.utf8)
        var request = false
        var response = false
        if case .frame = WorkspaceControlCodec.decodeRequest(data) { request = true }
        if case .frame = WorkspaceControlCodec.decodeResponse(data) { response = true }
        return [request, response]
    }
    for value in row.accepted {
        #expect(isFrame(value) == [true, true], "\(row.key) = \(value.prefix(80))")
    }
    for value in row.refused {
        #expect(isFrame(value) == [false, false], "\(row.key) = \(value.prefix(80))")
    }
}
