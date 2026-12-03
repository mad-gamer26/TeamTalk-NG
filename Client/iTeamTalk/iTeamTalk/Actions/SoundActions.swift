/*
 * The microphone, and the pictures others send.
 */

import Foundation
import UIKit

let PREF_VOICE_ACTIVATION = "voiceactivation_preference"
let PREF_VOICE_LEVEL = "voiceactivation_level_preference"
let PREF_NOISE_SUPPRESSION = "noisesuppression_preference"
let PREF_GAIN_CONTROL = "gaincontrol_preference"

enum SoundActions {
    static var voiceActivated: Bool { UserDefaults.standard.bool(forKey: PREF_VOICE_ACTIVATION) }
    /// 0 (always) to 20.
    static var voiceLevel: Int { UserDefaults.standard.object(forKey: PREF_VOICE_LEVEL) as? Int ?? 2 }

    /// Unmuted, the microphone is sent all the time, or while I talk.
    static func microphone(_ on: Bool, voiceActivated: Bool = SoundActions.voiceActivated, _ tt: TTClient? = ttInst) {
        TT_SetVoiceActivationLevel(tt, INT32(voiceLevel))
        TT_EnableVoiceActivation(tt, on && voiceActivated ? TRUE : FALSE)
        TT_EnableVoiceTransmission(tt, on && !voiceActivated ? TRUE : FALSE)
    }

    /// The microphone's processing, with the channel's fixed volume (which
    /// sets the gain itself) if it has one.
    static func preprocessor(_ channel: Channel) -> AudioPreprocessor {
        let d = UserDefaults.standard
        let quiet = d.bool(forKey: PREF_NOISE_SUPPRESSION), control = d.bool(forKey: PREF_GAIN_CONTROL)
        let fixed = channel.audiocfg.bEnableAGC != FALSE
        guard fixed || quiet || control else {
            var p = newAudioPreprocessor(preprocessor: TEAMTALK_AUDIOPREPROCESSOR)
            p.ttpreprocessor.nGainLevel = INT32(SOUND_GAIN_DEFAULT.rawValue)
            return p
        }
        var p = newAudioPreprocessor(preprocessor: WEBRTC_AUDIOPREPROCESSOR)
        p.webrtc.noisesuppression.bEnable = quiet ? TRUE : FALSE
        p.webrtc.noisesuppression.nLevel = 2
        p.webrtc.gaincontroller2.bEnable = fixed || control ? TRUE : FALSE
        if fixed {
            let level = Float(channel.audiocfg.nGainLevel) / Float(CHANNEL_AUDIOCONFIG_MAX)
            p.webrtc.gaincontroller2.fixeddigital.fGainDB = WEBRTC_GAINCONTROLLER2_FIXEDGAIN_MAX * level
        } else if control {
            p.webrtc.gaincontroller2.fixeddigital.fGainDB = 0
            p.webrtc.gaincontroller2.adaptivedigital.bEnable = TRUE
        }
        return p
    }

    /// My microphone as the settings and my channel have it. `gain`: the
    /// slider, in percent.
    static func applyMicrophone(_ channel: Channel, gain: Int, _ tt: TTClient? = ttInst) {
        var p = preprocessor(channel)
        let automatic = channel.audiocfg.bEnableAGC != FALSE || UserDefaults.standard.bool(forKey: PREF_GAIN_CONTROL)
        TT_SetSoundInputPreprocessEx(tt, &p)
        TT_SetSoundInputGainLevel(tt, automatic ? INT32(SOUND_GAIN_DEFAULT.rawValue) : INT32(refVolume(Double(gain))))
    }

    // MARK: Pictures

    enum Picture: CaseIterable {
        case webcam, mediaFile, desktop

        var state: UINT32 {
            switch self {
            case .webcam: return USERSTATE_VIDEOCAPTURE.rawValue
            case .mediaFile: return USERSTATE_MEDIAFILE_VIDEO.rawValue
            case .desktop: return USERSTATE_DESKTOP.rawValue
            }
        }

        var title: String {
            switch self {
            case .webcam: return NSLocalizedString("Webcam", comment: "channel list")
            case .mediaFile: return NSLocalizedString("Streamed Video", comment: "user detail")
            case .desktop: return NSLocalizedString("Shared Desktop", comment: "user detail")
            }
        }

        var action: String {
            switch self {
            case .webcam: return NSLocalizedString("View Webcam", comment: "user detail")
            case .mediaFile: return NSLocalizedString("View Streamed Video", comment: "user detail")
            case .desktop: return NSLocalizedString("View Shared Desktop", comment: "user detail")
            }
        }
    }

    /// The latest, if a new one came.
    static func picture(_ kind: Picture, from user: INT32, _ tt: TTClient? = ttInst) -> UIImage? {
        if kind == .desktop {
            guard let w = TT_AcquireUserDesktopWindowEx(tt, user, BMP_RGB32) else { return nil }
            defer { TT_ReleaseUserDesktopWindow(tt, w) }
            let d = w.pointee
            return image(d.frameBuffer, d.nWidth, d.nHeight, row: d.nBytesPerLine, size: d.nFrameBufferSize)
        }
        let camera = kind == .webcam
        guard let f = camera ? TT_AcquireUserVideoCaptureFrame(tt, user) : TT_AcquireUserMediaVideoFrame(tt, user) else { return nil }
        defer { _ = camera ? TT_ReleaseUserVideoCaptureFrame(tt, f) : TT_ReleaseUserMediaVideoFrame(tt, f) }
        let v = f.pointee
        return image(v.frameBuffer, v.nWidth, v.nHeight, row: 0, size: v.nFrameBufferSize)
    }

    private static func image(_ pixels: UnsafeMutableRawPointer?, _ width: INT32, _ height: INT32, row: INT32, size: INT32) -> UIImage? {
        let w = Int(width), h = Int(height), row = row > 0 ? Int(row) : w * 4
        guard let pixels, w > 0, h > 0, row >= w * 4, Int(size) >= row * h,
              let provider = CGDataProvider(data: Data(bytes: pixels, count: row * h) as CFData),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: image)
    }
}

/// Someone's camera, streamed video or desktop: an image VoiceOver can describe.
final class PictureViewController: UIViewController {
    private let user: INT32
    private let kind: SoundActions.Picture
    private let picture = UIImageView()
    private var timer: Timer?

    init(user: INT32, kind: SoundActions.Picture) {
        self.user = user
        self.kind = kind
        super.init(nibName: nil, bundle: nil)
        title = getDisplayName(PeopleActions.user(user))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        picture.contentMode = .scaleAspectFit
        picture.frame = view.bounds
        picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        picture.isAccessibilityElement = true
        picture.accessibilityTraits = .image
        picture.accessibilityLabel = NSLocalizedString("Waiting for the picture", comment: "video")
        view.addSubview(picture)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self, let image = SoundActions.picture(self.kind, from: self.user) else { return }
            self.picture.image = image
            self.picture.accessibilityLabel = self.kind.title
            self.picture.accessibilityValue = "\(Int(image.size.width)) × \(Int(image.size.height))"
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        timer?.invalidate()
    }
}
