/*
 * Live audio as a "file" TeamTalk's media file stream can play: a named pipe
 * carrying endless Matroska (uncompressed, one cluster for each 20 msec). The
 * TeamTalk library is BearWare's own, unchanged, so it knows nothing of live
 * sources. Matroska because its blocks have timestamps: without them the
 * library reads 4 seconds ahead before starting, and stays that far behind.
 */

import Foundation

final class LiveAudioPipe: @unchecked Sendable {
    /// What to give the library as the media file's name.
    let path: String

    private let fd: Int32
    private let sampleRate: Int
    private let channels: Int
    private let pull: (Int) -> [Int16]
    private let lock = NSLock()
    private var stopped = false

    /// Blocks of silence sent ahead, so the library never waits for sound
    /// not made yet.
    private static let leadBlocks = 4

    /// `pull` gives the next frames of interleaved 16-bit samples, 20 msec
    /// at a time, on this pipe's own thread.
    init?(sampleRate: Int, channels: Int, pull: @escaping (Int) -> [Int16]) {
        path = FileManager.default.temporaryDirectory.appendingPathComponent("live-\(UUID().uuidString).mkv").path
        self.sampleRate = sampleRate
        self.channels = channels
        self.pull = pull
        guard mkfifo(path, 0o600) == 0 else { return nil }
        // Open both ways: opening doesn't wait for the library, and the
        // library never sees an end until this closes.
        fd = open(path, O_RDWR | O_NONBLOCK)
        guard fd >= 0 else {
            unlink(path)
            return nil
        }
    }

    func start() {
        let thread = Thread { [self] in run() }
        thread.name = "Live audio"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Call once the library has stopped reading.
    func stop() {
        lock.withLock { stopped = true }
    }

    private func run() {
        var pending = header()
        let block = sampleRate / 50
        var time = 0
        for _ in 0..<Self.leadBlocks {
            pending += cluster([Int16](repeating: 0, count: block * channels), at: &time)
        }
        // With the library paused nothing more is taken from the source.
        let most = pending.count * 2
        var next = DispatchTime.now().uptimeNanoseconds
        while lock.withLock({ !stopped }) {
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= next {
                if pending.count > most {
                    next = now
                } else {
                    pending += cluster(pull(block), at: &time)
                    next += 20_000_000
                }
            }
            if !pending.isEmpty {
                let written = pending.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                if written > 0 { pending.removeFirst(written) }
            }
            usleep(4000)
        }
        close(fd)
        unlink(path)
    }

    // MARK: Matroska

    private func element(_ id: UInt32, _ content: [UInt8]) -> [UInt8] {
        bytes(UInt64(id)) + bytes(UInt64(0x1000_0000 | content.count)) + content
    }

    /// Big endian, without leading zeros.
    private func bytes(_ value: UInt64) -> [UInt8] {
        let all = withUnsafeBytes(of: value.bigEndian, Array.init)
        return Array(all[(all.firstIndex { $0 != 0 } ?? 7)...])
    }

    private func number(_ id: UInt32, _ value: Int) -> [UInt8] {
        element(id, bytes(UInt64(value)))
    }

    private func header() -> [UInt8] {
        let audio = element(0xB5, withUnsafeBytes(of: Float(sampleRate).bitPattern.bigEndian, Array.init))
            + number(0x9F, channels) + number(0x6264, 16)
        let track = number(0xD7, 1) + number(0x73C5, 1) + number(0x83, 2)
            + element(0x86, Array("A_PCM/INT/LIT".utf8)) + element(0xE1, audio)
        return element(0x1A45_DFA3, element(0x4282, Array("matroska".utf8)) + number(0x4287, 4) + number(0x4285, 2))
            // The segment, of unknown length.
            + bytes(0x1853_8067) + [0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
            + element(0x1549_A966, number(0x2AD7B1, 1_000_000))
            + element(0x1654_AE6B, element(0xAE, track))
    }

    /// 20 msec of sound at `time` (msec), which moves on.
    private func cluster(_ samples: [Int16], at time: inout Int) -> [UInt8] {
        defer { time += 20 }
        return element(0x1F43_B675, number(0xE7, time)
            + element(0xA3, [0x81, 0, 0, 0x80] + samples.withUnsafeBytes(Array.init)))
    }
}
