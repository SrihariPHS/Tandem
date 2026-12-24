//! ScreenCaptureKit. The GPU scales and converts each frame, and the same
//! buffer goes to VideoToolbox without a copy.

use super::{Display, Limits, Pump};
use anyhow::{Context, Result, anyhow};
use block2::RcBlock;
use dispatch2::DispatchQueue;
use libwebrtc::video_frame::native::NativeBuffer;
use objc2::{AnyThread, DefinedClass, define_class, msg_send, rc::Retained, runtime::ProtocolObject};
use objc2_core_foundation::{CFArray, CFDictionary, CFRetained, CFString, CFType, CGRect};
use objc2_core_video::{CVPixelBufferGetHeight, CVPixelBufferGetWidth};
use objc2_core_graphics::{
    CGDisplayBounds, CGDisplayPixelsWide, CGGetActiveDisplayList, CGMainDisplayID, CGPreflightScreenCaptureAccess,
    CGRequestScreenCaptureAccess, CGDisplayCopyDisplayMode, CGDisplayMode, CGWindowListCopyWindowInfo, CGWindowListOption, kCGWindowOwnerName, CGRectMakeWithDictionaryRepresentation,
};
use objc2_core_media::{CMSampleBuffer, CMTime, CMTimeFlags};
use objc2_foundation::{NSArray, NSError, NSObject, NSObjectProtocol};
use objc2_screen_capture_kit::{
    SCContentFilter, SCShareableContent, SCStream, SCStreamConfiguration, SCStreamDelegate, SCStreamOutput, SCStreamOutputType, SCStreamFrameInfoDirtyRects,
};
use std::{
    sync::{Arc, mpsc},
    time::Duration,
};

const NV12_VIDEO_RANGE: u32 = u32::from_be_bytes(*b"420v");

pub fn allowed() -> bool {
    CGPreflightScreenCaptureAccess()
}

/// macOS shows its own prompt once ever, so open the setting as well.
pub fn ask() {
    if !CGRequestScreenCaptureAccess() {
        open_privacy("Privacy_ScreenCapture", allowed);
    }
}

/// macOS asks in a window of its own, once. Settings would open on top of that and hide it,
/// so they open only when macOS stays silent, which is what it does after a no.
pub fn open_privacy(pane: &'static str, allowed: fn() -> bool) {
    std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(1200));
        if !allowed() && !system_is_asking() {
            let _ = std::process::Command::new("/usr/bin/open").arg(format!("x-apple.systempreferences:com.apple.preference.security?{pane}")).spawn();
        }
    });
}

fn system_is_asking() -> bool {
    let Some(windows) = CGWindowListCopyWindowInfo(CGWindowListOption::OptionOnScreenOnly, 0) else { return false };
    // SAFETY: documented to be an array of dictionaries with string keys.
    let windows = unsafe { CFRetained::cast_unchecked::<CFArray<CFDictionary<CFString, CFType>>>(windows) };
    windows.iter().any(|w| {
        w.get(unsafe { kCGWindowOwnerName }).and_then(|n| n.downcast::<CFString>().ok()).is_some_and(|n| n.to_string() == "universalAccessAuthWarn")
    })
}

pub fn displays() -> Vec<Display> {
    let mut ids = [0u32; 16];
    let mut count = 0u32;
    unsafe { CGGetActiveDisplayList(16, ids.as_mut_ptr(), &mut count) };
    let main = CGMainDisplayID();
    ids[..count as usize]
        .iter()
        .enumerate()
        .map(|(i, &id)| {
            let b = CGDisplayBounds(id);
            Display {
                id,
                name: if id == main { "Main display".into() } else { format!("Display {}", i + 1) },
                x: b.origin.x as i32,
                y: b.origin.y as i32,
                width: b.size.width as u32,
                height: b.size.height as u32,
                primary: id == main,
            }
        })
        .collect()
}

fn pixels(id: u32) -> (u32, u32) {
    let mode = CGDisplayCopyDisplayMode(id);
    let (w, h) = (CGDisplayMode::pixel_width(mode.as_deref()), CGDisplayMode::pixel_height(mode.as_deref()));
    if w > 0 && h > 0 {
        return (w as u32, h as u32);
    }
    let b = CGDisplayBounds(id);
    (CGDisplayPixelsWide(id) as u32, b.size.height as u32)
}

struct Ivars {
    pump: Arc<Pump>,
}

define_class!(
    #[unsafe(super(NSObject))]
    #[ivars = Ivars]
    struct Output;

    unsafe impl NSObjectProtocol for Output {}

    unsafe impl SCStreamOutput for Output {
        #[unsafe(method(stream:didOutputSampleBuffer:ofType:))]
        unsafe fn did_output(&self, _stream: &SCStream, sample: &CMSampleBuffer, kind: SCStreamOutputType) {
            if kind != SCStreamOutputType::Screen {
                return;
            }
            // Idle and blank callbacks carry no image: nothing changed.
            let Some(image) = (unsafe { sample.image_buffer() }) else { return };
            // from_cv_pixel_buffer takes over the reference we hold here.
            let raw = CFRetained::into_raw(image).as_ptr().cast();
            let buffer = unsafe { NativeBuffer::from_cv_pixel_buffer(raw) };
            self.ivars().pump.push(Box::new(buffer), changed(sample).unwrap_or(1.0));
        }
    }

    unsafe impl SCStreamDelegate for Output {
        #[unsafe(method(stream:didStopWithError:))]
        unsafe fn did_stop(&self, _stream: &SCStream, error: &NSError) {
            tracing::warn!("screen capture stopped: {}", error.localizedDescription());
        }
    }
);

impl Output {
    fn new(pump: Arc<Pump>) -> Retained<Self> {
        let this = Self::alloc().set_ivars(Ivars { pump });
        unsafe { msg_send![super(this), init] }
    }
}

pub struct Capture {
    stream: Retained<SCStream>,
    display: u32,
    _output: Retained<Output>,
}

// SCStream does its own locking and may be used from any thread.
unsafe impl Send for Capture {}
unsafe impl Sync for Capture {}

fn wait<T>(rx: mpsc::Receiver<Result<T, String>>) -> Result<T> {
    rx.recv_timeout(Duration::from_secs(5)).context("macOS did not start screen capture in time")?.map_err(|e| anyhow!(e))
}

fn describe(error: *mut NSError) -> String {
    unsafe { error.as_ref() }.map(|e| e.localizedDescription().to_string()).unwrap_or_else(|| "unknown error".into())
}

/// The share of the picture macOS says is new. Overlaps count twice, which errs towards smoothness.
fn changed(sample: &CMSampleBuffer) -> Option<f64> {
    // SAFETY: documented to be an array of dictionaries, with rectangles as dictionaries under this key.
    unsafe {
        let notes = CFRetained::cast_unchecked::<CFArray<CFDictionary<CFString, CFType>>>(sample.sample_attachments_array(false)?);
        // NSString and CFString are one and the same object.
        let key = &*std::ptr::from_ref(SCStreamFrameInfoDirtyRects).cast::<CFString>();
        let rects = CFRetained::cast_unchecked::<CFArray<CFDictionary>>(notes.get(0)?.get(key)?.downcast::<CFArray>().ok()?);
        let mut area = 0.0;
        for r in rects.iter() {
            let mut rect = CGRect::default();
            if !CGRectMakeWithDictionaryRepresentation(Some(&r), &mut rect) {
                return None;
            }
            area += rect.size.width * rect.size.height;
        }
        let image = sample.image_buffer()?;
        Some(area / (CVPixelBufferGetWidth(&image) * CVPixelBufferGetHeight(&image)).max(1) as f64)
    }
}

fn configuration(display: u32, limits: Limits) -> Retained<SCStreamConfiguration> {
    let (pw, ph) = pixels(display);
    let (w, h) = limits.fit(pw, ph);
    let c = unsafe { SCStreamConfiguration::new() };
    unsafe {
        c.setWidth(w as usize);
        c.setHeight(h as usize);
        c.setPixelFormat(NV12_VIDEO_RANGE);
        c.setShowsCursor(true);
        c.setQueueDepth(5);
        c.setMinimumFrameInterval(CMTime { value: 1, timescale: limits.fps.max(1) as i32, flags: CMTimeFlags::Valid, epoch: 0 });
    }
    c
}

impl Capture {
    pub fn start(display: u32, limits: Limits, pump: Arc<Pump>) -> Result<Self> {
        struct Content(Retained<SCShareableContent>);
        unsafe impl Send for Content {}

        let (tx, rx) = mpsc::channel();
        let block = RcBlock::new(move |content: *mut SCShareableContent, error: *mut NSError| {
            let _ = tx.send(unsafe { Retained::retain(content) }.map(Content).ok_or_else(|| describe(error)));
        });
        unsafe { SCShareableContent::getShareableContentWithCompletionHandler(&block) };
        let content = wait(rx)?;
        let shown = unsafe { content.0.displays() };
        let target = shown.iter().find(|d| unsafe { d.displayID() } == display).context("That display is no longer connected")?;

        let filter = unsafe {
            SCContentFilter::initWithDisplay_excludingWindows(SCContentFilter::alloc(), &target, &NSArray::new())
        };
        let output = Output::new(pump);
        let stream = unsafe {
            SCStream::initWithFilter_configuration_delegate(
                SCStream::alloc(),
                &filter,
                &configuration(display, limits),
                Some(ProtocolObject::from_ref(&*output)),
            )
        };
        let queue = DispatchQueue::new("tandem.capture", None);
        unsafe {
            stream.addStreamOutput_type_sampleHandlerQueue_error(ProtocolObject::from_ref(&*output), SCStreamOutputType::Screen, Some(&queue))
        }
        .map_err(|e| anyhow!(e.localizedDescription().to_string()))?;

        let (tx, rx) = mpsc::channel();
        let block = RcBlock::new(move |error: *mut NSError| {
            let _ = tx.send(if error.is_null() { Ok(()) } else { Err(describe(error)) });
        });
        unsafe { stream.startCaptureWithCompletionHandler(Some(&block)) };
        wait(rx)?;
        Ok(Self { stream, display, _output: output })
    }

    /// Changes size or rate without restarting the stream.
    pub fn set_limits(&self, limits: Limits) {
        unsafe { self.stream.updateConfiguration_completionHandler(&configuration(self.display, limits), None) };
    }
}

impl Drop for Capture {
    fn drop(&mut self) {
        unsafe { self.stream.stopCaptureWithCompletionHandler(None) };
    }
}
