//! HEVC and audio access units share the reverse direction of the existing private socket.
//! stdout remains reserved for READY + clipboard replies.
use super::Result;
use idevice::{
    core_device::{
        HevcDepacketizer, ReportBlock, RtpPacket, build_frame_ack, build_keyframe_request,
        build_liveness,
    },
    tcp::handle::UdpSocketHandle,
};
use std::{
    fs::File,
    io::Write,
    os::fd::AsFd,
    time::{Duration, Instant},
};

// The stream configuration names local/remote from the phone's perspective.
pub struct Feedback {
    port: u16,
    sender: u32,
    media: u32,
    highest: Option<u32>,
    fir: u8,
}

impl Feedback {
    pub fn negotiated(reply: &plist::Value) -> Option<Self> {
        fn lookup<'a>(node: &'a plist::Value, name: &str) -> Option<&'a plist::Value> {
            match node {
                plist::Value::Dictionary(fields) => fields
                    .get(name)
                    .or_else(|| fields.values().find_map(|v| lookup(v, name))),
                plist::Value::Array(items) => items.iter().find_map(|v| lookup(v, name)),
                _ => None,
            }
        }
        let config = lookup(reply, "streamConfig")?;
        let number = |key| lookup(config, key)?.as_unsigned_integer();
        Some(Self {
            port: number("SourcePort")?.try_into().ok()?,
            sender: number("RemoteSSRC")?.try_into().ok()?,
            media: number("LocalSSRC")?.try_into().ok()?,
            highest: None,
            fir: 0,
        })
    }

    // Never feed a stray synchronization source into the active HEVC sequence space.
    pub fn accept(&mut self, packet: &RtpPacket<'_>) -> bool {
        if packet.ssrc != self.media || packet.payload.is_empty() {
            return false;
        }
        let seq = packet.sequence_number;
        let last = self.highest.unwrap_or(u32::from(seq));
        let delta = seq.wrapping_sub(last as u16);
        if delta < 0x8000 {
            self.highest = Some(last.wrapping_add(u32::from(delta)));
        }
        true
    }

    pub async fn send(&mut self, socket: &UdpSocketHandle, key: bool) -> Result<()> {
        let report = [ReportBlock {
            source_ssrc: self.media,
            highest_seq: self.highest.unwrap_or_default(),
            ..Default::default()
        }];
        let bytes = if key {
            self.fir = self.fir.wrapping_add(1);
            build_keyframe_request(self.sender, "PhoneMirror", self.media, &report, self.fir)
        } else {
            build_liveness(self.sender, "PhoneMirror", &report)
        };
        socket.send_to(self.port, bytes).await?;
        Ok(())
    }
}

// One writer for both tracks: the high bit marks audio, the low 31 bits are
// the byte count. An empty audio record indicates a failed negotiation.
struct Unit {
    audio: bool,
    bytes: Vec<u8>,
}
impl Unit {
    fn write_to(&self, writer: &mut impl Write) -> std::io::Result<()> {
        let header = (u32::from(self.audio) << 31) | self.bytes.len() as u32;
        writer.write_all(&header.to_be_bytes())?;
        writer.write_all(&self.bytes)
    }
}

pub struct Video {
    decoder: HevcDepacketizer,
    frame: Vec<u8>,
    output: std::sync::mpsc::SyncSender<Unit>,
    ssrc: u32,
    start: Instant,
    last_rate: u128,
    mbps: u32,
    ts: Option<u32>,
    last_frame: Instant,
    recovering: bool,
    pending_since: Option<Instant>,
}
impl Video {
    pub fn new(ssrc: u32, mbps: u32) -> Result<Self> {
        let mut writer = File::from(std::io::stdin().as_fd().try_clone_to_owned()?);
        let (output, rx) = std::sync::mpsc::sync_channel::<Unit>(48);
        std::thread::spawn(move || {
            for frame in rx {
                if frame.write_to(&mut writer).is_err() {
                    break;
                }
            }
        });
        Ok(Self::with_output(ssrc, mbps, output))
    }
    fn with_output(ssrc: u32, mbps: u32, output: std::sync::mpsc::SyncSender<Unit>) -> Self {
        Self {
            decoder: HevcDepacketizer::new(),
            frame: vec![],
            output,
            ssrc,
            start: Instant::now(),
            last_rate: 0,
            mbps,
            ts: None,
            last_frame: Instant::now(),
            recovering: false,
            pending_since: None,
        }
    }
    pub fn audio(&self, payload: &[u8]) {
        // Never block the input loop on sound.
        if payload.len() <= 4096 {
            let _ = self.output.try_send(Unit {
                audio: true,
                bytes: payload.to_vec(),
            });
        }
    }
    fn finish(&mut self) -> Result<()> {
        if !self.frame.is_empty() {
            // Parameter sets may arrive separately. Forward them, but don't end recovery
            // until an HEVC random-access picture (NAL types 16–21) arrives.
            if self.recovering {
                self.recovering = !self
                    .frame
                    .windows(4)
                    .any(|n| n[..3] == [0, 0, 1] && (16..=21).contains(&((n[3] >> 1) & 63)));
            }
            use std::sync::mpsc::TrySendError;
            match self.output.try_send(Unit {
                audio: false,
                bytes: std::mem::take(&mut self.frame),
            }) {
                Ok(()) => self.pending_since = None,
                Err(TrySendError::Full(_)) => {
                    // A slow reader during a burst must not disconnect the touch service.
                    self.request_keyframe();
                    return Ok(());
                }
                Err(TrySendError::Disconnected(_)) => return Err("STREAM".into()),
            }
            if !self.recovering {
                self.last_frame = Instant::now();
            }
        }
        Ok(())
    }
    pub fn request_keyframe(&mut self) {
        self.recovering = true;
    }

    pub fn needs_keyframe(&mut self, now: Instant, report: bool) -> bool {
        // Reset only a stalled partial picture. An idle phone may resume with
        // delta frames referencing the last picture, so retain its decoder state.
        if self
            .pending_since
            .is_some_and(|t| now.duration_since(t) >= Duration::from_secs(1))
        {
            self.decoder = HevcDepacketizer::new();
            self.frame.clear();
            self.ts = None;
            self.pending_since = None;
            self.request_keyframe();
        }
        self.recovering || (report && now.duration_since(self.last_frame) >= Duration::from_secs(1))
    }

    pub async fn feed(
        &mut self,
        socket: &UdpSocketHandle,
        p: &RtpPacket<'_>,
        port: u16,
    ) -> Result<()> {
        if self.ts != Some(p.timestamp) {
            self.finish()?;
            self.ts = Some(p.timestamp);
        }
        self.pending_since.get_or_insert_with(Instant::now);
        self.decoder.push(p.sequence_number, p.timestamp, p.payload);
        self.frame.extend(self.decoder.take_output());
        if self.frame.len() > 16 * 1024 * 1024 {
            return Err("STREAM".into());
        }
        if p.marker {
            self.finish()?;
            socket
                .send_to(port, build_frame_ack(self.ssrc, p.timestamp))
                .await?;
        }
        let ms = self.start.elapsed().as_millis();
        // Do not send a guessed RCTL packet ID: iOS rejects both the frame
        // counter and the RTP sequence number. Use the timestamp ACK above.
        if self.mbps != 0 && (self.last_rate == 0 || ms.saturating_sub(self.last_rate) >= 500) {
            self.last_rate = ms.max(1);
            socket
                .send_to(port, remb(self.ssrc, p.ssrc, self.mbps * 1_000_000))
                .await?;
        }
        Ok(())
    }
}
// RTCP receiver-estimated maximum bitrate. The encoder can ignore this hint.
fn remb(sender: u32, media: u32, mut bps: u32) -> Vec<u8> {
    let mut exponent = 0;
    while bps > 0x3ffff {
        exponent += 1;
        bps >>= 1;
    }
    let mut out = vec![0x8f, 206, 0, 5];
    out.extend(sender.to_be_bytes());
    out.extend([0; 4]);
    out.extend(b"REMB");
    out.extend((1u32 << 24 | exponent << 18 | bps).to_be_bytes());
    out.extend(media.to_be_bytes());
    out
}
#[test]
fn feedback_uses_requested_rate() {
    let bytes = remb(1, 2, 8_000_000);
    assert_eq!(bytes.len(), 24);
    let field = u32::from_be_bytes(bytes[16..20].try_into().unwrap());
    assert_eq!((field & 0x3ffff) << ((field >> 18) & 63), 8_000_000);
}

#[test]
fn feedback_filters_stray_sources_and_extends_sequence_numbers() {
    let mut cfg = plist::Dictionary::new();
    cfg.insert("LocalSSRC".into(), 42u32.into());
    cfg.insert("RemoteSSRC".into(), 99u32.into());
    cfg.insert("SourcePort".into(), 51000u32.into());
    let mut reply = plist::Dictionary::new();
    reply.insert("streamConfig".into(), cfg.into());
    let mut feedback = Feedback::negotiated(&reply.into()).unwrap();
    let mut packet = RtpPacket::parse(&[128, 100, 255, 255, 0, 0, 0, 0, 0, 0, 0, 42, 1]).unwrap();
    assert!(feedback.accept(&packet));
    packet.ssrc = 99;
    packet.sequence_number = 12;
    assert!(!feedback.accept(&packet));
    packet.ssrc = 42;
    packet.sequence_number = 0;
    assert!(feedback.accept(&packet));
    packet.sequence_number = 65535;
    assert!(feedback.accept(&packet));
    assert_eq!(feedback.highest, Some(65536));
}

#[test]
fn recovery_resets_partial_data_and_waits_for_random_access() {
    let (out, _rx) = std::sync::mpsc::sync_channel(4);
    let mut video = Video::with_output(7, 0, out);
    let start = video.last_frame;
    video.pending_since = Some(start);
    video.frame.extend([1, 2, 3]);
    assert!(!video.needs_keyframe(start + Duration::from_millis(500), true));
    assert!(video.needs_keyframe(start + Duration::from_secs(1), true));
    assert!(video.frame.is_empty());
    video.frame.extend([0, 0, 1, 2, 1]);
    video.finish().unwrap();
    assert!(video.needs_keyframe(Instant::now(), false));
    video.frame.extend([0, 0, 0, 1, 38, 1]);
    video.finish().unwrap();
    assert!(!video.needs_keyframe(Instant::now(), false));
}

#[test]
fn quiet_screen_can_resume_with_delta_without_losing_control() {
    let (out, rx) = std::sync::mpsc::sync_channel(1);
    let mut video = Video::with_output(7, 0, out);
    assert!(video.needs_keyframe(Instant::now() + Duration::from_secs(30), true));
    assert!(!video.recovering);
    video.frame.extend([0, 0, 1, 2, 1]);
    video.finish().unwrap();
    assert!(!video.needs_keyframe(Instant::now(), false));
    video.frame.extend([0, 0, 1, 2, 1]);
    video.finish().unwrap();
    assert!(video.needs_keyframe(Instant::now(), false));
    drop(rx);
    video.frame.extend([0, 0, 1, 38, 1]);
    assert!(video.finish().is_err());
}

#[test]
fn bounded_audio_is_framed_without_changing_picture_recovery() {
    let (out, rx) = std::sync::mpsc::sync_channel(2);
    let mut video = Video::with_output(7, 0, out);
    video.audio(&[0; 4097]);
    video.audio(&[1, 2]);
    video.frame.extend([0, 0, 1, 2]);
    video.finish().unwrap();
    video.audio(&[3]);
    let mut bytes = Vec::new();
    for unit in rx.try_iter() {
        unit.write_to(&mut bytes).unwrap();
    }
    assert_eq!(bytes, [128, 0, 0, 2, 1, 2, 0, 0, 0, 4, 0, 0, 1, 2]);
    assert!(!video.recovering);
}
