import SwiftUI
import XCTest
@testable import TeamTalk_NG

/// The screens can be made and drawn, and the server screen connects.
final class ScreenTests: XCTestCase {
    /// The server screen, connected as bob.
    @MainActor private func connect(_ window: UIWindow) throws -> MainTabBarController {
        let server = Server()
        server.name = "Test"
        server.ipaddr = "127.0.0.1"
        server.tcpport = Int(TestClient.port)
        server.udpport = Int(TestClient.port)
        server.username = "bob"
        server.password = "bob-pw"
        server.channel = "/"
        let session = try XCTUnwrap(UIStoryboard(name: "Main", bundle: nil).instantiateViewController(withIdentifier: "Server") as? MainTabBarController)
        session.setTeamTalkServer(server)
        window.rootViewController = UINavigationController(rootViewController: session)
        window.isHidden = false
        window.layoutIfNeeded()
        return session
    }

    @MainActor private func until(_ what: String, _ so: () -> Bool) throws {
        let end = Date().addingTimeInterval(8)
        while !so() {
            guard Date() < end else { throw TestClient.Failed(description: "timed out waiting until \(what)") }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
    }

    /// What Siri, Control Center and Live Activities get from a connected
    /// server screen.
    @MainActor func testServerScreen() async throws {
        let alice = try TestClient("alice")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        let session = try connect(window)
        defer { window.isHidden = true }
        let tt = try XCTUnwrap(session.teamTalkInstance)
        try until("it's in the channel") { TT_GetMyChannelID(tt) == alice.channel }

        var m = TextMessage()
        m.nMsgType = MSGTYPE_CHANNEL
        m.nChannelID = alice.channel
        m.nFromUserID = alice.id
        XCTAssertTrue(withTeamTalkInstance(alice.tt) { sendTextMessage(msg: m, content: "hello there") })
        try until("the message is shown") { session.lastChannelMessage?.text == "hello there" }
        let state = LiveActivities.shared.state(session, tt)
        XCTAssertEqual(state.connection, "Connected")
        XCTAssertEqual(state.peopleInChannel, 2)

        XCTAssertEqual(try ShortcutActions.setStatus(nil, .away, "lunch"), "Status set to \(StatusChoice.away.label).")
        try alice.until("bob is away") { getUser(alice.user(TT_GetMyUserID(tt)), strprop: STATUSMSG) == "lunch" }
        _ = try ShortcutActions.muteEveryone(nil, .on)
        XCTAssertTrue(PeopleActions.allMuted(tt))
        _ = try ShortcutActions.muteEveryone(nil, .toggle)
        XCTAssertFalse(PeopleActions.allMuted(tt))

        let me = TT_GetMyUserID(tt)
        _ = try ShortcutActions.disconnect(nil)
        try alice.until("bob left") { alice.user(me).nUserID == 0 }
        XCTAssertThrowsError(try ShortcutActions.disconnect(nil))
    }

    @MainActor func testScreens() throws {
        let story = UIStoryboard(name: "Main", bundle: nil)
        let nav = try XCTUnwrap(story.instantiateInitialViewController() as? UINavigationController)
        let server = Server()
        let screens: [(String, UIViewController)] = [
            ("the server list", nav),
            ("BearWare.dk account", BearWare.accountScreen()),
            ("public servers", BearWare.serversScreen {}),
            ("welcome", Welcome.screen {}),
            ("certificates", CertificatesViewController.make(server)),
            ("shortcuts", Shortcut.screen()),
            ("transfer or reset", BackupScreens.transferOrReset()),
            ("backup", BackupViewController.make()),
            ("restore", BackupScreens.restore(try Backup.read(Backup.make(Backup.Parts())))),
            ("away", EventScreens.away()),
            ("event messages", EventScreens.messages()),
            ("notifications", EventsViewController(place: .notifications)),
            ("spoken events", EventsViewController(place: .speech)),
            ("Live Activities", UIHostingController(rootView: LiveActivitySettingsView())),
            ("settings", story.instantiateViewController(withIdentifier: "Settings")),
        ] + (0...9).map { page in
            let screen = story.instantiateViewController(withIdentifier: "Settings") as! SettingsViewController
            screen.page = page
            return ("settings page \(page)", screen)
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        let session = try connect(window)
        defer { session.disconnectAndDismissServerSheet() }
        for (name, screen) in screens {
            window.rootViewController = screen is UINavigationController ? screen : UINavigationController(rootViewController: screen)
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            guard let table = screen.view as? UITableView else { continue }
            XCTAssertGreaterThan((0..<table.numberOfSections).reduce(0) { $0 + table.numberOfRows(inSection: $1) }, 0, name)
            for s in 0..<table.numberOfSections {
                for r in 0..<table.numberOfRows(inSection: s) { _ = table.dataSource?.tableView(table, cellForRowAt: IndexPath(row: r, section: s)) }
            }
        }
        window.rootViewController = UIHostingController(rootView: AudioNetView(connection: session))
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        window.isHidden = true
    }
}
