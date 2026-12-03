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

class AudioCodecViewController : UITableViewController {
    
    var audiocodec = newAudioCodec(DEFAULT_AUDIOCODEC)

    var opuscodec = newOpusCodec()
    var speexcodec = newSpeexCodec()
    var speexvbrcodec = newSpeexVBRCodec()
    
    var opus_items = [UITableViewCell]()
    var speex_items = [UITableViewCell]()
    var speexvbr_items = [UITableViewCell]()
    var noaudio_items = [UITableViewCell]()
    
    // Opus section
    var opus_appSegCtrl: UISegmentedControl?
    var opus_srSegCtrl: UISegmentedControl!
    var opus_chansSegCtrl: UISegmentedControl?
    var opus_dtxSwitch: UISwitch?
    var opus_bitrateField: UITextField?
    var opus_vbrSwitch : UISwitch?
    var opus_framesizeField: UITextField?
    var opus_framesizeCell : UITableViewCell?
    var opus_txintervalField: UITextField?
    var opus_txintervalCell : UITableViewCell?
    
    // Speex section
    var spx_srSegCtrl: UISegmentedControl?
    var spx_qualitySlider: UISlider?
    var spx_txintervalField: UITextField?
    var spx_txintervalCell: UITableViewCell?
    
    // Speex VBR section
    var spxvbr_srSegCtrl: UISegmentedControl?
    var spxvbr_qualitySlider: UISlider?
    var spxvbr_bitrateField: UITextField?
    var spxvbr_dtxSwitch: UISwitch?
    var spxvbr_txintervalField: UITextField?
    var spxvbr_txintervalCell: UITableViewCell?
    
    let opus_applications: [Int32] = [OPUS_APPLICATION_VOIP, OPUS_APPLICATION_AUDIO]
    let opus_samplerates: [Int32] = [8000, 12000, 16000, 24000, 48000]
    
    var sections = [Int : Codec]()

    private func bitrateText(_ bitsPerSecond: INT32) -> String {
        return String(format: "%.1f", Double(bitsPerSecond) / 1000.0)
    }

    private func bitrateValue(from field: UITextField?, min: INT32, max: INT32) -> INT32 {
        let enteredKilobitsPerSecond = Double(field?.text ?? "") ?? 0
        let minKilobitsPerSecond = Double(min) / 1000.0
        let maxKilobitsPerSecond = Double(max) / 1000.0
        let kilobitsPerSecond = within(minKilobitsPerSecond, max_v: maxKilobitsPerSecond, value: enteredKilobitsPerSecond)
        return INT32(kilobitsPerSecond * 1000.0)
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()

        switch audiocodec.nCodec {
        case OPUS_CODEC :
            sections[0] = OPUS_CODEC
            sections[1] = SPEEX_CODEC
            sections[2] = SPEEX_VBR_CODEC
            sections[3] = NO_CODEC
        case SPEEX_CODEC :
            sections[1] = OPUS_CODEC
            sections[0] = SPEEX_CODEC
            sections[2] = SPEEX_VBR_CODEC
            sections[3] = NO_CODEC
        case SPEEX_VBR_CODEC :
            sections[1] = OPUS_CODEC
            sections[2] = SPEEX_CODEC
            sections[0] = SPEEX_VBR_CODEC
            sections[3] = NO_CODEC
        case NO_CODEC :
            fallthrough
        default :
            sections[1] = OPUS_CODEC
            sections[2] = SPEEX_CODEC
            sections[3] = SPEEX_VBR_CODEC
            sections[0] = NO_CODEC
        }
        
        setupOpus()
        setupSpeex()
        setupSpeexVBR()
        setupNoAudio()
    }
    
    func setupNoAudio() {
        let cell = tableView.dequeueReusableCell(withIdentifier: "Use No Audio")!
        noaudio_items.append(cell)
        
        let blank = tableView.dequeueReusableCell(withIdentifier: "Blank")!
        noaudio_items.append(blank)
    }
    
    func setupOpus() {

        let opus_appcell = UITableViewCell(style: .default, reuseIdentifier: nil)
        opus_appSegCtrl = newTableCellSegCtrl(opus_appcell, label: NSLocalizedString("Application", comment:"codec detail"),
            values: [NSLocalizedString("VoIP", comment:"codec detail"),
                NSLocalizedString("Music", comment:"codec detail")])
        opus_items.append(opus_appcell)
        
        let opus_srcell = UITableViewCell(style: .default, reuseIdentifier: nil)
        opus_srSegCtrl = newTableCellSegCtrl(opus_srcell, label: NSLocalizedString("Sample Rate", comment: "codec detail"),
            values: [NSLocalizedString("8 KHz", comment:"codec detail"),
                NSLocalizedString("12 KHz", comment:"codec detail"),
                NSLocalizedString("16 KHz", comment:"codec detail"),
                NSLocalizedString("24 KHz", comment:"codec detail"),
                NSLocalizedString("48 KHz", comment:"codec detail")])
        opus_items.append(opus_srcell)
        
        let opus_chanscell = UITableViewCell(style: .default, reuseIdentifier: nil)
        opus_chansSegCtrl = newTableCellSegCtrl(opus_chanscell, label: NSLocalizedString("Audio Channels", comment: "codec detail"),
            values: [NSLocalizedString("Mono", comment:"codec detail"),
                NSLocalizedString("Stereo", comment:"codec detail")])
        opus_items.append(opus_chanscell)
        
        let bitrate = within(OPUS_MIN_BITRATE, max_v: OPUS_MAX_BITRATE, value: opuscodec.nBitRate)
        let opus_bitrateCell = UITableViewCell(style: .default, reuseIdentifier: nil)
        opus_bitrateField = newTableCellTextField(opus_bitrateCell, label: NSLocalizedString("Bitrate", comment:"codec detail"), initial: bitrateText(bitrate))
        opus_bitrateField?.keyboardType = .decimalPad
        opus_items.append(opus_bitrateCell)

        let opus_vbrcell = UITableViewCell(style: .default, reuseIdentifier: nil)
        opus_vbrSwitch = newTableCellSwitch(opus_vbrcell, label: NSLocalizedString("Variable Bitrate", comment: "codec detail"), initial: opuscodec.bVBR == TRUE)
        opus_items.append(opus_vbrcell)
        
        let opus_dtxcell = UITableViewCell(style: .default, reuseIdentifier: nil)
        opus_dtxSwitch = newTableCellSwitch(opus_dtxcell, label: NSLocalizedString("DTX", comment:"codec detail"), initial: opuscodec.bDTX != 0)
        opus_items.append(opus_dtxcell)
        
        opus_framesizeCell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        opus_framesizeField = newTableCellNumberField(opus_framesizeCell!, label: NSLocalizedString("Frame Size, ms", comment:"codec detail"), initial: opuscodec.nFrameSizeMSec)
        opus_items.append(opus_framesizeCell!)
        
        opus_txintervalCell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        opus_txintervalField = newTableCellNumberField(opus_txintervalCell!, label: NSLocalizedString("Transmit Interval, ms", comment:"codec detail"), initial: opuscodec.nTxIntervalMSec)
        opus_items.append(opus_txintervalCell!)

        let opus_savecell = tableView.dequeueReusableCell(withIdentifier: "Use OPUS")!
        opus_items.append(opus_savecell)
        
        if let i = opus_applications.firstIndex(of: opuscodec.nApplication) {
            opus_appSegCtrl!.selectedSegmentIndex = i
        }
        else {
            opus_appSegCtrl!.selectedSegmentIndex = 0
        }
        
        if let i = opus_samplerates.firstIndex(of: opuscodec.nSampleRate) {
            opus_srSegCtrl!.selectedSegmentIndex = i
        }
        else {
            opus_srSegCtrl!.selectedSegmentIndex = 4
        }
        
        switch opuscodec.nChannels {
        case 2 :
            opus_chansSegCtrl!.selectedSegmentIndex = 1
        case 1 :
            fallthrough
        default :
            opus_chansSegCtrl!.selectedSegmentIndex = 0
        }
        

        let blank = tableView.dequeueReusableCell(withIdentifier: "Blank")!
        opus_items.append(blank)
    }
    
    /// In steps of 20 ms, as TeamTalk sends it.
    private func txInterval(_ field: UITextField?) -> INT32 {
        within(20, max_v: 500, value: INT32(field?.text ?? "") ?? 20) / 20 * 20
    }

    /// Of those Opus has, no longer than what's sent at once; 0: the same.
    private func frameSize(_ field: UITextField?, txInterval: INT32) -> INT32 {
        let wanted = INT32(field?.text ?? "") ?? 0
        let sizes: [INT32] = [60, 40, 20, 10, 5]
        let size = sizes.first(where: { $0 <= wanted }) ?? 0
        if size == 0 && txInterval > OPUS_REALMAX_FRAMESIZE { return OPUS_REALMAX_FRAMESIZE }
        return size >= txInterval ? 0 : size
    }

    func saveOPUSCodec() {
        opuscodec.nApplication = opus_applications[opus_appSegCtrl!.selectedSegmentIndex]
        opuscodec.nBitRate = bitrateValue(from: opus_bitrateField, min: OPUS_MIN_BITRATE, max: OPUS_MAX_BITRATE)
        opuscodec.nSampleRate = opus_samplerates[opus_srSegCtrl!.selectedSegmentIndex]
        opuscodec.nChannels = INT32(opus_chansSegCtrl!.selectedSegmentIndex + 1)
        opuscodec.nTxIntervalMSec = txInterval(opus_txintervalField)
        opuscodec.bDTX = (opus_dtxSwitch!.isOn ? TRUE : FALSE)
        opuscodec.bVBR = (opus_vbrSwitch!.isOn ? TRUE : FALSE)
        opuscodec.nFrameSizeMSec = frameSize(opus_framesizeField, txInterval: opuscodec.nTxIntervalMSec)
    }
    
    func setupSpeex() {
        
        let srcell = UITableViewCell(style: .default, reuseIdentifier: nil)
        spx_srSegCtrl = newTableCellSegCtrl(srcell,
            label: NSLocalizedString("Sample Rate", comment:"codec detail"),
            values: [NSLocalizedString("8 KHz", comment:"codec detail"), NSLocalizedString("16 KHz", comment:"codec detail"), NSLocalizedString("32 KHz", comment:"codec detail")])
        spx_srSegCtrl!.selectedSegmentIndex = Int(speexcodec.nBandmode)
        speex_items.append(srcell)
        
        let qcell = UITableViewCell(style: .default, reuseIdentifier: nil)
        spx_qualitySlider = newTableCellSlider(qcell,
            label: NSLocalizedString("Quality", comment:"codec detail"),
            min: 0, max: 10, initial: Float(speexcodec.nQuality))
        speex_items.append(qcell)
        
        spx_txintervalCell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        spx_txintervalField = newTableCellNumberField(spx_txintervalCell!, label: NSLocalizedString("Transmit Interval, ms", comment:"codec detail"), initial: speexcodec.nTxIntervalMSec)
        speex_items.append(spx_txintervalCell!)
        
        let savebtn = tableView.dequeueReusableCell(withIdentifier: "Use Speex")!
        speex_items.append(savebtn)

        let blank = tableView.dequeueReusableCell(withIdentifier: "Blank")!
        speex_items.append(blank)

    }

    func saveSpeexCodec() {
        speexcodec.nBandmode = INT32(spx_srSegCtrl!.selectedSegmentIndex)
        speexcodec.nQuality = INT32(spx_qualitySlider!.value)
        speexcodec.nTxIntervalMSec = txInterval(spx_txintervalField)
    }
    
    func setupSpeexVBR() {
        let srcell = UITableViewCell(style: .default, reuseIdentifier: nil)
        spxvbr_srSegCtrl = newTableCellSegCtrl(srcell, label: NSLocalizedString("Sample Rate", comment:"codec detail"), values: ["8 KHz", "16 KHz", "32 KHz"])
        spxvbr_srSegCtrl!.selectedSegmentIndex = Int(speexvbrcodec.nBandmode)
        speexvbr_items.append(srcell)
        
        let qcell = UITableViewCell(style: .default, reuseIdentifier: nil)
        spxvbr_qualitySlider = newTableCellSlider(qcell, label: NSLocalizedString("Quality", comment:"codec detail"), min: 0, max: 10, initial: Float(speexvbrcodec.nQuality))
        speexvbr_items.append(qcell)
        
        let spxvbr_bitrateCell = UITableViewCell(style: .default, reuseIdentifier: nil)
        let speexVBRBitrate = within(0, max_v: SPEEX_UWB_MAX_BITRATE, value: speexvbrcodec.nMaxBitRate)
        spxvbr_bitrateField = newTableCellTextField(spxvbr_bitrateCell, label: NSLocalizedString("Bitrate", comment:"codec detail"), initial: bitrateText(speexVBRBitrate))
        spxvbr_bitrateField?.keyboardType = .decimalPad
        speexvbr_items.append(spxvbr_bitrateCell)
        
        let dtxcell = UITableViewCell(style: .default, reuseIdentifier: nil)
        spxvbr_dtxSwitch = newTableCellSwitch(dtxcell, label: "DTX", initial: speexvbrcodec.bDTX != 0)
        speexvbr_items.append(dtxcell)
        
        spxvbr_txintervalCell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        spxvbr_txintervalField = newTableCellNumberField(spxvbr_txintervalCell!, label: NSLocalizedString("Transmit Interval, ms", comment:"codec detail"), initial: speexvbrcodec.nTxIntervalMSec)
        speexvbr_items.append(spxvbr_txintervalCell!)
        
        let savebtn = tableView.dequeueReusableCell(withIdentifier: "Use Speex VBR")!
        speexvbr_items.append(savebtn)
        
        let blank = tableView.dequeueReusableCell(withIdentifier: "Blank")!
        speexvbr_items.append(blank)
    }

    func saveSpeexVBRCodec() {
        speexvbrcodec.nBandmode = INT32(spxvbr_srSegCtrl!.selectedSegmentIndex)
        speexvbrcodec.nQuality = INT32(spxvbr_qualitySlider!.value)
        speexvbrcodec.nMaxBitRate = bitrateValue(from: spxvbr_bitrateField, min: 0, max: SPEEX_UWB_MAX_BITRATE)
        speexvbrcodec.bDTX = (spxvbr_dtxSwitch!.isOn ? 1 : 0)
        speexvbrcodec.nTxIntervalMSec = txInterval(spxvbr_txintervalField)
    }
    
    override func numberOfSections(in tableView: UITableView) -> Int {
        return sections.count
    }
    
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        var title = ""
        var active = false
        
        switch sections[section]! {
        case OPUS_CODEC :
            title = NSLocalizedString("OPUS Codec", comment:"codec detail")
            active = audiocodec.nCodec == OPUS_CODEC
        case SPEEX_CODEC :
            title = NSLocalizedString("Speex Codec", comment:"codec detail")
            active = audiocodec.nCodec == SPEEX_CODEC
        case SPEEX_VBR_CODEC :
            title = NSLocalizedString("Speex Variable Bitrate Codec", comment:"codec detail")
            active = audiocodec.nCodec == SPEEX_VBR_CODEC
        case NO_CODEC :
            title = NSLocalizedString("No Audio", comment:"codec detail")
            active = audiocodec.nCodec == NO_CODEC
        default :
            return nil
        }
        
        if active {
            return title + " " + NSLocalizedString("(Active)", comment:"codec detail")
        }
        return title
    }
    
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        
        switch sections[section]! {
        case OPUS_CODEC :
            return opus_items.count
        case SPEEX_CODEC :
            return speex_items.count
        case SPEEX_VBR_CODEC :
            return speexvbr_items.count
        case NO_CODEC :
            return noaudio_items.count
        default :
            return 0
        }
    }
    
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        
        switch sections[indexPath.section]! {
        case OPUS_CODEC :
            return opus_items[indexPath.row]
        case SPEEX_CODEC :
            return speex_items[indexPath.row]
        case SPEEX_VBR_CODEC :
            return speexvbr_items[indexPath.row]
        case NO_CODEC :
            return noaudio_items[indexPath.row]
        default :
            return UITableViewCell()
        }
    }
}
