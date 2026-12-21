import Foundation
import RVHistory
import Testing
import RVDomain

/// rv doctor's probe rows carry `tag: doctor`; nothing else is a tag.
struct DecisionRecordTagTests {
    @Test func onlyTheDoctorTagIsRead() throws {
        let row = DecisionRecord(
            time: Date(timeIntervalSince1970: 0), verdict: .allowed, host: .hook(.claude), tool: .bash,
            command: "echo rv-doctor-speed-check", tag: DecisionRecord.doctorTag)
        let data = try JSONEncoder().encode(row)
        #expect(try JSONDecoder().decode(DecisionRecord.self, from: data).tag == "doctor")
        let forged = String(decoding: data, as: UTF8.self).replacingOccurrences(of: #""doctor""#, with: #""hidden""#)
        #expect(try JSONDecoder().decode(DecisionRecord.self, from: Data(forged.utf8)).tag == nil)
        var plain = row
        plain.tag = nil
        let untagged = try JSONEncoder().encode(plain)
        #expect(String(decoding: untagged, as: UTF8.self).contains("tag") == false)
    }
}
