//! Screen capture. Frames flow only when the screen changes; [`Pump`] then
//! repeats the last frame a few times so the encoder can sharpen it, and goes
//! quiet. An unchanged screen costs almost nothing.

#[cfg(not(any(target_os = "macos", target_os = "android")))]
#[cfg_attr(feature = "test-screen", allow(dead_code))]
mod generic;
#[cfg(target_os = "macos")]
#[cfg_attr(feature = "test-screen", allow(dead_code))]
mod mac;
#[cfg(all(feature = "test-screen", not(target_os = "android")))]
mod pattern;

#[cfg(target_os = "android")]
use crate::phone::screen as platform;
#[cfg(all(not(any(target_os = "macos", target_os = "android")), not(feature = "test-screen")))]
use generic as platform;
#[cfg(all(target_os = "macos", not(feature = "test-screen")))]
use mac as platform;
#[cfg(all(feature = "test-screen", not(target_os = "android")))]
use pattern as platform;

use anyhow::Result;
use libwebrtc::{
    prelude::{VideoBuffer, VideoFrame, VideoRotation},
    video_source::native::NativeVideoSource,
};
use parking_lot::Mutex;
use serde::Serialize;
use std::{
    sync::{
        Arc,
        atomic::{AtomicU32, Ordering},
    },
    time::Duration,
};
use tokio::sync::Notify;

/// A display, positioned in the coordinates the input system uses.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Display {
    pub id: u32,
    pub name: String,
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
    pub primary: bool,
}

/// The largest picture the viewer can make use of, and how often.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Limits {
    pub max_edge: u32,
    pub fps: u32,
}

impl Limits {
    /// Fits a size inside the limit, keeping its shape. Encoders need even sizes.
    pub fn fit(&self, width: u32, height: u32) -> (u32, u32) {
        let edge = width.max(height).max(1);
        let scale = (self.max_edge as f64 / edge as f64).min(1.0);
        let even = |v: u32| ((v as f64 * scale) as u32 & !1).max(2);
        (even(width), even(height))
    }
}

pub type Buffer = Box<dyn VideoBuffer>;

pub use platform::{Capture, displays};

#[cfg(target_os = "macos")]
pub use mac::open_privacy;

/// Whether this process may record the screen.
pub fn allowed() -> bool {
    platform::allowed()
}

/// Shows the system's own permission prompt, where there is one.
pub fn ask() {
    platform::ask()
}

pub struct Pump {
    source: NativeVideoSource,
    latest: Mutex<Option<VideoFrame<Buffer>>>,
    changed: Notify,
    drawn: AtomicU32,
    accepted: AtomicU32,
}

const SETTLE_EVERY: Duration = Duration::from_millis(120);
const SETTLE_FRAMES: u32 = 8;
const HEARTBEAT: Duration = Duration::from_secs(1);

impl Pump {
    pub fn new(source: NativeVideoSource) -> Arc<Self> {
        Arc::new(Self { source, latest: Mutex::new(None), changed: Notify::new(), drawn: AtomicU32::new(0), accepted: AtomicU32::new(0) })
    }

    /// Called on the capture thread, so a new frame reaches the encoder at once.
    pub fn push(&self, buffer: Buffer) {
        let frame = VideoFrame { rotation: VideoRotation::VideoRotation0, timestamp_us: 0, frame_metadata: None, buffer };
        self.drawn.fetch_add(1, Ordering::Relaxed);
        if self.source.capture_frame(&frame) {
            self.accepted.fetch_add(1, Ordering::Relaxed);
        }
        *self.latest.lock() = Some(frame);
        self.changed.notify_one();
    }

    /// New pictures from the screen, and how many WebRTC took on.
    pub fn drawn(&self) -> u32 {
        self.drawn.load(Ordering::Relaxed)
    }
    pub fn accepted(&self) -> u32 {
        self.accepted.load(Ordering::Relaxed)
    }

    pub async fn run(self: Arc<Self>) {
        let mut repeats = 0;
        loop {
            let wait = if repeats < SETTLE_FRAMES { SETTLE_EVERY } else { HEARTBEAT };
            match tokio::time::timeout(wait, self.changed.notified()).await {
                Ok(()) => repeats = 0,
                Err(_) => {
                    repeats = repeats.saturating_add(1);
                    if let Some(frame) = self.latest.lock().as_ref() {
                        self.source.capture_frame(frame);
                    }
                }
            }
        }
    }
}

/// Starts capturing into `pump`.
pub fn start(display: u32, limits: Limits, pump: Arc<Pump>) -> Result<Capture> {
    Capture::start(display, limits, pump)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frames_fit_the_viewer_and_stay_even() {
        let l = Limits { max_edge: 1280, fps: 60 };
        assert_eq!(l.fit(3840, 2160), (1280, 720));
        assert_eq!(l.fit(1080, 2400), (576, 1280));
        assert_eq!(l.fit(801, 601), (800, 600));
        assert_eq!(l.fit(1, 1), (2, 2));
    }
}
