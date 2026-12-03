/*
 * Copyright (c) 2005-2018, BearWare.dk
 *
 * Contact Information:
 *
 * Bjoern D. Rasmussen
 * Kirketoften 5
 * DK-8260 Viby J
 * Denmark
 * Email: contact@bearware.dk
 * Phone: +45 20 20 54 59
 * Web: http://www.bearware.dk
 *
 * This source code is part of the TeamTalk SDK owned by
 * BearWare.dk. Use of this file, or its compiled unit, requires a
 * TeamTalk SDK License Key issued by BearWare.dk.
 *
 * The TeamTalk SDK License Agreement along with its Terms and
 * Conditions are outlined in the file License.txt included with the
 * TeamTalk SDK distribution.
 *
 */

import Foundation
import AVFoundation
import UIKit

// initialize TTS values globally
let synth = AVSpeechSynthesizer()
var myUtterance = AVSpeechUtterance(string: "")

let DEFAULT_TTS_VOL : Float = 1.0

func newUtterance(_ utterance: String, allowVoiceOver: Bool = true) {
    let settings = UserDefaults.standard
    myUtterance = AVSpeechUtterance(string: utterance)
    let useVoiceOver = settings.object(forKey: PREF_TTSEVENT_USE_VOICEOVER) == nil || settings.bool(forKey: PREF_TTSEVENT_USE_VOICEOVER)
    let interrupt = settings.bool(forKey: PREF_TTSEVENT_INTERRUPT)
    if allowVoiceOver && useVoiceOver && UIAccessibility.isVoiceOverRunning && UIApplication.shared.applicationState == .active {
        let priority: UIAccessibilityPriority = interrupt ? .high : .default
        UIAccessibility.post(notification: .announcement,
                             argument: NSAttributedString(string: utterance, attributes: [.accessibilitySpeechAnnouncementPriority: priority]))
        return
    }
    if interrupt { synth.stopSpeaking(at: .immediate) }
    if let rate = settings.value(forKey: PREF_TTSEVENT_RATE) {
        myUtterance.rate = (rate as AnyObject).floatValue!
    }
    if let vol = settings.value(forKey: PREF_TTSEVENT_VOL) {
        myUtterance.volume = (vol as AnyObject).floatValue!
    }
    else {
        myUtterance.volume = DEFAULT_TTS_VOL
        settings.set(DEFAULT_TTS_VOL, forKey: PREF_TTSEVENT_VOL)
    }
    // The chosen voice; if this iPhone doesn't have it (the setting came
    // from another device), a voice for its language; else the default.
    myUtterance.voice = settings.string(forKey: PREF_TTSEVENT_VOICEID).flatMap { AVSpeechSynthesisVoice(identifier: $0) }
        ?? settings.string(forKey: PREF_TTSEVENT_VOICELANG).flatMap { AVSpeechSynthesisVoice(language: $0) }
    
    synth.speak(myUtterance)
}

func speakTextMessage(_ msgtype: TextMsgType, mymsg: MyTextMessage) {
    let event: AppEvent
    switch msgtype {
    case MSGTYPE_USER: event = .privateMessage
    case MSGTYPE_CHANNEL: event = .channelMessage
    case MSGTYPE_BROADCAST: event = .broadcastMessage
    default: return
    }
    event.speak(AppEvent.values(PeopleActions.user(mymsg.fromuserid), ["user": limitText(mymsg.nickname), "message": mymsg.message]))
}

func announceChannelFileUpdate(_ remoteFile: RemoteFile, added: Bool) {
    guard remoteFile.nChannelID == TT_GetMyChannelID(ttInst) else {
        return
    }

    let fileName = fromTTString(remoteFile.szFileName)
    let username = fromTTString(remoteFile.szUsername)
    var account = UserAccount()
    let isOwnFile = added &&
        !username.isEmpty &&
        TT_GetMyUserAccount(ttInst, &account) == TRUE &&
        username == fromTTString(account.szUsername)

    playSound(isOwnFile ? .filetx_COMPLETE : .file_UPDATE)

    let size = ByteCountFormatter.string(fromByteCount: remoteFile.nFileSize, countStyle: .file)
    (added ? AppEvent.fileAdded : .fileRemoved).happened(["file": fileName, "user": username, "size": size])
}

private func state(_ on: Bool) -> String {
    on ? NSLocalizedString("on", comment: "TTS EVENT") : NSLocalizedString("off", comment: "TTS EVENT")
}

func speakSubscriptionChanges(for user: User, previous: Subscriptions, current: Subscriptions) {
    for item in subscriptionAnnouncementItems() where ((previous ^ current) & item.subscription) != 0 {
        AppEvent.subscription(item.subscription, item.name)
            .happened(AppEvent.values(user, ["type": item.name, "state": state((current & item.subscription) != 0)]))
    }
}

func notifyInterceptionChanges(for user: User, previous: Subscriptions, current: Subscriptions) {
    for item in interceptionAnnouncementItems() where ((previous ^ current) & item.subscription) != 0 {
        let enabled = (current & item.subscription) != 0
        playSound(enabled ? .intercept_START : .intercept_END)
        (enabled ? AppEvent.interceptionStart : .interceptionEnd).happened(AppEvent.values(user, ["type": item.name, "state": state(enabled)]))
    }
}

/// Who may now send, or no longer may, in my channel.
func announceTransmission(before: Channel, after: Channel) {
    for (stream, name) in ChannelActions.streams {
        for id in [ChannelActions.everyone] + PeopleActions.everyone().filter({ $0.nChannelID == after.nChannelID }).map(\.nUserID) {
            let allowed = ChannelActions.allowed(id, stream, in: after)
            guard allowed != ChannelActions.allowed(id, stream, in: before) else { continue }
            let who = id == ChannelActions.everyone ? NSLocalizedString("Everyone", comment: "transmit control") : getDisplayName(PeopleActions.user(id))
            AppEvent.transmission.happened(["user": who, "type": name, "state": allowed
                ? NSLocalizedString("allowed", comment: "event") : NSLocalizedString("blocked", comment: "event")])
        }
    }
}

func subscriptionAnnouncementItems() -> [(subscription: Subscriptions, name: String)] {
    return [
        (SUBSCRIBE_USER_MSG.rawValue, NSLocalizedString("user messages", comment: "TTS EVENT")),
        (SUBSCRIBE_CHANNEL_MSG.rawValue, NSLocalizedString("channel messages", comment: "TTS EVENT")),
        (SUBSCRIBE_BROADCAST_MSG.rawValue, NSLocalizedString("broadcast messages", comment: "TTS EVENT")),
        (SUBSCRIBE_VOICE.rawValue, NSLocalizedString("voice", comment: "TTS EVENT")),
        (SUBSCRIBE_VIDEOCAPTURE.rawValue, NSLocalizedString("web cam", comment: "TTS EVENT")),
        (SUBSCRIBE_DESKTOP.rawValue, NSLocalizedString("desktop", comment: "TTS EVENT")),
        (SUBSCRIBE_DESKTOPINPUT.rawValue, NSLocalizedString("desktop input", comment: "TTS EVENT")),
        (SUBSCRIBE_MEDIAFILE.rawValue, NSLocalizedString("audio files", comment: "TTS EVENT"))
    ]
}

private func interceptionAnnouncementItems() -> [(subscription: Subscriptions, name: String)] {
    return [
        (SUBSCRIBE_INTERCEPT_USER_MSG.rawValue, NSLocalizedString("user messages", comment: "TTS EVENT")),
        (SUBSCRIBE_INTERCEPT_CHANNEL_MSG.rawValue, NSLocalizedString("channel messages", comment: "TTS EVENT")),
        (SUBSCRIBE_INTERCEPT_VOICE.rawValue, NSLocalizedString("voice", comment: "TTS EVENT")),
        (SUBSCRIBE_INTERCEPT_VIDEOCAPTURE.rawValue, NSLocalizedString("web cam", comment: "TTS EVENT")),
        (SUBSCRIBE_INTERCEPT_DESKTOP.rawValue, NSLocalizedString("desktop", comment: "TTS EVENT")),
        (SUBSCRIBE_INTERCEPT_MEDIAFILE.rawValue, NSLocalizedString("audio files", comment: "TTS EVENT"))
    ]
}
