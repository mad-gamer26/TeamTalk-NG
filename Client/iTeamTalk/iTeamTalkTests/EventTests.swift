import AVFoundation
import XCTest
@testable import TeamTalk_NG

final class EventTests: XCTestCase {
    private var folder = URL.temporaryDirectory

    override func setUpWithError() throws {
        folder = .temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        for key in UserDefaults.standard.dictionaryRepresentation().keys
        where key.hasSuffix("_template") || key.hasPrefix("messages_") || key.hasPrefix("away_") || key.hasPrefix("tts_") {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// Change Message, and turning an event off.
    func testEventMessages() {
        let values = ["user": "Al {channel}", "channel": "Lobby"]
        XCTAssertEqual(AppEvent.joined.text(.messages, values), "Al {channel} joined channel Lobby")
        AppEvent.joined.setMessage("{channel}: {user} {what}", .messages)
        XCTAssertEqual(AppEvent.joined.text(.messages, values, wording: "the app's"), "Lobby: Al {channel} {what}")
        XCTAssertEqual(AppEvent.joined.text(.speech, values, wording: "the app's"), "the app's")
        AppEvent.joined.setMessage("", .messages)
        XCTAssertNil(AppEvent.joined.ownMessage(.messages))
        AppEvent.joined.set(false, .messages)
        XCTAssertNil(AppEvent.joined.text(.messages, values))
        XCTAssertNotNil(AppEvent.joined.text(.speech, values))
    }

    /// What was turned off before this version stays off.
    func testEarlierSpeechChoices() {
        UserDefaults.standard.set(false, forKey: PREF_TTSEVENT_SUBSCRIPTIONS)
        XCTAssertTrue(AppEvent.all.filter { $0.id.hasPrefix("subscription") }.allSatisfy { !$0.isOn(.speech) })
        XCTAssertEqual(Set(AppEvent.all.map(\.id)).count, AppEvent.all.count)
    }

    func testChatLogs() throws {
        for text in ["Hello", "Bye"] { ChatLog.add(text, from: "Al", server: "My/Server", channel: true, name: "/Lobby/", in: folder) }
        let dir = ChatLog.folder(server: "My/Server", in: folder).appending(path: "Channel logs")
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first)
        let log = try String(contentsOf: file, encoding: .utf8)
        XCTAssertEqual(file.lastPathComponent, "Lobby.clog")
        XCTAssertTrue(log.contains("<Al>\nHello\n\n") && log.hasSuffix("<Al>\nBye\n\n"))
    }

    func testMP3Recording() throws {
        for channels in [1, 2] as [AVAudioChannelCount] {
            let wav = folder.appending(path: "\(channels).wav")
            try {
                let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: channels, interleaved: true)!
                let file = try AVAudioFile(forWriting: wav, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
                let sound = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 144_000)!
                sound.frameLength = 144_000
                for i in 0..<Int(144_000 * channels) { sound.int16ChannelData![0][i] = Int16(sin(Double(i) / 20) * 9000) }
                try file.write(from: sound)
            }()
            XCTAssertTrue(MP3.convert(wav))
            XCTAssertFalse(FileManager.default.fileExists(atPath: wav.path))
            let mp3 = try AVAudioFile(forReading: folder.appending(path: "\(channels).mp3"))
            XCTAssertEqual(Double(mp3.length) / mp3.processingFormat.sampleRate, 3, accuracy: 0.1)
            XCTAssertEqual(mp3.processingFormat.channelCount, channels)
        }
        XCTAssertFalse(MP3.convert(folder.appending(path: "none.wav")))
    }

    /// Away after a while in the background, and back.
    func testAway() throws {
        let bob = try TestClient("bob")
        try bob.done(PeopleActions.setMode(.STATUSMODE_AVAILABLE, message: "here", bob.tt))
        UserDefaults.standard.set("gone", forKey: AwayStatus.messageKey)
        let away = AwayStatus()
        away.isTesting = true
        try bob.until("the message is set") { getUser(bob.user(bob.id), strprop: STATUSMSG) == "here" }
        try bob.done(away.goAway(bob.tt))
        try bob.until("bob is away") { PeopleActions.mode(bob.user(bob.id)) == .STATUSMODE_AWAY && getUser(bob.user(bob.id), strprop: STATUSMSG) == "gone" }
        try bob.done(away.comeBack(bob.tt))
        try bob.until("bob is back") { PeopleActions.mode(bob.user(bob.id)) == .STATUSMODE_AVAILABLE && getUser(bob.user(bob.id), strprop: STATUSMSG) == "here" }
    }

    /// Unmute, with and without voice activation.
    func testMicrophone() throws {
        let bob = try TestClient("bob")
        TT_InitSoundInputDevice(bob.tt, TT_SOUNDDEVICE_ID_TEAMTALK_VIRTUAL)
        for activated in [true, false] {
            SoundActions.microphone(true, voiceActivated: activated, bob.tt)
            XCTAssertTrue(isTransmitting(bob.tt, stream: STREAMTYPE_VOICE))
            XCTAssertEqual(TT_GetFlags(bob.tt) & CLIENT_TX_VOICE.rawValue != 0, !activated)
            SoundActions.microphone(false, voiceActivated: activated, bob.tt)
            XCTAssertFalse(isTransmitting(bob.tt, stream: STREAMTYPE_VOICE))
        }
    }

    /// View Shared Desktop.
    func testSharedDesktop() throws {
        let admin = try TestClient("admin"), bob = try TestClient("bob")
        try bob.until("admin is seen") { bob.user(admin.id).nUserID == admin.id }
        var pixels = [UInt32](repeating: 0x0000FF, count: 64 * 48)
        let sent = pixels.withUnsafeMutableBytes { p -> INT32 in
            var w = DesktopWindow()
            w.nWidth = 64
            w.nHeight = 48
            w.bmpFormat = BMP_RGB32
            w.nBytesPerLine = 64 * 4
            w.nProtocol = DESKTOPPROTOCOL_ZLIB_1
            w.frameBuffer = p.baseAddress
            w.nFrameBufferSize = INT32(p.count)
            return TT_SendDesktopWindow(admin.tt, &w, BMP_RGB32)
        }
        XCTAssertGreaterThan(sent, 0)
        var picture: UIImage?
        try bob.until("the desktop arrives") {
            picture = SoundActions.picture(.desktop, from: admin.id, bob.tt)
            return picture != nil
        }
        XCTAssertEqual(picture?.size, CGSize(width: 64, height: 48))
    }
}
