use super::{reach::Link, Device, Fault, Result};
use idevice::{
    core_device::{build_multitouch_report, TouchscreenContact, UniversalHidServiceClient},
    RsdService,
};
use tokio::time::{sleep_until, timeout, Duration, Instant};

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Gesture {
    end_x: f64,
    end_y: f64,
    duration_ms: u16,
}

impl Gesture {
    pub fn parse(op: u8, ms: u16, bytes: &[u8], x: f64, y: f64) -> Result<Self> {
        panel(x, y, 0)?;
        match op {
            7 | 9 if bytes.is_empty() && (op == 7 || (80..=2000).contains(&ms)) => {
                Ok(Self { end_x: x, end_y: y, duration_ms: if op == 7 { 45 } else { ms } })
            }
            8 => {
                let value: Self = serde_json::from_slice(bytes).map_err(|_| Fault::Invalid)?;
                panel(value.end_x, value.end_y, 0)?;
                if !(80..=2000).contains(&value.duration_ms) {
                    return Err(Fault::Invalid);
                }
                Ok(value)
            }
            _ => Err(Fault::Invalid),
        }
    }
}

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

    pub async fn touch(&mut self, x: f64, y: f64, path: Gesture, device: &Device) -> Result<Vec<u8>> {
        if !self.video.as_ref().is_some_and(|v| v.connected()) {
            return Err(Fault::Video);
        }
        let display = self.display.as_ref().ok_or(Fault::Display)?;
        let start = panel(x, y, display.turn)?;
        let end = panel(path.end_x, path.end_y, display.turn)?;
        let surface = self.surface.ok_or(Fault::Display)?;
        let hid = self.hid.as_mut().ok_or(Fault::Hid)?;
        let report = |touching, (x, y)| {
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
        let down = report(true, start)?;
        let mut up = report(false, start)?;
        if device.cancelled() {
            return Err(Fault::Stopped);
        }
        let limit = Duration::from_millis(600);
        let mut ok = matches!(timeout(limit, hid.send_report(surface, down)).await, Ok(Ok(_)));
        let began = Instant::now();
        let duration = Duration::from_millis(u64::from(path.duration_ms));
        // A gesture crosses the FFI boundary once. Slow acknowledgements skip obsolete samples.
        while ok && !device.cancelled() {
            sleep_until((Instant::now() + Duration::from_millis(16)).min(began + duration)).await;
            if device.cancelled() { break; }
            let t = (began.elapsed().as_secs_f64() / duration.as_secs_f64()).min(1.0);
            if start != end {
                let lerp = |a: u16, b: u16| (f64::from(a) + (f64::from(b) - f64::from(a)) * t).round() as u16;
                let p = (lerp(start.0, end.0), lerp(start.1, end.1));
                let (Ok(next), Ok(release)) = (report(true, p), report(false, p)) else {
                    ok = false;
                    break;
                };
                up = release;
                ok = matches!(timeout(limit, hid.send_report(surface, next)).await, Ok(Ok(_)));
            }
            if t >= 1.0 { break; }
        }
        // Down might already have arrived, even on timeout. Only one release, never another down.
        let released = timeout(limit, hid.send_report(surface, up)).await;
        if !ok || !matches!(released, Ok(Ok(_))) {
            return Err(Fault::Hid);
        }
        if device.cancelled() { return Err(Fault::Stopped); }
        Ok(Vec::new())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn validate_gestures_before_down() {
        let valid = br#"{"end_x":0.8,"end_y":0.9,"duration_ms":150}"#;
        assert!(Gesture::parse(8, 0, valid, 0., 0.).is_ok());
        assert!(Gesture::parse(8, 0, valid, f64::NAN, 0.).is_err());
        assert!(Gesture::parse(8, 0, br#"{"end_x":1,"end_y":0,"duration_ms":150}"#, 0., 0.).is_err());
        assert!(Gesture::parse(9, 2001, &[], 0., 0.).is_err());
        assert!(Gesture::parse(9, 2000, &[], 0., 0.).is_ok());
        assert_eq!(Gesture::parse(7, 0, &[], 0., 0.).unwrap().duration_ms, 45);
    }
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
