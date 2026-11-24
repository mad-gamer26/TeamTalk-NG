import Accelerate
import Foundation

/// Takes TeamTalk NG's own sound out of the phone's audio (the broadcast
/// hears every app, this one too, so the people in the channel would hear
/// themselves). The core gives exactly what this app plays from the server
/// (Capture.played); here it's found in the shared sound and subtracted:
///
/// * the delay between playing and coming back through the broadcast
///   (typically 0.1 to 0.3 s, and it can move) is measured by
///   cross-correlating the two, and measured again every second;
/// * an adaptive filter (NLMS, 256 taps around that delay, per side)
///   learns how the played sound arrives (level, iOS's resampling) and
///   takes it out, sample by sample.
///
/// The shared sound waits here until the played sound for it is known
/// (at most 300 ms; after that it goes as it is).
final class PhoneAudioEcho: @unchecked Sendable {
    private let lock = NSLock()
    private static let rate = Int(PhoneAudioPipe.sampleRate)

    // The played sound (48 kHz, both sides), frame i at i % histLen and
    // again histLen later (so any 256 in a row are side by side).
    private let histLen = 48_000 * 2
    private var refL: [Float]
    private var refR: [Float]
    private var refCount = 0

    // The shared sound waiting for its played sound (stereo, interleaved).
    private var pending: [Float] = []
    /// The frame number of pending[0], in the shared sound's count.
    private var capIndex = 0
    private var pendingSince = Date()

    /// played frame = shared frame + lag (once measured).
    private var lag: Int?
    private let taps = 256
    /// How far past the measured delay the filter reaches (its error).
    private let ahead = 48
    private var wL: [Float]
    private var wR: [Float]
    /// Frames the filter has learned from since it (re)started: it learns
    /// fast at first, then settles (the other apps' sound only jostles it).
    private var learned = 0
    private var mu: Float { max(0.005, 0.5 * expf(-Float(learned) / Float(Self.rate))) }

    // For measuring the delay: both sounds, mono, at 12 kHz (every 4th).
    // Each the average of 4 frames in a row, in groups that start at a
    // multiple of 4 (picking every 4th sample instead found nothing in
    // speech: neighbouring samples hardly match).
    private var decRef: [Float] = []
    private var decRefEnd = 0
    private var decRefSum: Float = 0
    private var decCap: [Float] = []
    private var decCapEnd = 0
    private var decCapSum: Float = 0
    private var sinceMeasure = 0

    /// What it's doing, for the diagnostic log (a line a second).
    struct Stats {
        var playedRMS: Float = 0, sharedRMS: Float = 0, outRMS: Float = 0
        var playedFrames = 0, sharedFrames = 0, score: Float = 0, lagChanges = 0, passedUnfiltered = 0
    }
    private var stats = Stats()
    private var acc = (played: Float(0), shared: Float(0), out: Float(0))

    /// The last second's numbers, and the delay (nil: not found yet).
    func takeStats() -> (Stats, Int?) {
        lock.lock()
        defer { lock.unlock() }
        var s = stats
        s.playedRMS = s.playedFrames > 0 ? sqrtf(acc.played / Float(s.playedFrames)) : 0
        s.sharedRMS = s.sharedFrames > 0 ? sqrtf(acc.shared / Float(s.sharedFrames)) : 0
        s.outRMS = s.sharedFrames > 0 ? sqrtf(acc.out / Float(s.sharedFrames)) : 0
        stats = Stats(score: stats.score, lagChanges: stats.lagChanges)
        acc = (0, 0, 0)
        return (s, lag)
    }

    init() {
        refL = [Float](repeating: 0, count: histLen * 2)
        refR = refL
        wL = [Float](repeating: 0, count: taps)
        wR = wL
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        refL = [Float](repeating: 0, count: histLen * 2)
        refR = refL
        refCount = 0
        pending = []
        capIndex = 0
        lag = nil
        wL = [Float](repeating: 0, count: taps)
        wR = wL
        learned = 0
        decRef = []; decCap = []; decRefEnd = 0; decCapEnd = 0; sinceMeasure = 0
        decRefSum = 0; decCapSum = 0
    }

    // MARK: In

    /// What this app played (the core's Played capture).
    func addPlayed(_ samples: [Int16], rate: UInt32, channels: UInt32) {
        guard !samples.isEmpty, rate > 0, channels > 0 else { return }
        let ch = Int(channels)
        let frames = samples.count / ch
        let step = Double(rate) / Double(Self.rate)
        let outFrames = Int(Double(frames) / step)
        lock.lock()
        defer { lock.unlock() }
        // To 48 kHz (straight lines between samples: enough for a reference).
        for i in 0..<outFrames {
            let pos = Double(i) * step
            let a = Int(pos), b = min(a + 1, frames - 1), f = Float(pos - Double(a))
            let l = Float(samples[a * ch]) * (1 - f) + Float(samples[b * ch]) * f
            let r = ch > 1 ? Float(samples[a * ch + 1]) * (1 - f) + Float(samples[b * ch + 1]) * f : l
            let at = refCount % histLen
            refL[at] = l; refL[at + histLen] = l
            refR[at] = r; refR[at + histLen] = r
            acc.played += l * l
            stats.playedFrames += 1
            decRefSum += (l + r) * 0.5
            refCount += 1
            if refCount % 4 == 0 { decRef.append(decRefSum / 4); decRefSum = 0 }
        }
        decRefEnd = refCount / 4
        if decRef.count > 12_000 * 2 { decRef.removeFirst(decRef.count - 12_000 * 2) }
    }

    /// The shared sound (48 kHz stereo); what's ready goes to `out`.
    func addShared(_ s: UnsafeBufferPointer<Int16>, out: PhoneAudioBuffer) {
        lock.lock()
        if pending.isEmpty { pendingSince = Date() }
        let base = pending.count / 2
        pending.reserveCapacity(pending.count + s.count)
        for v in s { pending.append(Float(v)) }
        let frames = s.count / 2
        var at = capIndex + base
        for i in 0..<frames {
            decCapSum += (Float(s[2 * i]) + Float(s[2 * i + 1])) * 0.5
            at += 1
            if at % 4 == 0 { decCap.append(decCapSum / 4); decCapSum = 0 }
        }
        decCapEnd = at / 4
        if decCap.count > 12_000 { decCap.removeFirst(decCap.count - 12_000) }
        sinceMeasure += frames
        if sinceMeasure >= Self.rate {
            sinceMeasure = 0
            measure()
        }
        lock.unlock()
        drain(into: out)
    }

    /// Sends on what's ready: frames whose played sound is known, or that
    /// have waited 300 ms.
    func drain(into out: PhoneAudioBuffer) {
        lock.lock()
        let frames = pending.count / 2
        var ready = frames
        if let lag {
            // The newest played frame each one needs.
            let need = { (j: Int) in self.capIndex + j + lag + self.ahead }
            if need(frames - 1) >= refCount {
                ready = max(0, refCount - (capIndex + lag + ahead))
                if Date().timeIntervalSince(pendingSince) > 0.3 { ready = frames }
            }
        }
        guard ready > 0 else { lock.unlock(); return }
        var done = [Int16](repeating: 0, count: ready * 2)
        for j in 0..<ready {
            var l = pending[2 * j], r = pending[2 * j + 1]
            acc.shared += l * l
            stats.sharedFrames += 1
            var filtered = false
            if let lag {
                let newest = capIndex + j + lag + ahead
                if newest < refCount, newest - taps >= refCount - histLen, newest - taps >= 0 {
                    l = cancel(l, newest, ref: &refL, w: &wL)
                    r = cancel(r, newest, ref: &refR, w: &wR)
                    learned += 1
                    filtered = true
                }
            }
            if !filtered { stats.passedUnfiltered += 1 }
            acc.out += l * l
            done[2 * j] = Int16(max(-32768, min(32767, l)))
            done[2 * j + 1] = Int16(max(-32768, min(32767, r)))
        }
        pending.removeFirst(ready * 2)
        capIndex += ready
        pendingSince = Date()
        lock.unlock()
        done.withUnsafeBufferPointer { out.append($0) }
    }

    // MARK: The filter

    /// One sample without its played sound: the filter's guess from the
    /// played frames up to `newest` taken off, and the filter learning
    /// from what's left (only while something was played). The weights
    /// are in time order (w[taps - 1] for the newest frame).
    private func cancel(_ d: Float, _ newest: Int, ref: inout [Float], w: inout [Float]) -> Float {
        let start = (newest - taps + 1) % histLen
        let n = vDSP_Length(taps)
        return ref.withUnsafeBufferPointer { r -> Float in
            let x = r.baseAddress! + start
            var energy: Float = 0
            vDSP_svesq(x, 1, &energy, n)
            if energy < 1 { return d }
            var y: Float = 0
            vDSP_dotpr(w, 1, x, 1, &y, n)
            let e = d - y
            var step = mu * e / (energy + 1e4)
            w.withUnsafeMutableBufferPointer { wp in
                vDSP_vsma(x, 1, &step, wp.baseAddress!, 1, wp.baseAddress!, 1, n)
            }
            return e
        }
    }

    // MARK: The delay

    /// Where the shared sound's last half second is in the played sound's
    /// last two seconds; kept when it's clear, the filter started over when
    /// it moved.
    private func measure() {
        let win = 6_000  // 0.5 s at 12 kHz
        guard decCap.count >= win, decRef.count >= win * 2 else { return }
        var capE: Float = 0, refE: Float = 0
        let cap = Array(decCap.suffix(win))
        vDSP_svesq(cap, 1, &capE, vDSP_Length(win))
        vDSP_svesq(decRef, 1, &refE, vDSP_Length(decRef.count))
        // Nothing played (or nothing shared): nothing to measure.
        guard refE / Float(decRef.count) > 100, capE / Float(win) > 100 else { return }
        // Cross-correlation over every lag the played sound allows.
        let lags = decRef.count - win + 1
        var corr = [Float](repeating: 0, count: lags)
        decRef.withUnsafeBufferPointer { r in
            vDSP_conv(r.baseAddress!, 1, cap, 1, &corr, 1, vDSP_Length(lags), vDSP_Length(win))
        }
        var best: Float = 0
        var at: vDSP_Length = 0
        vDSP_maxvi(corr, 1, &best, &at, vDSP_Length(lags))
        // Clear: the match explains enough of the shared sound (normalised
        // correlation; "well above the average lag" failed with real
        // speech and music, whose correlation is broad).
        var refWinE: Float = 0
        decRef.withUnsafeBufferPointer { r in vDSP_svesq(r.baseAddress! + Int(at), 1, &refWinE, vDSP_Length(win)) }
        let score = best / max(1, sqrtf(capE * refWinE))
        stats.score = score
        guard score > 0.15, best > 0 else { return }
        // decRef index `at` matches decCap's window start.
        let refStart = decRefEnd - decRef.count + Int(at)
        let capStart = decCapEnd - win
        let found = (refStart - capStart) * 4
        if let lag, abs(found - lag) <= 16 { return }
        stats.lagChanges += 1
        lag = found
        wL = [Float](repeating: 0, count: taps)
        wR = wL
        learned = 0
    }
}
