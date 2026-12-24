//! While someone is watching, the computer must not doze off or slow Tandem
//! down. Dropping this lets it rest again; nothing is held while idle.

#[cfg(target_os = "macos")]
mod platform {
    use objc2::{rc::Retained, runtime::{NSObjectProtocol, ProtocolObject}};
    use objc2_foundation::{NSActivityOptions, NSProcessInfo, NSString};

    pub struct Awake(Retained<ProtocolObject<dyn NSObjectProtocol>>);
    // The token is only handed back to NSProcessInfo, which is thread-safe.
    unsafe impl Send for Awake {}
    unsafe impl Sync for Awake {}

    impl Awake {
        pub fn new() -> Self {
            let options = NSActivityOptions::UserInitiated | NSActivityOptions::LatencyCritical | NSActivityOptions::IdleDisplaySleepDisabled;
            Self(NSProcessInfo::processInfo().beginActivityWithOptions_reason(options, &NSString::from_str("Someone is viewing this screen")))
        }
    }
    impl Drop for Awake {
        fn drop(&mut self) {
            unsafe { NSProcessInfo::processInfo().endActivity(&self.0) };
        }
    }
}

#[cfg(windows)]
mod platform {
    use windows_sys::Win32::System::Power::*;

    /// The request belongs to a thread, so one is parked for as long as it lasts.
    pub struct Awake(Option<std::sync::mpsc::Sender<()>>);
    impl Awake {
        pub fn new() -> Self {
            let (tx, rx) = std::sync::mpsc::channel::<()>();
            std::thread::spawn(move || {
                unsafe { SetThreadExecutionState(ES_CONTINUOUS | ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED) };
                let _ = rx.recv();
                unsafe { SetThreadExecutionState(ES_CONTINUOUS) };
            });
            Self(Some(tx))
        }
    }
    impl Drop for Awake {
        fn drop(&mut self) {
            self.0.take();
        }
    }
}

#[cfg(target_os = "linux")]
mod platform {
    use std::process::{Child, Command, Stdio};

    /// Uses systemd where it exists; elsewhere the desktop's own settings apply.
    pub struct Awake(Option<Child>);
    impl Awake {
        pub fn new() -> Self {
            Self(
                Command::new("systemd-inhibit")
                    .args(["--what=idle:sleep", "--who=Tandem", "--why=Someone is viewing this screen", "sleep", "infinity"])
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .spawn()
                    .ok(),
            )
        }
    }
    impl Drop for Awake {
        fn drop(&mut self) {
            if let Some(mut c) = self.0.take() {
                let _ = c.kill();
                let _ = c.wait();
            }
        }
    }
}

#[cfg(target_os = "android")]
mod platform {
    use crate::phone::phone;
    use std::sync::atomic::{AtomicU32, Ordering};

    static WATCHED: AtomicU32 = AtomicU32::new(0);

    pub struct Awake;
    impl Awake {
        pub fn new() -> Self {
            if WATCHED.fetch_add(1, Ordering::SeqCst) == 0
                && let Some(p) = phone()
            {
                p.awake(true);
            }
            Self
        }
    }
    impl Drop for Awake {
        fn drop(&mut self) {
            if WATCHED.fetch_sub(1, Ordering::SeqCst) == 1
                && let Some(p) = phone()
            {
                p.awake(false);
            }
        }
    }
}

pub use platform::Awake;
