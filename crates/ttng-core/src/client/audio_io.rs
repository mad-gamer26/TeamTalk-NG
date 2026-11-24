//! Outside audio, in and out (AudioNet): audio the app gives is sent as this
//! login's voice (it replaces the microphone, so it's meant for a login of
//! its own); and the channel's sound (what this client plays, everyone
//! mixed) and my microphone are captured for the app to read.

use super::*;
use std::collections::VecDeque;

/// What can be captured for the app.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Capture {
    /// Everyone I hear, mixed, as it's played.
    Channel,
    /// My microphone (as the sound device gives it).
    Microphone,
    /// What this app plays from the server, as I hear it: everyone else in
    /// my channel at their volume, people I muted (or unsubscribed from)
    /// left out, on one timeline (silence where nobody spoke). Unlike
    /// Channel (the SDK's recording mix), it has neither my own voice nor
    /// anyone I don't hear. For Share Phone Audio, which takes it back out
    /// of what the phone plays.
    Played,
}

/// Captured audio: 16-bit samples, interleaved.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct CapturedAudio {
    pub samples: Vec<i16>,
    pub sample_rate: u32,
    pub channels: u32,
}

/// At most this much is kept for a slow reader (the oldest goes).
const KEEP_SECONDS: usize = 2;

#[derive(Default)]
struct Ring {
    buf: VecDeque<i16>,
    rate: u32,
    channels: u32,
}

/// The captures, shared between the SDK's thread (which fills them) and
/// the app (which reads them).
#[derive(Default)]
pub(super) struct Captured {
    channel: Mutex<Option<Ring>>,
    microphone: Mutex<Option<Ring>>,
    played: Mutex<Option<Mixer>>,
}

/// Everyone's blocks laid on one timeline by when they arrive (the SDK
/// hands a block over as it plays it): each person continues where their
/// last block ended, or starts at now after a pause. Read up to 100 ms
/// ago, so everyone has had their say.
struct Mixer {
    rate: u32,
    channels: u32,
    start: std::time::Instant,
    /// The frame buf[0] is at.
    base: u64,
    buf: VecDeque<f32>,
    next: std::collections::HashMap<i32, u64>,
}

impl Mixer {
    fn new() -> Mixer {
        Mixer {
            rate: 0,
            channels: 0,
            start: std::time::Instant::now(),
            base: 0,
            buf: VecDeque::new(),
            next: Default::default(),
        }
    }

    fn now(&self) -> u64 {
        (self.start.elapsed().as_secs_f64() * self.rate as f64) as u64
    }

    fn add(&mut self, user: i32, samples: &[i16], rate: u32, channels: u32, gain: f32) {
        if rate == 0 || channels == 0 {
            return;
        }
        if rate != self.rate || channels != self.channels {
            *self = Mixer::new();
            self.rate = rate;
            self.channels = channels;
        }
        let now = self.now();
        let frames = (samples.len() / channels as usize) as u64;
        let mut pos = self.next.get(&user).copied().unwrap_or(now);
        // A pause (or running ahead): from now.
        if pos + rate as u64 / 5 < now || pos > now + rate as u64 / 2 {
            pos = now;
        }
        pos = pos.max(self.base);
        let end = ((pos + frames - self.base) * channels as u64) as usize;
        if self.buf.len() < end {
            self.buf.resize(end, 0.0);
        }
        let at = ((pos - self.base) * channels as u64) as usize;
        for (i, s) in samples.iter().enumerate() {
            self.buf[at + i] += *s as f32 * gain;
        }
        self.next.insert(user, pos + frames);
    }

    /// The timeline up to 100 ms ago (silence where nobody spoke).
    fn read(&mut self) -> CapturedAudio {
        if self.rate == 0 {
            return CapturedAudio::default();
        }
        let upto = self.now().saturating_sub(self.rate as u64 / 10);
        if upto <= self.base {
            return CapturedAudio {
                samples: vec![],
                sample_rate: self.rate,
                channels: self.channels,
            };
        }
        let n = ((upto - self.base) * self.channels as u64) as usize;
        if self.buf.len() < n {
            self.buf.resize(n, 0.0);
        }
        let samples = self.buf.drain(..n).map(|v| v.clamp(-32768.0, 32767.0) as i16).collect();
        self.base = upto;
        CapturedAudio {
            samples,
            sample_rate: self.rate,
            channels: self.channels,
        }
    }
}

impl Captured {
    fn slot(&self, c: Capture) -> &Mutex<Option<Ring>> {
        match c {
            Capture::Channel | Capture::Played => &self.channel,
            Capture::Microphone => &self.microphone,
        }
    }

    fn set(&self, c: Capture, on: bool) {
        if c == Capture::Played {
            if let Ok(mut s) = self.played.lock() {
                *s = on.then(Mixer::new);
            }
            return;
        }
        if let Ok(mut s) = self.slot(c).lock() {
            *s = on.then(Ring::default);
        }
    }

    pub(super) fn is_on(&self, c: Capture) -> bool {
        if c == Capture::Played {
            return self.played.lock().map(|s| s.is_some()).unwrap_or(false);
        }
        self.slot(c).lock().map(|s| s.is_some()).unwrap_or(false)
    }

    fn add_played(&self, user: i32, samples: &[i16], rate: u32, channels: u32, gain: f32) {
        if let Ok(mut s) = self.played.lock()
            && let Some(m) = s.as_mut()
        {
            m.add(user, samples, rate, channels, gain);
        }
    }

    fn push(&self, c: Capture, samples: &[i16], rate: u32, channels: u32) {
        let Ok(mut s) = self.slot(c).lock() else { return };
        let Some(r) = s.as_mut() else { return };
        if r.rate != rate || r.channels != channels {
            r.buf.clear();
            r.rate = rate;
            r.channels = channels;
        }
        r.buf.extend(samples.iter().copied());
        let keep = rate as usize * channels as usize * KEEP_SECONDS;
        let over = r.buf.len().saturating_sub(keep);
        r.buf.drain(..over);
    }

    /// Everything captured since the last read.
    pub(super) fn read(&self, c: Capture) -> CapturedAudio {
        if c == Capture::Played {
            return self
                .played
                .lock()
                .ok()
                .and_then(|mut s| s.as_mut().map(Mixer::read))
                .unwrap_or_default();
        }
        let Ok(mut s) = self.slot(c).lock() else {
            return CapturedAudio::default();
        };
        let Some(r) = s.as_mut() else {
            return CapturedAudio::default();
        };
        CapturedAudio {
            samples: r.buf.drain(..).collect(),
            sample_rate: r.rate,
            channels: r.channels,
        }
    }
}

pub(super) enum AudioIoRequest {
    Insert {
        samples: Vec<i16>,
        sample_rate: u32,
        channels: u32,
    },
    EndInsert,
    Capture(Capture, bool),
}

fn capture_target(c: Capture) -> (i32, u32) {
    match c {
        Capture::Channel => (
            sys::TT_MUXED_USERID as i32,
            sys::StreamType_STREAMTYPE_VOICE | sys::StreamType_STREAMTYPE_MEDIAFILE_AUDIO,
        ),
        Capture::Microphone => (sys::TT_LOCAL_USERID as i32, sys::StreamType_STREAMTYPE_VOICE),
        // Per person (sync_played): nothing to turn on for everyone at once.
        Capture::Played => (0, 0),
    }
}

const PLAYED_STREAMS: [u32; 2] = [
    sys::StreamType_STREAMTYPE_VOICE,
    sys::StreamType_STREAMTYPE_MEDIAFILE_AUDIO,
];

impl Worker {
    pub(super) fn handle_audio_io(&mut self, req: AudioIoRequest) -> Result<()> {
        match req {
            AudioIoRequest::Insert {
                samples,
                sample_rate,
                channels,
            } => {
                if !self.logged_in() {
                    return Err(Error::NotConnected);
                }
                let channels = channels.clamp(1, 2);
                if samples.is_empty() || sample_rate == 0 {
                    return Ok(());
                }
                // SAFETY: a plain C struct; every field is set or zero.
                let mut block: sys::AudioBlock = unsafe { std::mem::zeroed() };
                block.nStreamID = 1;
                block.nSampleRate = sample_rate as i32;
                block.nChannels = channels as i32;
                block.nSamples = (samples.len() / channels as usize) as i32;
                block.lpRawAudio = samples.as_ptr() as *mut std::ffi::c_void;
                // SAFETY: inst is live; the SDK copies the block before returning.
                if unsafe { sys::TT_InsertAudioBlock(self.inst, &block) } == 0 {
                    return Err(Error::Refused("The audio queue is full.".into()));
                }
                Ok(())
            }
            AudioIoRequest::EndInsert => {
                // SAFETY: inst is live; a null block ends the inserted audio.
                unsafe { sys::TT_InsertAudioBlock(self.inst, ptr::null()) };
                Ok(())
            }
            AudioIoRequest::Capture(Capture::Played, on) => {
                self.captured.set(Capture::Played, on);
                self.sync_played();
                Ok(())
            }
            AudioIoRequest::Capture(c, on) => {
                let (user, streams) = capture_target(c);
                // SAFETY: inst is live.
                if unsafe { sys::TT_EnableAudioBlockEvent(self.inst, user, streams, on as i32) } == 0 && on {
                    return Err(Error::Refused("That sound can't be captured now.".into()));
                }
                self.captured.set(c, on);
                Ok(())
            }
        }
    }

    /// The Played capture's blocks on for everyone else in my channel (and
    /// off for those who left it, or when it stops). Called whenever people
    /// come, go or move.
    pub(super) fn sync_played(&mut self) {
        let wanted: std::collections::HashSet<i32> = if self.captured.is_on(Capture::Played) {
            self.model
                .lock()
                .map(|m| {
                    m.users
                        .values()
                        .filter(|u| u.id != m.my_user_id && m.my_channel_id > 0 && u.channel_id == m.my_channel_id)
                        .map(|u| u.id)
                        .collect()
                })
                .unwrap_or_default()
        } else {
            Default::default()
        };
        let relaying = self.model.lock().ok().and_then(|m| m.relaying.map(|r| r.0));
        for u in wanted.difference(&self.played_users) {
            // One stream type a call: a person's blocks can't be asked for
            // voice and media files at once (only the mixed stream can; that
            // left this capture empty on the phone).
            for st in PLAYED_STREAMS {
                // SAFETY: inst is live.
                unsafe { sys::TT_EnableAudioBlockEvent(self.inst, *u, st, 1) };
            }
        }
        for u in self.played_users.difference(&wanted) {
            // (A relayed person's blocks stay on for the relay.)
            if Some(*u) != relaying {
                for st in PLAYED_STREAMS {
                    // SAFETY: inst is live.
                    unsafe { sys::TT_EnableAudioBlockEvent(self.inst, *u, st, 0) };
                }
            }
        }
        self.played_users = wanted;
    }

    /// Someone's block for the Played capture: laid on its timeline at the
    /// volume I hear them (nothing when muted). Relayed on too, if they're
    /// the one relayed. False when it isn't one.
    pub(super) fn on_played_block(&mut self, user_id: i32, stream: u32) -> bool {
        if !self.played_users.contains(&user_id) {
            return false;
        }
        // SAFETY: inst is live; the block is released below.
        let block = unsafe { sys::TT_AcquireUserAudioBlock(self.inst, stream, user_id) };
        if block.is_null() {
            return true;
        }
        let media = stream == sys::StreamType_STREAMTYPE_MEDIAFILE_AUDIO;
        // As played: the SDK's volume (1000 as it is), muted, everyone muted.
        // SAFETY: User is plain C data; all zeroes is valid.
        let mut u: sys::User = unsafe { std::mem::zeroed() };
        // SAFETY: inst is live; u is a plain C struct the SDK fills.
        let known = unsafe { sys::TT_GetUser(self.inst, user_id, &mut u) } != 0;
        let muted_all = self.model.lock().map(|m| m.muted_all).unwrap_or(false);
        let gain = if !known || muted_all {
            0.0
        } else if media {
            if u.uUserState & sys::UserState_USERSTATE_MUTE_MEDIAFILE != 0 {
                0.0
            } else {
                u.nVolumeMediaFile as f32 / 1000.0
            }
        } else if u.uUserState & sys::UserState_USERSTATE_MUTE_VOICE != 0 {
            0.0
        } else {
            u.nVolumeVoice as f32 / 1000.0
        };
        // SAFETY: a live block from the SDK; its samples are nSamples × nChannels i16.
        unsafe {
            let b = &*block;
            if !b.lpRawAudio.is_null() && b.nSamples > 0 && b.nChannels > 0 && gain > 0.0 {
                let n = b.nSamples as usize * b.nChannels as usize;
                let samples = std::slice::from_raw_parts(b.lpRawAudio as *const i16, n);
                self.captured
                    .add_played(user_id, samples, b.nSampleRate as u32, b.nChannels as u32, gain);
            }
            let relayed = self
                .model
                .lock()
                .ok()
                .and_then(|m| m.relaying)
                .is_some_and(|(r, s)| r == user_id && (s == AudioStream::MediaFile) == media);
            if relayed {
                sys::TT_InsertAudioBlock(self.inst, block);
            }
            sys::TT_ReleaseUserAudioBlock(self.inst, block);
        }
        true
    }

    /// An audio block for a capture; false when it isn't one.
    pub(super) fn on_captured_block(&mut self, user_id: i32, stream: u32) -> bool {
        let c = if user_id == sys::TT_MUXED_USERID as i32 {
            Capture::Channel
        } else if user_id == sys::TT_LOCAL_USERID as i32 {
            Capture::Microphone
        } else {
            return false;
        };
        if !self.captured.is_on(c) {
            return false;
        }
        // SAFETY: inst is live; the block is released below.
        let block = unsafe { sys::TT_AcquireUserAudioBlock(self.inst, stream, user_id) };
        if block.is_null() {
            return true;
        }
        // SAFETY: a live block from the SDK; its samples are nSamples × nChannels i16.
        unsafe {
            let b = &*block;
            if !b.lpRawAudio.is_null() && b.nSamples > 0 && b.nChannels > 0 {
                let n = b.nSamples as usize * b.nChannels as usize;
                let samples = std::slice::from_raw_parts(b.lpRawAudio as *const i16, n);
                self.captured.push(c, samples, b.nSampleRate as u32, b.nChannels as u32);
            }
            sys::TT_ReleaseUserAudioBlock(self.inst, block);
        }
        true
    }
}
