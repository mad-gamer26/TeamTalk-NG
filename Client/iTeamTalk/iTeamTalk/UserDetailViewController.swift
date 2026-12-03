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

import UIKit
import SwiftUI

class UserDetailViewController : UITableViewController, TeamTalkEvent {
    
    @IBOutlet weak var navtitle: UINavigationItem!
    var voiceslider: UISlider?
    var voiceswitch: UISwitch?
    var mediaslider: UISlider?
    var mediaswitch: UISwitch?
    
    var subusermsgswitch: UISwitch?
    var subchanmsgswitch: UISwitch?
    var subbcastmsgswitch: UISwitch?
    var subvoiceswitch: UISwitch?
    var subwebcamswitch: UISwitch?
    var submediafileswitch: UISwitch?
    var subdesktopswitch: UISwitch?

    var interceptusermsgswitch: UISwitch?
    var interceptchanmsgswitch: UISwitch?
    var interceptvoiceswitch: UISwitch?
    var interceptwebcamswitch: UISwitch?
    var interceptmediafileswitch: UISwitch?
    var interceptdesktopswitch: UISwitch?
    var isCurrentUserAdmin = false
    
    var userid : INT32 = 0
    
    let SECTION_GENERAL = 0,
        SECTION_VOLUME = 1,
        SECTION_SUBSCRIPTIONS = 2,
        SECTION_INTERCEPT = 3,
        SECTION_ACTIONS = 4,
        SECTION_COUNT = 5
    
    var general_items = [UITableViewCell]()
    var action_items = [UITableViewCell]()
    var volume_items = [UITableViewCell]()
    var subscription_items = [UITableViewCell]()
    var intercept_items = [UITableViewCell]()
    var expandedSections = Set<Int>()
    var sectionHeaderHosts = [Int: UIViewController]()
    
    override func viewDidLoad() {
        super.viewDidLoad()
        
        let user = userForDisplay()
        isCurrentUserAdmin = currentUserIsAdmin()
        navtitle.title = getDisplayName(user)
        
        addToTTMessages(self)
        
        // general items
        addUserInfoRows(user)
        
        // volume items
        let voicevolcell = UITableViewCell(style: .default, reuseIdentifier: nil)
        voiceslider = newTableCellSlider(voicevolcell, label: NSLocalizedString("Voice Volume", comment: "user detail"), min: 0, max: 100, initial: Float(refVolumeToPercent(Int(user.nVolumeVoice))))
        voiceslider!.addTarget(self, action: #selector(UserDetailViewController.voiceVolumeChanged(_:)), for: .valueChanged)
        volume_items.append(voicevolcell)
        
        let voicemutecell = UITableViewCell(style: .default, reuseIdentifier: nil)
        voiceswitch = newTableCellSwitch(voicemutecell, label: NSLocalizedString("Mute Voice", comment: "user detail"), initial: (user.uUserState & USERSTATE_MUTE_VOICE.rawValue) != 0)
        voiceswitch!.addTarget(self, action: #selector(UserDetailViewController.muteVoice(_:)), for: .valueChanged)
        volume_items.append(voicemutecell)

        let mediavolcell = UITableViewCell(style: .default, reuseIdentifier: nil)
        mediaslider = newTableCellSlider(mediavolcell, label: NSLocalizedString("Media File Volume", comment: "user detail"), min: 0, max: 100, initial: Float(refVolumeToPercent(Int(user.nVolumeMediaFile))))
        mediaslider!.addTarget(self, action: #selector(UserDetailViewController.mediaVolumeChanged(_:)), for: .valueChanged)
        volume_items.append(mediavolcell)
        
        let mediamutecell = UITableViewCell(style: .default, reuseIdentifier: nil)
        mediaswitch = newTableCellSwitch(mediamutecell, label: NSLocalizedString("Mute Media File", comment: "user detail"), initial: (user.uUserState & USERSTATE_MUTE_MEDIAFILE.rawValue) != 0)
        mediaswitch!.addTarget(self, action: #selector(UserDetailViewController.muteMediaStream(_:)), for: .valueChanged)
        volume_items.append(mediamutecell)

        for (stream, left, right) in [
            (STREAMTYPE_VOICE, NSLocalizedString("Mute Voice in Left Speaker", comment: "user detail"), NSLocalizedString("Mute Voice in Right Speaker", comment: "user detail")),
            (STREAMTYPE_MEDIAFILE_AUDIO, NSLocalizedString("Mute Media File in Left Speaker", comment: "user detail"), NSLocalizedString("Mute Media File in Right Speaker", comment: "user detail")),
        ] {
            volume_items.append(switchCell(left, PeopleActions.mutedSides(user, stream).left) { [userid] on in
                PeopleActions.muteSides(userid, stream, left: on, right: PeopleActions.mutedSides(PeopleActions.user(userid), stream).right)
            })
            volume_items.append(switchCell(right, PeopleActions.mutedSides(user, stream).right) { [userid] on in
                PeopleActions.muteSides(userid, stream, left: PeopleActions.mutedSides(PeopleActions.user(userid), stream).left, right: on)
            })
        }
        
        // subscription items
        let subusermsgcell = UITableViewCell(style: .default, reuseIdentifier: nil)
        subusermsgswitch = newTableCellSwitch(subusermsgcell, label: NSLocalizedString("User Messages", comment: "user detail"), initial: (user.uLocalSubscriptions & SUBSCRIBE_USER_MSG.rawValue) != 0)
        subusermsgswitch!.addTarget(self, action: #selector(UserDetailViewController.subscriptionChanged(_:)), for: .valueChanged)
        subscription_items.append(subusermsgcell)
        
        let subchanmsgcell = UITableViewCell(style: .default, reuseIdentifier: nil)
        subchanmsgswitch = newTableCellSwitch(subchanmsgcell, label: NSLocalizedString("Channel Messages", comment: "user detail"), initial: (user.uLocalSubscriptions & SUBSCRIBE_CHANNEL_MSG.rawValue) != 0)
        subchanmsgswitch!.addTarget(self, action: #selector(UserDetailViewController.subscriptionChanged(_:)), for: .valueChanged)
        subscription_items.append(subchanmsgcell)

        let subbcastmsgcell = UITableViewCell(style: .default, reuseIdentifier: nil)
        subbcastmsgswitch = newTableCellSwitch(subbcastmsgcell, label: NSLocalizedString("Broadcast Messages", comment: "user detail"), initial: (user.uLocalSubscriptions & SUBSCRIBE_BROADCAST_MSG.rawValue) != 0)
        subbcastmsgswitch!.addTarget(self, action: #selector(UserDetailViewController.subscriptionChanged(_:)), for: .valueChanged)
        subscription_items.append(subbcastmsgcell)

        let subvoicecell = UITableViewCell(style: .default, reuseIdentifier: nil)
        subvoiceswitch = newTableCellSwitch(subvoicecell, label: NSLocalizedString("Voice", comment: "user detail"), initial: (user.uLocalSubscriptions & SUBSCRIBE_VOICE.rawValue) != 0)
        subvoiceswitch!.addTarget(self, action: #selector(UserDetailViewController.subscriptionChanged(_:)), for: .valueChanged)
        subscription_items.append(subvoicecell)
        
        let subwebcamcell = UITableViewCell(style: .default, reuseIdentifier: nil)
        subwebcamswitch = newTableCellSwitch(subwebcamcell, label: NSLocalizedString("WebCam", comment: "user detail"), initial: (user.uLocalSubscriptions & SUBSCRIBE_VIDEOCAPTURE.rawValue) != 0)
        subwebcamswitch!.addTarget(self, action: #selector(UserDetailViewController.subscriptionChanged(_:)), for: .valueChanged)
        subscription_items.append(subwebcamcell)
        
        let submediafilecell = UITableViewCell(style: .default, reuseIdentifier: nil)
        submediafileswitch = newTableCellSwitch(submediafilecell, label: NSLocalizedString("Media File", comment: "user detail"), initial: (user.uLocalSubscriptions & SUBSCRIBE_MEDIAFILE.rawValue) != 0)
        submediafileswitch!.addTarget(self, action: #selector(UserDetailViewController.subscriptionChanged(_:)), for: .valueChanged)
        subscription_items.append(submediafilecell)
        
        let subdesktopcell = UITableViewCell(style: .default, reuseIdentifier: nil)
        subdesktopswitch = newTableCellSwitch(subdesktopcell, label: NSLocalizedString("Desktop", comment: "user detail"), initial: (user.uLocalSubscriptions & SUBSCRIBE_DESKTOP.rawValue) != 0)
        subdesktopswitch!.addTarget(self, action: #selector(UserDetailViewController.subscriptionChanged(_:)), for: .valueChanged)
        subscription_items.append(subdesktopcell)

        subscription_items.append(switchCell(NSLocalizedString("Desktop Access", comment: "user detail"), user.uLocalSubscriptions & SUBSCRIBE_DESKTOPINPUT.rawValue != 0) { [userid] on in
            _ = on ? TT_DoSubscribe(ttInst, userid, SUBSCRIBE_DESKTOPINPUT.rawValue) : TT_DoUnsubscribe(ttInst, userid, SUBSCRIBE_DESKTOPINPUT.rawValue)
        })

        // intercept items
        if isCurrentUserAdmin {
            let interceptusermsgcell = UITableViewCell(style: .default, reuseIdentifier: nil)
            interceptusermsgswitch = newTableCellSwitch(interceptusermsgcell, label: NSLocalizedString("User Messages", comment: "user detail"), initial: (user.uLocalSubscriptions & SUBSCRIBE_INTERCEPT_USER_MSG.rawValue) != 0)
            interceptusermsgswitch!.addTarget(self, action: #selector(UserDetailViewController.interceptChanged(_:)), for: .valueChanged)
            intercept_items.append(interceptusermsgcell)

            let interceptchanmsgcell = UITableViewCell(style: .default, reuseIdentifier: nil)
            interceptchanmsgswitch = newTableCellSwitch(interceptchanmsgcell, label: NSLocalizedString("Channel Messages", comment: "user detail"), initial: (user.uLocalSubscriptions & SUBSCRIBE_INTERCEPT_CHANNEL_MSG.rawValue) != 0)
            interceptchanmsgswitch!.addTarget(self, action: #selector(UserDetailViewController.interceptChanged(_:)), for: .valueChanged)
            intercept_items.append(interceptchanmsgcell)

            let interceptvoicecell = UITableViewCell(style: .default, reuseIdentifier: nil)
            interceptvoiceswitch = newTableCellSwitch(interceptvoicecell, label: NSLocalizedString("Voice", comment: "user detail"), initial: (user.uLocalSubscriptions & SUBSCRIBE_INTERCEPT_VOICE.rawValue) != 0)
            interceptvoiceswitch!.addTarget(self, action: #selector(UserDetailViewController.interceptChanged(_:)), for: .valueChanged)
            intercept_items.append(interceptvoicecell)

            let interceptwebcamcell = UITableViewCell(style: .default, reuseIdentifier: nil)
            interceptwebcamswitch = newTableCellSwitch(interceptwebcamcell, label: NSLocalizedString("WebCam", comment: "user detail"), initial: (user.uLocalSubscriptions & SUBSCRIBE_INTERCEPT_VIDEOCAPTURE.rawValue) != 0)
            interceptwebcamswitch!.addTarget(self, action: #selector(UserDetailViewController.interceptChanged(_:)), for: .valueChanged)
            intercept_items.append(interceptwebcamcell)

            let interceptmediafilecell = UITableViewCell(style: .default, reuseIdentifier: nil)
            interceptmediafileswitch = newTableCellSwitch(interceptmediafilecell, label: NSLocalizedString("Media File", comment: "user detail"), initial: (user.uLocalSubscriptions & SUBSCRIBE_INTERCEPT_MEDIAFILE.rawValue) != 0)
            interceptmediafileswitch!.addTarget(self, action: #selector(UserDetailViewController.interceptChanged(_:)), for: .valueChanged)
            intercept_items.append(interceptmediafilecell)

            let interceptdesktopcell = UITableViewCell(style: .default, reuseIdentifier: nil)
            interceptdesktopswitch = newTableCellSwitch(interceptdesktopcell, label: NSLocalizedString("Desktop", comment: "user detail"), initial: (user.uLocalSubscriptions & SUBSCRIBE_INTERCEPT_DESKTOP.rawValue) != 0)
            interceptdesktopswitch!.addTarget(self, action: #selector(UserDetailViewController.interceptChanged(_:)), for: .valueChanged)
            intercept_items.append(interceptdesktopcell)
        }

        // action items
        let kickusercell = tableView.dequeueReusableCell(withIdentifier: "kickcell")
        action_items.append(kickusercell!)
        
        let kickbancell = tableView.dequeueReusableCell(withIdentifier: "kickbancell")
        action_items.append(kickbancell!)

        //        let sendmsgcell = tableView.dequeueReusableCellWithIdentifier("sendmessagecell")
        //        action_items.append(sendmsgcell!)
        
        tableView.dataSource = self
        tableView.delegate = self

    }

    private func switchCell(_ label: String, _ on: Bool, _ set: @escaping (Bool) -> Void) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        newTableCellSwitch(cell, label: label, initial: on).addAction(UIAction { set(($0.sender as! UISwitch).isOn) }, for: .valueChanged)
        return cell
    }

    // MARK: More actions

    private var commands = Set<INT32>()

    /// Below Kick and Kick and ban, as they apply now.
    private func moreActions() -> [(String, () -> Void)] {
        guard showsConnectionSections else { return [] }
        let user = PeopleActions.user(userid)
        let me = userid == TT_GetMyUserID(ttInst)
        var actions: [(String, () -> Void)] = SoundActions.Picture.allCases.filter { user.uUserState & $0.state != 0 }.map { kind in
            (kind.action, { [weak self] in
                guard let self else { return }
                self.navigationController?.pushViewController(PictureViewController(user: self.userid, kind: kind), animated: true)
            })
        }
        if user.nChannelID > 0 {
            let op = PeopleActions.isOperator(userid)
            actions.append((op ? NSLocalizedString("Remove Channel Operator", comment: "user detail") : NSLocalizedString("Make Channel Operator", comment: "user detail"), { [weak self] in
                self?.setOperator(!op)
            }))
            if ChannelActions.canModerate(user.nChannelID) {
                actions.append((NSLocalizedString("Transmit Control", comment: "server screens"), { [weak self] in
                    guard let self else { return }
                    self.navigationController?.pushViewController(ServerScreens.transmitControl(user: self.userid), animated: true)
                }))
            }
        }
        if !me {
            let relay = ttInst.flatMap { PeopleActions.relays[$0] }
            for (stream, start, stop) in [
                (STREAMTYPE_VOICE, NSLocalizedString("Relay Their Voice to My Channel", comment: "user detail"), NSLocalizedString("Stop Relaying Their Voice", comment: "user detail")),
                (STREAMTYPE_MEDIAFILE_AUDIO, NSLocalizedString("Relay Their Media Files to My Channel", comment: "user detail"), NSLocalizedString("Stop Relaying Their Media Files", comment: "user detail")),
            ] {
                let on = relay?.user == userid && relay?.stream == stream
                actions.append((on ? stop : start, { [weak self] in
                    guard let self else { return }
                    if !on && isTransmitting(ttInst!, stream: STREAMTYPE_VOICE) {
                        self.show(message: NSLocalizedString("Mute your microphone first: what you relay is sent in its place.", comment: "user detail"))
                    } else if !PeopleActions.relay(on ? nil : (self.userid, stream)) {
                        self.show(message: NSLocalizedString("Their audio can't be relayed.", comment: "user detail"))
                    }
                    self.reloadActions()
                }))
            }
            if user.nChannelID > 0 {
                actions.append((NSLocalizedString("Kick From Server", comment: "user detail"), { [weak self] in
                    guard let self else { return }
                    self.commands.insert(PeopleActions.kick(self.userid, fromServer: true))
                }))
                actions.append((NSLocalizedString("Kick and Ban From Channel", comment: "user detail"), { [weak self] in self?.askBan(fromServer: false) }))
            }
        }
        return actions
    }

    private func reloadActions() {
        guard expandedSections.contains(SECTION_ACTIONS) else { return }
        tableView.reloadSections(IndexSet(integer: SECTION_ACTIONS), with: .none)
    }

    private func show(message: String) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NSLocalizedString("OK", comment: "user detail"), style: .default))
        present(alert, animated: true)
    }

    private func setOperator(_ on: Bool) {
        if PeopleActions.canMakeOperators() {
            commands.insert(PeopleActions.setOperator(userid, on))
            return
        }
        let alert = UIAlertController(title: NSLocalizedString("Operator Password", comment: "server screens"), message: nil, preferredStyle: .alert)
        alert.addTextField {
            $0.accessibilityLabel = NSLocalizedString("Operator Password", comment: "server screens")
            $0.isSecureTextEntry = true
        }
        alert.addAction(UIAlertAction(title: NSLocalizedString("Cancel", comment: "Dialog message"), style: .cancel))
        alert.addAction(UIAlertAction(title: NSLocalizedString("OK", comment: "user detail"), style: .default) { [weak self, weak alert] _ in
            guard let self else { return }
            self.commands.insert(PeopleActions.setOperator(self.userid, on, password: alert?.textFields?.first?.text ?? ""))
        })
        present(alert, animated: true)
    }

    private func askBan(fromServer: Bool) {
        let sheet = UIAlertController(title: fromServer ? NSLocalizedString("Kick and Ban From Server", comment: "user detail") : NSLocalizedString("Kick and Ban From Channel", comment: "user detail"),
                                      message: nil, preferredStyle: .actionSheet)
        for (title, by) in [(NSLocalizedString("Ban IP Address", comment: "user detail"), PeopleActions.BanBy.address),
                            (NSLocalizedString("Ban Username", comment: "user detail"), .account)] {
            sheet.addAction(UIAlertAction(title: title, style: .destructive) { [weak self] _ in
                guard let self else { return }
                self.commands.formUnion(PeopleActions.kickAndBan(self.userid, by: by, fromServer: fromServer))
            })
        }
        sheet.addAction(UIAlertAction(title: NSLocalizedString("Cancel", comment: "Dialog message"), style: .cancel))
        sheet.popoverPresentationController?.sourceView = view
        present(sheet, animated: true)
    }

    // MARK: Hooks
    // The monitor's user details (MonitorUserDetailViewController) show
    // someone on a server it watches, without a live connection.

    /// The user to show.
    func userForDisplay() -> User {
        var user = User()
        TT_GetUser(ttInst, userid, &user)
        return user
    }

    /// Volume, subscriptions and intercepts need a live connection.
    var showsConnectionSections: Bool { true }

    func addUserInfoRows(_ user: User) {
        addInfoCell(label: NSLocalizedString("Nickname", comment: "user detail"),
                    value: getUser(user, strprop: NICKNAME))
        addInfoCell(label: NSLocalizedString("Username", comment: "user detail"),
                    value: getUser(user, strprop: USERNAME))
        addInfoCell(label: NSLocalizedString("User ID", comment: "user detail"),
                    value: "\(user.nUserID)")
        let mode: String
        switch PeopleActions.mode(user) {
        case .STATUSMODE_AWAY: mode = NSLocalizedString("Away", comment: "user detail")
        case .STATUSMODE_QUESTION: mode = NSLocalizedString("Question", comment: "user detail")
        default: mode = NSLocalizedString("Available", comment: "channel list")
        }
        addInfoCell(label: NSLocalizedString("Status", comment: "user detail"), value: mode)
        addInfoCell(label: NSLocalizedString("Status Message", comment: "user detail"),
                    value: getUser(user, strprop: STATUSMSG))
        addInfoCell(label: NSLocalizedString("Channel", comment: "user detail"),
                    value: channelName(for: user.nChannelID))
        addInfoCell(label: NSLocalizedString("Client", comment: "user detail"),
                    value: clientDisplayName(for: user))
        addInfoCell(label: NSLocalizedString("User Type", comment: "user detail"),
                    value: (user.uUserType & USERTYPE_ADMIN.rawValue) != 0 ? NSLocalizedString("Administrator", comment: "user detail") : NSLocalizedString("User", comment: "user detail"))

        if currentUserIsAdmin() {
            addInfoCell(label: NSLocalizedString("IP Address", comment: "user detail"),
                        value: getUser(user, strprop: IPADDR))
        }
        var s = UserStatistics()
        if showsConnectionSections, TT_GetUserStatistics(ttInst, userid, &s) != FALSE {
            let lost = NSLocalizedString("%d of %d lost", comment: "user detail")
            addInfoCell(label: NSLocalizedString("Voice Packets", comment: "user detail"),
                        value: String(format: lost, s.nVoicePacketsLost, s.nVoicePacketsLost + s.nVoicePacketsRecv))
            addInfoCell(label: NSLocalizedString("Media File Packets", comment: "user detail"),
                        value: String(format: lost, s.nMediaFileAudioPacketsLost, s.nMediaFileAudioPacketsLost + s.nMediaFileAudioPacketsRecv))
        }
    }

    func addInfoCell(label: String, value: String) {
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedValue.isEmpty == false else {
            return
        }

        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        cell.selectionStyle = .none
        cell.textLabel?.text = label
        cell.detailTextLabel?.text = trimmedValue
        cell.detailTextLabel?.numberOfLines = 0
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = label
        cell.accessibilityValue = trimmedValue
        cell.accessibilityTraits = [.button]
        general_items.append(cell)
    }

    func clientDisplayName(for user: User) -> String {
        let clientName = getUser(user, strprop: CLIENTNAME)
        let clientVersion = clientVersionString(from: user.uVersion)

        guard clientName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            return clientVersion
        }

        guard clientVersion.isEmpty == false else {
            return clientName
        }

        return "\(clientName) \(clientVersion)"
    }

    func clientVersionString(from version: UINT32) -> String {
        guard version != 0 else {
            return ""
        }

        let major = (version >> 16) & 0xFF
        let minor = (version >> 8) & 0xFF
        let build = version & 0xFF
        return "\(major).\(minor).\(build)"
    }

    func channelName(for channelID: INT32) -> String {
        guard channelID > 0 else {
            return NSLocalizedString("No channel", comment: "user detail")
        }

        var channel = Channel()
        guard TT_GetChannel(ttInst, channelID, &channel) == TRUE else {
            return "\(channelID)"
        }

        let name = getChannel(channel, strprop: NAME)
        return name.isEmpty ? NSLocalizedString("root", comment: "user detail") : name
    }

    func currentUserIsAdmin() -> Bool {
        var currentUser = User()
        guard TT_GetUser(ttInst, TT_GetMyUserID(ttInst), &currentUser) == TRUE else {
            return false
        }

        return (currentUser.uUserType & USERTYPE_ADMIN.rawValue) != 0
    }

    @objc func voiceVolumeChanged(_ sender: UISlider) {
        TT_SetUserVolume(ttInst, userid, STREAMTYPE_VOICE, INT32(refVolume(Double(sender.value))))
        // tell TeamTalk event loop to send us an updated User-struct
        TT_PumpMessage(ttInst, CLIENTEVENT_USER_STATECHANGE, userid)
    }
    
    @objc func mediaVolumeChanged(_ sender: UISlider) {
        TT_SetUserVolume(ttInst, userid, STREAMTYPE_MEDIAFILE_AUDIO, INT32(refVolume(Double(sender.value))))
        // tell TeamTalk event loop to send us an updated User-struct
        TT_PumpMessage(ttInst, CLIENTEVENT_USER_STATECHANGE, userid)
    }
    
    @objc func muteVoice(_ sender: UISwitch) {
        TT_SetUserMute(ttInst, userid, STREAMTYPE_VOICE, (sender.isOn ? TRUE : FALSE))
        // tell TeamTalk event loop to send us an updated User-struct
        TT_PumpMessage(ttInst, CLIENTEVENT_USER_STATECHANGE, userid)
    }
    
    @objc func muteMediaStream(_ sender: UISwitch) {
        TT_SetUserMute(ttInst, userid, STREAMTYPE_MEDIAFILE_AUDIO, (sender.isOn ? TRUE : FALSE))
        // tell TeamTalk event loop to send us an updated User-struct
        TT_PumpMessage(ttInst, CLIENTEVENT_USER_STATECHANGE, userid)
    }
    
    @objc func subscriptionChanged(_ sender: UISwitch) {
        var sub = SUBSCRIBE_NONE
        
        switch sender {
        case subusermsgswitch! :
            sub = SUBSCRIBE_USER_MSG
        case subchanmsgswitch! :
            sub = SUBSCRIBE_CHANNEL_MSG
        case subbcastmsgswitch! :
            sub = SUBSCRIBE_BROADCAST_MSG
        case subvoiceswitch! :
            sub = SUBSCRIBE_VOICE
        case subwebcamswitch! :
            sub = SUBSCRIBE_VIDEOCAPTURE
        case submediafileswitch! :
            sub = SUBSCRIBE_MEDIAFILE
        case subdesktopswitch! :
            sub = SUBSCRIBE_DESKTOP
        default :
            break
        }
        
        if sender.isOn {
            TT_DoSubscribe(ttInst, userid, sub.rawValue)
        }
        else {
            TT_DoUnsubscribe(ttInst, userid, sub.rawValue)
        }
    }

    @objc func interceptChanged(_ sender: UISwitch) {
        var sub = SUBSCRIBE_NONE

        switch sender {
        case interceptusermsgswitch! :
            sub = SUBSCRIBE_INTERCEPT_USER_MSG
        case interceptchanmsgswitch! :
            sub = SUBSCRIBE_INTERCEPT_CHANNEL_MSG
        case interceptvoiceswitch! :
            sub = SUBSCRIBE_INTERCEPT_VOICE
        case interceptwebcamswitch! :
            sub = SUBSCRIBE_INTERCEPT_VIDEOCAPTURE
        case interceptmediafileswitch! :
            sub = SUBSCRIBE_INTERCEPT_MEDIAFILE
        case interceptdesktopswitch! :
            sub = SUBSCRIBE_INTERCEPT_DESKTOP
        default :
            break
        }

        if sender.isOn {
            TT_DoSubscribe(ttInst, userid, sub.rawValue)
        }
        else {
            TT_DoUnsubscribe(ttInst, userid, sub.rawValue)
        }
    }
    
    @IBAction func kickandbanUser(_ sender: UIButton) {
        askBan(fromServer: true)
    }
    
    @IBAction func kickUser(_ sender: UIButton) {
        commands.insert(PeopleActions.kick(userid, fromServer: false))
    }
    
    override func numberOfSections(in tableView: UITableView) -> Int {
        return SECTION_COUNT
    }
    
    func titleForUserDetailSection(_ section: Int) -> String? {
        switch section {
        case SECTION_GENERAL :
            return NSLocalizedString("General", comment: "user detail")
        case SECTION_ACTIONS :
            return NSLocalizedString("Actions", comment: "user detail")
        case SECTION_VOLUME :
            return showsConnectionSections ? NSLocalizedString("Volume Controls", comment: "user detail") : nil
        case SECTION_SUBSCRIPTIONS :
            return showsConnectionSections ? NSLocalizedString("Subscriptions", comment: "user detail") : nil
        case SECTION_INTERCEPT :
            return intercept_items.isEmpty || !showsConnectionSections ? nil : NSLocalizedString("Intercept", comment: "user detail")
        default :
            return nil
        }
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        return nil
    }

    override func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard let title = titleForUserDetailSection(section) else {
            return nil
        }

        if #available(iOS 14.0, *) {
            if let existingHost = sectionHeaderHosts[section] {
                existingHost.willMove(toParent: nil)
                existingHost.view.removeFromSuperview()
                existingHost.removeFromParent()
            }

            let headerView = NativeDisclosureHeader(title: title, subtitle: nil, isExpanded: expandedSections.contains(section), leadingPadding: 16) { [weak self] in
                self?.toggleUserDetailSection(section)
            }
            let host = UIHostingController(rootView: headerView)
            host.view.backgroundColor = CompactUI.secondaryBackgroundColor
            addChild(host)
            host.didMove(toParent: self)
            sectionHeaderHosts[section] = host
            return host.view
        }

        let header = SettingsSectionHeaderView(reuseIdentifier: nil)
        header.tag = section
        header.configure(title: title, isExpanded: expandedSections.contains(section))
        header.accessibilityActivationHandler = { [weak self] in
            self?.toggleUserDetailSection(section)
            return true
        }
        header.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(userDetailSectionHeaderTapped(_:))))
        return header
    }

    override func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        return titleForUserDetailSection(section) == nil ? 0 : UITableView.automaticDimension
    }

    override func tableView(_ tableView: UITableView, estimatedHeightForHeaderInSection section: Int) -> CGFloat {
        return titleForUserDetailSection(section) == nil ? 0 : 44
    }

    @objc func userDetailSectionHeaderTapped(_ sender: UITapGestureRecognizer) {
        guard let section = sender.view?.tag else { return }
        toggleUserDetailSection(section)
    }

    func toggleUserDetailSection(_ section: Int) {
        if expandedSections.contains(section) {
            expandedSections.remove(section)
        }
        else {
            expandedSections.insert(section)
        }
        tableView.reloadSections(IndexSet(integer: section), with: .automatic)
    }
    
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        guard titleForUserDetailSection(section) != nil && expandedSections.contains(section) else {
            return 0
        }

        switch section {
        case SECTION_GENERAL :
            return general_items.count
        case SECTION_ACTIONS :
            return action_items.count + moreActions().count
        case SECTION_VOLUME :
            return volume_items.count
        case SECTION_SUBSCRIPTIONS :
            return subscription_items.count
        case SECTION_INTERCEPT :
            return intercept_items.count
        default : return 0
        }
    }
    
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch indexPath.section {
        case SECTION_GENERAL :
            return general_items[indexPath.row]
        case SECTION_ACTIONS :
            if indexPath.row < action_items.count { return action_items[indexPath.row] }
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            let actions = moreActions()
            let i = indexPath.row - action_items.count
            cell.textLabel?.text = actions.indices.contains(i) ? actions[i].0 : ""
            cell.textLabel?.textColor = CompactUI.accentColor
            cell.accessibilityTraits = .button
            return cell
        case SECTION_VOLUME :
            return volume_items[indexPath.row]
        case SECTION_SUBSCRIPTIONS :
            return subscription_items[indexPath.row]
        case SECTION_INTERCEPT :
            return intercept_items[indexPath.row]
        default : return UITableViewCell()
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)

        if indexPath.section == SECTION_ACTIONS {
            let actions = moreActions()
            let i = indexPath.row - action_items.count
            if actions.indices.contains(i) { actions[i].1() }
            return
        }
        guard indexPath.section == SECTION_GENERAL else {
            return
        }

        let cell = general_items[indexPath.row]
        guard let value = cell.accessibilityValue, value.isEmpty == false else {
            return
        }

        UIPasteboard.general.string = value
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            UIAccessibility.post(notification: .announcement,
                                 argument: NSLocalizedString("Copied to clipboard.", comment: "user detail"))
        }
    }

    func handleTTMessage(_ m: TTMessage) {
        switch m.nClientEvent {
            
        case CLIENTEVENT_CMD_CHANNEL_UPDATE :
            // Who is an operator may have changed.
            reloadActions()

        case CLIENTEVENT_CMD_ERROR :
            
            if commands.remove(m.nSource) != nil {
                let errmsg = getClientErrorMsg(m.clienterrormsg, strprop: ERRMESSAGE)
                if #available(iOS 8.0, *) {
                    let alert = UIAlertController(title: NSLocalizedString("Error", comment: "user detail"), message: errmsg, preferredStyle: UIAlertController.Style.alert)
                    alert.addAction(UIAlertAction(title: NSLocalizedString("OK", comment: "user detail"), style: UIAlertAction.Style.default, handler: nil))
                    self.present(alert, animated: true, completion: nil)
                    
                } else {
                    // Fallback on earlier versions
                }
            }
        default :
            break
        }
    }
    
}
