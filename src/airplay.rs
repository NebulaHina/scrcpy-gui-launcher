use crate::obs::{find_pids_by_name, is_process_running};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

#[cfg(windows)]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

/// 保留節與鍵順序及未知鍵值的 INI 文件模型（專用於 `airplay_settings.ini`）
#[derive(Debug, Clone, Default)]
pub struct IniDocument {
    pub sections: Vec<(String, Vec<(String, String)>)>,
}

impl IniDocument {
    pub fn load(path: &Path) -> Self {
        let Ok(raw) = std::fs::read_to_string(path) else {
            return Self::default();
        };
        Self::parse(&raw)
    }

    pub fn parse(raw: &str) -> Self {
        let mut doc = Self::default();
        let mut cur_section: Option<usize> = None;
        for line in raw.trim_start_matches('\u{feff}').lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() || trimmed.starts_with(';') || trimmed.starts_with('#') {
                continue;
            }
            if trimmed.starts_with('[') && trimmed.ends_with(']') && trimmed.len() >= 3 {
                let sec_name = trimmed[1..trimmed.len() - 1].trim().to_string();
                cur_section = Some(doc.ensure_section(&sec_name));
                continue;
            }
            if let Some(sec_idx) = cur_section {
                if let Some((k, v)) = trimmed.split_once('=') {
                    doc.set_in_section(sec_idx, k.trim(), v.trim());
                }
            }
        }
        doc
    }

    pub fn ensure_section(&mut self, name: &str) -> usize {
        if let Some(idx) = self.sections.iter().position(|(s, _)| s == name) {
            return idx;
        }
        self.sections.push((name.to_string(), Vec::new()));
        self.sections.len() - 1
    }

    fn set_in_section(&mut self, sec_idx: usize, key: &str, val: &str) {
        let entries = &mut self.sections[sec_idx].1;
        if let Some((_, existing)) = entries.iter_mut().find(|(k, _)| k == key) {
            *existing = val.to_string();
        } else {
            entries.push((key.to_string(), val.to_string()));
        }
    }

    pub fn get(&self, section: &str, key: &str) -> Option<&str> {
        self.sections
            .iter()
            .find(|(s, _)| s == section)
            .and_then(|(_, entries)| entries.iter().find(|(k, _)| k == key))
            .map(|(_, v)| v.as_str())
    }

    pub fn set(&mut self, section: &str, key: &str, val: &str) {
        let idx = self.ensure_section(section);
        self.set_in_section(idx, key, val);
    }

    pub fn to_ini_string(&self) -> String {
        let mut out = String::new();
        for (sec, entries) in &self.sections {
            out.push('[');
            out.push_str(sec);
            out.push_str("]\r\n");
            for (k, v) in entries {
                out.push_str(k);
                out.push('=');
                out.push_str(v);
                out.push_str("\r\n");
            }
        }
        out
    }

    /// 寫回 UTF-8 無 BOM 的 INI 檔案
    pub fn save(&self, path: &Path) -> Result<(), String> {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)
                .map_err(|e| format!("建立 AirPlay 設定目錄失敗：{e}"))?;
        }
        std::fs::write(path, self.to_ini_string().as_bytes())
            .map_err(|e| format!("寫入 {} 失敗：{e}", path.display()))
    }
}

/// AirPlay 接收端設定對話框的編輯狀態
#[derive(Debug, Clone)]
pub struct AirPlaySettingsForm {
    pub doc: IniDocument,
    pub device_name: String,
    pub match_monitor: bool,
    pub custom_width: String,
    pub custom_height: String,
    pub auto_fullscreen: bool,
    pub minimize_on_close: bool,
    pub hide_on_disconnect: bool,
    pub require_pin: bool,
    pub hide_pin: bool,
}

impl AirPlaySettingsForm {
    pub fn load(ini_path: &Path) -> Self {
        let mut doc = IniDocument::load(ini_path);
        doc.ensure_section("General");
        doc.ensure_section("Display");
        doc.ensure_section("Security");

        let device_name = doc
            .get("General", "DeviceName")
            .unwrap_or("AirPlay Receiver")
            .to_string();
        let match_monitor = doc.get("Display", "MatchReceiverMonitor").unwrap_or("1") != "0";
        let custom_width = doc
            .get("Display", "CustomWidth")
            .filter(|s| !s.is_empty())
            .unwrap_or("1920")
            .to_string();
        let custom_height = doc
            .get("Display", "CustomHeight")
            .filter(|s| !s.is_empty())
            .unwrap_or("1080")
            .to_string();

        Self {
            auto_fullscreen: doc.get("General", "AutoFullscreenOnConnect") == Some("1"),
            minimize_on_close: doc.get("General", "MinimizeOnClose") == Some("1"),
            hide_on_disconnect: doc.get("General", "HideToTrayOnDisconnect") == Some("1"),
            require_pin: doc.get("Security", "RequirePin") == Some("1"),
            hide_pin: doc.get("Security", "HidePin") == Some("1"),
            doc,
            device_name,
            match_monitor,
            custom_width,
            custom_height,
        }
    }

    /// 驗證並寫回 `airplay_settings.ini`（保留原本未知鍵與順序）
    pub fn apply_and_save(&mut self, ini_path: &Path) -> Result<String, String> {
        let name_trimmed = self.device_name.trim();
        if name_trimmed.chars().any(|c| !(c as u32 >= 0x20 && c as u32 <= 0x7E)) {
            return Err("接收器名稱只能使用英數與可見 ASCII 字元（AirPlayServer 不支援中文）".to_string());
        }
        let final_name = if name_trimmed.is_empty() {
            "AirPlay Receiver"
        } else {
            name_trimmed
        };

        self.doc.set("General", "DeviceName", final_name);
        self.doc.set(
            "General",
            "AutoFullscreenOnConnect",
            if self.auto_fullscreen { "1" } else { "0" },
        );
        self.doc.set(
            "General",
            "MinimizeOnClose",
            if self.minimize_on_close { "1" } else { "0" },
        );
        self.doc.set(
            "General",
            "HideToTrayOnDisconnect",
            if self.hide_on_disconnect { "1" } else { "0" },
        );

        let res_desc = if self.match_monitor {
            self.doc.set("Display", "MatchReceiverMonitor", "1");
            "跟隨主螢幕".to_string()
        } else {
            let w = self.custom_width.trim().parse::<u32>().unwrap_or(1920).max(320);
            let h = self.custom_height.trim().parse::<u32>().unwrap_or(1080).max(240);
            self.doc.set("Display", "MatchReceiverMonitor", "0");
            self.doc.set("Display", "CustomWidth", &w.to_string());
            self.doc.set("Display", "CustomHeight", &h.to_string());
            format!("{w}x{h}")
        };

        self.doc.set(
            "Security",
            "RequirePin",
            if self.require_pin { "1" } else { "0" },
        );
        self.doc.set(
            "Security",
            "HidePin",
            if self.hide_pin { "1" } else { "0" },
        );

        self.doc.save(ini_path)?;
        Ok(format!("AirPlay 接收端設定已儲存：{final_name}／{res_desc}"))
    }
}

pub fn ini_path_for(airplay_exe: &Path) -> PathBuf {
    airplay_exe
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join("airplay_settings.ini")
}

pub fn is_airplay_running() -> bool {
    is_process_running("AirPlayServer.exe")
}

/// 檢查 Windows `Bonjour Service` 是否為 Running 狀態
pub fn is_bonjour_running() -> bool {
    let mut cmd = Command::new("sc.exe");
    cmd.args(["query", "Bonjour Service"])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    match cmd.output() {
        Ok(out) => {
            let text = String::from_utf8_lossy(&out.stdout);
            text.contains("RUNNING")
        }
        Err(_) => false,
    }
}

/// 啟動 AirPlayServer.exe（支援最小化啟動並檢查 Bonjour 服務）
pub fn start_airplay(airplay_exe: &Path, minimized: bool) -> Result<Vec<String>, String> {
    let mut logs = Vec::new();
    if is_airplay_running() {
        logs.push("AirPlay 接收端已在執行中".to_string());
        return Ok(logs);
    }
    if !airplay_exe.is_file() {
        return Err(format!("找不到 AirPlay 接收端：{}", airplay_exe.display()));
    }
    if !is_bonjour_running() {
        logs.push("提醒：Bonjour Service 未執行，iPad／iPhone 可能掃不到 AirPlay 廣播".to_string());
    }

    spawn_airplay_process(airplay_exe, minimized)?;
    if minimized {
        logs.push("AirPlay 接收端已最小化啟動（背景持續接收）".to_string());
    } else {
        logs.push("AirPlay 接收端已啟動：iPad／iPhone 控制中心 → 螢幕鏡像輸出".to_string());
    }
    Ok(logs)
}

#[cfg(windows)]
fn spawn_airplay_process(airplay_exe: &Path, minimized: bool) -> Result<(), String> {
    use windows::core::PCWSTR;
    use windows::Win32::UI::Shell::ShellExecuteW;
    use windows::Win32::UI::WindowsAndMessaging::{SW_SHOWMINNOACTIVE, SW_SHOWNORMAL};

    let op: Vec<u16> = "open\0".encode_utf16().collect();
    let file: Vec<u16> = airplay_exe
        .to_string_lossy()
        .encode_utf16()
        .chain(std::iter::once(0))
        .collect();
    let dir_str = airplay_exe
        .parent()
        .map(|p| p.to_string_lossy().to_string())
        .unwrap_or_default();
    let dir: Vec<u16> = dir_str.encode_utf16().chain(std::iter::once(0)).collect();
    let show = if minimized {
        SW_SHOWMINNOACTIVE
    } else {
        SW_SHOWNORMAL
    };

    let h = unsafe {
        ShellExecuteW(
            None,
            PCWSTR(op.as_ptr()),
            PCWSTR(file.as_ptr()),
            PCWSTR::null(),
            PCWSTR(dir.as_ptr()),
            show,
        )
    };
    if (h.0 as isize) <= 32 {
        return Err(format!(
            "啟動 AirPlayServer.exe 失敗（ShellExecute 錯誤碼 {}）",
            h.0 as isize
        ));
    }
    Ok(())
}

#[cfg(not(windows))]
fn spawn_airplay_process(airplay_exe: &Path, _minimized: bool) -> Result<(), String> {
    Command::new(airplay_exe)
        .spawn()
        .map(|_| ())
        .map_err(|e| format!("啟動 AirPlayServer 失敗：{e}"))
}

/// 停止所有執行中的 `AirPlayServer.exe`
#[cfg(windows)]
pub fn stop_airplay() -> Result<String, String> {
    use windows::Win32::Foundation::CloseHandle;
    use windows::Win32::System::Threading::{OpenProcess, TerminateProcess, PROCESS_TERMINATE};

    let pids = find_pids_by_name("AirPlayServer.exe");
    if pids.is_empty() {
        return Ok("AirPlay 接收端目前沒有在執行".to_string());
    }
    let mut stopped = 0usize;
    for pid in pids {
        unsafe {
            if let Ok(h) = OpenProcess(PROCESS_TERMINATE, false, pid) {
                if TerminateProcess(h, 0).is_ok() {
                    stopped += 1;
                }
                let _ = CloseHandle(h);
            }
        }
    }
    if stopped > 0 {
        Ok(format!("AirPlay 接收端已停止（結束 {stopped} 個程序）"))
    } else {
        Err("無法停止 AirPlayServer.exe（可能權限不足）".to_string())
    }
}

#[cfg(not(windows))]
pub fn stop_airplay() -> Result<String, String> {
    Ok("非 Windows 環境略過".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ini_roundtrip_preserves_unknown_keys_and_order() {
        let src = "[General]\r\nDeviceName=MyPC\r\nCustomUnknown=KeepMe\r\n[ExtraSec]\r\nFoo=Bar\r\n[Display]\r\nMatchReceiverMonitor=1\r\n[Security]\r\nRequirePin=0\r\n";
        let mut doc = IniDocument::parse(src);
        doc.set("General", "DeviceName", "NewPC");
        let out = doc.to_ini_string();
        assert!(out.contains("DeviceName=NewPC"));
        assert!(out.contains("CustomUnknown=KeepMe"));
        assert!(out.contains("[ExtraSec]\r\nFoo=Bar"));
        let pos_gen = out.find("[General]").expect("General");
        let pos_ext = out.find("[ExtraSec]").expect("ExtraSec");
        let pos_dis = out.find("[Display]").expect("Display");
        assert!(pos_gen < pos_ext && pos_ext < pos_dis);
    }
}
