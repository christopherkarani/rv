import Foundation
@testable import RVEngine
import RVDomain
import Testing

struct ZZSelfProbeTests {
    @Test func probe() throws {
        guard let path = ProcessInfo.processInfo.environment["RV_SP_CASES"] else { return }
        let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as! [String]
        var out = ""
        for raw in rows {
            let launched = followingFindExec(launchedCommandHeads(selfProtectionLaunchView(raw)))
            out += "=== \(raw.prefix(80))\n"
            for l in launched {
                out += "  head=\(l.head) argv=\(l.guardArgv.prefix(6)) stdin=\(readsProgramFromStdin(l)) past=\(scriptReachesPastItself(l)) plainPy=\(isPlainPythonStdinReader(l))\n"
            }
            out += "  shellOnStdin=\(startsShellOnStdin(raw)) sole=\(soleQuotedHeredocProgram(raw) != nil) quoted=\(quotedHeredocProgram(raw) != nil)\n"
            if let p = soleQuotedHeredocProgram(raw) { out += "  mayRun=\(pythonMayRunCode(p))\n" }
            out += "  carries=\(carriesWeakeningRV(raw)) wrapped=\(carriesWrappedBareRV(raw)) weakens=\(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: raw)))\n"
        }
        try out.write(toFile: path + ".out.txt", atomically: true, encoding: .utf8)
    }
}
