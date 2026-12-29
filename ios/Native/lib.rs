//! One owner per operation or connection. Swift retains the handle through the last call.
#[path = "Accessibility.rs"]
mod accessibility;
#[path = "Capture.rs"]
mod capture;
#[path = "Input.rs"]
mod input;
#[path = "Pair.rs"]
mod pair;
#[path = "Reach.rs"]
mod reach;

use std::{
    panic::{catch_unwind, AssertUnwindSafe},
    ptr,
    sync::{
        atomic::{AtomicBool, AtomicU32, Ordering},
        Mutex,
    },
    time::Duration,
};
use tokio::runtime::Runtime;
use zeroize::Zeroize;

#[repr(i32)]
#[derive(Debug, PartialEq)]
enum Fault {
    Invalid = 1,
    Pair,
    Record,
    Verify,
    Tunnel,
    Rsd,
    Missing,
    Image,
    Display,
    Hid,
    Capture,
    Timeout,
    Stopped,
    Busy,
    Video,
    NoPairPeer,
    Handshake,
    Confirmation,
    CaptureService,
    Assets,
    Mount,
}
type Result<T> = std::result::Result<T, Fault>;
enum State {
    Idle,
    Pair(pair::Offer),
    Verified(reach::Verified),
    Ready(reach::Link),
}
pub struct Device {
    state: Mutex<State>,
    stop: AtomicBool,
    code: AtomicU32,
    pair_connected: AtomicBool,
    runtime: Runtime,
}

#[repr(C)]
pub struct Reply {
    status: i32,
    bytes: *mut u8,
    count: usize,
}

#[no_mangle]
pub extern "C" fn near_device_new() -> *mut Device {
    let Ok(runtime) = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(1)
        .thread_stack_size(4 * 1024 * 1024)
        .enable_all()
        .build()
    else {
        return ptr::null_mut();
    };
    Box::into_raw(Box::new(Device {
        state: Mutex::new(State::Idle),
        runtime,
        stop: AtomicBool::new(false),
        code: AtomicU32::new(0),
        pair_connected: AtomicBool::new(false),
    }))
}

impl Device {
    fn cancelled(&self) -> bool {
        self.stop.load(Ordering::Acquire)
    }
    async fn until_cancelled(&self) {
        while !self.cancelled() {
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }

    async fn run(
        &self,
        state: &mut State,
        op: u8,
        port: u16,
        data: &[u8],
        x: f64,
        y: f64,
    ) -> Result<Vec<u8>> {
        match (op, state) {
            (1 | 11, slot @ State::Idle) => {
                let (offer, ad) = match op {
                    1 => pair::prepare(data).await?,
                    11 if data.is_empty() => pair::prepare_bonjour().await?,
                    _ => return Err(Fault::Invalid),
                };
                *slot = State::Pair(offer);
                Ok(ad)
            }
            (2, slot @ State::Pair(_)) => {
                let State::Pair(offer) = std::mem::replace(slot, State::Idle) else {
                    return Err(Fault::Pair);
                };
                self.pair_connected.store(false, Ordering::Release);
                offer.accept(&self.pair_connected, &self.code).await
            }
            (3, slot @ State::Idle) => {
                let verified = reach::verify(data, port).await?;
                let next = verified.port.to_be_bytes().to_vec();
                *slot = State::Verified(verified);
                Ok(next)
            }
            (4 | 12, slot @ State::Verified(_)) => {
                let State::Verified(next) = std::mem::replace(slot, State::Idle) else {
                    return Err(Fault::Verify);
                };
                if op == 12 {
                    return next.mount(data).await;
                }
                let mut link = next.open().await?;
                let display = link.screen().await?;
                *slot = State::Ready(link);
                Ok(display)
            }
            // The screenshot and local text paths do not require a video service.
            (10, State::Ready(link)) if link.video.is_none() => {
                if !link.has_touch_services() && link.needs_image() {
                    return Ok(vec![Fault::Image as u8]);
                }
                let result = tokio::time::timeout(Duration::from_secs(6), async {
                    link.start_display(data).await?;
                    link.warm().await
                }).await.unwrap_or(Err(Fault::Timeout));
                if let Err(fault) = result {
                    link.video = None;
                    return Ok(vec![fault as u8]);
                }
                Ok(vec![0])
            }
            (13, State::Ready(link)) => Ok(vec![link.accessibility_orientation().await.unwrap_or(0)]),
            (5, State::Ready(link)) => link.screen().await,
            (6, State::Ready(link)) => link.capture().await,
            (7..=9, State::Ready(link)) => {
                let gesture = input::Gesture::parse(op, port, data, x, y)?;
                link.touch(x, y, gesture, self).await
            }
            _ => Err(Fault::Invalid),
        }
    }

    fn request(&self, op: u8, port: u16, data: &[u8], x: f64, y: f64) -> Result<Vec<u8>> {
        let mut state = self.state.try_lock().map_err(|_| Fault::Busy)?;
        if self.cancelled() {
            return Err(Fault::Stopped);
        }
        let result = self.runtime.block_on(async {
            let work = self.run(&mut state, op, port, data, x, y);
            // Once a down report may have left, only its own bounded release path may stop it.
            if (7..=9).contains(&op) {
                return work.await;
            }
            let limit = match op {
                2 => 60, // Includes connection, PIN entry and user confirmation.
                3 | 4 => 12,
                10 => 7,
                12 => 120,
                6 => 6,
                _ => 3,
            };
            tokio::select! {
                _ = self.until_cancelled() => Err(Fault::Stopped),
                response = tokio::time::timeout(Duration::from_secs(limit), work) =>
                    response.unwrap_or(Err(Fault::Timeout)),
            }
        });
        self.code.store(0, Ordering::Release);
        if result.is_err() {
            *state = State::Idle;
            self.stop.store(true, Ordering::Release);
        }
        result
    }
}

/// # Safety
/// The caller owns a live device. The input remains readable until return.
#[no_mangle]
pub unsafe extern "C" fn near_device_request(
    device: *const Device,
    op: u8,
    port: u16,
    bytes: *const u8,
    count: usize,
    x: f64,
    y: f64,
) -> Reply {
    let value = catch_unwind(AssertUnwindSafe(|| {
        let dev = device.as_ref().ok_or(Fault::Invalid)?;
        if count > 65536 || (count != 0 && bytes.is_null()) {
            return Err(Fault::Invalid);
        }
        let data = if count == 0 {
            &[]
        } else {
            std::slice::from_raw_parts(bytes, count)
        };
        dev.request(op, port, data, x, y)
    }))
    .unwrap_or(Err(Fault::Invalid));
    match value {
        Ok(v) => Reply {
            status: 0,
            count: v.len(),
            bytes: Box::into_raw(v.into_boxed_slice()).cast(),
        },
        Err(e) => Reply {
            status: e as i32,
            count: 0,
            bytes: ptr::null_mut(),
        },
    }
}

/// # Safety
/// Consume exactly once, with the unchanged pointer and length returned by request.
#[no_mangle]
pub unsafe extern "C" fn near_reply_free(reply: Reply) {
    if !reply.bytes.is_null() {
        let mut buf = Box::from_raw(ptr::slice_from_raw_parts_mut(reply.bytes, reply.count));
        buf.as_mut().zeroize();
    }
}

/// # Safety
/// The handle is live. Zero means no challenge, otherwise the value is PIN + 1.
#[no_mangle]
pub unsafe extern "C" fn near_pair_code(device: &Device) -> u32 {
    device.code.load(Ordering::Acquire)
}

/// # Safety
/// Live device, including during the blocking pair request. Contains no PIN.
#[no_mangle]
pub unsafe extern "C" fn near_pair_connected(device: &Device) -> u8 {
    u8::from(device.pair_connected.load(Ordering::Acquire))
}

/// # Safety
/// The handle is live. May run concurrently with request.
#[no_mangle]
pub unsafe extern "C" fn near_device_stop(device: &Device) {
    device.stop.store(true, Ordering::Release)
}

/// # Safety
/// All operations, including stop, have returned. Free on the worker queue.
#[no_mangle]
pub unsafe extern "C" fn near_device_free(device: *mut Device) {
    if !device.is_null() {
        drop(Box::from_raw(device))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn no_input_or_capture_before_verified_link() {
        for op in [2, 4, 5, 6, 7, 8, 9, 10] {
            let dev = near_device_new();
            assert!(!dev.is_null());
            unsafe {
                let response = near_device_request(dev, op, 0, ptr::null(), 0, 0.5, 0.5);
                assert_eq!(response.status, Fault::Invalid as i32);
                assert!(response.bytes.is_null());
                near_reply_free(response);
                near_device_free(dev);
            }
        }
    }
    #[test]
    fn image_and_ax_require_authenticated_session() {
        for op in [12, 13] {
            let dev = near_device_new();
            assert!(!dev.is_null());
            unsafe {
                let reply = near_device_request(dev, op, 0, ptr::null(), 0, 0., 0.);
                assert_eq!(reply.status, Fault::Invalid as i32);
                assert!(reply.bytes.is_null());
                near_reply_free(reply);
                near_device_free(dev);
            }
        }
    }

    #[test]
    fn invalid_pair_record_fails_before_dial_and_closes_session() {
        let dev = near_device_new();
        assert!(!dev.is_null());
        unsafe {
            let record = b"invalid";
            let response =
                near_device_request(dev, 3, 55005, record.as_ptr(), record.len(), 0., 0.);
            assert_eq!(response.status, Fault::Record as i32);
            near_reply_free(response);
            assert_eq!(near_pair_code(&*dev), 0);
            let after = near_device_request(dev, 4, 0, ptr::null(), 0, 0., 0.);
            assert_eq!(after.status, Fault::Stopped as i32);
            near_reply_free(after);
            near_device_free(dev);
        }
    }
    #[test]
    fn do_not_advertise_on_wildcard() {
        let dev = near_device_new();
        assert!(!dev.is_null());
        unsafe {
            let ip = [0u8; 4];
            let response = near_device_request(dev, 1, 0, ip.as_ptr(), ip.len(), 0., 0.);
            assert_eq!(response.status, Fault::Invalid as i32);
            near_reply_free(response);
            near_device_stop(&*dev);
            near_device_free(dev);
        }
    }
}
