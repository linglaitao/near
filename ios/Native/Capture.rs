use super::{reach::Link, Fault, Result};
use idevice::{
    core_device::{
        build_screen_video_offer, build_start_video_parameters, CallInfoBlob, DisplayServiceClient,
        ImageFormat, ScreenCaptureServiceClient,
    },
    ReadWrite, RsdService,
};
use tokio::{task::JoinHandle, time::{timeout, Duration}};
use uuid::Uuid;

/// Only the explicitly paired local display session owns this video channel.
/// Keep draining its unbounded socket queue. Never retain, decode or forward frames.
pub struct ScreenSession {
    _client: DisplayServiceClient<Box<dyn ReadWrite>>,
    drain: JoinHandle<()>,
}

impl Drop for ScreenSession {
    fn drop(&mut self) {
        self.drain.abort();
    }
}

impl ScreenSession {
    pub fn connected(&self) -> bool {
        !self.drain.is_finished()
    }
}

impl Link {
    pub async fn start_display(&mut self, version: &[u8]) -> Result<()> {
        let os = std::str::from_utf8(version).map_err(|_| Fault::Invalid)?;
        if self.display.is_none() || os.is_empty() || os.len() > 40 {
            return Err(Fault::Invalid);
        }
        let mut client = DisplayServiceClient::connect_rsd(&mut self.handle, &mut self.services)
            .await.map_err(|_| Fault::Video)?;
        let socket = self.handle.bind_udp(0).await.map_err(|_| Fault::Video)?;
        let info = CallInfoBlob {
            call_id: 0,
            client_version: 1,
            device_type: "iPhone".into(),
            framework_version: env!("CARGO_PKG_VERSION").into(),
            os_version: os.into(),
            device_name: Some("Near".into()),
            audio_device_uid: None,
        };
        let session = Uuid::new_v4();
        let offer = build_screen_video_offer(
            &Uuid::new_v4().to_string().to_uppercase(), &info, session.as_u128() as u32,
        ).map_err(|_| Fault::Video)?;
        // One validated integrated screen. Request video only on the paired virtual link.
        let params = build_start_video_parameters(
            &self.handle.host_ip().to_string(), socket.local_port(),
            &self.handle.peer_ip().to_string(), 50001, offer, 140, 1, session,
        );
        client.start_video_output(params).await.map_err(|_| Fault::Video)?;
        timeout(Duration::from_secs(3), socket.recv()).await
            .map_err(|_| Fault::Video)?.map_err(|_| Fault::Video)?;
        let drain = tokio::spawn(async move {
            while socket.recv().await.is_ok() {}
        });
        self.video = Some(ScreenSession { _client: client, drain });
        Ok(())
    }

    pub async fn capture(&mut self) -> Result<Vec<u8>> {
        let display = self.display.as_ref().ok_or(Fault::Display)?;
        if self.capture_service.is_none() {
            self.capture_service = Some(ScreenCaptureServiceClient::connect_rsd(&mut self.handle, &mut self.services)
                .await
                .map_err(|_| Fault::Missing)?);
        }
        let service = self.capture_service.as_mut().ok_or(Fault::Missing)?;
        let png = service
            .take_screenshot(Some(&display.id), ImageFormat::Png)
            .await
            .map_err(|_| Fault::Capture)?;
        if png.len() > 32 * 1024 * 1024 || !png.starts_with(b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR") {
            return Err(Fault::Capture);
        }
        Ok(png)
    }
}
