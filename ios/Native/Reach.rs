use super::{Fault, Result};
use idevice::{
    core_device::{CoreDeviceServiceClient, ScreenCaptureServiceClient, UniversalHidServiceClient},
    remote_pairing::{
        connect_tls_psk_tunnel_native, RemotePairingClient, RpPairingFile, RpPairingSocket,
    },
    rsd::RsdHandshake,
    cryptexd::{install_ddi, Cryptex1Assets},
    tcp::{adapter::Adapter, handle::AdapterHandle},
    IdeviceError, ReadWrite, RsdService,
};
use std::{borrow::Cow, net::Ipv4Addr};
use tokio::net::TcpStream;

const LOCAL: Ipv4Addr = Ipv4Addr::new(10, 7, 0, 1);
type Channel = RemotePairingClient<RpPairingSocket<TcpStream>>;

pub struct Verified {
    control: Channel,
    pub port: u16,
}

pub struct Link {
    pub handle: AdapterHandle,
    pub services: RsdHandshake,
    pub display: Option<Display>,
    info: Option<Info>,
    pub capture_service: Option<ScreenCaptureServiceClient<Box<dyn ReadWrite>>>,
    pub video: Option<super::capture::ScreenSession>,
    pub hid: Option<UniversalHidServiceClient<Box<dyn ReadWrite>>>,
    pub surface: Option<u64>,
    _control: Channel,
}

fn allowed(port: u16) -> bool {
    port >= 49152 && port != 62078
}

async fn dial(port: u16) -> Result<TcpStream> {
    // Never dial a LAN address supplied by a Bonjour record.
    if !allowed(port) {
        return Err(Fault::Invalid);
    }
    let socket = tokio::net::TcpSocket::new_v4().map_err(|_| Fault::Tunnel)?;
    socket
        .bind((Ipv4Addr::new(10, 7, 0, 2), 0).into())
        .map_err(|_| Fault::Tunnel)?;
    socket
        .connect((LOCAL, port).into())
        .await
        .map_err(|_| Fault::Tunnel)
}

pub async fn verify(bytes: &[u8], port: u16) -> Result<Verified> {
    let mut record = RpPairingFile::from_bytes(bytes).map_err(|_| Fault::Record)?;
    if record.peer_public_key.is_none()
        || record.peer_identifier.as_deref().is_none_or(str::is_empty)
    {
        return Err(Fault::Record);
    }
    let mut control = RemotePairingClient::new(RpPairingSocket::new(dial(port).await?), "Near");
    control
        .attempt_pair_verify()
        .await
        .map_err(|_| Fault::Verify)?;
    control
        .validate_pairing(&mut record)
        .await
        .map_err(|_| Fault::Verify)?;
    let next = control
        .create_tcp_listener()
        .await
        .map_err(|_| Fault::Tunnel)?;
    if !allowed(next) || next == port {
        return Err(Fault::Tunnel);
    }
    Ok(Verified {
        control,
        port: next,
    })
}

impl Verified {
    async fn tunnel(self) -> Result<Link> {
        let socket = dial(self.port).await?;
        let tunnel = connect_tls_psk_tunnel_native(socket, self.control.encryption_key())
            .await
            .map_err(|_| Fault::Tunnel)?;
        let info = tunnel.info.clone();
        if info.server_rsd_port == 0 || !(1280..=65535).contains(&(info.mtu as usize)) {
            return Err(Fault::Tunnel);
        }
        let client = info.client_address.parse().map_err(|_| Fault::Tunnel)?;
        let server = info.server_address.parse().map_err(|_| Fault::Tunnel)?;
        let mut adapter = Adapter::new(Box::new(tunnel.into_inner()), client, server);
        adapter.set_mss(info.mtu as usize - 60);
        let mut handle = adapter.to_async_handle();
        let stream = handle
            .connect(info.server_rsd_port)
            .await
            .map_err(|_| Fault::Rsd)?;
        let services = RsdHandshake::new(stream).await.map_err(|_| Fault::Rsd)?;
        Ok(Link {
            handle,
            services,
            hid: None,
            surface: None,
            display: None,
            info: None,
            capture_service: None,
            video: None,
            _control: self.control,
        })
    }

    pub async fn open(self) -> Result<Link> {
        let mut link = self.tunnel().await?;
        if !link.has_screen_services() {
            return Err(if link.needs_image() { Fault::Image } else { Fault::Missing });
        }
        // Connect, but do not request a screenshot until the owner asks for one.
        link.capture_service = Some(ScreenCaptureServiceClient::connect_rsd(
            &mut link.handle, &mut link.services,
        ).await.map_err(|_| Fault::CaptureService)?);
        Ok(link)
    }

    // Separate, explicitly confirmed operation. The RSD catalogue is fixed per tunnel.
    pub async fn mount(self, directory: &[u8]) -> Result<Vec<u8>> {
        let path = std::str::from_utf8(directory).map_err(|_| Fault::Invalid)?;
        if !std::path::Path::new(path).is_absolute() || !path.ends_with("/NearCryptex-27C47") {
            return Err(Fault::Invalid);
        }
        let mut link = self.tunnel().await?;
        if link.has_screen_services() && link.has_touch_services() { return Ok(vec![0]); }
        if !link.needs_image() { return Err(Fault::Missing); }
        let assets = Cryptex1Assets::load(path).await.map_err(|_| Fault::Assets)?;
        install_ddi(&mut link.handle, &mut link.services, &assets).await.map_err(|_| Fault::Mount)?;
        Ok(vec![1])
    }
}

struct Info(CoreDeviceServiceClient<Box<dyn ReadWrite>>);
impl RsdService for Info {
    fn rsd_service_name() -> Cow<'static, str> {
        "com.apple.coredevice.deviceinfo".into()
    }
    async fn from_stream(stream: Box<dyn ReadWrite>) -> std::result::Result<Self, IdeviceError> {
        CoreDeviceServiceClient::new(stream).await.map(Self)
    }
}

#[derive(Debug, PartialEq, Eq, serde::Serialize)]
pub struct Display {
    pub id: String,
    pub width: u32,
    pub height: u32,
    pub turn: u8,
}

impl Display {
    fn read(value: &plist::Value) -> Option<Self> {
        let mut active = value
            .as_dictionary()?
            .get("displays")?
            .as_array()?
            .iter()
            .filter_map(plist::Value::as_dictionary)
            .filter(|d| {
                let flag = |k: &str| d.get(k).and_then(plist::Value::as_boolean);
                flag("active") == Some(true)
                    && flag("external") != Some(true)
                    && d.get("type")
                        .is_none_or(|kind| kind.as_string() == Some("integrated"))
            });
        let d = active.next()?;
        if active.next().is_some() {
            return None;
        }
        let id = d.get("uniqueId")?.as_string()?.to_owned();
        if id.is_empty() {
            return None;
        }
        let [w, h] = d.get("nativeSize")?.as_array()?.as_slice() else {
            return None;
        };
        let side = |n: &plist::Value| {
            let v = n
                .as_real()
                .or_else(|| n.as_unsigned_integer().map(|v| v as f64))?;
            ((1.0..=16384.0).contains(&v) && v.fract() == 0.0).then_some(v as u32)
        };
        let rot = |key: &str| match d.get(key)?.as_string()? {
            "rot0" => Some(0u8),
            "rot90" => Some(1),
            "rot180" => Some(2),
            "rot270" => Some(3),
            _ => None,
        };
        let turn = (rot("nativeOrientation")? + rot("currentOrientation")?) % 4;
        Some(Display {
            id,
            width: side(w)?,
            height: side(h)?,
            turn,
        })
    }
}

impl Link {
    fn has_screen_services(&self) -> bool {
        let names = [
            Info::rsd_service_name(),
            ScreenCaptureServiceClient::<Box<dyn ReadWrite>>::rsd_service_name(),
        ];
        names.iter().all(|name| self.services.services.contains_key(name.as_ref()))
    }

    pub fn has_touch_services(&self) -> bool {
        let names = [
            idevice::core_device::DisplayServiceClient::<Box<dyn ReadWrite>>::rsd_service_name(),
            UniversalHidServiceClient::<Box<dyn ReadWrite>>::rsd_service_name(),
        ];
        names.iter().all(|name| self.services.services.contains_key(name.as_ref()))
    }

    pub fn needs_image(&self) -> bool {
        let services = &self.services.services;
        services.contains_key("com.apple.security.cryptexd.remote")
            && !(services.contains_key("com.apple.instruments.dtservicehub")
                && services.contains_key("com.apple.dt.testmanagerd.remote"))
    }

    pub async fn screen(&mut self) -> Result<Vec<u8>> {
        if self.info.is_none() {
            self.info = Some(Info::connect_rsd(&mut self.handle, &mut self.services)
                .await.map_err(|_| Fault::Missing)?);
        }
        let service = self.info.as_mut().ok_or(Fault::Missing)?;
        let info = service
            .0
            .invoke("com.apple.coredevice.feature.getdisplayinfo", None)
            .await
            .map_err(|_| Fault::Display)?;
        let current = Display::read(&info).ok_or(Fault::Display)?;
        if self
            .display
            .as_ref()
            .is_some_and(|old| old.id != current.id)
        {
            self.surface = None;
        }
        let data = serde_json::to_vec(&current).map_err(|_| Fault::Display)?;
        self.display = Some(current);
        Ok(data)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn screen(id: &str) -> plist::Value {
        let mut d = plist::Dictionary::new();
        d.insert("active".into(), true.into());
        d.insert("external".into(), false.into());
        d.insert("uniqueId".into(), id.into());
        d.insert(
            "nativeSize".into(),
            plist::Value::Array(vec![1170u32.into(), 2532u32.into()]),
        );
        d.insert("nativeOrientation".into(), "rot0".into());
        d.insert("currentOrientation".into(), "rot270".into());
        d.into()
    }
    fn parse(screens: Vec<plist::Value>) -> Option<Display> {
        let mut response = plist::Dictionary::new();
        response.insert("displays".into(), plist::Value::Array(screens));
        Display::read(&response.into())
    }
    #[test]
    fn one_active_panel_with_known_orientation() {
        assert_eq!(
            parse(vec![screen("phone")]),
            Some(Display {
                id: "phone".into(),
                width: 1170,
                height: 2532,
                turn: 3
            })
        );
        assert_eq!(parse(vec![screen("phone"), screen("other")]), None);
        assert_eq!(parse(vec![screen("")]), None);
        let mut external = screen("monitor");
        external
            .as_dictionary_mut()
            .unwrap()
            .insert("external".into(), true.into());
        assert_eq!(parse(vec![external]), None);
        let mut unknown = screen("phone");
        unknown
            .as_dictionary_mut()
            .unwrap()
            .remove("currentOrientation");
        assert_eq!(parse(vec![unknown]), None);
    }
    #[test]
    fn reject_non_dynamic_and_reserved_ports() {
        assert!(!allowed(0) && !allowed(49151) && !allowed(62078));
        assert!(allowed(49152) && allowed(55001) && allowed(65535));
    }
}
