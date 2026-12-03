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

    func testKickAndBan() throws {
        let admin = try TestClient("admin"), bob = try TestClient("bob"), alice = try TestClient("alice")
        try admin.until("they're seen") { admin.user(bob.id).nUserID == bob.id && admin.user(alice.id).nUserID == alice.id }
        try admin.done(PeopleActions.kick(bob.id, fromServer: false, admin.tt))
        try bob.until("bob is out of the channel") { bob.channel <= 0 }
        for c in PeopleActions.kickAndBan(alice.id, by: .account, fromServer: true, admin.tt) { try admin.done(c) }
        XCTAssertThrowsError(try TestClient("alice"))
        var ban = BannedUser()
        toTTString("alice", dst: &ban.szUsername)
        ban.uBanTypes = BANTYPE_USERNAME.rawValue
        try admin.done(ServerActions.unban(ban, admin.tt))
    }

    /// Mute, and a speaker of mine without someone's voice.
    func testHowIHearThem() throws {
        let bob = try TestClient("bob"), alice = try TestClient("alice")
        try bob.until("alice is seen") { bob.user(alice.id).nUserID == alice.id }
        PeopleActions.mute(alice.id, true, bob.tt)
        XCTAssertNotEqual(bob.user(alice.id).uUserState & USERSTATE_MUTE_VOICE.rawValue, 0)
        PeopleActions.muteSides(alice.id, STREAMTYPE_VOICE, left: true, right: false, bob.tt)
        let sides = PeopleActions.mutedSides(bob.user(alice.id), STREAMTYPE_VOICE)
        XCTAssertTrue(sides.left)
        XCTAssertFalse(sides.right)
        try bob.done(PeopleActions.hearMyself(true, bob.tt))
        try bob.until("I hear myself") { PeopleActions.hearingMyself(bob.tt) }
        XCTAssertTrue(PeopleActions.relay((user: alice.id, stream: STREAMTYPE_VOICE), bob.tt))
        XCTAssertEqual(PeopleActions.relays[bob.tt]?.user, alice.id)
        PeopleActions.relay(nil, bob.tt)
        XCTAssertNil(PeopleActions.relays[bob.tt])
    }

    func testOperators() throws {
        let admin = try TestClient("admin"), bob = try TestClient("bob")
        try admin.until("bob is seen") { admin.user(bob.id).nUserID == bob.id }
        try admin.done(PeopleActions.setOperator(bob.id, true, admin.tt))
        try bob.until("bob is an operator") { PeopleActions.isOperator(bob.id, bob.tt) }
        try admin.done(PeopleActions.setOperator(bob.id, false, admin.tt))
        try bob.until("bob isn't") { !PeopleActions.isOperator(bob.id, bob.tt) }
    }

    /// Question Mode keeps my message; writing to someone tells them.
    func testQuestionModeAndTyping() throws {
        let bob = try TestClient("bob"), alice = try TestClient("alice")
        try bob.done(PeopleActions.setMode(.STATUSMODE_AVAILABLE, message: "here", bob.tt))
        try bob.until("the message is set") { getUser(bob.user(bob.id), strprop: STATUSMSG) == "here" }
        try bob.done(PeopleActions.setMode(.STATUSMODE_QUESTION, bob.tt))
        try alice.until("alice sees the question") {
            PeopleActions.mode(alice.user(bob.id)) == .STATUSMODE_QUESTION && getUser(alice.user(bob.id), strprop: STATUSMSG) == "here"
        }
        for on in [true, false] {
            try bob.done(PeopleActions.typing(on, to: alice.id, bob.tt))
            try alice.wait("typing") { var m = $0; return m.nClientEvent == CLIENTEVENT_CMD_USER_TEXTMSG && PeopleActions.isTyping(getTextMessage(&m).pointee) == on }
        }
    }
}
