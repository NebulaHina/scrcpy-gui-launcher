# scrcpy-gui-launcher → Rust 重寫規格（給實作者）

> 目標：把現行 PowerShell 5.1 + WinForms 版本（`scrcpy-gui.ps1`，3,172 行／52 個函式／v1.2.0）改寫成**單一 Rust exe**，功能對齊、啟動 <100ms、內嵌 `bigfish.ico`。
> 這份文件是「行為規格」，不是「程式碼翻譯」。所有命令列規則、檔案位置、坑都要照做。

## 0. 硬性約束

- 只用 `eframe`／`egui` + `windows` crate。**禁止** Tauri、WebView2、Electron、任何 Chromium。
- 產物是**單一 exe**，`#![windows_subsystem = "windows"]`（不彈 console）。
- 不准留 `todo!()`／`unimplemented!()`／假資料／空殼按鈕。每個按鈕按下去要真的做事。
- 網路與程序呼叫路徑禁止 `unwrap()`，一律 `Result` + 狀態列顯示錯誤。
- 註解與 UI 文案用繁體中文。
- 建置必須 `cargo build --release` 零錯誤。

## 1. 現況盤點（照這個對齊）

| 項目 | 現況 |
|---|---|
| 主程式 | `scrcpy-gui/scrcpy-gui.ps1`（140,160 B／3,172 行／52 函式） |
| UI 控制項 | 42 個（`$btn/$chk/$lbl/$cmb` 各一） |
| 輔助 | `InputGuard.cs`（跨權限拖放）、`MoveAssist.cs`（無邊框拖曳）、`lib/winid.dll`（視窗 AUMID） |
| 啟動器 | `scrcpy-gui.vbs` → `wscript.exe`（dock 圖示因此變成 wscript 方塊，Rust 版直接內嵌圖示解決） |
| scrcpy | 5.0.1（`--new-display`／`--start-app`／`--no-vd-system-decorations` 都有） |
| 設定 | 與腳本同層 `settings.json` |
| 單例 | `Local\NebulaHina.ScrcpyGui` mutex，重複啟動跳 MessageBox |
| AUMID | `NebulaHina.ScrcpyGui`（程序 + 視窗層級，讓工作列用魚圖示而不是 PowerShell 藍圖示） |

## 2. 選型

| 用途 | crate |
|---|---|
| GUI | `eframe = "0.29"`（`egui`、`egui_extras` 加 `image` feature） |
| 非同步／程序 | `tokio`（full） |
| 序列化 | `serde`／`serde_json` |
| Win32 | `windows = "0.58"`（`Win32_UI_WindowsAndMessaging`、`Win32_Graphics_Dwm`、`Win32_System_Threading`、`Win32_UI_Shell`、`Win32_Foundation`、`Win32_Storage_FileSystem`、`Win32_System_Com`） |
| WebSocket（OBS） | `tokio-tungstenite` + `futures-util` |
| 圖示／單例 | `single-instance`、`image`（載入 ico/png） |
| 日誌 | `tracing` + `tracing-subscriber`（寫 `%APPDATA%\scrcpy-gui\logs\app.log`） |

## 3. 專案結構

```text
scrcpy-gui-rs/
├─ Cargo.toml
├─ build.rs            # 嵌 bigfish.ico 當 exe 圖示（winres 或手寫 .rc + windres）
├─ assets/
│   ├─ bigfish.ico
│   └─ app-labels.json # 套件名 → 中文顯示名（沿用現有檔）
└─ src/
    ├─ main.rs         # 單例、AUMID、啟動 eframe
    ├─ app.rs          # App 狀態機、UI 版面、事件分派
    ├─ settings.rs     # settings.json 讀寫 + 舊檔遷移
    ├─ paths.rs        # 找 scrcpy 目錄、adb、exe、log、截圖/錄影目錄
    ├─ adb.rs          # devices / dumpsys 旋轉 / screencap / push / tcpip / mdns / pair / connect
    ├─ scrcpy.rs       # build_args() 純函式（最重要）+ spawn/kill/狀態
    ├─ modes.rs        # 5 個模式下拉：套用預設、摘要字串
    ├─ record.rs       # 錄影檔名、時間戳、開啟資料夾
    ├─ obs.rs          # OBS 啟動 + obs-websocket v5 StartVirtualCam
    ├─ airplay.rs      # 第三方 AirPlayServer.exe 啟動/停止/ini 編輯
    └─ ui/             # theme.rs（明暗/背景圖）、widgets.rs（扁平按鈕、玻璃按鈕）
```

### 模組邊界（不准互相亂呼叫）

- `scrcpy::build_args(&Selection) -> Result<Vec<String>, String>`：**純函式**，不碰 UI、不啟程序。可單元測試。
- `adb::*`：只回 `Result<T, AdbError>`，不 print。
- `app.rs`：唯一持有可變狀態的地方。

## 4. 命令列組裝（逐條照做，這是核心）

`build_args(sel: &Selection) -> Result<Vec<String>>`，輸出順序如下：

1. `-s <serial>` 永遠第一。
2. **相機模式**（模式下拉選到「虛擬攝影機（手機鏡頭）」時）：
   - 若勾了虛擬螢幕 → 記一條警告「相機模式不能同時開虛擬螢幕，已忽略」，**不阻擋**。
   - `--video-source=camera`
   - `--camera-id=<0|1>`（只接受 0/1，其他值一律當 `1`）
   - `--camera-size=1920x1080`
   - fps ≠ 不限 → `--camera-fps=<fps>`
   - `--capture-orientation=<deg>`：讀裝置目前的 `user_rotation`（見 `adb.rs` 規格），直立→`90` 或 `270` 依實際、橫放→`0`。**scrcpy 5.x 用 `--capture-orientation`，不是舊的 `--lock-video-orientation`。**
   - `--window-title=scrcpy-camera`
3. **非相機模式**：
   - 勾虛擬螢幕：
     - 取下拉文字，把 `（…` 之後整段切掉、去掉所有空白 → 例 `2560x1440（16:9）` → `2560x1440`。
     - 驗證正規式 `^[0-9]{2,5}x[0-9]{2,5}(/[0-9]{1,4})?$`；不合格就**中止啟動**並在日誌寫「解析度格式不對：…」。
     - `--new-display=<WxH[/dpi]>`
     - 下拉預設清單（可自由打字）：1024x768、1600x1200、2160x1440、1920x1200、2560x1600、1280x720、1600x900、1920x1080、2560x1440、3840x2160、2160x1080、2340x1080、2560x1080、3440x1440、3840x1080、5120x1440、1080x1920、1440x2560、2560x1600/240；顯示時附比例註記（例 `2560x1440（16:9）`）。
     - App 欄：使用者看到的是中文名。反查 `app-labels.json`（值→鍵）拿套件名；若文字本身長成 `名稱（com.pkg）` 就抓括號內。
     - 有 App → `--start-app=<pkg>` ＋ `--no-vd-system-decorations`（**必須**，否則 Android 17 + vivo 會把本體桌布拉黑且關掉也不會回來）。
     - 沒有 App → 只記警告（副螢幕會載入系統裝飾 → 本體桌布變黑），不阻擋。
     - **不要**同時加 `--max-size`（會被二次縮小）。
   - 沒勾虛擬螢幕但解析度 ≠ `原始` → `--max-size=<1920|1080|720>`
   - fps ≠ `不限` → `--max-fps=<120|60|30>`
   - 碼率 → `--video-bit-rate=<16M|8M|4M|2M>`
4. 音訊（4 選 1）：`0` → `--no-audio`；`1` → 不加（預設）；`2` → `--audio-source=playback` ＋ `--audio-dup`；`3` → `--audio-source=mic`。
5. 剪貼簿沒勾 → `--no-clipboard-autosync`。
6. `--stay-awake`：勾了且「非相機、非只看不控制」才加（否則 scrcpy 直接報錯）。
7. `--always-on-top`（勾置頂）。
8. `--turn-screen-off`：勾了且「非相機、非只看不控制」。
9. `--no-control`：勾「只看不控制」或相機模式。
10. `--no-window`：勾「純錄影」。
11. `--window-borderless`：勾無邊框；**同時**加 `--shortcut-mod=lsuper`（把 Alt+F 讓給啟動器，避免和 scrcpy 全螢幕互搶）。
12. 全螢幕：scrcpy 不能指定螢幕 → 先算目標螢幕工作區左上角，加 `--window-x=<x> --window-y=<y>`，再加 `--fullscreen`。
13. 錄影：`--record="<絕對路徑>"`（檔名規則見 `record.rs`）。
14. 視窗位置記憶：非全螢幕且設定裡有 `WinX/WinY` → 加 `--window-x/--window-y`；scrcpy 關閉後用 `GetWindowRect` 寫回設定（只記位置，不記大小）。
15. 最後若前面沒加過 `--window-title` → 加 `--window-title=scrcpy`。

> 順序不影響 scrcpy，但**同一旗標不准重複**。`build_args` 要有單元測試覆蓋：相機模式、虛擬螢幕+App、虛擬螢幕無 App、純錄影、無邊框、音訊 4 段。

## 5. adb 行為

| 功能 | 命令 |
|---|---|
| 列裝置 | `adb devices -l` → 解析 `serial`、`model:`、`device:`；只收 `device` 狀態 |
| 裝置旋轉 | `adb -s <serial> shell dumpsys display`（或 `settings get system user_rotation`）→ 0/90/180/270 |
| 截圖 | `adb -s <serial> exec-out screencap -p` → 直接寫 PNG 檔（不要先落手機） |
| 傳檔 | `adb -s <serial> push <file...> /sdcard/Download/`（多檔一次） |
| 切無線 | `adb -s <serial> tcpip 5555` → 等 1 秒 → `adb mdns services` 找含 `_adb-tls-connect` 的行，抓 `\d+\.\d+\.\d+\.\d+:\d+` → `adb connect <addr>` |
| 配對（全無線） | `adb pair <ip:port> <code>` → `adb mdns services` 找 `_adb-tls-connect` → `adb connect` |

注意：`tcpip` 重啟後 USB 序號可能暫時消失 → 抓不到就**不指定 `-s`** 再問一次。`mdns services` 可能回空（Bonjour／防火牆）→ 回報「找不到 mDNS 位址，請手動輸入 IP:埠」。

## 6. 錄影／截圖

- 錄影路徑：設定 `RecordPath` 空 → `Videos\scrcpy`（`%USERPROFILE%\Videos\scrcpy`）。
- 檔名：`<裝置model>_<yyyyMMdd_HHmmss>.mp4`；`RecStamp` 關閉時用 `<model>_<序號>.mp4`；多裝置（`MultiAll`）加 `_<n>`。
- `RecOpen` 勾了 → 錄影開始後用 `explorer /select,<path>` 或開資料夾。
- 截圖目錄：設定 `ShotDir` 空 → `Pictures\scrcpy`；檔名 `<model>_<yyyyMMdd_HHmmss>.png`，檔名衝突加 `_1`。
- 按鈕：`截圖`、`開啟資料夾`、`拉回檔案（pull）`。

## 7. OBS 虛擬攝影機（M4）

1. 找 `%ProgramFiles%\obs-studio\bin\64bit\obs64.exe`（含 `ProgramFiles(x86)`）。找不到 → 只開鏡頭視窗，日誌提示「需先裝 OBS」。
2. OBS 沒在跑 → `obs64.exe --startvirtualcam --minimize-to-tray --disable-shutdown-check`。
3. OBS 已在跑 → 讀 `%APPDATA%\obs-studio\plugin_config\obs-websocket\config.json`：
   - `server_enabled` 為 false → 提示去 OBS「工具 → WebSocket 伺服器設定」開啟。
   - 連 `ws://127.0.0.1:<server_port|4455>`，送 obs-websocket v5 握手（`Hello` → `Identify` 帶 `authentication` 的 `base64(sha256(password+salt))`）→ `StartVirtualCam`。
   - 直式（`capture-orientation` 90/270）→ 額外 `SetSceneItemTransform` 轉正（失敗不算錯，記警告）。

## 8. iOS / AirPlay（M4）

不是 scrcpy。現行是外掛第三方 `AirPlayServer.exe`：

- `開始`：檢查程序是否已跑 → 沒跑就 `Start-Process`（`IosMin` 勾了用最小化）；順便檢查 `Bonjour Service` 是否 Running，沒跑就警告。
- `停止`：`Stop-Process`。
- `設定`：讀寫同目錄 `airplay_settings.ini`（INI，三節 `General`／`Display`／`Security`，保留未知鍵與順序，UTF-8 無 BOM）。
- 狀態列：`● 接收中`／`● 未啟動`。

## 9. 外觀與設定

- 主題：明／暗／自訂底色（`#AARRGGBB`）＋背景圖（`assets` 找不到時回退到舊路徑）；玻璃按鈕＝半透明底色＋描邊＋hover/down 三態。
- **egui 沒有原生 backdrop blur**：先做「半透明純色 + 1px 描邊」即可，不要為此引入 WebView。
- 設定檔：**新的放** `%APPDATA%\scrcpy-gui\settings.json`；啟動時若存在舊的（腳本同層／exe 同層）就讀進來遷移一次。
- 單例：`single-instance` crate，第二個實例直接把既有視窗拉到前景。
- AUMID：`SetCurrentProcessExplicitAppUserModelID("NebulaHina.ScrcpyGui")`。
- 更新檢查：`gh.exe release list -R NebulaHina/scrcpy-gui-launcher`（`C:\Users\NebulaHina\Tools\gh\bin\gh.exe`，找不到就略過），版本號讀 `CARGO_PKG_VERSION`。

## 10. settings.json（必須相容舊檔）

```json
{
  "Theme": "light", "Color": "#FFF7FAFF", "Image": "",
  "OnTop": "0", "NewDisplay": "0", "NewDisplaySize": "1920x1080", "NewDisplayApp": "",
  "Fullscreen": "0", "FullscreenMonitor": "0", "Borderless": "0", "Mode": "0",
  "WinX": "", "WinY": "",
  "Size": "原始", "Fps": "不限", "Br": "8M", "Audio": "1", "Clipboard": "1",
  "MultiAll": "0", "IosMin": "1",
  "Record": "0", "RecordPath": "", "CamId": "1", "RecStamp": "1", "RecOpen": "1",
  "ShotDir": ""
}
```

舊檔所有值都是**字串**（含 `"0"/"1"` 布林）——讀進來時要容忍，寫回去時照舊格式寫字串，別改成 bool。

## 11. 五個模式（下拉：`自訂` + 4 個預設）

| 模式 | 預設值 |
|---|---|
| 看劇（虛擬螢幕） | 虛擬螢幕 ON、2560x1440、60fps、8M、保持喚醒、置頂、音訊電腦出聲、無邊框 |
| 玩遊戲 | 虛擬螢幕 OFF、原始解析度、120fps、16M、保持喚醒、關螢幕、音訊電腦出聲 |
| 錄影（純錄影） | 虛擬螢幕 OFF、1080、60fps、8M、保持喚醒、關螢幕、無音訊、純錄影視窗、錄影 ON |
| 虛擬攝影機（手機鏡頭） | 虛擬螢幕 OFF、原始、30fps、8M、保持喚醒、置頂、無音訊、只看不控制、無邊框 |
| 自訂 | 不套用，記住使用者最後一次選擇 |

套用模式後在日誌寫一行摘要：`模式：<name>（<來源>、<fps>、<碼率>、<視窗>、<音訊>）`。

## 12. 里程碑與驗收

### M1 骨架（可日常用）
- eframe 視窗、裝置下拉 + 重新整理、解析度/幀率/碼率、啟動/停止、settings 持久化、單例、AUMID、內嵌 ico。
- 驗收：接上手機 → 列表出現型號 → 按啟動 → scrcpy 開起來；關掉重開，選項還在。

### M2 選項補齊
- 虛擬螢幕 + App 清單（讀 `app-labels.json`）、音訊 4 段、全螢幕選螢幕、無邊框、置頂、保持喚醒、只看不控制、純錄影、視窗位置記憶、5 個模式。
- 驗收：`build_args` 單元測試 6 個情境全過；手動跑「看劇」模式真的開 2560x1440 虛擬螢幕。

### M3 檔案與無線
- 截圖、錄影（檔名/時間戳/開資料夾）、拖放傳檔（`egui` 的 `raw_input.dropped_files`）、無線切換 + 配對對話框 + mDNS。
- 驗收：拖一個檔進視窗 → 手機 `/sdcard/Download` 出現；無線切換後重新整理看得到 `IP:5555`。

### M4 週邊整合
- OBS 虛擬攝影機（websocket）、AirPlay 控制、主題/背景圖/玻璃按鈕、更新檢查。
- 驗收：開 OBS → 按虛擬攝影機 → Zoom/Discord 看到手機鏡頭；AirPlay 開始/停止正常。

## 13. 風險

| 風險 | 對策 |
|---|---|
| egui 沒有毛玻璃 | 先純色半透明；要模糊得自己叫 `DwmEnableBlurBehindWindow`，非必要不做 |
| 多螢幕 DPI 不一致 | 用 `GetDpiForWindow` 換算，視窗座標一律實體像素；記住位置時存實體像素 |
| 拖放到「以管理員執行」的視窗 | 現行靠 `InputGuard.cs` 提權；Rust 版若提權收不到 drop，**就不要以管理員執行**，改在 UI 提示 |
| 產物放 DSH 工作區會是 Low IL | exe 請放 `%USERPROFILE%\Tools\scrcpy-gui-rs\`，設定寫 `%APPDATA%` |
| `adb mdns` 不支援 | 退回手動輸入 IP:埠 |

## 14. 建置環境（本機實測）

- `C:\Users\NebulaHina\.cargo\bin\cargo.exe` = cargo 1.100.1（**不在 PATH**，要用絕對路徑或先 `$env:Path += ";$env:USERPROFILE\.cargo\bin"`）。
- `rustc 1.100.1`、host `x86_64-pc-windows-msvc`，VS2022 已裝。
- scrcpy 在 `C:\Users\NebulaHina\Tools\scrcpy-win64-v5.0.1\`（`scrcpy.exe` ＋ `adb.exe`）。
```