use crate::adb::{self, AdbDevice, AdbError, WirelessResult};
use crate::airplay::{self, AirPlaySettingsForm};
use crate::modes::{self, ModeFields, MODE_CAMERA, MODE_CUSTOM, MODE_NAMES};
use crate::move_assist::{MoveAssistEvent, MoveAssistHandle};
use crate::obs::{self, ObsReport};
use crate::paths::AppPaths;
use crate::record;
use crate::scrcpy::{
    self, MonitorInfo, ScrcpyRunner, Selection, AUDIO_OPTIONS, VIRTUAL_DISPLAY_PRESETS,
};
use crate::settings::{Settings, SettingsLoadOutcome};
use crate::ui::theme::{self, ThemePalette};
use crate::ui::widgets::{
    danger_button, editable_dropdown, glass_button, glass_button_auto, glass_card, primary_button,
    radio_chip, section_title,
};
use crate::APP_WINDOW_TITLE;
use anyhow::Result;
use chrono::Local;
use eframe::egui::{self, Color32, Vec2};
use std::collections::{BTreeMap, VecDeque};
use std::path::PathBuf;
use std::time::{Duration, Instant};
use tokio::runtime::Handle as TokioHandle;
use tokio::sync::mpsc;
use tracing::{error, info, warn};

const MAX_LOG_LINES: usize = 400;

/// 背景非同步任務回傳主 UI 的事件
enum BgEvent {
    DevicesLoaded(Result<Vec<AdbDevice>, AdbError>),
    AppsLoaded(Result<Vec<String>, AdbError>),
    ScreenshotDone(Result<PathBuf, AdbError>),
    PushDone {
        count: usize,
        result: Result<Vec<String>, AdbError>,
    },
    PullDone {
        remote: String,
        result: Result<Vec<String>, AdbError>,
    },
    WirelessDone(Result<WirelessResult, AdbError>),
    MdnsChecked(Result<(Option<String>, String), AdbError>),
    CameraOrientationReady {
        devices: Vec<AdbDevice>,
        deg: u16,
    },
    ObsDone(ObsReport),
    UpdateChecked(Result<Option<String>, AdbError>),
    FolderPicked {
        target: FolderPickTarget,
        path: Option<PathBuf>,
    },
    ImagePicked(Option<PathBuf>),
}

#[derive(Debug, Clone, Copy)]
enum FolderPickTarget {
    Record,
    Shot,
}

/// 單一可變狀態持有者（依 SPEC 模組邊界，所有 UI 與程序狀態集中於此）
pub struct ScrcpyGuiApp {
    paths: AppPaths,
    settings: Settings,
    rt: TokioHandle,
    evt_tx: mpsc::UnboundedSender<BgEvent>,
    evt_rx: mpsc::UnboundedReceiver<BgEvent>,

    // 圖示與背景圖貼圖
    icon_tex: egui::TextureHandle,
    bg_tex: Option<egui::TextureHandle>,
    bg_loaded_path: String,
    last_dark_titlebar: Option<bool>,
    is_elevated: bool,

    // 裝置與 App 清單
    devices: Vec<AdbDevice>,
    selected_device_idx: usize,
    app_labels: BTreeMap<String, String>,
    app_dropdown_items: Vec<String>,
    monitors: Vec<MonitorInfo>,
    vd_preset_strings: Vec<String>,

    // 使用者即時勾選狀態（對齊 Settings）
    mode_index: usize,
    size: String,
    fps: String,
    bitrate: String,
    new_display: bool,
    new_display_size_text: String,
    new_display_app_text: String,
    fullscreen: bool,
    fullscreen_monitor_idx: usize,
    audio_index: usize,
    clipboard: bool,
    stay_awake: bool,
    always_on_top: bool,
    turn_screen_off: bool,
    no_control: bool,
    no_window: bool,
    borderless: bool,
    multi_all: bool,
    record_enabled: bool,
    record_path: String,
    rec_stamp: bool,
    rec_open: bool,
    shot_dir: String,
    cam_id: String,
    ios_min: bool,

    // scrcpy 與 AirPlay 執行狀態
    runner: ScrcpyRunner,
    move_assist: MoveAssistHandle,
    move_rx: mpsc::UnboundedReceiver<MoveAssistEvent>,
    airplay_running: bool,
    last_poll_tick: Instant,
    busy_label: Option<String>,

    // 彈出對話框狀態
    show_pair_dialog: bool,
    pair_addr_input: String,
    pair_code_input: String,
    pair_conn_input: String,

    show_pull_dialog: bool,
    pull_remote_input: String,

    show_color_dialog: bool,
    color_picker_rgb: [u8; 3],
    color_hex_input: String,

    show_airplay_dialog: bool,
    airplay_form: Option<AirPlaySettingsForm>,

    // 狀態列與日誌
    status_line: String,
    status_is_error: bool,
    logs: VecDeque<String>,
}

impl ScrcpyGuiApp {
    pub fn new(
        cc: &eframe::CreationContext<'_>,
        paths: AppPaths,
        settings_res: Result<SettingsLoadOutcome>,
        rt: TokioHandle,
    ) -> Self {
        egui_extras::install_image_loaders(&cc.egui_ctx);
        install_cjk_fonts(&cc.egui_ctx);

        let (evt_tx, evt_rx) = mpsc::unbounded_channel();
        let mut logs = VecDeque::with_capacity(MAX_LOG_LINES);
        let mut status_line = "scrcpy 啟動器就緒".to_string();
        let mut status_is_error = false;

        let settings = match settings_res {
            Ok(outcome) => {
                if let Some(src) = outcome.migrated_from {
                    let msg = format!(
                        "已從舊設定檔遷移：{} → {}",
                        src.display(),
                        paths.settings_path.display()
                    );
                    info!("{msg}");
                    push_log(&mut logs, &msg);
                }
                outcome.settings
            }
            Err(e) => {
                let msg = format!("載入設定失敗（改用預設值）：{e:#}");
                error!("{msg}");
                push_log(&mut logs, &msg);
                status_line = msg;
                status_is_error = true;
                Settings::default()
            }
        };

        let icon_tex = cc.egui_ctx.load_texture(
            "bigfish_header",
            egui::ColorImage::from_rgba_unmultiplied(
                [64, 64],
                include_bytes!("../assets/icon_64.rgba"),
            ),
            egui::TextureOptions::LINEAR,
        );

        let app_labels = scrcpy::load_app_labels(&paths.exe_dir);
        let monitors = scrcpy::list_monitors();
        let vd_preset_strings: Vec<String> = VIRTUAL_DISPLAY_PRESETS
            .iter()
            .map(|s| (*s).to_string())
            .collect();

        // 還原虛擬螢幕尺寸顯示文字（比對預設清單加上比例註記）
        let saved_nd_size = settings.new_display_size.trim().to_string();
        let nd_display_text = vd_preset_strings
            .iter()
            .find(|p| p.starts_with(&saved_nd_size) && !saved_nd_size.is_empty())
            .cloned()
            .unwrap_or_else(|| {
                if saved_nd_size.is_empty() {
                    "2560x1440（16:9）".to_string()
                } else {
                    saved_nd_size
                }
            });

        // 還原虛擬螢幕 App 顯示文字（若存在中文對照就顯示中文）
        let saved_app = settings.new_display_app.trim().to_string();
        let nd_app_text = app_labels
            .get(&saved_app)
            .cloned()
            .unwrap_or(saved_app);

        // 初始 App 下拉清單先填入內嵌對照表的中文名，連線裝置後再用 pm list packages -3 刷新
        let mut init_app_items: Vec<String> = app_labels.values().cloned().collect();
        init_app_items.sort();
        init_app_items.dedup();

        let color_c = theme::parse_argb_hex(&settings.color)
            .unwrap_or(Color32::from_rgb(247, 250, 255));
        let airplay_running = airplay::is_airplay_running();
        let is_elevated = is_process_elevated();
        let initial_borderless = Settings::is_true(&settings.borderless);
        let (move_tx, move_rx) = mpsc::unbounded_channel();
        let move_assist = MoveAssistHandle::start(initial_borderless, move_tx);

        let mut app = Self {
            mode_index: settings.mode_index(),
            size: settings.size.clone(),
            fps: settings.fps.clone(),
            bitrate: settings.br.clone(),
            new_display: Settings::is_true(&settings.new_display),
            new_display_size_text: nd_display_text,
            new_display_app_text: nd_app_text,
            fullscreen: Settings::is_true(&settings.fullscreen),
            fullscreen_monitor_idx: settings
                .fullscreen_monitor_index()
                .min(monitors.len().saturating_sub(1)),
            audio_index: settings.audio_index(),
            clipboard: Settings::is_true(&settings.clipboard),
            stay_awake: true,
            always_on_top: Settings::is_true(&settings.on_top),
            turn_screen_off: false,
            no_control: false,
            no_window: false,
            borderless: initial_borderless,
            multi_all: Settings::is_true(&settings.multi_all),
            record_enabled: Settings::is_true(&settings.record),
            record_path: settings.record_path.clone(),
            rec_stamp: Settings::is_true(&settings.rec_stamp),
            rec_open: Settings::is_true(&settings.rec_open),
            shot_dir: settings.shot_dir.clone(),
            cam_id: if settings.cam_id.trim() == "0" {
                "0".to_string()
            } else {
                "1".to_string()
            },
            ios_min: Settings::is_true(&settings.ios_min),
            color_picker_rgb: [color_c.r(), color_c.g(), color_c.b()],
            color_hex_input: settings.color.clone(),
            paths,
            settings,
            rt,
            evt_tx,
            evt_rx,
            icon_tex,
            bg_tex: None,
            bg_loaded_path: String::new(),
            last_dark_titlebar: None,
            is_elevated,
            devices: Vec::new(),
            selected_device_idx: 0,
            app_labels,
            app_dropdown_items: init_app_items,
            monitors,
            vd_preset_strings,
            runner: ScrcpyRunner::default(),
            move_assist,
            move_rx,
            airplay_running,
            last_poll_tick: Instant::now() - Duration::from_secs(5),
            busy_label: None,
            show_pair_dialog: false,
            pair_addr_input: String::new(),
            pair_code_input: String::new(),
            pair_conn_input: String::new(),
            show_pull_dialog: false,
            pull_remote_input: "/sdcard/Pictures/Screenshots".to_string(),
            show_color_dialog: false,
            show_airplay_dialog: false,
            airplay_form: None,
            status_line,
            status_is_error,
            logs,
        };

        app.log_info(format!(
            "scrcpy-gui-rs v{} 就緒（scrcpy：{}）",
            env!("CARGO_PKG_VERSION"),
            app.paths.scrcpy_dir.display()
        ));
        if app.is_elevated {
            app.log_info(
                "提醒：目前以系統管理員權限執行，Windows UIPI 會阻擋從一般檔案總管拖放傳檔；建議以一般權限執行。",
            );
        }
        app.reload_bg_texture_if_needed(&cc.egui_ctx);
        app.trigger_refresh_devices(&cc.egui_ctx);
        app
    }

    // ==================== 日誌與設定持久化 ====================

    fn log_info(&mut self, msg: impl Into<String>) {
        let s = msg.into();
        info!("{s}");
        push_log(&mut self.logs, &s);
        self.status_line = s;
        self.status_is_error = false;
    }

    fn log_err(&mut self, msg: impl Into<String>) {
        let s = msg.into();
        warn!("{s}");
        push_log(&mut self.logs, &format!("[錯誤] {s}"));
        self.status_line = s;
        self.status_is_error = true;
    }

    fn sync_ui_to_settings(&mut self) {
        self.settings.on_top = Settings::flag_str(self.always_on_top);
        self.settings.new_display = Settings::flag_str(self.new_display);
        // 存進 settings.json 時去比例註記保留乾淨解析度（對齊舊版）
        let clean_nd = self
            .new_display_size_text
            .split('（')
            .next()
            .unwrap_or("")
            .trim()
            .to_string();
        if !clean_nd.is_empty() {
            self.settings.new_display_size = clean_nd;
        }
        self.settings.new_display_app =
            scrcpy::resolve_app_package(&self.new_display_app_text, &self.app_labels)
                .unwrap_or_default();
        self.settings.fullscreen = Settings::flag_str(self.fullscreen);
        self.settings.fullscreen_monitor = self.fullscreen_monitor_idx.to_string();
        self.settings.borderless = Settings::flag_str(self.borderless);
        self.settings.mode = self.mode_index.to_string();
        self.settings.size = self.size.clone();
        self.settings.fps = self.fps.clone();
        self.settings.br = self.bitrate.clone();
        self.settings.audio = self.audio_index.to_string();
        self.settings.clipboard = Settings::flag_str(self.clipboard);
        self.settings.multi_all = Settings::flag_str(self.multi_all);
        self.settings.ios_min = Settings::flag_str(self.ios_min);
        self.settings.record = Settings::flag_str(self.record_enabled);
        self.settings.record_path = self.record_path.clone();
        self.settings.cam_id = self.cam_id.clone();
        self.settings.rec_stamp = Settings::flag_str(self.rec_stamp);
        self.settings.rec_open = Settings::flag_str(self.rec_open);
        self.settings.shot_dir = self.shot_dir.clone();
    }

    fn persist_settings(&mut self) {
        self.sync_ui_to_settings();
        if let Err(e) = self.settings.save(&self.paths.settings_path) {
            self.log_err(format!("儲存設定失敗：{e:#}"));
        }
    }

    fn mark_custom_and_save(&mut self) {
        self.mode_index = MODE_CUSTOM;
        self.persist_settings();
    }

    fn current_device(&self) -> Option<&AdbDevice> {
        self.devices.get(self.selected_device_idx)
    }

    fn reload_bg_texture_if_needed(&mut self, ctx: &egui::Context) {
        let resolved = self.paths.resolve_bg_image(&self.settings.image);
        let key = resolved
            .as_ref()
            .map(|p| p.to_string_lossy().to_string())
            .unwrap_or_default();
        if key == self.bg_loaded_path {
            return;
        }
        self.bg_loaded_path = key.clone();
        self.bg_tex = None;
        let Some(img_path) = resolved else {
            return;
        };
        match std::fs::read(&img_path)
            .ok()
            .and_then(|bytes| image::load_from_memory(&bytes).ok())
        {
            Some(img) => {
                let rgba = img.to_rgba8();
                let (w, h) = rgba.dimensions();
                let color_img = egui::ColorImage::from_rgba_unmultiplied(
                    [w as usize, h as usize],
                    rgba.as_raw(),
                );
                let tex =
                    ctx.load_texture("custom_bg_image", color_img, egui::TextureOptions::LINEAR);
                self.bg_tex = Some(tex);
            }
            None => {
                self.log_err(format!("背景圖載入失敗：{}", img_path.display()));
            }
        }
    }

    // ==================== 背景指令觸發 ====================

    fn trigger_refresh_devices(&mut self, ctx: &egui::Context) {
        let adb_exe = self.paths.adb_exe.clone();
        let tx = self.evt_tx.clone();
        let repaint = ctx.clone();
        self.rt.spawn(async move {
            let res = adb::list_devices(&adb_exe).await;
            let _ = tx.send(BgEvent::DevicesLoaded(res));
            repaint.request_repaint();
        });
    }

    fn trigger_refresh_apps(&mut self, ctx: &egui::Context) {
        let Some(dev) = self.current_device() else {
            self.log_err("尚未連接裝置，無法取得 App 清單");
            return;
        };
        let adb_exe = self.paths.adb_exe.clone();
        let serial = dev.serial.clone();
        let tx = self.evt_tx.clone();
        let repaint = ctx.clone();
        self.log_info(format!("正在讀取 {} 的已安裝 App 清單…", dev.display_label()));
        self.rt.spawn(async move {
            let res = adb::list_third_party_packages(&adb_exe, &serial).await;
            let _ = tx.send(BgEvent::AppsLoaded(res));
            repaint.request_repaint();
        });
    }

    fn trigger_start_scrcpy(&mut self, ctx: &egui::Context) {
        let targets: Vec<AdbDevice> = if self.multi_all {
            if self.devices.is_empty() {
                self.log_err("沒有可用裝置，請先插線或連線後按「重新整理」");
                return;
            }
            self.devices.clone()
        } else {
            let Some(dev) = self.current_device().cloned() else {
                self.log_err("沒有可用裝置，請先插線或連線後按「重新整理」");
                return;
            };
            vec![dev]
        };

        self.persist_settings();

        if self.mode_index == MODE_CAMERA {
            // 相機模式先在背景詢問手機旋轉角度，取得後立刻啟動 scrcpy 與 OBS 虛擬攝影機
            let adb_exe = self.paths.adb_exe.clone();
            let first_serial = targets[0].serial.clone();
            let tx = self.evt_tx.clone();
            let repaint = ctx.clone();
            self.busy_label = Some("偵測手機方向…".to_string());
            self.rt.spawn(async move {
                let rot = adb::get_device_rotation(&adb_exe, &first_serial)
                    .await
                    .unwrap_or(0);
                let deg = adb::rotation_to_capture_orientation(rot);
                let _ = tx.send(BgEvent::CameraOrientationReady {
                    devices: targets,
                    deg,
                });
                repaint.request_repaint();
            });
        } else {
            self.spawn_scrcpy_for_devices(targets, 270, ctx);
        }
    }

    fn spawn_scrcpy_for_devices(
        &mut self,
        targets: Vec<AdbDevice>,
        cam_deg: u16,
        ctx: &egui::Context,
    ) {
        let multi = targets.len() > 1;
        let mut first_record_file: Option<PathBuf> = None;
        let monitor_pos = self
            .monitors
            .get(self.fullscreen_monitor_idx)
            .or_else(|| self.monitors.first())
            .map(MonitorInfo::fullscreen_anchor);

        let mut launched = 0usize;
        for (idx, dev) in targets.iter().enumerate() {
            let rec_file = if self.record_enabled {
                let multi_n = if multi { Some(idx + 1) } else { None };
                match record::build_record_path(
                    &self.record_path,
                    &dev.file_model_name(),
                    self.rec_stamp,
                    multi_n,
                ) {
                    Ok(p) => {
                        if first_record_file.is_none() {
                            first_record_file = Some(p.clone());
                        }
                        Some(p)
                    }
                    Err(e) => {
                        self.log_err(format!("準備錄影路徑失敗：{e:#}"));
                        return;
                    }
                }
            } else {
                None
            };

            let offset = if multi {
                ((idx as i32) * 36, (idx as i32) * 36)
            } else {
                (0, 0)
            };

            let sel = Selection {
                serial: dev.serial.clone(),
                camera_mode: self.mode_index == MODE_CAMERA,
                camera_id: self.cam_id.clone(),
                camera_orientation_deg: cam_deg,
                new_display: self.new_display,
                new_display_size_text: self.new_display_size_text.clone(),
                new_display_app_text: self.new_display_app_text.clone(),
                app_labels: self.app_labels.clone(),
                size: self.size.clone(),
                fps: self.fps.clone(),
                bitrate: self.bitrate.clone(),
                audio_index: self.audio_index,
                clipboard: self.clipboard,
                stay_awake: self.stay_awake,
                always_on_top: self.always_on_top,
                turn_screen_off: self.turn_screen_off,
                no_control: self.no_control,
                no_window: self.no_window,
                borderless: self.borderless,
                fullscreen: self.fullscreen,
                fullscreen_monitor_pos: monitor_pos,
                record_file: rec_file.clone(),
                saved_win_pos: self.settings.win_pos(),
                win_offset: offset,
            };

            let (args, warnings) = match scrcpy::build_args_with_warnings(&sel) {
                Ok(pair) => pair,
                Err(msg) => {
                    self.log_err(msg);
                    return;
                }
            };
            for w in warnings {
                self.log_info(w);
            }

            match self.runner.spawn(
                &self.paths.scrcpy_exe,
                dev.serial.clone(),
                &args,
                self.fullscreen,
                self.no_window,
            ) {
                Ok(pid) => {
                    launched += 1;
                    let arg_preview = args.join(" ");
                    self.log_info(format!(
                        "已啟動 scrcpy（{}，pid={pid}）：{arg_preview}",
                        dev.display_label()
                    ));
                }
                Err(e) => {
                    self.log_err(e);
                }
            }
        }

        if launched > 0 {
            if let Some(ref rec_path) = first_record_file {
                self.log_info(format!("錄影輸出：{}", rec_path.display()));
                if self.rec_open {
                    let target_dir = rec_path
                        .parent()
                        .unwrap_or_else(|| std::path::Path::new("."));
                    if let Err(e) = record::open_in_explorer(target_dir, false) {
                        self.log_err(format!("開啟錄影資料夾失敗：{e:#}"));
                    }
                }
            }

            if self.mode_index == MODE_CAMERA {
                let portrait = cam_deg == 90 || cam_deg == 270;
                let tx = self.evt_tx.clone();
                let repaint = ctx.clone();
                self.rt.spawn(async move {
                    let report = obs::start_obs_virtual_cam(portrait).await;
                    let _ = tx.send(BgEvent::ObsDone(report));
                    repaint.request_repaint();
                });
            }
        }
    }

    fn trigger_stop_scrcpy(&mut self) {
        let (saved_pos, count) = self.runner.stop_all();
        if let Some((x, y)) = saved_pos {
            self.settings.set_win_pos(x, y);
            self.persist_settings();
            self.log_info(format!("已記住視窗位置 ({x}, {y})"));
        }
        if count > 0 {
            self.log_info(format!("已停止 {count} 個 scrcpy 視窗"));
        } else {
            self.log_info("目前沒有執行中的 scrcpy 視窗");
        }
    }

    fn trigger_screenshot(&mut self, ctx: &egui::Context) {
        let Some(dev) = self.current_device().cloned() else {
            self.log_err("沒有可用裝置，無法截圖");
            return;
        };
        let dest = match record::build_screenshot_path(&self.shot_dir, &dev.file_model_name()) {
            Ok(p) => p,
            Err(e) => {
                self.log_err(format!("建立截圖路徑失敗：{e:#}"));
                return;
            }
        };
        let adb_exe = self.paths.adb_exe.clone();
        let serial = dev.serial;
        let tx = self.evt_tx.clone();
        let repaint = ctx.clone();
        self.busy_label = Some("截圖中…".to_string());
        self.log_info(format!("正在擷取螢幕截圖 → {}", dest.display()));
        self.rt.spawn(async move {
            let res = adb::screencap_png(&adb_exe, &serial, &dest).await;
            let _ = tx.send(BgEvent::ScreenshotDone(res));
            repaint.request_repaint();
        });
    }

    fn trigger_push_files(&mut self, files: Vec<PathBuf>, ctx: &egui::Context) {
        if files.is_empty() {
            return;
        }
        let Some(dev) = self.current_device().cloned() else {
            self.log_err("沒有可用裝置，無法傳送拖放的檔案");
            return;
        };
        let count = files.len();
        let adb_exe = self.paths.adb_exe.clone();
        let serial = dev.serial;
        let tx = self.evt_tx.clone();
        let repaint = ctx.clone();
        self.busy_label = Some(format!("傳送 {count} 個檔案中…"));
        self.log_info(format!(
            "開始傳送 {count} 個檔案至 /sdcard/Download/…"
        ));
        self.rt.spawn(async move {
            let res = adb::push_files(&adb_exe, &serial, &files).await;
            let _ = tx.send(BgEvent::PushDone { count, result: res });
            repaint.request_repaint();
        });
    }

    fn trigger_pull_remote(&mut self, remote: String, ctx: &egui::Context) {
        let Some(dev) = self.current_device().cloned() else {
            self.log_err("沒有可用裝置，無法從手機取回檔案");
            return;
        };
        let dest_dir = record::resolve_shot_dir(&self.shot_dir);
        let adb_exe = self.paths.adb_exe.clone();
        let serial = dev.serial;
        let tx = self.evt_tx.clone();
        let repaint = ctx.clone();
        self.busy_label = Some("取回檔案中…".to_string());
        self.log_info(format!("開始從手機取回：{remote} → {}", dest_dir.display()));
        self.rt.spawn(async move {
            let res = adb::pull_path(&adb_exe, &serial, &remote, &dest_dir).await;
            let _ = tx.send(BgEvent::PullDone {
                remote,
                result: res,
            });
            repaint.request_repaint();
        });
    }

    fn trigger_wireless_switch(&mut self, ctx: &egui::Context) {
        let Some(dev) = self.current_device().cloned() else {
            self.log_err("請先以 USB 接上手機，或按「無線配對…」使用 Android 11+ 全無線配對");
            return;
        };
        let adb_exe = self.paths.adb_exe.clone();
        let serial = dev.serial;
        let tx = self.evt_tx.clone();
        let repaint = ctx.clone();
        self.busy_label = Some("切換無線中…".to_string());
        self.log_info("正在切換到無線 ADB 模式（約 3–5 秒）…");
        self.rt.spawn(async move {
            let res = adb::wireless_switch(&adb_exe, &serial).await;
            let _ = tx.send(BgEvent::WirelessDone(res));
            repaint.request_repaint();
        });
    }

    fn open_pair_dialog(&mut self, ctx: &egui::Context) {
        self.show_pair_dialog = true;
        let adb_exe = self.paths.adb_exe.clone();
        let tx = self.evt_tx.clone();
        let repaint = ctx.clone();
        self.rt.spawn(async move {
            let res = adb::mdns_find_connect_addr(&adb_exe).await;
            let _ = tx.send(BgEvent::MdnsChecked(res));
            repaint.request_repaint();
        });
    }

    fn trigger_wireless_pair(&mut self, ctx: &egui::Context) {
        let adb_exe = self.paths.adb_exe.clone();
        let pair_addr = self.pair_addr_input.clone();
        let code = self.pair_code_input.clone();
        let conn_addr = self.pair_conn_input.clone();
        let tx = self.evt_tx.clone();
        let repaint = ctx.clone();
        self.show_pair_dialog = false;
        self.busy_label = Some("無線配對連線中…".to_string());
        self.log_info("正在執行無線配對與連線…");
        self.rt.spawn(async move {
            let res = adb::wireless_pair_and_connect(&adb_exe, &pair_addr, &code, &conn_addr).await;
            let _ = tx.send(BgEvent::WirelessDone(res));
            repaint.request_repaint();
        });
    }

    fn trigger_check_update(&mut self, ctx: &egui::Context) {
        let Some(gh_exe) = AppPaths::find_gh_exe() else {
            self.log_info(format!(
                "目前版本 v{}（找不到 gh.exe，已略過 GitHub 更新檢查）",
                env!("CARGO_PKG_VERSION")
            ));
            return;
        };
        let tx = self.evt_tx.clone();
        let repaint = ctx.clone();
        self.log_info("正在透過 gh.exe 檢查 GitHub 最新版本…");
        self.rt.spawn(async move {
            let res = adb::check_github_latest_release(&gh_exe).await;
            let _ = tx.send(BgEvent::UpdateChecked(res));
            repaint.request_repaint();
        });
    }

    fn trigger_pick_folder(&mut self, target: FolderPickTarget, ctx: &egui::Context) {
        let tx = self.evt_tx.clone();
        let repaint = ctx.clone();
        std::thread::spawn(move || {
            let picked = rfd::FileDialog::new().pick_folder();
            let _ = tx.send(BgEvent::FolderPicked {
                target,
                path: picked,
            });
            repaint.request_repaint();
        });
    }

    fn trigger_pick_bg_image(&mut self, ctx: &egui::Context) {
        let tx = self.evt_tx.clone();
        let repaint = ctx.clone();
        std::thread::spawn(move || {
            let picked = rfd::FileDialog::new()
                .add_filter("圖片檔案", &["png", "jpg", "jpeg", "webp", "bmp", "gif"])
                .pick_file();
            let _ = tx.send(BgEvent::ImagePicked(picked));
            repaint.request_repaint();
        });
    }

    // ==================== 事件回收與定時輪詢 ====================

    fn drain_bg_events(&mut self, ctx: &egui::Context) {
        self.move_assist.set_enabled(self.borderless);
        while let Ok(mev) = self.move_rx.try_recv() {
            match mev {
                MoveAssistEvent::Log(msg) => self.log_info(msg),
                MoveAssistEvent::SaveWinPos(x, y) => {
                    self.settings.set_win_pos(x, y);
                    self.persist_settings();
                    self.log_info(format!("已記住無邊框視窗位置 ({x}, {y})"));
                }
            }
        }

        while let Ok(ev) = self.evt_rx.try_recv() {
            match ev {
                BgEvent::DevicesLoaded(res) => match res {
                    Ok(list) => {
                        let prev_serial = self.current_device().map(|d| d.serial.clone());
                        let count = list.len();
                        self.devices = list;
                        if let Some(prev) = prev_serial {
                            self.selected_device_idx = self
                                .devices
                                .iter()
                                .position(|d| d.serial == prev)
                                .unwrap_or(0);
                        } else {
                            self.selected_device_idx = 0;
                        }
                        if count == 0 {
                            self.log_info("裝置重新整理完成：目前沒有偵測到已授權的 Android 裝置");
                        } else {
                            let names: Vec<String> =
                                self.devices.iter().map(AdbDevice::display_label).collect();
                            self.log_info(format!(
                                "偵測到 {count} 台裝置：{}",
                                names.join("、")
                            ));
                        }
                    }
                    Err(e) => self.log_err(format!("列出裝置失敗：{e}")),
                },
                BgEvent::AppsLoaded(res) => match res {
                    Ok(pkgs) => {
                        let mut items = Vec::with_capacity(pkgs.len());
                        let mut named = 0usize;
                        for pkg in &pkgs {
                            if let Some(lbl) = self.app_labels.get(pkg) {
                                named += 1;
                                if items.iter().any(|x: &String| x == lbl) {
                                    items.push(format!("{lbl}（{pkg}）"));
                                } else {
                                    items.push(lbl.clone());
                                }
                            } else {
                                items.push(pkg.clone());
                            }
                        }
                        items.sort();
                        self.app_dropdown_items = items;
                        self.log_info(format!(
                            "App 清單已更新：共 {} 個第三方套件（{named} 個有中文名稱）",
                            pkgs.len()
                        ));
                    }
                    Err(e) => self.log_err(format!("讀取 App 清單失敗：{e}")),
                },
                BgEvent::ScreenshotDone(res) => {
                    self.busy_label = None;
                    match res {
                        Ok(path) => {
                            self.log_info(format!("截圖已儲存：{}", path.display()));
                            if self.rec_open {
                                let _ = record::open_in_explorer(&path, true);
                            }
                        }
                        Err(e) => self.log_err(format!("截圖失敗：{e}")),
                    }
                }
                BgEvent::PushDone { count, result } => {
                    self.busy_label = None;
                    match result {
                        Ok(lines) => {
                            for l in &lines {
                                push_log(&mut self.logs, &format!("  {l}"));
                            }
                            self.log_info(format!(
                                "已傳送 {count} 個檔案至手機 /sdcard/Download/"
                            ));
                        }
                        Err(e) => self.log_err(format!("傳送檔案失敗：{e}")),
                    }
                }
                BgEvent::PullDone { remote, result } => {
                    self.busy_label = None;
                    match result {
                        Ok(lines) => {
                            for l in &lines {
                                push_log(&mut self.logs, &format!("  {l}"));
                            }
                            self.log_info(format!("取回完成：{remote}（按「開資料夾」檢視）"));
                        }
                        Err(e) => self.log_err(format!("取回失敗：{e}")),
                    }
                }
                BgEvent::WirelessDone(res) => {
                    self.busy_label = None;
                    match res {
                        Ok(wr) => {
                            for l in wr.logs {
                                push_log(&mut self.logs, &l);
                            }
                            self.log_info(format!(
                                "無線連線成功：{}（現在可拔線並使用）",
                                wr.connected_addr
                            ));
                            self.trigger_refresh_devices(ctx);
                        }
                        Err(e) => self.log_err(format!("無線連線失敗：{e}")),
                    }
                }
                BgEvent::MdnsChecked(res) => {
                    if let Ok((Some(addr), _)) = res {
                        if self.pair_conn_input.trim().is_empty() {
                            self.pair_conn_input = addr;
                        }
                    }
                }
                BgEvent::CameraOrientationReady { devices, deg } => {
                    self.busy_label = None;
                    self.log_info(format!("偵測到手機方向，套用 --capture-orientation={deg}"));
                    self.spawn_scrcpy_for_devices(devices, deg, ctx);
                }
                BgEvent::ObsDone(report) => {
                    for m in report.messages {
                        self.log_info(m);
                    }
                    for w in report.warnings {
                        self.log_info(w);
                    }
                }
                BgEvent::UpdateChecked(res) => match res {
                    Ok(Some(tag)) => {
                        let cur = env!("CARGO_PKG_VERSION");
                        let clean_tag = tag.trim_start_matches('v');
                        if clean_tag == cur {
                            self.log_info(format!("目前已是最新版本（v{cur}）"));
                        } else {
                            self.log_info(format!(
                                "發現遠端 Release：{tag}（目前本機為 v{cur}）"
                            ));
                        }
                    }
                    Ok(None) => {
                        self.log_info(format!(
                            "目前版本 v{}（GitHub 尚未查詢到更新版本）",
                            env!("CARGO_PKG_VERSION")
                        ));
                    }
                    Err(e) => self.log_err(format!("檢查更新失敗：{e}")),
                },
                BgEvent::FolderPicked { target, path } => {
                    if let Some(p) = path {
                        let s = p.to_string_lossy().to_string();
                        match target {
                            FolderPickTarget::Record => {
                                self.record_path = s.clone();
                                self.persist_settings();
                                self.log_info(format!("錄影輸出資料夾已設為：{s}"));
                            }
                            FolderPickTarget::Shot => {
                                self.shot_dir = s.clone();
                                self.persist_settings();
                                self.log_info(format!("截圖資料夾已設為：{s}"));
                            }
                        }
                    }
                }
                BgEvent::ImagePicked(opt) => {
                    if let Some(p) = opt {
                        self.settings.image = p.to_string_lossy().to_string();
                        self.settings.theme = "image".to_string();
                        self.persist_settings();
                        self.reload_bg_texture_if_needed(ctx);
                        self.log_info(format!("已套用背景圖：{}", p.display()));
                    }
                }
            }
        }
    }

    fn poll_background_processes(&mut self) {
        if self.last_poll_tick.elapsed() < Duration::from_millis(500) {
            return;
        }
        self.last_poll_tick = Instant::now();

        let (saved_pos, ended) = self.runner.poll_and_reap();
        if let Some((x, y)) = saved_pos {
            self.settings.set_win_pos(x, y);
            self.persist_settings();
            push_log(&mut self.logs, &format!("已記住鏡像視窗位置 ({x}, {y})"));
        }
        for line in ended {
            self.log_info(line);
        }

        self.airplay_running = airplay::is_airplay_running();
    }

    // ==================== 模式套用 ====================

    fn apply_selected_mode(&mut self, idx: usize) {
        let mut fields = ModeFields {
            mode_index: idx,
            size: self.size.clone(),
            fps: self.fps.clone(),
            bitrate: self.bitrate.clone(),
            new_display: self.new_display,
            new_display_size_text: self.new_display_size_text.clone(),
            stay_awake: self.stay_awake,
            always_on_top: self.always_on_top,
            turn_screen_off: self.turn_screen_off,
            audio_index: self.audio_index,
            no_control: self.no_control,
            no_window: self.no_window,
            borderless: self.borderless,
            record: self.record_enabled,
        };
        if let Some(summary) = modes::apply_mode(idx, &mut fields) {
            self.mode_index = fields.mode_index;
            self.size = fields.size;
            self.fps = fields.fps;
            self.bitrate = fields.bitrate;
            self.new_display = fields.new_display;
            self.new_display_size_text = fields.new_display_size_text;
            self.stay_awake = fields.stay_awake;
            self.always_on_top = fields.always_on_top;
            self.turn_screen_off = fields.turn_screen_off;
            self.audio_index = fields.audio_index;
            self.no_control = fields.no_control;
            self.no_window = fields.no_window;
            self.borderless = fields.borderless;
            self.record_enabled = fields.record;
            self.persist_settings();
            self.log_info(summary);
        } else {
            self.mode_index = MODE_CUSTOM;
            self.persist_settings();
        }
    }

    // ==================== 彈出對話框繪製 ====================

    fn render_dialogs(&mut self, ctx: &egui::Context, p: &ThemePalette) {
        // 1. 無線配對對話框（Android 11+）
        if self.show_pair_dialog {
            let mut open = self.show_pair_dialog;
            let mut do_pair = false;
            egui::Window::new("無線配對（Android 11+）")
                .collapsible(false)
                .resizable(false)
                .open(&mut open)
                .anchor(egui::Align2::CENTER_CENTER, Vec2::ZERO)
                .show(ctx, |ui| {
                    ui.set_width(390.0);
                    egui::Grid::new("pair_grid")
                        .num_columns(2)
                        .spacing([10.0, 6.0])
                        .show(ui, |ui| {
                            ui.label("配對位址 (IP:埠)");
                            ui.add(
                                egui::TextEdit::singleline(&mut self.pair_addr_input)
                                    .hint_text("例：192.168.1.50:37123")
                                    .desired_width(235.0),
                            );
                            ui.end_row();

                            ui.label("配對碼 (6 位)");
                            ui.add(
                                egui::TextEdit::singleline(&mut self.pair_code_input)
                                    .hint_text("6 位數字")
                                    .desired_width(235.0),
                            );
                            ui.end_row();

                            ui.label("連線位址 (可留空)");
                            ui.add(
                                egui::TextEdit::singleline(&mut self.pair_conn_input)
                                    .hint_text("留空自動從 mDNS 尋找")
                                    .desired_width(235.0),
                            );
                            ui.end_row();
                        });
                    ui.add_space(6.0);
                    ui.label(
                        egui::RichText::new(
                            "手機：設定 → 開發者選項 → 無線偵錯 → 使用配對碼配對。\n已配對過可直接只填「連線位址」或留空走 mDNS。",
                        )
                        .size(11.5)
                        .color(p.tip),
                    );
                    ui.add_space(8.0);
                    ui.horizontal(|ui| {
                        if primary_button(ui, "配對並連線", p, Vec2::new(120.0, 30.0)).clicked() {
                            do_pair = true;
                        }
                        if glass_button(ui, "取消", p, Vec2::new(76.0, 30.0)).clicked() {
                            self.show_pair_dialog = false;
                        }
                    });
                });
            if !open {
                self.show_pair_dialog = false;
            }
            if do_pair {
                self.trigger_wireless_pair(ctx);
            }
        }

        // 2. 從手機取回檔案對話框（adb pull）
        if self.show_pull_dialog {
            let mut open = self.show_pull_dialog;
            let mut do_pull = false;
            egui::Window::new("從手機取回檔案（adb pull）")
                .collapsible(false)
                .resizable(false)
                .open(&mut open)
                .anchor(egui::Align2::CENTER_CENTER, Vec2::ZERO)
                .show(ctx, |ui| {
                    ui.set_width(430.0);
                    ui.label("手機上的檔案或資料夾路徑：");
                    ui.add(
                        egui::TextEdit::singleline(&mut self.pull_remote_input)
                            .desired_width(415.0),
                    );
                    ui.add_space(4.0);
                    ui.horizontal_wrapped(|ui| {
                        for preset in [
                            "/sdcard/Pictures/Screenshots",
                            "/sdcard/DCIM/Camera",
                            "/sdcard/Download",
                        ] {
                            if glass_button_auto(ui, preset, p, 24.0).clicked() {
                                self.pull_remote_input = preset.to_string();
                            }
                        }
                    });
                    ui.add_space(8.0);
                    ui.horizontal(|ui| {
                        if primary_button(ui, "開始取回", p, Vec2::new(100.0, 30.0)).clicked() {
                            do_pull = true;
                        }
                        if glass_button(ui, "取消", p, Vec2::new(76.0, 30.0)).clicked() {
                            self.show_pull_dialog = false;
                        }
                    });
                });
            if !open {
                self.show_pull_dialog = false;
            }
            if do_pull {
                let remote = self.pull_remote_input.clone();
                self.show_pull_dialog = false;
                self.trigger_pull_remote(remote, ctx);
            }
        }

        // 3. 自訂底色選擇器（#AARRGGBB）
        if self.show_color_dialog {
            let mut open = self.show_color_dialog;
            let mut apply_col = false;
            egui::Window::new("選擇視窗底色")
                .collapsible(false)
                .resizable(false)
                .open(&mut open)
                .anchor(egui::Align2::CENTER_CENTER, Vec2::ZERO)
                .show(ctx, |ui| {
                    ui.set_width(300.0);
                    if ui
                        .color_edit_button_srgb(&mut self.color_picker_rgb)
                        .changed()
                    {
                        let c = Color32::from_rgb(
                            self.color_picker_rgb[0],
                            self.color_picker_rgb[1],
                            self.color_picker_rgb[2],
                        );
                        self.color_hex_input = theme::to_argb_hex(c);
                    }
                    ui.add_space(6.0);
                    ui.horizontal(|ui| {
                        ui.label("色碼 (#AARRGGBB)");
                        if ui
                            .add(
                                egui::TextEdit::singleline(&mut self.color_hex_input)
                                    .desired_width(120.0),
                            )
                            .changed()
                        {
                            if let Some(c) = theme::parse_argb_hex(&self.color_hex_input) {
                                self.color_picker_rgb = [c.r(), c.g(), c.b()];
                            }
                        }
                    });
                    ui.add_space(8.0);
                    ui.horizontal(|ui| {
                        if primary_button(ui, "套用底色", p, Vec2::new(96.0, 28.0)).clicked() {
                            apply_col = true;
                        }
                        if glass_button(ui, "取消", p, Vec2::new(70.0, 28.0)).clicked() {
                            self.show_color_dialog = false;
                        }
                    });
                });
            if !open {
                self.show_color_dialog = false;
            }
            if apply_col {
                let c = Color32::from_rgb(
                    self.color_picker_rgb[0],
                    self.color_picker_rgb[1],
                    self.color_picker_rgb[2],
                );
                let hex = theme::to_argb_hex(c);
                self.settings.color = hex.clone();
                if self.settings.image.trim().is_empty() {
                    self.settings.theme = "custom".to_string();
                }
                self.persist_settings();
                self.show_color_dialog = false;
                self.log_info(format!("已套用自訂底色：{hex}"));
            }
        }

        // 4. AirPlay 接收端 INI 設定視窗
        if self.show_airplay_dialog {
            let mut open = self.show_airplay_dialog;
            let mut save_clicked = false;
            let mut cancel_clicked = false;
            egui::Window::new("AirPlay 接收端設定（airplay_settings.ini）")
                .collapsible(false)
                .resizable(false)
                .open(&mut open)
                .anchor(egui::Align2::CENTER_CENTER, Vec2::ZERO)
                .show(ctx, |ui| {
                    ui.set_width(430.0);
                    if let Some(ref mut form) = self.airplay_form {
                        ui.label("接收器名稱（僅支援英數與 ASCII，iPad 鏡像清單顯示）");
                        ui.add(
                            egui::TextEdit::singleline(&mut form.device_name).desired_width(340.0),
                        );
                        ui.add_space(6.0);
                        ui.horizontal(|ui| {
                            ui.label("AirPlay 解析度：");
                            if ui.radio(form.match_monitor, "跟隨主螢幕").clicked() {
                                form.match_monitor = true;
                            }
                            if ui.radio(!form.match_monitor, "自訂").clicked() {
                                form.match_monitor = false;
                            }
                            ui.add_enabled(
                                !form.match_monitor,
                                egui::TextEdit::singleline(&mut form.custom_width)
                                    .desired_width(56.0),
                            );
                            ui.label("x");
                            ui.add_enabled(
                                !form.match_monitor,
                                egui::TextEdit::singleline(&mut form.custom_height)
                                    .desired_width(56.0),
                            );
                        });
                        ui.add_space(6.0);
                        ui.checkbox(&mut form.auto_fullscreen, "裝置連線時自動全螢幕");
                        ui.checkbox(
                            &mut form.minimize_on_close,
                            "關閉視窗時縮到系統匣（不結束）",
                        );
                        ui.checkbox(&mut form.hide_on_disconnect, "斷線後縮到系統匣");
                        ui.checkbox(
                            &mut form.require_pin,
                            "需要 PIN（對方需取得同意才能連線）",
                        );
                        ui.checkbox(&mut form.hide_pin, "PIN 不要被螢幕錄影拍到");
                        ui.add_space(4.0);
                        ui.label(
                            egui::RichText::new("修改後若接收端正在執行，請先停止再重啟才會套用。")
                                .size(11.5)
                                .color(p.tip),
                        );
                        ui.add_space(8.0);
                        ui.horizontal(|ui| {
                            if primary_button(ui, "儲存 INI", p, Vec2::new(96.0, 30.0)).clicked() {
                                save_clicked = true;
                            }
                            if glass_button(ui, "取消", p, Vec2::new(76.0, 30.0)).clicked() {
                                cancel_clicked = true;
                            }
                        });
                    }
                });
            if !open || cancel_clicked {
                self.show_airplay_dialog = false;
            }
            if save_clicked {
                let ini_path = airplay::ini_path_for(&self.paths.find_airplay_exe());
                if let Some(ref mut form) = self.airplay_form {
                    match form.apply_and_save(&ini_path) {
                        Ok(msg) => {
                            self.show_airplay_dialog = false;
                            self.log_info(msg);
                            if airplay::is_airplay_running() {
                                self.log_info("接收端正在執行：請按「停止接收端」再重啟以套用新設定");
                            }
                        }
                        Err(err) => self.log_err(err),
                    }
                }
            }
        }
    }
}

impl eframe::App for ScrcpyGuiApp {
    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        self.drain_bg_events(ctx);
        self.poll_background_processes();

        // 處理拖放檔案至視窗 → 直接走背景 adb push 到 /sdcard/Download/
        let dropped: Vec<PathBuf> = ctx.input(|i| {
            i.raw
                .dropped_files
                .iter()
                .filter_map(|f| f.path.clone())
                .collect()
        });
        if !dropped.is_empty() {
            self.trigger_push_files(dropped, ctx);
        }
        let hovering_files = ctx.input(|i| !i.raw.hovered_files.is_empty());

        let palette = ThemePalette::from_config(&self.settings.color, self.bg_tex.is_some());
        theme::apply_theme(ctx, &palette);
        if self.last_dark_titlebar != Some(palette.is_dark) {
            theme::sync_native_titlebar_dark(APP_WINDOW_TITLE, palette.is_dark);
            self.last_dark_titlebar = Some(palette.is_dark);
        }
        theme::paint_window_background(ctx, &palette, self.bg_tex.as_ref());

        // 定期重繪以即時追蹤 scrcpy / AirPlay 狀態與視窗位置
        ctx.request_repaint_after(if self.runner.is_running() || self.busy_label.is_some() {
            Duration::from_millis(350)
        } else {
            Duration::from_secs(1)
        });

        // 底部狀態列
        egui::TopBottomPanel::bottom("status_bar")
            .frame(
                egui::Frame::none()
                    .fill(palette.card_fill)
                    .stroke(egui::Stroke::new(1.0_f32, palette.card_stroke))
                    .inner_margin(egui::Margin::symmetric(12.0, 6.0)),
            )
            .show(ctx, |ui| {
                ui.horizontal(|ui| {
                    let col = if self.status_is_error {
                        palette.red
                    } else {
                        palette.fg
                    };
                    ui.label(
                        egui::RichText::new(format!("狀態：{}", self.status_line))
                            .size(12.0)
                            .color(col),
                    );
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        if let Some(ref busy) = self.busy_label {
                            ui.label(
                                egui::RichText::new(format!("⏳ {busy}"))
                                    .size(11.5)
                                    .color(palette.amber),
                            );
                        } else if self.runner.is_running() {
                            ui.label(
                                egui::RichText::new(format!(
                                    "● 鏡像中 ({})",
                                    self.runner.instances.len()
                                ))
                                .size(11.5)
                                .color(palette.green),
                            );
                        }
                    });
                });
            });

        // 主畫面（透明底層，透出底色與底部對齊背景圖）
        egui::CentralPanel::default()
            .frame(
                egui::Frame::none()
                    .fill(Color32::TRANSPARENT)
                    .inner_margin(egui::Margin::symmetric(12.0, 10.0)),
            )
            .show(ctx, |ui| {
                egui::ScrollArea::vertical()
                    .auto_shrink([false, false])
                    .show(ui, |ui| {
                        let card_inner_w = (ui.available_width() - 30.0).max(480.0);

                        // ── 頂部列：大魚圖示 ＋ 裝置下拉 ＋ 重新整理 ──
                        glass_card(&palette).show(ui, |ui| {
                            ui.set_width(card_inner_w);
                            ui.horizontal(|ui| {
                                let (rect, _) =
                                    ui.allocate_exact_size(Vec2::splat(30.0), egui::Sense::hover());
                                ui.painter().image(
                                    self.icon_tex.id(),
                                    rect,
                                    egui::Rect::from_min_max(
                                        egui::Pos2::ZERO,
                                        egui::Pos2::new(1.0, 1.0),
                                    ),
                                    Color32::WHITE,
                                );
                                ui.label(
                                    egui::RichText::new("裝置")
                                        .size(13.0)
                                        .strong()
                                        .color(palette.fg),
                                );

                                let selected_txt = self
                                    .current_device()
                                    .map(AdbDevice::display_label)
                                    .unwrap_or_else(|| "（未偵測到裝置）".to_string());
                                let combo_w = (ui.available_width() - 186.0).max(160.0);
                                egui::ComboBox::from_id_salt("device_combo")
                                    .width(combo_w)
                                    .selected_text(selected_txt)
                                    .show_ui(ui, |ui| {
                                        if self.devices.is_empty() {
                                            ui.label("無可用裝置");
                                        } else {
                                            for (idx, d) in self.devices.iter().enumerate() {
                                                ui.selectable_value(
                                                    &mut self.selected_device_idx,
                                                    idx,
                                                    d.display_label(),
                                                );
                                            }
                                        }
                                    });

                                if glass_button(ui, "重新整理", &palette, Vec2::new(78.0, 26.0))
                                    .clicked()
                                {
                                    self.trigger_refresh_devices(ctx);
                                }
                                if glass_button(ui, "讀 App 清單", &palette, Vec2::new(92.0, 26.0))
                                    .clicked()
                                {
                                    self.trigger_refresh_apps(ctx);
                                }
                            });
                        });

                        ui.add_space(7.0);

                        // ── 視訊與顯示卡片 ──
                        glass_card(&palette).show(ui, |ui| {
                            ui.set_width(card_inner_w);
                            section_title(ui, "視訊與顯示", &palette);

                            // 解析度上限
                            ui.horizontal(|ui| {
                                ui.add_sized(
                                    Vec2::new(88.0, 24.0),
                                    egui::Label::new(
                                        egui::RichText::new("解析度上限").color(palette.fg),
                                    ),
                                );
                                for opt in ["原始", "1920", "1080", "720"] {
                                    if radio_chip(ui, self.size == opt, opt, &palette).clicked() {
                                        self.size = opt.to_string();
                                        self.mark_custom_and_save();
                                    }
                                }
                            });

                            // 幀率上限
                            ui.horizontal(|ui| {
                                ui.add_sized(
                                    Vec2::new(88.0, 24.0),
                                    egui::Label::new(
                                        egui::RichText::new("幀率上限").color(palette.fg),
                                    ),
                                );
                                for opt in ["不限", "120", "60", "30"] {
                                    if radio_chip(ui, self.fps == opt, opt, &palette).clicked() {
                                        self.fps = opt.to_string();
                                        self.mark_custom_and_save();
                                    }
                                }
                            });

                            // 位元率
                            ui.horizontal(|ui| {
                                ui.add_sized(
                                    Vec2::new(88.0, 24.0),
                                    egui::Label::new(
                                        egui::RichText::new("位元率").color(palette.fg),
                                    ),
                                );
                                for opt in ["16M", "8M", "4M", "2M"] {
                                    if radio_chip(ui, self.bitrate == opt, opt, &palette).clicked()
                                    {
                                        self.bitrate = opt.to_string();
                                        self.mark_custom_and_save();
                                    }
                                }
                            });

                            ui.add_space(3.0);

                            // 虛擬螢幕（可打字解析度下拉 ＋ App 中文名稱下拉）
                            ui.horizontal(|ui| {
                                if ui.checkbox(&mut self.new_display, "虛擬螢幕").changed() {
                                    self.mark_custom_and_save();
                                }
                                let rem = (ui.available_width() - 8.0).max(240.0);
                                let nd_w = (rem * 0.52).max(160.0);
                                let app_w = (rem - nd_w - 6.0).max(120.0);

                                ui.add_enabled_ui(self.new_display, |ui| {
                                    if editable_dropdown(
                                        ui,
                                        "vd_size_combo",
                                        &mut self.new_display_size_text,
                                        "例：2560x1440 或 2560x1600/240",
                                        &self.vd_preset_strings,
                                        nd_w,
                                        &palette,
                                    ) {
                                        self.mark_custom_and_save();
                                    }

                                    if editable_dropdown(
                                        ui,
                                        "vd_app_combo",
                                        &mut self.new_display_app_text,
                                        "指定 App（中文名或套件名）",
                                        &self.app_dropdown_items,
                                        app_w,
                                        &palette,
                                    ) {
                                        self.persist_settings();
                                    }
                                });
                            });

                            // 全螢幕 ＋ 目標螢幕選擇
                            ui.horizontal(|ui| {
                                if ui.checkbox(&mut self.fullscreen, "全螢幕顯示").changed() {
                                    self.persist_settings();
                                }
                                let mon_lbl = self
                                    .monitors
                                    .get(self.fullscreen_monitor_idx)
                                    .map(MonitorInfo::display_label)
                                    .unwrap_or_else(|| "1  主螢幕".to_string());
                                let mon_w = (ui.available_width() - 8.0).max(160.0);
                                ui.add_enabled_ui(self.fullscreen, |ui| {
                                    let prev = self.fullscreen_monitor_idx;
                                    egui::ComboBox::from_id_salt("monitor_combo")
                                        .width(mon_w)
                                        .selected_text(mon_lbl)
                                        .show_ui(ui, |ui| {
                                            for (i, m) in self.monitors.iter().enumerate() {
                                                ui.selectable_value(
                                                    &mut self.fullscreen_monitor_idx,
                                                    i,
                                                    m.display_label(),
                                                );
                                            }
                                        });
                                    if self.fullscreen_monitor_idx != prev {
                                        self.persist_settings();
                                    }
                                });
                            });
                        });

                        ui.add_space(7.0);

                        // ── 選項與五模式預設卡片 ──
                        glass_card(&palette).show(ui, |ui| {
                            ui.set_width(card_inner_w);
                            section_title(ui, "選項與模式", &palette);

                            let col_w = (card_inner_w - 12.0) * 0.5;
                            ui.horizontal_top(|ui| {
                                ui.allocate_ui_with_layout(
                                    Vec2::new(col_w, 0.0),
                                    egui::Layout::top_down(egui::Align::LEFT),
                                    |ui| {
                                        if ui
                                            .checkbox(
                                                &mut self.stay_awake,
                                                "保持裝置常亮（插線不睡）",
                                            )
                                            .changed()
                                        {
                                            self.mark_custom_and_save();
                                        }
                                        if ui.checkbox(&mut self.always_on_top, "視窗置頂").changed()
                                        {
                                            self.mark_custom_and_save();
                                        }
                                        if ui
                                            .checkbox(
                                                &mut self.turn_screen_off,
                                                "關閉手機螢幕（省電）",
                                            )
                                            .changed()
                                        {
                                            self.mark_custom_and_save();
                                        }
                                        let bl_resp = ui
                                            .checkbox(
                                                &mut self.borderless,
                                                "無邊框視窗（Alt+拖曳／Alt+F）",
                                            )
                                            .on_hover_text(
                                                "無邊框手勢（需保持啟動器開啟）：\n\
                                                 • Alt + 左鍵拖曳畫面：移動視窗（不會誤觸手機）\n\
                                                 • Alt + 左鍵拖曳左／右／下邊緣：調整大小\n\
                                                 • Alt + Ctrl + 左鍵拖曳任意處：直接縮放視窗\n\
                                                 • Alt + Ctrl + 方向鍵：鍵盤微調大小（每次 80px）\n\
                                                 • Alt + F：鋪滿目前螢幕／再按一次還原",
                                            );
                                        if bl_resp.changed() {
                                            self.move_assist.set_enabled(self.borderless);
                                            self.mark_custom_and_save();
                                        }
                                    },
                                );

                                ui.allocate_ui_with_layout(
                                    Vec2::new(col_w, 0.0),
                                    egui::Layout::top_down(egui::Align::LEFT),
                                    |ui| {
                                        let prev_aud = self.audio_index;
                                        egui::ComboBox::from_id_salt("audio_combo")
                                            .width((col_w - 8.0).max(160.0))
                                            .selected_text(AUDIO_OPTIONS[self.audio_index.min(3)])
                                            .show_ui(ui, |ui| {
                                                for (i, lbl) in AUDIO_OPTIONS.iter().enumerate() {
                                                    ui.selectable_value(
                                                        &mut self.audio_index,
                                                        i,
                                                        *lbl,
                                                    );
                                                }
                                            });
                                        if self.audio_index != prev_aud {
                                            self.mark_custom_and_save();
                                        }

                                        if ui
                                            .checkbox(&mut self.no_control, "只看不控制（唯讀）")
                                            .changed()
                                        {
                                            self.mark_custom_and_save();
                                        }
                                        if ui
                                            .checkbox(&mut self.no_window, "不開視窗（純錄影）")
                                            .changed()
                                        {
                                            self.mark_custom_and_save();
                                        }

                                        ui.horizontal(|ui| {
                                            ui.label("模式");
                                            let prev_mode = self.mode_index;
                                            let mut next_mode = self.mode_index;
                                            egui::ComboBox::from_id_salt("mode_combo")
                                                .width((col_w - 50.0).max(140.0))
                                                .selected_text(
                                                    MODE_NAMES[self.mode_index.min(MODE_CAMERA)],
                                                )
                                                .show_ui(ui, |ui| {
                                                    for (i, m) in MODE_NAMES.iter().enumerate() {
                                                        ui.selectable_value(&mut next_mode, i, *m);
                                                    }
                                                });
                                            if next_mode != prev_mode {
                                                self.apply_selected_mode(next_mode);
                                            }
                                        });
                                    },
                                );
                            });

                            // 相機模式專屬：前後鏡頭選擇（0 後鏡頭 / 1 前鏡頭）
                            if self.mode_index == MODE_CAMERA {
                                ui.add_space(4.0);
                                ui.horizontal(|ui| {
                                    ui.label(
                                        egui::RichText::new("手機鏡頭：").color(palette.tip),
                                    );
                                    if radio_chip(ui, self.cam_id == "1", "前鏡頭 (1)", &palette)
                                        .clicked()
                                    {
                                        self.cam_id = "1".to_string();
                                        self.persist_settings();
                                    }
                                    if radio_chip(ui, self.cam_id == "0", "後鏡頭 (0)", &palette)
                                        .clicked()
                                    {
                                        self.cam_id = "0".to_string();
                                        self.persist_settings();
                                    }
                                    ui.label(
                                        egui::RichText::new(
                                            "啟動時會自動依手機方向旋轉並連動 OBS 虛擬攝影機",
                                        )
                                        .size(11.5)
                                        .color(palette.tip),
                                    );
                                });
                            }
                        });

                        ui.add_space(7.0);

                        // ── 錄影卡片 ──
                        glass_card(&palette).show(ui, |ui| {
                            ui.set_width(card_inner_w);
                            section_title(ui, "錄影", &palette);
                            ui.horizontal(|ui| {
                                if ui.checkbox(&mut self.record_enabled, "錄影到").changed() {
                                    self.mark_custom_and_save();
                                }
                                let path_w = (ui.available_width() - 80.0).max(160.0);
                                let hint = AppPaths::default_record_dir()
                                    .to_string_lossy()
                                    .to_string();
                                if ui
                                    .add(
                                        egui::TextEdit::singleline(&mut self.record_path)
                                            .hint_text(hint)
                                            .desired_width(path_w),
                                    )
                                    .changed()
                                {
                                    self.persist_settings();
                                }
                                if glass_button(ui, "瀏覽…", &palette, Vec2::new(68.0, 26.0))
                                    .clicked()
                                {
                                    self.trigger_pick_folder(FolderPickTarget::Record, ctx);
                                }
                            });
                            ui.horizontal(|ui| {
                                if ui
                                    .checkbox(&mut self.rec_stamp, "檔名加時間戳（yyyyMMdd_HHmmss）")
                                    .changed()
                                {
                                    self.persist_settings();
                                }
                                if ui
                                    .checkbox(&mut self.rec_open, "錄影／截圖後自動開資料夾")
                                    .changed()
                                {
                                    self.persist_settings();
                                }
                            });
                        });

                        ui.add_space(7.0);

                        // ── 主要操作按鈕列（啟動鏡像 / 停止 / 無線切換 / 無線配對） ──
                        ui.horizontal(|ui| {
                            let total_w = ui.available_width();
                            let start_w = (total_w * 0.36).max(160.0);
                            let stop_w = (total_w * 0.18).max(86.0);
                            let wifi_w = ((total_w - start_w - stop_w - 22.0) * 0.5).max(96.0);

                            if primary_button(
                                ui,
                                "▶  啟動鏡像",
                                &palette,
                                Vec2::new(start_w, 38.0),
                            )
                            .clicked()
                            {
                                self.trigger_start_scrcpy(ctx);
                            }
                            if danger_button(ui, "■  停止", &palette, Vec2::new(stop_w, 38.0))
                                .clicked()
                            {
                                self.trigger_stop_scrcpy();
                            }
                            if glass_button(ui, "切無線 ADB", &palette, Vec2::new(wifi_w, 38.0))
                                .clicked()
                            {
                                self.trigger_wireless_switch(ctx);
                            }
                            if glass_button(ui, "無線配對…", &palette, Vec2::new(wifi_w, 38.0))
                                .clicked()
                            {
                                self.open_pair_dialog(ctx);
                            }
                        });

                        ui.add_space(7.0);

                        // ── 擷取／傳輸卡片 ──
                        glass_card(&palette).show(ui, |ui| {
                            ui.set_width(card_inner_w);
                            section_title(ui, "擷取／傳輸", &palette);
                            ui.horizontal_wrapped(|ui| {
                                if glass_button(ui, "截圖", &palette, Vec2::new(84.0, 28.0))
                                    .clicked()
                                {
                                    self.trigger_screenshot(ctx);
                                }
                                if glass_button(ui, "開資料夾", &palette, Vec2::new(96.0, 28.0))
                                    .clicked()
                                {
                                    let dir = record::resolve_shot_dir(&self.shot_dir);
                                    if let Err(e) = record::open_in_explorer(&dir, false) {
                                        self.log_err(format!("開資料夾失敗：{e:#}"));
                                    }
                                }
                                if glass_button(ui, "截圖目錄…", &palette, Vec2::new(96.0, 28.0))
                                    .clicked()
                                {
                                    self.trigger_pick_folder(FolderPickTarget::Shot, ctx);
                                }
                                if glass_button(ui, "從手機取回…", &palette, Vec2::new(112.0, 28.0))
                                    .clicked()
                                {
                                    self.show_pull_dialog = true;
                                }
                                if glass_button(ui, "檢查更新", &palette, Vec2::new(96.0, 28.0))
                                    .clicked()
                                {
                                    self.trigger_check_update(ctx);
                                }
                            });
                            ui.add_space(4.0);
                            ui.horizontal(|ui| {
                                if ui
                                    .checkbox(&mut self.clipboard, "剪貼簿同步（電腦↔手機）")
                                    .changed()
                                {
                                    self.persist_settings();
                                }
                                if ui
                                    .checkbox(&mut self.multi_all, "全部裝置各開一個視窗")
                                    .changed()
                                {
                                    self.persist_settings();
                                }
                                ui.with_layout(
                                    egui::Layout::right_to_left(egui::Align::Center),
                                    |ui| {
                                        ui.label(
                                            egui::RichText::new("拖檔案→手機")
                                                .size(11.5)
                                                .color(palette.tip),
                                        );
                                    },
                                );
                            });
                        });

                        ui.add_space(7.0);

                        // ── iPhone / iPad（AirPlay）卡片 ──
                        glass_card(&palette).show(ui, |ui| {
                            ui.set_width(card_inner_w);
                            section_title(ui, "iPhone / iPad（AirPlay）", &palette);
                            ui.horizontal(|ui| {
                                let bw = ((card_inner_w - 16.0) / 3.0).max(110.0);
                                if glass_button(ui, "▶  啟動接收端", &palette, Vec2::new(bw, 28.0))
                                    .clicked()
                                {
                                    let exe = self.paths.find_airplay_exe();
                                    match airplay::start_airplay(&exe, self.ios_min) {
                                        Ok(msgs) => {
                                            for m in msgs {
                                                self.log_info(m);
                                            }
                                            self.airplay_running = airplay::is_airplay_running();
                                        }
                                        Err(err) => self.log_err(err),
                                    }
                                }
                                if glass_button(ui, "■  停止接收端", &palette, Vec2::new(bw, 28.0))
                                    .clicked()
                                {
                                    match airplay::stop_airplay() {
                                        Ok(msg) => {
                                            self.log_info(msg);
                                            self.airplay_running = airplay::is_airplay_running();
                                        }
                                        Err(err) => self.log_err(err),
                                    }
                                }
                                if glass_button(ui, "接收端設定…", &palette, Vec2::new(bw, 28.0))
                                    .clicked()
                                {
                                    let ini = airplay::ini_path_for(&self.paths.find_airplay_exe());
                                    self.airplay_form = Some(AirPlaySettingsForm::load(&ini));
                                    self.show_airplay_dialog = true;
                                }
                            });
                            ui.add_space(4.0);
                            ui.horizontal(|ui| {
                                if ui
                                    .checkbox(&mut self.ios_min, "接收端最小化啟動")
                                    .changed()
                                {
                                    self.persist_settings();
                                }
                                ui.with_layout(
                                    egui::Layout::right_to_left(egui::Align::Center),
                                    |ui| {
                                        if self.airplay_running {
                                            ui.label(
                                                egui::RichText::new("● 接收中（等裝置連線）")
                                                    .size(12.0)
                                                    .strong()
                                                    .color(palette.green),
                                            );
                                        } else {
                                            ui.label(
                                                egui::RichText::new("● 未啟動")
                                                    .size(12.0)
                                                    .color(palette.tip),
                                            );
                                        }
                                    },
                                );
                            });
                        });

                        ui.add_space(7.0);

                        // ── 外觀（背景與主題）卡片 ──
                        glass_card(&palette).show(ui, |ui| {
                            ui.set_width(card_inner_w);
                            section_title(ui, "外觀（背景）", &palette);
                            ui.horizontal_wrapped(|ui| {
                                if glass_button(ui, "淺色", &palette, Vec2::new(76.0, 27.0))
                                    .clicked()
                                {
                                    self.settings.theme = "light".to_string();
                                    self.settings.color = "#FFF7FAFF".to_string();
                                    self.color_picker_rgb = [247, 250, 255];
                                    self.color_hex_input = self.settings.color.clone();
                                    self.persist_settings();
                                    self.log_info("外觀已切換為淺色主題");
                                }
                                if glass_button(ui, "深色", &palette, Vec2::new(76.0, 27.0))
                                    .clicked()
                                {
                                    self.settings.theme = "dark".to_string();
                                    self.settings.color = "#FF1E2430".to_string();
                                    self.color_picker_rgb = [30, 36, 48];
                                    self.color_hex_input = self.settings.color.clone();
                                    self.persist_settings();
                                    self.log_info("外觀已切換為深色主題");
                                }
                                if glass_button(ui, "選顏色…", &palette, Vec2::new(86.0, 27.0))
                                    .clicked()
                                {
                                    self.show_color_dialog = true;
                                }
                                if glass_button(ui, "選背景圖…", &palette, Vec2::new(98.0, 27.0))
                                    .clicked()
                                {
                                    self.trigger_pick_bg_image(ctx);
                                }
                                if glass_button(ui, "清除背景圖", &palette, Vec2::new(98.0, 27.0))
                                    .clicked()
                                {
                                    self.settings.image.clear();
                                    self.settings.theme = if palette.is_dark {
                                        "dark".to_string()
                                    } else {
                                        "light".to_string()
                                    };
                                    self.bg_tex = None;
                                    self.bg_loaded_path.clear();
                                    self.persist_settings();
                                    self.log_info("已清除自訂背景圖");
                                }
                            });
                            let look_desc = if let Some(p) =
                                self.paths.resolve_bg_image(&self.settings.image)
                            {
                                format!(
                                    "目前：背景圖（{}）＋ 底色 {}",
                                    p.file_name()
                                        .map(|f| f.to_string_lossy().to_string())
                                        .unwrap_or_default(),
                                    self.settings.color
                                )
                            } else {
                                format!(
                                    "目前：{}（{}）",
                                    if palette.is_dark { "深色" } else { "淺色" },
                                    self.settings.color
                                )
                            };
                            ui.label(egui::RichText::new(look_desc).size(11.5).color(palette.tip));
                        });

                        ui.add_space(7.0);

                        // ── 日誌區 ──
                        egui::Frame::none()
                            .fill(palette.log_bg)
                            .rounding(9.0)
                            .stroke(egui::Stroke::new(1.0_f32, palette.log_border))
                            .inner_margin(egui::Margin::symmetric(10.0, 8.0))
                            .show(ui, |ui| {
                                ui.set_width(card_inner_w + 4.0);
                                ui.horizontal(|ui| {
                                    ui.label(
                                        egui::RichText::new(format!(
                                            "執行日誌（{}）",
                                            self.logs.len()
                                        ))
                                        .size(12.0)
                                        .strong()
                                        .color(palette.tip),
                                    );
                                    ui.with_layout(
                                        egui::Layout::right_to_left(egui::Align::Center),
                                        |ui| {
                                            if glass_button(
                                                ui,
                                                "清除",
                                                &palette,
                                                Vec2::new(52.0, 22.0),
                                            )
                                            .clicked()
                                            {
                                                self.logs.clear();
                                            }
                                        },
                                    );
                                });
                                ui.add_space(3.0);
                                egui::ScrollArea::vertical()
                                    .id_salt("main_log_scroll")
                                    .max_height(145.0)
                                    .stick_to_bottom(true)
                                    .auto_shrink([false, false])
                                    .show(ui, |ui| {
                                        for line in &self.logs {
                                            ui.label(
                                                egui::RichText::new(line)
                                                    .size(11.5)
                                                    .color(palette.fg),
                                            );
                                        }
                                    });
                            });
                    });
            });

        // 拖放檔案懸停覆蓋層提示
        if hovering_files {
            let screen = ctx.screen_rect();
            let painter = ctx.layer_painter(egui::LayerId::new(
                egui::Order::Foreground,
                egui::Id::new("drop_overlay"),
            ));
            painter.rect_filled(
                screen,
                0.0,
                Color32::from_rgba_unmultiplied(15, 23, 42, 185),
            );
            painter.text(
                screen.center(),
                egui::Align2::CENTER_CENTER,
                "放開檔案即可傳送到手機 /sdcard/Download/",
                egui::FontId::proportional(20.0),
                Color32::WHITE,
            );
        }

        // 彈出對話框
        self.render_dialogs(ctx, &palette);
    }

    fn on_exit(&mut self, _gl: Option<&eframe::glow::Context>) {
        self.move_assist.shutdown();
        let (saved_pos, _) = self.runner.stop_all();
        if let Some((x, y)) = saved_pos {
            self.settings.set_win_pos(x, y);
        }
        self.persist_settings();
    }
}

fn push_log(logs: &mut VecDeque<String>, msg: &str) {
    let ts = Local::now().format("%H:%M:%S");
    for line in msg.lines() {
        if logs.len() >= MAX_LOG_LINES {
            logs.pop_front();
        }
        logs.push_back(format!("[{ts}] {line}"));
    }
}

fn install_cjk_fonts(ctx: &egui::Context) {
    let candidates = [
        r"C:\Windows\Fonts\msjh.ttc",
        r"C:\Windows\Fonts\msyh.ttc",
        r"C:\Windows\Fonts\YuGothM.ttc",
        r"C:\Windows\Fonts\meiryo.ttc",
    ];
    for path in candidates {
        if let Ok(bytes) = std::fs::read(path) {
            let mut fonts = egui::FontDefinitions::default();
            fonts
                .font_data
                .insert("cjk".to_owned(), egui::FontData::from_owned(bytes));
            fonts
                .families
                .entry(egui::FontFamily::Proportional)
                .or_default()
                .insert(0, "cjk".to_owned());
            fonts
                .families
                .entry(egui::FontFamily::Monospace)
                .or_default()
                .push("cjk".to_owned());
            ctx.set_fonts(fonts);
            info!("已載入系統中文字型：{path}");
            return;
        }
    }
    warn!("找不到 Windows CJK 字型，沿用 egui 預設字型");
}

#[cfg(windows)]
fn is_process_elevated() -> bool {
    use windows::Win32::Foundation::{CloseHandle, HANDLE};
    use windows::Win32::Security::{
        GetTokenInformation, TokenElevation, TOKEN_ELEVATION, TOKEN_QUERY,
    };
    use windows::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};

    unsafe {
        let mut token = HANDLE::default();
        if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token).is_err() {
            return false;
        }
        let mut elev = TOKEN_ELEVATION::default();
        let mut ret_len = 0u32;
        let ok = GetTokenInformation(
            token,
            TokenElevation,
            Some(&mut elev as *mut TOKEN_ELEVATION as *mut core::ffi::c_void),
            std::mem::size_of::<TOKEN_ELEVATION>() as u32,
            &mut ret_len,
        )
        .is_ok();
        let _ = CloseHandle(token);
        ok && elev.TokenIsElevated != 0
    }
}

#[cfg(not(windows))]
fn is_process_elevated() -> bool {
    false
}
