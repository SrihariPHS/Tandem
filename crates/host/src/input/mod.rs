//! What a viewer may do with this device's screen, however it is carried out.

use serde::Deserialize;

#[cfg(not(target_os = "android"))]
mod desktop;
#[cfg(target_os = "linux")]
mod wayland;
#[cfg(not(target_os = "android"))]
pub use desktop::*;
#[cfg(target_os = "android")]
pub use crate::phone::input::*;

/// Positions are fractions of the shared display, so the viewer never needs to
/// know its real size or where it sits on the desk.
#[derive(Clone, Debug, Deserialize, PartialEq)]
#[serde(tag = "k", rename_all = "lowercase")]
pub enum Event {
    Move { x: f64, y: f64 },
    Down { b: u8, x: f64, y: f64 },
    Up { b: u8, x: f64, y: f64 },
    /// Pixels, positive moving content up, as in a browser wheel event.
    Scroll { dx: f64, dy: f64 },
    /// A physical key by its W3C code, for shortcuts and special keys.
    Key { c: String, d: bool },
    /// Finished text from the phone's own keyboard, in any language.
    Text { s: String },
}

/// Text arrives finished; anything that would act as a key is not text.
pub(crate) fn printable(s: &str) -> String {
    s.chars().filter(|c| !c.is_control()).take(4000).collect()
}
