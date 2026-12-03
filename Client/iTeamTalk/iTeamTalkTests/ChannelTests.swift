import XCTest
@testable import TeamTalk_NG

final class ChannelTests: XCTestCase {
    private func newChannel(_ name: String, in admin: TestClient) -> Channel {
        var c = Channel()
        c.nParentID = TT_GetRootChannelID(admin.tt)
        c.audiocodec = newAudioCodec(DEFAULT_AUDIOCODEC)
        setChannelString(NAME, &c, name)
        return c
    }

    /// Create Channel without joining it, with the settings on More Settings.
    func testCreateAndEditAChannel() throws {
        let admin = try TestClient("admin")
        let root = admin.channel
        var c = newChannel("Meeting", in: admin)
        c.uChannelType = CHANNEL_PERMANENT.rawValue | CHANNEL_CLASSROOM.rawValue
        c.nTimeOutTimerVoiceMSec = 60_000
        try admin.done(ChannelActions.make(c, join: false, admin.tt))
        XCTAssertEqual(admin.channel, root)
        let id = TT_GetChannelIDFromPath(admin.tt, "/Meeting")
        var made = ChannelActions.channel(id, admin.tt)
        XCTAssertGreaterThan(made.nMaxUsers, 0)
        XCTAssertEqual(made.nTimeOutTimerVoiceMSec, 60_000)
        XCTAssertTrue(ChannelActions.isType(made, CHANNEL_CLASSROOM))

        made.nMaxUsers = 5
        try admin.done(ChannelActions.update(made, admin.tt))
        XCTAssertEqual(ChannelActions.channel(id, admin.tt).nMaxUsers, 5)
        XCTAssertEqual(ChannelActions.path(id, admin.tt), "/Meeting/")
        try admin.done(TT_DoRemoveChannel(admin.tt, id))
    }

    /// Join Channel by Path, to a channel that isn't listed.
    func testJoinAHiddenChannel() throws {
        let admin = try TestClient("admin"), bob = try TestClient("bob")
        var c = newChannel("Secret", in: admin)
        c.uChannelType = CHANNEL_HIDDEN.rawValue
        setChannelString(PASSWORD, &c, "pw")
        try admin.done(ChannelActions.make(c, join: true, admin.tt))
        XCTAssertEqual(TT_GetChannelIDFromPath(bob.tt, "/Secret"), 0)
        try bob.done(XCTUnwrap(ChannelActions.join(path: "Secret", password: "pw", bob.tt)))
        XCTAssertEqual(bob.channel, admin.channel)
        XCTAssertNil(ChannelActions.join(path: "/Nowhere/Secret", password: "", bob.tt))
    }

    /// Transmit Control, in an ordinary channel and a classroom.
    func testTransmitControl() throws {
        let admin = try TestClient("admin"), bob = try TestClient("bob")
        let room = try admin.makeChannel("Room")
        for classroom in [false, true] {
            var c = ChannelActions.channel(room, admin.tt)
            if classroom { c.uChannelType |= CHANNEL_CLASSROOM.rawValue }
            try admin.done(ChannelActions.update(c, admin.tt))
            for who in classroom ? [bob.id, ChannelActions.everyone] : [bob.id] {
                let before = ChannelActions.allowed(who, STREAMTYPE_VOICE, in: ChannelActions.channel(room, admin.tt))
                XCTAssertEqual(before, !classroom)
                for on in [!before, before] {
                    try admin.done(XCTUnwrap(ChannelActions.allow(who, STREAMTYPE_VOICE, on, in: room, admin.tt)))
                    try admin.until("it's changed") { ChannelActions.allowed(who, STREAMTYPE_VOICE, in: ChannelActions.channel(room, admin.tt)) == on }
                    XCTAssertEqual(ChannelActions.allowed(who, STREAMTYPE_DESKTOP, in: ChannelActions.channel(room, admin.tt)), !classroom)
                }
            }
        }
    }
}

final class ServerTests: XCTestCase {
    private func bans(_ client: TestClient, channel: INT32 = 0) throws -> [AdminBannedUser] {
        try client.done(ServerActions.listBans(channel: channel, client.tt))
        var found = [AdminBannedUser]()
        while var m = try? client.wait("a ban", seconds: 0, { $0.nClientEvent == CLIENTEVENT_CMD_BANNEDUSER }) {
            found.append(AdminBannedUser(getBannedUser(&m).pointee))
        }
        return found
    }

    /// Add Ban and Remove Ban, for the server and a channel.
    func testBans() throws {
        let admin = try TestClient("admin")
        let room = try admin.makeChannel("Banned here")
        try admin.done(ServerActions.ban("203.0.113.*", by: .address, admin.tt))
        try admin.done(ServerActions.ban("mallory", by: .account, channel: ChannelActions.path(room, admin.tt), admin.tt))
        XCTAssertEqual(try bans(admin).map(\.ipAddress), ["203.0.113.*"])
        XCTAssertEqual(try bans(admin, channel: room).map(\.username), ["mallory"])
        for channel in [0, room] {
            for b in try bans(admin, channel: channel) {
                var banned = BannedUser()
                toTTString(b.ipAddress, dst: &banned.szIPAddress)
                toTTString(b.username, dst: &banned.szUsername)
                toTTString(b.channelPath, dst: &banned.szChannelPath)
                banned.uBanTypes = b.banTypes
                try admin.done(ServerActions.unban(banned, admin.tt))
            }
        }
        XCTAssertEqual(try bans(admin), [])
        XCTAssertEqual(try bans(admin, channel: room), [])
    }

    /// Accounts: add one, change its limits, and statistics and saving.
    func testAccountsAndStatistics() throws {
        let admin = try TestClient("admin")
        var d = AccountDetails()
        d.username = "carol"
        d.password = "carol-pw"
        d.bitrate = 64
        d.commands = 10
        d.seconds = 5
        d.operatorOf = [admin.channel]
        try admin.done(ServerActions.saveAccount(d.account(), admin.tt))
        let carol = try TestClient("carol")
        var mine = UserAccount()
        XCTAssertEqual(TT_GetMyUserAccount(carol.tt, &mine), TRUE)
        let back = AccountDetails(AdminUserAccount(mine))
        XCTAssertEqual(back.bitrate, 64)
        XCTAssertEqual(back.commands, 10)
        XCTAssertEqual(back.seconds, 5)
        XCTAssertEqual(back.operatorOf, [admin.channel])
        XCTAssertTrue(PeopleActions.isOperator(carol.id, carol.tt))
        try admin.done(ServerActions.deleteAccount("carol", admin.tt))

        XCTAssertGreaterThan(ServerActions.askStatistics(admin.tt), 0)
        let m = try admin.wait("the statistics") { $0.nClientEvent == CLIENTEVENT_CMD_SERVERSTATISTICS }
        XCTAssertGreaterThan(m.serverstatistics.nUsersServed, 0)
        try admin.done(ServerActions.saveConfiguration(admin.tt))
    }
}
