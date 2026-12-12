// The window: a borderless one that covers its monitor exactly, with this
// computer's mouse and keyboard going to the Mac while it has the focus.
// Everything here runs on the main thread; the picture is drawn by the
// network thread (see video.rs).

mod video;

use crate::cursor;
use crate::keymap::{self, mac_keycode};
use crate::session::{self, emit, log, Capabilities, Config, CursorUpdate, Outcome, Shared, Sink};
use serde_json::json;
use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::ffi::c_void;
use std::sync::atomic::Ordering::Relaxed;
use std::sync::{Arc, Mutex};
use video::Video;
use windows::core::w;
use windows::Win32::Foundation::{HANDLE, HWND, LPARAM, LRESULT, POINT, RECT, WPARAM};
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::Media::timeBeginPeriod;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::HiDpi::{SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2};
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::WindowsAndMessaging::*;

const WM_MOUSELEAVE: u32 = 0x02A3;
const WM_CURSOR_CHANGED: u32 = WM_APP + 1;
const WM_SESSION_OVER: u32 = WM_APP + 2;
const MOVE_INTERVAL_MS: f64 = 4.0; // up to 250 pointer updates per second, as the web viewer

/// The newest cursor from the host, waiting for the main thread.
static CURSOR_SLOT: Mutex<Option<CursorUpdate>> = Mutex::new(None);
static OUTCOME: Mutex<Option<Outcome>> = Mutex::new(None);

struct State {
    shared: Arc<Shared>,
    video: Arc<Mutex<Video>>,
    size: (i32, i32),
    hook: Option<HHOOK>,
    buttons: u32,
    pending_move: Option<(f64, f64)>,
    last_move_sent: f64,
    /// Keys held, by the Mac keycode of the physical key (before any swap).
    keys_down: HashSet<u16>,
    alt_tab: bool,
    cursors: HashMap<String, Option<HCURSOR>>,
    /// The Mac's cursor shape (None: a shape with nothing to see).
    cursor: Option<HCURSOR>,
    arrow: HCURSOR,
    // The Mac hides its pointer while typing and during films, and expects
    // hand movement to bring it back. It does not always notice ours, so the
    // pointer here is only ever hidden until this computer's own mouse moves.
    host_hidden: bool,
    pointer_hidden: bool,
    pointer_at: (i32, i32),
    hidden_at: (i32, i32),
    watching_leave: bool,
    dwell_drawn: bool,
    last_dwell_draw: f64,
}

thread_local! {
    static STATE: RefCell<Option<State>> = const { RefCell::new(None) };
}

/// Runs `f` on the window's state. Returns None when the state is in use
/// further up the stack (a call that sent this window a message).
fn with_state<R>(f: impl FnOnce(&mut State) -> R) -> Option<R> {
    STATE.with(|cell| cell.try_borrow_mut().ok().and_then(|mut state| state.as_mut().map(f)))
}

struct WindowSink {
    video: Arc<Mutex<Video>>,
    hwnd: isize,
}

impl WindowSink {
    fn post(&self, message: u32) {
        unsafe { let _ = PostMessageW(HWND(self.hwnd as *mut c_void), message, WPARAM(0), LPARAM(0)); }
    }
}

impl Sink for WindowSink {
    fn frame(&mut self, data: &[u8]) -> Result<bool, String> { self.video.lock().unwrap().frame(data) }
    fn reset(&mut self) { self.video.lock().unwrap().reset(); }
    fn cursor(&mut self, update: CursorUpdate) {
        *CURSOR_SLOT.lock().unwrap() = Some(update);
        self.post(WM_CURSOR_CHANGED);
    }
    fn cursor_mode(&mut self) { self.post(WM_CURSOR_CHANGED); }
    fn capabilities(&self) -> Capabilities { self.video.lock().unwrap().capabilities() }
}

// ---------------------------------------------------------------------------
// Cursor

unsafe fn create_cursor(image: &cursor::CursorImage) -> Option<HCURSOR> {
    // A bitmap without any alpha would be read as fully opaque.
    if image.bgra.chunks_exact(4).all(|p| p[3] == 0) { return None; }
    let info = BITMAPINFO {
        bmiHeader: BITMAPINFOHEADER {
            biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: image.width as i32,
            biHeight: -(image.height as i32), // top row first
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB.0,
            ..Default::default()
        },
        ..Default::default()
    };
    let mut bits: *mut c_void = std::ptr::null_mut();
    let colour = CreateDIBSection(None, &info, DIB_RGB_COLORS, &mut bits, HANDLE::default(), 0).ok()?;
    if bits.is_null() { let _ = DeleteObject(colour); return None; }
    std::ptr::copy_nonoverlapping(image.bgra.as_ptr(), bits as *mut u8, image.bgra.len());
    let mask = CreateBitmap(image.width as i32, image.height as i32, 1, 1, None);
    let icon = ICONINFO {
        fIcon: false.into(),
        xHotspot: image.hot_x,
        yHotspot: image.hot_y,
        hbmMask: mask,
        hbmColor: colour,
    };
    let created = CreateIconIndirect(&icon).ok();
    let _ = DeleteObject(colour);
    let _ = DeleteObject(mask);
    created.map(|icon| HCURSOR(icon.0))
}

impl State {
    /// The cursor this window shows right now (None: no cursor at all).
    fn effective_cursor(&self) -> Option<HCURSOR> {
        if self.shared.cursor_in_video.load(Relaxed) { return None; }
        if !self.shared.config.input { return Some(self.arrow); }
        if self.pointer_hidden { None } else { self.cursor }
    }

    fn take_cursor_update(&mut self) {
        let Some(update) = CURSOR_SLOT.lock().unwrap().take() else { return };
        if update.hidden && !self.host_hidden {
            self.pointer_hidden = true;
            self.hidden_at = self.pointer_at;
        } else if !update.hidden {
            self.pointer_hidden = false;
        }
        self.host_hidden = update.hidden;
        let Some(shape) = update.image else { return };
        if let Some(known) = self.cursors.get(&shape.png) {
            self.cursor = *known;
            return;
        }
        let scale = f32::from_bits(self.shared.picture_scale.load(Relaxed)) as f64;
        let made = cursor::build(&shape.png, shape.width, shape.height, shape.hot_x, shape.hot_y, scale)
            .and_then(|image| unsafe { create_cursor(&image) });
        if self.cursors.len() > 64 {
            for (_, old) in self.cursors.drain() {
                if let Some(old) = old { unsafe { let _ = DestroyCursor(old); } }
            }
        }
        self.cursors.insert(shape.png, made);
        self.cursor = made;
    }

    /// The user's own hand moved or clicked: the pointer is back. Returns
    /// true if that changed what the window shows.
    fn reveal_pointer(&mut self) -> bool {
        std::mem::replace(&mut self.pointer_hidden, false)
    }

    // -----------------------------------------------------------------------
    // Mouse

    fn position(&self, x: i32, y: i32) -> (f64, f64) {
        // While a button is held the pointer may leave this monitor (dragging
        // a window to the next one); the host's displays are arranged like
        // ours, so the position simply continues past the edge.
        let limit = if self.buttons != 0 { 4.0 } else { 0.0 };
        let clamp = |v: f64| v.max(-limit).min(1.0 + limit - 0.0001);
        (clamp(x as f64 / self.size.0 as f64), clamp(y as f64 / self.size.1 as f64))
    }

    fn flush_move(&mut self) {
        if let Some((x, y)) = self.pending_move.take() {
            self.shared.send(&format!("{{\"t\":\"mm\",\"d\":{},\"x\":{x:.6},\"y\":{y:.6}}}", self.shared.config.display));
            self.last_move_sent = self.shared.now_ms();
        }
    }

    /// Returns true when the pointer has to be shown again.
    fn mouse_move(&mut self, x: i32, y: i32) -> bool {
        self.pointer_at = (x, y);
        let moved = (x - self.hidden_at.0).abs() + (y - self.hidden_at.1).abs() > 3;
        let reveal = self.pointer_hidden && moved && self.reveal_pointer();
        self.pending_move = Some(self.position(x, y));
        if self.shared.now_ms() - self.last_move_sent >= MOVE_INTERVAL_MS { self.flush_move(); }
        self.track_top_edge(y);
        reveal
    }

    fn button(&mut self, button: u32, down: bool, x: i32, y: i32) {
        let display = self.shared.config.display;
        if down {
            self.pending_move = None;
            self.buttons |= 1 << button;
            let (px, py) = self.position(x, y);
            self.shared.send(&format!("{{\"t\":\"md\",\"b\":{button},\"d\":{display},\"x\":{px:.6},\"y\":{py:.6}}}"));
        } else {
            let (px, py) = self.position(x, y);
            self.buttons &= !(1 << button);
            self.shared.send(&format!("{{\"t\":\"mu\",\"b\":{button},\"d\":{display},\"x\":{px:.6},\"y\":{py:.6}}}"));
        }
    }

    fn wheel(&mut self, delta: i16, horizontal: bool) {
        // One notch is 120 here and 100 pixels in the web viewer.
        let pixels = (delta as f64 * 100.0 / 120.0).round() as i32;
        let shift = self.keys_down.contains(&keymap::SHIFT_LEFT) || self.keys_down.contains(&keymap::SHIFT_RIGHT);
        let (dx, dy) = if horizontal { (pixels, 0) } else if shift { (-pixels, 0) } else { (0, -pixels) };
        self.shared.send(&format!("{{\"t\":\"sc\",\"dx\":{dx},\"dy\":{dy}}}"));
    }

    // -----------------------------------------------------------------------
    // The session bar: on the primary monitor, rest the pointer against the
    // very top edge for two seconds.

    fn cancel_dwell(&mut self) {
        self.shared.dwell_since.store(0, Relaxed);
    }

    fn track_top_edge(&mut self, y: i32) {
        if !self.shared.config.primary || self.shared.bar_open.load(Relaxed) { return; }
        if y > 1 || self.buttons != 0 { self.cancel_dwell(); return; }
        if self.shared.dwell_since.load(Relaxed) == 0 {
            self.shared.dwell_since.store(self.shared.now_ms().max(1.0) as u64, Relaxed);
        }
    }

    /// Draws the current picture again. This thread never waits for the one
    /// that shows the frames: if that one is busy, it is drawing anyway.
    fn redraw(&self) -> bool {
        match self.video.try_lock() {
            Ok(mut video) => { let _ = video.draw(); true }
            Err(_) => false,
        }
    }

    /// Called between messages: sends a held-back pointer position, and keeps
    /// the dwell line moving. Returns how long the loop may sleep (ms).
    fn tick(&mut self) -> u32 {
        let now = self.shared.now_ms();
        let mut sleep = u32::MAX;
        if self.pending_move.is_some() {
            let wait = MOVE_INTERVAL_MS - (now - self.last_move_sent);
            if wait <= 0.0 { self.flush_move(); } else { sleep = wait.ceil() as u32; }
        }
        let since = self.shared.dwell_since.load(Relaxed);
        if since != 0 {
            if now - since as f64 >= crate::DWELL_MS {
                self.cancel_dwell();
                self.shared.bar_open.store(true, Relaxed);
                emit(json!({ "ev": "bar" }));
            }
            // The line grows at about 120 steps a second, however often the
            // mouse reports in between.
            if now - self.last_dwell_draw >= 8.0 {
                self.last_dwell_draw = now;
                self.redraw();
                self.dwell_drawn = true;
            }
            sleep = sleep.min(8);
        } else if self.dwell_drawn {
            // Wipe the line.
            self.dwell_drawn = !self.redraw();
        }
        sleep
    }

    // -----------------------------------------------------------------------
    // Keyboard

    fn send_key(&self, down: bool, code: u16, repeat: bool) {
        if down { self.shared.send(&format!("{{\"t\":\"kd\",\"k\":{code},\"r\":{repeat}}}")); }
        else { self.shared.send(&format!("{{\"t\":\"ku\",\"k\":{code}}}")); }
    }

    fn remap(&self, code: u16) -> u16 {
        if self.shared.swap_ctrl_cmd.load(Relaxed) { keymap::swap_ctrl_cmd(code) } else { code }
    }

    /// One key event. Returns false for a key the Mac has no use for, which
    /// is then left to Windows.
    fn key(&mut self, scan: u32, extended: bool, vk: u32, up: bool) -> bool {
        // Windows sends a made-up left Ctrl ahead of AltGr; the Mac only
        // wants the right Option key that follows.
        if scan & 0x200 != 0 { return true; }
        let (mut scan, mut extended) = (scan & 0xff, extended);
        if scan == 0 {
            let mapped = unsafe { MapVirtualKeyW(vk, MAPVK_VK_TO_VSC_EX) };
            extended = mapped & 0xff00 == 0xe000;
            scan = mapped & 0xff;
        }
        let Some(code) = mac_keycode(scan, extended, vk) else { return false };
        let held = |keys: &HashSet<u16>, a: u16, b: u16| keys.contains(&a) || keys.contains(&b);

        if !up {
            let repeat = !self.keys_down.insert(code);
            let ctrl = held(&self.keys_down, keymap::CONTROL_LEFT, keymap::CONTROL_RIGHT);
            let shift = held(&self.keys_down, keymap::SHIFT_LEFT, keymap::SHIFT_RIGHT);
            let alt = held(&self.keys_down, keymap::ALT_LEFT, keymap::ALT_RIGHT);
            let meta = held(&self.keys_down, keymap::META_LEFT, keymap::META_RIGHT);
            // Always available, also while every key is captured: leave the session.
            if ctrl && shift && code == keymap::KEY_Q {
                emit(json!({ "ev": "disconnect" }));
                self.shared.close();
                return true;
            }
            if self.shared.bar_open.load(Relaxed) && code == keymap::ESCAPE {
                self.shared.bar_open.store(false, Relaxed);
                emit(json!({ "ev": "bar-close" }));
                return true;
            }
            // Alt+Tab becomes Command+Tab: the same gesture, the Mac's app switcher.
            if code == keymap::TAB && alt && !ctrl && !meta {
                if !self.alt_tab {
                    self.alt_tab = true;
                    self.send_key(false, keymap::ALT_LEFT, false);
                    self.send_key(false, keymap::ALT_RIGHT, false);
                    self.send_key(true, keymap::META_LEFT, false);
                }
                self.send_key(true, keymap::TAB, repeat);
                return true;
            }
            self.send_key(true, self.remap(code), repeat);
        } else {
            self.keys_down.remove(&code);
            if self.alt_tab && code == keymap::TAB { self.send_key(false, keymap::TAB, false); return true; }
            if self.alt_tab && (code == keymap::ALT_LEFT || code == keymap::ALT_RIGHT) {
                self.alt_tab = false;
                self.send_key(false, keymap::META_LEFT, false);
                return true;
            }
            self.send_key(false, self.remap(code), false);
        }
        true
    }

    /// Nothing may stay pressed on the Mac when this window loses the keyboard.
    fn release_everything(&mut self) {
        self.alt_tab = false;
        self.buttons = 0;
        self.keys_down.clear();
        self.shared.send("{\"t\":\"reset\"}");
    }
}

/// Sees every key before Windows does while this window has the focus, so
/// the Windows key, Alt+Tab and the like reach the Mac instead.
unsafe extern "system" fn keyboard_hook(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if code == HC_ACTION as i32 {
        let event = &*(lparam.0 as *const KBDLLHOOKSTRUCT);
        let up = event.flags.0 & LLKHF_UP.0 != 0;
        let extended = event.flags.0 & LLKHF_EXTENDED.0 != 0;
        let taken = with_state(|state| {
            state.hook.is_some() && state.key(event.scanCode, extended, event.vkCode, up)
        });
        if taken == Some(true) { return LRESULT(1); }
    }
    CallNextHookEx(None, code, wparam, lparam)
}

fn point(lparam: LPARAM) -> (i32, i32) {
    ((lparam.0 & 0xffff) as u16 as i16 as i32, ((lparam.0 >> 16) & 0xffff) as u16 as i16 as i32)
}

unsafe extern "system" fn window_proc(hwnd: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    match message {
        WM_SETCURSOR if (lparam.0 & 0xffff) as u32 == HTCLIENT => {
            if let Some(cursor) = with_state(|state| state.effective_cursor()) {
                SetCursor(cursor.unwrap_or_default());
                return LRESULT(1);
            }
        }
        WM_CURSOR_CHANGED => {
            let cursor = with_state(|state| { state.take_cursor_update(); state.effective_cursor() });
            // Change it at once if the pointer is over this window.
            let mut at = POINT::default();
            if let (Some(cursor), Ok(())) = (cursor, GetCursorPos(&mut at)) {
                if WindowFromPoint(at) == hwnd { SetCursor(cursor.unwrap_or_default()); }
            }
            return LRESULT(0);
        }
        WM_MOUSEMOVE => {
            let (x, y) = point(lparam);
            let result = with_state(|state| {
                let reveal = state.mouse_move(x, y);
                (!std::mem::replace(&mut state.watching_leave, true), reveal.then(|| state.effective_cursor()))
            });
            if let Some((_, Some(cursor))) = result { SetCursor(cursor.unwrap_or_default()); }
            if matches!(result, Some((true, _))) {
                let mut track = TRACKMOUSEEVENT {
                    cbSize: std::mem::size_of::<TRACKMOUSEEVENT>() as u32,
                    dwFlags: TME_LEAVE, hwndTrack: hwnd, dwHoverTime: 0,
                };
                let _ = TrackMouseEvent(&mut track);
            }
            return LRESULT(0);
        }
        WM_MOUSELEAVE => {
            with_state(|state| { state.watching_leave = false; state.cancel_dwell(); });
            return LRESULT(0);
        }
        WM_LBUTTONDOWN | WM_MBUTTONDOWN | WM_RBUTTONDOWN | WM_XBUTTONDOWN
        | WM_LBUTTONUP | WM_MBUTTONUP | WM_RBUTTONUP | WM_XBUTTONUP => {
            let down = matches!(message, WM_LBUTTONDOWN | WM_MBUTTONDOWN | WM_RBUTTONDOWN | WM_XBUTTONDOWN);
            // The numbers a web page uses: left, middle, right, back, forward.
            let button = match message {
                WM_LBUTTONDOWN | WM_LBUTTONUP => 0,
                WM_MBUTTONDOWN | WM_MBUTTONUP => 1,
                WM_RBUTTONDOWN | WM_RBUTTONUP => 2,
                _ => if (wparam.0 >> 16) & 0xffff == 2 { 4 } else { 3 },
            };
            let (x, y) = point(lparam);
            let result = with_state(|state| {
                let reveal = down && state.reveal_pointer();
                state.button(button, down, x, y);
                (state.buttons, reveal.then(|| state.effective_cursor()))
            });
            if let Some((_, Some(cursor))) = result { SetCursor(cursor.unwrap_or_default()); }
            let held = result.map(|r| r.0);
            if down { SetCapture(hwnd); } else if held == Some(0) { let _ = ReleaseCapture(); }
            return LRESULT(if button >= 3 { 1 } else { 0 });
        }
        WM_MOUSEWHEEL | WM_MOUSEHWHEEL => {
            let delta = ((wparam.0 >> 16) & 0xffff) as u16 as i16;
            with_state(|state| state.wheel(delta, message == WM_MOUSEHWHEEL));
            return LRESULT(0);
        }
        WM_KEYDOWN | WM_SYSKEYDOWN | WM_KEYUP | WM_SYSKEYUP => {
            // Only reached when the keyboard hook could not be installed.
            let up = matches!(message, WM_KEYUP | WM_SYSKEYUP);
            let scan = ((lparam.0 >> 16) & 0xff) as u32;
            let extended = (lparam.0 >> 24) & 1 != 0;
            with_state(|state| state.key(scan, extended, wparam.0 as u32, up));
            return LRESULT(0);
        }
        WM_SYSCHAR | WM_SYSCOMMAND if message == WM_SYSCHAR || (wparam.0 & 0xfff0) == SC_KEYMENU as usize => {
            return LRESULT(0); // no window menu on Alt
        }
        WM_SETFOCUS => {
            let need = with_state(|state| state.hook.is_none());
            if need == Some(true) {
                let module = GetModuleHandleW(None).unwrap_or_default();
                let hook = SetWindowsHookExW(WH_KEYBOARD_LL, Some(keyboard_hook), module, 0).ok();
                if hook.is_none() { log("keyboard: could not capture system keys"); }
                with_state(|state| state.hook = hook);
            }
            return LRESULT(0);
        }
        WM_KILLFOCUS => {
            let hook = with_state(|state| { state.release_everything(); state.hook.take() }).flatten();
            if let Some(hook) = hook { let _ = UnhookWindowsHookEx(hook); }
            let _ = ReleaseCapture();
            return LRESULT(0);
        }
        WM_ERASEBKGND => return LRESULT(1),
        WM_PAINT => {
            let _ = ValidateRect(hwnd, None);
            with_state(|state| { state.redraw(); });
            return LRESULT(0);
        }
        WM_CLOSE => {
            emit(json!({ "ev": "disconnect" }));
            with_state(|state| state.shared.close());
            return LRESULT(0);
        }
        WM_SESSION_OVER => {
            let _ = DestroyWindow(hwnd);
            return LRESULT(0);
        }
        WM_DESTROY => {
            let hook = with_state(|state| state.hook.take()).flatten();
            if let Some(hook) = hook { let _ = UnhookWindowsHookEx(hook); }
            PostQuitMessage(0);
            return LRESULT(0);
        }
        _ => {}
    }
    DefWindowProcW(hwnd, message, wparam, lparam)
}

/// Commands from the app on stdin, one JSON object per line. When the app
/// goes away, so does this viewer.
fn listen_to_app(shared: Arc<Shared>) {
    let stdin = std::io::stdin();
    let mut line = String::new();
    loop {
        line.clear();
        match stdin.read_line(&mut line) {
            Ok(n) if n > 0 => {}
            _ => break,
        }
        let Ok(m) = serde_json::from_str::<serde_json::Value>(&line) else { continue };
        match m["cmd"].as_str().unwrap_or("") {
            "set" => {
                if let Some(swap) = m["swap"].as_bool() {
                    if shared.swap_ctrl_cmd.swap(swap, Relaxed) != swap { shared.send("{\"t\":\"reset\"}"); }
                }
                if let Some(responsive) = m["responsive"].as_bool() {
                    if shared.responsive.swap(responsive, Relaxed) != responsive { shared.restart(); }
                }
            }
            "bar" => shared.bar_open.store(m["open"].as_bool().unwrap_or(false), Relaxed),
            "quit" => break,
            _ => {}
        }
    }
    shared.close();
}

pub fn run(config: Config, responsive: bool, swap_ctrl_cmd: bool, listen: bool) -> Outcome {
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        timeBeginPeriod(1);
        let instance = match GetModuleHandleW(None) {
            Ok(instance) => instance,
            Err(error) => return Outcome::Failed(format!("module handle: {error}")),
        };
        let class = WNDCLASSEXW {
            cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
            lpfnWndProc: Some(window_proc),
            hInstance: instance.into(),
            hbrBackground: HBRUSH(GetStockObject(BLACK_BRUSH).0),
            lpszClassName: w!("WarpViewer"),
            ..Default::default()
        };
        if RegisterClassExW(&class) == 0 { return Outcome::Failed("could not register the window class".into()); }

        // The monitor this viewer was told to cover, as Windows describes it.
        let (x, y, width, height) = config.rect;
        let mut rect = RECT { left: x, top: y, right: x + width, bottom: y + height };
        let monitor = MonitorFromRect(&rect, MONITOR_DEFAULTTONEAREST);
        let mut info = MONITORINFO { cbSize: std::mem::size_of::<MONITORINFO>() as u32, ..Default::default() };
        if GetMonitorInfoW(monitor, &mut info).as_bool() { rect = info.rcMonitor; }
        let size = (rect.right - rect.left, rect.bottom - rect.top);

        let ex_style = WS_EX_NOREDIRECTIONBITMAP | if config.primary { WS_EX_APPWINDOW } else { WS_EX_TOOLWINDOW };
        let hwnd = match CreateWindowExW(
            ex_style, w!("WarpViewer"), w!("Warp"), WS_POPUP,
            rect.left, rect.top, size.0, size.1, None, None, instance, None) {
            Ok(hwnd) => hwnd,
            Err(error) => return Outcome::Failed(format!("window: {error}")),
        };

        let shared = Shared::new(config.clone(), responsive, swap_ctrl_cmd);
        let video = match Video::new(shared.clone(), hwnd, rect) {
            Ok(video) => Arc::new(Mutex::new(video)),
            Err(reason) => return Outcome::Failed(reason),
        };
        let arrow = LoadCursorW(None, IDC_ARROW).unwrap_or_default();
        STATE.with(|cell| *cell.borrow_mut() = Some(State {
            shared: shared.clone(), video: video.clone(), size,
            hook: None, buttons: 0, pending_move: None, last_move_sent: 0.0,
            keys_down: HashSet::new(), alt_tab: false,
            cursors: HashMap::new(), cursor: Some(arrow), arrow,
            host_hidden: false, pointer_hidden: false, pointer_at: (0, 0), hidden_at: (0, 0),
            watching_leave: false, dwell_drawn: false, last_dwell_draw: 0.0,
        }));

        if config.focus {
            let _ = ShowWindow(hwnd, SW_SHOW);
            let _ = SetForegroundWindow(hwnd);
            let _ = SetFocus(hwnd);
        } else {
            let _ = ShowWindow(hwnd, SW_SHOWNOACTIVATE);
        }

        let window = hwnd.0 as isize;
        {
            let shared = shared.clone();
            let video = video.clone();
            std::thread::spawn(move || {
                let mut sink = WindowSink { video, hwnd: window };
                let outcome = session::run(&shared, &mut sink);
                shared.closed.store(true, Relaxed);
                *OUTCOME.lock().unwrap() = Some(outcome);
                sink.post(WM_SESSION_OVER);
            });
        }
        { let shared = shared.clone(); std::thread::spawn(move || session::housekeeping(shared)); }
        if listen { let shared = shared.clone(); std::thread::spawn(move || listen_to_app(shared)); }

        let mut message = MSG::default();
        'pump: loop {
            let sleep = with_state(|state| state.tick()).unwrap_or(u32::MAX);
            MsgWaitForMultipleObjectsEx(None, sleep, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
            while PeekMessageW(&mut message, None, 0, 0, PM_REMOVE).as_bool() {
                if message.message == WM_QUIT { break 'pump; }
                DispatchMessageW(&message);
            }
        }
        STATE.with(|cell| cell.borrow_mut().take());
        let outcome = OUTCOME.lock().unwrap().take();
        outcome.unwrap_or(Outcome::Ended(None))
    }
}
