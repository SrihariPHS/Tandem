//! WebRTC's Java half finds its native functions by name, so the linker must
//! keep them even though nothing in Rust calls them.
fn main() {
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("android") {
        webrtc_sys_build::configure_jni_symbols().expect("WebRTC's Java functions");
    }
}
