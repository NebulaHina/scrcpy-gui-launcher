# GEMINI 施工 prompt 包 — scrcpy-gui Rust 重寫

> 用法：**一次只貼一塊**，按 M1 → M2 → M3 → M4 順序。每塊貼完等它做完、`cargo build --release` 過了再貼下一塊。
> 開場先貼「通用規則」，再貼第一塊。

## 通用規則（先貼這段）

```text
你要在 C:\Users\NebulaHina\Documents\deepseek-harness\default-workspace\scrcpy-gui-rs\ 建一個 Rust 專案，把既有的 PowerShell + WinForms 版（C:\Users\NebulaHina\Documents\deepseek-harness\default-workspace\scrcpy-gui\scrcpy-gui.ps1，3,172 行）改寫成單一 exe 的 Rust GUI。完整規格在 scrcpy-gui-rs\SPEC.md，先完整讀完再動手。

硬性規則：
1. 只用 eframe/egui 0.29 + windows 0.58 + tokio + serde。禁止 Tauri、WebView2、Electron、Chromium。
2. 產物必須是單一 exe（#![windows_subsystem = "windows"]），不准彈 console。
3. 不准留 todo!()／unimplemented!()／假資料／空殼按鈕。
4. 程序呼叫與網路路徑不准 unwrap()，錯誤要顯示在狀態列。
5. 註解與 UI 文案用繁體中文。
6. cargo 在 C:\Users\NebulaHina\.cargo\bin\cargo.exe（不在 PATH，用絕對路徑呼叫）。
7. 每塊做完必須 `cargo build --release` 零錯誤，並回報改了哪些檔、各幾行。
8. 不准改 scrcpy::build_args 的對外簽名，也不准改 settings.json 的欄位名與字串型別。
```

## 區塊 1 — M1 骨架

```text
做 M1（SPEC.md 第 12 節）：
- 建 Cargo.toml、build.rs（嵌 assets/bigfish.ico 當 exe 圖示）、src 骨架（main/app/settings/paths/adb/scrcpy）。
- eframe 視窗：上方裝置下拉 + 重新整理按鈕；中間解析度/幀率/碼率三個單選列；下方啟動/停止 + 狀態列 + 日誌區。
- adb.rs：devices -l 解析、dumpsys 取旋轉、screencap、push、tcpip、mdns services、pair、connect。
- scrcpy.rs：build_args 先只支援「非虛擬螢幕」路徑（-s、--max-size、--max-fps、--video-bit-rate、--window-title=scrcpy），啟動用 tokio::process 並保存 Child，停止時 kill。
- settings.rs：讀寫 %APPDATA%\scrcpy-gui\settings.json；若 exe 同層或腳本同層有舊 settings.json 就遷移一次。
- 單例（single-instance）與 AUMID（SetCurrentProcessExplicitAppUserModelID）。
- 找 scrcpy 目錄順序：exe 同層 scrcpy-win64、%USERPROFILE%\Tools\scrcpy-win64*（名稱降冪）、%LOCALAPPDATA%\scrcpy、C:\Tools\scrcpy、PATH，最後回 C:\Users\NebulaHina\Tools\scrcpy-win64-v5.0.1。
做完回報：檔案清單與行數、cargo build --release 結果。
```

## 區塊 2 — M2 選項與虛擬螢幕

```text
做 M2（SPEC.md 第 4 節逐條實作）：
- 把 build_args 補完整：相機模式（--video-source=camera、--camera-id、--camera-size=1920x1080、--camera-fps、--capture-orientation、--window-title=scrcpy-camera）、虛擬螢幕（--new-display、--start-app、--no-vd-system-decorations、解析度正規式驗證）、音訊四段、--no-clipboard-autosync、--stay-awake、--always-on-top、--turn-screen-off、--no-control、--no-window、--window-borderless + --shortcut-mod=lsuper、--fullscreen 搭配 --window-x/--window-y、--record。
- 虛擬螢幕下拉（**可打字**，固定清單照舊版：1024x768／1600x1200／2160x1440／1920x1200／2560x1600／1280x720／1600x900／1920x1080／2560x1440／3840x2160／2160x1080／2340x1080／2560x1080／3440x1440／3840x1080／5120x1440／1080x1920／1440x2560／2560x1600/240，顯示格式「2560x1440（16:9）」），App 下拉讀 assets/app-labels.json 反查套件名。
- modes.rs：五個模式（自訂 + 4 預設）套用 SPEC.md 第 11 節的預設值，套用後寫一行摘要到日誌。
- 全螢幕螢幕選擇下拉（egui 沒 API，用 windows crate EnumDisplayMonitors 列螢幕）。
- 視窗位置記憶：scrcpy 結束後 GetWindowRect 寫回 WinX/WinY。
- 寫 6 個 build_args 單元測試：相機、虛擬螢幕+App、虛擬螢幕無 App、純錄影、無邊框、音訊 4 段。
做完回報：測試結果、單元測試輸出。
```

## 區塊 3 — M3 檔案與無線

```text
做 M3：
- 截圖：adb exec-out screencap -p 直接寫 PNG 到 ShotDir（空則 Pictures\scrcpy），檔名 <model>_<yyyyMMdd_HHmmss>.png，衝突加 _1。
- 錄影：RecordPath（空則 Videos\scrcpy）、檔名規則（RecStamp 決定是否加時間戳、多裝置加序號）、RecOpen 勾了自動開資料夾。
- 拖放傳檔：egui ctx.input raw dropped_files → 丟到背景 task 跑 adb push 到 /sdcard/Download/，結果寫日誌。
- 無線：切換按鈕（adb -s <serial> tcpip 5555 → 等 1 秒 → adb mdns services 找 _adb-tls-connect 的 IP:port → adb connect；USB 序號消失時不指定 -s 再問一次）、配對對話框（輸入手機顯示的 IP:埠 與 6 位配對碼 → adb pair → mdns → connect）。
- 拉回檔案按鈕（pull）。
做完回報：實測命令輸出（adb mdns services、adb pair 的原文）。
```

## 區塊 4 — M4 週邊與外觀

```text
做 M4：
- obs.rs：找 obs64.exe（Program Files / Program Files(x86)）；沒跑就用 --startvirtualcam --minimize-to-tray --disable-shutdown-check 拉起；已在跑就讀 %APPDATA%\obs-studio\plugin_config\obs-websocket\config.json，連 ws://127.0.0.1:<port>（預設 4455）走 obs-websocket v5 握手（Hello → Identify，authentication = base64(sha256(password+salt))）→ StartVirtualCam。直式時 SetSceneItemTransform 轉正，失敗只記警告。
- airplay.rs：AirPlayServer.exe 的開始/停止/最小化，檢查 Bonjour Service 狀態，編輯 airplay_settings.ini（三節 General/Display/Security，保留未知鍵與順序，UTF-8 無 BOM）。
- 外觀：明/暗/自訂底色（#AARRGGBB）、背景圖、玻璃按鈕（半透明底 + 1px 描邊 + hover/down 三態）。egui 沒有 backdrop blur，不要為此引入 WebView。
- 更新檢查：呼叫 C:\Users\NebulaHina\Tools\gh\bin\gh.exe release list -R NebulaHina/scrcpy-gui-launcher（不存在就略過），比對 CARGO_PKG_VERSION。
- 把 exe 的 manifest 補上 PerMonitorV2 DPI awareness。
做完回報：cargo build --release、實際啟動截圖（若能）。
```

## 驗收（貼在最後）

```text
最後自檢並回報：
1. cargo build --release 零錯誤、零警告。
2. 逐條對 SPEC.md 第 12 節的驗收項目打勾或說明未達成。
3. 列出所有檔案與行數。
4. 說明哪些行為無法在本機驗證（例如沒插手機、沒裝 OBS），不要假裝測過。
```