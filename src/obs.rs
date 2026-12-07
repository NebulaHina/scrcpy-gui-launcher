use crate::paths::AppPaths;
use base64::Engine;
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
use tokio_tungstenite::tungstenite::Message;

const DEFAULT_OBS_SCENE: &str = "シーン";
const DEFAULT_OBS_SOURCE: &str = "phone-cam";

static REQ_SEQ: AtomicU64 = AtomicU64::new(1);

/// OBS 虛擬攝影機啟動結果（每條訊息供 UI 寫入日誌）
#[derive(Debug, Clone)]
pub struct ObsReport {
    pub messages: Vec<String>,
    pub warnings: Vec<String>,
}

/// 啟動 OBS 虛擬攝影機（沒裝提示、沒跑就最小化背景拉起、已跑就走 obs-websocket v5）
pub async fn start_obs_virtual_cam(portrait: bool) -> ObsReport {
    let mut report = ObsReport {
        messages: Vec::new(),
        warnings: Vec::new(),
    };

    let Some(obs_exe) = AppPaths::find_obs_exe() else {
        report
            .warnings
            .push("需先裝 OBS（https://obsproject.com/download）；本次僅開啟手機鏡頭視窗".to_string());
        return report;
    };

    if is_process_running("obs64.exe") {
        match start_vcam_via_ws(portrait).await {
            Ok((ok_msgs, warns)) => {
                report.messages.extend(ok_msgs);
                report.warnings.extend(warns);
            }
            Err(err) => {
                report.warnings.push(err);
            }
        }
        return report;
    }

    // OBS 尚未執行 → 背景最小化啟動並直接開啟虛擬攝影機
    let mut cmd = Command::new(&obs_exe);
    cmd.args([
        "--startvirtualcam",
        "--minimize-to-tray",
        "--disable-shutdown-check",
    ]);
    if let Some(parent) = obs_exe.parent() {
        cmd.current_dir(parent);
    }
    match cmd.spawn() {
        Ok(_) => {
            report
                .messages
                .push("已在背景啟動 OBS（最小化到系統匣）並開啟虛擬攝影機".to_string());
            tokio::time::sleep(Duration::from_millis(1200)).await;
            if let Ok((ok_msgs, warns)) = start_vcam_via_ws(portrait).await {
                report.messages.extend(ok_msgs);
                report.warnings.extend(warns);
            }
        }
        Err(e) => {
            report.warnings.push(format!("OBS 啟動失敗：{e}"));
        }
    }

    report
}

/// 透過 obs-websocket v5 連線本機 OBS，切換直／橫畫布並啟動虛擬攝影機
async fn start_vcam_via_ws(portrait: bool) -> Result<(Vec<String>, Vec<String>), String> {
    let mut msgs = Vec::new();
    let mut warns = Vec::new();

    let cfg_path = AppPaths::obs_ws_config_path()
        .ok_or_else(|| "找不到 %APPDATA% 路徑，無法讀取 obs-websocket 設定".to_string())?;
    if !cfg_path.is_file() {
        return Err(
            "找不到 obs-websocket 設定檔：請在 OBS「工具 → WebSocket 伺服器設定」啟用後再試"
                .to_string(),
        );
    }

    let raw = std::fs::read_to_string(&cfg_path)
        .map_err(|e| format!("讀取 obs-websocket 設定失敗：{e}"))?;
    let cfg: Value = serde_json::from_str(raw.trim_start_matches('\u{feff}'))
        .map_err(|e| format!("解析 obs-websocket config.json 失敗：{e}"))?;

    let enabled = cfg
        .get("server_enabled")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    if !enabled {
        return Err(
            "OBS WebSocket 伺服器未開啟：請在 OBS「工具 → WebSocket 伺服器設定」勾選啟用"
                .to_string(),
        );
    }

    let port = cfg
        .get("server_port")
        .and_then(Value::as_u64)
        .filter(|&p| p > 0 && p <= 65535)
        .unwrap_or(4455);
    let password = cfg
        .get("server_password")
        .and_then(Value::as_str)
        .unwrap_or("");

    let url = format!("ws://127.0.0.1:{port}");
    let (mut ws, _) = tokio::time::timeout(
        Duration::from_secs(4),
        tokio_tungstenite::connect_async(&url),
    )
    .await
    .map_err(|_| format!("連線 OBS WebSocket ({url}) 逾時"))?
    .map_err(|e| format!("連線 OBS WebSocket ({url}) 失敗：{e}"))?;

    // 1. 接收 Hello (op = 0)
    let hello = recv_json(&mut ws).await?;
    let auth_obj = hello.pointer("/d/authentication");
    let identify = if let Some(auth) = auth_obj.filter(|v| !v.is_null()) {
        let salt = auth.get("salt").and_then(Value::as_str).unwrap_or("");
        let challenge = auth.get("challenge").and_then(Value::as_str).unwrap_or("");
        let token = compute_obs_ws_auth(password, salt, challenge);
        json!({
            "op": 1,
            "d": {
                "rpcVersion": 1,
                "authentication": token
            }
        })
    } else {
        json!({
            "op": 1,
            "d": {
                "rpcVersion": 1
            }
        })
    };
    send_json(&mut ws, &identify).await?;

    // 2. 接收 Identified (op = 2)
    let identified = recv_json(&mut ws).await?;
    if identified.get("op").and_then(Value::as_u64) != Some(2) {
        return Err("OBS WebSocket 驗證失敗（請確認密碼或重新啟動 OBS）".to_string());
    }

    // 3. 依手機直／橫方向調整畫布與 scene item transform（失敗僅記警告，不阻擋開啟虛擬攝影機）
    let (want_w, want_h) = if portrait { (1080, 1920) } else { (1920, 1080) };
    if let Ok(vs) = obs_request(&mut ws, "GetVideoSettings", json!({})).await {
        let cur_w = vs
            .pointer("/responseData/baseWidth")
            .and_then(Value::as_i64)
            .unwrap_or(0);
        let cur_h = vs
            .pointer("/responseData/baseHeight")
            .and_then(Value::as_i64)
            .unwrap_or(0);
        if cur_w != want_w || cur_h != want_h {
            if let Ok(st0) = obs_request(&mut ws, "GetVirtualCamStatus", json!({})).await {
                if st0
                    .pointer("/responseData/outputActive")
                    .and_then(Value::as_bool)
                    .unwrap_or(false)
                {
                    let _ = obs_request(&mut ws, "StopVirtualCam", json!({})).await;
                    tokio::time::sleep(Duration::from_millis(350)).await;
                }
            }
            if let Err(e) = obs_request(
                &mut ws,
                "SetVideoSettings",
                json!({
                    "baseWidth": want_w,
                    "baseHeight": want_h,
                    "outputWidth": want_w,
                    "outputHeight": want_h
                }),
            )
            .await
            {
                warns.push(format!("OBS 調整畫布尺寸警告：{e}"));
            } else {
                tokio::time::sleep(Duration::from_millis(300)).await;
                match obs_request(
                    &mut ws,
                    "GetSceneItemId",
                    json!({
                        "sceneName": DEFAULT_OBS_SCENE,
                        "sourceName": DEFAULT_OBS_SOURCE
                    }),
                )
                .await
                {
                    Ok(item_resp) => {
                        if let Some(item_id) = item_resp
                            .pointer("/responseData/sceneItemId")
                            .and_then(Value::as_i64)
                        {
                            if let Err(e) = obs_request(
                                &mut ws,
                                "SetSceneItemTransform",
                                json!({
                                    "sceneName": DEFAULT_OBS_SCENE,
                                    "sceneItemId": item_id,
                                    "sceneItemTransform": {
                                        "boundsType": "OBS_BOUNDS_SCALE_INNER",
                                        "boundsWidth": want_w,
                                        "boundsHeight": want_h,
                                        "boundsAlignment": 0,
                                        "positionX": 0,
                                        "positionY": 0
                                    }
                                }),
                            )
                            .await
                            {
                                warns.push(format!("OBS SetSceneItemTransform 警告：{e}"));
                            }
                        }
                    }
                    Err(e) => {
                        warns.push(format!("OBS 找不到 {DEFAULT_OBS_SCENE}/{DEFAULT_OBS_SOURCE} 來源（略過轉正）：{e}"));
                    }
                }
            }
        }
    }

    // 4. 若虛擬攝影機尚未啟動則呼叫 StartVirtualCam
    let already_active = obs_request(&mut ws, "GetVirtualCamStatus", json!({}))
        .await
        .ok()
        .and_then(|v| v.pointer("/responseData/outputActive").and_then(Value::as_bool))
        .unwrap_or(false);

    if already_active {
        msgs.push("OBS 虛擬攝影機已在執行中".to_string());
    } else {
        let r = obs_request(&mut ws, "StartVirtualCam", json!({})).await?;
        let ok = r
            .pointer("/requestStatus/result")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        if ok {
            msgs.push("已透過 obs-websocket 啟動 OBS 虛擬攝影機".to_string());
        } else {
            return Err("OBS StartVirtualCam 回傳失敗，請檢查 OBS 狀態".to_string());
        }
    }

    let _ = ws.close(None).await;
    Ok((msgs, warns))
}

async fn send_json<S>(ws: &mut S, val: &Value) -> Result<(), String>
where
    S: SinkExt<Message, Error = tokio_tungstenite::tungstenite::Error> + Unpin,
{
    let text = serde_json::to_string(val).map_err(|e| format!("JSON 序列化失敗：{e}"))?;
    ws.send(Message::Text(text))
        .await
        .map_err(|e| format!("傳送 OBS WebSocket 訊息失敗：{e}"))
}

async fn recv_json<S>(ws: &mut S) -> Result<Value, String>
where
    S: StreamExt<Item = Result<Message, tokio_tungstenite::tungstenite::Error>> + Unpin,
{
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    loop {
        let remain = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remain.is_zero() {
            return Err("等待 OBS WebSocket 回應逾時".to_string());
        }
        let next = tokio::time::timeout(remain, ws.next())
            .await
            .map_err(|_| "等待 OBS WebSocket 回應逾時".to_string())?;
        match next {
            Some(Ok(Message::Text(txt))) => {
                return serde_json::from_str(&txt)
                    .map_err(|e| format!("解析 OBS WebSocket JSON 失敗：{e}"));
            }
            Some(Ok(Message::Ping(_))) | Some(Ok(Message::Pong(_))) => continue,
            Some(Ok(Message::Close(_))) | None => {
                return Err("OBS WebSocket 連線已關閉".to_string());
            }
            Some(Ok(_)) => continue,
            Some(Err(e)) => return Err(format!("讀取 OBS WebSocket 失敗：{e}")),
        }
    }
}

async fn obs_request<S>(ws: &mut S, req_type: &str, data: Value) -> Result<Value, String>
where
    S: SinkExt<Message, Error = tokio_tungstenite::tungstenite::Error>
        + StreamExt<Item = Result<Message, tokio_tungstenite::tungstenite::Error>>
        + Unpin,
{
    let req_id = format!("req-{}", REQ_SEQ.fetch_add(1, Ordering::Relaxed));
    let payload = json!({
        "op": 6,
        "d": {
            "requestType": req_type,
            "requestId": req_id,
            "requestData": data
        }
    });
    send_json(ws, &payload).await?;

    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    while tokio::time::Instant::now() < deadline {
        let msg = recv_json(ws).await?;
        if msg.get("op").and_then(Value::as_u64) == Some(7)
            && msg.pointer("/d/requestId").and_then(Value::as_str) == Some(req_id.as_str())
        {
            return Ok(msg.get("d").cloned().unwrap_or(Value::Null));
        }
    }
    Err(format!("等待 OBS 指令 {req_type} 回應逾時"))
}

/// obs-websocket v5 標準認證計算：`base64(sha256(base64(sha256(password + salt)) + challenge))`
pub fn compute_obs_ws_auth(password: &str, salt: &str, challenge: &str) -> String {
    let b64 = base64::engine::general_purpose::STANDARD;
    let secret_hash = sha256(format!("{password}{salt}").as_bytes());
    let secret_b64 = b64.encode(secret_hash);
    let auth_hash = sha256(format!("{secret_b64}{challenge}").as_bytes());
    b64.encode(auth_hash)
}

/// 零外部相依 FIPS 180-4 SHA-256 實作
pub fn sha256(data: &[u8]) -> [u8; 32] {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];

    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];

    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut padded = data.to_vec();
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in padded.chunks_exact(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[i * 4],
                chunk[i * 4 + 1],
                chunk[i * 4 + 2],
                chunk[i * 4 + 3],
            ]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }

        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let t1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);

            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }

        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }

    let mut out = [0u8; 32];
    for (i, word) in h.iter().enumerate() {
        out[i * 4..i * 4 + 4].copy_from_slice(&word.to_be_bytes());
    }
    out
}

/// 透過 Win32 Toolhelp 快照檢查指定執行檔名稱是否正在系統執行
#[cfg(windows)]
pub fn is_process_running(exe_name: &str) -> bool {
    !find_pids_by_name(exe_name).is_empty()
}

#[cfg(not(windows))]
pub fn is_process_running(_exe_name: &str) -> bool {
    false
}

#[cfg(windows)]
pub fn find_pids_by_name(exe_name: &str) -> Vec<u32> {
    use windows::Win32::Foundation::CloseHandle;
    use windows::Win32::System::Diagnostics::ToolHelp::{
        CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W,
        TH32CS_SNAPPROCESS,
    };

    let target = exe_name.to_ascii_lowercase();
    let mut pids = Vec::new();
    unsafe {
        let Ok(snap) = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) else {
            return pids;
        };
        let mut entry = PROCESSENTRY32W {
            dwSize: std::mem::size_of::<PROCESSENTRY32W>() as u32,
            ..Default::default()
        };
        if Process32FirstW(snap, &mut entry).is_ok() {
            loop {
                let len = entry
                    .szExeFile
                    .iter()
                    .position(|&c| c == 0)
                    .unwrap_or(entry.szExeFile.len());
                let name = String::from_utf16_lossy(&entry.szExeFile[..len]).to_ascii_lowercase();
                if name == target {
                    pids.push(entry.th32ProcessID);
                }
                if Process32NextW(snap, &mut entry).is_err() {
                    break;
                }
            }
        }
        let _ = CloseHandle(snap);
    }
    pids
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sha256_matches_nist_abc_vector() {
        let digest = sha256(b"abc");
        let hex: String = digest.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(
            hex,
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }

    #[test]
    fn obs_ws_v5_auth_vector() {
        // obs-websocket v5 官方文件測試向量
        let auth = compute_obs_ws_auth(
            "supersecretpassword",
            "lM1GncleQOaCu9lT1yeUZhFYnqhsLLP1G5lAGo3ixaI=",
            "+IxH4CnCiqpX1rM9scsNynZzbOe4KhDeYcTNS3PDaeY=",
        );
        assert_eq!(auth, "1Ct943GAT+6YQUUX47Ia/ncufilbe6+oD6lY+5kaCu4=");
    }
}
