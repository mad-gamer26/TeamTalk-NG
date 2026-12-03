import XCTest
@testable import TeamTalk_NG

/// AudioNet's logins, Siri's actions, the server list's extras and backups.
final class ExtrasTests: XCTestCase {
    private func server(_ name: String, password: String = "") -> Server {
        let s = Server()
        s.name = name
        s.ipaddr = "127.0.0.1"
        s.tcpport = Int(TestClient.port)
        s.udpport = Int(TestClient.port)
        s.username = name
        s.password = password
        return s
    }

    /// A device's sound logs in by itself, is heard in my channel, and
    /// follows me to another.
    @MainActor func testAudioNetLogin() async throws {
        let alice = try TestClient("alice")
        // Others are heard only with somewhere to play them.
        XCTAssertNotEqual(TT_InitSoundOutputDevice(alice.tt, INT32(TT_SOUNDDEVICE_ID_TEAMTALK_VIRTUAL)), FALSE)
        var phase = 0.0
        var problem: String?
        let feed = ChannelFeed(server: server("bob", password: "bob-pw"), nickname: "Bob - Microphone", channel: "/", password: "",
                               sampleRate: 48000, channels: 1, read: { n in
            (0..<n).map { _ in phase += 0.06; return Int16(sin(phase) * 12000) }
        }) { problem = $0 }
        defer { feed.stop() }
        func stream() -> User? { PeopleActions.everyone(alice.tt).first { getUser($0, strprop: NICKNAME) == "Bob - Microphone" } }
        try alice.until("it's logged in") { stream()?.nChannelID == alice.channel }
        try alice.until("it talks") { stream().map { $0.uUserState & USERSTATE_VOICE.rawValue != 0 } ?? false }
        let room = try alice.makeChannel("Studio")
        feed.follow("/Studio/", password: "")
        try alice.until("it followed") { stream()?.nChannelID == room }
        try alice.until("it talks there too") { stream()!.uUserState & USERSTATE_VOICE.rawValue != 0 }

        // The channel's sound, as it's sent to a device.
        let hub = CaptureHub(alice.tt, .channel)
        async let format = hub.start()
        await Task.yield()
        for _ in 0..<100 {
            hub.read()
            try await Task.sleep(for: .milliseconds(10))
        }
        let heard = await format
        XCTAssertGreaterThan(heard?.rate ?? 0, 0)
        hub.stop()
        XCTAssertNil(problem)
    }

    func testAudioNetLoginRefused() throws {
        _ = try TestClient("alice")
        let refused = expectation(description: "refused")
        let feed = ChannelFeed(server: server("bob", password: "wrong"), nickname: "x", channel: "/", password: "", sampleRate: 48000, channels: 1,
                               read: { _ in [] }) { _ in refused.fulfill() }
        wait(for: [refused], timeout: 5)
        feed.stop()
    }

    @MainActor func testSiriMessages() throws {
        let alice = try TestClient("alice"), bob = try TestClient("bob")
        try alice.until("bob is there") { alice.user(bob.id).nUserID == bob.id }
        func next(_ what: String) throws -> String {
            var m = try bob.wait(what) { $0.nClientEvent == CLIENTEVENT_CMD_USER_TEXTMSG }
            return fromTTString(getTextMessage(&m).pointee.szMessage)
        }
        XCTAssertEqual(try ShortcutActions.send("hello all", to: nil, alice.tt), "Sent to the channel.")
        XCTAssertEqual(try next("the channel's message"), "hello all")
        XCTAssertEqual(try ShortcutActions.send("hi", to: "BOB", alice.tt), "Sent to bob.")
        XCTAssertEqual(try next("the private message"), "hi")
        XCTAssertThrowsError(try ShortcutActions.send("hi", to: "nobody here", alice.tt))
        XCTAssertThrowsError(try ShortcutActions.send("  ", to: nil, alice.tt))
    }

    func testPublicServers() async throws {
        let fetch = BearWare.fetch
        defer { BearWare.fetch = fetch }
        var asked: URL?
        BearWare.fetch = {
            asked = $0
            return Data("""
            <?xml version="1.0"?><teamtalk><host><name>Rock &amp; Roll</name><address>tt.example.com</address><tcpport>10333</tcpport>
            <udpport>10334</udpport><encrypted>false</encrypted></host></teamtalk>
            """.utf8)
        }
        let s = try await BearWare.server(joinCode: " a+b ")
        XCTAssertEqual(s.name, "Rock & Roll")
        XCTAssertEqual(s.tcpport, 10333)
        XCTAssertTrue(asked!.absoluteString.contains("joincode=a%2Bb"), asked!.absoluteString)
        BearWare.fetch = { _ in Data("<teamtalk></teamtalk>".utf8) }
        do {
            _ = try await BearWare.server(joinCode: "none")
            XCTFail("found a server")
        } catch {}
    }

    func testLink() {
        let s = server("me+you", password: "a b&c=d")
        let items = URLComponents(string: s.link)!.queryItems!
        XCTAssertEqual(items.first { $0.name == "password" }?.value, "a b&c=d")
        XCTAssertEqual(items.first { $0.name == "username" }?.value, "me+you")
        XCTAssertFalse(s.link.contains("+"))
    }

    /// iCloud's copy of the list has no passwords in it.
    func testPasswordsGoThroughTheKeychain() {
        let s = server("Vault", password: "very secret")
        s.syncID = "test-vault"
        let sent = CloudPasswords.take(from: [NSKeyedArchiver.archivedData(withRootObject: s)])
        let there = NSKeyedUnarchiver.unarchiveObject(with: sent[0]) as! Server
        XCTAssertEqual(there.password, CloudPasswords.elsewhere)
        CloudPasswords.fill([there])
        XCTAssertEqual(there.password, "very secret")
        Secret.set(nil, CloudPasswords.service, "test-vault")
    }

    func testBackup() throws {
        let before = loadLocalServers()
        defer { saveLocalServers(before) }
        let a = server("A", password: "pa"), b = server("B", password: "pb")
        (a.syncID, b.syncID, a.joinLastChannel) = ("id-a", "id-b", true)
        saveLocalServers([a, b])
        UserDefaults.standard.set("Tester", forKey: PREF_GENERAL_NICKNAME)

        let full = try Backup.read(Backup.make(Backup.Parts()))
        let without = try Backup.read(Backup.make(Backup.Parts(passwords: false, soundPacks: false)))
        XCTAssertEqual(without.has, Backup.Parts(passwords: false, soundPacks: false))

        saveLocalServers([])
        UserDefaults.standard.set("Someone else", forKey: PREF_GENERAL_NICKNAME)
        Backup.restore(full, full.has)
        XCTAssertEqual(loadLocalServers().map(\.password), ["pa", "pb"])
        XCTAssertEqual(loadLocalServers().map(\.joinLastChannel), [true, false])
        XCTAssertEqual(UserDefaults.standard.string(forKey: PREF_GENERAL_NICKNAME), "Tester")

        // Without passwords in the file, those known here stay.
        Backup.restore(without, without.has)
        XCTAssertEqual(loadLocalServers().map(\.password), ["pa", "pb"])

        Backup.resetSettings()
        XCTAssertNotEqual(UserDefaults.standard.string(forKey: PREF_GENERAL_NICKNAME), "Tester")
        XCTAssertEqual(loadLocalServers().count, 2)

        let other = URL.temporaryDirectory.appending(path: "other.ttng")
        try Data("not a backup".utf8).write(to: other)
        XCTAssertThrowsError(try Backup.read(other))
    }
}

/// Last: it empties the app.
final class ZEraseTests: XCTestCase {
    func testErase() {
        let s = Server()
        s.name = "Gone"
        saveLocalServers([s])
        ICloudSync.shared.setEnabled(true, keepThisPhone: true)
        let inCloud = ICloudSync.shared.cloudSnapshot().map { ($0[SERVER_LIST_KEY] as? [Data])?.count }
        Secret.set("stays", "test", "cloud", cloud: true)
        Backup.erase()
        XCTAssertTrue(loadLocalServers().isEmpty)
        XCTAssertFalse(ICloudSync.shared.isEnabled)
        XCTAssertEqual(ICloudSync.shared.cloudSnapshot().map { ($0[SERVER_LIST_KEY] as? [Data])?.count }, inCloud, "iCloud's copy was changed")
        XCTAssertEqual(Secret.get("test", "cloud"), "stays")
        Secret.set(nil, "test", "cloud")
    }
}
