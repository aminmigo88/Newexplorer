//! Native Windows window hosting the existing authenticated, loopback-only UI.
//! The tray remains the owner of the server; closing the window hides it so
//! active uploads and downloads are not terminated by a window close.
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use tao::{
    dpi::LogicalSize,
    event::{Event, WindowEvent},
    event_loop::{ControlFlow, EventLoopBuilder, EventLoopProxy},
    platform::windows::{EventLoopBuilderExtWindows, IconExtWindows},
    window::{Icon, WindowBuilder},
};
use wry::{WebContext, WebViewBuilder};

static STARTING: AtomicBool = AtomicBool::new(false);
static PROXY: Mutex<Option<EventLoopProxy<()>>> = Mutex::new(None);

#[link(name = "user32")]
extern "system" {
    fn MessageBoxW(hwnd: isize, text: *const u16, caption: *const u16, flags: u32) -> i32;
}

fn show_error(message: &str) {
    let text: Vec<u16> = message.encode_utf16().chain(Some(0)).collect();
    let title: Vec<u16> = "NewExplorer Companion".encode_utf16().chain(Some(0)).collect();
    unsafe { MessageBoxW(0, text.as_ptr(), title.as_ptr(), 0x10); }
}

pub fn show(url: &str) {
    if let Some(proxy) = PROXY.lock().unwrap().as_ref() {
        if proxy.send_event(()).is_ok() { return; }
    }
    if STARTING.swap(true, Ordering::AcqRel) { return; }
    let url = url.to_owned();
    std::thread::spawn(move || {
        let event_loop = EventLoopBuilder::<()>::with_user_event()
            .with_any_thread(true)
            .build();
        let window = match WindowBuilder::new()
            .with_title("NewExplorer Companion")
            .with_inner_size(LogicalSize::new(1060.0, 660.0))
            .with_min_inner_size(LogicalSize::new(640.0, 440.0))
            // The NewExplorer icon from the .exe's resources (build.rs); Windows' default if it's missing.
            .with_window_icon(Icon::from_resource(1, None).ok())
            .build(&event_loop) {
            Ok(window) => window,
            Err(error) => {
                show_error(&format!("Could not create the desktop window: {error}"));
                STARTING.store(false, Ordering::Release);
                return;
            }
        };
        let origin = url.trim_end_matches('/').to_owned();
        let prefix = format!("{origin}/");
        let blob_prefix = format!("blob:{prefix}");
        // WebView2 keeps its data in the user's own app data folder, so the .exe also runs from a read-only folder.
        let mut context = WebContext::new(webview_data_folder());
        let view = match WebViewBuilder::with_web_context(&mut context)
            .with_url(&url)
            .with_navigation_handler(move |target| {
                target == origin || target.starts_with(&prefix) || target.starts_with(&blob_prefix)
            })
            .build(&window) {
            Ok(view) => view,
            Err(error) => {
                show_error(&format!("Could not initialize the desktop interface. Install or repair Microsoft Edge WebView2 Runtime.\n\n{error}"));
                STARTING.store(false, Ordering::Release);
                return;
            }
        };
        *PROXY.lock().unwrap() = Some(event_loop.create_proxy());
        STARTING.store(false, Ordering::Release);
        event_loop.run(move |event, _, flow| {
            // Keep the WebView and its data folder alive until the tray process exits.
            let _keep_alive = (&view, &context);
            *flow = ControlFlow::Wait;
            match event {
                Event::UserEvent(()) => {
                    window.set_visible(true);
                    window.set_minimized(false);
                    window.set_focus();
                }
                Event::WindowEvent { event: WindowEvent::CloseRequested, .. } => {
                    window.set_visible(false);
                }
                _ => {}
            }
        });
    });
}

/// %LOCALAPPDATA%\NewExplorer Companion\WebView2, or WebView2's own default when LOCALAPPDATA isn't set.
fn webview_data_folder() -> Option<std::path::PathBuf> {
    let base = std::env::var_os("LOCALAPPDATA").filter(|value| !value.is_empty())?;
    let folder = std::path::PathBuf::from(base).join("NewExplorer Companion").join("WebView2");
    std::fs::create_dir_all(&folder).ok()?;
    Some(folder)
}
