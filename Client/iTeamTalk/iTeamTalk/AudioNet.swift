import AVFoundation
import Foundation
import Observation
import Security
import UIKit

// AudioNet in TeamTalk NG (the owner's design, 2026-11-16):
// * signed in to any number of AudioNet accounts, each as a visitor (no
//   device is added to the account; the visitor's token is kept in the
//   keychain, on this iPhone only);
// * a device's sound into a TeamTalk channel: each such stream has a
//   TeamTalk login of its own (named from Settings, "Matthew - Microphone"),
//   which follows me from channel to channel and sends the sound as its
//   voice, so my own talking and file streaming are untouched and the
//   others can set each stream's volume. An account that can't be logged in
//   twice sends it with the audio file streamed instead (or as the voice);
// * the channel's sound (everyone I hear) or my microphone sent to one of
//   my AudioNet devices' outputs.
// Each stream has its own volume and mute, shown while it streams.

/// One signed-in AudioNet account.
@MainActor @Observable
final class AudioNetAccount: Identifiable {
    enum State: Equatable {
        case idle, connecting, connected
        case problem(String)
    }

    let login: VisitorLogin
    nonisolated let id: String
    var state: State = .idle
    var devices: [Device] = []
    @ObservationIgnored var client: Client?
    @ObservationIgnored var generation = 0

    init(login: VisitorLogin) {
        self.login = login
        id = "\(login.serverUrl)|\(login.username)"
    }

    /// "matthew on audionet.example.com".
    var name: String {
        let host = URL(string: login.serverUrl)?.host ?? login.serverUrl
        return "\(login.username) on \(host)"
    }

    var stateText: String {
        switch state {
        case .idle: "Not connected"
        case .connecting: "Connecting"
        case .connected: "Connected"
        case .problem(let p): p
        }
    }
}

/// A stream TeamTalk NG runs: a device's sound into a channel, or the
/// channel's sound or my microphone to a device.
@MainActor @Observable
final class AudioNetStream: Identifiable {
    enum Kind: Equatable {
        case intoChannel
        case toDevice(Capture)
    }

    let id = UUID()
    let kind: Kind
    let accountId: String
    /// What it is, in words ("Microphone from Mac into Lobby on My server").
    let title: String
    var sessionId: String?
    var state = "Starting"
    /// 0 to 1 (AudioNet's slider: heard on a square curve), and mute.
    var volume: Double = 1
    var muted = false
    weak var connection: MainTabBarController?
    @ObservationIgnored var feed: ChannelFeed?
    /// Sent with my own streaming, without a login of its own.
    @ObservationIgnored var mixed = false

    init(kind: Kind, accountId: String, title: String, connection: MainTabBarController) {
        self.kind = kind
        self.accountId = accountId
        self.title = title
        self.connection = connection
    }
}

@MainActor @Observable
final class AudioNetStore {
    static let shared = AudioNetStore()

    private(set) var accounts: [AudioNetAccount] = []
    private(set) var streams: [AudioNetStream] = []
    /// The AudioNet screen is open: accounts stay connected (their devices
    /// listed) while it is, or while they have streams.
    var screenOpen = false { didSet { updateConnections() } }
    /// The name an AudioNet stream's TeamTalk login has (%nickname%,
    /// %source%, %device%).
    var loginName: String {
        didSet { UserDefaults.standard.set(loginName, forKey: "audioNetLoginName") }
    }
    static let defaultLoginName = "%nickname% - %source%"

    /// Captures shared by the streams that send them (one reader each).
    @ObservationIgnored private var hubs: [CaptureHub] = []

    private init() {
        loginName = UserDefaults.standard.string(forKey: "audioNetLoginName") ?? Self.defaultLoginName
        accounts = Self.loadLogins().map(AudioNetAccount.init)
    }

    // MARK: Accounts

    func signIn(server: String, username: String, password: String) async -> String? {
        let server = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(server, forKey: "audioNetServer")
        let r = await Task.detached { Result { try visitorSignIn(serverUrl: server, username: username, password: password) } }.value
        switch r {
        case .success(let l):
            let a = AudioNetAccount(login: l)
            if let old = accounts.first(where: { $0.id == a.id }) { signOut(old) }
            accounts.append(a)
            saveLogins()
            updateConnections()
            return nil
        case .failure(let e):
            return Self.words(e)
        }
    }

    func signOut(_ a: AudioNetAccount) {
        for s in streams where s.accountId == a.id { stop(s, said: nil) }
        disconnect(a)
        accounts.removeAll { $0.id == a.id }
        saveLogins()
        let l = a.login
        // Ends the visitor's session; nothing else is left (no device added).
        Task.detached { _ = try? visitorSignOut(login: l) }
    }

    func signOutAll() { accounts.forEach(signOut) }

    func account(_ id: String) -> AudioNetAccount? { accounts.first { $0.id == id } }

    private func updateConnections() {
        for a in accounts {
            let needed = screenOpen || streams.contains { $0.accountId == a.id }
            if needed && a.client == nil { connect(a) } else if !needed && a.client != nil { disconnect(a) }
        }
    }

    private func connect(_ a: AudioNetAccount) {
        a.generation += 1
        let c = Client.visitor(login: a.login, appName: "TeamTalk NG", listener: Events(owner: self, account: a.id, generation: a.generation))
        a.client = c
        a.state = .connecting
        c.start()
    }

    private func disconnect(_ a: AudioNetAccount) {
        a.generation += 1
        let c = a.client
        a.client = nil
        a.state = .idle
        a.devices = []
        Task.detached { c?.stop() }
    }

    fileprivate func handle(_ event: Event, account id: String, generation g: Int) {
        guard let a = account(id), a.generation == g else { return }
        switch event {
        case .connected:
            a.state = .connected
            a.client?.refreshDevices()
        case .disconnected(let reason):
            a.state = reason.isEmpty ? .connecting : .problem("Reconnecting: \(reason)")
        case .devices(let list):
            a.devices = list
        case .deviceChanged(let d):
            if let i = a.devices.firstIndex(where: { $0.nodeId == d.nodeId }) { a.devices[i] = d } else { a.devices.append(d) }
        case .deviceGone(let node):
            a.devices.removeAll { $0.nodeId == node }
        case .stream(let session, let state, let detail):
            guard let s = streams.first(where: { $0.sessionId == session }) else { return }
            switch state {
            case .starting: s.state = "Starting"
            case .active: s.state = "Streaming"
            case .ended: stop(s, said: "\(s.title) stopped.")
            case .failed: stop(s, said: detail.isEmpty ? "\(s.title) failed." : "\(s.title) failed: \(detail)")
            }
        case .streamEnded(let session, let reason):
            if let s = streams.first(where: { $0.sessionId == session }) {
                stop(s, said: reason.isEmpty ? "\(s.title) stopped." : "\(s.title) stopped: \(reason)")
            }
        case .controlResult(_, _, let error):
            // Done: the device's new state comes as deviceChanged.
            if let error { announce(error) }
        case .serverProblem(let message):
            a.state = .problem(message)
        case .stopped(let error):
            if let error { a.state = .problem(error) }
        default:
            break
        }
    }

    // MARK: Another device's sound settings

    /// Asks a device to change one of its sound settings (the answer and
    /// its new state come as events).
    func changeSound(_ a: AudioNetAccount, _ d: Device, _ change: SoundChange) {
        guard let c = a.client else { announce("This AudioNet account isn't connected."); return }
        do {
            _ = try c.control(nodeId: d.nodeId, change: change)
        } catch {
            announce("The change couldn't be sent: \(Self.words(error))")
        }
    }

    // MARK: Streams

    /// A device's sound into my channel on `c`. A message when it can't.
    func sendIntoChannel(_ device: Device, _ source: Source, account a: AudioNetAccount, on c: MainTabBarController) -> String? {
        guard let client = a.client else { return "\(a.name) isn't connected yet." }
        guard let tt = c.teamTalkInstance, TT_GetMyChannelID(tt) > 0 else { return "Join a channel first." }
        guard c.canSendAudioNet() else { return NSLocalizedString("You cannot send audio in this channel.", comment: "audionet") }
        let channel = TT_GetMyChannelID(tt)
        // Without multiple logins, the stream's login would log me out.
        let own = TT_GetMyUserRights(tt) & USERRIGHT_MULTI_LOGIN.rawValue != 0
        let format = c.audioNetFormat()
        let into = channel == TT_GetRootChannelID(tt) ? "the root channel" : getChannel(ChannelActions.channel(channel, tt), strprop: NAME)
        let s = AudioNetStream(kind: .intoChannel, accountId: a.id, title: "\(source.name) from \(device.name) into \(into)", connection: c)
        let tap = AudioTap(name: "TeamTalk NG", sampleRate: format.rate, channels: format.channels)
        if !own { stopMixed(c) }
        do { s.sessionId = try client.listen(nodeId: device.nodeId, sourceId: source.id, outputId: tap.destinationId()) } catch { return Self.words(error) }
        streams.append(s)
        guard own else {
            s.mixed = true
            guard let problem = c.startAudioNet(tap) else { return nil }
            stop(s, said: nil)
            return problem
        }
        let nickname = loginName
            .replacingOccurrences(of: "%nickname%", with: getDisplayName(PeopleActions.user(TT_GetMyUserID(tt), tt)))
            .replacingOccurrences(of: "%source%", with: source.name)
            .replacingOccurrences(of: "%device%", with: device.name)
        s.feed = ChannelFeed(server: c.server, nickname: nickname, channel: ChannelActions.path(channel, tt), password: c.channelPassword(channel),
                             sampleRate: format.rate, channels: format.channels, read: { tap.read(frames: $0) }) { [weak self, weak s] problem in
            guard let self, let s else { return }
            self.stop(s, said: "\(s.title) stopped: \(problem)")
        }
        return nil
    }

    /// The stream sent with my own streaming, if any (it ended there).
    func stopMixed(_ c: MainTabBarController) {
        for s in streams where s.mixed && s.connection === c { stop(s, said: nil) }
    }

    /// The channel's sound or my microphone (from `c`) to a device's output.
    func sendToDevice(_ what: Capture, _ device: Device, _ output: Output, account a: AudioNetAccount, from c: MainTabBarController) async -> String? {
        guard let client = a.client else { return "\(a.name) isn't connected yet." }
        guard let tt = c.teamTalkInstance, TT_GetMyChannelID(tt) > 0 else { return "Join a channel first." }
        let hub = hubs.first { $0.tt == tt && $0.what == what } ?? CaptureHub(tt, what)
        if !hubs.contains(where: { $0 === hub }) { hubs.append(hub) }
        guard let format = await hub.start() else {
            close(hub)
            return what == .channel ? "The channel's sound couldn't be captured." : "The microphone couldn't be captured. Turn it on first."
        }
        let source = AppSource(name: what == .channel ? "TeamTalk channel" : "TeamTalk microphone", sampleRate: format.rate, channels: format.channels)
        let session: String
        do { session = try client.send(nodeId: device.nodeId, sourceId: source.sourceId(), outputId: output.id) } catch {
            close(hub)
            return Self.words(error)
        }
        hub.sources[session] = source
        let s = AudioNetStream(kind: .toDevice(what), accountId: a.id,
                               title: "\(what == .channel ? "The channel's sound" : "My microphone") to \(output.name) on \(device.name)", connection: c)
        s.sessionId = session
        streams.append(s)
        return nil
    }

    private func close(_ hub: CaptureHub) {
        guard hub.sources.isEmpty else { return }
        hub.stop()
        hubs.removeAll { $0 === hub }
    }

    /// Some sound being captured arrived; false when it's for something else.
    func captured(_ user: INT32, _ tt: TTClient?) -> Bool {
        guard let hub = hubs.first(where: { $0.tt == tt && $0.what.user == user }) else { return false }
        hub.read()
        return true
    }

    func setVolume(_ s: AudioNetStream, _ volume: Double, muted: Bool) {
        s.volume = volume
        s.muted = muted
        guard let id = s.sessionId else { return }
        account(s.accountId)?.client?.setStreamVolume(sessionId: id, volume: Float(volume), muted: muted)
    }

    /// Stops a stream (and says `said`, when given).
    func stop(_ s: AudioNetStream, said: String?) {
        guard streams.contains(where: { $0 === s }) else { return }
        streams.removeAll { $0 === s }
        if let id = s.sessionId { account(s.accountId)?.client?.stopStream(sessionId: id) }
        s.feed?.stop()
        s.feed = nil
        if s.mixed { s.connection?.stopAudioNet() }
        if let id = s.sessionId {
            for hub in hubs where hub.sources.removeValue(forKey: id) != nil { close(hub) }
        }
        if let said { announce(said) }
        updateConnections()
    }

    func stopAll(for c: MainTabBarController) {
        for s in streams where s.connection === c { stop(s, said: nil) }
    }

    /// I joined or left a channel: its streams' logins follow.
    func follow(_ c: MainTabBarController) {
        guard let tt = c.teamTalkInstance else { return }
        let channel = TT_GetMyChannelID(tt)
        for s in streams where s.connection === c {
            s.feed?.follow(channel > 0 ? ChannelActions.path(channel, tt) : "", password: c.channelPassword(channel))
        }
    }

    // MARK: Words and the keychain

    static func words(_ e: Error) -> String {
        if let e = e as? AudioNetError { return "\(e)".replacingOccurrences(of: "message: ", with: "") }
        return e.localizedDescription
    }

    private static let keychain: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "AudioNet sign-in",
    ]

    private static func item(_ account: String) -> [String: Any] {
        var q = keychain
        q[kSecAttrAccount as String] = account
        return q
    }

    /// Every visitor sign-in (the one from before several accounts too).
    private static func loadLogins() -> [VisitorLogin] {
        func read(_ account: String) -> Data? {
            var q = item(account)
            q[kSecReturnData as String] = true
            var out: CFTypeRef?
            return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
        }
        func login(_ f: [String: String]) -> VisitorLogin? {
            guard let s = f["server_url"], let u = f["username"], let t = f["token"] else { return nil }
            return VisitorLogin(serverUrl: s, username: u, token: t)
        }
        if let d = read("visitors"), let list = try? JSONSerialization.jsonObject(with: d) as? [[String: String]] {
            return list.compactMap(login)
        }
        if let d = read("visitor"), let f = try? JSONSerialization.jsonObject(with: d) as? [String: String], let l = login(f) {
            return [l]
        }
        return []
    }

    private func saveLogins() {
        let list = accounts.map { ["server_url": $0.login.serverUrl, "username": $0.login.username, "token": $0.login.token] }
        guard let d = try? JSONSerialization.data(withJSONObject: list) else { return }
        SecItemDelete(Self.item("visitors") as CFDictionary)
        SecItemDelete(Self.item("visitor") as CFDictionary)
        var q = Self.item("visitors")
        q[kSecValueData as String] = d
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }

    private final class Events: EventListener, @unchecked Sendable {
        weak var owner: AudioNetStore?
        let account: String
        let generation: Int
        init(owner: AudioNetStore, account: String, generation: Int) {
            self.owner = owner
            self.account = account
            self.generation = generation
        }
        func onEvent(event: Event) {
            let account = account, generation = generation
            Task { @MainActor [weak owner] in owner?.handle(event, account: account, generation: generation) }
        }
    }
}

// MARK: Into a channel: a TeamTalk login of its own

/// An AudioNet stream's TeamTalk login: no sound devices; it sends what
/// `read` gives as its voice, by the clock (the reads set the stream's pace).
final class ChannelFeed: @unchecked Sendable {
    private let server: Server
    private let nickname: String
    private let rate: UInt32
    private let channels: UInt32
    private let read: (UInt32) -> [Int16]
    private let ended: @MainActor (String) -> Void
    private let queue = DispatchQueue(label: "ttng.audionet.feed")

    // On the queue.
    private let tt: TTClient
    private var timer: DispatchSourceTimer?
    private var path: String
    private var password: String
    private var login: INT32 = -1
    private var join: INT32 = -1
    private var loggedInOnce = false
    private var retry: Date?
    private var started = Date()
    private var sentFrames = 0

    /// `ended`: it couldn't log in, or was logged out, and why.
    init(server: Server, nickname: String, channel: String, password: String, sampleRate: UInt32, channels: UInt32,
         read: @escaping (UInt32) -> [Int16], ended: @escaping @MainActor (String) -> Void) {
        self.server = server
        self.nickname = nickname
        path = channel
        self.password = password
        rate = sampleRate
        self.channels = channels
        self.read = read
        self.ended = ended
        Self.keepAudioSession()
        tt = TT_InitTeamTalkPoll()!
        queue.async { [self] in
            connect()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
            t.setEventHandler { [weak self] in self?.tick() }
            timer = t
            t.resume()
        }
    }

    /// The SDK sets the audio session its own way when another client starts
    /// (on its own thread, a moment later): put back as it was.
    private static func keepAudioSession() {
        let session = AVAudioSession.sharedInstance()
        let was = (session.category, session.mode, session.categoryOptions)
        for delay in [0.3, 1.0, 2.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard (session.category, session.mode, session.categoryOptions) != was else { return }
                try? session.setCategory(was.0, mode: was.1, options: was.2)
            }
        }
    }

    private func connect() {
        guard setupEncryption(tt, server: server),
              TT_Connect(tt, server.ipaddr, INT32(server.tcpport), INT32(server.udpport), 0, 0, server.encrypted ? TRUE : FALSE) != FALSE else {
            return again("The stream's TeamTalk login couldn't connect.")
        }
    }

    /// Lost: tried again, once it has been logged in.
    private func again(_ problem: String) {
        TT_Disconnect(tt)
        if loggedInOnce { retry = Date().addingTimeInterval(3) } else { fail(problem) }
    }

    private func fail(_ problem: String) {
        timer?.cancel()
        timer = nil
        Task { @MainActor [ended] in ended(problem) }
    }

    private func logIn(_ username: String, _ password: String) {
        login = TT_DoLoginEx(tt, nickname, username, password, "TeamTalk NG AudioNet")
    }

    private func tick() {
        if let retry, retry < Date() {
            self.retry = nil
            connect()
        }
        var m = TTMessage(), wait: INT32 = 0
        while timer != nil, TT_GetMessage(tt, &m, &wait) != FALSE { handle(&m) }
        if timer != nil { pump() }
    }

    private func handle(_ m: inout TTMessage) {
        switch m.nClientEvent {
        case CLIENTEVENT_CON_SUCCESS:
            guard server.usesBearWare else { return logIn(server.username, server.password) }
            var p = ServerProperties()
            TT_GetServerProperties(tt, &p)
            let token = fromTTString(p.szAccessToken)
            Task { [self] in
                do {
                    let username = try await BearWare.login(accessToken: token)
                    queue.async { if self.timer != nil { self.logIn(username, "") } }
                } catch {
                    queue.async { if self.timer != nil { self.fail(error.localizedDescription) } }
                }
            }
        case CLIENTEVENT_CON_FAILED, CLIENTEVENT_CON_LOST, CLIENTEVENT_CON_CRYPT_ERROR:
            again("The stream's TeamTalk login couldn't connect.")
        case CLIENTEVENT_CMD_MYSELF_LOGGEDOUT:
            fail("The server logged it out.")
        case CLIENTEVENT_CMD_MYSELF_KICKED:
            fail("It was kicked.")
        case CLIENTEVENT_CMD_SUCCESS where m.nSource == login:
            loggedInOnce = true
            joinChannel()
        case CLIENTEVENT_CMD_ERROR where m.nSource == login || m.nSource == join:
            fail(getClientErrorMsg(getClientErrorMsg(&m).pointee, strprop: ERRMESSAGE))
        default: break
        }
    }

    private func joinChannel() {
        if path.isEmpty {
            TT_DoLeaveChannel(tt)
        } else {
            let id = TT_GetChannelIDFromPath(tt, path)
            if id != TT_GetMyChannelID(tt) { join = TT_DoJoinChannelByID(tt, id, password) }
        }
    }

    func follow(_ path: String, password: String) {
        queue.async { [self] in
            guard path != self.path else { return }
            self.path = path
            self.password = password
            if timer != nil, TT_GetFlags(tt) & CLIENT_AUTHORIZED.rawValue != 0 { joinChannel() }
        }
    }

    private func pump() {
        // The frames due by now; at most 200 ms at once (after a stall).
        let due = Int(Date().timeIntervalSince(started) * Double(rate))
        var frames = due - sentFrames
        if frames <= 0 { return }
        if frames > Int(rate) / 5 {
            sentFrames = due - Int(rate) / 5
            frames = Int(rate) / 5
        }
        var samples = read(UInt32(frames))
        sentFrames += frames
        guard TT_GetMyChannelID(tt) > 0, !samples.isEmpty else { return }
        samples.withUnsafeMutableBufferPointer { p in
            var block = AudioBlock()
            block.nStreamID = 1
            block.nSampleRate = INT32(rate)
            block.nChannels = INT32(channels)
            block.nSamples = INT32(p.count / Int(channels))
            block.lpRawAudio = UnsafeMutableRawPointer(p.baseAddress)
            // A full queue drops the block (the stream catches up).
            TT_InsertAudioBlock(tt, &block)
        }
    }

    func stop() {
        // On the feeding queue: no block goes in after this. Then logged
        // out without "ending" the inserted audio first: an end makes the
        // SDK's audio thread drain its queue and then set a timer on the
        // connection, which crashed the app (in the SDK) when the logout
        // closed it meanwhile. Without one, closing just stops that thread.
        queue.async { [self] in
            timer?.cancel()
            timer = nil
        }
    }

    deinit {
        TT_Disconnect(tt)
        TT_CloseTeamTalk(tt)
    }
}

// MARK: To a device: the channel's sound or my microphone

enum Capture {
    case channel, microphone

    var user: INT32 { self == .channel ? INT32(TT_MUXED_USERID) : INT32(TT_LOCAL_USERID) }
    var streams: UINT32 { STREAMTYPE_VOICE.rawValue | (self == .channel ? STREAMTYPE_MEDIAFILE_AUDIO.rawValue : 0) }
}

/// One capture from a connection, written to every AppSource sending it.
@MainActor
final class CaptureHub {
    let tt: TTClient
    let what: Capture
    var sources: [String: AppSource] = [:]
    private var format: (rate: UInt32, channels: UInt32)?

    init(_ tt: TTClient, _ what: Capture) {
        self.tt = tt
        self.what = what
    }

    /// Capturing, its format known (it comes with the first sound); nil when
    /// it can't capture.
    func start() async -> (rate: UInt32, channels: UInt32)? {
        if let format { return format }
        guard TT_EnableAudioBlockEvent(tt, what.user, what.streams, TRUE) != FALSE else { return nil }
        for _ in 0..<50 where format == nil { try? await Task.sleep(for: .milliseconds(40)) }
        return format
    }

    func read() {
        guard let block = TT_AcquireUserAudioBlock(tt, what.streams, what.user) else { return }
        defer { TT_ReleaseUserAudioBlock(tt, block) }
        let b = block.pointee
        guard let raw = b.lpRawAudio, b.nSamples > 0, b.nChannels > 0 else { return }
        let now = (rate: UInt32(b.nSampleRate), channels: UInt32(b.nChannels))
        if format == nil { format = now }
        guard let format, format == now, !sources.isEmpty else { return }
        let n = Int(b.nSamples * b.nChannels)
        let samples = UnsafeBufferPointer(start: raw.assumingMemoryBound(to: Int16.self), count: n).map { Float($0) / 32768 }
        for s in sources.values { _ = s.write(samples: samples) }
    }

    func stop() {
        // Not on a closed client: its sources stop before it closes.
        TT_EnableAudioBlockEvent(tt, what.user, what.streams, FALSE)
    }
}

/// The tap the channel streamer reads, swapped when another sound is
/// chosen while sending. Read on the streamer's thread.
final class AudioNetTapReader: @unchecked Sendable {
    private let lock = NSLock()
    private var current: AudioTap?

    var tap: AudioTap? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }

    /// `frames` frames of interleaved 16-bit samples; silence without a tap.
    func read(frames: Int, channels: Int) -> [Int16] {
        guard let tap else { return [Int16](repeating: 0, count: frames * channels) }
        return tap.read(frames: UInt32(frames))
    }
}
