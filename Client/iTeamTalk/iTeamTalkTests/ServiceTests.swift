import SwiftUI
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

    /// Moving, kicking and banning from a monitored server's channel list,
    /// with an administrator's account, whose own rights are stored as none.
    func testMonitorActsOnPeople() async throws {
        let admin = server
        admin.username = "admin"
        admin.password = "admin-pw"
        saveLocalServers([admin])
        try await center.useHosted()
        try await center.monitor(MonitorCenter.input(for: admin))
        try await wait("watching") {
            await self.center.connection!.refreshServers()
            return self.center.monitored(admin)?.status == .loggedIn
        }
        let connection = center.connection!, id = center.monitored(admin)!.id
        connection.start()
        try await wait("live") { connection.online }
        let alice = try TestClient("alice"), bob = try TestClient("bob")
        let room = try alice.makeChannel("Monitor room")

        let screen = MonitorSessionViewController(connection: connection, serverID: id)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 1600))
        window.rootViewController = UINavigationController(rootViewController: screen)
        window.isHidden = false
        defer { window.isHidden = true }
        let list = try XCTUnwrap(screen.viewControllers?.first as? MonitorChannelListViewController)

        /// Does what choosing this action on this person or channel does.
        func choose(_ name: String, on tag: INT32) async throws {
            var chosen = false
            for _ in 0..<50 where !chosen {
                list.tableView.layoutIfNeeded()
                for cell in list.tableView.visibleCells where !chosen {
                    let actions = (cell.accessibilityCustomActions ?? []).compactMap { $0 as? MyCustomAction }
                    if let a = actions.first(where: { $0.name == name && $0.tag == Int(tag) }) {
                        _ = list.perform(a.selector, with: a)
                        chosen = true
                    } else if cell.tag == Int(tag), let header = (cell as? ChannelTableCell)?.disclosureHostingController as? UIHostingController<NativeDisclosureHeader>,
                              let a = header.rootView.actions.first(where: { $0.0 == name }) {
                        // A channel's actions are on its header.
                        a.1()
                        chosen = true
                    }
                }
                if !chosen { try await Task.sleep(for: .milliseconds(100)) }
            }
            XCTAssertTrue(chosen, "\(name) isn't offered")
        }
        /// Lets the app's own requests run while waiting.
        func until(_ what: String, _ so: () -> Bool) async throws {
            for _ in 0..<50 {
                if so() { return }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw TestClient.Failed(description: "never: \(what)")
        }

        try await choose("Move user", on: bob.id)
        try await choose("Move users here", on: room)
        try await until("bob was moved") { bob.channel == room }

        try await until("the list shows bob there") { list.users[bob.id]?.nChannelID == room }

        // The same from a person's details.
        XCTAssertTrue(screen.canMove)
        let root = TT_GetRootChannelID(bob.tt)
        let details = MonitorUserDetailViewController.make(session: screen, user: try XCTUnwrap(screen.model?.user(Int(bob.id))))
        details.loadViewIfNeeded()
        XCTAssertEqual(details.moreActions().map(\.0), ["Move user", "Kick From Server"])
        details.moreActions()[0].1()
        screen.showMoveUsers()
        screen.move([Int(bob.id)], to: Int(root))
        try await until("bob was moved back") { bob.channel == root }

        try await choose("Kick user", on: bob.id)
        try await until("bob is out of the channel") { bob.channel <= 0 }

        // Banned by address, which everyone here has, so it's lifted at once.
        try await choose("Ban user", on: alice.id)
        try await until("alice was kicked") { TT_GetFlags(alice.tt) & CLIENT_AUTHORIZED.rawValue == 0 }
        let bans = try await connection.api.admin(server: id, command: "listbans", params: ["index": 0, "count": 100]).filter { $0["ipaddr"] != nil }
        XCTAssertFalse(bans.isEmpty)
        for ban in bans {
            _ = try await connection.api.admin(server: id, command: "unban", params: ["ipaddr": ban["ipaddr"]?.string ?? "", "bantype": ban["type"]?.int ?? 0])
        }
        try await center.stopEverything()
    }
}
