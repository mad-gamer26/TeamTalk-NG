import XCTest
@testable import TeamTalk_NG

/// NG Account and the Monitor, against a private copy of the service and a
/// Monitor of its own (scripts/test-ios.sh starts them).
@MainActor
final class ServiceTests: XCTestCase {
    let env = ProcessInfo.processInfo.environment
    let center = MonitorCenter.shared

    override func setUp() async throws {
        guard let url = env["TTNG_SERVICE"].flatMap(URL.init) else { throw XCTSkip("no test service") }
        MonitorService.baseURL = url
        MonitorAccountStore.all().forEach { MonitorAccountStore.remove(ref: $0.ref) }
        center.reload()
    }

    override func tearDown() async throws {
        MonitorAccountStore.all().forEach { MonitorAccountStore.remove(ref: $0.ref) }
        center.reload()
        saveLocalServers([])
    }

    private var server: Server {
        let s = Server()
        s.name = "Test server"
        s.ipaddr = "127.0.0.1"
        s.tcpport = Int(env["TTNG_PORT"]!)!
        s.udpport = s.tcpport
        s.username = "alice"
        s.password = "alice-pw"
        return s
    }

    /// The code the service emailed.
    private func code(_ email: String) async throws -> String {
        let outbox = URL(fileURLWithPath: env["TTNG_OUTBOX"]!)
        for _ in 0..<50 {
            for f in (try? FileManager.default.contentsOfDirectory(at: outbox, includingPropertiesForKeys: nil)) ?? [] {
                if let m = try? JSONSerialization.jsonObject(with: Data(contentsOf: f)) as? [String: Any], m["to"] as? String == email, let c = m["code"] as? String { return c }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw XCTSkip("no email came")
    }

    /// Making an account, publishing a pack, and deleting both. It never
    /// brings a Monitor along.
    func testAccountPublishesPacks() async throws {
        let account = NGAccountCenter.shared, email = "test-\(UUID().uuidString.prefix(8).lowercased())@example.com"
        try await account.signUp(email: email, password: "a test password")
        try await account.verify(email: email, code: try await code(email))
        XCTAssertEqual(account.email, email)
        XCTAssertNil(center.connection)

        let store = SoundPackStore.shared
        let pack = try store.createPack(named: "Published")
        try store.replaceSound(.vox_START, in: pack.id, with: Bundle.main.url(forResource: "logged_on", withExtension: "wav")!)
        await NGPackSync.shared.syncNow(publishing: pack.id)
        let mine = try await account.signed { try await $0.packs() }.packs
        XCTAssertEqual(mine.first?.files.map(\.name), ["voiceact_on.wav"])
        _ = try await account.signed { try await $0.changePack(mine[0].id, NGPackChange(name: "Published", author: "Ann", description: "", public: true)) }
        let catalog = try await account.api.catalog().map(\.name)
        XCTAssertEqual(catalog, ["Published"])

        await account.signOut()
        XCTAssertFalse(account.isSignedIn)
        try await account.signIn(email: email, password: "a test password")
        try await account.deleteAccount(password: "a test password", packsToo: true)
        XCTAssertFalse(account.isSignedIn)
        let left = try await account.api.catalog()
        XCTAssertTrue(left.isEmpty)
        try store.deletePack(pack.id)
    }

    private func wait(_ what: String, _ ok: () async throws -> Bool) async throws {
        for _ in 0..<100 {
            if try await ok() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("never: \(what)")
    }

    /// TeamTalk NG's Monitor, then your own (servers move there), then back.
    func testMonitors() async throws {
        saveLocalServers([server])
        try await center.useHosted()
        XCTAssertFalse(center.usesOwn)
        var input = MonitorCenter.input(for: server)
        input.nickname = "Watcher"
        try await center.monitor(input)
        XCTAssertNotNil(center.monitored(server))
        try await wait("watching") {
            await self.center.connection!.refreshServers()
            return self.center.monitored(self.server)?.status == .loggedIn
        }

        try await center.pairOwn(code: env["TTNG_PAIR_CODE"]!)
        XCTAssertTrue(center.usesOwn)
        XCTAssertTrue(MonitorAccountStore.hosted.isEmpty, "the hosted sign-up is gone")
        XCTAssertFalse(center.connection!.account.pushKey.isEmpty)
        try await wait("your own watching") {
            await self.center.connection!.refreshServers()
            return self.center.monitored(self.server)?.status == .loggedIn
        }
        let id = center.monitored(server)!.id
        XCTAssertEqual(center.monitored(server)?.nickname, "Watcher")

        // Its events arrive as they happen.
        let heard = expectation(description: "a login heard live")
        heard.assertForOverFulfill = false
        let seen = NotificationCenter.default.addObserver(forName: .monitorEvent, object: nil, queue: .main) { _ in heard.fulfill() }
        center.connection!.start()
        try await wait("live") { self.center.connection!.online }
        let bob = try TestClient("bob")
        await fulfillment(of: [heard], timeout: 10)
        NotificationCenter.default.removeObserver(seen)

        // Renamed in the list: renamed there.
        let renamed = server
        renamed.name = "New name"
        saveLocalServers([renamed])
        await center.connection!.refreshServers()
        let names = try await center.connection!.api.servers().map(\.name)
        XCTAssertEqual(names, ["New name"])
        try await center.connection!.api.quiet(server: id, seconds: 60)
        try await center.connection!.api.unquiet(server: id)
        try await center.connection!.api.sendPrivateMessage(server: id, userID: Int(bob.id), text: "hello")

        try await center.useHosted()
        XCTAssertFalse(center.usesOwn)
        await center.connection!.refreshServers()
        XCTAssertNotNil(center.monitored(server))
        try await center.stopEverything()
        XCTAssertNil(center.connection)
    }
}
