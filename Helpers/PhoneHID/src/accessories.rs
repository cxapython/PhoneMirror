//! Optional services on the HID session’s existing tunnel. Clipboard replies
//! are framed on stdout; only fixed status tokens go to stderr.
use super::{Hid, Result};
use idevice::{
    core_device::{
        ButtonState, DataInclusionPolicy, GENERAL_PASTEBOARD, IndigoHidClient, KeyboardUsage,
        MainKeyboardService, PasteboardServiceClient,
    },
    springboardservices::{InterfaceOrientation, SpringBoardServicesClient},
};
use std::{
    io::{Read, Write},
    time::Duration,
};
use tokio::{
    sync::watch,
    time::{sleep, timeout},
};

use super::transport::Link;

fn direction(value: InterfaceOrientation) -> &'static str {
    // SpringBoard's *interface* orientation, not accelerometer coordinates.
    match value {
        InterfaceOrientation::LandscapeRight => "RIGHT",
        InterfaceOrientation::LandscapeLeft => "LEFT",
        InterfaceOrientation::Portrait | InterfaceOrientation::PortraitUpsideDown => "PORTRAIT",
        _ => "UNKNOWN",
    }
}

fn brightness_steps(dim: bool) -> (u64, usize) {
    if dim { (0x70, 16) } else { (0x6f, 4) }
}

// HID has relative keys only. Track successful presses, never a guessed original level.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum VolumeMode {
    MacOnly,
    Restore,
    Manual,
}

#[derive(Default)]
struct VolumeSteps {
    lowered: u8,
}
impl VolumeSteps {
    fn plan(&mut self, mode: VolumeMode) -> (u64, u8) {
        match mode {
            VolumeMode::MacOnly => (0xea, 20 - self.lowered),
            VolumeMode::Restore => (0xe9, std::mem::take(&mut self.lowered).min(10)),
            VolumeMode::Manual => {
                self.lowered = 0;
                (0, 0)
            }
        }
    }
}

impl Link {
    pub async fn watch_orientation(mut self) {
        let mut last = "";
        let mut client = None;
        loop {
            let sample = timeout(Duration::from_secs(2), async {
                let sb = match &mut client {
                    Some(sb) => sb,
                    None => client.insert(self.service::<SpringBoardServicesClient>().await?),
                };
                sb.get_interface_orientation().await
            })
            .await;
            let value = match sample {
                Ok(Ok(o)) => direction(o),
                _ => {
                    client = None;
                    "UNKNOWN"
                }
            };
            if value != last {
                eprintln!("ORIENTATION {value}");
                last = value;
            }
            sleep(Duration::from_millis(if client.is_some() {
                500
            } else {
                3000
            }))
            .await;
        }
    }

    pub async fn write_clipboard(mut self, text: String) {
        let result = timeout(Duration::from_secs(3), async {
            self.service::<PasteboardServiceClient<_>>()
                .await?
                .set_text(&text, GENERAL_PASTEBOARD)
                .await
        })
        .await;
        // The window rechecks focus before requesting Cmd-V.
        if matches!(result, Ok(Ok(()))) {
            eprintln!("CLIP_READY");
        } else {
            eprintln!("CLIP_ERROR");
        }
    }

    // One pull per request. No text is sent via diagnostic/status events.
    // The caller is the only reader of stdout after the READY handshake.
    pub async fn read_clipboard(mut self, after_key: bool) {
        if after_key {
            sleep(Duration::from_millis(160)).await;
        }
        let result = timeout(Duration::from_secs(2), async {
            self.service::<PasteboardServiceClient<_>>()
                .await?
                .get_with_policy(GENERAL_PASTEBOARD, DataInclusionPolicy::Threshold(8193))
                .await
        })
        .await;
        let text = match result {
            Ok(Ok(snapshot)) => Some(snapshot.text().unwrap_or_default()),
            _ => None,
        };
        let _ = clipboard_reply(&mut std::io::stdout().lock(), text.as_deref());
    }

    pub async fn button(&mut self, usage: u64) {
        let press = async {
            let mut buttons = self.service::<IndigoHidClient<_>>().await?;
            buttons.send_button(0x0c, usage, ButtonState::Down).await?;
            sleep(Duration::from_millis(80)).await;
            buttons.send_button(0x0c, usage, ButtonState::Up).await
        };
        if !matches!(timeout(Duration::from_secs(2), press).await, Ok(Ok(_))) {
            eprintln!("BUTTON_ERROR");
        }
    }

    // Separate service and task: a sequence of volume keys must not block RTP or touches.
    pub async fn run_volume(mut self, mut changes: watch::Receiver<VolumeMode>) {
        let mut steps = VolumeSteps::default();
        loop {
            let closing = changes.changed().await.is_err();
            let mut mode = *changes.borrow_and_update();
            if closing && mode != VolumeMode::Manual {
                mode = VolumeMode::Restore;
            }
            let (usage, count) = steps.plan(mode);
            if count != 0 {
                let adjust = async {
                    let mut keys = self.service::<IndigoHidClient<_>>().await?;
                    for _ in 0..count {
                        // Finish each key-up even when the user changes routes or closes the window.
                        if !closing && changes.has_changed().unwrap_or(mode == VolumeMode::MacOnly)
                        {
                            return Ok::<_, Box<dyn std::error::Error>>(());
                        }
                        keys.send_button(0x0c, usage, ButtonState::Down).await?;
                        sleep(Duration::from_millis(45)).await;
                        keys.send_button(0x0c, usage, ButtonState::Up).await?;
                        if mode == VolumeMode::MacOnly {
                            steps.lowered += 1;
                        }
                        sleep(Duration::from_millis(20)).await;
                    }
                    eprintln!(
                        "{}",
                        if mode == VolumeMode::MacOnly {
                            "VOLUME_LOWERED"
                        } else {
                            "VOLUME_RESTORED"
                        }
                    );
                    Ok(())
                };
                if !matches!(timeout(Duration::from_secs(4), adjust).await, Ok(Ok(()))) {
                    eprintln!("VOLUME_ERROR");
                }
            }
            if closing {
                break;
            }
        }
    }

    // Consumer brightness keys adjust the physical display, not video pixels.
    // There is no absolute brightness readback, so restore to a visible level.
    async fn brightness(&mut self, dim: bool, dimmed: &mut bool) -> Result<()> {
        let mut buttons = self.service::<IndigoHidClient<_>>().await?;
        let (key, count) = brightness_steps(dim);
        for _ in 0..count {
            buttons.send_button(0x0c, key, ButtonState::Down).await?;
            if dim {
                *dimmed = true;
            } // partial progress also needs cleanup
            sleep(Duration::from_millis(25)).await;
            buttons.send_button(0x0c, key, ButtonState::Up).await?;
            sleep(Duration::from_millis(15)).await;
        }
        *dimmed = dim;
        Ok(())
    }

    pub async fn run_brightness(mut self, mut requests: watch::Receiver<bool>) {
        let mut dimmed = false;
        while requests.changed().await.is_ok() {
            let dim = *requests.borrow_and_update();
            if matches!(
                timeout(Duration::from_secs(3), self.brightness(dim, &mut dimmed)).await,
                Ok(Ok(()))
            ) {
                eprintln!("{}", if dim { "DIMMED" } else { "BRIGHTENED" });
            } else {
                if dimmed {
                    eprintln!("DIMMED");
                }
                eprintln!("BRIGHTNESS_ERROR");
            }
        }
        if dimmed {
            let _ = timeout(Duration::from_secs(1), self.brightness(false, &mut dimmed)).await;
        }
    }
}

// CP + little-endian byte count, 0 = no supported text, 0xffff = failure.
pub fn clipboard_reply(out: &mut impl Write, text: Option<&str>) -> std::io::Result<()> {
    let text = text.filter(|s| s.len() <= 8192);
    let count = text.map_or(u16::MAX, |s| s.len() as u16);
    out.write_all(b"CP")?;
    out.write_all(&count.to_le_bytes())?;
    if let Some(text) = text {
        out.write_all(text.as_bytes())?;
    }
    out.flush()
}

pub enum Input {
    Touch([u8; 21]),
    Keyframe,
    MacOnly(bool),
    Keys(Vec<KeyboardUsage>),
    Clipboard(String),
    Dim(bool),
    Button(u64),
    EndKeyboard,
    Shortcut(u8),
    ReadClipboard(Option<u8>),
}

impl Input {
    pub fn read(reader: &mut impl Read) -> Result<Self> {
        let frame = super::read_frame(reader)?;
        // All extension records begin with a 9-byte header. Only a clipboard
        // write has a body; reject lengths before allocation or reading.
        Ok(match frame[0] {
            0x30 => Self::Keys(
                frame[1..9]
                    .iter()
                    .copied()
                    .filter(|&k| k != 0)
                    .map(|k| KeyboardUsage::new(k.into()))
                    .collect::<std::result::Result<_, _>>()?,
            ),
            0x31 => {
                let size = u16::from_le_bytes([frame[1], frame[2]]) as usize;
                if !(1..=8192).contains(&size) {
                    return Err("BAD_INPUT".into());
                }
                let mut body = vec![0; size];
                reader.read_exact(&mut body)?;
                Self::Clipboard(String::from_utf8(body).map_err(|_| "BAD_INPUT")?)
            }
            0x32 if frame[1] <= 1 => Self::Dim(frame[1] == 1),
            0x33 => Self::EndKeyboard,
            0x34 => Self::Shortcut(0x19), // Command-V
            0x35 => Self::ReadClipboard(match frame[1] {
                0 => None,
                1 => Some(0x06), // Command-C
                2 => Some(0x1b), // Command-X
                _ => return Err("BAD_INPUT".into()),
            }),
            0x37 => Self::Button(match frame[1] {
                1 => 0x30,
                2 => 0xb8,
                3 => 0x40,
                4 => 0xb1, // Consumer Pause, never Play/Pause (0xcd).
                5 => 0xe9,
                6 => 0xea,
                _ => return Err("BAD_INPUT".into()),
            }),
            0x38 if frame[1..].iter().all(|&b| b == 0) => Self::Keyframe,
            0x39 if frame[1] <= 1 && frame[2..].iter().all(|&b| b == 0) => {
                Self::MacOnly(frame[1] == 1)
            }
            0x36 => Self::Shortcut(0x04), // Command-A
            0..=2 | 0x80..=0x9f => Self::Touch(frame),
            _ => return Err("BAD_INPUT".into()),
        })
    }
}

#[derive(Default)]
pub struct Keyboard(Option<MainKeyboardService>);
impl Keyboard {
    pub async fn close(&mut self, hid: &mut Hid) {
        if let Some(mut service) = self.0.take() {
            let _ = timeout(
                Duration::from_secs(1),
                hid.remove_main_keyboard(&mut service),
            )
            .await;
        }
    }

    pub async fn ensure(&mut self, hid: &mut Hid) -> Result<&mut MainKeyboardService> {
        if self.0.is_none() {
            self.0 = Some(hid.create_main_keyboard().await?);
        }
        self.0.as_mut().ok_or_else(|| "KEYBOARD_ERROR".into())
    }

    async fn send(
        &mut self,
        hid: &mut Hid,
        pressed: Vec<KeyboardUsage>,
        shortcut: Option<u8>,
    ) -> Result<()> {
        if pressed.is_empty() && shortcut.is_none() && self.0.is_none() {
            return Ok(());
        }
        let service = self.ensure(hid).await?;
        if let Some(key) = shortcut {
            // iOS can interpret a simultaneous Command + key report as plain typing.
            let command = KeyboardUsage::new(0xe3)?;
            let key = KeyboardUsage::new(key.into())?;
            hid.set_main_keyboard_usages(service, [command]).await?;
            sleep(Duration::from_millis(125)).await;
            hid.set_main_keyboard_usages(service, [command, key])
                .await?;
            sleep(Duration::from_millis(125)).await;
            hid.set_main_keyboard_usages(service, [command]).await?;
            sleep(Duration::from_millis(125)).await;
            hid.set_main_keyboard_usages(service, []).await?;
        } else {
            hid.set_main_keyboard_usages(service, pressed).await?;
        }
        Ok(())
    }

    pub async fn update(
        &mut self,
        hid: &mut Hid,
        keys: Vec<KeyboardUsage>,
        shortcut: Option<u8>,
    ) -> bool {
        let temporary = shortcut.is_some() && self.0.is_none();
        let sent = timeout(Duration::from_secs(2), self.send(hid, keys, shortcut)).await;
        let failed = !matches!(sent, Ok(Ok(())));
        if temporary || failed {
            self.close(hid).await;
        }
        if failed {
            eprintln!("KEYBOARD_ERROR");
        }
        !failed
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keyframe_request_does_not_consume_the_next_touch() {
        let mut bytes = [0; 18];
        bytes[0] = 0x38;
        bytes[9] = 1;
        let mut pipe = bytes.as_slice();
        assert!(matches!(Input::read(&mut pipe), Ok(Input::Keyframe)));
        assert!(matches!(Input::read(&mut pipe), Ok(Input::Touch(_))));
    }

    #[test]
    fn wifi_volume_requests_are_bounded_and_restore_once() {
        let mut stream = [0x39, 1, 0, 0, 0, 0, 0, 0, 0, 0x39, 0, 0, 0, 0, 0, 0, 0, 0].as_slice();
        assert!(matches!(Input::read(&mut stream), Ok(Input::MacOnly(true))));
        assert!(matches!(
            Input::read(&mut stream),
            Ok(Input::MacOnly(false))
        ));
        assert!(Input::read(&mut [0x39, 2, 0, 0, 0, 0, 0, 0, 0].as_slice()).is_err());
        assert!(Input::read(&mut [0x39, 1, 0, 0, 0, 0, 0, 0, 1].as_slice()).is_err());
        let mut steps = VolumeSteps::default();
        assert_eq!(steps.plan(VolumeMode::Restore).1, 0);
        assert_eq!(steps.plan(VolumeMode::MacOnly), (0xea, 20));
        steps.lowered = 20;
        assert_eq!(steps.plan(VolumeMode::MacOnly).1, 0);
        assert_eq!(steps.plan(VolumeMode::Restore), (0xe9, 10));
        assert_eq!(steps.plan(VolumeMode::Restore).1, 0);
        steps.lowered = 3;
        assert_eq!(steps.plan(VolumeMode::Restore).1, 3);
        steps.lowered = 20;
        steps.plan(VolumeMode::Manual);
        assert_eq!(steps.plan(VolumeMode::Restore).1, 0);
    }

    #[test]
    fn system_buttons_are_allowlisted() {
        let press = |action| Input::read(&mut &[0x37, action, 0, 0, 0, 0, 0, 0, 0][..]);
        assert!(matches!(press(1), Ok(Input::Button(0x30))));
        assert!(matches!(press(2), Ok(Input::Button(0xb8))));
        assert!(matches!(press(3), Ok(Input::Button(0x40))));
        assert!(matches!(press(4), Ok(Input::Button(0xb1))));
        assert!(matches!(press(5), Ok(Input::Button(0xe9))));
        assert!(matches!(press(6), Ok(Input::Button(0xea))));
        assert!(press(0).is_err() && press(7).is_err());
    }

    #[test]
    fn clipboard_frames_and_commands() {
        let mut buf = Vec::new();
        clipboard_reply(&mut buf, Some("中\n")).unwrap();
        clipboard_reply(&mut buf, Some("")).unwrap();
        clipboard_reply(&mut buf, None).unwrap();
        assert_eq!(
            buf,
            "CP\x04\0中\nCP\0\0CP"
                .as_bytes()
                .iter()
                .copied()
                .chain([255, 255])
                .collect::<Vec<_>>()
        );
        let command = |action| Input::read(&mut &[0x35, action, 0, 0, 0, 0, 0, 0, 0][..]);
        assert!(matches!(command(0), Ok(Input::ReadClipboard(None))));
        assert!(matches!(command(1), Ok(Input::ReadClipboard(Some(0x06)))));
        assert!(matches!(command(2), Ok(Input::ReadClipboard(Some(0x1b)))));
        assert!(command(3).is_err());
        assert!(matches!(
            Input::read(&mut &[0x36; 9][..]),
            Ok(Input::Shortcut(0x04))
        ));
    }

    #[test]
    fn interface_orientation_is_not_device_orientation() {
        assert_eq!(direction(InterfaceOrientation::LandscapeRight), "RIGHT");
        assert_eq!(direction(InterfaceOrientation::LandscapeLeft), "LEFT");
        assert_eq!(direction(InterfaceOrientation::Portrait), "PORTRAIT");
        assert_eq!(direction(InterfaceOrientation::Unknown), "UNKNOWN");
    }

    #[test]
    fn text_payload_cannot_desynchronize_keyboard_and_touch() {
        let text = "你好\n📱".repeat(40);
        let [low, high] = (text.len() as u16).to_le_bytes();
        let stream = [
            &[0x30, 4, 0xe1, 0, 0, 0, 0, 0, 0][..],
            &[0x31, low, high, 0, 0, 0, 0, 0, 0],
            text.as_bytes(),
            &[0x34, 0, 0, 0, 0, 0, 0, 0, 0],
            &[0x33, 0, 0, 0, 0, 0, 0, 0, 0],
            &[0x32, 1, 0, 0, 0, 0, 0, 0, 0],
            &[0x80; 21],
        ]
        .concat();
        let mut pipe = stream.as_slice();
        let Input::Keys(keys) = Input::read(&mut pipe).unwrap() else {
            panic!()
        };
        assert_eq!(keys.iter().map(|k| k.raw()).collect::<Vec<_>>(), [4, 0xe1]);
        assert!(matches!(Input::read(&mut pipe), Ok(Input::Clipboard(s)) if s == text));
        assert!(matches!(Input::read(&mut pipe), Ok(Input::Shortcut(0x19))));
        assert!(matches!(Input::read(&mut pipe), Ok(Input::EndKeyboard)));
        assert!(matches!(Input::read(&mut pipe), Ok(Input::Dim(true))));
        assert!(matches!(Input::read(&mut pipe), Ok(Input::Touch(_))));
        assert!(pipe.is_empty());
    }

    #[test]
    fn malformed_extension_records_fail_closed() {
        for bytes in [
            vec![0x30, 0xe8, 0, 0, 0, 0, 0, 0, 0],
            vec![0x31, 0, 0, 0, 0, 0, 0, 0, 0],
            vec![0x31, 1, 32, 0, 0, 0, 0, 0, 0],
            vec![0x31, 1, 0, 0, 0, 0, 0, 0, 0, 0xff],
            vec![0x31, 2, 0, 0, 0, 0, 0, 0, 0, 65],
            vec![0x32, 3, 0, 0, 0, 0, 0, 0, 0],
        ] {
            assert!(Input::read(&mut bytes.as_slice()).is_err());
        }
    }

    #[test]
    fn consumer_controls_dim_then_partially_brighten() {
        assert_eq!(brightness_steps(true), (0x70, 16));
        assert_eq!(brightness_steps(false), (0x6f, 4));
    }
}
