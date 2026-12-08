# scrcpy GUI Launcher（Rust 版）

Windows 上的 scrcpy 圖形啟動器。純 Rust 原生介面（eframe/egui + Win32），單一 exe，**不需要 .NET、WebView2 或 Chromium**。

原版是同功能的 PowerShell + WinForms 腳本（3,172 行、靠 wscript.exe 啟動、每個控制項都要手刻），本版整個重寫，取代原本的分支與發佈。

## 功能

| 分類 | 內容 |
|---|---|
| 裝置 | adb 裝置清單（含狀態／型號）、重新整理、多裝置同時啟動 |
| App | 讀取手機已安裝 App 清單、搜尋、直接以 `--start-app` 啟動 |
| 畫面 | 一般鏡像、**虛擬螢幕**（新顯示，可指定解析度／DPI／啟動 App）、鏡頭模式 |
| 模式預設 | 自訂／看劇／玩遊戲／錄影／虛擬攝影機，一鍵套用整組參數 |
| 影像選項 | 最大尺寸、最大 FPS、位元率、音訊來源（關閉／裝置／輸出重製／麥克風）、置頂、關螢幕、無控制、全螢幕、無邊框、視窗位置 |
| 檔案 | 拖放傳檔（push）、從裝置拉檔（pull）、截圖（存 PNG）、錄影（mp4/mkv） |
| 無線 | `adb tcpip` 切換、mDNS 自動探索、配對碼配對（Android 11+ 無線偵錯） |
| 週邊 | OBS WebSocket 控制錄影開關、AirPlay 接收端啟動 |
| 外觀 | 明／暗主題、主色調、背景圖、CJK 字型自動載入 |

## 無邊框視窗操作（Alt 系列）

勾選「無邊框」時，鏡像視窗沒有標題列，改用下列快速鍵（與原 PowerShell 版一致）：

| 操作 | 效果 |
|---|---|
| `Alt` + 左鍵拖曳 | 移動視窗（畫面中央／上緣；不會誤觸手機） |
| `Alt` + 左鍵拖曳邊緣 28px ／ `Alt` + `Ctrl` + 左鍵 | 縮放視窗 |
| `Alt` + `Ctrl` + 方向鍵 | 每次 80px 調整寬高 |
| `Alt` + `F` | 鋪滿目前螢幕，再按一次還原 |

放開後會把客戶區座標寫回 `settings.json`，下次啟動沿用。

## 需求

- Windows 10 1809+ / Windows 11 x64
- [scrcpy](https://github.com/Genymobile/scrcpy)（自帶 `adb.exe` 與 `scrcpy.exe`）
- 把 `scrcpy-win64-*` 資料夾放在 exe 同層，或在程式內指定路徑

## 使用

1. 下載 release 的 `scrcpy-gui-rs.exe`，放到自己喜歡的資料夾
2. 同層放 scrcpy 的資料夾（名稱含 `scrcpy` 即可自動偵測）
3. 手機開 USB 偵錯、接上線，程式會自動列出裝置
4. 設定會存在 `%APPDATA%\scrcpy-gui\settings.json`，欄位格式與舊 PowerShell 版完全相容，首次啟動會自動遷移舊設定

## 分支

- `main`：Rust 版（目前版本）
- `v1-ps`：原 PowerShell + WinForms 版（v1.2.0 以前的程式碼，保留供對照）

## 建置

`@
cargo build --release
`@

需要 Rust 1.75+ 與 MSVC 工具鏈；產物在 `target/release/scrcpy-gui-rs.exe`。

## 授權

MIT