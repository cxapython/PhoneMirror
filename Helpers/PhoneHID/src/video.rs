//! HEVC access units use the reverse direction of the existing private socket.
//! stdout remains reserved for READY + clipboard replies.
use super::Result;
use idevice::{
    core_device::{HevcDepacketizer, RtpPacket, build_frame_ack, build_rctl, is_rtcp},
    tcp::handle::UdpSocketHandle,
};
use std::{fs::File, io::Write, os::fd::AsFd, time::Instant};

pub struct Video {
    decoder: HevcDepacketizer,
    frame: Vec<u8>,
    output: std::sync::mpsc::SyncSender<Vec<u8>>,
    ssrc: u32,
    frames: u16,
    start: Instant,
    last_report: u128,
    last_rate: u128,
    mbps: u32,
    ts: Option<u32>,
}
impl Video {
    pub fn new(ssrc: u32, mbps: u32) -> Result<Self> {
        let mut writer = File::from(std::io::stdin().as_fd().try_clone_to_owned()?);
        let (output, rx) = std::sync::mpsc::sync_channel::<Vec<u8>>(48);
        std::thread::spawn(move || {
            for frame in rx {
                if writer
                    .write_all(&(frame.len() as u32).to_be_bytes())
                    .and_then(|_| writer.write_all(&frame))
                    .is_err()
                {
                    break;
                }
            }
        });
        Ok(Self {
            decoder: HevcDepacketizer::new(),
            frame: vec![],
            output,
            ssrc,
            frames: 0,
            start: Instant::now(),
            last_report: 0,
            last_rate: 0,
            mbps,
            ts: None,
        })
    }
    fn finish(&mut self) -> Result<()> {
        if !self.frame.is_empty() {
            self.output
                .try_send(std::mem::take(&mut self.frame))
                .map_err(|_| "STREAM")?;
            self.frames = self.frames.wrapping_add(1);
        }
        Ok(())
    }
    pub async fn feed(&mut self, socket: &UdpSocketHandle, data: &[u8], port: u16) -> Result<()> {
        if is_rtcp(data) {
            return Ok(());
        }
        let Some(p) = RtpPacket::parse(data) else {
            return Ok(());
        };
        if p.payload_type != 100 {
            return Ok(());
        }
        if self.ts != Some(p.timestamp) {
            self.finish()?;
            self.ts = Some(p.timestamp);
        }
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
        if ms - self.last_report >= 50 {
            self.last_report = ms;
            socket
                .send_to(
                    port,
                    build_rctl(self.ssrc, ms as u16, self.frames, p.sequence_number),
                )
                .await?;
        }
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
