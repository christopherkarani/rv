import Foundation
import Testing

/// macOS /bin/sh is bash 3.2. Under a UTF-8 locale it reads the bytes of a
/// character such as `◆` as part of a variable name, so `$o_bold◆` is an
/// unbound variable and `set -u` stops the installer before it starts. A
/// variable right before a non-ASCII character must be written `${name}`.
@Suite struct InstallScriptLocaleTests {
    private static let script: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("install.sh")

    @Test func noBareVariableRunsIntoANonASCIICharacter() throws {
        let text = try String(contentsOf: Self.script, encoding: .utf8)
        var offenders: [String] = []
        for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let scalars = Array(line.unicodeScalars)
            var at = 0
            while at < scalars.count {
                guard scalars[at] == "$", at + 1 < scalars.count,
                      scalars[at + 1] == "_" || (scalars[at + 1].isASCII && scalars[at + 1].properties.isAlphabetic)
                else { at += 1; continue }
                var end = at + 1
                while end < scalars.count, scalars[end] == "_" || (scalars[end].isASCII && (scalars[end].properties.isAlphabetic || ("0"..."9").contains(scalars[end]))) {
                    end += 1
                }
                if end < scalars.count, !scalars[end].isASCII {
                    offenders.append("install.sh:\(index + 1): \(String(String.UnicodeScalarView(scalars[at...end])))")
                }
                at = end
            }
        }
        #expect(offenders.isEmpty, "write these as ${name}: \(offenders)")
    }
}
