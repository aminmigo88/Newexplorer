//! Native Windows system tray icon, desktop window launcher, and console detacher .
//! On non-Windows platforms, compiles as lightweight no-op stubs.

use std::sync::atomic::AtomicBool;
use std::sync::Arc;

#[cfg(windows)]
mod win {
    use super::*;
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use std::ptr;
    use std::sync::atomic::{AtomicIsize, Ordering};
    use std::sync::OnceLock;

    use crate::config::{is_autostart_enabled, set_autostart_enabled};

    type Hwnd = isize;
    type Hinstance = isize;
    type Hicon = isize;
    type Hmenu = isize;
    type Wparam = usize;
    type Lparam = isize;
    type Lresult = isize;

    const WM_DESTROY: u32 = 0x0002;
    const WM_COMMAND: u32 = 0x0111;
    const WM_APP: u32 = 0x8000;
    const WM_TRAYICON: u32 = WM_APP + 1;
    const WM_LBUTTONUP: isize = 0x0202;
    const WM_LBUTTONDBLCLK: isize = 0x0203;
    const WM_RBUTTONUP: isize = 0x0205;

    const NIM_ADD: u32 = 0x0000_0000;
    const NIM_DELETE: u32 = 0x0000_0002;
    const NIF_MESSAGE: u32 = 0x0000_0001;
    const NIF_ICON: u32 = 0x0000_0002;
    const NIF_TIP: u32 = 0x0000_0004;

    const MF_STRING: u32 = 0x0000_0000;
    const MF_CHECKED: u32 = 0x0000_0008;
    const MF_SEPARATOR: u32 = 0x0000_0800;
    const TPM_BOTTOMALIGN: u32 = 0x0020;
    const TPM_LEFTALIGN: u32 = 0x0000;

    const IDI_APPLICATION: *const u16 = 32512 as *const u16;
    // The NewExplorer icon that build.rs puts into the .exe (assets/companion.rc).
    const APP_ICON: *const u16 = 1 as *const u16;
    const IMAGE_ICON: u32 = 1;
    const SM_CXICON: i32 = 11;
    const SM_CYICON: i32 = 12;
    const SM_CXSMICON: i32 = 49;
    const SM_CYSMICON: i32 = 50;

    /// The app icon at the system's large or small size, or Windows' generic icon if the resource is missing.
    unsafe fn app_icon(instance: Hinstance, small: bool) -> Hicon {
        let (cx, cy) = if small { (SM_CXSMICON, SM_CYSMICON) } else { (SM_CXICON, SM_CYICON) };
        let icon = LoadImageW(instance, APP_ICON, IMAGE_ICON, GetSystemMetrics(cx), GetSystemMetrics(cy), 0);
        if icon != 0 { icon as Hicon } else { LoadIconW(0, IDI_APPLICATION) }
    }

    const CMD_OPEN: usize = 1001;
    const CMD_AUTOSTART: usize = 1002;
    const CMD_QUIT: usize = 1003;

    #[repr(C)]
    struct Point {
        x: i32,
        y: i32,
    }

    #[repr(C)]
    struct Msg {
        hwnd: Hwnd,
        message: u32,
        wparam: Wparam,
        lparam: Lparam,
        time: u32,
        pt: Point,
        lprivate: u32,
    }

    #[repr(C)]
    struct WndClassW {
        style: u32,
        lpfn_wnd_proc: unsafe extern "system" fn(Hwnd, u32, Wparam, Lparam) -> Lresult,
        cb_cls_extra: i32,
        cb_wnd_extra: i32,
        h_instance: Hinstance,
        h_icon: Hicon,
        h_cursor: isize,
        hbr_background: isize,
        lpsz_menu_name: *const u16,
        lpsz_class_name: *const u16,
    }

    #[repr(C)]
    struct NotifyIconDataW {
        cb_size: u32,
        hwnd: Hwnd,
        u_id: u32,
        u_flags: u32,
        u_callback_message: u32,
        h_icon: Hicon,
        sz_tip: [u16; 128],
        dw_state: u32,
        dw_state_mask: u32,
        sz_info: [u16; 256],
        u_timeout_or_version: u32,
        sz_info_title: [u16; 64],
        dw_info_flags: u32,
        guid_item: [u8; 16],
        h_balloon_icon: Hicon,
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn GetModuleHandleW(name: *const u16) -> Hinstance;
        fn GetConsoleProcessList(list: *mut u32, count: u32) -> u32;
        fn FreeConsole() -> i32;
    }

    #[link(name = "user32")]
    extern "system" {
        fn RegisterClassW(wc: *const WndClassW) -> u16;
        fn FindWindowW(class_name: *const u16, title: *const u16) -> Hwnd;
        fn CreateWindowExW(
            ex_style: u32,
            class_name: *const u16,
            window_name: *const u16,
            style: u32,
            x: i32,
            y: i32,
            w: i32,
            h: i32,
            parent: Hwnd,
            menu: Hmenu,
            instance: Hinstance,
            param: *const u8,
        ) -> Hwnd;
        fn DefWindowProcW(hwnd: Hwnd, msg: u32, wp: Wparam, lp: Lparam) -> Lresult;
        fn GetMessageW(msg: *mut Msg, hwnd: Hwnd, min: u32, max: u32) -> i32;
        fn TranslateMessage(msg: *const Msg) -> i32;
        fn DispatchMessageW(msg: *const Msg) -> Lresult;
        fn PostQuitMessage(exit_code: i32);
        fn DestroyWindow(hwnd: Hwnd) -> i32;
        fn LoadIconW(instance: Hinstance, name: *const u16) -> Hicon;
        fn LoadImageW(instance: Hinstance, name: *const u16, kind: u32, cx: i32, cy: i32, flags: u32) -> isize;
        fn GetSystemMetrics(index: i32) -> i32;
        fn CreatePopupMenu() -> Hmenu;
        fn AppendMenuW(menu: Hmenu, flags: u32, id: usize, text: *const u16) -> i32;
        fn TrackPopupMenu(
            menu: Hmenu,
            flags: u32,
            x: i32,
            y: i32,
            reserved: i32,
            hwnd: Hwnd,
            rect: *const u8,
        ) -> i32;
        fn DestroyMenu(menu: Hmenu) -> i32;
        fn GetCursorPos(pt: *mut Point) -> i32;
        fn SetForegroundWindow(hwnd: Hwnd) -> i32;
        fn PostMessageW(hwnd: Hwnd, msg: u32, wp: Wparam, lp: Lparam) -> i32;
    }

    #[link(name = "shell32")]
    extern "system" {
        fn Shell_NotifyIconW(message: u32, data: *const NotifyIconDataW) -> i32;
    }

    struct TrayContext {
        ui_url: String,
        shutdown: Arc<AtomicBool>,
    }

    static TRAY_CTX: OnceLock<TrayContext> = OnceLock::new();
    static TRAY_HWND: AtomicIsize = AtomicIsize::new(0);

    /// Quit the tray loop from another thread (after a self-update started the new Companion).
    pub fn request_exit() {
        let hwnd = TRAY_HWND.load(Ordering::SeqCst);
        if hwnd != 0 {
            unsafe {
                PostMessageW(hwnd, WM_COMMAND, CMD_QUIT, 0);
            }
        }
    }

    fn to_wide(s: &str) -> Vec<u16> {
        OsStr::new(s).encode_wide().chain(std::iter::once(0)).collect()
    }

    pub fn detach_console_if_owned() {
        let mut pids = [0u32; 4];
        let count = unsafe { GetConsoleProcessList(pids.as_mut_ptr(), pids.len() as u32) };
        // When launched by double-clicking in Explorer or from Windows Startup, we are the only
        // process attached to this console window -> free it so no black CMD box stays on screen.
        if count <= 1 {
            unsafe {
                FreeConsole();
            }
        }
    }

    /// Opens the native NewExplorer Companion window that the installer puts beside this engine, or the
    /// built-in web window when it isn't there (the portable .exe on its own).
    pub fn open_dashboard(url: &str) {
        if let Some(app) = native_app_path() {
            if std::process::Command::new(&app).arg("--ui-url").arg(url).spawn().is_ok() {
                return;
            }
        }
        crate::desktop_window::show(url);
    }

    fn native_app_path() -> Option<std::path::PathBuf> {
        let exe = std::env::current_exe().ok()?;
        let app = exe.parent()?.join("NewExplorerCompanion.exe");
        app.is_file().then_some(app)
    }

    // The first process owns the native window and USB server. A second launch
    // asks its tray message loop to show the existing window.
    pub fn show_existing_dashboard() {
        let class = to_wide("NewExplorerCompanionTrayClass");
        for _ in 0..20 {
            let hwnd = unsafe { FindWindowW(class.as_ptr(), ptr::null()) };
            if hwnd != 0 {
                unsafe { PostMessageW(hwnd, WM_COMMAND, CMD_OPEN, 0); }
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(100));
        }
    }

    unsafe extern "system" fn wnd_proc(
        hwnd: Hwnd,
        msg: u32,
        wp: Wparam,
        lp: Lparam,
    ) -> Lresult {
        match msg {
            WM_TRAYICON => {
                if lp == WM_LBUTTONUP || lp == WM_LBUTTONDBLCLK {
                    if let Some(ctx) = TRAY_CTX.get() {
                        open_dashboard(&ctx.ui_url);
                    }
                } else if lp == WM_RBUTTONUP {
                    let menu = CreatePopupMenu();
                    if menu != 0 {
                        let open_txt = to_wide("Open NewExplorer");
                        let auto_txt = to_wide("Start automatically with Windows");
                        let quit_txt = to_wide("Quit NewExplorer Companion");
                        AppendMenuW(menu, MF_STRING, CMD_OPEN, open_txt.as_ptr());
                        let auto_flags = if is_autostart_enabled() {
                            MF_STRING | MF_CHECKED
                        } else {
                            MF_STRING
                        };
                        AppendMenuW(menu, auto_flags, CMD_AUTOSTART, auto_txt.as_ptr());
                        AppendMenuW(menu, MF_SEPARATOR, 0, ptr::null());
                        AppendMenuW(menu, MF_STRING, CMD_QUIT, quit_txt.as_ptr());

                        let mut pt = Point { x: 0, y: 0 };
                        GetCursorPos(&mut pt);
                        SetForegroundWindow(hwnd);
                        TrackPopupMenu(
                            menu,
                            TPM_LEFTALIGN | TPM_BOTTOMALIGN,
                            pt.x,
                            pt.y,
                            0,
                            hwnd,
                            ptr::null(),
                        );
                        DestroyMenu(menu);
                    }
                }
                0
            }
            WM_COMMAND => {
                let cmd = wp & 0xFFFF;
                if let Some(ctx) = TRAY_CTX.get() {
                    match cmd {
                        CMD_OPEN => open_dashboard(&ctx.ui_url),
                        CMD_AUTOSTART => {
                            let next = !is_autostart_enabled();
                            let _ = set_autostart_enabled(next);
                        }
                        CMD_QUIT => {
                            ctx.shutdown.store(true, Ordering::SeqCst);
                            DestroyWindow(hwnd);
                        }
                        _ => {}
                    }
                }
                0
            }
            WM_DESTROY => {
                PostQuitMessage(0);
                0
            }
            _ => DefWindowProcW(hwnd, msg, wp, lp),
        }
    }

    pub fn run_tray_loop(ui_url: String, shutdown: Arc<AtomicBool>) {
        let _ = TRAY_CTX.set(TrayContext {
            ui_url,
            shutdown: shutdown.clone(),
        });
        unsafe {
            let hinst = GetModuleHandleW(ptr::null());
            let class_name = to_wide("NewExplorerCompanionTrayClass");
            let wc = WndClassW {
                style: 0,
                lpfn_wnd_proc: wnd_proc,
                cb_cls_extra: 0,
                cb_wnd_extra: 0,
                h_instance: hinst,
                h_icon: app_icon(hinst, false),
                h_cursor: 0,
                hbr_background: 0,
                lpsz_menu_name: ptr::null(),
                lpsz_class_name: class_name.as_ptr(),
            };
            RegisterClassW(&wc);
            let title = to_wide("NewExplorer Companion");
            let hwnd = CreateWindowExW(
                0,
                class_name.as_ptr(),
                title.as_ptr(),
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                hinst,
                ptr::null(),
            );
            if hwnd == 0 {
                return;
            }
            TRAY_HWND.store(hwnd, Ordering::SeqCst);

            let mut tip = [0u16; 128];
            let tip_wide = to_wide("NewExplorer Companion — USB & LAN Ready (click to open)");
            for (dst, src) in tip.iter_mut().zip(tip_wide.iter()) {
                *dst = *src;
            }
            let nid = NotifyIconDataW {
                cb_size: std::mem::size_of::<NotifyIconDataW>() as u32,
                hwnd,
                u_id: 1,
                u_flags: NIF_MESSAGE | NIF_ICON | NIF_TIP,
                u_callback_message: WM_TRAYICON,
                h_icon: app_icon(GetModuleHandleW(ptr::null()), true),
                sz_tip: tip,
                dw_state: 0,
                dw_state_mask: 0,
                sz_info: [0u16; 256],
                u_timeout_or_version: 0,
                sz_info_title: [0u16; 64],
                dw_info_flags: 0,
                guid_item: [0u8; 16],
                h_balloon_icon: 0,
            };
            Shell_NotifyIconW(NIM_ADD, &nid);

            let mut msg = Msg {
                hwnd: 0,
                message: 0,
                wparam: 0,
                lparam: 0,
                time: 0,
                pt: Point { x: 0, y: 0 },
                lprivate: 0,
            };
            while GetMessageW(&mut msg, 0, 0, 0) > 0 {
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
                if shutdown.load(Ordering::Relaxed) {
                    break;
                }
            }
            Shell_NotifyIconW(NIM_DELETE, &nid);
            TRAY_HWND.store(0, Ordering::SeqCst);
        }
    }
}

#[cfg(windows)]
pub use win::{detach_console_if_owned, open_dashboard, request_exit, run_tray_loop, show_existing_dashboard};

#[cfg(not(windows))]
pub fn request_exit() {}

#[cfg(not(windows))]
pub fn detach_console_if_owned() {}

#[cfg(not(windows))]
pub fn open_dashboard(_url: &str) {}

#[cfg(not(windows))]
pub fn show_existing_dashboard() {}

#[cfg(not(windows))]
pub fn run_tray_loop(_ui_url: String, shutdown: Arc<AtomicBool>) {
    use std::sync::atomic::Ordering;
    use std::thread;
    use std::time::Duration;
    while !shutdown.load(Ordering::Relaxed) {
        thread::sleep(Duration::from_millis(250));
    }
}
