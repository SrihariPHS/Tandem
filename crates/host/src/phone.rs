//! An Android phone as the device being shared. Android lets only an app capture
//! the screen or touch it, so those calls go out through [`Phone`]; everything
//! about who may connect stays the same as on a computer.

use crate::screen::{Limits, Pump};
use anyhow::{Context, Result};
use libwebrtc::{native::yuv_helper, prelude::I420Buffer};
use parking_lot::Mutex;
use std::sync::{Arc, OnceLock, Weak, atomic::{AtomicU32, Ordering}};

/// Implemented by the app.
pub trait Phone: Send + Sync {
    /// Starts drawing the screen at this size and pace, or changes them. `None` rests.
    fn capture(&self, limits: Option<Limits>);
    fn screen_allowed(&self) -> bool;
    fn ask_screen(&self);
    fn touch_allowed(&self) -> bool;
    fn ask_touch(&self);
    /// Whether a chip can make H.264 video here.
    fn encodes_h264(&self) -> bool;
    /// The screen as it is held now, in pixels.
    fn size(&self) -> (u32, u32);
    /// `phase` is 0 to touch, 1 to move and 2 to let go. Positions are fractions.
    fn touch(&self, phase: i32, x: f32, y: f32);
    fn scroll(&self, x: f32, y: f32, dx: f32, dy: f32);
    fn key(&self, code: &str);
    fn text(&self, text: &str);
    fn copy(&self, text: &str);
    fn awake(&self, on: bool);
}

static PHONE: OnceLock<Box<dyn Phone>> = OnceLock::new();

pub fn set(phone: Box<dyn Phone>) {
    let _ = PHONE.set(phone);
}

pub(crate) fn phone() -> Option<&'static dyn Phone> {
    PHONE.get().map(|p| &**p)
}

/// One drawing of the screen feeds everyone who is watching.
struct Watcher {
    id: u32,
    pump: Weak<Pump>,
    limits: Limits,
}
static WATCHERS: Mutex<Vec<Watcher>> = Mutex::new(Vec::new());

/// Draws as much as the most demanding viewer can use, and nothing for nobody.
fn redraw() {
    let wanted = {
        let mut all = WATCHERS.lock();
        all.retain(|w| w.pump.strong_count() > 0);
        all.iter().map(|w| w.limits).reduce(|a, b| Limits { max_edge: a.max_edge.max(b.max_edge), fps: a.fps.max(b.fps) })
    };
    if let Some(p) = phone() {
        p.capture(wanted);
    }
}

/// A picture from the app: rows of RGBA, `stride` bytes apart.
pub fn frame(rgba: &[u8], stride: u32, width: u32, height: u32) -> Result<()> {
    let (w, h) = (width & !1, height & !1);
    let last = (h as usize).checked_sub(1).context("empty picture")? * stride as usize + w as usize * 4;
    anyhow::ensure!(w > 0 && stride >= width * 4 && rgba.len() >= last, "the picture does not match its size");
    let pumps: Vec<Arc<Pump>> = WATCHERS.lock().iter().filter_map(|w| w.pump.upgrade()).collect();
    for pump in pumps {
        let mut out = I420Buffer::new(w, h);
        let (sy, su, sv) = out.strides();
        let (y, u, v) = out.data_mut();
        // libyuv names formats by word, so bytes in the order RGBA are "ABGR".
        yuv_helper::abgr_to_i420(rgba, stride, y, sy, u, su, v, sv, w as i32, h as i32);
        pump.push(Box::new(out), 1.0);
    }
    Ok(())
}

pub mod screen {
    use super::*;
    use crate::screen::Display;

    pub fn allowed() -> bool {
        phone().is_some_and(|p| p.screen_allowed())
    }

    pub fn ask() {
        if let Some(p) = phone() {
            p.ask_screen();
        }
    }

    pub fn displays() -> Vec<Display> {
        let Some((width, height)) = phone().map(|p| p.size()) else { return vec![] };
        vec![Display { id: 0, name: "Screen".into(), x: 0, y: 0, width, height, primary: true }]
    }

    pub struct Capture(u32);

    impl Capture {
        pub fn start(_: u32, limits: Limits, pump: Arc<Pump>) -> Result<Self> {
            static NEXT: AtomicU32 = AtomicU32::new(0);
            let id = NEXT.fetch_add(1, Ordering::Relaxed);
            WATCHERS.lock().push(Watcher { id, pump: Arc::downgrade(&pump), limits });
            redraw();
            Ok(Self(id))
        }

        pub fn set_limits(&self, limits: Limits) {
            if let Some(w) = WATCHERS.lock().iter_mut().find(|w| w.id == self.0) {
                w.limits = limits;
            }
            redraw();
        }
    }

    impl Drop for Capture {
        fn drop(&mut self) {
            WATCHERS.lock().retain(|w| w.id != self.0);
            redraw();
        }
    }
}

pub mod input {
    use super::phone;
    use crate::{input::Event, screen::Display};

    pub fn allowed() -> bool {
        phone().is_some_and(|p| p.touch_allowed())
    }

    pub fn ask() {
        if let Some(p) = phone() {
            p.ask_touch();
        }
    }

    /// One finger. Letting go when the connection drops means it can never stay down.
    #[derive(Default)]
    pub struct Hands {
        down: bool,
        at: (f32, f32),
    }

    impl Hands {
        fn put(&mut self, x: f64, y: f64) -> bool {
            let ok = x.is_finite() && y.is_finite();
            if ok {
                self.at = (x.clamp(0.0, 1.0) as f32, y.clamp(0.0, 1.0) as f32);
            }
            ok
        }

        pub fn apply(&mut self, event: Event, _: &Display) {
            let Some(p) = phone() else { return };
            match event {
                Event::Down { b: 0, x, y } if !self.down && self.put(x, y) => {
                    self.down = true;
                    p.touch(0, self.at.0, self.at.1);
                }
                Event::Move { x, y } if self.put(x, y) && self.down => p.touch(1, self.at.0, self.at.1),
                Event::Up { b: 0, x, y } if self.down => {
                    self.put(x, y);
                    self.release_all();
                }
                // As in other phone mirroring: a right click goes back.
                Event::Down { b: 2, .. } => p.key("GoBack"),
                Event::Scroll { dx, dy } if dx.is_finite() && dy.is_finite() => {
                    p.scroll(self.at.0, self.at.1, dx.clamp(-4000.0, 4000.0) as f32, dy.clamp(-4000.0, 4000.0) as f32);
                }
                Event::Key { c, d: true } => p.key(&c),
                Event::Text { s } => {
                    let s = crate::input::printable(&s);
                    if !s.is_empty() {
                        p.text(&s);
                    }
                }
                _ => {}
            }
        }

        pub fn release_all(&mut self) {
            if std::mem::take(&mut self.down)
                && let Some(p) = phone()
            {
                p.touch(2, self.at.0, self.at.1);
            }
        }
    }

    impl Drop for Hands {
        fn drop(&mut self) {
            self.release_all();
        }
    }
}
