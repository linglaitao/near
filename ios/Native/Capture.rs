use super::{reach::Link, Fault, Result};
use idevice::{
    core_device::{ImageFormat, ScreenCaptureServiceClient},
    RsdService,
};

impl Link {
    pub async fn capture(&mut self) -> Result<Vec<u8>> {
        let display = self.display.as_ref().ok_or(Fault::Display)?;
        let mut service =
            ScreenCaptureServiceClient::connect_rsd(&mut self.handle, &mut self.services)
                .await
                .map_err(|_| Fault::Missing)?;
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
