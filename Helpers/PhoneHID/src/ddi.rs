//! Optional, explicitly requested developer disk preparation, never part of --control.
use super::Result;
use idevice::{
    IdeviceError, IdeviceService, RsdService,
    amfi::AmfiClient,
    cryptexd::{
        Cryptex1Assets, CryptexInstallRequest, CryptexdClient, CryptexdError, installed_ddi,
    },
    lockdown::LockdownClient,
    mobile_image_mounter::ImageMounter,
    provider::UsbmuxdProvider,
    rsd::RsdHandshake,
    tcp::handle::AdapterHandle,
    tss::{TSSRequest, select_cryptex_build_identity},
};
use sha2::{Digest, Sha256};
use std::{path::Path, time::Duration};

const MOUNT: &str = "/System/Developer";
const TARGET: &str = "27.2.52.0";

// Only accept the exact five files of the reviewed 27B52 release. Hash the bytes we
// actually pass to idevice, not a pathname that can change after checking it.
pub fn load(folder: &Path) -> Result<Cryptex1Assets> {
    let read = |name: &str, len: u64, hash: &str| -> Result<Vec<u8>> {
        let path = folder.join(name);
        let meta = path.symlink_metadata().map_err(|_| "DDI_FILES")?;
        if !meta.is_file() || meta.len() != len {
            return Err("DDI_FILES".into());
        }
        let bytes = std::fs::read(path).map_err(|_| "DDI_FILES")?;
        if format!("{:x}", Sha256::digest(&bytes)) != hash {
            return Err("DDI_FILES".into());
        }
        Ok(bytes)
    };
    let manifest: plist::Dictionary = plist::from_bytes(&read(
        "BuildManifest.plist",
        804097,
        "537391eb2f37e604fc693f422c1568af97220067853e663391ba3e8258569d6e",
    )?)?;
    let identity = select_cryptex_build_identity(&manifest)?.clone();
    Ok(Cryptex1Assets::from_parts(
        read(
            "Image.dmg",
            17239040,
            "500d4139f7963650e6c796d950267ed38909e7d183ad26bba073257529bfe173",
        )?,
        read(
            "Image.dmg.trustcache",
            1851,
            "2719aa3f1c99245432512116fb8a56d55ec224c706e545772d4c17c1233ac475",
        )?,
        read(
            "Image.dmg.cryptex_info",
            428,
            "0180ee20ce5daa7978fe38f24c742361726789ea6af82c3c1d2afc480734a531",
        )?,
        read(
            "Image.dmg.root_hash",
            229,
            "5f3281961396be5fe008e11641ffc25c7db24c11d3789ff0c4ff0fa6d47b94ca",
        )?,
        identity,
    ))
}

#[derive(Debug, PartialEq, Eq)]
enum Mounted {
    Empty,
    Legacy,
    Current,
    Other,
}

fn classify(images: &[plist::Value], cryptex: Option<&str>) -> Mounted {
    if let Some(version) = cryptex {
        return if version == TARGET {
            Mounted::Current
        } else {
            Mounted::Other
        };
    }
    let mut mounted = Mounted::Empty;
    for image in images {
        let Some(info) = image.as_dictionary() else {
            return Mounted::Other;
        };
        let text = |key: &str| info.get(key).and_then(plist::Value::as_string);
        if text("MountPath") != Some(MOUNT) {
            continue;
        }
        let version = info
            .get("PersonalizedImageVersionInfo")
            .and_then(plist::Value::as_dictionary)
            .and_then(|v| v.get("ProductBuildVersion"))
            .and_then(plist::Value::as_string);
        if mounted != Mounted::Empty
            || text("DiskImageType") != Some("Personalized")
            || version != Some("17C529")
        {
            return Mounted::Other;
        }
        mounted = Mounted::Legacy;
    }
    mounted
}

async fn inspect(
    provider: &UsbmuxdProvider,
    io: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
) -> Result<Mounted> {
    let version = LockdownClient::connect(provider)
        .await?
        .get_value(Some("ProductVersion"), None)
        .await?;
    if version.as_string().and_then(|s| s.split('.').next()) != Some("27") {
        return Err("DDI_OS".into());
    }
    if !AmfiClient::connect(provider)
        .await?
        .get_developer_mode_status()
        .await?
    {
        return Err("DEV_MODE".into());
    }
    let images = ImageMounter::connect(provider)
        .await?
        .copy_devices()
        .await?;
    let installed = installed_ddi(io, rsd).await?;
    Ok(classify(
        &images,
        installed.as_ref().map(|v| v.version.as_str()),
    ))
}

// idevice 0.1.68's default TSS transport is plaintext. Only serialize the
// personalization fields produced by its Cryptex builder, and use HTTPS.
async fn sign(mut request: TSSRequest, identity: &plist::Dictionary) -> Result<Vec<u8>> {
    let mut payload = plist::Dictionary::new();
    for key in [
        "@HostPlatformInfo",
        "@VersionInfo",
        "@UUID",
        "@Cryptex1,Ticket",
        "Cryptex1,Nonce",
        "Cryptex1,ProductionMode",
        "Cryptex1,UDID",
        "Cryptex1,UniqueTagList",
    ] {
        payload.insert(key.into(), request.remove(key).ok_or("DDI_TSS_REQUEST")?);
    }
    let manifest = identity
        .get("Manifest")
        .and_then(plist::Value::as_dictionary)
        .ok_or("DDI_FILES")?;
    for key in identity
        .keys()
        .chain(manifest.keys())
        .filter(|k| k.starts_with("Cryptex1,"))
    {
        if let Some(value) = request.remove(key) {
            payload.insert(key.clone(), value);
        }
    }
    let mut xml = Vec::new();
    plist::to_writer_xml(&mut xml, &payload).map_err(|_| "DDI_TSS_REQUEST")?;
    post_tss(&xml).await
}

// gs.apple.com can chain to an Apple CA trusted by macOS but absent from
// idevice's bundled webpki roots. Use the system TLS verifier, never -k or HTTP.
// No curlrc, redirects, request files, ticket logs or device data in argv.
async fn post_tss(xml: &[u8]) -> Result<Vec<u8>> {
    use std::process::Stdio;
    use tokio::io::AsyncWriteExt;
    let mut child = tokio::process::Command::new("/usr/bin/curl")
        .args([
            "-q",
            "--silent",
            "--proto",
            "=https",
            "--no-location",
            "--connect-timeout",
            "10",
            "--max-time",
            "28",
            "--max-filesize",
            "1048576",
            "--header",
            "Content-Type: text/xml; charset=utf-8",
            "--header",
            "Cache-Control: no-cache",
            "--user-agent",
            "InetURL/1.0",
            "--data-binary",
            "@-",
            "--write-out",
            "\n%{http_code}",
            "https://gs.apple.com/TSS/controller?action=2",
        ])
        .env_clear()
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .map_err(|_| "DDI_TSS_CLIENT")?;
    let mut stdin = child.stdin.take().ok_or("DDI_TSS_CLIENT")?;
    stdin.write_all(xml).await.map_err(|_| "DDI_TSS_CLIENT")?;
    drop(stdin);
    let output = child
        .wait_with_output()
        .await
        .map_err(|_| "DDI_TSS_CLIENT")?;
    decode_transfer(output.status.code(), &output.stdout)
}

fn decode_transfer(exit: Option<i32>, stdout: &[u8]) -> Result<Vec<u8>> {
    match exit {
        Some(0) => (),
        Some(28) => return Err("DDI_TSS_TIMEOUT".into()),
        Some(35 | 51 | 60 | 77) => return Err("DDI_TSS_TLS".into()),
        Some(63) => return Err("DDI_TSS_FORMAT".into()),
        _ => return Err("DDI_TSS_NETWORK".into()),
    }
    let body = stdout.strip_suffix(b"\n200").ok_or("DDI_TSS_HTTP")?;
    decode_response(std::str::from_utf8(body).map_err(|_| "DDI_TSS_FORMAT")?)
}

fn decode_response(body: &str) -> Result<Vec<u8>> {
    let body = body.trim();
    let status = body
        .strip_prefix("STATUS=")
        .and_then(|s| s.split_once('&'))
        .and_then(|(code, _)| code.parse::<u32>().ok())
        .ok_or("DDI_TSS_FORMAT")?;
    if status != 0 {
        return Err("DDI_TSS_REJECTED".into());
    }
    let data = body
        .strip_prefix("STATUS=0&MESSAGE=SUCCESS&REQUEST_STRING=")
        .ok_or("DDI_TSS_FORMAT")?;
    let response: plist::Dictionary =
        plist::from_bytes(data.as_bytes()).map_err(|_| "DDI_TSS_FORMAT")?;
    response
        .get("Cryptex1,Ticket")
        .or_else(|| response.get("ApImg4Ticket"))
        .and_then(plist::Value::as_data)
        .filter(|b| !b.is_empty())
        .map(<[u8]>::to_vec)
        .ok_or_else(|| "DDI_TSS_TICKET".into())
}

// Keep device identifiers, paths and ticket contents out of the helper output.
fn mount_failure(error: IdeviceError) -> &'static str {
    match error {
        IdeviceError::Cryptexd(CryptexdError::RoutineFailed { detail, .. }) => {
            match detail.as_str() {
                "EBUSY (16)" => "DDI_MOUNT_BUSY",
                "ENOSPC (28)" => "DDI_MOUNT_SPACE",
                "EINVAL (22)" => "DDI_MOUNT_ARGUMENT",
                "EPERM (1)" | "EACCES (13)" => "DDI_MOUNT_DENIED",
                _ => "DDI_MOUNT_REJECTED",
            }
        }
        IdeviceError::Socket(_) | IdeviceError::Xpc(_) => "DDI_MOUNT_TRANSPORT",
        IdeviceError::Timeout => "TIMEOUT",
        _ => "DDI_MOUNT_REPLY",
    }
}

pub async fn prepare(
    provider: &UsbmuxdProvider,
    io: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
    folder: Option<(&Path, &str)>,
) -> Result<()> {
    let before = inspect(provider, io, rsd).await?;
    let Some((folder, expected)) = folder else {
        println!(
            "{}",
            match before {
                Mounted::Legacy => "LEGACY_17C529",
                Mounted::Empty => "EMPTY",
                Mounted::Current => "CURRENT_27B52",
                Mounted::Other => "OTHER",
            }
        );
        return Ok(());
    };
    match before {
        Mounted::Other => return Err("DDI_OTHER".into()),
        Mounted::Current => return Ok(()),
        _ => (),
    }
    if !matches!(
        (&before, expected),
        (Mounted::Legacy, "LEGACY_17C529") | (Mounted::Empty, "EMPTY")
    ) {
        return Err("DDI_CHANGED".into());
    }
    let assets = load(folder)?;
    // Same personalization as idevice install_ddi, but wait for Apple's response
    // before releasing the legacy developer image. Never persist the ticket.
    let chip = CryptexdClient::connect_rsd(io, rsd)
        .await?
        .read_personalization_identifiers()
        .await?;
    let nonce = CryptexdClient::connect_rsd(io, rsd)
        .await?
        .cryptex_nonce(assets.nonce_domain()?)
        .await?;
    let mut request = TSSRequest::new();
    request
        .add_cryptex1_tags(&assets.build_identity, &chip, &nonce)
        .map_err(|_| "DDI_TSS_REQUEST")?;
    let ticket = tokio::time::timeout(
        Duration::from_secs(30),
        sign(request, &assets.build_identity),
    )
    .await
    .map_err(|_| "DDI_TSS_TIMEOUT")??;
    let properties = assets.cryptex1_properties()?;
    let install = CryptexInstallRequest::new(
        assets.image,
        assets.trustcache,
        ticket,
        assets.info,
        assets.volumehash,
        properties,
    );
    if inspect(provider, io, rsd).await? != before {
        return Err("DDI_CHANGED".into());
    }
    let client = CryptexdClient::connect_rsd(io, rsd)
        .await
        .map_err(|_| "DDI_MOUNT_OPEN")?;
    if before == Mounted::Legacy {
        ImageMounter::connect(provider)
            .await?
            .unmount_image(MOUNT)
            .await
            .map_err(|_| "DDI_IN_USE")?;
    }
    client.install(install).await.map_err(mount_failure)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn image(build: &str) -> plist::Value {
        let mut info = plist::Dictionary::new();
        info.insert("ProductBuildVersion".into(), build.into());
        let mut value = plist::Dictionary::new();
        value.insert("MountPath".into(), MOUNT.into());
        value.insert("DiskImageType".into(), "Personalized".into());
        value.insert("PersonalizedImageVersionInfo".into(), info.into());
        value.into()
    }
    #[test]
    fn mount_errors_do_not_expose_device_details() {
        for (detail, code) in [
            ("EBUSY (16)", "DDI_MOUNT_BUSY"),
            ("EINVAL (22)", "DDI_MOUNT_ARGUMENT"),
            ("private diagnostic", "DDI_MOUNT_REJECTED"),
        ] {
            let error = CryptexdError::RoutineFailed {
                routine: "install".into(),
                detail: detail.into(),
            };
            assert_eq!(mount_failure(error.into()), code);
        }
    }

    // Exercise the actual dependency's encoder, not just the request struct:
    // idevice 0.1.68 used the nonce setting for BOTH fields on the wire.
    #[tokio::test]
    async fn ddi_install_keeps_distinct_persistence_fields_on_wire() {
        use idevice::xpc::{XPCMessage, XPCObject};
        use tokio::io::AsyncReadExt;
        let (socket, mut peer) = tokio::io::duplex(8192);
        let client = CryptexdClient::new(socket).await.unwrap();
        let request = CryptexInstallRequest::new(
            vec![1],
            vec![2],
            vec![3],
            vec![4],
            vec![5],
            Default::default(),
        );
        let send = tokio::spawn(client.install(request));
        let receive = async {
            let mut preface = [0; 24];
            peer.read_exact(&mut preface).await.unwrap();
            assert_eq!(&preface, b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n");
            loop {
                let mut header = [0; 9];
                peer.read_exact(&mut header).await.unwrap();
                let len = u32::from_be_bytes([0, header[0], header[1], header[2]]) as usize;
                let mut data = vec![0; len];
                peer.read_exact(&mut data).await.unwrap();
                // DATA on the root stream, excluding the handshake.
                if header[3] != 0 || header[5..] != [0, 0, 0, 1] {
                    continue;
                }
                let Some(XPCObject::Dictionary(msg)) = XPCMessage::decode(&data).unwrap().message
                else {
                    continue;
                };
                if msg.get("routine").and_then(XPCObject::as_string) == Some("install") {
                    let args = msg["argv"].as_dictionary().unwrap();
                    return (
                        args["persistence"].as_unsigned_integer(),
                        args["nonce-persistence"].as_unsigned_integer(),
                    );
                }
            }
        };
        let fields = tokio::time::timeout(Duration::from_secs(2), receive)
            .await
            .unwrap();
        send.abort();
        assert_eq!(fields, (Some(2), Some(1)));
    }
    #[test]
    fn accepts_only_success_with_a_ticket() {
        for name in ["Cryptex1,Ticket", "ApImg4Ticket"] {
            let response = format!(
                "STATUS=0&MESSAGE=SUCCESS&REQUEST_STRING=<plist><dict><key>{name}</key><data>AQID</data></dict></plist>\n200"
            );
            assert_eq!(
                decode_transfer(Some(0), response.as_bytes()).unwrap(),
                [1, 2, 3]
            );
        }
        for dict in [
            "",
            "<key>Cryptex1,Ticket</key><data/>",
            "<key>Cryptex1,Ticket</key><string>bad</string>",
        ] {
            let response = format!(
                "STATUS=0&MESSAGE=SUCCESS&REQUEST_STRING=<plist><dict>{dict}</dict></plist>"
            );
            assert_eq!(
                decode_response(&response).unwrap_err().to_string(),
                "DDI_TSS_TICKET"
            );
        }
    }
    #[test]
    fn distinguishes_signing_failures_without_echoing_response_contents() {
        for (exit, body, code) in [
            (60, "", "DDI_TSS_TLS"),
            (28, "", "DDI_TSS_TIMEOUT"),
            (6, "", "DDI_TSS_NETWORK"),
            (0, "redirect\n302", "DDI_TSS_HTTP"),
            (
                0,
                "STATUS=94&MESSAGE=private detail\n200",
                "DDI_TSS_REJECTED",
            ),
            (0, "STATUS=0&MESSAGE=SUCCESS\n200", "DDI_TSS_FORMAT"),
            (
                0,
                "STATUS=0&MESSAGE=SUCCESS&REQUEST_STRING=invalid\n200",
                "DDI_TSS_FORMAT",
            ),
        ] {
            assert_eq!(
                decode_transfer(Some(exit), body.as_bytes())
                    .unwrap_err()
                    .to_string(),
                code
            );
        }
    }
    #[test]
    fn only_known_legacy_image_can_be_released() {
        assert_eq!(classify(&[], None), Mounted::Empty);
        assert_eq!(classify(&[image("17C529")], None), Mounted::Legacy);
        assert_eq!(classify(&[image("17C530")], None), Mounted::Other);
        assert_eq!(
            classify(&[image("17C529"), image("17C529")], None),
            Mounted::Other
        );
        assert_eq!(classify(&[image("17C529")], Some("28.1")), Mounted::Other);
        assert_eq!(classify(&[], Some(TARGET)), Mounted::Current);
    }
    #[test]
    fn missing_files_fail_closed() {
        assert!(load(Path::new("/nonexistent-phone-ddi")).is_err());
    }
}
