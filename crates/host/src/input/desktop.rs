//! Mouse and keyboard on a computer. One thread owns the system connection; every session
//! has a [`Hands`] that lets go of whatever it was holding when it ends, so a
//! dropped connection can never leave a key or button stuck down.

use super::Event;
use crate::screen::Display;
use enigo::{Axis, Button, Direction, Enigo, Keyboard, Mouse, Settings};
use keycode::{KeyMap, KeyMapping, KeyMappingCode};
use std::{
    collections::HashSet,
    sync::{OnceLock, mpsc},
};

#[derive(Debug)]
enum Command {
    Move(i32, i32),
    #[cfg(target_os = "linux")]
    WaylandMove(f64, f64),
    Button(Button, Direction),
    Scroll(f64, f64),
    Key(u16, Direction),
    Text(String),
}

pub fn allowed() -> bool {
    #[cfg(target_os = "macos")]
    return unsafe { objc2_application_services::AXIsProcessTrusted() };
    #[cfg(target_os = "linux")]
    return super::wayland::desktop_lets_us_in();
    #[cfg(windows)]
    true
}

/// Shows the system's own permission prompt, where there is one.
pub fn ask() {
    #[cfg(target_os = "macos")]
    {
        let _ = Enigo::new(&Settings { open_prompt_to_get_permissions: true, ..settings() });
        if !allowed() {
            crate::screen::open_privacy("Privacy_Accessibility", allowed);
        }
    }
}

fn settings() -> Settings {
    Settings { linux_delay: 0, open_prompt_to_get_permissions: false, ..Settings::default() }
}

fn sender() -> &'static mpsc::Sender<Command> {
    static TX: OnceLock<mpsc::Sender<Command>> = OnceLock::new();
    TX.get_or_init(|| {
        let (tx, rx) = mpsc::channel();
        std::thread::Builder::new().name("tandem-input".into()).spawn(move || drive(rx)).expect("starting the input thread");
        tx
    })
}

fn drive(rx: mpsc::Receiver<Command>) {
    let mut enigo: Option<Enigo> = None;
    #[cfg(target_os = "linux")]
    let mut _spare = None;
    let mut carry = (0.0f64, 0.0f64);
    while let Ok(command) = rx.recv() {
        if enigo.is_none() {
            #[cfg(target_os = "linux")]
            if _spare.is_none() {
                _spare = super::wayland::plug_in();
            }
            // Retried for each event: permission may be granted at any moment.
            match Enigo::new(&settings()) {
                Ok(e) => enigo = Some(e),
                Err(e) => {
                    tracing::debug!("input is unavailable: {e}");
                    continue;
                }
            }
        }
        let Some(e) = enigo.as_mut() else { continue };
        let result = match command {
            Command::Move(x, y) => move_to(e, x, y),
            #[cfg(target_os = "linux")]
            Command::WaylandMove(x, y) => e.main_display().and_then(|(w, h)| {
                move_to(e, pixel(w.max(1) as u32, x), pixel(h.max(1) as u32, y))
            }),
            Command::Button(b, d) => e.button(b, d),
            Command::Scroll(dx, dy) => scroll(e, dx, dy, &mut carry),
            Command::Key(code, d) => e.raw(code, d),
            Command::Text(s) => e.text(&s),
        };
        if let Err(err) = result {
            tracing::debug!("input failed: {err}");
            enigo = None; // The display server may have restarted.
            #[cfg(target_os = "linux")]
            {
                _spare = None;
            }
        }
    }
}

#[cfg(not(windows))]
fn move_to(e: &mut Enigo, x: i32, y: i32) -> enigo::InputResult<()> {
    e.move_mouse(x, y, enigo::Coordinate::Abs)
}

/// enigo maps absolute positions onto the main monitor only.
#[cfg(windows)]
fn move_to(_: &mut Enigo, x: i32, y: i32) -> enigo::InputResult<()> {
    use windows_sys::Win32::UI::{Input::KeyboardAndMouse::*, WindowsAndMessaging::*};
    unsafe {
        let (left, top) = (GetSystemMetrics(SM_XVIRTUALSCREEN), GetSystemMetrics(SM_YVIRTUALSCREEN));
        let (w, h) = (GetSystemMetrics(SM_CXVIRTUALSCREEN).max(2), GetSystemMetrics(SM_CYVIRTUALSCREEN).max(2));
        let mut input: INPUT = std::mem::zeroed();
        input.r#type = INPUT_MOUSE;
        input.Anonymous.mi.dx = ((x - left) as i64 * 65535 / (w - 1) as i64) as i32;
        input.Anonymous.mi.dy = ((y - top) as i64 * 65535 / (h - 1) as i64) as i32;
        input.Anonymous.mi.dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
        if SendInput(1, &input, std::mem::size_of::<INPUT>() as i32) != 1 {
            return Err(enigo::InputError::Simulate("Windows refused the pointer move"));
        }
    }
    Ok(())
}

/// macOS scrolls by pixel. Elsewhere a wheel has notches, so fractions carry over.
fn scroll(e: &mut Enigo, dx: f64, dy: f64, carry: &mut (f64, f64)) -> enigo::InputResult<()> {
    let notch = if cfg!(target_os = "macos") { 1.0 } else { 40.0 };
    carry.0 += dx / notch;
    carry.1 += dy / notch;
    let (nx, ny) = (carry.0.trunc(), carry.1.trunc());
    carry.0 -= nx;
    carry.1 -= ny;
    for (n, axis) in [(nx, Axis::Horizontal), (ny, Axis::Vertical)] {
        if n != 0.0 {
            #[cfg(target_os = "macos")]
            e.smooth_scroll(n as i32, axis)?;
            #[cfg(not(target_os = "macos"))]
            e.scroll(n as i32, axis)?;
        }
    }
    Ok(())
}

fn native_code(code: &str) -> Option<u16> {
    let mapping: KeyMappingCode = code.parse().ok()?;
    let map = KeyMap::try_from(KeyMapping::Code(Some(mapping))).ok()?;
    #[cfg(target_os = "macos")]
    let native = map.mac;
    #[cfg(windows)]
    let native = map.win;
    #[cfg(not(any(target_os = "macos", windows)))]
    let native = map.xkb;
    (native != 0xffff).then_some(native)
}

fn button(b: u8) -> Option<Button> {
    [Button::Left, Button::Middle, Button::Right].get(b as usize).copied()
}

pub struct Hands {
    tx: mpsc::Sender<Command>,
    keys: HashSet<u16>,
    buttons: HashSet<u8>,
}

impl Default for Hands {
    fn default() -> Self {
        Self::with(sender().clone())
    }
}

fn pixel(size: u32, fraction: f64) -> i32 {
    (fraction.clamp(0.0, 1.0) * size.saturating_sub(1) as f64).round() as i32
}

impl Hands {
    fn with(tx: mpsc::Sender<Command>) -> Self {
        Self { tx, keys: HashSet::new(), buttons: HashSet::new() }
    }

    fn send(&self, command: Command) {
        let _ = self.tx.send(command);
    }

    fn point(&self, d: &Display, x: f64, y: f64) {
        if x.is_finite() && y.is_finite() {
            // The Wayland virtual pointer expects fractions of enigo's output mode.
            // display-info may report logical pixels divided by the scale again.
            #[cfg(target_os = "linux")]
            if d.x == 0 && d.y == 0 && std::env::var_os("WAYLAND_DISPLAY").is_some() {
                return self.send(Command::WaylandMove(x, y));
            }
            self.send(Command::Move(d.x + pixel(d.width, x), d.y + pixel(d.height, y)));
        }
    }

    pub fn apply(&mut self, event: Event, display: &Display) {
        match event {
            Event::Move { x, y } => self.point(display, x, y),
            Event::Down { b, x, y } => {
                if let Some(native) = button(b) {
                    self.point(display, x, y);
                    if self.buttons.insert(b) {
                        self.send(Command::Button(native, Direction::Press));
                    }
                }
            }
            Event::Up { b, x, y } => {
                if let Some(native) = button(b) {
                    self.point(display, x, y);
                    if self.buttons.remove(&b) {
                        self.send(Command::Button(native, Direction::Release));
                    }
                }
            }
            Event::Scroll { dx, dy } if dx.is_finite() && dy.is_finite() => {
                self.send(Command::Scroll(dx.clamp(-4000.0, 4000.0), dy.clamp(-4000.0, 4000.0)));
            }
            Event::Scroll { .. } => {}
            Event::Key { c, d } => {
                let Some(code) = native_code(&c) else { return };
                // Repeated presses pass through: that is how key repeat works.
                if d {
                    self.keys.insert(code);
                    self.send(Command::Key(code, Direction::Press));
                } else if self.keys.remove(&code) {
                    self.send(Command::Key(code, Direction::Release));
                }
            }
            Event::Text { s } => {
                let s = super::printable(&s);
                if !s.is_empty() {
                    self.send(Command::Text(s));
                }
            }
        }
    }

    pub fn release_all(&mut self) {
        for b in std::mem::take(&mut self.buttons) {
            if let Some(native) = button(b) {
                self.send(Command::Button(native, Direction::Release));
            }
        }
        for code in std::mem::take(&mut self.keys) {
            self.send(Command::Key(code, Direction::Release));
        }
    }
}

impl Drop for Hands {
    fn drop(&mut self) {
        self.release_all();
    }
}

/// Monitors in the coordinates [`Event`] positions are mapped onto.
#[cfg(not(target_os = "macos"))]
pub fn monitors() -> Vec<Display> {
    display_info::DisplayInfo::all()
        .unwrap_or_default()
        .into_iter()
        .enumerate()
        .map(|(i, d)| Display {
            id: d.id,
            name: if d.is_primary { "Main display".into() } else { format!("Display {}", i + 1) },
            x: d.x,
            y: d.y,
            width: d.width,
            height: d.height,
            primary: d.is_primary,
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scaled_pointer_uses_the_virtual_pointer_extent() {
        assert_eq!(pixel(2408, 0.59), 1420);
        assert_eq!(pixel(1506, 1.0), 1505);
        assert_eq!(pixel(0, 0.5), 0);
    }

    fn display() -> Display {
        Display { id: 1, name: String::new(), x: -1920, y: 100, width: 1920, height: 1080, primary: false }
    }

    fn sent(events: Vec<Event>, drop_after: bool) -> Vec<String> {
        let (tx, rx) = mpsc::channel();
        let mut hands = Hands::with(tx);
        for e in events {
            hands.apply(e, &display());
        }
        if drop_after {
            drop(hands);
        } else {
            std::mem::forget(hands);
        }
        rx.try_iter().map(|c| format!("{c:?}")).collect()
    }

    #[test]
    fn positions_land_on_the_shared_display_and_never_outside_it() {
        assert_eq!(sent(vec![Event::Move { x: 0.0, y: 0.0 }], false), ["Move(-1920, 100)"]);
        assert_eq!(sent(vec![Event::Move { x: 9.0, y: 1.0 }], false), ["Move(-1, 1179)"]);
        assert!(sent(vec![Event::Move { x: f64::NAN, y: 0.0 }], false).is_empty());
    }

    #[test]
    fn a_lost_connection_lets_go_of_everything() {
        let out = sent(vec![Event::Down { b: 0, x: 0.0, y: 0.0 }, Event::Key { c: "ShiftLeft".into(), d: true }], true);
        assert!(out.contains(&"Button(Left, Release)".to_string()), "{out:?}");
        assert_eq!(out.iter().filter(|c| c.starts_with("Key(")).count(), 2, "{out:?}");
    }

    #[test]
    fn stray_releases_and_unknown_keys_do_nothing() {
        assert!(sent(vec![Event::Key { c: "KeyA".into(), d: false }, Event::Key { c: "Nope".into(), d: true }], true).is_empty());
    }
}
