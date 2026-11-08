# 手機鏡像 — scrcpy 啟動器

一個給 Windows 用的 **scrcpy 圖形啟動器**：不用記參數，點兩下就鏡像手機；額外做了「任天堂式」的無邊框視窗操作、16:9 虛擬螢幕、以及 App 中文名稱清單。

> 這是 PowerShell + WinForms 寫的單檔 GUI（`scrcpy-gui.ps1`），不需要安裝、不需要管理員權限；只要系統有 Windows PowerShell 5.1（Windows 10/11 內建）就能跑。

---

## 功能

| 分類 | 內容 |
|---|---|
| 基本 | 裝置清單自動偵測、解析度／幀率上限／位元率、保持常亮、視窗置頂、關閉手機螢幕、不開視窗（純錄影） |
| 無線 | 一鍵 `adb tcpip 5555` → 抓手機 Wi-Fi IP → `adb connect`，全程背景執行不卡介面，完成後自動刷新並選中無線裝置 |
| 16:9 虛擬螢幕 | 用 `--new-display` 開一塊真正的 16:9 顯示器（1920x1080 / 1080x1920 / 2560x1440 / 1280x720），可指定要跑在上面的 App |
| App 清單 | 直接讀 APK 的 `android:label`，下拉顯示「红果免费短剧」「蝦皮購物」這種看得懂的名字（送出時自動換回套件名） |
| 全螢幕 | 可選要鋪在哪一顆螢幕，並自動先落在該螢幕內的座標（不然 scrcpy 會跑到主螢幕） |
| 無邊框 | `--window-borderless`，加上自製的視窗操作（見下） |
| 外觀 | 深色／淺色／自訂顏色／背景圖；面板為半透明（文字類控制項全透明、輸入框取底圖平均色、按鈕用預先合成的玻璃底圖），換主題不會清掉背景圖 |

## 需求

- Windows 10 / 11
- [scrcpy](https://github.com/Genymobile/scrcpy)（含 `adb.exe`、`scrcpy.exe`）
- 手機已開啟 USB 偵錯

## 安裝

1. 下載本專案（或解壓 release 的 zip）。
2. 把 scrcpy 的 `scrcpy-win64-vX.Y.Z` 整個資料夾改名成 `scrcpy-win64`，放在**和 `scrcpy-gui.ps1` 同一層**：

```
手機鏡像\
├─ scrcpy-gui.ps1
├─ scrcpy-gui.vbs        ← 雙擊這個啟動（不會跳黑色主控台）
├─ MoveAssist.cs
├─ InputGuard.cs
├─ bigfish.ico
└─ scrcpy-win64\         ← 放 scrcpy 解壓後的內容
   ├─ scrcpy.exe
   └─ adb.exe
```

3. 雙擊 `scrcpy-gui.vbs`。

> 找不到 `scrcpy-win64` 時，程式會依序找 `%LOCALAPPDATA%\scrcpy`、`%USERPROFILE%\Tools\scrcpy-win64-v5.0.1`、`C:\Tools\scrcpy`、最後找 `PATH`。

## 無邊框視窗怎麼操作

無邊框時沒有標題列，所以移動／縮放靠把手（都要按住 **Alt**）：

| 動作 | 操作 |
|---|---|
| 移動視窗 | 按住 Alt，拖視窗**上緣 32px** |
| 調整大小 | 按住 Alt，拖**左／右／下邊緣 16px** |
| 全螢幕 | **Alt+F**（鋪滿視窗所在的那顆螢幕；再按一次還原） |
| 一般點擊 | 直接點，事件照常送進手機（內容區域不攔截任何滑鼠事件） |

## 常見問題

**Q：每次開啟都跳「Windows 已保護您的電腦」（SmartScreen）？**
因為啟動器沒有數位簽章。建議用 `scrcpy-gui.vbs` 啟動（不經過 exe）；或自行編譯 `launcher.cs` 並簽章。

**Q：畫面是白的／只有桌布？**
那是「16:9 虛擬螢幕」的正常現象——虛擬螢幕上只有桌布。請在右邊的 App 下拉挑一個 App，程式會用 `--start-app` 讓它跑在虛擬螢幕上。

**Q：App 下拉是套件名，不是中文？**
本機沒有 `app-labels.json` 或沒抓過。清單會退回顯示套件名，功能不受影響。要產生對照表：手機插好後在 `tools\` 目錄執行

```
python build_app_labels.py
```

它會用 adb 從每個 APK 抽出 `AndroidManifest.xml`／`resources.arsc` 解析 `android:label`，寫出 `app-labels.json`（放到和 `scrcpy-gui.ps1` 同一層）。

**Q：拖不動？**
按住 Alt 要從**上緣 32px**（移動）或**邊緣 16px**（縮放）開始；中間畫面區域刻意不拖曳，這樣點擊才不會被吃掉。

## 授權

本專案的程式碼以 MIT 授權釋出，見 [LICENSE](LICENSE)。
[scrcpy](https://github.com/Genymobile/scrcpy) 由 Genymobile 開發，授權為 Apache-2.0，**未**包含在本 repo 內。
