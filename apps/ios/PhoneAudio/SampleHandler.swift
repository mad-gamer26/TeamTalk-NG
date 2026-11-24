import AVFoundation
import ReplayKit

/// "Share Phone Audio": iOS's screen broadcast, used for its sound only.
/// Other apps' audio (what the phone plays) arrives here; it's made 48 kHz
/// stereo and handed to TeamTalk NG, which sends it into your channel.
/// The picture and the microphone are ignored.
final class SampleHandler: RPBroadcastSampleHandler {
    private var fd: Int32 = -1
    private let queue = DispatchQueue(label: "ttng.phoneaudio")
    private var converter: AVAudioConverter?
    private var inFormat: AVAudioFormat?
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(PhoneAudioPipe.sampleRate),
                                          channels: AVAudioChannelCount(PhoneAudioPipe.channels), interleaved: true)!

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        guard let path = PhoneAudioPipe.path, var addr = PhoneAudioPipe.address(path) else {
            finish("TeamTalk NG's shared folder isn't available.")
            return
        }
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else {
            close(s)
            finish("Open TeamTalk NG and join a channel first, then share your phone's audio.")
            return
        }
        // The app says whether it can send it (in a channel, a second login allowed).
        let answer = PhoneAudioPipe.readLine(s) ?? "error: TeamTalk NG didn't answer."
        guard answer == "ok" else {
            close(s)
            finish(answer.hasPrefix("error: ") ? String(answer.dropFirst(7)) : answer)
            return
        }
        fd = s
        // Later: "stop" from the app (Stop Sharing Phone Audio), or it closing.
        let reader = s
        Thread.detachNewThread { [weak self] in
            let line = PhoneAudioPipe.readLine(reader)
            self?.finish(line == "stop" ? "You stopped sharing your phone's audio in TeamTalk NG." : "TeamTalk NG stopped sharing your phone's audio.")
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .audioApp, fd >= 0 else { return }
        queue.sync { send(sampleBuffer) }
    }

    override func broadcastFinished() {
        queue.sync {
            if fd >= 0 { close(fd) }
            fd = -1
        }
    }

    private func finish(_ words: String) {
        queue.async { [self] in
            if fd >= 0 { close(fd) }
            fd = -1
        }
        finishBroadcastWithError(NSError(domain: "TeamTalkNG", code: 1, userInfo: [NSLocalizedDescriptionKey: words]))
    }

    /// One buffer of the phone's sound, converted and written.
    private func send(_ sb: CMSampleBuffer) {
        guard let desc = CMSampleBufferGetFormatDescription(sb),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc) else { return }
        // The format can change (another app, a route change): a new converter.
        var d = asbd.pointee
        if inFormat == nil || inFormat!.streamDescription.pointee.mSampleRate != d.mSampleRate
            || inFormat!.streamDescription.pointee.mChannelsPerFrame != d.mChannelsPerFrame
            || inFormat!.streamDescription.pointee.mFormatFlags != d.mFormatFlags {
            guard let f = AVAudioFormat(streamDescription: &d) else { return }
            inFormat = f
            converter = AVAudioConverter(from: f, to: outFormat)
        }
        guard let inFormat, let converter else { return }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sb))
        guard frames > 0, let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: frames) else { return }
        inBuf.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(frames), into: inBuf.mutableAudioBufferList) == noErr else { return }
        let ratio = outFormat.sampleRate / inFormat.sampleRate
        let cap = AVAudioFrameCount(Double(frames) * ratio) + 64
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return }
        var given = false
        var error: NSError?
        converter.convert(to: outBuf, error: &error) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return inBuf
        }
        guard error == nil, outBuf.frameLength > 0, let p = outBuf.int16ChannelData?[0] else { return }
        let bytes = UnsafeRawBufferPointer(start: p, count: Int(outBuf.frameLength) * Int(PhoneAudioPipe.channels) * 2)
        if !PhoneAudioPipe.writeAll(fd, bytes) {
            close(fd)
            fd = -1
            finishBroadcastWithError(NSError(domain: "TeamTalkNG", code: 2, userInfo: [NSLocalizedDescriptionKey: "TeamTalk NG stopped sharing your phone's audio."]))
        }
    }
}
