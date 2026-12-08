//! 純 Rust Win32 無邊框鏡像視窗操控輔助（移植原版 MoveAssist.cs + InputGuard.cs）：
//! - `Alt + 左鍵拖曳`（畫面中央／上緣）：自由移動無邊框 scrcpy 視窗（吞掉按鍵事件，避免誤觸手機）
//! - `Alt + 左鍵拖曳`（左／右／下邊緣 28px 內）或 `Alt + Ctrl + 左鍵（任意處）`：縮放視窗大小
//! - `Alt + Ctrl + 方向鍵（←／→／↑／↓）`：以鍵盤每次 80px 調整視窗寬高
//! - `Alt + F`：鋪滿目前所在螢幕，再按一次還原先前位置與大小
//! - 放開拖曳時以 `ClientToScreen` 回報正確客戶區座標，自動記憶回 `settings.json`

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use tokio::sync::mpsc;

/// 回傳給主 UI 的事件（日誌訊息或最新客戶區視窗位置）
#[derive(Debug, Clone)]
pub enum MoveAssistEvent {
    Log(String),
    SaveWinPos(i32, i32),
}

/// 控制背景無邊框拖曳輔助執行緒的生命週期與啟用狀態
pub struct MoveAssistHandle {
    enabled: Arc<AtomicBool>,
    stop: Arc<AtomicBool>,
}

impl MoveAssistHandle {
    pub fn start(initial_enabled: bool, tx: mpsc::UnboundedSender<MoveAssistEvent>) -> Self {
        let enabled = Arc::new(AtomicBool::new(initial_enabled));
        let stop = Arc::new(AtomicBool::new(false));
        #[cfg(windows)]
        win_impl::spawn_threads(enabled.clone(), stop.clone(), tx);
        #[cfg(not(windows))]
        let _ = tx;
        Self { enabled, stop }
    }

    pub fn set_enabled(&self, on: bool) {
        self.enabled.store(on, Ordering::Relaxed);
    }

    pub fn shutdown(&self) {
        self.stop.store(true, Ordering::Relaxed);
        #[cfg(windows)]
        win_impl::post_quit_to_hook_thread();
    }
}

impl Drop for MoveAssistHandle {
    fn drop(&mut self) {
        self.shutdown();
    }
}

#[cfg(windows)]
mod win_impl {
    use super::MoveAssistEvent;
    use crate::obs::find_pids_by_name;
    use std::collections::HashSet;
    use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
    use std::sync::Arc;
    use std::time::{Duration, Instant};
    use tokio::sync::mpsc;
    use windows::core::PCWSTR;
    use windows::Win32::Foundation::{BOOL, HWND, LPARAM, LRESULT, POINT, RECT, WPARAM};
    use windows::Win32::Graphics::Gdi::{
        ClientToScreen, GetMonitorInfoW, MonitorFromPoint, MonitorFromWindow, MONITORINFO,
        MONITOR_DEFAULTTONEAREST,
    };
    use windows::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows::Win32::System::Threading::{GetCurrentProcessId, GetCurrentThreadId};
    use windows::Win32::UI::Input::KeyboardAndMouse::GetAsyncKeyState;
    use windows::Win32::UI::WindowsAndMessaging::{
        CallNextHookEx, DispatchMessageW, EnumWindows, GetAncestor, GetClassNameW, GetCursorPos,
        GetMessageW, GetWindowRect, GetWindowThreadProcessId, IsWindow, IsWindowVisible,
        PostThreadMessageW, SetWindowPos, SetWindowsHookExW, TranslateMessage,
        UnhookWindowsHookEx, WindowFromPoint, GA_PARENT, GA_ROOT, HHOOK, MSG, MSLLHOOKSTRUCT,
        SWP_FRAMECHANGED, SWP_NOACTIVATE, SWP_NOSIZE, SWP_NOZORDER, WH_MOUSE_LL, WM_LBUTTONDOWN,
        WM_LBUTTONUP, WM_MOUSEMOVE, WM_QUIT,
    };

    const VK_LBUTTON: i32 = 0x01;
    const VK_CONTROL: i32 = 0x11;
    const VK_MENU: i32 = 0x12;
    const VK_LEFT: i32 = 0x25;
    const VK_UP: i32 = 0x26;
    const VK_RIGHT: i32 = 0x27;
    const VK_DOWN: i32 = 0x28;
    const VK_F: i32 = 0x46;

    static HOOK_ENABLED: AtomicBool = AtomicBool::new(false);
    static SWALLOWING: AtomicBool = AtomicBool::new(false);
    static PRESS_ACTIVE: AtomicBool = AtomicBool::new(false);
    static HOOK_THREAD_ID: AtomicU32 = AtomicU32::new(0);

    pub fn spawn_threads(
        enabled: Arc<AtomicBool>,
        stop: Arc<AtomicBool>,
        tx: mpsc::UnboundedSender<MoveAssistEvent>,
    ) {
        HOOK_ENABLED.store(enabled.load(Ordering::Relaxed), Ordering::Relaxed);

        // 執行緒 1：極輕量 WH_MOUSE_LL（僅在按住 Alt 點擊 SDL_app 視窗時吞掉 LBUTTONDOWN/LBUTTONUP，不吞 MOUSEMOVE）
        let stop_hook = stop.clone();
        std::thread::spawn(move || unsafe {
            let tid = GetCurrentThreadId();
            HOOK_THREAD_ID.store(tid, Ordering::Release);

            let hmod = GetModuleHandleW(PCWSTR::null()).unwrap_or_default();
            let hook = SetWindowsHookExW(WH_MOUSE_LL, Some(mouse_ll_proc), hmod, 0).ok();

            if let Some(hhk) = hook {
                let mut msg = MSG::default();
                while !stop_hook.load(Ordering::Relaxed)
                    && GetMessageW(&mut msg, HWND::default(), 0, 0).as_bool()
                {
                    let _ = TranslateMessage(&msg);
                    DispatchMessageW(&msg);
                }
                let _ = UnhookWindowsHookEx(hhk);
            }
            HOOK_THREAD_ID.store(0, Ordering::Release);
            SWALLOWING.store(false, Ordering::Relaxed);
            PRESS_ACTIVE.store(false, Ordering::Relaxed);
        });

        // 執行緒 2：60fps（16ms）輪詢執行緒，負責平滑移動、邊緣／Alt+Ctrl 縮放、Alt+Ctrl+方向鍵、Alt+F 全螢幕切換與防漂移補位
        std::thread::spawn(move || {
            run_move_watcher(enabled, stop, tx);
        });
    }

    pub fn post_quit_to_hook_thread() {
        let tid = HOOK_THREAD_ID.load(Ordering::Acquire);
        if tid != 0 {
            unsafe {
                let _ = PostThreadMessageW(tid, WM_QUIT, WPARAM(0), LPARAM(0));
            }
        }
    }

    unsafe extern "system" fn mouse_ll_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
        if code >= 0 && HOOK_ENABLED.load(Ordering::Relaxed) {
            let msg = wparam.0 as u32;
            let info = *(lparam.0 as *const MSLLHOOKSTRUCT);
            let pt = info.pt;

            if msg == WM_LBUTTONDOWN {
                if key_down(VK_MENU) && is_mirror_under_point(pt) {
                    SWALLOWING.store(true, Ordering::Relaxed);
                    PRESS_ACTIVE.store(true, Ordering::Relaxed);
                    return LRESULT(1);
                }
            } else if msg == WM_MOUSEMOVE {
                // 刻意不吞 MOUSEMOVE，讓游標可自由移動以便輪詢計算位移
                if SWALLOWING.load(Ordering::Relaxed) && !key_down(VK_MENU) {
                    SWALLOWING.store(false, Ordering::Relaxed);
                    PRESS_ACTIVE.store(false, Ordering::Relaxed);
                }
            } else if msg == WM_LBUTTONUP {
                if SWALLOWING.swap(false, Ordering::Relaxed) {
                    PRESS_ACTIVE.store(false, Ordering::Relaxed);
                    return LRESULT(1);
                }
            }
        }
        CallNextHookEx(HHOOK::default(), code, wparam, lparam)
    }

    fn key_down(vk: i32) -> bool {
        unsafe { (GetAsyncKeyState(vk) as u16 & 0x8000) != 0 }
    }

    fn class_name_of(hwnd: HWND) -> String {
        let mut buf = [0u16; 128];
        let len = unsafe { GetClassNameW(hwnd, &mut buf) } as usize;
        String::from_utf16_lossy(&buf[..len])
    }

    fn is_sdl_class(hwnd: HWND) -> bool {
        class_name_of(hwnd) == "SDL_app"
    }

    fn is_mirror_under_point(pt: POINT) -> bool {
        unsafe {
            let h = WindowFromPoint(pt);
            if h.0.is_null() {
                return false;
            }
            let root = GetAncestor(h, GA_ROOT);
            if !root.0.is_null() && is_sdl_class(root) {
                return true;
            }
            // 若游標落在置頂啟動器自己上方，檢查該點下方是否有可見 SDL_app 視窗
            let mut pid = 0u32;
            GetWindowThreadProcessId(h, Some(&mut pid));
            if pid == GetCurrentProcessId() {
                return find_sdl_at_point(pt).is_some();
            }
            false
        }
    }

    fn find_sdl_at_point(pt: POINT) -> Option<HWND> {
        let scrcpy_pids: HashSet<u32> = find_pids_by_name("scrcpy.exe").into_iter().collect();
        if scrcpy_pids.is_empty() {
            return None;
        }
        struct Ctx {
            pt: POINT,
            pids: HashSet<u32>,
            found: Option<HWND>,
        }
        unsafe extern "system" fn cb(h: HWND, lp: LPARAM) -> BOOL {
            let ctx = &mut *(lp.0 as *mut Ctx);
            if ctx.found.is_some() {
                return BOOL(0);
            }
            if !IsWindowVisible(h).as_bool() || !is_sdl_class(h) {
                return BOOL(1);
            }
            let mut pid = 0u32;
            GetWindowThreadProcessId(h, Some(&mut pid));
            if !ctx.pids.contains(&pid) {
                return BOOL(1);
            }
            let mut r = RECT::default();
            if GetWindowRect(h, &mut r).is_ok()
                && ctx.pt.x >= r.left
                && ctx.pt.x < r.right
                && ctx.pt.y >= r.top
                && ctx.pt.y < r.bottom
            {
                ctx.found = Some(h);
                return BOOL(0);
            }
            BOOL(1)
        }
        let mut ctx = Ctx {
            pt,
            pids: scrcpy_pids,
            found: None,
        };
        unsafe {
            let _ = EnumWindows(Some(cb), LPARAM(&mut ctx as *mut Ctx as isize));
        }
        ctx.found
    }

    fn sdl_window_under_cursor() -> Option<HWND> {
        let mut pt = POINT::default();
        unsafe {
            if GetCursorPos(&mut pt).is_err() {
                return None;
            }
            let scrcpy_pids: HashSet<u32> = find_pids_by_name("scrcpy.exe").into_iter().collect();
            if scrcpy_pids.is_empty() {
                return None;
            }
            let mut cur = WindowFromPoint(pt);
            let top = cur;
            for _ in 0..8 {
                if cur.0.is_null() {
                    break;
                }
                if is_sdl_class(cur) {
                    let mut pid = 0u32;
                    GetWindowThreadProcessId(cur, Some(&mut pid));
                    if scrcpy_pids.contains(&pid) {
                        return Some(cur);
                    }
                }
                let parent = GetAncestor(cur, GA_PARENT);
                if parent.0.is_null() || parent == cur {
                    break;
                }
                cur = parent;
            }
            if !top.0.is_null() {
                let mut pid = 0u32;
                GetWindowThreadProcessId(top, Some(&mut pid));
                if pid == GetCurrentProcessId() {
                    return find_sdl_at_point(pt);
                }
            }
            None
        }
    }

    fn find_largest_mirror_window() -> Option<HWND> {
        let scrcpy_pids: HashSet<u32> = find_pids_by_name("scrcpy.exe").into_iter().collect();
        if scrcpy_pids.is_empty() {
            return None;
        }
        struct Ctx {
            pids: HashSet<u32>,
            best_area: i64,
            found: Option<HWND>,
        }
        unsafe extern "system" fn cb(h: HWND, lp: LPARAM) -> BOOL {
            let ctx = &mut *(lp.0 as *mut Ctx);
            if !IsWindowVisible(h).as_bool() || !is_sdl_class(h) {
                return BOOL(1);
            }
            let mut pid = 0u32;
            GetWindowThreadProcessId(h, Some(&mut pid));
            if !ctx.pids.contains(&pid) {
                return BOOL(1);
            }
            let mut r = RECT::default();
            if GetWindowRect(h, &mut r).is_ok() {
                let area = ((r.right - r.left) as i64).max(0) * ((r.bottom - r.top) as i64).max(0);
                if area > ctx.best_area {
                    ctx.best_area = area;
                    ctx.found = Some(h);
                }
            }
            BOOL(1)
        }
        let mut ctx = Ctx {
            pids: scrcpy_pids,
            best_area: 0,
            found: None,
        };
        unsafe {
            let _ = EnumWindows(Some(cb), LPARAM(&mut ctx as *mut Ctx as isize));
        }
        ctx.found
    }

    fn get_rect(h: HWND) -> Option<(i32, i32, i32, i32)> {
        let mut r = RECT::default();
        unsafe {
            if GetWindowRect(h, &mut r).is_ok() {
                Some((r.left, r.top, r.right - r.left, r.bottom - r.top))
            } else {
                None
            }
        }
    }

    fn client_origin_screen(h: HWND) -> Option<(i32, i32)> {
        let mut pt = POINT { x: 0, y: 0 };
        unsafe {
            if ClientToScreen(h, &mut pt).as_bool() {
                Some((pt.x, pt.y))
            } else {
                None
            }
        }
    }

    fn looks_fullscreen(h: HWND) -> bool {
        let Some((_, _, w, ht)) = get_rect(h) else {
            return false;
        };
        unsafe {
            let mon = MonitorFromWindow(h, MONITOR_DEFAULTTONEAREST);
            if mon.0.is_null() {
                return false;
            }
            let mut mi = MONITORINFO {
                cbSize: std::mem::size_of::<MONITORINFO>() as u32,
                ..Default::default()
            };
            if !GetMonitorInfoW(mon, &mut mi).as_bool() {
                return false;
            }
            let mw = mi.rcMonitor.right - mi.rcMonitor.left;
            let mh = mi.rcMonitor.bottom - mi.rcMonitor.top;
            w >= (mw * 9 / 10) && ht >= (mh * 9 / 10)
        }
    }

    fn edge_at(h: HWND, x: i32, y: i32, pad: i32) -> u8 {
        let Some((l, t, w, ht)) = get_rect(h) else {
            return 0;
        };
        let r = l + w;
        let b = t + ht;
        if x < l - pad || x > r + pad || y < t - pad || y > b + pad {
            return 0;
        }
        let mut e = 0u8;
        if (x - l).abs() <= pad {
            e |= 1;
        } else if (x - r).abs() <= pad {
            e |= 2;
        }
        if (y - t).abs() <= pad {
            e |= 4;
        } else if (y - b).abs() <= pad {
            e |= 8;
        }
        e
    }

    fn move_window(h: HWND, x: i32, y: i32) {
        unsafe {
            let _ = SetWindowPos(
                h,
                HWND::default(),
                x,
                y,
                0,
                0,
                SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE,
            );
        }
    }

    fn resize_window(h: HWND, x: i32, y: i32, w: i32, ht: i32) {
        let cw = w.max(180);
        let ch = ht.max(180);
        unsafe {
            let _ = SetWindowPos(
                h,
                HWND::default(),
                x,
                y,
                cw,
                ch,
                SWP_NOZORDER | SWP_NOACTIVATE,
            );
        }
    }

    fn snap_to_monitor(h: HWND) -> Option<(i32, i32, i32, i32)> {
        let (l, t, w, ht) = get_rect(h)?;
        let center = POINT {
            x: l + w / 2,
            y: t + ht / 2,
        };
        unsafe {
            let mon = MonitorFromPoint(center, MONITOR_DEFAULTTONEAREST);
            if mon.0.is_null() {
                return None;
            }
            let mut mi = MONITORINFO {
                cbSize: std::mem::size_of::<MONITORINFO>() as u32,
                ..Default::default()
            };
            if !GetMonitorInfoW(mon, &mut mi).as_bool() {
                return None;
            }
            let m = mi.rcMonitor;
            let mw = m.right - m.left;
            let mh = m.bottom - m.top;
            let _ = SetWindowPos(
                h,
                HWND::default(),
                m.left,
                m.top,
                mw,
                mh,
                SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED,
            );
            Some((m.left, m.top, mw, mh))
        }
    }

    fn is_alive(h: HWND) -> bool {
        !h.0.is_null() && unsafe { IsWindow(h).as_bool() }
    }

    fn run_move_watcher(
        enabled: Arc<AtomicBool>,
        stop: Arc<AtomicBool>,
        tx: mpsc::UnboundedSender<MoveAssistEvent>,
    ) {
        let mut active = false;
        let mut saw_press = false;
        let mut need_release = false;
        let mut target = HWND::default();
        let mut edge: u8 = 0;
        let mut start_rect = (0i32, 0i32, 0i32, 0i32);
        let mut grab = (0i32, 0i32);

        let mut cached_mirror = HWND::default();
        let mut cached_mirror_at = Instant::now() - Duration::from_secs(5);
        let mut normal_rect = (0i32, 0i32, 0i32, 0i32);

        let mut fs_seen = false;
        let mut fs_on = false;
        let mut fs_prev = (0i32, 0i32, 0i32, 0i32);

        let mut fix_target = HWND::default();
        let mut fix_rect = (0i32, 0i32, 0i32, 0i32);
        let mut fix_until = Instant::now();

        let mut arrow_held = [false; 4];
        let mut arrow_last_at = Instant::now() - Duration::from_secs(5);

        while !stop.load(Ordering::Relaxed) {
            let is_on = enabled.load(Ordering::Relaxed);
            HOOK_ENABLED.store(is_on, Ordering::Relaxed);

            if !is_on {
                active = false;
                saw_press = false;
                std::thread::sleep(Duration::from_millis(80));
                continue;
            }

            let alt = key_down(VK_MENU);
            let ctrl = key_down(VK_CONTROL);
            let down = key_down(VK_LBUTTON) || PRESS_ACTIVE.load(Ordering::Relaxed);
            let mut cur_pt = POINT::default();
            unsafe {
                let _ = GetCursorPos(&mut cur_pt);
            }
            let (cx, cy) = (cur_pt.x, cur_pt.y);

            // 1. Alt + Ctrl + 方向鍵調整大小（每次 80px）
            if alt && ctrl {
                if !is_alive(cached_mirror) {
                    if let Some(h) = find_largest_mirror_window() {
                        cached_mirror = h;
                        cached_mirror_at = Instant::now();
                    }
                }
                if is_alive(cached_mirror) {
                    let specs = [
                        (0usize, VK_LEFT, -1i32, 0i32),
                        (1, VK_RIGHT, 1, 0),
                        (2, VK_UP, 0, -1),
                        (3, VK_DOWN, 0, 1),
                    ];
                    let now = Instant::now();
                    for (idx, vk, dx, dy) in specs {
                        if key_down(vk) {
                            let repeat =
                                arrow_held[idx] && now.duration_since(arrow_last_at) > Duration::from_millis(220);
                            if !arrow_held[idx] || repeat {
                                arrow_held[idx] = true;
                                arrow_last_at = now;
                                if let Some((l, t, mut w, mut ht)) = get_rect(cached_mirror) {
                                    w = (w + dx * 80).max(240);
                                    ht = (ht + dy * 80).max(240);
                                    resize_window(cached_mirror, l, t, w, ht);
                                    fix_target = cached_mirror;
                                    fix_rect = (l, t, w, ht);
                                    fix_until = now + Duration::from_millis(2500);
                                    let _ = tx.send(MoveAssistEvent::Log(format!(
                                        "無邊框調整大小：{l},{t} {w}x{ht}"
                                    )));
                                }
                            }
                        } else {
                            arrow_held[idx] = false;
                        }
                    }
                }
            } else {
                arrow_held = [false; 4];
            }

            // 2. Alt + F：鋪滿所在螢幕／再按一次還原
            if alt && key_down(VK_F) {
                if !fs_seen {
                    fs_seen = true;
                    if let Some(fh) = find_largest_mirror_window() {
                        let is_full = looks_fullscreen(fh);
                        if fs_on || is_full {
                            let restore = if fs_prev.2 > 0 && fs_prev.3 > 0 {
                                fs_prev
                            } else {
                                normal_rect
                            };
                            if restore.2 > 0 && restore.3 > 0 {
                                resize_window(fh, restore.0, restore.1, restore.2, restore.3);
                                fs_on = false;
                                fs_prev = (0, 0, 0, 0);
                                fix_target = fh;
                                fix_rect = restore;
                                fix_until = Instant::now() + Duration::from_millis(2500);
                                let _ = tx.send(MoveAssistEvent::Log(format!(
                                    "Alt+F 還原視窗：{},{} {}x{}",
                                    restore.0, restore.1, restore.2, restore.3
                                )));
                            }
                        } else if let Some(cur) = get_rect(fh) {
                            fs_prev = cur;
                            if let Some(snapped) = snap_to_monitor(fh) {
                                fs_on = true;
                                fix_target = fh;
                                fix_rect = snapped;
                                fix_until = Instant::now() + Duration::from_millis(2500);
                                let _ = tx.send(MoveAssistEvent::Log(format!(
                                    "Alt+F 鋪滿所在螢幕：{},{} {}x{}",
                                    snapped.0, snapped.1, snapped.2, snapped.3
                                )));
                            }
                        }
                    }
                }
            } else {
                fs_seen = false;
            }

            // 3. 快取最近一次非全螢幕視窗位置（每 900ms 刷新一次，避免拖曳卡頓）
            if !active {
                let stale = !is_alive(cached_mirror)
                    || cached_mirror_at.elapsed() > Duration::from_millis(900);
                if stale {
                    cached_mirror = find_largest_mirror_window().unwrap_or_default();
                    cached_mirror_at = Instant::now();
                }
                if is_alive(cached_mirror) && !looks_fullscreen(cached_mirror) {
                    if let Some(r) = get_rect(cached_mirror) {
                        normal_rect = r;
                    }
                }
            }

            // 4. Alt + 左鍵拖曳（移動或邊緣／Alt+Ctrl 縮放）
            if !active {
                if !down {
                    need_release = false;
                }
                if down && alt && !need_release {
                    if !saw_press {
                        saw_press = true;
                        if let Some(h) = sdl_window_under_cursor() {
                            if let Some(r) = get_rect(h) {
                                target = h;
                                edge = if ctrl {
                                    10 // Alt+Ctrl 任意處一律當作右下角縮放
                                } else {
                                    let mut e = edge_at(h, cx, cy, 28);
                                    // 上緣保留給移動，不用來縮放
                                    if (e & 4) != 0 {
                                        e &= 3;
                                    }
                                    e
                                };
                                start_rect = r;
                                grab = (cx, cy);
                                active = true;
                                fix_target = HWND::default();
                                fix_rect = r;
                                if edge == 0 {
                                    let _ = tx.send(MoveAssistEvent::Log(format!(
                                        "無邊框拖曳移動中（原位置 {},{}）",
                                        r.0, r.1
                                    )));
                                } else {
                                    let _ = tx.send(MoveAssistEvent::Log(format!(
                                        "無邊框縮放中（{}，原尺寸 {}x{}）",
                                        if edge == 10 { "Alt+Ctrl" } else { "邊緣" },
                                        r.2,
                                        r.3
                                    )));
                                }
                            }
                        }
                    }
                } else {
                    saw_press = false;
                }
            } else if down {
                if alt && is_alive(target) {
                    let dx = cx - grab.0;
                    let dy = cy - grab.1;
                    if edge == 0 {
                        let nx = start_rect.0 + dx;
                        let ny = start_rect.1 + dy;
                        move_window(target, nx, ny);
                        fix_rect = (nx, ny, start_rect.2, start_rect.3);
                    } else {
                        let mut nx = start_rect.0;
                        let mut ny = start_rect.1;
                        let mut nw = start_rect.2;
                        let mut nh = start_rect.3;
                        if (edge & 1) != 0 {
                            nx = start_rect.0 + dx;
                            nw = start_rect.2 - dx;
                        }
                        if (edge & 2) != 0 {
                            nw = start_rect.2 + dx;
                        }
                        if (edge & 4) != 0 {
                            ny = start_rect.1 + dy;
                            nh = start_rect.3 - dy;
                        }
                        if (edge & 8) != 0 {
                            nh = start_rect.3 + dy;
                        }
                        nw = nw.max(200);
                        nh = nh.max(200);
                        resize_window(target, nx, ny, nw, nh);
                        fix_rect = (nx, ny, nw, nh);
                    }
                }
            } else {
                // 放開左鍵：結束拖曳、啟動 2.5 秒防回彈補位，並立即寫回視窗位置
                active = false;
                saw_press = false;
                need_release = true;
                fix_target = target;
                fix_until = Instant::now() + Duration::from_millis(2500);
                if is_alive(target) && !looks_fullscreen(target) {
                    if let Some((cl_x, cl_y)) = client_origin_screen(target) {
                        let _ = tx.send(MoveAssistEvent::SaveWinPos(cl_x, cl_y));
                    }
                }
            }

            // 5. 放開後 2.5 秒防漂移補位（對抗 SDL 自己彈回舊尺寸）
            if is_alive(fix_target) {
                if Instant::now() < fix_until {
                    if let Some(cur) = get_rect(fix_target) {
                        if cur != fix_rect {
                            resize_window(
                                fix_target,
                                fix_rect.0,
                                fix_rect.1,
                                fix_rect.2,
                                fix_rect.3,
                            );
                        }
                    }
                } else {
                    fix_target = HWND::default();
                }
            }

            std::thread::sleep(Duration::from_millis(16));
        }
    }
}
