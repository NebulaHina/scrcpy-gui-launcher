#![cfg_attr(all(windows, not(test)), windows_subsystem = "windows")]

mod adb;
mod airplay;
mod app;
mod modes;
mod move_assist;
mod obs;
mod paths;
mod record;
mod scrcpy;
mod settings;
mod ui;

use crate::paths::AppPaths;
use crate::settings::Settings;
use eframe::egui;
use single_instance::SingleInstance;
use std::sync::Arc;
use tracing::{error, info, warn};
use tracing_subscriber::fmt::writer::MakeWriterExt;

pub const APP_WINDOW_TITLE: &str = "scrcpy 啟動器";
const APP_AUMID: &str = "NebulaHina.ScrcpyGui";
const SINGLE_INSTANCE_KEY: &str = "Local\\NebulaHina.ScrcpyGui";

fn main() {
    // 1. 設定程序層級 AUMID，讓工作列識別為 NebulaHina.ScrcpyGui 並顯示大魚圖示
    set_process_aumid(APP_AUMID);

    // 2. 單例防護：重複啟動時將既有的視窗拉到前景，找不到再提示
    let _instance_guard = match SingleInstance::new(SINGLE_INSTANCE_KEY) {
        Ok(inst) if inst.is_single() => Some(inst),
        Ok(_) => {
            if !focus_existing_window(APP_WINDOW_TITLE) {
                show_already_running_box();
            }
            return;
        }
        Err(_) => None,
    };

    // 3. 偵測路徑並初始化日誌（%APPDATA%\scrcpy-gui\logs\app.log）
    let paths = AppPaths::discover();
    let _log_guard = init_logging(&paths);
    info!("scrcpy-gui-rs v{} 啟動中...", env!("CARGO_PKG_VERSION"));
    info!("scrcpy 目錄：{}", paths.scrcpy_dir.display());

    // 4. 載入或從舊版遷移 settings.json
    let settings_res = Settings::load_or_migrate(&paths);
    if let Err(ref e) = settings_res {
        warn!("載入設定檔異常：{e:#}");
    }

    // 5. 建立背景 Tokio runtime
    let rt = match tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(e) => {
            error!("建立 Tokio runtime 失敗：{e:#}");
            return;
        }
    };
    let rt_handle = rt.handle().clone();

    // 6. 建立視窗選項與內嵌 bigfish.ico 64x64 圖示
    let icon_rgba = include_bytes!("../assets/icon_64.rgba").to_vec();
    let viewport = egui::ViewportBuilder::default()
        .with_title(APP_WINDOW_TITLE)
        .with_inner_size([620.0, 880.0])
        .with_min_inner_size([560.0, 720.0])
        .with_drag_and_drop(true)
        .with_icon(Arc::new(egui::IconData {
            rgba: icon_rgba,
            width: 64,
            height: 64,
        }));

    let native_options = eframe::NativeOptions {
        viewport,
        ..Default::default()
    };

    if let Err(e) = eframe::run_native(
        APP_WINDOW_TITLE,
        native_options,
        Box::new(move |cc| Ok(Box::new(app::ScrcpyGuiApp::new(cc, paths, settings_res, rt_handle)))),
    ) {
        error!("啟動 eframe 主視窗失敗：{e}");
    }
}

fn init_logging(paths: &AppPaths) -> Option<tracing_appender::non_blocking::WorkerGuard> {
    if std::fs::create_dir_all(&paths.logs_dir).is_err() {
        return None;
    }
    // 日誌檔可能被殘留的舊實例鎖住；rolling appender 建立失敗會直接 panic，
    // 這裡先試著開一次確認可寫，不能寫就退回只輸出到 stderr，不讓程式起不來。
    if std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(paths.logs_dir.join("app.log"))
        .is_err()
    {
        let _ = tracing_subscriber::fmt().with_ansi(false).try_init();
        return None;
    }
    let file_appender = tracing_appender::rolling::never(&paths.logs_dir, "app.log");
    let (non_blocking, guard) = tracing_appender::non_blocking(file_appender);
    let _ = tracing_subscriber::fmt()
        .with_ansi(false)
        .with_writer(non_blocking.with_max_level(tracing::Level::INFO))
        .try_init();
    Some(guard)
}

#[cfg(windows)]
fn set_process_aumid(aumid: &str) {
    use windows::core::PCWSTR;
    use windows::Win32::UI::Shell::SetCurrentProcessExplicitAppUserModelID;
    let wide: Vec<u16> = aumid.encode_utf16().chain(std::iter::once(0)).collect();
    unsafe {
        let _ = SetCurrentProcessExplicitAppUserModelID(PCWSTR(wide.as_ptr()));
    }
}

#[cfg(not(windows))]
fn set_process_aumid(_aumid: &str) {}

#[cfg(windows)]
fn focus_existing_window(title: &str) -> bool {
    use windows::core::PCWSTR;
    use windows::Win32::UI::WindowsAndMessaging::{
        FindWindowW, SetForegroundWindow, ShowWindow, SW_RESTORE,
    };
    let wide: Vec<u16> = title.encode_utf16().chain(std::iter::once(0)).collect();
    unsafe {
        if let Ok(hwnd) = FindWindowW(PCWSTR::null(), PCWSTR(wide.as_ptr())) {
            if !hwnd.0.is_null() {
                let _ = ShowWindow(hwnd, SW_RESTORE);
                let _ = SetForegroundWindow(hwnd);
                return true;
            }
        }
    }
    false
}

#[cfg(not(windows))]
fn focus_existing_window(_title: &str) -> bool {
    false
}

#[cfg(windows)]
fn show_already_running_box() {
    use windows::core::PCWSTR;
    use windows::Win32::UI::WindowsAndMessaging::{MessageBoxW, MB_ICONINFORMATION, MB_OK};
    let title: Vec<u16> = APP_WINDOW_TITLE
        .encode_utf16()
        .chain(std::iter::once(0))
        .collect();
    let msg: Vec<u16> = "scrcpy 啟動器已經在執行中。"
        .encode_utf16()
        .chain(std::iter::once(0))
        .collect();
    unsafe {
        let _ = MessageBoxW(
            None,
            PCWSTR(msg.as_ptr()),
            PCWSTR(title.as_ptr()),
            MB_OK | MB_ICONINFORMATION,
        );
    }
}

#[cfg(not(windows))]
fn show_already_running_box() {}
