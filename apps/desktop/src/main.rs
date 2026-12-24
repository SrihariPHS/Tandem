//! The app people install on a computer: the host, a tray icon that always
//! shows whether someone is watching, and a window for setup.

#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use std::sync::Arc;
use tandem_host::{Host, Shell, data_dir, server};
use tauri::{
    AppHandle, Manager, RunEvent, WebviewUrl, WebviewWindowBuilder, Wry,
    image::Image,
    menu::{CheckMenuItem, Menu, MenuItem, PredefinedMenuItem},
    tray::{TrayIcon, TrayIconBuilder},
};
use tauri_plugin_autostart::ManagerExt;
use tauri_plugin_notification::NotificationExt;

const WINDOW: &str = "main";

struct Tray {
    icon: TrayIcon<Wry>,
    status: MenuItem<Wry>,
    stop: MenuItem<Wry>,
    allow: CheckMenuItem<Wry>,
}

/// Lets the settings page change "open when I sign in", which only the app can do.
struct Login(AppHandle);

impl Shell for Login {
    fn opens_at_login(&self) -> bool {
        self.0.autolaunch().is_enabled().unwrap_or(false)
    }
    fn open_at_login(&self, on: bool) {
        let login = self.0.autolaunch();
        if let Err(e) = if on { login.enable() } else { login.disable() } {
            tracing::warn!("could not change the sign-in setting: {e}");
        }
    }
}

/// Whether opening at sign-in still points at where the app used to be. Saving it
/// again every time would make macOS announce it every time.
fn moved() -> bool {
    let entry = std::env::home_dir().unwrap_or_default().join("Library/LaunchAgents/Tandem.plist");
    let (Ok(entry), Ok(app)) = (std::fs::read_to_string(entry), std::env::current_exe()) else { return false };
    !cfg!(debug_assertions) && !entry.contains(&format!("<string>{}</string>", app.display()))
}

fn main() {
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::try_from_env("TANDEM_LOG").unwrap_or_else(|_| "warn,tandem_host=info".into()))
        .init();
    let quiet = std::env::args().any(|a| a == "--quiet");

    let app = tauri::Builder::default()
        // Opening Tandem again brings its window forward instead of a second host.
        .plugin(tauri_plugin_single_instance::init(|app, _, _| open(app)))
        .plugin(tauri_plugin_autostart::init(tauri_plugin_autostart::MacosLauncher::LaunchAgent, Some(vec!["--quiet"])))
        .plugin(tauri_plugin_notification::init())
        .plugin(tauri_plugin_opener::init())
        .setup(move |app| {
            #[cfg(target_os = "macos")]
            app.set_activation_policy(tauri::ActivationPolicy::Accessory);
            let first_run = !data_dir().join("tandem.json").exists();
            let host = Host::open(&data_dir())?;
            host.set_shell(Box::new(Login(app.handle().clone())));
            app.manage(host.clone());
            app.manage(tray(app.handle(), &host)?);
            let login = Login(app.handle().clone());
            if first_run || (login.opens_at_login() && moved()) {
                login.open_at_login(true);
            }

            let (handle, served) = (app.handle().clone(), host.clone());
            tauri::async_runtime::spawn(async move {
                if let Err(e) = server::serve(served).await {
                    tracing::error!("{e:#}");
                    let _ = handle.notification().builder().title("Tandem could not start").body("Another copy may already be running on this computer.").show();
                    handle.exit(1);
                }
            });
            tauri::async_runtime::spawn(follow(app.handle().clone(), host));
            if !quiet || first_run {
                open(app.handle());
            }
            Ok(())
        })
        .build(tauri::generate_context!())
        .expect("starting Tandem");

    app.run(|app, event| match event {
        // Closing the window leaves Tandem available in the tray.
        RunEvent::ExitRequested { api, code: None, .. } => api.prevent_exit(),
        #[cfg(target_os = "macos")]
        RunEvent::Reopen { .. } => open(app),
        #[cfg(target_os = "macos")]
        RunEvent::WindowEvent { label, event: tauri::WindowEvent::Destroyed, .. } => {
            if app.webview_windows().keys().all(|other| *other == label) {
                in_dock(app, false);
            }
        }
        _ => {
            let _ = app;
        }
    });
}

fn open(app: &AppHandle) {
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        // The page is served by the host, which may still be starting.
        for _ in 0..50 {
            if std::net::TcpStream::connect(("127.0.0.1", server::port())).is_ok() {
                break;
            }
            tokio_sleep(100).await;
        }
        let shown = app.clone();
        let _ = app.run_on_main_thread(move || {
            if let Err(e) = show(&shown) {
                tracing::error!("could not open the window: {e}");
            }
        });
    });
}

async fn tokio_sleep(ms: u64) {
    let _ = tauri::async_runtime::spawn_blocking(move || std::thread::sleep(std::time::Duration::from_millis(ms))).await;
}

/// On a Mac, Tandem is in the Dock while it has a window and only in the menu bar otherwise.
fn in_dock(app: &AppHandle, shown: bool) {
    #[cfg(target_os = "macos")]
    if let Err(e) = app.set_activation_policy(if shown { tauri::ActivationPolicy::Regular } else { tauri::ActivationPolicy::Accessory }) {
        tracing::warn!("could not change the Dock icon: {e}");
    }
    #[cfg(not(target_os = "macos"))]
    let _ = (app, shown);
}

fn show(app: &AppHandle) -> tauri::Result<()> {
    in_dock(app, true);
    if let Some(w) = app.get_webview_window(WINDOW) {
        w.unminimize()?;
        w.show()?;
        return w.set_focus();
    }
    let store = &app.state::<Arc<Host>>().store;
    let (token, list_key) = (store.admin_token(), store.list_key());
    let port = server::port();
    let url = format!("http://127.0.0.1:{port}/#local={token}").parse().expect("a valid local address");
    let (opener, opening) = (app.clone(), app.clone());
    let window = WebviewWindowBuilder::new(app, WINDOW, WebviewUrl::External(url))
        .title("Tandem")
        .inner_size(560.0, 720.0)
        .min_inner_size(380.0, 480.0)
        // This window holds the settings key, so it never leaves our own page.
        .on_navigation(move |to| {
            let ours = to.host_str() == Some("127.0.0.1") && to.port() == Some(port);
            match to.path() {
                // Requests from the page rather than places to go: see ui/src/lib/desktop.ts.
                "/window" if ours => view(&opening, to),
                "/browser" if ours => {
                    use tauri_plugin_opener::OpenerExt;
                    let _ = opening.opener().open_url(format!("http://127.0.0.1:{port}/#devices&list={list_key}"), None::<&str>);
                }
                _ => return ours,
            }
            false
        })
        .on_new_window(move |to, _| {
            use tauri_plugin_opener::OpenerExt;
            if to.scheme() == "https" {
                let _ = opener.opener().open_url(to.as_str(), None::<&str>);
            }
            tauri::webview::NewWindowResponse::Deny
        })
        .build()?;
    window.set_focus()
}

/// Another device's screen, in a window without the settings key.
fn view(app: &AppHandle, asked: &tauri::Url) {
    let wanted = |key: &str| asked.fragment().and_then(|f| f.split('&').find_map(|part| part.strip_prefix(key)?.strip_prefix('='))).unwrap_or_default().to_owned();
    let (id, phone) = (wanted("view"), wanted("os") == "android");
    if id.is_empty() || id.len() > 64 || !id.bytes().all(|b| b.is_ascii_alphanumeric()) {
        return;
    }
    let handle = app.clone();
    // Never from inside the page's own callback, which some systems hold a lock around.
    tauri::async_runtime::spawn(async move {
        let app = handle.clone();
        let _ = handle.run_on_main_thread(move || {
            in_dock(&app, true);
            let label = format!("view-{id}");
            if let Some(w) = app.get_webview_window(&label) {
                let _ = w.unminimize().and_then(|()| w.set_focus());
                return;
            }
            let port = server::port();
            let url = format!("http://127.0.0.1:{port}/#view={id}").parse().expect("a valid local address");
            let (width, height) = if phone { (440.0, 860.0) } else { (1120.0, 760.0) };
            let made = WebviewWindowBuilder::new(&app, label, WebviewUrl::External(url))
                .title("Tandem")
                .inner_size(width, height)
                .min_inner_size(360.0, 420.0)
                .on_navigation(move |to| to.host_str() == Some("127.0.0.1") && to.port() == Some(port))
                .on_document_title_changed(|window, title| {
                    let _ = window.set_title(&title);
                })
                .build();
            if let Err(e) = made.and_then(|w| w.set_focus()) {
                tracing::error!("could not open the device's window: {e}");
            }
        });
    });
}

fn icon(live: bool) -> Image<'static> {
    // Two overlapping screens; the front one fills in orange while someone watches.
    const N: usize = 36;
    let mut px = vec![0u8; N * N * 4];
    let mut rect = |x0: usize, y0: usize, x1: usize, y1: usize, color: Option<[u8; 3]>, border: usize| {
        for y in y0..y1 {
            for x in x0..x1 {
                let edge = x < x0 + border || x >= x1 - border || y < y0 + border || y >= y1 - border;
                let corner = (x == x0 || x == x1 - 1) && (y == y0 || y == y1 - 1);
                let value = match (corner, edge, color) {
                    (true, ..) => [0, 0, 0, 0],
                    (_, _, Some([r, g, b])) => [r, g, b, 255],
                    (_, true, None) => [if cfg!(target_os = "macos") { 0 } else { 235 }; 3].into_iter().chain([255]).collect::<Vec<_>>().try_into().expect("four"),
                    _ => [0, 0, 0, 0],
                };
                px[(y * N + x) * 4..][..4].copy_from_slice(&value);
            }
        }
    };
    rect(2, 6, 26, 24, None, 3);
    rect(20, 13, 34, 32, live.then_some([255, 106, 43]), 3);
    Image::new_owned(px, N as u32, N as u32)
}

fn tray(app: &AppHandle, host: &Arc<Host>) -> tauri::Result<Tray> {
    let status = MenuItem::with_id(app, "status", "Nobody is connected", false, None::<&str>)?;
    let stop = MenuItem::with_id(app, "stop", "Disconnect Now", false, None::<&str>)?;
    let allow = CheckMenuItem::with_id(app, "allow", "Allow Connections", true, host.store.enabled(), None::<&str>)?;
    let menu = Menu::with_items(
        app,
        &[
            &status,
            &stop,
            &PredefinedMenuItem::separator(app)?,
            &MenuItem::with_id(app, "open", "Open Tandem", true, None::<&str>)?,
            &allow,
            &PredefinedMenuItem::separator(app)?,
            &MenuItem::with_id(app, "quit", "Quit Tandem", true, None::<&str>)?,
        ],
    )?;
    let h = host.clone();
    let icon = TrayIconBuilder::with_id("tandem")
        .icon_templated(icon(false))
        .tooltip("Tandem")
        .menu(&menu)
        .on_menu_event(move |app, event| match event.id().as_ref() {
            "open" => open(app),
            "stop" => h.disconnect(None),
            "allow" => {
                if let Err(e) = h.set_enabled(!h.store.enabled()) {
                    tracing::error!("{e:#}");
                }
            }
            "quit" => app.exit(0),
            _ => {}
        })
        .build(app)?;
    Ok(Tray { icon, status, stop, allow })
}

/// Keeps the tray honest, and brings the window up when a device asks to join.
async fn follow(app: AppHandle, host: Arc<Host>) {
    let mut changes = host.changes();
    let (mut watchers, mut asked) = (Vec::<String>::new(), Vec::<String>::new());
    loop {
        let now: Vec<String> = host.sessions().into_iter().filter(|s| s.viewing).map(|s| s.name).collect();
        let (enabled, live) = (host.store.enabled(), !now.is_empty());
        let text = match (enabled, live) {
            (false, _) => "Connections are off".into(),
            (_, true) => format!("{} can see this screen", now.join(" and ")),
            _ => "Nobody is connected".into(),
        };
        if let Some(name) = now.iter().find(|n| !watchers.contains(n)) {
            let _ = app.notification().builder().title(format!("{name} is viewing this screen")).body("Choose Disconnect Now in the Tandem menu to stop.").show();
        }
        watchers = now;
        let handle = app.clone();
        let _ = app.run_on_main_thread(move || {
            let tray = handle.state::<Tray>();
            let _ = tray.status.set_text(&text);
            let _ = tray.stop.set_enabled(live);
            let _ = tray.allow.set_checked(enabled);
            let _ = if live { tray.icon.set_icon(Some(icon(true))) } else { tray.icon.set_icon_templated(Some(icon(false))) };
            let _ = tray.icon.set_tooltip(Some(format!("Tandem: {text}")));
        });

        let requests: Vec<String> = host.pairing.waiting().into_iter().map(|r| r.id).collect();
        if requests.iter().any(|r| !asked.contains(r)) {
            open(&app);
        }
        asked = requests;
        if changes.changed().await.is_err() {
            return;
        }
    }
}
