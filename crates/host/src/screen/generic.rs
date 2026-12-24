//! Windows (Graphics Capture / DXGI) and Linux (X11 / PipeWire portal), through
//! libwebrtc's own capturer. It has to be polled, so frames identical to the
//! last one are dropped before the costly colour conversion and encode.

use super::{Buffer, Display, Limits, Pump};
use anyhow::{Context, Result, bail};
use libwebrtc::{
    desktop_capturer::{CaptureError, DesktopCaptureSourceType, DesktopCapturer, DesktopCapturerOptions, DesktopFrame},
    native::yuv_helper,
    prelude::I420Buffer,
};
use parking_lot::Mutex;
use std::{
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};

fn wayland() -> bool {
    cfg!(target_os = "linux") && std::env::var_os("WAYLAND_DISPLAY").is_some()
}

pub fn allowed() -> bool {
    cfg!(windows) || std::env::var_os("DISPLAY").is_some() || wayland()
}

pub fn ask() {}

fn capturer() -> Option<DesktopCapturer> {
    // On Wayland the desktop's own portal picks the screen and asks for consent.
    #[cfg(target_os = "linux")]
    let kind = if wayland() { DesktopCaptureSourceType::Generic } else { DesktopCaptureSourceType::Screen };
    #[cfg(not(target_os = "linux"))]
    let kind = DesktopCaptureSourceType::Screen;
    let mut options = DesktopCapturerOptions::new(kind);
    options.set_include_cursor(true);
    DesktopCapturer::new(options)
}

pub fn displays() -> Vec<Display> {
    if !allowed() {
        return vec![];
    }
    let monitors = super::super::input::monitors();
    if !monitors.is_empty() {
        return monitors;
    }
    vec![Display { id: 0, name: "Screen".into(), x: 0, y: 0, width: 1920, height: 1080, primary: true }]
}

pub struct Capture {
    stop: Arc<AtomicBool>,
    limits: Arc<Mutex<Limits>>,
    thread: Option<thread::JoinHandle<()>>,
}

/// The share of the picture inside the smallest box holding every difference.
fn share_changed(before: &[u8], now: &[u8], stride: usize) -> f64 {
    if before.len() != now.len() || stride == 0 {
        return 1.0;
    }
    let (mut rows, mut left, mut right) = (None, stride, 0);
    for (y, (a, b)) in before.chunks(stride).zip(now.chunks(stride)).enumerate().filter(|(_, (a, b))| a != b) {
        rows = Some((rows.map_or(y, |(first, _)| first), y));
        left = left.min(a.iter().zip(b).position(|(a, b)| a != b).unwrap_or(0));
        right = right.max(a.iter().zip(b).rposition(|(a, b)| a != b).unwrap_or(0) + 1);
    }
    let Some((first, last)) = rows else { return 0.0 };
    ((last - first + 1) * (right - left)) as f64 / now.len() as f64
}

fn convert(frame: &DesktopFrame, limits: Limits) -> Buffer {
    let (w, h) = (frame.width(), frame.height());
    let mut full = I420Buffer::new(w as u32, h as u32);
    let (sy, su, sv) = full.strides();
    let (y, u, v) = full.data_mut();
    yuv_helper::argb_to_i420(frame.data(), frame.stride(), y, sy, u, su, v, sv, w, h);
    let (tw, th) = limits.fit(w as u32, h as u32);
    if (tw, th) == (w as u32, h as u32) { Box::new(full) } else { Box::new(full.scale(tw as i32, th as i32)) }
}

impl Capture {
    pub fn start(display: u32, limits: Limits, pump: Arc<Pump>) -> Result<Self> {
        let index = displays().iter().position(|d| d.id == display).context("That display is no longer connected")?;
        let stop = Arc::new(AtomicBool::new(false));
        let shared = Arc::new(Mutex::new(limits));
        let (ready_tx, ready) = mpsc::channel::<Result<(), String>>();
        let thread = {
            let (stop, shared, pump) = (stop.clone(), shared.clone(), pump.clone());
            thread::Builder::new().name("tandem-capture".into()).spawn(move || {
                let Some(mut capturer) = capturer() else {
                    let _ = ready_tx.send(Err("This computer has no screen Tandem can capture".into()));
                    return;
                };
                let sources = capturer.get_source_list();
                let source = sources.get(index).or(sources.first()).cloned();
                let mut previous: Vec<u8> = Vec::new();
                let mut previous_limits = limits;
                let frame_limits = shared.clone();
                let mut ready_tx = Some(ready_tx);
                let changed = Arc::new(AtomicBool::new(false));
                let saw_change = changed.clone();
                let failed = Arc::new(AtomicBool::new(false));
                let saw_failure = failed.clone();
                capturer.start_capture(source, move |result| match result {
                    Ok(frame) => {
                        // Until someone at a Wayland desktop picks a screen, the capturer hands over blanks.
                        if ready_tx.is_some() && wayland() && frame.data().as_chunks::<4>().0.iter().all(|p| p[..3] == [0, 0, 0]) {
                            return;
                        }
                        if let Some(tx) = ready_tx.take() {
                            let _ = tx.send(Ok(()));
                        }
                        let limits = *frame_limits.lock();
                        let data = frame.data();
                        if limits == previous_limits && previous == data {
                            return;
                        }
                        let changed = if limits == previous_limits { share_changed(&previous, data, frame.stride() as usize) } else { 1.0 };
                        previous.clear();
                        previous.extend_from_slice(data);
                        previous_limits = limits;
                        saw_change.store(true, Ordering::Relaxed);
                        pump.push(convert(&frame, limits), changed);
                    }
                    Err(CaptureError::Temporary) => {}
                    Err(CaptureError::Permanent) => {
                        if let Some(tx) = ready_tx.take() {
                            let _ = tx.send(Err("The system refused screen capture".into()));
                        }
                        saw_failure.store(true, Ordering::Relaxed);
                    }
                });
                // Poll at the full rate while things move, and ease off when still.
                let mut last_change = Instant::now();
                while !stop.load(Ordering::Relaxed) && !failed.load(Ordering::Relaxed) {
                    let started = Instant::now();
                    capturer.capture_frame();
                    if changed.swap(false, Ordering::Relaxed) {
                        last_change = Instant::now();
                    }
                    let fps = if last_change.elapsed() < Duration::from_secs(2) { shared.lock().fps.max(1) } else { 15 };
                    thread::sleep(Duration::from_secs_f64(1.0 / fps as f64).saturating_sub(started.elapsed()));
                }
            })?
        };
        let capture = Self { stop, limits: shared, thread: Some(thread) };
        // A Wayland portal prompt waits for a person, so allow time to answer it.
        let patience = Instant::now() + Duration::from_secs(if wayland() { 60 } else { 5 });
        loop {
            match ready.recv_timeout(Duration::from_millis(200)) {
                Ok(Ok(())) => return Ok(capture),
                Ok(Err(e)) => bail!(e),
                Err(mpsc::RecvTimeoutError::Timeout) if !pump.left() && Instant::now() < patience => {}
                Err(_) => bail!("The screen did not produce a picture in time"),
            }
        }
    }

    pub fn set_limits(&self, limits: Limits) {
        *self.limits.lock() = limits;
    }
}

impl Drop for Capture {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(t) = self.thread.take() {
            // The capturer may be inside a system call; never block a session on it.
            drop(t);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::share_changed;

    #[test]
    fn measures_the_box_around_what_changed() {
        let before = vec![0u8; 100 * 50];
        assert_eq!(share_changed(&before, &before, 100), 0.0);
        let mut now = before.clone();
        now[10 * 100 + 20] = 1;
        now[19 * 100 + 29] = 1;
        assert_eq!(share_changed(&before, &now, 100), 0.02);
        assert_eq!(share_changed(&before[..100], &now, 100), 1.0);
    }
}
