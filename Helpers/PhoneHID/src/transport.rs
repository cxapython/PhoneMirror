//! USB and paired Wi-Fi converge on one in-process CoreDevice adapter. The
//! Wi-Fi path only verifies existing pairings; enrollment always requires USB.
use super::{Result, phone};
use idevice::{
    IdeviceService, RsdService,
    core_device_proxy::CoreDeviceProxy,
    provider::UsbmuxdProvider,
    remote_pairing::{
        PeerDevice, RemotePairingClient, RemotePairingLockdownService, RpPairingFile,
        RpPairingSocket, connect_tls_psk_tunnel_native,
    },
    rsd::RsdHandshake,
    tcp::{adapter::Adapter, handle::AdapterHandle},
};
use security_framework::passwords::{
    delete_generic_password, get_generic_password, set_generic_password,
};
use std::{net::SocketAddr, time::Duration};
use tokio::{net::TcpStream, time::timeout};

const SERVICE: &str = "com.cxapython.phonemirror.wifi";
const HOST: &str = "PhoneMirror";
fn record(serial: &str) -> Result<RpPairingFile> {
    let bytes = get_generic_password(SERVICE, serial).map_err(|_| "WIFI_KEY")?;
    Ok(RpPairingFile::from_bytes(&bytes)?)
}
pub fn forget(serial: &str) -> Result<()> {
    match delete_generic_password(SERVICE, serial) {
        Ok(()) => Ok(()),
        Err(e) if e.code() == -25300 => Ok(()),
        Err(_) => Err("WIFI_KEY".into()),
    }
}
pub async fn enroll(provider: &UsbmuxdProvider, serial: &str) -> Result<()> {
    let service = RemotePairingLockdownService::connect(provider).await?;
    let mut client = service.into_client(HOST)?;
    let mut pairing = match get_generic_password(SERVICE, serial) {
        Ok(bytes) => RpPairingFile::from_bytes(&bytes)?,
        Err(e) if e.code() == -25300 => {
            RpPairingFile::generate(&format!("{HOST}-{}", uuid::Uuid::new_v4()))
        }
        Err(_) => return Err("WIFI_KEY".into()),
    };
    // Only the already-trusted Lockdown transport can do PIN-less setup.
    client
        .connect(&mut pairing, async || "000000".to_owned())
        .await?;
    pairing.alt_irk().ok_or("WIFI_KEY")?;
    set_generic_password(SERVICE, serial, &pairing.to_bytes()).map_err(|_| "WIFI_KEY")?;
    Ok(())
}

#[derive(Clone)]
pub struct Link(pub AdapterHandle, pub RsdHandshake);
impl Link {
    pub async fn service<T: RsdService>(
        &mut self,
    ) -> std::result::Result<T, idevice::IdeviceError> {
        T::connect_rsd(&mut self.0, &mut self.1).await
    }
    pub async fn open(serial: &str, endpoints: &[String]) -> Result<Self> {
        if endpoints.is_empty() {
            let provider = phone::usb(serial).await?;
            let proxy = CoreDeviceProxy::connect(&provider)
                .await
                .map_err(|_| "PAIR")?;
            let port = proxy.tunnel_info().server_rsd_port;
            let mut io = proxy.create_software_tunnel()?.to_async_handle();
            let rsd = RsdHandshake::new(io.connect(port).await?).await?;
            return Ok(Self(io, rsd));
        }
        let pairing = record(serial)?;
        let key = pairing.alt_irk().ok_or("WIFI_KEY")?;
        let mut matched = false;
        for entry in endpoints.chunks_exact(3) {
            let Ok(addr) = entry[0].parse::<SocketAddr>() else {
                continue;
            };
            if addr.port() == 0
                || addr.ip().is_loopback()
                || addr.ip().is_multicast()
                || addr.ip().is_unspecified()
                || !PeerDevice::validate_auth_tag(key, &entry[1], &entry[2])
            {
                continue;
            }
            matched = true;
            if let Ok(Ok(link)) = timeout(
                Duration::from_secs(6),
                Self::wireless(addr, serial, pairing.clone()),
            )
            .await
            {
                return Ok(link);
            }
        }
        Err(if matched { "WIFI" } else { "WIFI_MISSING" }.into())
    }
    async fn wireless(addr: SocketAddr, serial: &str, mut pairing: RpPairingFile) -> Result<Self> {
        let socket = TcpStream::connect(addr).await?;
        let mut client = RemotePairingClient::new(RpPairingSocket::new(socket), HOST);
        client.attempt_pair_verify().await?;
        client.validate_pairing(&mut pairing).await?;
        let port = client.create_tcp_listener().await?;
        let mut peer = addr;
        peer.set_port(port);
        let stream = TcpStream::connect(peer).await?;
        stream.set_nodelay(true)?;
        let tunnel = connect_tls_psk_tunnel_native(stream, client.encryption_key()).await?;
        let port = tunnel.info.server_rsd_port;
        let local = tunnel.info.client_address.parse()?;
        let remote = tunnel.info.server_address.parse()?;
        let mtu = tunnel.info.mtu;
        let mut adapter = Adapter::new(Box::new(tunnel.into_inner()), local, remote);
        adapter.set_mss(usize::from(mtu.clamp(1280, 8192)) - 60);
        let mut io = adapter.to_async_handle();
        let rsd = RsdHandshake::new(io.connect(port).await?).await?;
        if !rsd
            .properties
            .get("UniqueDeviceID")
            .and_then(|v| v.as_string())
            .is_some_and(|id| id.eq_ignore_ascii_case(serial))
        {
            return Err("PAIR".into());
        }
        Ok(Self(io, rsd))
    }
}
