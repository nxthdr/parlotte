//! Containers for voice messages.
//!
//! Matrix voice messages are Opus in an Ogg file. Apple's frameworks encode
//! and play Opus, but only in their own CAF container (the oldest macOS we
//! support can't open Ogg). The audio is the same in both, so it is only
//! repackaged here, without encoding it again.

use crate::error::{ParlotteError, Result};

/// Opus always counts time in 48 kHz samples, whatever was recorded.
const SAMPLE_RATE: u64 = 48_000;
/// About a second of audio.
const PACKETS_PER_PAGE: usize = 50;
/// The longest an Opus packet can be: 120 ms.
const MAX_PACKET_SAMPLES: u64 = 5760;

/// Opus audio, taken out of its container.
#[derive(Debug, PartialEq)]
struct Opus<'a> {
    channels: u8,
    /// Samples at the start that only warm up the decoder.
    pre_skip: u16,
    /// Samples to play, without those.
    samples: u64,
    packets: Vec<std::borrow::Cow<'a, [u8]>>,
}

fn invalid(what: &str) -> ParlotteError {
    ParlotteError::Room {
        message: format!("invalid audio: {what}"),
    }
}

/// Repackage a recording as what other Matrix clients expect.
pub fn ogg_from_caf(caf: &[u8]) -> Result<Vec<u8>> {
    Ok(write_ogg(&read_caf(caf)?))
}

/// What Apple's frameworks need to play some audio: Ogg is repackaged, other
/// formats are left as they are.
pub fn playable_audio(data: Vec<u8>) -> Result<Vec<u8>> {
    if data.starts_with(b"OggS") {
        Ok(write_caf(&read_ogg(&data)?))
    } else {
        Ok(data)
    }
}

/// `count` levels standing for the whole of `waveform`: the loudest of each part.
pub(crate) fn resample(waveform: &[f32], count: usize) -> Vec<f32> {
    if waveform.is_empty() {
        return vec![];
    }
    (0..count)
        .map(|i| {
            let start = i * waveform.len() / count;
            let end = ((i + 1) * waveform.len()).div_ceil(count).max(start + 1);
            waveform[start..end].iter().copied().fold(0., f32::max)
        })
        .collect()
}

/// Reads big-endian values off the front of a slice.
struct Reader<'a>(&'a [u8]);

impl<'a> Reader<'a> {
    fn take(&mut self, count: usize) -> Result<&'a [u8]> {
        let (taken, rest) = self
            .0
            .split_at_checked(count)
            .ok_or_else(|| invalid("it ends too soon"))?;
        self.0 = rest;
        Ok(taken)
    }

    fn array<const N: usize>(&mut self) -> Result<[u8; N]> {
        Ok(self.take(N)?.try_into().expect("N bytes were taken"))
    }

    /// CAF's variable-length integers: 7 bits a byte, most significant first.
    fn varint(&mut self) -> Result<usize> {
        let mut value = 0usize;
        loop {
            let [byte] = self.array()?;
            value = value
                .checked_mul(128)
                .and_then(|v| v.checked_add(usize::from(byte & 0x7f)))
                .ok_or_else(|| invalid("a packet is too large"))?;
            if byte & 0x80 == 0 {
                return Ok(value);
            }
        }
    }
}

fn read_caf(caf: &[u8]) -> Result<Opus<'_>> {
    let mut reader = Reader(caf);
    if reader.take(4)? != b"caff" {
        return Err(invalid("not a CAF file"));
    }
    reader.take(4)?;

    let (mut desc, mut pakt, mut data) = (None, None, None);
    while !reader.0.is_empty() {
        let kind: [u8; 4] = reader.array()?;
        let size = i64::from_be_bytes(reader.array()?);
        // Audio of unknown size goes on until the end.
        let size = usize::try_from(size).unwrap_or(reader.0.len());
        let chunk = reader.take(size)?;
        match &kind {
            b"desc" => desc = Some(Reader(chunk)),
            b"pakt" => pakt = Some(Reader(chunk)),
            b"data" => data = Some(Reader(chunk)),
            _ => {}
        }
    }
    let (Some(mut desc), Some(mut pakt), Some(mut data)) = (desc, pakt, data) else {
        return Err(invalid("incomplete CAF file"));
    };

    let rate = f64::from_be_bytes(desc.array()?);
    let format = desc.take(4)?;
    if format != b"opus" || rate != SAMPLE_RATE as f64 {
        return Err(invalid("not 48 kHz Opus"));
    }
    desc.take(12)?;
    let channels = u32::from_be_bytes(desc.array()?);

    let count = i64::from_be_bytes(pakt.array()?);
    let samples = i64::from_be_bytes(pakt.array()?);
    let priming = i32::from_be_bytes(pakt.array()?);
    pakt.take(4)?;
    // Where to edit; not part of the audio.
    data.take(4)?;
    let mut packets = vec![];
    for _ in 0..count {
        let size = pakt.varint()?;
        packets.push(data.take(size)?.into());
    }
    Ok(Opus {
        channels: channels
            .try_into()
            .map_err(|_| invalid("too many channels"))?,
        pre_skip: priming.try_into().map_err(|_| invalid("bad start"))?,
        samples: samples.try_into().map_err(|_| invalid("bad length"))?,
        packets,
    })
}

fn write_ogg(audio: &Opus) -> Vec<u8> {
    let mut head = b"OpusHead\x01".to_vec();
    head.push(audio.channels);
    head.extend(audio.pre_skip.to_le_bytes());
    head.extend((SAMPLE_RATE as u32).to_le_bytes());
    // No gain; mono or stereo.
    head.extend([0, 0, 0]);
    let vendor = b"parlotte";
    let mut tags = b"OpusTags".to_vec();
    tags.extend((vendor.len() as u32).to_le_bytes());
    tags.extend(vendor);
    tags.extend(0u32.to_le_bytes());

    let mut ogg = vec![];
    let mut sequence = 0;
    let mut page = |flags: u8, position: u64, packets: &[&[u8]]| {
        ogg.extend(ogg_page(flags, position, sequence, packets));
        sequence += 1;
    };
    page(FIRST_PAGE, 0, &[&head]);
    page(0, 0, &[&tags]);

    let end = u64::from(audio.pre_skip) + audio.samples;
    let mut position = 0;
    let mut pending: Vec<&[u8]> = vec![];
    let mut segments = 0;
    let mut packets = audio.packets.iter().peekable();
    while let Some(packet) = packets.next() {
        pending.push(packet);
        segments += packet.len() / 255 + 1;
        position += packet_samples(packet);
        // A page holds at most 255 segments of 255 bytes.
        let is_full = pending.len() == PACKETS_PER_PAGE
            || packets
                .peek()
                .is_some_and(|next| segments + next.len() / 255 + 1 > 255);
        if packets.peek().is_none() {
            // Where to stop, in the middle of the last packet.
            page(LAST_PAGE, position.min(end), &pending);
        } else if is_full {
            page(0, position, &pending);
            pending.clear();
            segments = 0;
        }
    }
    ogg
}

const FIRST_PAGE: u8 = 2;
const LAST_PAGE: u8 = 4;

fn ogg_page(flags: u8, position: u64, sequence: u32, packets: &[&[u8]]) -> Vec<u8> {
    let mut page = b"OggS\0".to_vec();
    page.push(flags);
    page.extend(position.to_le_bytes());
    // Tells apart streams in one file; there's only one.
    page.extend(1u32.to_le_bytes());
    page.extend(sequence.to_le_bytes());
    let checksum_at = page.len();
    page.extend([0; 4]);
    let mut sizes = vec![];
    for packet in packets {
        sizes.extend(std::iter::repeat_n(255, packet.len() / 255));
        sizes.push((packet.len() % 255) as u8);
    }
    page.push(sizes.len() as u8);
    page.extend(sizes);
    page.extend(packets.iter().copied().flatten());
    let checksum = ogg_checksum(&page);
    page[checksum_at..checksum_at + 4].copy_from_slice(&checksum.to_le_bytes());
    page
}

/// CRC-32 with polynomial 0x04c11db7, not reflected.
fn ogg_checksum(data: &[u8]) -> u32 {
    data.iter().fold(0, |crc, byte| {
        (0..8).fold(crc ^ (u32::from(*byte) << 24), |crc, _| {
            (crc << 1) ^ if crc >> 31 == 1 { 0x04c1_1db7 } else { 0 }
        })
    })
}

/// More than five hours, usually. Each takes memory, however small it is.
const MAX_PACKETS: usize = 1_000_000;

/// How long a packet lasts, from its first two bytes (RFC 6716, section 3.1).
fn packet_samples(packet: &[u8]) -> u64 {
    let Some(first) = packet.first() else {
        return 0;
    };
    let config = first >> 3;
    let frame = match config {
        0..=11 => [480, 960, 1920, 2880][usize::from(config % 4)],
        12..=15 => [480, 960][usize::from(config % 2)],
        _ => [120, 240, 480, 960][usize::from(config % 4)],
    };
    let frames = match first & 3 {
        0 => 1,
        1 | 2 => 2,
        _ => u64::from(packet.get(1).unwrap_or(&0) & 0x3f),
    };
    (frame * frames).min(MAX_PACKET_SAMPLES)
}

fn read_ogg(ogg: &[u8]) -> Result<Opus<'_>> {
    let mut reader = Reader(ogg);
    let mut stream = None;
    let mut packets: Vec<Vec<u8>> = vec![];
    // The packet that goes on in the next segment.
    let mut open: Option<Vec<u8>> = None;
    let mut end = 0;
    // A file cut short plays as far as it goes.
    while reader.0.starts_with(b"OggS") && packets.len() < MAX_PACKETS {
        let Ok(header) = reader.take(27) else { break };
        let position = u64::from_le_bytes(header[6..14].try_into().expect("8 bytes"));
        let serial = &header[14..18];
        let Ok(sizes) = reader.take(usize::from(header[26])) else {
            break;
        };
        let Ok(body) = reader.take(sizes.iter().map(|s| usize::from(*s)).sum()) else {
            break;
        };
        let mut body = Reader(body);
        // Only the first stream, in case there are others.
        if *stream.get_or_insert(serial) != serial {
            continue;
        }
        for size in sizes {
            let packet = open.get_or_insert_default();
            packet.extend(body.take(usize::from(*size))?);
            if *size < 255 {
                packets.extend(open.take().filter(|packet| !packet.is_empty()));
            }
        }
        // All ones: no packet ends on this page.
        if position != u64::MAX {
            end = position;
        }
    }

    let mut packets = packets.into_iter();
    let head = packets
        .next()
        .filter(|head| head.starts_with(b"OpusHead") && head.len() >= 19)
        .ok_or_else(|| invalid("not Opus"))?;
    let (channels, mapping) = (head[9], head[18]);
    if !(1..=2).contains(&channels) || mapping != 0 {
        return Err(invalid("unsupported channels"));
    }
    let pre_skip = u16::from_le_bytes([head[10], head[11]]);
    // The tags.
    packets.next();
    let packets: Vec<std::borrow::Cow<[u8]>> = packets
        .filter(|packet| packet_samples(packet) > 0)
        .map(Into::into)
        .collect();
    let total: u64 = packets.iter().map(|p| packet_samples(p)).sum();
    // Not more than there is, whatever it says.
    let samples = match end {
        0 => total,
        end => end.min(total),
    }
    .saturating_sub(pre_skip.into());
    if samples == 0 {
        return Err(invalid("it's empty"));
    }
    Ok(Opus {
        channels,
        pre_skip,
        samples,
        packets,
    })
}

fn write_caf(audio: &Opus) -> Vec<u8> {
    let durations: Vec<u64> = audio.packets.iter().map(|p| packet_samples(p)).collect();
    // 0: packets differ, and the table says how long each one is.
    let common = match durations.first() {
        Some(first) if durations.iter().all(|d| d == first) => *first,
        _ => 0,
    };
    let mut caf = b"caff\0\x01\0\0".to_vec();
    let mut chunk = |kind: &[u8; 4], content: &[u8]| {
        caf.extend(kind);
        caf.extend((content.len() as i64).to_be_bytes());
        caf.extend(content);
    };

    let mut desc = (SAMPLE_RATE as f64).to_be_bytes().to_vec();
    desc.extend(b"opus");
    desc.extend([0; 8]);
    desc.extend((common as u32).to_be_bytes());
    desc.extend(u32::from(audio.channels).to_be_bytes());
    desc.extend([0; 4]);
    chunk(b"desc", &desc);

    let total: u64 = durations.iter().sum();
    let remainder = total.saturating_sub(audio.samples + u64::from(audio.pre_skip));
    let mut table = (audio.packets.len() as i64).to_be_bytes().to_vec();
    table.extend((audio.samples as i64).to_be_bytes());
    table.extend(i32::from(audio.pre_skip).to_be_bytes());
    table.extend(i32::try_from(remainder).unwrap_or(i32::MAX).to_be_bytes());
    for (packet, duration) in audio.packets.iter().zip(&durations) {
        push_varint(&mut table, packet.len());
        if common == 0 {
            push_varint(&mut table, *duration as usize);
        }
    }
    chunk(b"pakt", &table);

    let mut data = vec![0; 4];
    data.extend(audio.packets.iter().flat_map(|p| p.iter()));
    chunk(b"data", &data);
    caf
}

fn push_varint(bytes: &mut Vec<u8>, value: usize) {
    for shift in (1..usize::BITS / 7 + 1).rev() {
        if value >> (shift * 7) > 0 {
            bytes.push((value >> (shift * 7)) as u8 | 0x80);
        }
    }
    bytes.push((value & 0x7f) as u8);
}

/// A recording for other tests.
#[cfg(test)]
pub(crate) fn silent_caf() -> Vec<u8> {
    write_caf(&Opus {
        channels: 1,
        pre_skip: 0,
        samples: 960,
        packets: vec![vec![0x78, 0].into()],
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Packets of 20 ms each, of these sizes.
    fn audio(sizes: impl IntoIterator<Item = usize>) -> Opus<'static> {
        let packets: Vec<_> = sizes
            .into_iter()
            .enumerate()
            .map(|(i, size)| {
                let mut packet = vec![i as u8; size];
                packet[0] = 0x78;
                packet.into()
            })
            .collect();
        Opus {
            channels: 1,
            pre_skip: 312,
            samples: packets.len() as u64 * 960 - 312 - 100,
            packets,
        }
    }

    #[test]
    fn audio_survives_both_containers() {
        // Sizes around those that take another segment, page or varint byte.
        for sizes in [
            vec![1],
            vec![80; 120],
            vec![126, 127, 128, 254, 255, 256, 510, 511],
            vec![1275; 90],
        ] {
            let audio = audio(sizes);
            assert_eq!(read_caf(&write_caf(&audio)).unwrap(), audio);
            assert_eq!(read_ogg(&write_ogg(&audio)).unwrap(), audio);
        }
    }

    #[test]
    fn packets_of_different_lengths_are_listed_with_their_length() {
        let mut audio = audio([10, 10]);
        audio.packets[1].to_mut()[0] = 0x70;
        assert_eq!(packet_samples(&audio.packets[1]), 480);
        let caf = write_caf(&audio);
        let table = [10u8, 0x87, 0x40, 10, 0x83, 0x60];
        assert!(caf.windows(table.len()).any(|w| w == table));
    }

    #[test]
    fn ogg_checksum_matches_the_reference() {
        // The published check value of CRC-32/CKSUM, which inverts it.
        assert_eq!(!ogg_checksum(b"123456789"), 0x765e_7680);
    }

    #[test]
    fn broken_files_are_errors() {
        let good = write_ogg(&audio([80; 60]));
        // Cut anywhere, it's an error or a shorter recording, never a panic.
        for end in 0..good.len() {
            let _ = read_ogg(&good[..end]);
        }
        let long = write_ogg(&audio([80; 600]));
        let cut = read_ogg(&long[..long.len() - 10]).unwrap();
        assert!((300..600).contains(&cut.packets.len()));
        let caf = write_caf(&audio([80; 3]));
        for end in 0..caf.len() {
            assert!(read_caf(&caf[..end]).is_err());
        }
        assert!(playable_audio(b"OggS".to_vec()).is_err());
        assert_eq!(playable_audio(b"other".to_vec()).unwrap(), b"other");
    }

    #[test]
    fn a_waveform_keeps_its_peaks() {
        assert_eq!(resample(&[0., 1., 0., 0.5], 2), [1., 0.5]);
        assert_eq!(resample(&[0.1, 0.9], 4), [0.1, 0.1, 0.9, 0.9]);
        assert!(resample(&[], 4).is_empty());
    }
}
