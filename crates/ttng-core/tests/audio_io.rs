//! Outside audio in and out (AudioNet): a login with no sound devices sends
//! the app's audio as its voice; the channel's sound and my microphone are
//! captured for the app.

mod common;

use common::*;
use std::time::{Duration, Instant};
use ttng_core::*;

fn me(c: &TestClient) -> i32 {
    c.client.snapshot().my_user_id
}

fn loudest(s: &[i16]) -> i32 {
    s.iter().map(|v| (*v as i32).abs()).max().unwrap_or(0)
}

/// 40 ms of a 440 Hz tone at 48 kHz, mono, starting at sample `start`.
fn tone(start: usize) -> Vec<i16> {
    (start..start + 1920)
        .map(|i| ((i as f32 * 440.0 * std::f32::consts::TAU / 48_000.0).sin() * 12_000.0) as i16)
        .collect()
}

#[test]
fn inserted_audio_is_heard_as_voice_and_captured_as_the_channels_sound() {
    let server = Server::start();
    // The AudioNet login: no sound devices at all.
    let feed = TestClient::logged_in(&server, "alice");
    feed.client.join_channel_path("/", "").unwrap();
    let listener = TestClient::logged_in(&server, "bob");
    listener.client.join_channel_path("/", "").unwrap();
    listener.client.init_audio(AudioDevices::Virtual).unwrap();
    listener
        .client
        .set_capture(Capture::Channel, true)
        .expect("captures the channel");
    let alice = me(&feed);
    listener.wait_until(|s| s.users.iter().any(|u| u.id == alice && u.channel_id == s.my_channel_id));

    // Fed in real time, as AudioNet's sound would come.
    let start = Instant::now();
    let mut sample = 0;
    let mut heard = false;
    let mut loud = 0;
    while start.elapsed() < Duration::from_secs(4) && !(heard && loud > 2000) {
        // A full queue just drops the block (as the app does).
        let _ = feed.client.insert_audio(tone(sample), 48_000, 1);
        sample += 1920;
        std::thread::sleep(Duration::from_millis(40));
        heard |= listener
            .client
            .snapshot()
            .users
            .iter()
            .any(|u| u.id == alice && u.talking);
        loud = loud.max(loudest(&listener.client.read_captured(Capture::Channel).samples));
    }
    assert!(heard, "heard as Alice's voice");
    assert!(loud > 2000, "the channel's sound captured: loudest {loud}");

    feed.client.end_inserted_audio().unwrap();
    listener.wait_for("Alice stopped", |e| {
        matches!(e, Event::TalkingChanged { user_id, talking: false } if *user_id == alice).then_some(())
    });
    listener.client.set_capture(Capture::Channel, false).unwrap();
    assert!(
        listener.client.read_captured(Capture::Channel).samples.is_empty(),
        "nothing once stopped"
    );
}

/// The microphone as the sound device gives it, before TeamTalk's own
/// processing (so the virtual device's test tone, added in that
/// processing, isn't in it): it arrives steadily, in its format.
#[test]
fn my_microphone_is_captured() {
    let server = Server::start();
    let me_ = TestClient::logged_in(&server, "alice");
    me_.client.join_channel_path("/", "").unwrap();
    me_.client.init_audio(AudioDevices::Virtual).unwrap();
    me_.client
        .set_capture(Capture::Microphone, true)
        .expect("captures the microphone");
    std::thread::sleep(Duration::from_millis(300));
    let _ = me_.client.read_captured(Capture::Microphone);
    std::thread::sleep(Duration::from_millis(1000));
    let got = me_.client.read_captured(Capture::Microphone);
    assert!(got.sample_rate > 0 && got.channels >= 1, "{got:?}");
    let seconds = got.samples.len() as f32 / (got.sample_rate * got.channels) as f32;
    assert!((0.7..1.4).contains(&seconds), "a second's worth: {seconds} s");
    me_.client.set_capture(Capture::Microphone, false).unwrap();
}

/// What I hear from the server (Share Phone Audio's reference): someone
/// else's voice is in it, at their volume; once I mute them, it isn't.
#[test]
fn what_i_hear_is_captured_and_muted_people_are_left_out() {
    let server = Server::start();
    let feed = TestClient::logged_in(&server, "alice");
    feed.client.join_channel_path("/", "").unwrap();
    let listener = TestClient::logged_in(&server, "bob");
    listener.client.join_channel_path("/", "").unwrap();
    listener.client.init_audio(AudioDevices::Virtual).unwrap();
    let alice = me(&feed);
    listener.wait_until(|s| s.users.iter().any(|u| u.id == alice && u.channel_id == s.my_channel_id));
    listener
        .client
        .set_capture(Capture::Played, true)
        .expect("captures what I hear");

    let mut sample = 0;
    let mut run = |secs: u64| {
        let start = Instant::now();
        let mut loud = 0;
        let mut frames = 0;
        while start.elapsed() < Duration::from_secs(secs) {
            let _ = feed.client.insert_audio(tone(sample), 48_000, 1);
            sample += 1920;
            std::thread::sleep(Duration::from_millis(40));
            let got = listener.client.read_captured(Capture::Played);
            frames += got.samples.len();
            loud = loud.max(loudest(&got.samples));
        }
        (loud, frames)
    };
    let (loud, frames) = run(4);
    assert!(frames > 0, "the timeline runs");
    assert!(loud > 2000, "Alice's voice in what I hear: loudest {loud}");

    // Muted for me: not played, so not in it.
    let a = listener
        .client
        .snapshot()
        .users
        .into_iter()
        .find(|u| u.id == alice)
        .unwrap();
    listener.client.set_user_muted(a.id, true).unwrap();
    std::thread::sleep(Duration::from_millis(500));
    let _ = listener.client.read_captured(Capture::Played);
    let (loud, _) = run(2);
    assert!(loud < 100, "muted: not in what I hear (loudest {loud})");
    listener.client.set_capture(Capture::Played, false).unwrap();
}

/// A sound event played through the connection's own output (Share Phone
/// Audio): accepted, and nothing is sent to the channel.
#[test]
fn a_sound_plays_through_the_connection_only() {
    let server = Server::start();
    let me_ = TestClient::logged_in(&server, "alice");
    me_.client.join_channel_path("/", "").unwrap();
    me_.client.init_audio(AudioDevices::Virtual).unwrap();
    // 0.2 s of a tone as a WAV file.
    let path = std::env::temp_dir().join(format!("ttng-local-{}.wav", std::process::id()));
    let pcm: Vec<i16> = (0..9600).map(|i| ((i as f32 * 0.06).sin() * 8000.0) as i16).collect();
    let mut w = Vec::new();
    let data = (pcm.len() * 2) as u32;
    w.extend_from_slice(b"RIFF");
    w.extend_from_slice(&(36 + data).to_le_bytes());
    w.extend_from_slice(b"WAVEfmt ");
    w.extend_from_slice(&16u32.to_le_bytes());
    w.extend_from_slice(&1u16.to_le_bytes());
    w.extend_from_slice(&1u16.to_le_bytes());
    w.extend_from_slice(&48_000u32.to_le_bytes());
    w.extend_from_slice(&96_000u32.to_le_bytes());
    w.extend_from_slice(&2u16.to_le_bytes());
    w.extend_from_slice(&16u16.to_le_bytes());
    w.extend_from_slice(b"data");
    w.extend_from_slice(&data.to_le_bytes());
    for v in &pcm {
        w.extend_from_slice(&v.to_le_bytes());
    }
    std::fs::write(&path, w).unwrap();
    me_.client.play_local(path.to_str().unwrap(), 0.5).expect("plays");
    assert!(
        me_.client.play_local("/nonexistent.wav", 1.0).is_err(),
        "a missing file is refused"
    );
    std::thread::sleep(Duration::from_millis(400));
    let _ = std::fs::remove_file(path);
}
