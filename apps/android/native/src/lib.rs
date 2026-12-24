//! Joins the Android app to the host every computer runs. `Native.kt` is the
//! other half: the names and types here and there must match.
#![cfg(target_os = "android")]

use anyhow::{Context, Result};
use jni::{
    JNIEnv, JavaVM,
    objects::{GlobalRef, JByteBuffer, JClass, JObject, JString, JValue},
    sys::{jint, jstring},
};
use std::{path::PathBuf, sync::{Arc, OnceLock}};
use tandem_host::{Host, phone::{self, Phone}, screen::Limits, server};

struct App {
    vm: JavaVM,
    phone: GlobalRef,
}

impl App {
    /// Calls the app. A failure there must never take the host down with it.
    fn call<T: Default>(&self, name: &str, signature: &str, arguments: impl FnOnce(&mut JNIEnv) -> jni::errors::Result<Vec<jni::objects::JValueOwned<'static>>>, read: impl FnOnce(jni::objects::JValueOwned) -> jni::errors::Result<T>) -> T {
        let Ok(mut env) = self.vm.attach_current_thread() else { return T::default() };
        let done = (|| {
            let owned = arguments(&mut env)?;
            let borrowed: Vec<JValue> = owned.iter().map(|v| v.borrow()).collect();
            env.call_method(&self.phone, name, signature, &borrowed).and_then(read)
        })();
        done.unwrap_or_else(|e| {
            let _ = env.exception_describe();
            let _ = env.exception_clear();
            tracing::error!("{name}: {e}");
            T::default()
        })
    }

    fn tell(&self, name: &str, signature: &str, arguments: Vec<jni::objects::JValueOwned<'static>>) {
        self.call(name, signature, |_| Ok(arguments), |v| v.v());
    }

    fn tell_text(&self, name: &str, text: &str) {
        let Ok(mut env) = self.vm.attach_current_thread() else { return };
        let done = env.new_string(text).and_then(|s| env.call_method(&self.phone, name, "(Ljava/lang/String;)V", &[JValue::Object(&s)]).map(|_| ()));
        if done.is_err() {
            let _ = env.exception_describe();
            let _ = env.exception_clear();
        }
    }
}

macro_rules! args { ($($v:expr),*) => { vec![$(jni::objects::JValueOwned::from($v)),*] } }

impl Phone for App {
    fn capture(&self, limits: Option<Limits>) {
        let (edge, fps) = limits.map_or((0, 0), |l| (l.max_edge as i32, l.fps as i32));
        self.tell("capture", "(II)V", args![edge, fps]);
    }
    fn screen_allowed(&self) -> bool {
        self.call("screenAllowed", "()Z", |_| Ok(vec![]), |v| v.z())
    }
    fn ask_screen(&self) {
        self.tell("askScreen", "()V", vec![]);
    }
    fn touch_allowed(&self) -> bool {
        self.call("touchAllowed", "()Z", |_| Ok(vec![]), |v| v.z())
    }
    fn ask_touch(&self) {
        self.tell("askTouch", "()V", vec![]);
    }
    fn encodes_h264(&self) -> bool {
        self.call("encodesH264", "()Z", |_| Ok(vec![]), |v| v.z())
    }
    fn size(&self) -> (u32, u32) {
        // Both halves in one call, so a turning phone cannot mix them up.
        let packed = self.call("size", "()J", |_| Ok(vec![]), |v| v.j());
        ((packed >> 32) as u32, packed as u32)
    }
    fn touch(&self, phase: i32, x: f32, y: f32) {
        self.tell("touch", "(IFF)V", args![phase, x, y]);
    }
    fn scroll(&self, x: f32, y: f32, dx: f32, dy: f32) {
        self.tell("scroll", "(FFFF)V", args![x, y, dx, dy]);
    }
    fn key(&self, code: &str) {
        self.tell_text("key", code);
    }
    fn text(&self, text: &str) {
        self.tell_text("text", text);
    }
    fn copy(&self, text: &str) {
        self.tell_text("copy", text);
    }
    fn awake(&self, on: bool) {
        self.tell("awake", "(Z)V", args![on]);
    }
}

struct Running {
    host: Arc<Host>,
    runtime: tokio::runtime::Runtime,
}
static RUNNING: OnceLock<Running> = OnceLock::new();

fn start(env: &mut JNIEnv, dir: &JString, name: &JString, phone: &JObject) -> Result<String> {
    if RUNNING.get().is_none() {
        android_logger::init_once(android_logger::Config::default().with_tag("Tandem").with_max_level(log::LevelFilter::Info));
        let dir: PathBuf = String::from(env.get_string(dir)?).into();
        let name = String::from(env.get_string(name)?);
        let vm = env.get_java_vm()?;
        libwebrtc::android::initialize_android(&vm);
        phone::set(Box::new(App { vm, phone: env.new_global_ref(phone)? }));
        let host = Host::open(&dir)?;
        // Android has no hostname of its own to start from.
        if host.store.name() == "localhost" {
            host.store.set_name(&name)?;
        }
        let runtime = tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build()?;
        let serving = host.clone();
        runtime.spawn(async move {
            if let Err(e) = server::serve(serving).await {
                tracing::error!("{e:#}");
            }
        });
        let _ = RUNNING.set(Running { host, runtime });
    }
    Ok(RUNNING.get().context("starting")?.host.store.admin_token())
}

#[unsafe(no_mangle)]
extern "system" fn Java_com_srihari_tandem_app_Native_start(mut env: JNIEnv, _: JClass, dir: JString, name: JString, phone: JObject) -> jstring {
    match start(&mut env, &dir, &name, &phone).and_then(|token| Ok(env.new_string(token)?.into_raw())) {
        Ok(token) => token,
        Err(e) => {
            let _ = env.throw_new("java/lang/IllegalStateException", format!("{e:#}"));
            std::ptr::null_mut()
        }
    }
}

/// Permissions or the shape of the screen changed: tell everyone who is looking.
#[unsafe(no_mangle)]
extern "system" fn Java_com_srihari_tandem_app_Native_changed(_: JNIEnv, _: JClass) {
    if let Some(r) = RUNNING.get() {
        let _inside = r.runtime.enter();
        r.host.touch();
    }
}

/// Ends every session now. New ones are refused while the screen is not shared.
#[unsafe(no_mangle)]
extern "system" fn Java_com_srihari_tandem_app_Native_disconnect(_: JNIEnv, _: JClass) {
    if let Some(r) = RUNNING.get() {
        r.host.disconnect(None);
    }
}

/// The names of devices looking at this phone, for the notification.
#[unsafe(no_mangle)]
extern "system" fn Java_com_srihari_tandem_app_Native_viewers(env: JNIEnv, _: JClass) -> jstring {
    let names: Vec<String> = RUNNING.get().map(|r| r.host.sessions().into_iter().filter(|s| s.viewing).map(|s| s.name).collect()).unwrap_or_default();
    env.new_string(names.join(", ")).map(|s| s.into_raw()).unwrap_or(std::ptr::null_mut())
}

#[unsafe(no_mangle)]
extern "system" fn Java_com_srihari_tandem_app_Native_frame(env: JNIEnv, _: JClass, buffer: JByteBuffer, stride: jint, width: jint, height: jint) {
    let (Ok(address), Ok(length)) = (env.get_direct_buffer_address(&buffer), env.get_direct_buffer_capacity(&buffer)) else { return };
    // The app keeps the image open until this returns, so the memory stays put.
    let rgba = unsafe { std::slice::from_raw_parts(address, length) };
    if let Err(e) = phone::frame(rgba, stride.max(0) as u32, width.max(0) as u32, height.max(0) as u32) {
        tracing::warn!("{e:#}");
    }
}
