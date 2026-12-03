//! MP3 recordings. BearWare's library encodes MP3 only on Windows, so
//! recordings are made as WAV and turned into MP3 here, with LAME.

use std::error::Error;
use std::fs::File;
use std::io::{BufReader, Read, Write};
use std::path::Path;

use mp3lame_encoder::{Bitrate, Builder, FlushNoGap, InterleavedPcm, MonoPcm, Quality};

fn le(b: &[u8]) -> u32 {
    b.iter().rev().fold(0, |n, b| n << 8 | u32::from(*b))
}

/// Up to the samples: channels and rate.
fn header(f: &mut impl Read) -> Result<(u8, u32), Box<dyn Error>> {
    let mut riff = [0; 12];
    f.read_exact(&mut riff)?;
    if &riff[..4] != b"RIFF" || &riff[8..] != b"WAVE" {
        return Err("not a WAV file".into());
    }
    let mut format = None;
    loop {
        let mut chunk = [0; 8];
        f.read_exact(&mut chunk)?;
        if &chunk[..4] == b"data" {
            return format.ok_or_else(|| "no format".into());
        }
        let size = u64::from(le(&chunk[4..]));
        let mut body = Vec::new();
        f.take(size + (size & 1)).read_to_end(&mut body)?;
        if &chunk[..4] == b"fmt " && body.len() >= 16 {
            let (channels, bits) = (le(&body[2..4]), le(&body[14..16]));
            if bits != 16 || !(1..=2).contains(&channels) {
                return Err("not 16-bit mono or stereo".into());
            }
            format = Some((channels as u8, le(&body[4..8])));
        }
    }
}

/// The WAV is deleted once the MP3 is complete.
pub fn wav_to_mp3(wav: &Path, mp3: &Path) -> Result<(), Box<dyn Error>> {
    let mut input = BufReader::new(File::open(wav)?);
    let (channels, rate) = header(&mut input)?;
    let mut b = Builder::new().ok_or("LAME couldn't start")?;
    b.set_num_channels(channels).map_err(|e| format!("{e:?}"))?;
    b.set_sample_rate(rate).map_err(|e| format!("{e:?}"))?;
    b.set_brate(Bitrate::Kbps128).map_err(|e| format!("{e:?}"))?;
    b.set_quality(Quality::Good).map_err(|e| format!("{e:?}"))?;
    let mut lame = b.build().map_err(|e| format!("{e:?}"))?;
    let part = mp3.with_extension("part");
    let mut out = File::create(&part)?;
    // A second at a time: recordings can be hours long.
    let second = u64::from(rate) * 2 * u64::from(channels);
    loop {
        let mut raw = Vec::new();
        (&mut input).take(second).read_to_end(&mut raw)?;
        let samples: Vec<i16> = raw.chunks_exact(2).map(|c| i16::from_le_bytes([c[0], c[1]])).collect();
        if samples.is_empty() {
            break;
        }
        let mut coded = Vec::with_capacity(mp3lame_encoder::max_required_buffer_size(samples.len()));
        if channels == 1 {
            lame.encode_to_vec(MonoPcm(&samples), &mut coded)
        } else {
            lame.encode_to_vec(InterleavedPcm(&samples), &mut coded)
        }
        .map_err(|e| format!("{e:?}"))?;
        out.write_all(&coded)?;
    }
    let mut last = Vec::with_capacity(7200);
    lame.flush_to_vec::<FlushNoGap>(&mut last).map_err(|e| format!("{e:?}"))?;
    out.write_all(&last)?;
    out.sync_all()?;
    std::fs::rename(part, mp3)?;
    std::fs::remove_file(wav)?;
    Ok(())
}
