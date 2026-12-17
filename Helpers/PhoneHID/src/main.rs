//! Private one-device child of the mirror window. No host listener or installation.
mod ddi;
mod streams;
use idevice::{
    IdeviceService, ReadWrite, RsdService,
    core_device::{
        CallInfoBlob, DIGITIZER_SURFACE_MAIN_TOUCHSCREEN, DisplayServiceClient, RtpPacket,
        TouchscreenContact, UniversalHidServiceClient, build_screen_audio_offer,
        build_screen_video_offer, build_start_audio_parameters, build_start_video_parameters,
        is_rtcp,
    },
    core_device_proxy::CoreDeviceProxy,
    rsd::RsdHandshake,
    tcp::handle::UdpSocketHandle,
    usbmuxd::{Connection, UsbmuxdAddr, UsbmuxdConnection},
};
use std::{io::Read, time::Duration};
use tokio::time::timeout;
use uuid::Uuid;

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;
type Hid = UniversalHidServiceClient<Box<dyn ReadWrite>>;
struct Session {
    id: Uuid,
    audio: UdpSocketHandle,
    video: UdpSocketHandle,
    hid: Hid,
}

async fn open(
    serial: &str,
    mode: &str,
    confirmed: Option<&str>,
    owned: &mut Option<streams::OwnedStream>,
    folder: Option<(&std::path::Path, &str)>,
) -> Result<Option<Session>> {
    let mut mux = UsbmuxdConnection::default().await?;
    let device = mux
        .get_devices()
        .await?
        .into_iter()
        .find(|d| d.connection_type == Connection::Usb && d.udid.eq_ignore_ascii_case(serial))
        .ok_or("USB")?;
    let provider = device.to_provider(UsbmuxdAddr::default(), "PhoneMirror");
    let proxy = CoreDeviceProxy::connect(&provider)
        .await
        .map_err(|_| "PAIR")?;
    let port = proxy.tunnel_info().server_rsd_port;
    let mut io = proxy.create_software_tunnel()?.to_async_handle();
    let mut rsd = RsdHandshake::new(io.connect(port).await?).await?;
    if matches!(mode, "--ddi-info" | "--prepare-ddi") {
        ddi::prepare(&provider, &mut io, &mut rsd, folder).await?;
        return Ok(None);
    }
    match (
        rsd.services
            .contains_key(DisplayServiceClient::rsd_service_name().as_ref()),
        rsd.services
            .contains_key(UniversalHidServiceClient::rsd_service_name().as_ref()),
    ) {
        (false, false) => return Err("NO_SERVICES".into()),
        (false, true) => return Err("NO_DISPLAY".into()),
        (true, false) => return Err("NO_HID".into()),
        _ => (),
    }
    let mut display = DisplayServiceClient::connect_rsd(&mut io, &mut rsd).await?;
    display.get_media_support_info().await?;
    if mode == "--check" {
        return Ok(None);
    }
    streams::ensure_idle(&mut display, confirmed).await?;
    let audio = io.bind_udp(0).await?;
    let video = io.bind_udp(0).await?;
    let host = io.host_ip().to_string();
    let peer = io.peer_ip().to_string();
    // Compatible offer profile from idevice/tools/src/coredevice_stream.rs (MIT).
    let profile = CallInfoBlob {
        call_id: 0,
        client_version: 1,
        device_type: "Mac17,7".into(),
        framework_version: "2205.3.1".into(),
        os_version: "25F71".into(),
        device_name: None,
        audio_device_uid: None,
    };
    let id = Uuid::new_v4();
    let call = || Uuid::new_v4().to_string().to_uppercase();
    let sound = build_screen_audio_offer(&call(), &profile)?;
    let picture = build_screen_video_offer(&call(), &profile, Uuid::new_v4().as_u128() as u32)?;
    let display = &mut owned.insert(streams::OwnedStream { display, id }).display;
    // CoreDevice negotiates audio first. Neither payload is recorded or forwarded:
    // AVFoundation remains the single source for rendering, recording and playback.
    display
        .start_media_stream(build_start_audio_parameters(
            &host,
            audio.local_port(),
            &peer,
            50000,
            sound,
            140,
            id,
        ))
        .await
        .map_err(|_| "STREAM")?;
    display
        .start_media_stream(build_start_video_parameters(
            &host,
            video.local_port(),
            &peer,
            50001,
            picture,
            140,
            1,
            id,
        ))
        .await
        .map_err(|_| "STREAM")?;
    loop {
        let data = video.recv().await?.data;
        if !is_rtcp(&data)
            && RtpPacket::parse(&data).is_some_and(|p| p.version == 2 && !p.payload.is_empty())
        {
            break;
        }
    }
    let mut hid = UniversalHidServiceClient::connect_rsd(&mut io, &mut rsd).await?;
    if !hid
        .list_connected_services()
        .await?
        .iter()
        .any(|s| s.service_id == DIGITIZER_SURFACE_MAIN_TOUCHSCREEN)
    {
        return Err("NO_TOUCH".into());
    }
    Ok(Some(Session {
        id,
        audio,
        video,
        hid,
    }))
}

// Legacy gestures: count and two xy pairs. Game frames: high bit, five-bit
// contact mask and five fixed slots. Never renumber fingers when one lifts.
fn read_frame(reader: &mut impl Read) -> std::io::Result<[u8; 21]> {
    let mut buf = [0; 21];
    reader.read_exact(&mut buf[..9])?;
    if buf[0] & 0x80 != 0 {
        reader.read_exact(&mut buf[9..])?;
    }
    Ok(buf)
}

fn decode(record: &[u8], active: &[TouchscreenContact]) -> Result<Vec<TouchscreenContact>> {
    let mask = match record.first().copied() {
        Some(0) => 0,
        Some(n @ 1..=2) if active.is_empty() || active.len() == usize::from(n) => (1 << n) - 1,
        Some(n @ 0x80..=0x9f) if record.len() == 21 => n & 0x1f,
        _ => return Err("BAD_INPUT".into()),
    };
    let mut contacts = Vec::with_capacity(5);
    for identity in 0..5 {
        if mask & (1 << identity) != 0 {
            let offset = 1 + usize::from(identity) * 4;
            let c = record.get(offset..offset + 4).ok_or("BAD_INPUT")?;
            contacts.push(TouchscreenContact {
                identity,
                touching: true,
                x: u16::from_le_bytes([c[0], c[1]]),
                y: u16::from_le_bytes([c[2], c[3]]),
            });
        } else if let Some(previous) = active.iter().find(|p| p.identity == identity) {
            contacts.push(TouchscreenContact {
                touching: false,
                ..*previous
            });
        }
    }
    Ok(contacts)
}

fn read_input() -> tokio::sync::mpsc::Receiver<[u8; 21]> {
    let (tx, rx) = tokio::sync::mpsc::channel(16);
    std::thread::spawn(move || {
        let mut stdin = std::io::stdin().lock();
        while let Ok(record) = read_frame(&mut stdin) {
            if tx.blocking_send(record).is_err() {
                break;
            }
        }
    });
    rx
}

async fn control(
    mut session: Session,
    mut rx: tokio::sync::mpsc::Receiver<[u8; 21]>,
) -> Result<()> {
    let mut active = Vec::new();
    println!("READY {}", session.id);
    let result:Result<()> = async {
        let mut last = tokio::time::Instant::now();
        loop {
            tokio::select! {
                frame=rx.recv()=>{
                    let Some(record)=frame else {return Ok(())};
                    let points=decode(&record,&active)?;
                    if points.is_empty() {continue;}
                    active.clone_from(&points);
                    timeout(Duration::from_secs(1),session.hid.send_multitouch(&points,None)).await??;
                    active.retain(|p| p.touching);
                },
                video=session.video.recv()=>{video?;last=tokio::time::Instant::now();},
                audio=session.audio.recv()=>{audio?;},
                _=tokio::time::sleep_until(last+Duration::from_secs(15))=>return Err("STREAM".into()),
            }
        }
    }.await;
    if !active.is_empty() {
        let up = decode(&[0; 9], &active)?;
        let _ = timeout(
            Duration::from_secs(1),
            session.hid.send_multitouch(&up, None),
        )
        .await;
    }
    result
}

#[tokio::main(worker_threads = 2)]
async fn main() -> std::process::ExitCode {
    let args: Vec<_> = std::env::args().collect();
    if args.len() == 3 && args[1] == "--verify-ddi" {
        return match ddi::load(std::path::Path::new(&args[2])) {
            Ok(_) => {
                println!("VERIFIED");
                0.into()
            }
            Err(_) => {
                println!("DDI_FILES");
                1.into()
            }
        };
    }
    let mut confirmed = None;
    let folder = match args.as_slice() {
        [_, mode, _] if matches!(mode.as_str(), "--check" | "--control" | "--ddi-info") => None,
        [_, mode, _, fingerprint]
            if mode == "--release-and-control"
                && fingerprint.len() == 64
                && fingerprint.bytes().all(|b| b.is_ascii_hexdigit()) =>
        {
            confirmed = Some(fingerprint.as_str());
            None
        }
        [_, mode, _, path, expected]
            if mode == "--prepare-ddi"
                && matches!(expected.as_str(), "LEGACY_17C529" | "EMPTY") =>
        {
            Some((std::path::Path::new(path), expected.as_str()))
        }
        _ => return 2.into(),
    };
    let deadline = if folder.is_some() { 100 } else { 18 };
    let mut owned = None;
    let controlling = matches!(args[1].as_str(), "--control" | "--release-and-control");
    let mut input = controlling.then(read_input);
    let handshake = timeout(
        Duration::from_secs(deadline),
        open(&args[2], &args[1], confirmed, &mut owned, folder),
    );
    // Swift closes stdin on cancellation. No contact is valid before READY.
    let opened = if let Some(rx) = &mut input {
        tokio::select! {
            biased;
            _ = rx.recv() => Ok(Ok(None)),
            result = handshake => result,
        }
    } else {
        handshake.await
    };
    let result = match opened {
        Ok(Ok(Some(session))) => control(session, input.expect("control input")).await,
        Ok(Ok(None)) => {
            if args[1] == "--check" {
                println!("AVAILABLE");
            } else if folder.is_some() {
                println!("PREPARED");
            }
            Ok(())
        }
        Ok(Err(e)) => Err(e),
        Err(_) => Err("TIMEOUT".into()),
    };
    if let Some(stream) = owned {
        stream.finish().await;
    }
    if let Err(e) = result {
        let reason = e.to_string();
        println!(
            "{}",
            match reason.as_str() {
                s if s.starts_with("BUSY ") => s,
                s @ ("USB"
                | "PAIR"
                | "NO_SERVICES"
                | "NO_DISPLAY"
                | "NO_HID"
                | "BUSY"
                | "RELEASE_FAILED"
                | "RELEASE_PENDING"
                | "STREAM"
                | "NO_TOUCH"
                | "TIMEOUT"
                | "DDI_OS"
                | "DDI_FILES"
                | "DDI_OTHER"
                | "DEV_MODE"
                | "DDI_TSS_REQUEST"
                | "DDI_TSS_CLIENT"
                | "DDI_TSS_NETWORK"
                | "DDI_TSS_TIMEOUT"
                | "DDI_TSS_TLS"
                | "DDI_TSS_HTTP"
                | "DDI_TSS_FORMAT"
                | "DDI_TSS_TICKET"
                | "DDI_TSS_REJECTED"
                | "DDI_CHANGED"
                | "DDI_IN_USE"
                | "DDI_MOUNT_OPEN"
                | "DDI_MOUNT_BUSY"
                | "DDI_MOUNT_SPACE"
                | "DDI_MOUNT_ARGUMENT"
                | "DDI_MOUNT_DENIED"
                | "DDI_MOUNT_REJECTED"
                | "DDI_MOUNT_TRANSPORT"
                | "DDI_MOUNT_REPLY") => s,
                _ => "DISCONNECTED",
            }
        );
        return 1.into();
    }
    0.into()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn contacts_and_release() {
        let p = decode(&[2, 0, 128, 255, 255, 1, 0, 2, 0], &[]).unwrap();
        assert_eq!((p[0].x, p[0].y, p[1].identity), (32768, 65535, 1));
        let up = decode(&[0; 9], &p).unwrap();
        assert_eq!(up.len(), 2);
        assert!(up.iter().all(|c| !c.touching));
        assert_eq!(up[1].x, 1);
        assert!(decode(&[1; 9], &p).is_err());
        assert!(decode(&[3; 9], &[]).is_err());
    }
    #[test]
    fn mixed_frames_and_independent_lifts() {
        let mut game = [0; 21];
        game[0] = 0x9f;
        game[5] = 42;
        game[17] = 77;
        let bytes = [&[0; 9][..], &game, &[0; 9]].concat();
        let mut pipe = bytes.as_slice();
        assert_eq!(read_frame(&mut pipe).unwrap(), [0; 21]);
        let all = decode(&read_frame(&mut pipe).unwrap(), &[]).unwrap();
        assert_eq!(all.len(), 5);
        game[0] = 0x91;
        let mixed = decode(&game, &all).unwrap();
        assert!(mixed[0].touching && mixed[4].touching);
        assert_eq!((mixed[1].touching, mixed[1].x), (false, 42));
        let held: Vec<_> = mixed.into_iter().filter(|c| c.touching).collect();
        let up = decode(&read_frame(&mut pipe).unwrap(), &held).unwrap();
        assert_eq!((up.len(), up[1].identity, up[1].x), (2, 4, 77));
        assert!(up.iter().all(|c| !c.touching));
        assert!(read_frame(&mut &game[..20]).is_err());
        assert!(decode(&[0xa0; 21], &[]).is_err());
    }
}
