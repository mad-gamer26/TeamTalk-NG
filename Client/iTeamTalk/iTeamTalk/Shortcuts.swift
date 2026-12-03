/*
 * A hardware keyboard's shortcuts on the server screen: those of TeamTalk
 * for Windows, with Command for Ctrl and Option for Alt. Those for a person
 * act on the one VoiceOver is on.
 */

import UIKit

struct Shortcut {
    typealias Run = (MainTabBarController, ChannelListViewController, INT32) -> Void

    let title: String
    let key: String
    let modifiers: UIKeyModifierFlags
    /// Gets the person VoiceOver is on (0: nobody).
    let run: Run

    private init(_ title: String, _ key: String, _ modifiers: UIKeyModifierFlags, _ run: @escaping Run) {
        self.title = title
        self.key = key
        self.modifiers = modifiers
        self.run = run
    }

    private static func person(_ title: String, _ key: String, _ modifiers: UIKeyModifierFlags, _ run: @escaping Run) -> Shortcut {
        Shortcut(title, key, modifiers) { session, channels, user in
            if user > 0 { run(session, channels, user) } else { announce(NSLocalizedString("Move to a person first.", comment: "shortcuts")) }
        }
    }

    /// Runs a command whose refusal the channel list shows.
    private static func send(_ channels: ChannelListViewController, _ command: INT32?, _ said: String) {
        guard let command, command > 0 else { return }
        channels.cmdid = command
        announce(said)
    }

    static let all: [Shortcut] = {
        let cmd = UIKeyModifierFlags.command, shift: UIKeyModifierFlags = [.command, .shift], alt: UIKeyModifierFlags = [.command, .alternate]
        let all: UIKeyModifierFlags = [.command, .alternate, .shift]
        func text(_ s: String) -> String { NSLocalizedString(s, comment: "shortcuts") }
        func onOff(_ key: String, _ name: String) {
            let on = !UserDefaults.standard.bool(forKey: key)
            UserDefaults.standard.set(on, forKey: key)
            announce(name + " " + (on ? text("off") : text("on")))
        }
        func volume(_ user: INT32, _ stream: StreamType, _ step: Int) {
            let u = PeopleActions.user(user)
            let now = refVolumeToPercent(Int(stream == STREAMTYPE_VOICE ? u.nVolumeVoice : u.nVolumeMediaFile))
            let percent = min(100, max(0, now + step))
            TT_SetUserVolume(ttInst, user, stream, INT32(refVolume(Double(percent))))
            announce("\(percent)%")
        }
        func subscribe(_ user: INT32, _ bit: Subscriptions, _ name: String) -> INT32 {
            let on = PeopleActions.user(user).uLocalSubscriptions & bit == 0
            announce(name + " " + (on ? text("on") : text("off")))
            return on ? TT_DoSubscribe(ttInst, user, bit) : TT_DoUnsubscribe(ttInst, user, bit)
        }

        var list: [Shortcut] = [
            Shortcut(text("Mute or Unmute"), "p", shift) { s, _, _ in s.toggleVoiceTransmission() },
            Shortcut(text("Record"), "a", alt) { s, _, _ in s.showRecording() },
            Shortcut(text("Speak Ping"), "t", cmd) { _, _, _ in announce("\(ServerActions.connection().nUdpPingTimeMs) ms") },
            Shortcut(text("Hear Myself"), "3", shift) { _, c, _ in
                let on = !PeopleActions.hearingMyself()
                send(c, PeopleActions.hearMyself(on), text("Hear Myself") + " " + (on ? text("on") : text("off")))
            },
            Shortcut(text("Voice Activation"), "a", shift) { s, _, _ in
                let on = !SoundActions.voiceActivated
                UserDefaults.standard.set(on, forKey: PREF_VOICE_ACTIVATION)
                s.applyMicrophoneSettings()
                announce(text("Voice Activation") + " " + (on ? text("on") : text("off")))
            },
            Shortcut(text("Text To Speech Events"), "s", alt) { _, _, _ in onOff(AppEvent.silentKey, text("Text To Speech Events")) },
            Shortcut(text("Sound Events"), "z", alt) { _, _, _ in onOff(PREF_SNDEVENTS_OFF, text("Sound Events")) },
            Shortcut(text("Mute All"), "m", cmd) { _, _, _ in
                let on = !PeopleActions.allMuted()
                if PeopleActions.muteAll(on) { playSound(on ? .mute_ALL : .unmute_ALL) }
            },
            Shortcut(text("Move Users"), "m", alt) { s, c, _ in s.push(ServerScreens.moveUsers(marked: c.moveusers)) },
            Shortcut(text("Join Channel by Path"), "j", cmd) { s, _, _ in s.askChannelPath() },
            Shortcut(text("Leave Channel"), "l", cmd) { _, c, _ in c.leaveCurrentChannel() },
            Shortcut(text("Channel Info"), "g", alt) { s, c, _ in
                if c.mychannel.nChannelID > 0 { s.push(ServerScreens.channelInfo(c.mychannel.nChannelID, password: "")) }
            },
            Shortcut(text("Audio File"), "s", cmd) { s, _, _ in s.presentAudioFileControls() },
            Shortcut(text("Pause or Resume Audio File"), "p", cmd) { s, _, _ in s.toggleMediaFilePause() },
            Shortcut(text("User Accounts"), "l", shift) { s, _, _ in s.showAdminTools(initialSection: 0) },
            Shortcut(text("Bans"), "b", shift) { s, _, _ in s.showAdminTools(initialSection: 1) },
            Shortcut(text("Online Users"), "u", shift) { s, _, _ in s.push(ServerScreens.onlineUsers()) },
            Shortcut(text("Broadcast Message"), "e", shift) { s, _, _ in s.showBroadcastMessageAlert() },
            Shortcut(text("Save Configuration"), "s", shift) { s, _, _ in s.saveConfiguration() },

            person(text("User Information"), "i", cmd) { s, _, u in
                let vc = UIStoryboard(name: "Main", bundle: nil).instantiateViewController(withIdentifier: "UserDetail") as! UserDetailViewController
                vc.userid = u
                s.push(vc)
            },
            person(text("Send private message"), "e", cmd) { _, c, u in
                _ = c.messageUser(MyCustomAction(name: "", target: c, selector: #selector(ChannelListViewController.messageUser(_:)), tag: Int(u)))
            },
            person(text("Make Channel Operator"), "o", cmd) { _, c, u in
                let on = !PeopleActions.isOperator(u)
                send(c, PeopleActions.setOperator(u, on), text("Channel operator") + " " + (on ? text("on") : text("off")))
            },
            person(text("Mute"), "m", [.command, .control]) { _, _, u in
                let on = PeopleActions.user(u).uUserState & USERSTATE_MUTE_VOICE.rawValue == 0
                PeopleActions.mute(u, on)
                announce(on ? text("Muted") : text("Unmuted"))
            },
            person(text("Kick From Channel"), "k", cmd) { _, c, u in send(c, PeopleActions.kick(u, fromServer: false), text("Kicked")) },
            person(text("Kick From Server"), "k", alt) { _, c, u in send(c, PeopleActions.kick(u, fromServer: true), text("Kicked")) },
            person(text("Kick and Ban From Channel"), "b", cmd) { _, c, u in
                send(c, PeopleActions.kickAndBan(u, by: .address, fromServer: false).first, text("Banned"))
            },
            person(text("Kick and Ban From Server"), "b", alt) { _, c, u in
                send(c, PeopleActions.kickAndBan(u, by: .address, fromServer: true).first, text("Banned"))
            },
            person(text("Increase Voice Volume"), "y", cmd) { _, _, u in volume(u, STREAMTYPE_VOICE, 10) },
            person(text("Lower Voice Volume"), "h", cmd) { _, _, u in volume(u, STREAMTYPE_VOICE, -10) },
            person(text("Increase Media File Volume"), "y", shift) { _, _, u in volume(u, STREAMTYPE_MEDIAFILE_AUDIO, 10) },
            person(text("Lower Media File Volume"), "h", shift) { _, _, u in volume(u, STREAMTYPE_MEDIAFILE_AUDIO, -10) },
        ]
        // Subscriptions 1 to 8, and intercepting them with Shift.
        let streams: [(String, String, Subscription, Subscription)] = [
            ("1", text("User Messages"), SUBSCRIBE_USER_MSG, SUBSCRIBE_INTERCEPT_USER_MSG),
            ("2", text("Channel Messages"), SUBSCRIBE_CHANNEL_MSG, SUBSCRIBE_INTERCEPT_CHANNEL_MSG),
            ("4", text("Voice"), SUBSCRIBE_VOICE, SUBSCRIBE_INTERCEPT_VOICE),
            ("5", text("WebCam"), SUBSCRIBE_VIDEOCAPTURE, SUBSCRIBE_INTERCEPT_VIDEOCAPTURE),
            ("6", text("Desktop"), SUBSCRIBE_DESKTOP, SUBSCRIBE_INTERCEPT_DESKTOP),
            ("8", text("Media File"), SUBSCRIBE_MEDIAFILE, SUBSCRIBE_INTERCEPT_MEDIAFILE),
        ]
        for (key, name, normal, intercept) in streams {
            list.append(person(name, key, cmd) { _, c, u in c.cmdid = subscribe(u, normal.rawValue, name) })
            let intercepting = text("Intercept") + " " + name
            list.append(person(intercepting, key, shift) { _, c, u in c.cmdid = subscribe(u, intercept.rawValue, intercepting) })
        }
        // Who may send, in the person's channel; everyone with Shift.
        for (i, (stream, name)) in ChannelActions.streams.enumerated() where i < 5 {
            let key = ["1", "2", "3", "4", "5"][i]
            func toggle(_ c: ChannelListViewController, _ who: INT32, in id: INT32) {
                let on = !ChannelActions.allowed(who, stream, in: ChannelActions.channel(id))
                send(c, ChannelActions.allow(who, stream, on, in: id), name + " " + (on ? text("on") : text("off")))
            }
            list.append(person(String(format: NSLocalizedString("Allow %@", comment: "transmit control"), name), key, alt) { _, c, u in
                toggle(c, u, in: PeopleActions.user(u).nChannelID)
            })
            list.append(Shortcut(String(format: NSLocalizedString("Allow All %@", comment: "transmit control"), name), key, all) { _, c, _ in
                toggle(c, ChannelActions.everyone, in: c.mychannel.nChannelID)
            })
        }
        return list
    }()
}

extension MainTabBarController {
    override var canBecomeFirstResponder: Bool { true }

    override var keyCommands: [UIKeyCommand]? {
        let mine = Shortcut.all.enumerated().map { i, s in
            UIKeyCommand(title: s.title, action: #selector(runShortcut(_:)), input: s.key, modifierFlags: s.modifiers, propertyList: i)
        }
        let tabs = (viewControllers ?? []).prefix(9).enumerated().map { i, vc in
            UIKeyCommand(title: vc.tabBarItem.title ?? "", action: #selector(showTab(_:)), input: "\(i + 1)", modifierFlags: .control, propertyList: i)
        }
        return (super.keyCommands ?? []) + tabs + mine
    }

    @objc private func showTab(_ command: UIKeyCommand) {
        if let i = command.propertyList as? Int { selectedIndex = i }
    }

    @objc private func runShortcut(_ command: UIKeyCommand) {
        guard let i = command.propertyList as? Int, let channels = viewControllers?[CHANNELTAB] as? ChannelListViewController else { return }
        let cell = UIAccessibility.focusedElement(using: .notificationVoiceOver) as? UserTableCell
        Shortcut.all[i].run(self, channels, INT32(cell?.tag ?? 0))
    }
}
