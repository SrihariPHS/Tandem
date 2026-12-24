//! What Wayland desktops need before Tandem can use their mouse and keyboard.
//!
//! A Wayland desktop with no keyboard plugged in has no keyboard layout to offer, and
//! enigo (0.6) then refuses to connect at all, mouse included, because its own fallback layout is
//! unfinished. Computers kept in a cupboard for remote use are exactly that, so
//! Tandem gives such a desktop an ordinary keyboard for as long as it is needed.
//! Removable once enigo ships a complete default layout.

use std::{io::Write, os::fd::AsFd, sync::OnceLock};
use wayland_client::{
    Connection, Dispatch, Proxy, QueueHandle, WEnum, delegate_noop,
    globals::{GlobalListContents, registry_queue_init},
    protocol::{wl_registry::WlRegistry, wl_seat},
};
use wayland_protocols_misc::zwp_virtual_keyboard_v1::client::{
    zwp_virtual_keyboard_manager_v1::ZwpVirtualKeyboardManagerV1 as Manager, zwp_virtual_keyboard_v1::ZwpVirtualKeyboardV1 as Keyboard,
};
use xkbcommon::xkb;

/// The desktop forgets the keyboard when this is dropped.
pub struct SpareKeyboard {
    connection: Connection,
    keyboard: Keyboard,
}

impl Drop for SpareKeyboard {
    fn drop(&mut self) {
        self.keyboard.destroy();
        let _ = self.connection.flush();
    }
}

#[derive(Default)]
struct Seat {
    has_keyboard: bool,
}

/// Whether apps may move the mouse and press keys. Any X11 desktop allows it. On
/// Wayland each desktop decides: sway, Hyprland and their relatives do, while GNOME and
/// KDE Plasma only offer a separate portal that Tandem does not speak yet.
pub fn desktop_lets_us_in() -> bool {
    static ANSWER: OnceLock<bool> = OnceLock::new();
    if std::env::var_os("WAYLAND_DISPLAY").is_none() {
        return true;
    }
    // Asked again until the desktop answers, then remembered: it cannot change.
    ANSWER.get().copied().unwrap_or_else(|| {
        let Ok((globals, _)) = Connection::connect_to_env().map_err(drop).and_then(|c| registry_queue_init::<Seat>(&c).map_err(drop)) else {
            return false;
        };
        let offers = |name: &str| globals.contents().with_list(|all| all.iter().any(|g| g.interface == name));
        *ANSWER.get_or_init(|| offers("zwlr_virtual_pointer_manager_v1") && offers("zwp_virtual_keyboard_manager_v1"))
    })
}

/// `None` when a keyboard is already there, or this is not such a desktop.
pub fn plug_in() -> Option<SpareKeyboard> {
    let connection = Connection::connect_to_env().ok()?;
    let (globals, mut queue) = registry_queue_init::<Seat>(&connection).ok()?;
    let handle = queue.handle();
    let seat: wl_seat::WlSeat = globals.bind(&handle, 1..=1, ()).ok()?;
    let manager: Manager = globals.bind(&handle, 1..=1, ()).ok()?;
    let mut state = Seat::default();
    queue.roundtrip(&mut state).ok()?;
    if state.has_keyboard {
        return None;
    }

    let context = xkb::Context::new(xkb::CONTEXT_NO_FLAGS);
    // Empty names mean this system's own default layout.
    let layout = xkb::Keymap::new_from_names(&context, "", "", "", "", None, xkb::KEYMAP_COMPILE_NO_FLAGS)?;
    let mut text = layout.get_as_string(xkb::KEYMAP_FORMAT_TEXT_V1).into_bytes();
    text.push(0);
    let mut file = tempfile::tempfile().ok()?;
    file.write_all(&text).ok()?;

    let keyboard = manager.create_virtual_keyboard(&seat, &handle, ());
    keyboard.keymap(xkb::KEYMAP_FORMAT_TEXT_V1, file.as_fd(), text.len() as u32);
    queue.roundtrip(&mut state).ok()?;
    keyboard.is_alive().then(|| {
        tracing::info!("this desktop has no keyboard, so Tandem is providing one");
        SpareKeyboard { connection, keyboard }
    })
}

impl Dispatch<wl_seat::WlSeat, ()> for Seat {
    fn event(state: &mut Self, _: &wl_seat::WlSeat, event: wl_seat::Event, _: &(), _: &Connection, _: &QueueHandle<Self>) {
        if let wl_seat::Event::Capabilities { capabilities: WEnum::Value(has) } = event {
            state.has_keyboard = has.contains(wl_seat::Capability::Keyboard);
        }
    }
}

impl Dispatch<WlRegistry, GlobalListContents> for Seat {
    fn event(_: &mut Self, _: &WlRegistry, _: <WlRegistry as Proxy>::Event, _: &GlobalListContents, _: &Connection, _: &QueueHandle<Self>) {}
}

delegate_noop!(Seat: ignore Manager);
delegate_noop!(Seat: ignore Keyboard);
