import Foundation
import Testing
import RVDomain

@Suite("UserRecord")
struct UserRecordTests {
    @Test func currentUserByNameAndByUIDAgree() throws {
        let name = NSUserName()
        let home = try #require(FileManager.default.homeDirectory(forUser: name)).path
        let byName = try #require(UserRecord(named: name))
        #expect(byName.home == home)
        #expect(byName.uid == UInt32(getuid()) || name != NSUserName())
        #expect(UserRecord(uid: byName.uid) == byName)
    }

    @Test func rootIsUIDZero() throws {
        let root = try #require(UserRecord(named: "root"))
        #expect(root.uid == 0)
        #expect(UserRecord(uid: 0)?.home == root.home)
    }

    @Test func unknownAccountsAreNil() {
        #expect(UserRecord(named: "no-such-user-rv-test") == nil)
        #expect(UserRecord(named: "") == nil)
        #expect(UserRecord(uid: 4_000_000_000) == nil)
    }
}
