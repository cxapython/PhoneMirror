//! Private one-device child of the mirror window. No host listener or installation.
mod accessories;
use accessories::{Input, Keyboard, VolumeMode};
mod transport;
use transport::Link;
mod video;
use idevice::tcp::handle::UdpSocketHandle;
mod ddi;
mod phone;
mod streams;
use idevice::{
    ReadWrite, RsdService,
    core_device::{
        CallInfoBlob, DIGITIZER_SURFACE_MAIN_TOUCHSCREEN, DisplayServiceClient, RtpPacket,
        TouchscreenContact, UniversalHidServiceClient, build_screen_audio_offer,
        build_screen_video_offer, build_start_audio_parameters, build_start_video_parameters,
        is_rtcp,
    },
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
    link: Link,
    picture: Option<video::Video>,
    audio_feedback: Option<video::Feedback>,
    video_feedback: Option<video::Feedback>,
}

async fn open(
    serial: &str,
    mode: &str,
    endpoints: &[String],
    rate: Option<u32>,
    confirmed: Option<&str>,
    owned: &mut Option<streams::OwnedStream>,
    folder: Option<(&std::path::Path, &str)>,
) -> Result<Option<Session>> {
    let mut link = Link::open(serial, endpoints).await?;
    {
        let Link(io, rsd) = &mut link;
        if matches!(mode, "--ddi-info" | "--prepare-ddi") {
            ddi::prepare(&phone::usb(serial).await?, io, rsd, folder).await?;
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
    }
    let mut display = link.service::<DisplayServiceClient<_>>().await?;
    display.get_media_support_info().await?;
    if mode == "--check" {
        return Ok(None);
    }
    streams::ensure_idle(&mut display, confirmed).await?;
    let audio = link.0.bind_udp(0).await?;
    let video = link.0.bind_udp(0).await?;
    let host = link.0.host_ip().to_string();
    let peer = link.0.peer_ip().to_string();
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
    let ssrc = Uuid::new_v4().as_u128() as u32;
    let picture = build_screen_video_offer(&call(), &profile, ssrc)?;
    let display = &mut owned.insert(streams::OwnedStream { display, id }).display;
    // In control-only mode AVFoundation already owns USB audio. Requesting it
    // again can fail the entire handshake. Video mirrors don't require sound either.
    let audio_reply = if rate.is_some() {
        let sound = build_screen_audio_offer(&call(), &profile)?;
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
            .ok()
    } else {
        None
    };
    let audio_feedback = audio_reply.as_ref().and_then(video::Feedback::negotiated);
    let video_reply = display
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
    let mut video_feedback = video::Feedback::negotiated(&video_reply);
    let mut picture = rate.map(|rate| video::Video::new(ssrc, rate)).transpose()?;
    if audio_reply.is_none()
        && let Some(p) = &picture
    {
        p.audio(&[]);
    }
    loop {
        let packet = video.recv().await?;
        if let Some(rtp) = media_packet(&packet.data, 100, &mut video_feedback) {
            if let Some(p) = &mut picture {
                p.feed(&video, &rtp, packet.source_port).await?;
            }
            break;
        }
    }
    let mut hid = link.service::<Hid>().await?;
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
        link,
        picture,
        video_feedback,
        audio_feedback,
    }))
}

fn media_packet<'a>(
    data: &'a [u8],
    kind: u8,
    feedback: &mut Option<video::Feedback>,
) -> Option<RtpPacket<'a>> {
    if is_rtcp(data) {
        return None;
    }
    let packet = RtpPacket::parse(data)?;
    if packet.payload_type != kind
        || packet.payload.is_empty()
        || feedback
            .as_mut()
            .is_some_and(|report| !report.accept(&packet))
    {
        return None;
    }
    Some(packet)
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

fn read_input() -> tokio::sync::mpsc::Receiver<Input> {
    let (tx, rx) = tokio::sync::mpsc::channel(16);
    std::thread::spawn(move || {
        let mut stdin = std::io::stdin().lock();
        while let Ok(record) = Input::read(&mut stdin) {
            if tx.blocking_send(record).is_err() {
                break;
            }
        }
    });
    rx
}

async fn control(
    mut session: Session,
    mut rx: tokio::sync::mpsc::Receiver<Input>,
    wifi: bool,
) -> Result<()> {
    let mut active = Vec::new();
    let mut keyboard = Keyboard::default();
    let mut clipboard = tokio::task::JoinSet::new();
    let orientation = tokio::task::spawn_local(session.link.clone().watch_orientation());
    let (dim, changes) = tokio::sync::watch::channel(false);
    let brightness = tokio::task::spawn_local(session.link.clone().run_brightness(changes));
    let (volume, routes) = tokio::sync::watch::channel(VolumeMode::Manual);
    let volume_task =
        wifi.then(|| tokio::task::spawn_local(session.link.clone().run_volume(routes)));
    println!("READY {}", session.id);
    let result:Result<()> = async {
        let mut tick = tokio::time::interval(Duration::from_millis(250));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut last_report = std::time::Instant::now();
        let mut last_packet = last_report;
        loop {
            tokio::select! {
                frame=rx.recv()=>{
                    let record = match frame {
                        None => return Ok(()),
                        Some(Input::Touch(record)) => record,
                        Some(Input::Keyframe) => {
                            if let Some(p)=&mut session.picture {p.request_keyframe();}
                            continue;
                        }
                        Some(Input::MacOnly(enabled)) => {
                            let _ = volume.send(if enabled { VolumeMode::MacOnly } else { VolumeMode::Restore });
                            continue;
                        }
                        Some(Input::Button(code)) => {
                            if matches!(code, 0xe9 | 0xea) { let _ = volume.send(VolumeMode::Manual); }
                            // Eject toggles the on-screen keyboard only with a hardware keyboard attached.
                            if code == 0xb8 && !matches!(timeout(Duration::from_secs(2), keyboard.ensure(&mut session.hid)).await, Ok(Ok(_))) {
                                eprintln!("KEYBOARD_ERROR");
                                continue;
                            }
                            session.link.button(code).await;
                            continue;
                        }
                        Some(Input::Dim(value)) => { let _ = dim.send(value); continue; }
                        Some(Input::Keys(keys)) => { keyboard.update(&mut session.hid, keys, None).await; continue; }
                        Some(Input::EndKeyboard) => { keyboard.close(&mut session.hid).await; continue; }
                        Some(Input::Shortcut(code)) => {
                            keyboard.update(&mut session.hid, vec![], Some(code)).await;
                            continue;
                        }
                        Some(Input::ReadClipboard(key)) => {
                            if key.is_some() && !keyboard.update(&mut session.hid, vec![], key).await {
                                accessories::clipboard_reply(&mut std::io::stdout().lock(), None)?;
                            } else {
                                clipboard.spawn_local(session.link.clone().read_clipboard(key.is_some()));
                            }
                            continue;
                        }
                        Some(Input::Clipboard(text)) => {
                            clipboard.spawn_local(session.link.clone().write_clipboard(text));
                            continue;
                        }
                    };
                    let points=decode(&record,&active)?;
                    if points.is_empty() {continue;}
                    active.clone_from(&points);
                    timeout(Duration::from_secs(1),session.hid.send_multitouch(&points,None)).await??;
                    active.retain(|p| p.touching);
                },
                _=clipboard.join_next(), if !clipboard.is_empty()=>{},
                video=session.video.recv()=>{
                    let data=video?;
                    last_packet=std::time::Instant::now();
                    if let Some(rtp)=media_packet(&data.data,100,&mut session.video_feedback) {
                        if let Some(p)=&mut session.picture {p.feed(&session.video,&rtp,data.source_port).await?;}
                    }
                },
                audio=session.audio.recv()=>{
                    let data=audio?;
                    if let Some(rtp)=media_packet(&data.data,101,&mut session.audio_feedback) {
                        if let Some(p)=&session.picture {p.audio(rtp.payload);}
                    }
                },
                _=tick.tick()=>{
                    let now=std::time::Instant::now();
                    // A static screen can stop producing pictures while RTCP is still live.
                    if now.duration_since(last_packet)>=Duration::from_secs(15) { return Err("STREAM".into()); }
                    let report=now.duration_since(last_report)>=Duration::from_secs(1);
                    let key=session.picture.as_mut().is_some_and(|p| p.needs_keyframe(now, report));
                    if report {
                        last_report=now;
                        if let Some(f)=&mut session.audio_feedback {let _ = f.send(&session.audio,false).await;}
                    }
                    if report || key {
                        if let Some(f)=&mut session.video_feedback {f.send(&session.video,key).await?;}
                    }
                },
            }
        }
    }.await;
    orientation.abort();
    clipboard.abort_all();
    drop(dim);
    drop(volume);
    if !active.is_empty() {
        let up = decode(&[0; 9], &active)?;
        let _ = timeout(
            Duration::from_secs(1),
            session.hid.send_multitouch(&up, None),
        )
        .await;
    }
    keyboard.close(&mut session.hid).await;
    let _ = brightness.await;
    if let Some(task) = volume_task {
        let _ = task.await;
    }
    result
}

fn is_fingerprint(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|b| b.is_ascii_hexdigit())
}

fn video_arguments<'a>(
    mode: &str,
    args: &'a [String],
) -> Option<(u32, &'a [String], Option<&'a str>)> {
    let (confirmed, args) = match args {
        [flag, signature, rest @ ..] if flag == "--release" && is_fingerprint(signature) => {
            (Some(signature.as_str()), rest)
        }
        _ => (None, args),
    };
    let [mbps, services @ ..] = args else {
        return None;
    };
    let bps @ 0..=80 = mbps.parse::<u32>().ok()? else {
        return None;
    };
    match mode {
        "--wifi-mirror"
            if !services.is_empty() && services.len() % 3 == 0 && services.len() <= 192 =>
        {
            ()
        }
        "--usb-video" if services.is_empty() => (),
        _ => return None,
    }
    Some((bps, services, confirmed))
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
    if args.len() >= 3
        && matches!(
            args[1].as_str(),
            "--wifi-info"
                | "--wifi-enable"
                | "--wifi-disable"
                | "--wifi-forget"
                | "--sharing"
                | "--upload"
        )
    {
        return match phone::command(&args).await {
            Ok(()) => 0.into(),
            Err(e) => {
                eprintln!(
                    "{}",
                    match e.to_string().as_str() {
                        "EXISTS" => "手机已有同名文件，未覆盖。",
                        "USB" => "请连接 USB 并解锁 iPhone。",
                        "WIFI_KEY" => "无法访问 Mac 钥匙串中的无线配对记录。",
                        "WIFI_SETUP" => "未完成 USB 无线配对，请解锁手机并确认信任。",
                        _ => "操作未完成，请检查设备信任、开发者模式和应用的文件共享权限。",
                    }
                );
                1.into()
            }
        };
    }
    let mut confirmed = None;
    let mut endpoints: &[String] = &[];
    let mut rate = None;
    let folder = match args.as_slice() {
        [_, mode, _, options @ ..] if matches!(mode.as_str(), "--wifi-mirror" | "--usb-video") => {
            let Some((bps, services, signature)) = video_arguments(mode, options) else {
                return 2.into();
            };
            rate = Some(bps);
            endpoints = services;
            confirmed = signature;
            None
        }
        [_, mode, _] if matches!(mode.as_str(), "--check" | "--control" | "--ddi-info") => None,
        [_, mode, _, fingerprint]
            if mode == "--release-and-control" && is_fingerprint(fingerprint) =>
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
    let controlling =
        rate.is_some() || matches!(args[1].as_str(), "--control" | "--release-and-control");
    let mut input = controlling.then(read_input);
    let handshake = timeout(
        Duration::from_secs(deadline),
        open(
            &args[2], &args[1], endpoints, rate, confirmed, &mut owned, folder,
        ),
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
        Ok(Ok(Some(session))) => {
            tokio::task::LocalSet::new()
                .run_until(control(
                    session,
                    input.expect("control input"),
                    !endpoints.is_empty(),
                ))
                .await
        }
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
        stream.finish(&args[2], endpoints).await;
    }
    if let Err(e) = result {
        let reason = e.to_string();
        println!(
            "{}",
            match reason.as_str() {
                s if s.starts_with("BUSY ") => s,
                s @ ("USB"
                | "WIFI"
                | "WIFI_KEY"
                | "WIFI_MISSING"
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
    fn screen_release_requires_a_fingerprint_and_valid_transport_options() {
        let args = |values: &[&str]| values.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let signature = "a".repeat(64);
        let plain = args(&["12", "endpoint", "identifier", "tag"]);
        let wifi = args(&[
            "--release",
            &signature,
            "12",
            "endpoint",
            "identifier",
            "tag",
        ]);
        let usb = args(&["--release", &signature, "0"]);
        assert_eq!(
            video_arguments("--wifi-mirror", &plain),
            Some((12, &plain[1..], None))
        );
        assert_eq!(
            video_arguments("--wifi-mirror", &wifi),
            Some((12, &wifi[3..], Some(signature.as_str())))
        );
        assert_eq!(
            video_arguments("--usb-video", &usb),
            Some((0, &usb[3..], Some(signature.as_str())))
        );
        assert!(video_arguments("--wifi-mirror", &usb).is_none());
        assert!(video_arguments("--usb-video", &wifi).is_none());
        assert!(
            video_arguments(
                "--wifi-mirror",
                &args(&[
                    "--release",
                    "invalid",
                    "12",
                    "endpoint",
                    "identifier",
                    "tag"
                ])
            )
            .is_none()
        );
        assert!(video_arguments("--usb-video", &args(&["--release", &signature, "81"])).is_none());
    }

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
