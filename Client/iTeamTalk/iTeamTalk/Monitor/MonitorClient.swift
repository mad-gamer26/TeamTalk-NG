/*
 * Talking to the TeamTalk NG monitor service at mad-gamer.com: its HTTP
 * API, a WebSocket that keeps this install's monitored servers up to date
 * while the app is open, and monitoring servers from the saved list.
 */

import Foundation
import UIKit

extension Notification.Name {
    /// The monitored servers, the connection to the service, or a
    /// server's state changed.
    static let monitorChanged = Notification.Name("MonitorChanged")
    /// One event from the monitor service: `userInfo["event"]` (a
    /// `MonitorStoredEvent`).
    /// `userInfo["catchUp"]` is true for events that happened while the app
    /// was away: push notifications already told of them, so they update
    /// screens but play no sound and are not spoken.
    static let monitorEvent = Notification.Name("MonitorEvent")
    /// A server's whole state was loaded again: `userInfo["server"]`.
    static let monitorServerReloaded = Notification.Name("MonitorServerReloaded")
}

enum MonitorError: LocalizedError {
    case refused(String)
    case notPaired
    case unreachable(String)

    var errorDescription: String? {
        switch self {
        case .refused(let m): return m
        case .notPaired: return NSLocalizedString("The monitor service no longer knows this phone. Monitor a server again to sign up again.", comment: "monitor")
        case .unreachable(let m): return String(format: NSLocalizedString("Could not reach the monitor service: %@", comment: "monitor"), m)
        }
    }
}

/// Where the monitor service runs.
enum MonitorService {
    /// (Tests use a service of their own.)
    nonisolated(unsafe) static var baseURL = URL(string: "https://ttmonitor.mad-gamer.com")!
}

struct MonitorRegistration: Decodable {
    var deviceId: Int
    var token: String
    var pushKey: String
    var name: String
}

/// The monitor's API, for one pairing.
struct MonitorAPI {
    let account: MonitorAccount

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        return e
    }()

    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 20
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    /// Sign this install up with the service.
    static func register(baseURL: URL, deviceName: String) async throws -> MonitorRegistration {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/register"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["device_name": deviceName])
        return try decoder.decode(MonitorRegistration.self, from: try await perform(req))
    }

    private static func perform(_ req: URLRequest) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw MonitorError.unreachable(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw MonitorError.unreachable("no response") }
        if http.statusCode == 401 { throw MonitorError.notPaired }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw MonitorError.refused(message ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
        }
        return data
    }

    private func request(_ method: String, _ path: String, query: [URLQueryItem] = [], body: Data? = nil) async throws -> Data {
        var comps = URLComponents(url: (account.own == nil ? account.baseURL : MonitorService.baseURL).appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { comps.queryItems = query }
        if let own = account.own {
            return try await OwnMonitorLink.link(to: own).call(method, "/" + path + (comps.percentEncodedQuery.map { "?" + $0 } ?? ""), body: body)
        }
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        req.setValue("Bearer \(account.token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        return try await Self.perform(req)
    }

    private func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    func servers() async throws -> [MonitorServerSummary] {
        struct R: Decodable { var servers: [MonitorServerSummary] }
        return try Self.decoder.decode(R.self, from: try await request("GET", "v1/servers")).servers
    }

    func server(_ id: Int) async throws -> MonitorServerView {
        try Self.decoder.decode(MonitorServerView.self, from: try await request("GET", "v1/servers/\(id)"))
    }

    /// A server's settings, apart from its passwords.
    struct ServerConfig: Decodable {
        var username: String
        var statusMsg: String
        var statusMode: Int?
        var channel: String
    }

    func serverConfig(_ id: Int) async throws -> ServerConfig {
        try Self.decoder.decode(ServerConfig.self, from: try await request("GET", "v1/servers/\(id)/config"))
    }

    func addServer(_ s: MonitorServerInput) async throws {
        _ = try await request("POST", "v1/servers", body: try Self.encoder.encode(s))
    }

    func updateServer(_ id: Int, _ s: MonitorServerInput) async throws {
        _ = try await request("PUT", "v1/servers/\(id)", body: try Self.encoder.encode(s))
    }

    /// Change some of a server's settings.
    func changeServer(_ s: MonitorServerSummary, _ change: (inout MonitorServerInput) -> Void) async throws {
        let c = try await serverConfig(s.id)
        var input = MonitorServerInput(name: s.name, host: s.host, tcpPort: s.tcpPort, encrypted: s.encrypted,
                                       nickname: s.nickname, username: c.username, password: "", // unchanged
                                       statusMsg: c.statusMsg, statusMode: c.statusMode ?? 0, channel: c.channel,
                                       channelPassword: "", // unchanged
                                       enabled: s.enabled)
        change(&input)
        try await updateServer(s.id, input)
    }

    /// Everything about a server, passwords and conversations included, to
    /// move it to another Monitor.
    func exportServer(_ id: Int) async throws -> Data {
        try await request("GET", "v1/servers/\(id)/export")
    }

    /// Its ID here.
    func importServer(_ moved: Data) async throws -> Int {
        struct R: Decodable { var id: Int }
        return try Self.decoder.decode(R.self, from: try await request("POST", "v1/servers/import", body: moved)).id
    }

    /// Send this iPhone nothing about a server for a while: it's connected
    /// to it itself.
    func quiet(server: Int, seconds: Int) async throws {
        _ = try await request("POST", "v1/servers/\(server)/pause", body: try json(["install_id": MonitorInstall.id, "seconds": seconds]))
    }

    func unquiet(server: Int) async throws {
        _ = try await request("DELETE", "v1/servers/\(server)/pause", query: [URLQueryItem(name: "install_id", value: MonitorInstall.id)])
    }

    /// Your own Monitor's: the key that opens its notifications.
    func pushKey() async throws -> String {
        struct R: Decodable { var pushKey: String }
        return try Self.decoder.decode(R.self, from: try await OwnMonitorLink.link(to: account.own!).call("HELLO", "")).pushKey
    }

    func removeServer(_ id: Int) async throws {
        _ = try await request("DELETE", "v1/servers/\(id)")
    }

    /// Manage the server (accounts, bans, settings, statistics): what the
    /// server answered, one object per line, its name under `type`.
    func admin(server: Int, command: String, params: [String: Any] = [:]) async throws -> [[String: MonitorJSON]] {
        struct R: Decodable { var lines: [[String: MonitorJSON]] }
        let data = try await request("POST", "v1/servers/\(server)/admin", body: try json(["command": command, "params": params]))
        // Plain keys: these are the server's own field names.
        return try JSONDecoder().decode(R.self, from: data).lines
    }

    /// Stop monitoring a server for up to `minutes`.
    func pause(server: Int, minutes: Int) async throws {
        _ = try await request("POST", "v1/servers/\(server)/pause", body: try json(["minutes": minutes]))
    }

    func resume(server: Int) async throws {
        _ = try await request("DELETE", "v1/servers/\(server)/pause")
    }

    /// To someone by user ID. With `conversationID`, only while that
    /// conversation lasts (the person has not logged out since).
    func sendPrivateMessage(server: Int, userID: Int, conversationID: Int? = nil, text: String) async throws {
        var body: [String: Any] = ["to": "user", "user_id": userID, "text": text]
        if let conversationID { body["conversation_id"] = conversationID }
        _ = try await request("POST", "v1/servers/\(server)/messages", body: try json(body))
    }



    /// To a channel, or the monitor's own channel when `channelID` is nil.
    func sendChannelMessage(server: Int, channelID: Int?, text: String) async throws {
        var body: [String: Any] = ["to": "channel", "text": text]
        if let channelID { body["channel_id"] = channelID }
        _ = try await request("POST", "v1/servers/\(server)/messages", body: try json(body))
    }

    func sendBroadcast(server: Int, text: String) async throws {
        _ = try await request("POST", "v1/servers/\(server)/messages", body: try json(["to": "broadcast", "text": text]))
    }

    /// `action` is one of the monitor's actions: join, leave, move, kick,
    /// ban, nickname, status.
    func act(server: Int, _ action: String, _ fields: [String: Any] = [:]) async throws {
        var body = fields
        body["action"] = action
        _ = try await request("POST", "v1/servers/\(server)/actions", body: try json(body))
    }

    func conversations(server: Int? = nil) async throws -> [MonitorConversation] {
        struct R: Decodable { var conversations: [MonitorConversation] }
        let q = server.map { [URLQueryItem(name: "server_id", value: String($0))] } ?? []
        return try Self.decoder.decode(R.self, from: try await request("GET", "v1/conversations", query: q)).conversations
    }

    /// A conversation, its messages, and the newest event the messages
    /// already include (later events are new).
    func messages(server: Int, conversation: Int) async throws -> (MonitorConversation, [MonitorPrivateMessage], Int64) {
        struct R: Decodable { var conversation: MonitorConversation; var messages: [MonitorPrivateMessage]; var seq: Int64 }
        let path = "v1/servers/\(server)/conversations/\(conversation)/messages"
        let r = try Self.decoder.decode(R.self, from: try await request("GET", path, query: [URLQueryItem(name: "limit", value: "300")]))
        return (r.conversation, r.messages, r.seq)
    }

    /// Delete a conversation and its messages from the monitor.
    func deleteConversation(server: Int, conversation: Int) async throws {
        _ = try await request("DELETE", "v1/servers/\(server)/conversations/\(conversation)")
    }

    func markRead(server: Int, conversation: Int) async throws {
        _ = try await request("POST", "v1/servers/\(server)/conversations/\(conversation)/read")
    }

    func recentEvents(server: Int, limit: Int = 200) async throws -> [MonitorStoredEvent] {
        struct R: Decodable { var events: [MonitorStoredEvent] }
        let q = [URLQueryItem(name: "server_id", value: String(server)), URLQueryItem(name: "limit", value: String(limit))]
        return try Self.decoder.decode(R.self, from: try await request("GET", "v1/events", query: q)).events
    }

    func prefs() async throws -> MonitorPrefs {
        try Self.decoder.decode(MonitorPrefs.self, from: try await request("GET", "v1/me/prefs"))
    }

    func setPrefs(_ p: MonitorPrefs) async throws {
        _ = try await request("PUT", "v1/me/prefs", body: try Self.encoder.encode(p))
    }

    func registerPush(deviceToken: String?, sandbox: Bool) async throws {
        var body: [String: Any] = ["sandbox": sandbox, "app_ref": account.ref, "install_id": MonitorInstall.id,
                                   "topic": Bundle.main.bundleIdentifier ?? ""]
        body["apns_token"] = deviceToken ?? NSNull()
        _ = try await request("PUT", "v1/me/push", body: try json(body))
    }

    /// Fold another sign-up of this person (by its secret token) into this
    /// one: its servers, conversations and phones.
    func merge(otherToken: String) async throws {
        _ = try await request("POST", "v1/me/merge", body: try json(["token": otherToken]))
    }

    func unpair() async throws {
        _ = try await request("DELETE", "v1/me")
    }

    func webSocketRequest(since: Int64?) -> URLRequest {
        var comps = URLComponents(url: account.baseURL.appendingPathComponent("v1/ws"), resolvingAgainstBaseURL: false)!
        comps.scheme = comps.scheme == "https" ? "wss" : "ws"
        if let since { comps.queryItems = [URLQueryItem(name: "since", value: String(since))] }
        var req = URLRequest(url: comps.url!)
        req.setValue("Bearer \(account.token)", forHTTPHeaderField: "Authorization")
        return req
    }
}

/// One paired monitor while the app is open: its servers, the live state of
/// the servers being looked at, and the WebSocket keeping them current.
final class MonitorConnection {
    private(set) var account: MonitorAccount
    private(set) var servers: [MonitorServerSummary] = []
    private(set) var models: [Int: MonitorServerModel] = [:]
    private(set) var lastError: String?
    private(set) var online = false

    private var task: URLSessionWebSocketTask?
    private var ownEvents: OwnMonitorLink.Events?
    private var lastSeq: Int64?
    /// Between reconnecting and the service's "ready": the events coming
    /// are the ones missed while away.
    private var catchingUp = false
    private var retryDelay: TimeInterval = 1
    private var running = false
    private var generation = 0

    var api: MonitorAPI { MonitorAPI(account: account) }

    init(account: MonitorAccount) {
        self.account = account
    }

    func update(account: MonitorAccount) {
        self.account = account
    }

    func start() {
        guard !running else { return }
        running = true
        Task { await refreshServers() }
        connect()
    }

    func stop() {
        running = false
        generation += 1
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        ownEvents?.stop()
        ownEvents = nil
        online = false
    }

    @MainActor
    func refreshServers() async {
        do {
            servers = try await api.servers()
            prefs = try? await api.prefs()
            if account.own != nil, account.pushKey.isEmpty {
                account.pushKey = try await api.pushKey()
                MonitorAccountStore.save(account)
                MonitorNotifications.shared.registerIfAllowed()
            }
            await syncNames()
            lastError = nil
        } catch MonitorError.notPaired {
            MonitorCenter.shared.forget(account)
            return
        } catch {
            lastError = error.localizedDescription
        }
        changed()
    }

    /// The Monitor titles its notifications with its own name for a server:
    /// the one in the server list.
    @MainActor
    private func syncNames() async {
        let saved = loadLocalServers()
        for i in servers.indices {
            let m = servers[i]
            guard let name = saved.first(where: { MonitorCenter.same($0, m) })?.name, !name.isEmpty, name != m.name else { continue }
            if (try? await api.changeServer(m, { $0.name = name })) != nil, servers.indices.contains(i), servers[i].id == m.id {
                servers[i].name = name
            }
        }
    }

    /// The notification settings, as of the last refresh.
    var prefs: MonitorPrefs?

    /// Muted by hand (not just for being connected to it live).
    func isMutedByHand(_ serverID: Int) -> Bool {
        (prefs?.mutedServers.contains(serverID) ?? false) && !MonitorCenter.shared.isLiveMuted(serverID)
    }

    /// The live state of a server, loading it the first time.
    @MainActor
    func model(for serverID: Int) async throws -> MonitorServerModel {
        if let m = models[serverID] { return m }
        let view = try await api.server(serverID)
        let m = MonitorServerModel(view: view)
        models[serverID] = m
        // Before the WebSocket is up, follow events from this snapshot on.
        if lastSeq == nil { lastSeq = view.seq }
        return m
    }

    @MainActor
    private func reloadModels() async {
        for id in Array(models.keys) {
            if let view = try? await api.server(id) {
                models[id] = MonitorServerModel(view: view)
                NotificationCenter.default.post(name: .monitorServerReloaded, object: self, userInfo: ["server": id])
            }
        }
        await refreshServers()
    }

    private func connect() {
        guard running else { return }
        generation += 1
        let gen = generation
        catchingUp = lastSeq != nil
        if let own = account.own {
            ownEvents?.stop()
            ownEvents = OwnMonitorLink.link(to: own).follow(since: lastSeq) { [weak self] text in
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation else { return }
                    if let text {
                        self.retryDelay = 1
                        self.handle(text)
                    } else {
                        self.online = false
                        self.changed()
                        self.scheduleReconnect()
                    }
                }
            }
            return
        }
        let t = URLSession.shared.webSocketTask(with: api.webSocketRequest(since: lastSeq))
        task = t
        t.resume()
        receive(t, gen)
    }

    private func receive(_ t: URLSessionWebSocketTask, _ gen: Int) {
        t.receive { [weak self] result in
            DispatchQueue.main.async {
                guard let self, gen == self.generation else { return }
                switch result {
                case .success(let message):
                    self.retryDelay = 1
                    if case .string(let text) = message {
                        self.handle(text)
                    }
                    self.receive(t, gen)
                case .failure(let error):
                    self.online = false
                    self.lastError = error.localizedDescription
                    self.changed()
                    self.scheduleReconnect()
                }
            }
        }
    }

    private func scheduleReconnect() {
        guard running else { return }
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 30)
        let gen = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, gen == self.generation, self.running else { return }
            Task { @MainActor in
                // Reconnecting also catches up on servers added meanwhile.
                await self.refreshServers()
                self.connect()
            }
        }
    }

    private struct Envelope: Decodable {
        var type: String
        var seq: Int64?
        var event: MonitorStoredEvent?
    }

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let env = try? MonitorAPI.decoder.decode(Envelope.self, from: data) else { return }
        switch env.type {
        case "ready":
            catchingUp = false
            online = true
            lastError = nil
            if lastSeq == nil { lastSeq = env.seq }
            changed()
        case "reset":
            lastSeq = env.seq
            Task { @MainActor in await self.reloadModels() }
        case "reset":
            // Its record of events started over.
            lastSeq = env.seq
        case "event":
            guard let e = env.event else { return }
            lastSeq = max(lastSeq ?? 0, e.seq)
            models[e.serverId]?.apply(e)
            // After logging in again the server sends its whole state at
            // once, which the monitor does not repeat as events: reload it.
            if case .connection(let status, _) = e.event, status == .loggedIn, models[e.serverId] != nil {
                let id = e.serverId
                Task { @MainActor in
                    if let view = try? await self.api.server(id) {
                        self.models[id] = MonitorServerModel(view: view)
                        self.changed()
                        NotificationCenter.default.post(name: .monitorServerReloaded, object: self, userInfo: ["server": id])
                    }
                }
            }
            if case .connection(let status, let reason) = e.event, let i = servers.firstIndex(where: { $0.id == e.serverId }) {
                servers[i].status = status
                servers[i].reason = reason
            }
            if case .message(let m) = e.event, m.kind == .user, !m.outgoing, !m.intercepted,
               let i = servers.firstIndex(where: { $0.id == e.serverId }) {
                servers[i].unreadPrivateMessages += 1
            }
            if let m = models[e.serverId], let i = servers.firstIndex(where: { $0.id == e.serverId }) {
                servers[i].userCount = m.summary.userCount
            }
            // Missed while away (or simply old): already notified.
            let catchUp = catchingUp || Date().timeIntervalSince(e.date) > 30
            NotificationCenter.default.post(name: .monitorEvent, object: self, userInfo: ["ref": account.ref, "event": e, "catchUp": catchUp])
            changed()
        default:
            break
        }
    }

    private func changed() {
        NotificationCenter.default.post(name: .monitorChanged, object: self, userInfo: ["ref": account.ref])
    }
}

/// This install's monitored servers, connected to the service while the
/// app is in the foreground.
final class MonitorCenter {
    static let shared = MonitorCenter()

    /// The connection to the service, once this install has signed up.
    private(set) var connection: MonitorConnection?
    private var active = false
    /// Live servers whose monitors' notifications are held back, renewed
    /// until disconnecting.
    private var liveTimers: [String: Timer] = [:]


    private init() {
        // Nothing is connected live when the app starts.
        MonitorLiveServers.clear()
        MonitorAccountStore.migrateToICloudKeychain()
        reload()
        NotificationCenter.default.addObserver(self, selector: #selector(didBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(didEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    func connection(ref: String) -> MonitorConnection? {
        connection?.account.ref == ref ? connection : nil
    }

    /// The Monitor this iPhone uses: your own, or else TeamTalk NG's (both
    /// kept in iCloud Keychain, which may have brought them from another
    /// iPhone, or kept them through a reinstall).
    func reload() {
        var account = MonitorAccountStore.own ?? MonitorAccountStore.ngAccount
        if account == nil {
            // Two sign-ups (an iPhone that signed up before iCloud Keychain
            // brought the first): keep the oldest and fold the others into it.
            let accounts = MonitorAccountStore.hosted.filter { $0.baseURL == MonitorService.baseURL }
            account = accounts.min { $0.deviceID < $1.deviceID }
            if let account, accounts.count > 1 {
                merge(accounts.filter { $0.ref != account.ref }, into: account)
            }
        }
        if let account {
            if let connection, connection.account.ref == account.ref {
                connection.update(account: account)
            } else {
                connection?.stop()
                connection = MonitorConnection(account: account)
            }
        } else {
            connection?.stop()
            connection = nil
        }
        if active || UIApplication.shared.applicationState == .active {
            active = true
            connection?.start()
        }
        NotificationCenter.default.post(name: .monitorChanged, object: nil)
    }

    @objc private func didBecomeActive() {
        active = true
        Task { @MainActor in await leaveNGAccount() }
        // iCloud Keychain may have brought a sign-up meanwhile.
        reload()
        connection?.start()
        // Sound events may have been changed meanwhile.
        MonitorNotificationSounds.refresh()
    }

    @objc private func didEnterBackground() {
        // Push notifications take over in the background.
        active = false
        connection?.stop()
    }

    /// Sign this install up with TeamTalk NG's Monitor.
    @MainActor
    func signUp() async throws -> MonitorAccount {
        let result = try await MonitorAPI.register(baseURL: MonitorService.baseURL, deviceName: UIDevice.current.name)
        let account = MonitorAccount(ref: UUID().uuidString, name: result.name, baseURL: MonitorService.baseURL,
                                     token: result.token, pushKey: result.pushKey, deviceID: result.deviceId)
        MonitorAccountStore.save(account)
        return account
    }

    /// The connection, signing this install up first if needed.
    @MainActor
    func ensureSignedUp() async throws -> MonitorConnection {
        reload()
        if connection == nil { try await useHosted() }
        guard let connection else { throw MonitorError.notPaired }
        return connection
    }

    /// The service no longer knows this sign-up (it deleted them all on
    /// 2026-11-18): monitoring a server signs up again.
    @MainActor
    func forget(_ account: MonitorAccount) {
        MonitorAccountStore.remove(ref: account.ref)
        reload()
    }

    var leavingNGAccount = false
    private var merging = Set<String>()

    /// Fold other sign-ups of this person (no NG Account) into one.
    private func merge(_ others: [MonitorAccount], into account: MonitorAccount) {
        for other in others where !merging.contains(other.ref) {
            merging.insert(other.ref)
            Task { @MainActor in
                defer { merging.remove(other.ref) }
                do {
                    try await MonitorAPI(account: account).merge(otherToken: other.token)
                } catch MonitorError.refused(_) {
                    // Already merged (by another iPhone) or gone.
                } catch {
                    return
                }
                MonitorAccountStore.remove(ref: other.ref)
                // This iPhone's notifications now belong to the kept
                // sign-up, whose key opens them.
                MonitorNotifications.shared.registerIfAllowed()
                await connection?.refreshServers()
            }
        }
    }

    /// What monitoring a saved server starts with: its own nickname, else
    /// the Monitor's default, else the one in Settings.
    static func input(for server: Server) -> MonitorServerInput {
        func first(_ options: String?...) -> String {
            options.compactMap { $0?.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        }
        let d = UserDefaults.standard
        let nickname = first(server.nickname, MonitorDefaults.nickname, d.string(forKey: PREF_GENERAL_NICKNAME))
        return MonitorServerInput(
            name: server.name.isEmpty ? server.ipaddr : server.name,
            host: server.ipaddr,
            tcpPort: server.tcpport,
            encrypted: server.encrypted,
            nickname: nickname.isEmpty ? NSLocalizedString("Monitor", comment: "monitor server default nickname") : nickname,
            username: server.username,
            password: server.password,
            statusMsg: first(MonitorDefaults.status, d.string(forKey: PREF_GENERAL_STATUSMESSAGE)),
            statusMode: MonitorGender.statusMode(index: MonitorDefaults.gender ?? preferredGenderIndex()),
            channel: server.channel,
            channelPassword: server.chanpasswd,
            enabled: true)
    }

    static func same(_ server: Server, _ m: MonitorServerSummary) -> Bool {
        m.host.caseInsensitiveCompare(server.ipaddr) == .orderedSame && m.tcpPort == server.tcpport && m.username == server.username
    }

    /// The monitored server a saved server matches, if any.
    func monitored(_ server: Server) -> MonitorServerSummary? {
        connection?.servers.first { Self.same(server, $0) }
    }

    /// Start monitoring a server with these settings.
    @MainActor
    func monitor(_ input: MonitorServerInput) async throws {
        var connection = try await ensureSignedUp()
        do {
            try await connection.api.addServer(input)
        } catch MonitorError.notPaired {
            forget(connection.account)
            connection = try await ensureSignedUp()
            try await connection.api.addServer(input)
        }
        await connection.refreshServers()
    }

    /// The monitored servers at a live server's address (whatever account
    /// the monitor uses there).
    private func monitoredAtAddress(of server: Server) -> [MonitorServerSummary] {
        let host = server.ipaddr.trimmingCharacters(in: .whitespacesAndNewlines)
        return connection?.servers.filter {
            $0.host.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(host) == .orderedSame && $0.tcpPort == server.tcpport
        } ?? []
    }

    /// While connected to a server live, the Monitor keeps watching it, but
    /// sends this iPhone nothing about it. It's told so again and again, so
    /// closing the app brings the notifications back by itself.
    @MainActor
    func connectedLive(to server: Server) {
        let key = "\(server.ipaddr.lowercased()):\(server.tcpport)"
        liveTimers[key]?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 45, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.keepQuiet(server) }
        }
        liveTimers[key] = timer
        Task { @MainActor in
            await connection?.refreshServers()
            // (Disconnected meanwhile.)
            if timer.isValid { keepQuiet(server) }
        }
    }

    @MainActor
    private func keepQuiet(_ server: Server) {
        guard let connection else { return }
        for m in monitoredAtAddress(of: server) {
            MonitorLiveServers.mark(ref: connection.account.ref, serverID: m.id)
            Task { try? await connection.api.quiet(server: m.id, seconds: 120) }
        }
    }

    @MainActor
    func disconnectedLive(from server: Server) {
        let key = "\(server.ipaddr.lowercased()):\(server.tcpport)"
        liveTimers.removeValue(forKey: key)?.invalidate()
        guard let connection else { return }
        let ids = monitoredAtAddress(of: server).map(\.id)
        guard !ids.isEmpty else { return }
        ids.forEach { MonitorLiveServers.unmark(ref: connection.account.ref, serverID: $0) }
        // Even if the app goes to the background right away.
        let background = UIApplication.shared.beginBackgroundTask(withName: "MonitorUnquiet")
        Task { @MainActor in
            for id in ids { try? await connection.api.unquiet(server: id) }
            UIApplication.shared.endBackgroundTask(background)
        }
    }

    /// Servers builds up to 33 muted for being connected live (not by hand).
    private static let liveMutedKey = "MonitorLiveMutedServers"

    private var liveMuted: Set<Int> {
        get { Set(MonitorInstall.groupDefaults.array(forKey: Self.liveMutedKey) as? [Int] ?? []) }
        set { MonitorInstall.groupDefaults.set(Array(newValue), forKey: Self.liveMutedKey) }
    }

    func isLiveMuted(_ serverID: Int) -> Bool {
        liveMuted.contains(serverID)
    }

    /// Mute or unmute one server's notifications by hand. The monitor keeps
    /// watching it. A choice made by hand is never undone by connecting or
    /// disconnecting live.
    @MainActor
    func setMuted(_ serverID: Int, _ muted: Bool) async throws {
        guard let connection else { return }
        var prefs = try await connection.api.prefs()
        prefs.mutedServers.removeAll { $0 == serverID }
        if muted {
            prefs.mutedServers.append(serverID)
        }
        try await connection.api.setPrefs(prefs)
        var mine = liveMuted
        mine.remove(serverID)
        liveMuted = mine
        connection.prefs = prefs
        NotificationCenter.default.post(name: .monitorChanged, object: connection)
    }

    /// Nothing is connected live when the app starts: unmute what those
    /// builds left muted.
    @MainActor
    func unmuteLeftoverLiveServers() {
        let ids = liveMuted
        guard !ids.isEmpty, let api = connection?.api else { return }
        Task { @MainActor in
            guard var prefs = try? await api.prefs() else { return }
            prefs.mutedServers.removeAll { ids.contains($0) }
            if (try? await api.setPrefs(prefs)) != nil { liveMuted = [] }
        }
    }

    private static let genderGivenKey = "MonitorGenderGiven"

    /// Monitors set up before they had a gender log in as male: give them
    /// the gender in Settings, once. The service sets it without logging
    /// in again.
    @MainActor
    func giveMonitorsGender() {
        let defaults = MonitorInstall.groupDefaults
        guard !defaults.bool(forKey: Self.genderGivenKey), let connection else { return }
        let mode = MonitorGender.statusMode(index: preferredGenderIndex())
        Task { @MainActor in
            do {
                if mode != 0 {
                    for s in try await connection.api.servers() {
                        guard (try await connection.api.serverConfig(s.id).statusMode ?? 0) == 0 else { continue }
                        try await connection.api.changeServer(s) { $0.statusMode = mode }
                    }
                }
                defaults.set(true, forKey: Self.genderGivenKey)
            } catch {
                print("Could not give monitors a gender: \(error.localizedDescription)")
            }
        }
    }

    /// Stop using TeamTalk NG's Monitor: it forgets every server.
    @MainActor
    func stopEverything() async throws {
        guard let connection, connection.account.own == nil else { return }
        try await connection.api.unpair()
        MonitorAccountStore.remove(ref: connection.account.ref)
        reload()
    }
}
