use super::Result;
use idevice::{
    IdeviceService,
    afc::opcode::AfcFopenMode,
    house_arrest::HouseArrestClient,
    installation_proxy::InstallationProxyClient,
    lockdown::LockdownClient,
    provider::{IdeviceProvider, UsbmuxdProvider},
    usbmuxd::{Connection, UsbmuxdAddr, UsbmuxdConnection},
};
use plist::Value;
use std::{io::Read, path::Path};

pub async fn usb(serial: &str) -> Result<UsbmuxdProvider> {
    let device = UsbmuxdConnection::default()
        .await?
        .get_devices()
        .await?
        .into_iter()
        .find(|d| d.connection_type == Connection::Usb && d.udid.eq_ignore_ascii_case(serial))
        .ok_or("USB")?;
    Ok(device.to_provider(UsbmuxdAddr::default(), "PhoneMirror"))
}

async fn authenticated(provider: &dyn IdeviceProvider, serial: &str) -> Result<LockdownClient> {
    let mut client = LockdownClient::connect(provider).await?;
    client
        .start_session(&provider.get_pairing_file().await?)
        .await?;
    let udid = client.get_value(Some("UniqueDeviceID"), None).await?;
    if !udid
        .as_string()
        .is_some_and(|s| s.eq_ignore_ascii_case(serial))
    {
        return Err("PAIR".into());
    }
    Ok(client)
}

pub async fn command(args: &[String]) -> Result<()> {
    let serial = &args[2];
    if args[1] == "--wifi-forget" {
        super::transport::forget(serial)?;
        println!("FORGOTTEN");
        return Ok(());
    }
    let provider = usb(serial).await?;
    match args[1].as_str() {
        "--wifi-info" | "--wifi-enable" | "--wifi-disable" => {
            let domain = Some("com.apple.mobile.wireless_lockdown");
            let mut client = authenticated(&provider, serial).await?;
            let key = "EnableWifiDebugging";
            let wanted = match args[1].as_str() {
                "--wifi-enable" => Some(true),
                "--wifi-disable" => Some(false),
                _ => None,
            };
            let previous = client
                .get_value(Some(key), domain)
                .await?
                .as_boolean()
                .ok_or("WIFI")?;
            if wanted == Some(true) {
                super::transport::enroll(&provider, serial)
                    .await
                    .map_err(|e| {
                        if e.to_string() == "WIFI_KEY" {
                            "WIFI_KEY"
                        } else {
                            "WIFI_SETUP"
                        }
                    })?;
            }
            if let Some(state) = wanted
                && state != previous
            {
                client.set_value(key, Value::Boolean(state), domain).await?;
            }
            let status = client
                .get_value(Some(key), domain)
                .await?
                .as_boolean()
                .ok_or("WIFI")?;
            if wanted.is_some_and(|s| s != status) {
                return Err("WIFI".into());
            }
            println!("{}", if status { "ON" } else { "OFF" });
        }
        "--sharing" => {
            let mut client = InstallationProxyClient::connect(&provider).await?;
            let mut list = vec![];
            for (_, app) in client.get_apps(Some("User"), None).await? {
                if let Some(dict) = app.as_dictionary()
                    && dict.get("UIFileSharingEnabled").and_then(Value::as_boolean) == Some(true)
                {
                    let mut row = plist::Dictionary::new();
                    for k in ["CFBundleIdentifier", "CFBundleDisplayName", "CFBundleName"] {
                        if let Some(v) = dict.get(k) {
                            row.insert(k.into(), v.clone());
                        }
                    }
                    list.push(Value::Dictionary(row));
                }
            }
            Value::Array(list).to_writer_xml(std::io::stdout().lock())?;
        }
        "--upload" if args.len() == 5 => upload(&provider, &args[3], Path::new(&args[4])).await?,
        _ => return Err("BAD_INPUT".into()),
    }
    Ok(())
}

async fn upload(provider: &UsbmuxdProvider, bundle: &str, path: &Path) -> Result<()> {
    let name = path.file_name().and_then(|n| n.to_str()).ok_or("FILE")?;
    if name.len() > 255
        || name.chars().any(char::is_control)
        || !path.symlink_metadata()?.is_file()
        || bundle.is_empty()
        || !bundle
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-')
    {
        return Err("FILE".into());
    }
    let mut file = std::fs::File::open(path)?;
    let len = file.metadata()?.len();
    let mut afc = HouseArrestClient::connect(provider)
        .await?
        .vend_documents(bundle)
        .await?;
    let dest = format!("/Documents/{name}");
    let tmp = format!("/Documents/.phonemirror-{}.part", uuid::Uuid::new_v4());
    if afc
        .list_dir("/Documents")
        .await?
        .iter()
        .any(|s| s.to_lowercase() == name.to_lowercase())
    {
        return Err("EXISTS".into());
    }
    let result: Result<()> = async {
        let mut output = afc.open(&tmp, AfcFopenMode::WrOnly).await?;
        let mut buffer = vec![0; 64 * 1024];
        let mut total = 0;
        loop {
            let n = file.read(&mut buffer)?;
            if n == 0 {
                break;
            }
            output.write_entire(&buffer[..n]).await?;
            total += n as u64;
        }
        output.close().await?;
        if total != len || afc.get_file_info(&tmp).await?.size as u64 != len {
            return Err("SIZE".into());
        }
        if afc.get_file_info(&dest).await.is_ok() {
            return Err("EXISTS".into());
        }
        afc.rename(&tmp, &dest).await?;
        Ok(())
    }
    .await;
    if result.is_err() {
        let _ = afc.remove(&tmp).await;
    }
    result?;
    println!("SAVED {len}");
    Ok(())
}
