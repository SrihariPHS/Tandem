//! A made-up display for tests and measurements (feature `test-screen`). Each
//! frame carries the time it was drawn as 48 black or white blocks, so a viewer
//! on the same clock can read the true delay out of the picture.

use super::{Display, Limits, Pump};
use anyhow::Result;
use libwebrtc::prelude::I420Buffer;
use parking_lot::Mutex;
use std::{
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

pub fn allowed() -> bool {
    std::env::var_os("TANDEM_TEST_NO_SCREEN").is_none()
}
pub fn ask() {}

pub fn displays() -> Vec<Display> {
    let d = |id, x, primary| Display { id, name: format!("Test {id}"), x, y: 0, width: 1920, height: 1080, primary };
    vec![d(1, 0, true), d(2, 1920, false)]
}

pub struct Capture {
    stop: Arc<AtomicBool>,
    limits: Arc<Mutex<Limits>>,
}

fn draw(n: u32, display: u32, limits: Limits) -> I420Buffer {
    let (w, h) = limits.fit(1920, 1080);
    let mut b = I420Buffer::new(w, h);
    let (sy, ..) = b.strides();
    let (y, u, v) = b.data_mut();
    u.fill(if display == 1 { 110 } else { 150 });
    v.fill(128);
    let ms = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_millis() as u64;
    let block = w as usize / 48;
    for (row, line) in y.chunks_mut(sy as usize).enumerate() {
        if row < h as usize / 12 {
            for (x, p) in line.iter_mut().enumerate() {
                let bit = (x / block).min(47);
                *p = if ms >> bit & 1 == 1 { 235 } else { 16 };
            }
        } else {
            // Text-like stripes that scroll, as a busy page would.
            let r = row as u32 + n * 6;
            for (x, p) in line.iter_mut().enumerate() {
                *p = if r % 18 < 9 && (x as u32 / 5 * 7 + r / 18 * 13) % 11 < 5 { 40 } else { 220 };
            }
        }
    }
    b
}

impl Capture {
    pub fn start(display: u32, limits: Limits, pump: Arc<Pump>) -> Result<Self> {
        let stop = Arc::new(AtomicBool::new(false));
        let shared = Arc::new(Mutex::new(limits));
        let still = std::env::var_os("TANDEM_TEST_STILL").is_some();
        let (s, l) = (stop.clone(), shared.clone());
        std::thread::spawn(move || {
            for n in 0.. {
                if s.load(Ordering::Relaxed) || (still && n > 0) {
                    break;
                }
                let (began, limits) = (Instant::now(), *l.lock());
                pump.push(Box::new(draw(n, display, limits)), 1.0);
                std::thread::sleep(Duration::from_secs_f64(1.0 / limits.fps as f64).saturating_sub(began.elapsed()));
            }
        });
        Ok(Self { stop, limits: shared })
    }

    pub fn set_limits(&self, limits: Limits) {
        *self.limits.lock() = limits;
    }
}

impl Drop for Capture {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
    }
}
