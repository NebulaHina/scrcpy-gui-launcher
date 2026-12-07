use regex::Regex;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::OnceLock;
use std::time::Duration;
use thiserror::Error;
use tokio::process::Command;

#[cfg(windows)]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

#[derive(Debug, Error)]
pub enum AdbError {
    #[error("找不到 adb.exe（預期路徑：{0}）")]
    BinaryMissing(String),
    #[error("執行 adb 失敗：{0}")]
    SpawnFailed(String),
    #[error("adb 指令回傳失敗（exit={code:?}）：{detail}")]
    CommandFailed { code: Option<i32>, detail: String },
    #[error("輸出內容無效：{0}")]
    InvalidOutput(String),
    #[error("檔案讀寫失敗：{0}")]
    Io(String),
    #[error("{0}")]
    Message(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AdbDevice {
    pub serial: String,
    pub model: String,
    pub device: String,
}

impl AdbDevice {
    /// 裝置下拉顯示文字
    pub fn display_label(&self) -> String {
        if !self.model.is_empty() {
            format!("{} ({})", self.model.replace('_', " "), self.serial)
        } else if !self.device.is_empty() {
            format!("{} ({})", self.device, self.serial)
        } else {
            self.serial.clone()
        }
    }

    /// 供錄影／截圖檔名使用的安全型號名稱
    pub fn file_model_name(&self) -> String {
        let base = if !self.model.is_empty() {
            self.model.as_str()
        } else if !self.device.is_empty() {
            self.device.as_str()
        } else {
            self.serial.as_str()
        };
        let cleaned: String = base
            .chars()
            .map(|c| {
                if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                    c
                } else {
                    '_'
                }
            })
            .collect();
        if cleaned.is_empty() {
            "device".to_string()
        } else {
            cleaned
        }
    }
}

#[derive(Debug, Clone)]
pub struct WirelessResult {
    pub connected_addr: String,
    pub logs: Vec<String>,
}

fn new_adb_cmd(adb_exe: &Path) -> Result<Command, AdbError> {
    if !adb_exe.is_file() {
        return Err(AdbError::BinaryMissing(adb_exe.display().to_string()));
    }
    let mut cmd = Command::new(adb_exe);
    cmd.stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    #[cfg(windows)]
    cmd.creation_flags(CREATE_NO_WINDOW);
    Ok(cmd)
}

async fn run_adb_text(adb_exe: &Path, args: &[&str]) -> Result<(bool, String, String, Option<i32>), AdbError> {
    let mut cmd = new_adb_cmd(adb_exe)?;
    cmd.args(args);
    let out = cmd
        .output()
        .await
        .map_err(|e| AdbError::SpawnFailed(format!("{e}")))?;
    let stdout = String::from_utf8_lossy(&out.stdout).to_string();
    let stderr = String::from_utf8_lossy(&out.stderr).to_string();
    Ok((out.status.success(), stdout, stderr, out.status.code()))
}

/// 執行 `adb devices -l` 並解析為已授權的 `device` 裝置清單
pub async fn list_devices(adb_exe: &Path) -> Result<Vec<AdbDevice>, AdbError> {
    let (ok, stdout, stderr, code) = run_adb_text(adb_exe, &["devices", "-l"]).await?;
    if !ok {
        return Err(AdbError::CommandFailed {
            code,
            detail: stderr.trim().to_string(),
        });
    }
    Ok(parse_devices_output(&stdout))
}

/// 純函式解析 `adb devices -l` 輸出，僅保留狀態為 `device` 的項目
pub fn parse_devices_output(raw: &str) -> Vec<AdbDevice> {
    let mut list = Vec::new();
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty()
            || trimmed.starts_with("List of devices")
            || trimmed.starts_with('*')
        {
            continue;
        }
        let mut parts = trimmed.split_whitespace();
        let Some(serial) = parts.next() else {
            continue;
        };
        let Some(state) = parts.next() else {
            continue;
        };
        if state != "device" {
            continue;
        }
        let mut model = String::new();
        let mut device = String::new();
        for tok in parts {
            if let Some(m) = tok.strip_prefix("model:") {
                model = m.to_string();
            } else if let Some(d) = tok.strip_prefix("device:") {
                device = d.to_string();
            }
        }
        list.push(AdbDevice {
            serial: serial.to_string(),
            model,
            device,
        });
    }
    list
}

/// 讀取裝置目前旋轉狀態（0/1/2/3）：優先從 `dumpsys display` 的 `mOverrideDisplayInfo` 取得，失敗退回 `user_rotation`
pub async fn get_device_rotation(adb_exe: &Path, serial: &str) -> Result<u8, AdbError> {
    let (_, stdout, _, _) = run_adb_text(
        adb_exe,
        &["-s", serial, "shell", "dumpsys", "display"],
    )
    .await?;

    if let Some(rot) = parse_override_rotation(&stdout) {
        return Ok(rot);
    }

    let (ok, out2, _, _) = run_adb_text(
        adb_exe,
        &[
            "-s",
            serial,
            "shell",
            "settings",
            "get",
            "system",
            "user_rotation",
        ],
    )
    .await?;
    if ok {
        if let Ok(v) = out2.trim().parse::<u8>() {
            return Ok(v % 4);
        }
    }
    Ok(0)
}

/// 依舊版實測：rot=1（橫放）對應 0°、rot=0（直立）對應 270°、rot=2 對應 90°、rot=3 對應 180°
pub fn rotation_to_capture_orientation(rot: u8) -> u16 {
    match rot % 4 {
        0 => 270,
        1 => 0,
        2 => 90,
        3 => 180,
        _ => 270,
    }
}

fn parse_override_rotation(dumpsys: &str) -> Option<u8> {
    static RE_ROT: OnceLock<Regex> = OnceLock::new();
    let re = RE_ROT.get_or_init(|| {
        Regex::new(r"rotation\s+(\d)").expect("valid static rotation regex")
    });
    for line in dumpsys.lines() {
        if line.contains("mOverrideDisplayInfo") {
            if let Some(cap) = re.captures(line) {
                if let Ok(v) = cap[1].parse::<u8>() {
                    return Some(v % 4);
                }
            }
        }
    }
    None
}

/// 列出裝置上的第三方 App 套件清單（`pm list packages -3`）
pub async fn list_third_party_packages(
    adb_exe: &Path,
    serial: &str,
) -> Result<Vec<String>, AdbError> {
    let (ok, stdout, stderr, code) = run_adb_text(
        adb_exe,
        &["-s", serial, "shell", "pm", "list", "packages", "-3"],
    )
    .await?;
    if !ok {
        return Err(AdbError::CommandFailed {
            code,
            detail: stderr.trim().to_string(),
        });
    }
    let mut pkgs: Vec<String> = stdout
        .lines()
        .filter_map(|l| l.trim().strip_prefix("package:").map(|s| s.trim().to_string()))
        .filter(|s| !s.is_empty())
        .collect();
    pkgs.sort();
    Ok(pkgs)
}

/// 直接 `adb -s <serial> exec-out screencap -p` 寫入本機 PNG 檔（不先落地手機）
pub async fn screencap_png(
    adb_exe: &Path,
    serial: &str,
    dest_path: &Path,
) -> Result<PathBuf, AdbError> {
    let mut cmd = new_adb_cmd(adb_exe)?;
    cmd.args(["-s", serial, "exec-out", "screencap", "-p"]);
    let out = cmd
        .output()
        .await
        .map_err(|e| AdbError::SpawnFailed(format!("{e}")))?;
    if !out.status.success() {
        return Err(AdbError::CommandFailed {
            code: out.status.code(),
            detail: String::from_utf8_lossy(&out.stderr).trim().to_string(),
        });
    }
    let bytes = out.stdout;
    if bytes.len() < 8 || &bytes[0..8] != b"\x89PNG\r\n\x1a\n" {
        return Err(AdbError::InvalidOutput(format!(
            "截圖資料不是有效 PNG（長度 {} 位元組）",
            bytes.len()
        )));
    }
    if let Some(parent) = dest_path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| AdbError::Io(format!("{e}")))?;
    }
    std::fs::write(dest_path, &bytes).map_err(|e| AdbError::Io(format!("{e}")))?;
    Ok(dest_path.to_path_buf())
}

/// 一次推送多個本機檔案到手機 `/sdcard/Download/`
pub async fn push_files(
    adb_exe: &Path,
    serial: &str,
    files: &[PathBuf],
) -> Result<Vec<String>, AdbError> {
    if files.is_empty() {
        return Err(AdbError::Message("沒有要傳送的檔案".to_string()));
    }
    let mut cmd = new_adb_cmd(adb_exe)?;
    cmd.args(["-s", serial, "push"]);
    for f in files {
        cmd.arg(f);
    }
    cmd.arg("/sdcard/Download/");

    let out = cmd
        .output()
        .await
        .map_err(|e| AdbError::SpawnFailed(format!("{e}")))?;
    let combined = format!(
        "{}\n{}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    let lines: Vec<String> = combined
        .lines()
        .map(|l| l.trim().to_string())
        .filter(|l| !l.is_empty())
        .collect();
    if !out.status.success() {
        return Err(AdbError::CommandFailed {
            code: out.status.code(),
            detail: lines.join(" / "),
        });
    }
    Ok(lines)
}

/// 從手機拉回指定路徑（檔案或資料夾）到電腦目標資料夾
pub async fn pull_path(
    adb_exe: &Path,
    serial: &str,
    remote: &str,
    dest_dir: &Path,
) -> Result<Vec<String>, AdbError> {
    let remote_trimmed = remote.trim();
    if remote_trimmed.is_empty() {
        return Err(AdbError::Message("請輸入手機上的路徑".to_string()));
    }
    std::fs::create_dir_all(dest_dir).map_err(|e| AdbError::Io(format!("{e}")))?;

    // 先檢查手機上路徑是否存在，錯誤訊息比 adb 原始輸出清楚
    let chk_cmd = format!("ls -d \"{}\" 2>/dev/null", remote_trimmed.replace('"', "\\\""));
    let (_, chk_out, _, _) = run_adb_text(adb_exe, &["-s", serial, "shell", &chk_cmd]).await?;
    if chk_out.trim().is_empty() {
        return Err(AdbError::Message(format!(
            "手機上找不到「{remote_trimmed}」，可改試 /sdcard/Pictures/Screenshots、/sdcard/DCIM/Camera 或 /sdcard/Download"
        )));
    }

    // 若遠端是資料夾，加上 /. 直接取內容，不額外套一層資料夾
    let is_dir_cmd = format!(
        "test -d \"{}\" && echo 1",
        remote_trimmed.replace('"', "\\\"")
    );
    let (_, dir_out, _, _) = run_adb_text(adb_exe, &["-s", serial, "shell", &is_dir_cmd]).await?;
    let src = if dir_out.trim() == "1" {
        format!("{}/.", remote_trimmed.trim_end_matches('/'))
    } else {
        remote_trimmed.to_string()
    };

    let dest_str = dest_dir.to_string_lossy().to_string();
    let (ok, stdout, stderr, code) =
        run_adb_text(adb_exe, &["-s", serial, "pull", &src, &dest_str]).await?;
    let lines: Vec<String> = format!("{stdout}\n{stderr}")
        .lines()
        .map(|l| l.trim().to_string())
        .filter(|l| !l.is_empty())
        .collect();
    if !ok {
        return Err(AdbError::CommandFailed {
            code,
            detail: lines.join(" / "),
        });
    }
    Ok(lines)
}

/// 查詢 `adb mdns services`，找出 `_adb-tls-connect` 對應的 `IP:埠`，並回傳原文輸出
pub async fn mdns_find_connect_addr(adb_exe: &Path) -> Result<(Option<String>, String), AdbError> {
    let (_, stdout, stderr, _) = run_adb_text(adb_exe, &["mdns", "services"]).await?;
    let raw = format!("{stdout}\n{stderr}").trim().to_string();
    let found = parse_mdns_connect_addr(&raw);
    Ok((found, raw))
}

pub fn parse_mdns_connect_addr(raw: &str) -> Option<String> {
    static RE_ADDR: OnceLock<Regex> = OnceLock::new();
    let re = RE_ADDR.get_or_init(|| {
        Regex::new(r"(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}:\d+)").expect("valid static ip:port regex")
    });
    for line in raw.lines() {
        if line.contains("_adb-tls-connect") {
            if let Some(cap) = re.captures(line) {
                return Some(cap[1].to_string());
            }
        }
    }
    None
}

fn parse_wlan_ip(raw: &str) -> Option<String> {
    static RE_IP: OnceLock<Regex> = OnceLock::new();
    let re = RE_IP.get_or_init(|| {
        Regex::new(r"inet\s+(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})").expect("valid static inet regex")
    });
    re.captures(raw).map(|c| c[1].to_string())
}

/// 切無線流程：
/// `adb -s <serial> tcpip 5555` → 等 1 秒 → 先用 `adb mdns services` 找 `_adb-tls-connect`，
/// 找不到再查 `ip -4 addr show wlan0`（USB 序號暫時消失時不指定 `-s` 再問一次）→ `adb connect <addr>`
pub async fn wireless_switch(adb_exe: &Path, serial: &str) -> Result<WirelessResult, AdbError> {
    let mut logs = Vec::new();
    logs.push(format!("執行 adb -s {serial} tcpip 5555 …"));
    let (_, out_tcp, err_tcp, _) = run_adb_text(adb_exe, &["-s", serial, "tcpip", "5555"]).await?;
    for l in format!("{out_tcp}\n{err_tcp}").lines() {
        let t = l.trim();
        if !t.is_empty() {
            logs.push(format!("  {t}"));
        }
    }

    tokio::time::sleep(Duration::from_millis(1200)).await;

    // 1. 優先查 mDNS `_adb-tls-connect`
    let mut target_addr: Option<String> = None;
    if let Ok((addr_opt, mdns_raw)) = mdns_find_connect_addr(adb_exe).await {
        if !mdns_raw.is_empty() {
            logs.push(format!("  mdns: {}", mdns_raw.replace('\n', " / ")));
        }
        if let Some(a) = addr_opt {
            logs.push(format!("  mDNS 找到位址：{a}"));
            target_addr = Some(a);
        }
    }

    // 2. 若 mDNS 沒回傳，再問手機 wlan0 IP（USB 序號若因 tcpip 暫時消失則不指定 -s 重問一次）
    if target_addr.is_none() {
        let mut ip_found = None;
        for _ in 0..3 {
            let (_, o, _, _) =
                run_adb_text(adb_exe, &["-s", serial, "shell", "ip -4 addr show wlan0"]).await?;
            if let Some(ip) = parse_wlan_ip(&o) {
                ip_found = Some(ip);
                break;
            }
            tokio::time::sleep(Duration::from_millis(700)).await;
        }
        if ip_found.is_none() {
            let (_, o, _, _) = run_adb_text(adb_exe, &["shell", "ip -4 addr show wlan0"]).await?;
            ip_found = parse_wlan_ip(&o);
        }
        if let Some(ip) = ip_found {
            let a = format!("{ip}:5555");
            logs.push(format!("  取得手機 WiFi 位址：{a}"));
            target_addr = Some(a);
        }
    }

    let Some(addr) = target_addr else {
        return Err(AdbError::Message(
            "找不到 mDNS 位址，請確認手機已連上同一 WiFi 或手動輸入 IP:埠".to_string(),
        ));
    };

    connect_with_retries(adb_exe, &addr, &mut logs).await?;
    Ok(WirelessResult {
        connected_addr: addr,
        logs,
    })
}

/// 全無線配對＋連線（Android 11+）：
/// `adb pair <pair_addr> <code>` → 若未填連線位址則查 `adb mdns services` → `adb connect <conn_addr>`
pub async fn wireless_pair_and_connect(
    adb_exe: &Path,
    pair_addr: &str,
    code: &str,
    conn_addr: &str,
) -> Result<WirelessResult, AdbError> {
    let mut logs = Vec::new();
    let p_addr = pair_addr.trim();
    let p_code = code.trim();
    let mut c_addr = conn_addr.trim().to_string();

    if p_addr.is_empty() && c_addr.is_empty() {
        return Err(AdbError::Message(
            "請填寫「配對位址＋配對碼」或「連線位址 (IP:埠)」".to_string(),
        ));
    }

    if !p_addr.is_empty() {
        if !is_valid_ip_port(p_addr) {
            return Err(AdbError::Message(
                "配對位址格式需為 IP:埠（例如 192.168.1.50:37123）".to_string(),
            ));
        }
        if p_code.len() != 6 || !p_code.chars().all(|c| c.is_ascii_digit()) {
            return Err(AdbError::Message("配對碼必須是手機上顯示的 6 位數字".to_string()));
        }
        logs.push(format!("執行 adb pair {p_addr} …"));
        let (_, stdout, stderr, _) = run_adb_text(adb_exe, &["pair", p_addr, p_code]).await?;
        let combined = format!("{stdout}\n{stderr}").trim().to_string();
        if !combined.is_empty() {
            logs.push(format!("  {}", combined.replace('\n', " / ")));
        }
        if !combined.contains("Successfully paired") {
            return Err(AdbError::Message(format!(
                "配對失敗（{combined}）：請確認配對碼未過期且與電腦在同一 WiFi"
            )));
        }
        tokio::time::sleep(Duration::from_millis(900)).await;
    }

    if c_addr.is_empty() {
        logs.push("未指定連線位址，查詢 adb mdns services …".to_string());
        let (found, raw) = mdns_find_connect_addr(adb_exe).await?;
        if !raw.is_empty() {
            logs.push(format!("  mdns: {}", raw.replace('\n', " / ")));
        }
        match found {
            Some(a) => {
                logs.push(format!("  mDNS 找到：{a}"));
                c_addr = a;
            }
            None => {
                return Err(AdbError::Message(
                    "找不到 mDNS 位址，請手動輸入手機「無線偵錯」主畫面的 IP:埠".to_string(),
                ));
            }
        }
    } else if !is_valid_ip_port(&c_addr) {
        return Err(AdbError::Message("連線位址格式需為 IP:埠".to_string()));
    }

    connect_with_retries(adb_exe, &c_addr, &mut logs).await?;
    Ok(WirelessResult {
        connected_addr: c_addr,
        logs,
    })
}

async fn connect_with_retries(
    adb_exe: &Path,
    addr: &str,
    logs: &mut Vec<String>,
) -> Result<(), AdbError> {
    logs.push(format!("執行 adb connect {addr} …"));
    let mut last_out = String::new();
    for attempt in 0..3 {
        let (_, stdout, stderr, _) = run_adb_text(adb_exe, &["connect", addr]).await?;
        let combined = format!("{stdout}\n{stderr}").trim().to_string();
        if !combined.is_empty() {
            logs.push(format!("  {combined}"));
        }
        if combined.contains("connected to") || combined.contains("already connected") {
            return Ok(());
        }
        last_out = combined;
        if attempt < 2 {
            tokio::time::sleep(Duration::from_millis(1000)).await;
        }
    }
    Err(AdbError::Message(format!(
        "連線 {addr} 失敗（{last_out}）：請確認在同一 WiFi 且未開啟 AP 隔離"
    )))
}

pub fn is_valid_ip_port(s: &str) -> bool {
    static RE_IP_PORT: OnceLock<Regex> = OnceLock::new();
    let re = RE_IP_PORT.get_or_init(|| {
        Regex::new(r"^\d{1,3}(\.\d{1,3}){3}:\d{1,5}$").expect("valid static ip:port regex")
    });
    re.is_match(s.trim())
}

/// 透過 `gh.exe release list -R NebulaHina/scrcpy-gui-launcher` 檢查最新 Release 版本
pub async fn check_github_latest_release(gh_exe: &Path) -> Result<Option<String>, AdbError> {
    if !gh_exe.is_file() {
        return Ok(None);
    }
    let mut cmd = Command::new(gh_exe);
    cmd.args([
        "release",
        "list",
        "-R",
        "NebulaHina/scrcpy-gui-launcher",
        "--limit",
        "1",
    ])
    .stdin(Stdio::null())
    .stdout(Stdio::piped())
    .stderr(Stdio::piped());
    #[cfg(windows)]
    cmd.creation_flags(CREATE_NO_WINDOW);

    let out = cmd
        .output()
        .await
        .map_err(|e| AdbError::SpawnFailed(format!("呼叫 gh.exe 失敗：{e}")))?;
    if !out.status.success() {
        let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return Err(AdbError::CommandFailed {
            code: out.status.code(),
            detail: err,
        });
    }
    let stdout = String::from_utf8_lossy(&out.stdout);
    let first_line = stdout.lines().next().unwrap_or("").trim();
    if first_line.is_empty() {
        return Ok(None);
    }
    // `gh release list` 輸出為 tab 分隔：TITLE \t TYPE \t TAG \t PUBLISHED
    let cols: Vec<&str> = first_line.split('\t').collect();
    let tag = cols
        .get(2)
        .or_else(|| cols.first())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    Ok(tag)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_devices_filters_non_device_states() {
        let sample = "\
List of devices attached
10AG4C1EUD0029T        device product:PD2408 model:V2408A device:PD2408 transport_id:1
192.168.1.42:5555      offline
emulator-5554          unauthorized
192.168.1.99:40123     device product:q2q model:SM_F9260 device:q2q transport_id:2
";
        let devs = parse_devices_output(sample);
        assert_eq!(devs.len(), 2);
        assert_eq!(devs[0].serial, "10AG4C1EUD0029T");
        assert_eq!(devs[0].model, "V2408A");
        assert_eq!(devs[1].serial, "192.168.1.99:40123");
    }

    #[test]
    fn parse_mdns_extracts_tls_connect_addr() {
        let sample = "\
List of discovered mdns services
adb-10AG4C1EUD0029T-nhIRVz\t_adb-tls-pairing._tcp\t192.168.1.50:37123
adb-10AG4C1EUD0029T-nhIRVz\t_adb-tls-connect._tcp\t192.168.1.50:41289
";
        assert_eq!(
            parse_mdns_connect_addr(sample),
            Some("192.168.1.50:41289".to_string())
        );
    }

    #[test]
    fn rotation_mapping_matches_verified_orientation() {
        assert_eq!(rotation_to_capture_orientation(0), 270);
        assert_eq!(rotation_to_capture_orientation(1), 0);
        assert_eq!(rotation_to_capture_orientation(2), 90);
        assert_eq!(rotation_to_capture_orientation(3), 180);
    }
}
