use crate::paths::AppPaths;
use anyhow::{Context, Result};
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

/// 容忍舊檔或手動編輯把值寫成布林／數字／null，一律轉回字串
fn de_lenient_string<'de, D>(deserializer: D) -> std::result::Result<String, D::Error>
where
    D: Deserializer<'de>,
{
    let val = Value::deserialize(deserializer)?;
    Ok(match val {
        Value::String(s) => s,
        Value::Bool(b) => if b { "1" } else { "0" }.to_string(),
        Value::Number(n) => n.to_string(),
        Value::Null => String::new(),
        other => other.to_string(),
    })
}

fn def_theme() -> String {
    "light".to_string()
}
fn def_color() -> String {
    "#FFF7FAFF".to_string()
}
fn def_zero() -> String {
    "0".to_string()
}
fn def_one() -> String {
    "1".to_string()
}
fn def_empty() -> String {
    String::new()
}
fn def_nd_size() -> String {
    "1920x1080".to_string()
}
fn def_size() -> String {
    "原始".to_string()
}
fn def_fps() -> String {
    "不限".to_string()
}
fn def_br() -> String {
    "8M".to_string()
}

/// 完全相容原版 PowerShell settings.json 欄位名稱與字串型別
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "PascalCase")]
pub struct Settings {
    #[serde(default = "def_theme", deserialize_with = "de_lenient_string")]
    pub theme: String,
    #[serde(default = "def_color", deserialize_with = "de_lenient_string")]
    pub color: String,
    #[serde(default = "def_empty", deserialize_with = "de_lenient_string")]
    pub image: String,

    #[serde(default = "def_zero", deserialize_with = "de_lenient_string")]
    pub on_top: String,
    #[serde(default = "def_zero", deserialize_with = "de_lenient_string")]
    pub new_display: String,
    #[serde(default = "def_nd_size", deserialize_with = "de_lenient_string")]
    pub new_display_size: String,
    #[serde(default = "def_empty", deserialize_with = "de_lenient_string")]
    pub new_display_app: String,

    #[serde(default = "def_zero", deserialize_with = "de_lenient_string")]
    pub fullscreen: String,
    #[serde(default = "def_zero", deserialize_with = "de_lenient_string")]
    pub fullscreen_monitor: String,
    #[serde(default = "def_zero", deserialize_with = "de_lenient_string")]
    pub borderless: String,
    #[serde(default = "def_zero", deserialize_with = "de_lenient_string")]
    pub mode: String,

    #[serde(default = "def_empty", deserialize_with = "de_lenient_string")]
    pub win_x: String,
    #[serde(default = "def_empty", deserialize_with = "de_lenient_string")]
    pub win_y: String,

    #[serde(default = "def_size", deserialize_with = "de_lenient_string")]
    pub size: String,
    #[serde(default = "def_fps", deserialize_with = "de_lenient_string")]
    pub fps: String,
    #[serde(default = "def_br", deserialize_with = "de_lenient_string")]
    pub br: String,
    #[serde(default = "def_one", deserialize_with = "de_lenient_string")]
    pub audio: String,
    #[serde(default = "def_one", deserialize_with = "de_lenient_string")]
    pub clipboard: String,

    #[serde(default = "def_zero", deserialize_with = "de_lenient_string")]
    pub multi_all: String,
    #[serde(default = "def_one", deserialize_with = "de_lenient_string")]
    pub ios_min: String,

    #[serde(default = "def_zero", deserialize_with = "de_lenient_string")]
    pub record: String,
    #[serde(default = "def_empty", deserialize_with = "de_lenient_string")]
    pub record_path: String,
    #[serde(default = "def_one", deserialize_with = "de_lenient_string")]
    pub cam_id: String,
    #[serde(default = "def_one", deserialize_with = "de_lenient_string")]
    pub rec_stamp: String,
    #[serde(default = "def_one", deserialize_with = "de_lenient_string")]
    pub rec_open: String,
    #[serde(default = "def_empty", deserialize_with = "de_lenient_string")]
    pub shot_dir: String,

    /// 保留未來或舊檔可能出現的額外鍵值，不任意丟棄
    #[serde(flatten)]
    pub extra: BTreeMap<String, Value>,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            theme: def_theme(),
            color: def_color(),
            image: def_empty(),
            on_top: def_zero(),
            new_display: def_zero(),
            new_display_size: def_nd_size(),
            new_display_app: def_empty(),
            fullscreen: def_zero(),
            fullscreen_monitor: def_zero(),
            borderless: def_zero(),
            mode: def_zero(),
            win_x: def_empty(),
            win_y: def_empty(),
            size: def_size(),
            fps: def_fps(),
            br: def_br(),
            audio: def_one(),
            clipboard: def_one(),
            multi_all: def_zero(),
            ios_min: def_one(),
            record: def_zero(),
            record_path: def_empty(),
            cam_id: def_one(),
            rec_stamp: def_one(),
            rec_open: def_one(),
            shot_dir: def_empty(),
            extra: BTreeMap::new(),
        }
    }
}

/// 載入結果（含遷移來源路徑供日誌記錄）
pub struct SettingsLoadOutcome {
    pub settings: Settings,
    pub migrated_from: Option<PathBuf>,
}

impl Settings {
    /// 載入 `%APPDATA%\scrcpy-gui\settings.json`；若尚未存在則嘗試從舊檔單次遷移
    pub fn load_or_migrate(paths: &AppPaths) -> Result<SettingsLoadOutcome> {
        if paths.settings_path.is_file() {
            let settings = read_settings_file(&paths.settings_path)?;
            return Ok(SettingsLoadOutcome {
                settings,
                migrated_from: None,
            });
        }

        for cand in paths.legacy_settings_candidates() {
            if cand.is_file() {
                let settings = read_settings_file(&cand)?;
                settings.save(&paths.settings_path)?;
                return Ok(SettingsLoadOutcome {
                    settings,
                    migrated_from: Some(cand),
                });
            }
        }

        let settings = Settings::default();
        settings.save(&paths.settings_path)?;
        Ok(SettingsLoadOutcome {
            settings,
            migrated_from: None,
        })
    }

    /// 寫回 settings.json（維持舊版 UTF-8 與全字串欄位格式）
    pub fn save(&self, path: &Path) -> Result<()> {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)
                .with_context(|| format!("無法建立設定目錄 {}", parent.display()))?;
        }
        let json = serde_json::to_string_pretty(self).context("序列化 settings.json 失敗")?;
        std::fs::write(path, json)
            .with_context(|| format!("寫入設定檔 {} 失敗", path.display()))?;
        Ok(())
    }

    pub fn is_true(val: &str) -> bool {
        matches!(val.trim().to_ascii_lowercase().as_str(), "1" | "true" | "yes")
    }

    pub fn flag_str(on: bool) -> String {
        if on { "1" } else { "0" }.to_string()
    }

    pub fn audio_index(&self) -> usize {
        self.audio.trim().parse::<usize>().unwrap_or(1).min(3)
    }

    pub fn mode_index(&self) -> usize {
        self.mode.trim().parse::<usize>().unwrap_or(0).min(4)
    }

    pub fn fullscreen_monitor_index(&self) -> usize {
        self.fullscreen_monitor.trim().parse::<usize>().unwrap_or(0)
    }

    pub fn win_pos(&self) -> Option<(i32, i32)> {
        let x = self.win_x.trim().parse::<i32>().ok()?;
        let y = self.win_y.trim().parse::<i32>().ok()?;
        Some((x, y))
    }

    pub fn set_win_pos(&mut self, x: i32, y: i32) {
        self.win_x = x.to_string();
        self.win_y = y.to_string();
    }
}

fn read_settings_file(path: &Path) -> Result<Settings> {
    let raw = std::fs::read_to_string(path)
        .with_context(|| format!("讀取設定檔 {} 失敗", path.display()))?;
    // 剝除可能存在的 UTF-8 BOM（PowerShell 5.1 常見）
    let cleaned = raw.trim_start_matches('\u{feff}');
    serde_json::from_str::<Settings>(cleaned)
        .with_context(|| format!("解析設定檔 {} JSON 失敗", path.display()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn legacy_settings_roundtrip_preserves_string_types() {
        let raw = r##"{
            "Theme": "image",
            "Color": "#FF1E2430",
            "Image": "C:\\test\\bg.png",
            "OnTop": "1",
            "NewDisplay": "0",
            "NewDisplaySize": "2560x1440",
            "NewDisplayApp": "com.phoenix.read",
            "Fullscreen": "0",
            "FullscreenMonitor": "0",
            "Borderless": "1",
            "Mode": "0",
            "WinX": "389",
            "WinY": "268",
            "Size": "原始",
            "Fps": "60",
            "Br": "8M",
            "Audio": "1",
            "Clipboard": "1",
            "MultiAll": "0",
            "IosMin": "1",
            "Record": "0",
            "RecordPath": "",
            "CamId": "1",
            "RecStamp": "1",
            "RecOpen": "1",
            "ShotDir": ""
        }"##;
        let parsed: Settings = serde_json::from_str(raw).expect("parse legacy json");
        assert!(Settings::is_true(&parsed.on_top));
        assert_eq!(parsed.win_pos(), Some((389, 268)));

        let out: Value = serde_json::to_value(&parsed).expect("serialize");
        assert!(out["OnTop"].is_string());
        assert!(out["Borderless"].is_string());
        assert!(out["Clipboard"].is_string());
        assert_eq!(out["OnTop"].as_str(), Some("1"));
        assert_eq!(out["NewDisplaySize"].as_str(), Some("2560x1440"));
    }
}
