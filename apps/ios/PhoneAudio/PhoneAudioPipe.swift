import Foundation

/// The phone's audio from the broadcast extension (other apps' sound,
/// through ReplayKit) to the app, which sends it into a channel: a Unix
/// socket in the App Group's container. The extension sends 48 kHz stereo
/// 16-bit samples, interleaved; the app answers one line, "ok" or
/// "error: <words>", and later "stop" to end the broadcast from the app.
enum PhoneAudioPipe {
    static let sampleRate: UInt32 = 48_000
    static let channels: UInt32 = 2

    /// The socket's path ("pa" in the group's container: Unix socket paths
    /// are short).
    static var path: String? {
        #if targetEnvironment(simulator)
        // The Simulator's group folder is too deep for a socket's 104
        // characters (and it can't broadcast: only the UI tests use this).
        // One per Simulator (the UI tests run several at once).
        let sim = String((ProcessInfo.processInfo.environment["SIMULATOR_UDID"] ?? "\(getuid())").prefix(8))
        return "/tmp/ttng-pa-\(sim)"
        #else
        // On the iPhone: /private/var/mobile/Containers/Shared/AppGroup/<id>/pa, 87.
        let group = Bundle.main.object(forInfoDictionaryKey: "TTNGAppGroup") as? String ?? ""
        guard !group.isEmpty, let dir = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
        return dir.appendingPathComponent("pa").path
        #endif
    }

    static func address(_ path: String) -> sockaddr_un? {
        var a = sockaddr_un()
        a.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: a.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &a.sun_path) { p in
            for (i, b) in bytes.enumerated() { p[i] = b }
            p[bytes.count] = 0
        }
        return a
    }

    /// Writes all of `data` (false: the other side went away).
    static func writeAll(_ fd: Int32, _ data: UnsafeRawBufferPointer) -> Bool {
        var off = 0
        while off < data.count {
            let n = Darwin.write(fd, data.baseAddress! + off, data.count - off)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                return false
            }
            off += n
        }
        return true
    }

    /// One line (without its newline), or nil when the socket closed.
    static func readLine(_ fd: Int32) -> String? {
        var bytes: [UInt8] = []
        var c: UInt8 = 0
        while true {
            let n = Darwin.read(fd, &c, 1)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
            }
            if c == 10 { return String(decoding: bytes, as: UTF8.self) }
            bytes.append(c)
            if bytes.count > 1000 { return String(decoding: bytes, as: UTF8.self) }
        }
    }
}

/// What arrived from the extension, read at the channel's pace. iOS
/// hands over other apps' sound in uneven bursts, so it's a small jitter
/// buffer: playing starts once 120 ms are in, a run dry waits for 120 ms
/// again (a short pause rather than a stutter of silence and scraps), and
/// more than a third of a second is trimmed back, so it never lags.
final class PhoneAudioBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Int16] = []
    private var playing = false
    private static let perMs = Int(PhoneAudioPipe.sampleRate * PhoneAudioPipe.channels) / 1000
    private let prefill = 120 * perMs
    private let most = 330 * perMs

    func append(_ s: UnsafeBufferPointer<Int16>) {
        lock.lock()
        samples.append(contentsOf: s)
        // Too far behind (the two clocks drift): back to the prefill.
        if samples.count > most { samples.removeFirst(samples.count - prefill) }
        lock.unlock()
    }

    /// `frames` frames (stereo): the sound, or silence while it fills.
    func read(frames: UInt32) -> [Int16] {
        let want = Int(frames * PhoneAudioPipe.channels)
        lock.lock()
        defer { lock.unlock() }
        if !playing && samples.count >= prefill { playing = true }
        guard playing, samples.count >= want else {
            // Run dry: wait for the prefill again (what's left plays then).
            playing = false
            return [Int16](repeating: 0, count: want)
        }
        let out = Array(samples.prefix(want))
        samples.removeFirst(want)
        return out
    }

    func clear() {
        lock.lock()
        samples.removeAll()
        playing = false
        lock.unlock()
    }
}
