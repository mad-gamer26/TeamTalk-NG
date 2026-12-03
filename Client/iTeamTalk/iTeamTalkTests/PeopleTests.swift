import XCTest
@testable import TeamTalk_NG

final class PeopleTests: XCTestCase {
    /// Move user, then Move users here.
    func testMoveUsers() throws {
        let admin = try TestClient("admin"), bob = try TestClient("bob"), alice = try TestClient("alice")
        let there = try admin.makeChannel("Elsewhere")
        try admin.until("bob and alice are seen") { admin.user(bob.id).nUserID == bob.id && admin.user(alice.id).nUserID == alice.id }
        for c in PeopleActions.move([bob.id, alice.id], to: there, admin.tt) { try admin.done(c) }
        try bob.until("bob is moved") { bob.channel == there }
        try alice.until("alice is moved") { alice.channel == there }
    }

    func testMoveNeedsTheRight() throws {
        let alice = try TestClient("alice"), bob = try TestClient("bob")
        XCTAssertThrowsError(try alice.done(PeopleActions.move([bob.id], to: TT_GetRootChannelID(alice.tt), alice.tt)[0]))
    }
}
