/*
 * Your own Monitor (ng-monitor on your computer): its API and its events,
 * through TeamTalk NG's relay, end to end encrypted. And choosing which
 * Monitor to use: your own, or TeamTalk NG's.
 */

import UIKit

/// The way to one paired Monitor.
final class OwnMonitorLink: @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var links = [String: OwnMonitorLink]()

    static func link(to pairing: OwnPairing) -> OwnMonitorLink {
        lock.withLock {
            if let l = links[pairing.monitorID], l.pairing == pairing { return l }
            let l = OwnMonitorLink(pairing)
            links[pairing.monitorID] = l
            return l
        }
    }

    private let pairing: OwnPairing
    private let queue = DispatchQueue(label: "own monitor")
    private let tunnel: UnsafeMutableRawPointer?

    private init(_ pairing: OwnPairing) {
        self.pairing = pairing
        tunnel = Self.open(pairing)
    }

    deinit { ownmonitor_close(tunnel) }

    private static func open(_ p: OwnPairing) -> UnsafeMutableRawPointer? {
        ownmonitor_open(MonitorService.baseURL.absoluteString, p.monitorID, p.monitorKey, p.phoneKey)
    }

    /// Pairs with the Monitor showing `code`.
    static func pair(code: String, phone: String) async throws -> (OwnPairing, name: String) {
        let data = try await withCheckedThrowingContinuation { c in
            DispatchQueue.global().async {
                c.resume(with: Result { try body(ownmonitor_pair(MonitorService.baseURL.absoluteString, code, phone)) })
            }
        }
        struct Name: Decodable { var name: String }
        return (try JSONDecoder().decode(OwnPairing.self, from: data), try JSONDecoder().decode(Name.self, from: data).name)
    }

    func call(_ method: String, _ path: String, body: Data? = nil) async throws -> Data {
        try await withCheckedThrowingContinuation { c in
            queue.async { [self] in
                let text = body.map { String(decoding: $0, as: UTF8.self) }
                c.resume(with: Result { try Self.body(ownmonitor_call(tunnel, method, path, text)) })
            }
        }
    }

    private static func body(_ answer: UnsafeMutablePointer<CChar>) throws -> Data {
        defer { ownmonitor_free(answer) }
        let a = try JSONSerialization.jsonObject(with: Data(String(cString: answer).utf8)) as? [String: Any] ?? [:]
        if let error = a["error"] as? String { throw MonitorError.refused(error) }
        return try JSONSerialization.data(withJSONObject: a["body"] ?? NSNull(), options: .fragmentsAllowed)
    }

    /// Events from `since` on, until `stop` is called: each message, then
    /// nil when the connection is gone. On the main thread.
    func follow(since: Int64?, message: @escaping @Sendable (String?) -> Void) -> Events {
        let events = Events()
        let pairing = pairing
        Thread.detachNewThread {
            // A connection of its own.
            let tunnel = Self.open(pairing)
            let stream = ownmonitor_events(tunnel, since ?? -1)
            while !events.stopped, let next = ownmonitor_next(stream) {
                let text = String(cString: next)
                ownmonitor_free(next)
                if !text.isEmpty { DispatchQueue.main.async { message(text) } }
            }
            ownmonitor_events_close(stream)
            ownmonitor_close(tunnel)
            DispatchQueue.main.async { message(nil) }
        }
        return events
    }

    final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        var stopped: Bool { lock.withLock { done } }
        func stop() { lock.withLock { done = true } }
    }
}

// MARK: Choosing a Monitor

@MainActor
extension MonitorCenter {
    /// Using your own Monitor.
    var usesOwn: Bool { connection?.account.own != nil }

    /// Pairs with the Monitor showing `code`. Servers TeamTalk NG's Monitor
    /// watches move to it (all or none), and leave TeamTalk NG's server.
    func pairOwn(code: String) async throws {
        let (pairing, name) = try await OwnMonitorLink.pair(code: code, phone: UIDevice.current.name)
        var own = MonitorAccount(ref: UUID().uuidString, name: name, baseURL: URL(string: "ttng-own:\(pairing.monitorID)")!,
                                 token: "", pushKey: "", deviceID: 0, own: pairing)
        own.pushKey = try await MonitorAPI(account: own).pushKey()
        if let hosted = connection?.account, hosted.own == nil {
            do {
                try await Self.move(from: MonitorAPI(account: hosted), to: MonitorAPI(account: own))
            } catch {
                throw MonitorError.refused(String(format: NSLocalizedString("%@ You're still using TeamTalk NG's Monitor. Pair again with a new code to try again.", comment: "monitor"), error.localizedDescription))
            }
            // Then its copy of them goes; if it can't now, it's kept to
            // delete later.
            MonitorAccountStore.save(own)
            if (try? await MonitorAPI(account: hosted).unpair()) != nil { MonitorAccountStore.remove(ref: hosted.ref) }
        } else {
            connection.map { MonitorAccountStore.remove(ref: $0.account.ref) }
            MonitorAccountStore.save(own)
        }
        reload()
        MonitorNotifications.shared.registerIfAllowed()
    }

    /// Uses TeamTalk NG's Monitor. Servers your own one watches move to it
    /// (all or none); your own keeps running on your computer.
    func useHosted() async throws {
        guard let old = connection?.account else {
            _ = try await signUp()
            reload()
            MonitorNotifications.shared.registerIfAllowed()
            return
        }
        guard old.own != nil else { return }
        let hosted = try await signUp()
        do {
            try await Self.move(from: MonitorAPI(account: old), to: MonitorAPI(account: hosted))
        } catch {
            try? await MonitorAPI(account: hosted).unpair()
            MonitorAccountStore.remove(ref: hosted.ref)
            throw error
        }
        MonitorAccountStore.remove(ref: old.ref)
        reload()
        MonitorNotifications.shared.registerIfAllowed()
    }

    /// Forgets your own Monitor, on your other devices too.
    func forgetOwn() {
        guard let account = connection?.account, account.own != nil else { return }
        MonitorAccountStore.remove(ref: account.ref)
        reload()
    }

    /// Moves every server, with its passwords and conversations, and the
    /// notification settings: added there first, and only when all are in
    /// removed here.
    private static func move(from: MonitorAPI, to: MonitorAPI) async throws {
        var ids = [Int: Int]()
        var failed = [String]()
        for s in try await from.servers() {
            do {
                ids[s.id] = try await to.importServer(try await from.exportServer(s.id))
            } catch {
                failed.append("\(s.displayName): \(error.localizedDescription)")
            }
        }
        guard failed.isEmpty else {
            for id in ids.values { try? await to.removeServer(id) }
            throw MonitorError.refused(String(format: NSLocalizedString("Nothing moved, because these couldn't: %@.", comment: "monitor"), failed.joined(separator: "; ")))
        }
        if var prefs = try? await from.prefs() {
            prefs.mutedServers = prefs.mutedServers.compactMap { ids[$0] }
            try? await to.setPrefs(prefs)
        }
        for id in ids.keys { try? await from.removeServer(id) }
    }

    /// Monitors that were in an NG Account, which is now only for sound
    /// packs, get a sign-up of their own. The account stays signed in.
    func leaveNGAccount() async {
        guard let old = MonitorAccountStore.ngAccount, !leavingNGAccount else { return }
        leavingNGAccount = true
        defer { leavingNGAccount = false }
        NGAccountCenter.shared.keep(old)
        do {
            let from = MonitorAPI(account: old)
            if try await !from.servers().isEmpty {
                let to: MonitorAccount
                if let own = MonitorAccountStore.own { to = own } else { to = try await signUp() }
                do {
                    try await Self.move(from: from, to: MonitorAPI(account: to))
                } catch {
                    if to.own == nil {
                        try? await MonitorAPI(account: to).unpair()
                        MonitorAccountStore.remove(ref: to.ref)
                    }
                    throw error
                }
            }
        } catch MonitorError.notPaired {
            // Signed out or deleted: nothing left there.
        } catch {
            return // Tried again when the app next opens.
        }
        MonitorAccountStore.remove(ref: old.ref)
        reload()
        MonitorNotifications.shared.registerIfAllowed()
    }
}

enum MonitorScreens {
    private static let windows = "irm https://ttmonitor.mad-gamer.com/install.ps1 | iex"
    private static let macLinux = "curl -fsSL https://ttmonitor.mad-gamer.com/install.sh | sh"

    /// Pairing with your own Monitor.
    static func pair(done: (() -> Void)? = nil) -> UIViewController {
        var code = ""
        var pairing = false
        func copy(_ text: String) -> FormRow {
            .button(NSLocalizedString("Copy Command", comment: "monitor")) { _ in
                UIPasteboard.general.string = text
                announce(NSLocalizedString("Copied", comment: "monitor"))
            }
        }
        return FormViewController(title: NSLocalizedString("Your Own Monitor", comment: "monitor")) { vc in
            [
                FormSection(nil, [.note(NSLocalizedString("Your own Monitor runs on your computer, or anything that stays on. It stays logged in to your servers and sends your notifications, and your server passwords never leave it. Install it with one command, then type the code it shows.", comment: "monitor"))]),
                FormSection(NSLocalizedString("On Windows, in PowerShell", comment: "monitor"), [.note(windows), copy(windows)]),
                FormSection(NSLocalizedString("On a Mac or Linux, in Terminal", comment: "monitor"), [.note(macLinux), copy(macLinux)]),
                FormSection(NSLocalizedString("Pairing Code", comment: "monitor"),
                            footer: NSLocalizedString("It looks like ABCD-1234-5678 and works for 10 minutes. For a new one, run ng-monitor pair on the computer. Servers that TeamTalk NG's Monitor watches move to yours.", comment: "monitor"), [
                    .text(NSLocalizedString("Pairing Code", comment: "monitor"), get: { code }, set: { code = $0 }, keyboard: .asciiCapable),
                    .button(NSLocalizedString("Pair", comment: "monitor")) { [weak vc] _ in
                        guard !pairing, !code.isEmpty else { return }
                        pairing = true
                        Task { @MainActor in
                            defer { pairing = false }
                            do {
                                try await MonitorCenter.shared.pairOwn(code: code)
                                announce(NSLocalizedString("Paired", comment: "monitor"))
                                vc?.navigationController?.popViewController(animated: true)
                                done?()
                            } catch {
                                vc?.showError(error)
                            }
                        }
                    },
                ]),
            ]
        }
    }

    /// What servers start with when you monitor them.
    static func defaults() -> UIViewController {
        FormViewController(title: NSLocalizedString("Default Settings", comment: "monitor")) { _ in
            [FormSection(footer: NSLocalizedString("New monitored servers start with these. A server's own nickname comes first, and anything empty here comes from Settings.", comment: "monitor"), [
                .text(NSLocalizedString("Nickname", comment: "monitor server"), get: { MonitorDefaults.nickname }, set: { MonitorDefaults.nickname = $0 }),
                .text(NSLocalizedString("Status Message", comment: "monitor server"), get: { MonitorDefaults.status }, set: { MonitorDefaults.status = $0 }),
                .choice(NSLocalizedString("Gender", comment: "preferences"),
                        [NSLocalizedString("From Settings", comment: "monitor"), NSLocalizedString("Male", comment: "preferences"), NSLocalizedString("Female", comment: "preferences"), NSLocalizedString("Neutral", comment: "preferences")],
                        get: { MonitorDefaults.gender.map { $0 + 1 } ?? 0 }, set: { MonitorDefaults.gender = $0 == 0 ? nil : $0 - 1 }),
            ])]
        }
    }

    /// Which Monitor is used, and changing it.
    static func which() -> UIViewController {
        let explain = NSLocalizedString("TeamTalk NG's Monitor keeps the passwords of the servers it watches on TeamTalk NG's server, encrypted. Your own Monitor keeps them on your computer.", comment: "monitor")
        return FormViewController(title: NSLocalizedString("Which Monitor", comment: "monitor")) { vc in
            let center = MonitorCenter.shared
            let pair = FormRow.link(NSLocalizedString("Set Up Your Own Monitor (Recommended)", comment: "monitor")) { MonitorScreens.pair() }
            func useHosted(_ vc: FormViewController?, _ from: UIView?) {
                vc?.confirm(NSLocalizedString("Use TeamTalk NG's Monitor?", comment: "monitor"), explain, NSLocalizedString("Use TeamTalk NG's Monitor", comment: "monitor"), from: from) {
                    Task { @MainActor in
                        do {
                            try await center.useHosted()
                            announce(NSLocalizedString("Using TeamTalk NG's Monitor", comment: "monitor"))
                        } catch {
                            vc?.showError(error)
                        }
                        vc?.refresh()
                    }
                }
            }
            let hosted = FormRow.button(NSLocalizedString("Use TeamTalk NG's Monitor", comment: "monitor")) { [weak vc] in useHosted(vc, $0) }
            guard let account = center.connection?.account else { return [FormSection(footer: explain, [pair, hosted])] }
            guard account.own != nil else {
                return [FormSection(footer: explain, [.info(NSLocalizedString("Using", comment: "monitor"), NSLocalizedString("TeamTalk NG's Monitor", comment: "monitor")), pair])]
            }
            return [FormSection(footer: explain, [
                .info(NSLocalizedString("Using", comment: "monitor"), account.name),
                hosted,
                .button(NSLocalizedString("Forget This Monitor", comment: "monitor"), destructive: true) { [weak vc] cell in
                    vc?.confirm(NSLocalizedString("Forget This Monitor?", comment: "monitor"),
                                NSLocalizedString("TeamTalk NG stops using it on all your devices. It keeps running on your computer.", comment: "monitor"),
                                NSLocalizedString("Forget", comment: "monitor"), from: cell) {
                        center.forgetOwn()
                        vc?.refresh()
                    }
                },
            ])]
        }
    }
}

/// Settings new monitored servers start with, synced with the others.
enum MonitorDefaults {
    private static let d = UserDefaults.standard
    static var nickname: String {
        get { d.string(forKey: "monitorDefaultNickname") ?? "" }
        set { d.set(newValue, forKey: "monitorDefaultNickname") }
    }
    static var status: String {
        get { d.string(forKey: "monitorDefaultStatus") ?? "" }
        set { d.set(newValue, forKey: "monitorDefaultStatus") }
    }
    /// As Settings numbers it; nil: Settings' own.
    static var gender: Int? {
        get { ["male", "female", "neutral"].firstIndex(of: d.string(forKey: "monitorDefaultGender") ?? "") }
        set { d.set(newValue.map { ["male", "female", "neutral"][$0] } ?? "", forKey: "monitorDefaultGender") }
    }
}
