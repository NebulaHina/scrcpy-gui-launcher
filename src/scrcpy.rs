use regex::Regex;
use std::collections::{BTreeMap, HashSet};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::OnceLock;
use tokio::process::{Child, Command};

#[cfg(windows)]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

/// 固定虛擬螢幕解析度預設清單（照原版附比例註記，使用者亦可於下拉框自由輸入）
pub const VIRTUAL_DISPLAY_PRESETS: &[&str] = &[
    "1024x768（4:3）",
    "1600x1200（4:3）",
    "2160x1440（3:2）",
    "1920x1200（16:10）",
    "2560x1600（16:10）",
    "1280x720（16:9）",
    "1600x900（16:9）",
    "1920x1080（16:9）",
    "2560x1440（16:9）",
    "3840x2160（16:9）",
    "2160x1080（18:9）",
    "2340x1080（19.5:9）",
    "2560x1080（21:9）",
    "3440x1440（21:9）",
    "3840x1080（32:9）",
    "5120x1440（32:9）",
    "1080x1920（直 9:16）",
    "1440x2560（直 9:16）",
    "2560x1600/240（字大一點）",
];

/// 音訊下拉選項（對應 index 0..=3）
pub const AUDIO_OPTIONS: &[&str] = &[
    "音訊：不擷取",
    "音訊：電腦出聲（手機靜音）",
    "音訊：兩邊都出聲",
    "音訊：麥克風（手機收音）",
];

/// 內嵌的 `assets/app-labels.json`（套件名 → 中文顯示名）
const EMBEDDED_APP_LABELS: &str = include_str!("../assets/app-labels.json");

/// 載入 App 中文名稱對照表（優先讀 exe\assets\app-labels.json，無則用內嵌版）
pub fn load_app_labels(exe_dir: &Path) -> BTreeMap<String, String> {
    let ext = exe_dir.join("assets").join("app-labels.json");
    if let Ok(raw) = std::fs::read_to_string(&ext) {
        if let Ok(map) = serde_json::from_str::<BTreeMap<String, String>>(raw.trim_start_matches('\u{feff}')) {
            return map;
        }
    }
    serde_json::from_str::<BTreeMap<String, String>>(EMBEDDED_APP_LABELS.trim_start_matches('\u{feff}'))
        .unwrap_or_default()
}

/// 單一螢幕工作區資訊（實體像素）
#[derive(Debug, Clone)]
pub struct MonitorInfo {
    pub index: usize,
    pub width: i32,
    pub height: i32,
    pub work_left: i32,
    pub work_top: i32,
    pub is_primary: bool,
}

impl MonitorInfo {
    pub fn display_label(&self) -> String {
        let mut s = format!("{}  {}x{}", self.index + 1, self.width, self.height);
        if self.height > self.width {
            s.push_str(" 直");
        }
        if self.is_primary {
            s.push_str(" 主");
        }
        s
    }

    /// 供 `--fullscreen` 落點的螢幕工作區左上角座標
    pub fn fullscreen_anchor(&self) -> (i32, i32) {
        (self.work_left, self.work_top)
    }
}

/// 透過 Win32 `EnumDisplayMonitors` 列舉全部實體螢幕
#[cfg(windows)]
pub fn list_monitors() -> Vec<MonitorInfo> {
    use windows::Win32::Foundation::{BOOL, LPARAM, RECT};
    use windows::Win32::Graphics::Gdi::{
        EnumDisplayMonitors, GetMonitorInfoW, HDC, HMONITOR, MONITORINFO,
    };

    const MONITORINFOF_PRIMARY: u32 = 1;

    unsafe extern "system" fn enum_proc(
        hmon: HMONITOR,
        _hdc: HDC,
        _rect: *mut RECT,
        lparam: LPARAM,
    ) -> BOOL {
        let out = &mut *(lparam.0 as *mut Vec<MonitorInfo>);
        let mut info = MONITORINFO {
            cbSize: std::mem::size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        if GetMonitorInfoW(hmon, &mut info).as_bool() {
            let r = info.rcMonitor;
            let w = info.rcWork;
            let idx = out.len();
            out.push(MonitorInfo {
                index: idx,
                width: (r.right - r.left).max(1),
                height: (r.bottom - r.top).max(1),
                work_left: w.left,
                work_top: w.top,
                is_primary: (info.dwFlags & MONITORINFOF_PRIMARY) != 0,
            });
        }
        BOOL(1)
    }

    let mut list: Vec<MonitorInfo> = Vec::new();
    unsafe {
        let ptr = &mut list as *mut Vec<MonitorInfo> as isize;
        let _ = EnumDisplayMonitors(HDC::default(), None, Some(enum_proc), LPARAM(ptr));
    }
    if list.is_empty() {
        list.push(MonitorInfo {
            index: 0,
            width: 1920,
            height: 1080,
            work_left: 0,
            work_top: 0,
            is_primary: true,
        });
    }
    list
}

#[cfg(not(windows))]
pub fn list_monitors() -> Vec<MonitorInfo> {
    vec![MonitorInfo {
        index: 0,
        width: 1920,
        height: 1080,
        work_left: 0,
        work_top: 0,
        is_primary: true,
    }]
}

/// 傳給 `build_args` 的完整選項快照（純資料，不碰 UI 或程序）
#[derive(Debug, Clone)]
pub struct Selection {
    pub serial: String,
    pub camera_mode: bool,
    pub camera_id: String,
    pub camera_orientation_deg: u16,

    pub new_display: bool,
    pub new_display_size_text: String,
    pub new_display_app_text: String,
    pub app_labels: BTreeMap<String, String>,

    pub size: String,
    pub fps: String,
    pub bitrate: String,
    pub audio_index: usize,

    pub clipboard: bool,
    pub stay_awake: bool,
    pub always_on_top: bool,
    pub turn_screen_off: bool,
    pub no_control: bool,
    pub no_window: bool,
    pub borderless: bool,

    pub fullscreen: bool,
    pub fullscreen_monitor_pos: Option<(i32, i32)>,

    pub record_file: Option<PathBuf>,
    pub saved_win_pos: Option<(i32, i32)>,
    pub win_offset: (i32, i32),
}

impl Default for Selection {
    fn default() -> Self {
        Self {
            serial: String::new(),
            camera_mode: false,
            camera_id: "1".to_string(),
            camera_orientation_deg: 270,
            new_display: false,
            new_display_size_text: "2560x1440（16:9）".to_string(),
            new_display_app_text: String::new(),
            app_labels: BTreeMap::new(),
            size: "原始".to_string(),
            fps: "不限".to_string(),
            bitrate: "8M".to_string(),
            audio_index: 1,
            clipboard: true,
            stay_awake: true,
            always_on_top: false,
            turn_screen_off: false,
            no_control: false,
            no_window: false,
            borderless: false,
            fullscreen: false,
            fullscreen_monitor_pos: None,
            record_file: None,
            saved_win_pos: None,
            win_offset: (0, 0),
        }
    }
}

/// 清理虛擬螢幕解析度輸入並驗證 `^[0-9]{2,5}x[0-9]{2,5}(/[0-9]{1,4})?$`
pub fn clean_and_validate_virtual_display(raw: &str) -> Result<String, String> {
    static RE_ND: OnceLock<Regex> = OnceLock::new();
    let re = RE_ND.get_or_init(|| {
        Regex::new(r"^[0-9]{2,5}x[0-9]{2,5}(/[0-9]{1,4})?$").expect("valid static nd regex")
    });

    // 把全形 `（` 之後整段切掉，再去掉所有空白
    let cut = match raw.find('（') {
        Some(idx) => &raw[..idx],
        None => raw,
    };
    let cleaned: String = cut.chars().filter(|c| !c.is_whitespace()).collect();
    if !re.is_match(&cleaned) {
        return Err(format!(
            "解析度格式不對：「{cleaned}」，請用 寬x高，例如 1600x900 或 2560x1600/240"
        ));
    }
    Ok(cleaned)
}

/// 反查 App 中文顯示名取得套件名；支援 `名稱（com.pkg）` 與直接輸入套件名
pub fn resolve_app_package(raw: &str, labels: &BTreeMap<String, String>) -> Option<String> {
    static RE_PAREN_PKG: OnceLock<Regex> = OnceLock::new();
    let re = RE_PAREN_PKG.get_or_init(|| {
        Regex::new(r"[（(]([A-Za-z0-9_.]+)[）)]\s*$").expect("valid static pkg regex")
    });

    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    // 1. 若本身已存在於鍵值（套件名）
    if labels.contains_key(trimmed) {
        return Some(trimmed.to_string());
    }
    // 2. 反查中文值 → 套件鍵
    for (pkg, label) in labels {
        if label.eq_ignore_ascii_case(trimmed) || label == trimmed {
            return Some(pkg.clone());
        }
    }
    // 3. `名稱（com.pkg）` 或 `名稱(com.pkg)` 抓括號內
    if let Some(cap) = re.captures(trimmed) {
        return Some(cap[1].to_string());
    }
    // 4. 直接當作套件名
    Some(trimmed.to_string())
}

/// 核心純函式（對外固定簽名）：依 SPEC.md 第 4 節組裝 scrcpy 參數，不碰 UI 或程序
#[allow(dead_code)]
pub fn build_args(sel: &Selection) -> Result<Vec<String>, String> {
    build_args_with_warnings(sel).map(|(args, _)| args)
}

/// 同 `build_args`，額外回傳提醒警告訊息供主程式寫入日誌
pub fn build_args_with_warnings(sel: &Selection) -> Result<(Vec<String>, Vec<String>), String> {
    let serial = sel.serial.trim();
    if serial.is_empty() {
        return Err("尚未選擇裝置（serial 為空）".to_string());
    }

    let mut args: Vec<String> = Vec::new();
    let mut warnings: Vec<String> = Vec::new();
    let mut seen_flags: HashSet<String> = HashSet::new();

    let push_flag = |args: &mut Vec<String>, seen: &mut HashSet<String>, flag: String| {
        let key = flag.split('=').next().unwrap_or(&flag).to_string();
        if seen.insert(key) {
            args.push(flag);
        }
    };

    // 1. -s <serial> 永遠第一
    args.push("-s".to_string());
    args.push(serial.to_string());
    seen_flags.insert("-s".to_string());

    // 2 & 3. 相機模式 vs 非相機模式
    if sel.camera_mode {
        if sel.new_display {
            warnings.push("提醒：相機模式不能同時開虛擬螢幕，已忽略".to_string());
        }
        push_flag(&mut args, &mut seen_flags, "--video-source=camera".to_string());
        let cam_id = match sel.camera_id.trim() {
            "0" => "0",
            _ => "1",
        };
        push_flag(&mut args, &mut seen_flags, format!("--camera-id={cam_id}"));
        push_flag(&mut args, &mut seen_flags, "--camera-size=1920x1080".to_string());
        let fps = sel.fps.trim();
        if !fps.is_empty() && fps != "不限" {
            push_flag(&mut args, &mut seen_flags, format!("--camera-fps={fps}"));
        }
        push_flag(
            &mut args,
            &mut seen_flags,
            format!("--capture-orientation={}", sel.camera_orientation_deg),
        );
        push_flag(
            &mut args,
            &mut seen_flags,
            "--window-title=scrcpy-camera".to_string(),
        );
    } else {
        if sel.new_display {
            let nd = clean_and_validate_virtual_display(&sel.new_display_size_text)?;
            push_flag(&mut args, &mut seen_flags, format!("--new-display={nd}"));

            let mut resolved_app = resolve_app_package(&sel.new_display_app_text, &sel.app_labels);
            if resolved_app.is_some() && sel.no_control {
                warnings.push(
                    "提醒：「只看不控制」不能指定 App（scrcpy 會拒絕啟動），已忽略 App"
                        .to_string(),
                );
                resolved_app = None;
            }
            if let Some(pkg) = resolved_app {
                push_flag(&mut args, &mut seen_flags, format!("--start-app={pkg}"));
                // 必須加，避免 Android 17 + vivo 載入副螢幕系統裝飾導致本體桌布永久變黑
                push_flag(
                    &mut args,
                    &mut seen_flags,
                    "--no-vd-system-decorations".to_string(),
                );
            } else {
                warnings.push(
                    "提醒：虛擬螢幕沒指定 App → 副螢幕會載入系統裝飾，可能導致本體桌布變黑（Android 17 + vivo），建議選一個 App"
                        .to_string(),
                );
            }
        } else {
            let sz = sel.size.trim();
            if !sz.is_empty() && sz != "原始" {
                push_flag(&mut args, &mut seen_flags, format!("--max-size={sz}"));
            }
        }

        let fps = sel.fps.trim();
        if !fps.is_empty() && fps != "不限" {
            push_flag(&mut args, &mut seen_flags, format!("--max-fps={fps}"));
        }
        let br = sel.bitrate.trim();
        if !br.is_empty() {
            push_flag(&mut args, &mut seen_flags, format!("--video-bit-rate={br}"));
        }
    }

    // 4. 音訊（4 選 1）
    match sel.audio_index {
        0 => push_flag(&mut args, &mut seen_flags, "--no-audio".to_string()),
        1 => {}
        2 => {
            push_flag(
                &mut args,
                &mut seen_flags,
                "--audio-source=playback".to_string(),
            );
            push_flag(&mut args, &mut seen_flags, "--audio-dup".to_string());
        }
        3 => push_flag(&mut args, &mut seen_flags, "--audio-source=mic".to_string()),
        _ => {}
    }

    // 5. 剪貼簿
    if !sel.clipboard {
        push_flag(
            &mut args,
            &mut seen_flags,
            "--no-clipboard-autosync".to_string(),
        );
    }

    let no_ctrl_effective = sel.camera_mode || sel.no_control;

    // 6. --stay-awake（非相機且非只看不控制才加）
    if sel.stay_awake && !no_ctrl_effective {
        push_flag(&mut args, &mut seen_flags, "--stay-awake".to_string());
    }

    // 7. --always-on-top
    if sel.always_on_top {
        push_flag(&mut args, &mut seen_flags, "--always-on-top".to_string());
    }

    // 8. --turn-screen-off（非相機且非只看不控制才加）
    if sel.turn_screen_off && !no_ctrl_effective {
        push_flag(&mut args, &mut seen_flags, "--turn-screen-off".to_string());
    }

    // 9. --no-control
    if no_ctrl_effective {
        push_flag(&mut args, &mut seen_flags, "--no-control".to_string());
    }

    // 10. --no-window（純錄影）
    if sel.no_window {
        push_flag(&mut args, &mut seen_flags, "--no-window".to_string());
    }

    // 11. --window-borderless 同時搭配 --shortcut-mod=lsuper
    if sel.borderless {
        push_flag(
            &mut args,
            &mut seen_flags,
            "--window-borderless".to_string(),
        );
        push_flag(
            &mut args,
            &mut seen_flags,
            "--shortcut-mod=lsuper".to_string(),
        );
    }

    // 12. 全螢幕（先指定目標螢幕工作區左上角，再加 --fullscreen）
    if sel.fullscreen {
        if let Some((mx, my)) = sel.fullscreen_monitor_pos {
            push_flag(&mut args, &mut seen_flags, format!("--window-x={mx}"));
            push_flag(&mut args, &mut seen_flags, format!("--window-y={my}"));
        }
        push_flag(&mut args, &mut seen_flags, "--fullscreen".to_string());
    }

    // 13. 錄影（直接傳未加雙引號的絕對路徑，由 CreateProcessW 依 argv 自動安全包引號）
    if let Some(ref rec) = sel.record_file {
        push_flag(
            &mut args,
            &mut seen_flags,
            format!("--record={}", rec.to_string_lossy()),
        );
    }

    // 14. 視窗位置記憶（非全螢幕、非純錄影才加）
    if !sel.fullscreen && !sel.no_window {
        if let Some((wx, wy)) = sel.saved_win_pos {
            let (dx, dy) = sel.win_offset;
            push_flag(&mut args, &mut seen_flags, format!("--window-x={}", wx + dx));
            push_flag(&mut args, &mut seen_flags, format!("--window-y={}", wy + dy));
        }
    }

    // 15. 最後若前面沒加過 --window-title → 加 --window-title=scrcpy
    if !seen_flags.contains("--window-title") {
        push_flag(&mut args, &mut seen_flags, "--window-title=scrcpy".to_string());
    }

    Ok((args, warnings))
}

/// 追蹤中的單一 scrcpy 子程序
pub struct RunningScrcpy {
    pub serial: String,
    pub pid: u32,
    pub child: Child,
    pub fullscreen: bool,
    pub no_window: bool,
    pub last_win_pos: Option<(i32, i32)>,
}

/// 管理執行中的 scrcpy 程序群、追蹤視窗位置與安全停止
#[derive(Default)]
pub struct ScrcpyRunner {
    pub instances: Vec<RunningScrcpy>,
}

impl ScrcpyRunner {
    pub fn spawn(
        &mut self,
        scrcpy_exe: &Path,
        serial: String,
        args: &[String],
        fullscreen: bool,
        no_window: bool,
    ) -> Result<u32, String> {
        if !scrcpy_exe.is_file() {
            return Err(format!("找不到 scrcpy.exe（{}）", scrcpy_exe.display()));
        }
        let mut cmd = Command::new(scrcpy_exe);
        cmd.args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        if let Some(parent) = scrcpy_exe.parent() {
            cmd.current_dir(parent);
        }
        #[cfg(windows)]
        cmd.creation_flags(CREATE_NO_WINDOW);

        let child = cmd
            .spawn()
            .map_err(|e| format!("啟動 scrcpy.exe 失敗：{e}"))?;
        let pid = child.id().unwrap_or(0);
        self.instances.push(RunningScrcpy {
            serial,
            pid,
            child,
            fullscreen,
            no_window,
            last_win_pos: None,
        });
        Ok(pid)
    }

    pub fn is_running(&self) -> bool {
        !self.instances.is_empty()
    }

    /// 定期更新執行中視窗的實體像素位置，並回收已結束的子程序；回傳需要寫回的 `(WinX, WinY)` 與結束訊息
    pub fn poll_and_reap(&mut self) -> (Option<(i32, i32)>, Vec<String>) {
        let mut saved_pos = None;
        let mut ended_logs = Vec::new();
        let mut keep = Vec::new();

        for mut inst in self.instances.drain(..) {
            if !inst.fullscreen && !inst.no_window && inst.pid != 0 {
                if let Some(pos) = capture_window_pos_for_pid(inst.pid) {
                    inst.last_win_pos = Some(pos);
                }
            }
            match inst.child.try_wait() {
                Ok(Some(status)) => {
                    if let Some(pos) = inst.last_win_pos {
                        saved_pos = Some(pos);
                    }
                    ended_logs.push(format!(
                        "scrcpy 已結束（{}，pid={}，exit={:?}）",
                        inst.serial,
                        inst.pid,
                        status.code()
                    ));
                }
                Ok(None) => keep.push(inst),
                Err(e) => {
                    if let Some(pos) = inst.last_win_pos {
                        saved_pos = Some(pos);
                    }
                    ended_logs.push(format!("scrcpy 狀態檢查異常（{}）：{e}", inst.serial));
                }
            }
        }
        self.instances = keep;
        (saved_pos, ended_logs)
    }

    /// 結束前先擷取所有非全螢幕視窗位置再逐一終止程序
    pub fn stop_all(&mut self) -> (Option<(i32, i32)>, usize) {
        let mut saved_pos = None;
        let count = self.instances.len();
        for mut inst in self.instances.drain(..) {
            if !inst.fullscreen && !inst.no_window && inst.pid != 0 {
                if let Some(pos) = capture_window_pos_for_pid(inst.pid).or(inst.last_win_pos) {
                    saved_pos = Some(pos);
                }
            }
            let _ = inst.child.start_kill();
        }
        (saved_pos, count)
    }
}

/// 透過 Win32 `GetWindowRect` + `ClientToScreen` 讀取指定 PID 主視窗的客戶區實體像素左上角（避免含標題列時往左上漂移，並略過最小化與全螢幕視窗）
#[cfg(windows)]
pub fn capture_window_pos_for_pid(target_pid: u32) -> Option<(i32, i32)> {
    use windows::Win32::Foundation::{BOOL, HWND, LPARAM, POINT, RECT};
    use windows::Win32::Graphics::Gdi::{
        ClientToScreen, GetMonitorInfoW, MonitorFromWindow, MONITORINFO, MONITOR_DEFAULTTONEAREST,
    };
    use windows::Win32::UI::WindowsAndMessaging::{
        EnumWindows, GetWindowRect, GetWindowThreadProcessId, IsIconic, IsWindowVisible,
    };

    struct Search {
        pid: u32,
        found: Option<(i32, i32)>,
    }

    unsafe extern "system" fn enum_win(hwnd: HWND, lparam: LPARAM) -> BOOL {
        let st = &mut *(lparam.0 as *mut Search);
        let mut pid = 0u32;
        GetWindowThreadProcessId(hwnd, Some(&mut pid));
        if pid != st.pid {
            return BOOL(1);
        }
        if !IsWindowVisible(hwnd).as_bool() || IsIconic(hwnd).as_bool() {
            return BOOL(1);
        }
        let mut rect = RECT::default();
        if GetWindowRect(hwnd, &mut rect).is_err() {
            return BOOL(1);
        }
        let w = rect.right - rect.left;
        let h = rect.bottom - rect.top;
        if w < 120 || h < 120 {
            return BOOL(1);
        }
        // 檢查是否佔滿該螢幕（全螢幕不記憶位置）
        let hmon = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
        let mut mi = MONITORINFO {
            cbSize: std::mem::size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        if GetMonitorInfoW(hmon, &mut mi).as_bool() {
            let mr = mi.rcMonitor;
            if rect.left <= mr.left
                && rect.top <= mr.top
                && rect.right >= mr.right
                && rect.bottom >= mr.bottom
            {
                return BOOL(1);
            }
        }
        let mut client_pt = POINT { x: 0, y: 0 };
        if ClientToScreen(hwnd, &mut client_pt).as_bool() {
            st.found = Some((client_pt.x, client_pt.y));
        } else {
            st.found = Some((rect.left, rect.top));
        }
        BOOL(0)
    }

    let mut search = Search {
        pid: target_pid,
        found: None,
    };
    unsafe {
        let ptr = &mut search as *mut Search as isize;
        let _ = EnumWindows(Some(enum_win), LPARAM(ptr));
    }
    search.found
}

#[cfg(not(windows))]
pub fn capture_window_pos_for_pid(_target_pid: u32) -> Option<(i32, i32)> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_labels() -> BTreeMap<String, String> {
        let mut m = BTreeMap::new();
        m.insert("com.phoenix.read".to_string(), "红果免费短剧".to_string());
        m.insert("tv.danmaku.bili".to_string(), "哔哩哔哩".to_string());
        m
    }

    fn assert_no_duplicate_flags(args: &[String]) {
        let mut keys = HashSet::new();
        for a in args {
            if a.starts_with('-') {
                let k = a.split('=').next().unwrap_or(a).to_string();
                assert!(keys.insert(k.clone()), "發現重複旗標：{k}（全部：{args:?}）");
            }
        }
    }

    #[test]
    fn test_camera_mode() {
        let sel = Selection {
            serial: "10AG4C1EUD0029T".to_string(),
            camera_mode: true,
            camera_id: "99".to_string(), // 無效值必須回退為 1
            camera_orientation_deg: 270,
            new_display: true, // 應忽略並記警告，不阻擋
            fps: "30".to_string(),
            stay_awake: true,
            turn_screen_off: true,
            always_on_top: true,
            audio_index: 0,
            borderless: true,
            ..Default::default()
        };
        let (args, warns) = build_args_with_warnings(&sel).expect("camera build_args ok");
        assert_no_duplicate_flags(&args);
        assert_eq!(args[0], "-s");
        assert_eq!(args[1], "10AG4C1EUD0029T");
        assert!(args.contains(&"--video-source=camera".to_string()));
        assert!(args.contains(&"--camera-id=1".to_string()));
        assert!(args.contains(&"--camera-size=1920x1080".to_string()));
        assert!(args.contains(&"--camera-fps=30".to_string()));
        assert!(args.contains(&"--capture-orientation=270".to_string()));
        assert!(args.contains(&"--window-title=scrcpy-camera".to_string()));
        assert!(args.contains(&"--no-control".to_string()));
        assert!(!args.contains(&"--stay-awake".to_string()));
        assert!(!args.contains(&"--turn-screen-off".to_string()));
        assert!(!args.iter().any(|a| a.starts_with("--new-display")));
        assert!(!warns.is_empty());
    }

    #[test]
    fn test_virtual_display_with_app() {
        let sel = Selection {
            serial: "DEV001".to_string(),
            new_display: true,
            new_display_size_text: "2560x1440（16:9）".to_string(),
            new_display_app_text: "红果免费短剧".to_string(),
            app_labels: sample_labels(),
            size: "1080".to_string(), // 虛擬螢幕不該加 --max-size
            fps: "60".to_string(),
            bitrate: "8M".to_string(),
            audio_index: 1,
            ..Default::default()
        };
        let (args, warns) = build_args_with_warnings(&sel).expect("vd+app ok");
        assert_no_duplicate_flags(&args);
        assert!(args.contains(&"--new-display=2560x1440".to_string()));
        assert!(args.contains(&"--start-app=com.phoenix.read".to_string()));
        assert!(args.contains(&"--no-vd-system-decorations".to_string()));
        assert!(!args.iter().any(|a| a.starts_with("--max-size")));
        assert!(args.contains(&"--window-title=scrcpy".to_string()));
        assert!(warns.is_empty());
    }

    #[test]
    fn test_virtual_display_without_app() {
        let sel = Selection {
            serial: "DEV002".to_string(),
            new_display: true,
            new_display_size_text: "2560x1600/240（字大一點）".to_string(),
            new_display_app_text: String::new(),
            app_labels: sample_labels(),
            ..Default::default()
        };
        let (args, warns) = build_args_with_warnings(&sel).expect("vd no app ok");
        assert_no_duplicate_flags(&args);
        assert!(args.contains(&"--new-display=2560x1600/240".to_string()));
        assert!(!args.iter().any(|a| a.starts_with("--start-app")));
        assert!(!args.contains(&"--no-vd-system-decorations".to_string()));
        assert!(!warns.is_empty());
    }

    #[test]
    fn test_virtual_display_invalid_format_aborts() {
        let sel = Selection {
            serial: "DEV002".to_string(),
            new_display: true,
            new_display_size_text: "abc-invalid".to_string(),
            ..Default::default()
        };
        let err = build_args(&sel).expect_err("invalid resolution must fail");
        assert!(err.contains("解析度格式不對"));
    }

    #[test]
    fn test_record_only_mode() {
        let sel = Selection {
            serial: "DEV003".to_string(),
            size: "1080".to_string(),
            fps: "60".to_string(),
            bitrate: "8M".to_string(),
            audio_index: 0,
            stay_awake: true,
            turn_screen_off: true,
            no_window: true,
            record_file: Some(PathBuf::from(r"C:\Videos\scrcpy\V2408A_20261208_060000.mp4")),
            saved_win_pos: Some((100, 200)), // 純錄影不應輸出 --window-x/y
            ..Default::default()
        };
        let args = build_args(&sel).expect("record only ok");
        assert_no_duplicate_flags(&args);
        assert!(args.contains(&"--max-size=1080".to_string()));
        assert!(args.contains(&"--no-window".to_string()));
        assert!(args.contains(&"--no-audio".to_string()));
        assert!(args.contains(&"--record=C:\\Videos\\scrcpy\\V2408A_20261208_060000.mp4".to_string()));
        assert!(!args.iter().any(|a| a.starts_with("--window-x")));
    }

    #[test]
    fn test_borderless_and_fullscreen() {
        let sel = Selection {
            serial: "DEV004".to_string(),
            borderless: true,
            fullscreen: true,
            fullscreen_monitor_pos: Some((1920, 0)),
            saved_win_pos: Some((300, 300)), // 全螢幕優先，不與記憶位置衝突
            clipboard: false,
            ..Default::default()
        };
        let args = build_args(&sel).expect("borderless+fullscreen ok");
        assert_no_duplicate_flags(&args);
        assert!(args.contains(&"--window-borderless".to_string()));
        assert!(args.contains(&"--shortcut-mod=lsuper".to_string()));
        assert!(args.contains(&"--window-x=1920".to_string()));
        assert!(args.contains(&"--window-y=0".to_string()));
        assert!(args.contains(&"--fullscreen".to_string()));
        assert!(args.contains(&"--no-clipboard-autosync".to_string()));
    }

    #[test]
    fn test_audio_four_modes() {
        // 0: --no-audio
        let a0 = build_args(&Selection {
            serial: "S".to_string(),
            audio_index: 0,
            ..Default::default()
        })
        .expect("audio 0");
        assert!(a0.contains(&"--no-audio".to_string()));
        assert_no_duplicate_flags(&a0);

        // 1: 預設（不加音訊旗標）
        let a1 = build_args(&Selection {
            serial: "S".to_string(),
            audio_index: 1,
            ..Default::default()
        })
        .expect("audio 1");
        assert!(!a1.iter().any(|s| s.contains("audio")));
        assert_no_duplicate_flags(&a1);

        // 2: playback + dup
        let a2 = build_args(&Selection {
            serial: "S".to_string(),
            audio_index: 2,
            ..Default::default()
        })
        .expect("audio 2");
        assert!(a2.contains(&"--audio-source=playback".to_string()));
        assert!(a2.contains(&"--audio-dup".to_string()));
        assert_no_duplicate_flags(&a2);

        // 3: mic
        let a3 = build_args(&Selection {
            serial: "S".to_string(),
            audio_index: 3,
            ..Default::default()
        })
        .expect("audio 3");
        assert!(a3.contains(&"--audio-source=mic".to_string()));
        assert_no_duplicate_flags(&a3);
    }
}
