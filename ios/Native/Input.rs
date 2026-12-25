use super::{reach::Link, Device, Fault, Result};
use idevice::{
    core_device::{build_multitouch_report, TouchscreenContact, UniversalHidServiceClient},
    RsdService,
};
use tokio::time::{sleep, timeout, Duration};

fn panel(x: f64, y: f64, turn: u8) -> Result<(u16, u16)> {
    if !(0.0..1.0).contains(&x) || !(0.0..1.0).contains(&y) {
        return Err(Fault::Invalid);
    }
    let (a, b) = match turn {
        0 => (x, y),
        1 => (y, 1. - x),
        2 => (1. - x, 1. - y),
        3 => (1. - y, x),
        _ => return Err(Fault::Display),
    };
    let axis = |v: f64| (v * 65535.).round() as u16;
    Ok((axis(a), axis(b)))
}

impl Link {
    pub async fn warm(&mut self) -> Result<()> {
        let display = self.display.as_ref().ok_or(Fault::Display)?;
        let mut hid = UniversalHidServiceClient::connect_rsd(&mut self.handle, &mut self.services)
            .await
            .map_err(|_| Fault::Hid)?;
        let devices = hid
            .list_connected_services()
            .await
            .map_err(|_| Fault::Hid)?;
        let label = format!("touchscreen({})", display.id);
        let mut matches = devices.iter().filter(|s| {
            s.primary_usage_page == Some(13)
                && s.primary_usage == Some(4)
                && s.product.as_deref().is_some_and(|s| s.ends_with(&label))
        });
        let surface = matches.next().ok_or(Fault::Hid)?.service_id;
        if matches.next().is_some() {
            return Err(Fault::Hid);
        }
        self.surface = Some(surface);
        self.hid = Some(hid);
        Ok(())
    }

    pub async fn tap(&mut self, x: f64, y: f64, device: &Device) -> Result<Vec<u8>> {
        let display = self.display.as_ref().ok_or(Fault::Display)?;
        let (x, y) = panel(x, y, display.turn)?;
        let surface = self.surface.ok_or(Fault::Display)?;
        let hid = self.hid.as_mut().ok_or(Fault::Hid)?;
        let report = |touching| {
            build_multitouch_report(
                &[TouchscreenContact {
                    identity: 2,
                    touching,
                    x,
                    y,
                }],
                None,
            )
            .map_err(|_| Fault::Hid)
        };
        let down = report(true)?;
        let up = report(false)?;
        if device.cancelled() {
            return Err(Fault::Stopped);
        }
        let limit = Duration::from_millis(600);
        let pressed = timeout(limit, hid.send_report(surface, down)).await;
        if matches!(pressed, Ok(Ok(_))) {
            sleep(Duration::from_millis(45)).await;
        }
        // Down might already have arrived, even on timeout. Only one release, never another down.
        let released = timeout(limit, hid.send_report(surface, up)).await;
        if !matches!((pressed, released), (Ok(Ok(_)), Ok(Ok(_)))) {
            return Err(Fault::Hid);
        }
        Ok(Vec::new())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn panel_rotation_and_limits() {
        assert_eq!(panel(0., 0., 0), Ok((0, 0)));
        assert_eq!(panel(0., 0., 1), Ok((0, 65535)));
        assert_eq!(panel(0., 0., 2), Ok((65535, 65535)));
        assert_eq!(panel(0., 0., 3), Ok((65535, 0)));
        assert_eq!(panel(0.25, 0.5, 1), Ok((32768, 49151)));
        for outside in [-0.1, 1., f64::NAN, f64::INFINITY] {
            assert!(panel(outside, 0., 0).is_err());
            assert!(panel(0., outside, 1).is_err());
        }
    }
}
