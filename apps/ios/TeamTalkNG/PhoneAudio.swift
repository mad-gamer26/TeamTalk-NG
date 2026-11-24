import ReplayKit
import SwiftUI
import UIKit

/// Share Phone Audio: what the phone plays (other apps' sound, from the
/// broadcast extension) into my channel, through a TeamTalk login of its
/// own ("<me> - Phone audio"), as AudioNet streams do. My own login, voice
/// and microphone are untouched. It follows me from channel to channel.
@MainActor @Observable
final class PhoneAudioShare {
    /// The server it's going to, while sharing.
    private(set) var connection: ServerConnection?
    var isSharing: Bool { connection != nil }
    /// Where it should go when the extension starts (the server screen
    /// that asked, else one in a channel).
    @ObservationIgnored weak var wanted: ServerConnection?
    @ObservationIgnored weak var app: AppModel?

    @ObservationIgnored private var feed: ChannelFeed?
    @ObservationIgnored private let buffer = PhoneAudioBuffer()
    /// TeamTalk NG's own sound taken back out of the phone's (no feedback).
    @ObservationIgnored private let echo = PhoneAudioEcho()
    /// Reads what this app plays (the core's Played capture) every 20 ms.
    @ObservationIgnored private var playedTimer: DispatchSourceTimer?
    /// The phone-audio login's nickname, and its user id once seen.
    @ObservationIgnored private var companionName = ""
    @ObservationIgnored private var companionId: Int32?
    @ObservationIgnored private let sock = Sockets()
    @ObservationIgnored private var listening = false

    /// The extension's socket, served from launch (a socket touches no audio).
    func listen() {
        guard !listening, let path = PhoneAudioPipe.path, var addr = PhoneAudioPipe.address(path) else { return }
        unlink(path)
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, Darwin.listen(s, 2) == 0 else { close(s); return }
        listening = true
        let sock = self.sock, buffer = self.buffer, echo = self.echo
        Thread.detachNewThread { [weak self] in
            while true {
                let c = accept(s, nil, nil)
                if c < 0 {
                    if errno == EINTR { continue }
                    return
                }
                var one: Int32 = 1
                setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                // Asked on the main thread where it goes; answered "ok" or why not.
                let answer = DispatchQueue.main.sync { MainActor.assumeIsolated { self?.begin() ?? "error: TeamTalk NG isn't ready." } }
                let line = Array((answer + "\n").utf8)
                _ = line.withUnsafeBytes { PhoneAudioPipe.writeAll(c, $0) }
                guard answer == "ok" else { close(c); continue }
                sock.set(c)
                buffer.clear()
                // The sound, until the extension stops (or "stop" from here).
                var chunk = [Int16](repeating: 0, count: 4096)
                while true {
                    let n = chunk.withUnsafeMutableBytes { Darwin.read(c, $0.baseAddress, $0.count) }
                    if n <= 0 {
                        if n < 0 && errno == EINTR { continue }
                        break
                    }
                    // TeamTalk NG's own sound taken out first.
                    chunk.withUnsafeBufferPointer { echo.addShared(UnsafeBufferPointer(rebasing: $0[0..<(n / 2)]), out: buffer) }
                }
                sock.closeIt()
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended() } }
            }
        }
    }

    /// The extension started: where it goes. "ok", or "error: <words>".
    private func begin() -> String {
        if isSharing { return "error: TeamTalk NG is already sharing your phone's audio." }
        let all = app.map { Array($0.connections.values) } ?? []
        let candidates = [wanted].compactMap { $0 } + all.filter { $0.screenOpen } + all
        guard let c = candidates.first(where: { $0.isConnected && $0.hasAudio && ($0.snapshot?.myChannelId ?? 0) > 0 }),
              let snap = c.snapshot else {
            return "error: Join a channel in TeamTalk NG first, then share your phone's audio."
        }
        guard c.rights.multiLogin else {
            return "error: Your account on this server can't be logged in twice, so sharing your phone's audio would log you out. The server's owner can allow multiple logins for your account."
        }
        connection = c
        let nickname = "\(c.nameForOthers) - Phone audio"
        companionName = nickname
        companionId = nil
        startPlayed(c)
        let path = c.myChannelPath
        let options = c.companionOptions(nickname: nickname, channelPath: path, channelPassword: c.knownPassword(snap.myChannelId))
        let buffer = self.buffer
        let feed = ChannelFeed(read: { buffer.read(frames: $0) }, sampleRate: PhoneAudioPipe.sampleRate, channels: PhoneAudioPipe.channels)
        feed.path = path
        self.feed = feed
        Task {
            if let problem = await feed.start(options) {
                announce("Your phone's audio couldn't be shared: \(problem)")
                stop()
            } else {
                announce("Sharing your phone's audio in \(c.server.title).")
            }
        }
        return "ok"
    }

    /// Stops it from the app (More → Stop Sharing Phone Audio): the
    /// broadcast ends too.
    func stop() {
        sock.send("stop\n")
        sock.closeIt()
        ended()
    }

    private func ended() {
        guard let c = connection else { return }
        feed?.stop()
        feed = nil
        connection = nil
        stopPlayed(c)
        companionId = nil
        buffer.clear()
        announce("Stopped sharing your phone's audio in \(c.server.title).")
    }

    /// What this app plays from that server, read for the echo filter.
    private func startPlayed(_ c: ServerConnection) {
        echo.reset()
        let client = c.coreClient, echo = self.echo, buffer = self.buffer
        Task.detached { try? client.setCapture(what: .played, on: true) }
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "ttng.phoneaudio.played"))
        t.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
        // Made outside this main-thread class: a closure written here would
        // be the main thread's, and Swift stops the app when it runs on the
        // timer's queue (the crash of 2026-11-24).
        t.setEventHandler(handler: Self.pump(client: client, echo: echo, buffer: buffer))
        playedTimer = t
        t.resume()
    }

    /// The timer's work, on its own queue (not the main thread's), and a
    /// line a second in Documents/phoneaudio-log.txt (what the filter sees
    /// and does: read off the phone with devicectl to tune it).
    nonisolated private static func pump(client: TtClient, echo: PhoneAudioEcho, buffer: PhoneAudioBuffer) -> @Sendable () -> Void {
        let log = Log()
        return {
            let a = client.readCaptured(what: .played)
            echo.addPlayed(a.samples, rate: a.sampleRate, channels: a.channels)
            echo.drain(into: buffer)
            log.ticks += 1
            if a.sampleRate > 0 { log.format = "\(a.sampleRate) Hz \(a.channels) ch" }
            guard log.ticks % 50 == 0 else { return }
            let (st, lag) = echo.takeStats()
            func db(_ v: Float) -> String { v < 1 ? "-inf" : String(format: "%.0f", 20 * log10f(v / 32768)) }
            let removed = st.sharedRMS > 1 && st.outRMS > 0 ? String(format: "%.1f", 20 * log10f(st.sharedRMS / max(st.outRMS, 1))) : "-"
            let unfiltered = st.sharedFrames > 0 ? 100 * st.passedUnfiltered / st.sharedFrames : 0
            let line = "\(log.ticks / 50)s played \(db(st.playedRMS)) dB (\(log.format), \(st.playedFrames) frames) shared \(db(st.sharedRMS)) dB out \(db(st.outRMS)) dB removed \(removed) dB lag \(lag.map { "\($0 * 1000 / Int(PhoneAudioPipe.sampleRate)) ms" } ?? "not found") match \(String(format: "%.2f", st.score)) lag changes \(st.lagChanges) unfiltered \(unfiltered)%\n"
            log.write(line)
        }
    }

    /// The diagnostic log's file (started afresh each time sharing starts).
    private final class Log: @unchecked Sendable {
        var ticks = 0
        var format = "nothing played yet"
        private let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("phoneaudio-log.txt")
        init() { try? Data("Share Phone Audio diagnostics, \(Date())\n".utf8).write(to: url) }
        func write(_ line: String) {
            guard let h = try? FileHandle(forWritingTo: url) else { return }
            h.seekToEndOfFile()
            h.write(Data(line.utf8))
            try? h.close()
        }
    }

    private func stopPlayed(_ c: ServerConnection) {
        playedTimer?.cancel()
        playedTimer = nil
        let client = c.coreClient
        Task.detached { try? client.setCapture(what: .played, on: false) }
        echo.reset()
    }

    /// My channel changed (or I disconnected): it follows, or stops.
    func follow(_ c: ServerConnection) {
        guard c === connection, let feed else { return }
        // The phone-audio login, once it's there: not heard by me (nor sent
        // to me at all), so it's never played here to be captured again.
        if companionId == nil, let u = c.snapshot?.users.first(where: { $0.nickname == companionName && $0.id != c.snapshot?.myUserId }) {
            companionId = u.id
            c.setSubscription(u, .voice, false)
            c.setSubscription(u, .mediaFile, false)
        }
        guard c.isConnected || { if case .reconnecting = c.state { return true } else { return false } }() else {
            stop()
            return
        }
        let id = c.snapshot?.myChannelId ?? 0
        let path = id > 0 ? c.myChannelPath : ""
        guard feed.path != path else { return }
        feed.path = path
        feed.follow(path: path, password: c.knownPassword(id))
    }

    /// The extension's id, for iOS's "Start Broadcast" sheet.
    static var extensionId: String { (Bundle.main.bundleIdentifier ?? "") + ".PhoneAudio" }
}

/// The connected extension's socket (the reading thread and the app share it).
private final class Sockets: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32 = -1
    func set(_ f: Int32) { lock.lock(); fd = f; lock.unlock() }
    func send(_ s: String) {
        lock.lock(); let f = fd; lock.unlock()
        guard f >= 0 else { return }
        let b = Array(s.utf8)
        _ = b.withUnsafeBytes { PhoneAudioPipe.writeAll(f, $0) }
    }
    func closeIt() {
        lock.lock()
        if fd >= 0 { shutdown(fd, SHUT_RDWR); close(fd) }
        fd = -1
        lock.unlock()
    }
}

/// iOS's "Start Broadcast" sheet, opened from a menu item: its picker
/// (invisible here) is tapped for the person. Starting it is iOS's own
/// sheet, read by VoiceOver.
struct BroadcastPicker: UIViewRepresentable {
    /// Bumped to open the sheet.
    let opens: Int

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let p = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        p.preferredExtension = PhoneAudioShare.extensionId
        p.showsMicrophoneButton = false
        p.isAccessibilityElement = false
        p.accessibilityElementsHidden = true
        return p
    }

    func updateUIView(_ p: RPSystemBroadcastPickerView, context: Context) {
        guard opens != context.coordinator.opened else { return }
        context.coordinator.opened = opens
        guard opens > 0 else { return }
        for case let b as UIButton in p.subviews { b.sendActions(for: .touchUpInside) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var opened = 0 }
}

#if DEBUG
/// UI tests: the broadcast extension's side (the Simulator can't broadcast).
enum PhoneAudioTest {
    static func run(seconds: Double) -> String {
        guard let path = PhoneAudioPipe.path, var addr = PhoneAudioPipe.address(path) else { return "Phone audio: no path" }
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard ok == 0 else { close(s); return "Phone audio: no app listening" }
        let answer = PhoneAudioPipe.readLine(s) ?? "nothing"
        guard answer == "ok" else { close(s); return "Phone audio: \(answer)" }
        // A 440 Hz tone, stereo, kept to real time by the clock (what's due
        // since the start is sent each round, however long a round took).
        let rate = Int(PhoneAudioPipe.sampleRate)
        let start = Date()
        Thread.detachNewThread {
            var t = 0
            while Date().timeIntervalSince(start) < seconds {
                let due = Int(Date().timeIntervalSince(start) * Double(rate)) - t
                if due > 0 {
                    var block = [Int16](repeating: 0, count: due * 2)
                    for i in 0..<due {
                        let v = Int16(8000 * sin(2 * Double.pi * 440 * Double(t + i) / Double(rate)))
                        block[2 * i] = v
                        block[2 * i + 1] = v
                    }
                    t += due
                    if !block.withUnsafeBytes({ PhoneAudioPipe.writeAll(s, $0) }) { break }
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
            close(s)
        }
        return "Phone audio: ok"
    }
}
#endif
