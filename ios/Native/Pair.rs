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
    address: IpAddr,
    file: RpPairingFile,
    host: PairableHostInfo,
}

pub async fn prepare(ip: &[u8]) -> Result<(Offer, Vec<u8>)> {
    let address = IpAddr::V4(Ipv4Addr::from(
        <[u8; 4]>::try_from(ip).map_err(|_| Fault::Invalid)?,
    ));
    // The DNS-SD offer targets localhost. Never listen on cellular, LAN or wildcard.
    if address != IpAddr::V4(Ipv4Addr::LOCALHOST) {
        return Err(Fault::Invalid);
    }
    let listener = TcpListener::bind((address, 0))
        .await
        .map_err(|_| Fault::Pair)?;
    let port = listener.local_addr().map_err(|_| Fault::Pair)?.port();
    let file = RpPairingFile::generate("Near");
    let mut host = PairableHostInfo::generate("Near", "iPhone");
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
            address,
            file,
            host,
        },
        ad,
    ))
}

impl Offer {
    pub async fn accept(mut self, connected: &AtomicBool, code: &AtomicU32) -> Result<Vec<u8>> {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
        let socket = loop {
            let (socket, peer) = tokio::time::timeout_at(deadline, self.listener.accept())
                .await
                .map_err(|_| Fault::NoPairPeer)?
                .map_err(|_| Fault::Pair)?;
            if peer.ip() == self.address
                && socket.local_addr().map(|a| a.ip()).ok() == Some(self.address)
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
