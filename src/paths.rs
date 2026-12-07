use std::env;
use std::path::{Path, PathBuf};

/// 預設 scrcpy 路徑（依本機實測位置）
pub const FALLBACK_SCRCPY_DIR: &str = r"C:\Users\NebulaHina\Tools\scrcpy-win64-v5.0.1";
/// 預設 AirPlay 接收端路徑
pub const FALLBACK_AIRPLAY_EXE: &str = r"C:\Users\NebulaHina\Tools\AirPlayServer\AirPlayServer.exe";
/// 預設 gh CLI 路徑（檢查更新用）
pub const FALLBACK_GH_EXE: &str = r"C:\Users\NebulaHina\Tools\gh\bin\gh.exe";
/// 舊版 PowerShell 專案目錄（供設定遷移與背景圖回退用）
pub const LEGACY_PS1_DIR: &str =
    r"C:\Users\NebulaHina\Documents\deepseek-harness\default-workspace\scrcpy-gui";

/// 集中管理的應用程式路徑資訊
#[derive(Debug, Clone)]
pub struct AppPaths {
    pub exe_dir: PathBuf,
    pub scrcpy_dir: PathBuf,
    pub scrcpy_exe: PathBuf,
    pub adb_exe: PathBuf,
    pub settings_path: PathBuf,
    pub logs_dir: PathBuf,
}

impl AppPaths {
    /// 依規格順序自動偵測所有必要目錄與執行檔路徑
    pub fn discover() -> Self {
        let exe_dir = env::current_exe()
            .ok()
            .and_then(|p| p.parent().map(Path::to_path_buf))
            .unwrap_or_else(|| env::current_dir().unwrap_or_else(|_| PathBuf::from(".")));

        let scrcpy_dir = find_scrcpy_dir(&exe_dir);
        let scrcpy_exe = scrcpy_dir.join("scrcpy.exe");
        let adb_exe = scrcpy_dir.join("adb.exe");

        let app_data_dir = dirs::config_dir()
            .unwrap_or_else(|| exe_dir.clone())
            .join("scrcpy-gui");
        let settings_path = app_data_dir.join("settings.json");
        let logs_dir = app_data_dir.join("logs");

        Self {
            exe_dir,
            scrcpy_dir,
            scrcpy_exe,
            adb_exe,
            settings_path,
            logs_dir,
        }
    }

    /// 舊版 settings.json 候選位置（依序檢查 exe 同層、舊版 PowerShell 目錄）
    pub fn legacy_settings_candidates(&self) -> Vec<PathBuf> {
        let mut out = Vec::new();
        let exe_s = self.exe_dir.join("settings.json");
        if exe_s != self.settings_path {
            out.push(exe_s);
        }
        let legacy = PathBuf::from(LEGACY_PS1_DIR).join("settings.json");
        if legacy != self.settings_path && !out.contains(&legacy) {
            out.push(legacy);
        }
        out
    }

    /// 預設錄影輸出資料夾（%USERPROFILE%\Videos\scrcpy）
    pub fn default_record_dir() -> PathBuf {
        dirs::video_dir()
            .or_else(|| dirs::home_dir().map(|h| h.join("Videos")))
            .unwrap_or_else(|| PathBuf::from("."))
            .join("scrcpy")
    }

    /// 預設截圖輸出資料夾（%USERPROFILE%\Pictures\scrcpy）
    pub fn default_shot_dir() -> PathBuf {
        dirs::picture_dir()
            .or_else(|| dirs::home_dir().map(|h| h.join("Pictures")))
            .unwrap_or_else(|| PathBuf::from("."))
            .join("scrcpy")
    }

    /// 尋找 AirPlayServer.exe
    pub fn find_airplay_exe(&self) -> PathBuf {
        let beside = self.exe_dir.join("AirPlayServer").join("AirPlayServer.exe");
        if beside.is_file() {
            return beside;
        }
        if let Some(home) = dirs::home_dir() {
            let p = home.join("Tools").join("AirPlayServer").join("AirPlayServer.exe");
            if p.is_file() {
                return p;
            }
        }
        PathBuf::from(FALLBACK_AIRPLAY_EXE)
    }

    /// 尋找 OBS 主程式 obs64.exe（Program Files / Program Files (x86)）
    pub fn find_obs_exe() -> Option<PathBuf> {
        for var in ["ProgramFiles", "ProgramFiles(x86)"] {
            if let Ok(base) = env::var(var) {
                let cand = PathBuf::from(base)
                    .join("obs-studio")
                    .join("bin")
                    .join("64bit")
                    .join("obs64.exe");
                if cand.is_file() {
                    return Some(cand);
                }
            }
        }
        None
    }

    /// OBS WebSocket 設定檔路徑（%APPDATA%\obs-studio\plugin_config\obs-websocket\config.json）
    pub fn obs_ws_config_path() -> Option<PathBuf> {
        dirs::config_dir().map(|d| {
            d.join("obs-studio")
                .join("plugin_config")
                .join("obs-websocket")
                .join("config.json")
        })
    }

    /// 尋找 gh.exe（更新檢查用；找不到回傳 None）
    pub fn find_gh_exe() -> Option<PathBuf> {
        let fixed = PathBuf::from(FALLBACK_GH_EXE);
        if fixed.is_file() {
            return Some(fixed);
        }
        if let Some(home) = dirs::home_dir() {
            let p = home.join("Tools").join("gh").join("bin").join("gh.exe");
            if p.is_file() {
                return Some(p);
            }
        }
        find_in_path("gh.exe")
    }

    /// 解析背景圖路徑（若原路徑不存在，自動在 exe\assets 與舊版目錄 assets 嘗試回退）
    pub fn resolve_bg_image(&self, raw: &str) -> Option<PathBuf> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return None;
        }
        let direct = PathBuf::from(trimmed);
        if direct.is_file() {
            return Some(direct);
        }
        let fname = direct.file_name()?;
        let in_exe_assets = self.exe_dir.join("assets").join(fname);
        if in_exe_assets.is_file() {
            return Some(in_exe_assets);
        }
        let in_legacy_assets = PathBuf::from(LEGACY_PS1_DIR).join("assets").join(fname);
        if in_legacy_assets.is_file() {
            return Some(in_legacy_assets);
        }
        None
    }
}

/// 依規格順序尋找 scrcpy 目錄：
/// 1. exe 同層 scrcpy-win64（或 exe 同層）
/// 2. %USERPROFILE%\Tools\scrcpy-win64*（名稱降冪，優先最新版本）
/// 3. %LOCALAPPDATA%\scrcpy
/// 4. C:\Tools\scrcpy
/// 5. PATH 中的 scrcpy.exe
/// 6. 預設回退 C:\Users\NebulaHina\Tools\scrcpy-win64-v5.0.1
pub fn find_scrcpy_dir(exe_dir: &Path) -> PathBuf {
    let beside = exe_dir.join("scrcpy-win64");
    if beside.join("scrcpy.exe").is_file() {
        return beside;
    }
    if exe_dir.join("scrcpy.exe").is_file() {
        return exe_dir.to_path_buf();
    }

    if let Some(home) = dirs::home_dir() {
        let tools_dir = home.join("Tools");
        if let Ok(rd) = std::fs::read_dir(&tools_dir) {
            let mut matches: Vec<(String, PathBuf)> = rd
                .flatten()
                .filter_map(|e| {
                    let p = e.path();
                    let name = e.file_name().to_string_lossy().to_string();
                    if p.is_dir()
                        && name.to_ascii_lowercase().starts_with("scrcpy-win64")
                        && p.join("scrcpy.exe").is_file()
                    {
                        Some((name, p))
                    } else {
                        None
                    }
                })
                .collect();
            matches.sort_by(|a, b| b.0.cmp(&a.0));
            if let Some((_, best)) = matches.into_iter().next() {
                return best;
            }
        }
    }

    if let Some(local_app) = dirs::data_local_dir() {
        let cand = local_app.join("scrcpy");
        if cand.join("scrcpy.exe").is_file() {
            return cand;
        }
    }

    let c_tools = PathBuf::from(r"C:\Tools\scrcpy");
    if c_tools.join("scrcpy.exe").is_file() {
        return c_tools;
    }

    if let Some(in_path) = find_in_path("scrcpy.exe") {
        if let Some(parent) = in_path.parent() {
            return parent.to_path_buf();
        }
    }

    PathBuf::from(FALLBACK_SCRCPY_DIR)
}

fn find_in_path(binary: &str) -> Option<PathBuf> {
    let path_var = env::var_os("PATH")?;
    for dir in env::split_paths(&path_var) {
        let cand = dir.join(binary);
        if cand.is_file() {
            return Some(cand);
        }
    }
    None
}
