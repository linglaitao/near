use super::{Fault, Result};
use idevice::remote_pairing::{PairableHost, PairableHostInfo, RpPairingFile, RpPairingSocket};
use std::{
    net::{IpAddr, Ipv4Addr},
    sync::atomic::{AtomicBool, AtomicU32, Ordering},
    time::Duration,
};
use tokio::net::TcpListener;

pub struct Offer {
    listener: TcpListener,
    file: RpPairingFile,
    host: PairableHostInfo,
}

pub async fn prepare(ip: &[u8]) -> Result<(Offer, Vec<u8>)> {
    if ip != Ipv4Addr::LOCALHOST.octets() {
        return Err(Fault::Invalid);
    }
    listen(Ipv4Addr::LOCALHOST).await
}

pub async fn prepare_bonjour() -> Result<(Offer, Vec<u8>)> {
    // DNS-SD resolves the phone's interface, not necessarily loopback. Only
    // this explicit operation opens an ephemeral multi-interface listener.
    listen(Ipv4Addr::UNSPECIFIED).await
}

async fn listen(address: Ipv4Addr) -> Result<(Offer, Vec<u8>)> {
    let listener = TcpListener::bind((address, 0))
        .await
        .map_err(|_| Fault::Pair)?;
    let port = listener.local_addr().map_err(|_| Fault::Pair)?.port();
    // Keep sendingHost consistent with RemotePairingClient on reconnect.
    let file = RpPairingFile::generate("Near");
    let mut host = PairableHostInfo::generate("Near", "Mac17,7");
    host.allows_pinless_pairing = false;
    let records: std::collections::BTreeMap<_, _> = host
        .mdns_txt_records(file.identifier())
        .into_iter()
        .collect();
    let ad = serde_json::to_vec(
        &serde_json::json!({"port":port,"name":file.identifier(),"txt":records}),
    )
    .map_err(|_| Fault::Pair)?;
    Ok((
        Offer {
            listener,
            file,
            host,
        },
        ad,
    ))
}

fn same_device(peer: IpAddr, local: IpAddr) -> bool {
    peer == local && !local.is_unspecified() && !local.is_multicast()
}

impl Offer {
    pub async fn accept(mut self, connected: &AtomicBool, code: &AtomicU32) -> Result<Vec<u8>> {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(12);
        let socket = loop {
            let (socket, peer) = tokio::time::timeout_at(deadline, self.listener.accept())
                .await
                .map_err(|_| Fault::NoPairPeer)?
                .map_err(|_| Fault::Pair)?;
            // Reject LAN peers before any pairing bytes, UI events or PIN.
            if socket
                .local_addr()
                .is_ok_and(|local| same_device(peer.ip(), local.ip()))
            {
                break socket;
            }
        };
        drop(self.listener);
        connected.store(true, Ordering::Release);
        let mut responder = PairableHost::new(RpPairingSocket::new_device(socket), self.host);
        responder
            .accept(&mut self.file, |pin| async move {
                if let Ok(value) = pin.parse::<u32>() {
                    code.store(value + 1, Ordering::Release);
                }
            })
            .await
            .map_err(|_| Fault::Pair)?;
        if self.file.peer_public_key.is_none()
            || self
                .file
                .peer_identifier
                .as_deref()
                .is_none_or(str::is_empty)
        {
            return Err(Fault::Record);
        }
        let bytes = self.file.to_bytes();
        if !(1..=65536).contains(&bytes.len()) {
            return Err(Fault::Record);
        }
        Ok(bytes)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn bonjour_offer_uses_interface_addresses_but_only_pairs_with_self() {
        let (offer, data) = prepare_bonjour().await.unwrap();
        let address = offer.listener.local_addr().unwrap();
        assert!(address.ip().is_unspecified());
        assert!(!offer.host.allows_pinless_pairing);
        let ad: serde_json::Value = serde_json::from_slice(&data).unwrap();
        assert_eq!(ad["port"], address.port());
        assert_eq!(ad["txt"]["identifier"], ad["name"]);
        assert_eq!(ad["txt"]["model"], "Mac17,7");
        assert_eq!(ad["txt"]["name"], "Near");
        let local = IpAddr::from([192, 168, 1, 5]);
        assert!(same_device(local, local));
        assert!(!same_device(IpAddr::from([192, 168, 1, 6]), local));
        assert!(!same_device(address.ip(), address.ip()));
    }

    #[tokio::test]
    async fn self_connection_without_approval_never_yields_a_record() {
        let (offer, _) = prepare_bonjour().await.unwrap();
        let port = offer.listener.local_addr().unwrap().port();
        let connected = AtomicBool::new(false);
        let code = AtomicU32::new(0);
        let client = tokio::net::TcpStream::connect((Ipv4Addr::LOCALHOST, port))
            .await
            .unwrap();
        drop(client);
        let result = tokio::time::timeout(Duration::from_secs(2), offer.accept(&connected, &code))
            .await
            .unwrap();
        assert!(connected.load(Ordering::Acquire));
        assert!(result.is_err());
        assert_eq!(code.load(Ordering::Acquire), 0);
    }

    #[tokio::test]
    async fn pairing_is_local_only() {
        for ip in [[0, 0, 0, 0], [10, 7, 0, 2], [192, 168, 1, 2], [127, 0, 0, 2]] {
            assert!(matches!(prepare(&ip).await, Err(Fault::Invalid)));
        }
        let (offer, _) = prepare(&Ipv4Addr::LOCALHOST.octets()).await.unwrap();
        let address = offer.listener.local_addr().unwrap();
        assert_eq!(address.ip(), IpAddr::V4(Ipv4Addr::LOCALHOST));
        assert_ne!(address.port(), 0);
    }
}
