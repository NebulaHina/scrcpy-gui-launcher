# 手機鏡像 — scrcpy 啟動器

一個給 Windows 用的 **scrcpy 圖形啟動器**：不用記參數，點兩下就鏡像手機；額外做了「任天堂式」的無邊框視窗操作、16:9 虛擬螢幕、App 中文名稱清單、手機鏡頭當網路攝影機、以及 iPhone／iPad 的 AirPlay 接收端。

> 這是 PowerShell + WinForms 寫的單檔 GUI（`scrcpy-gui.ps1`），不需要安裝、不需要管理員權限；只要系統有 Windows PowerShell 5.1（Windows 10/11 內建）就能跑。

---

## 功能

| 分類 | 內容 |
|---|---|
| 基本 | 裝置清單自動偵測、解析度／幀率上限／位元率、保持常亮、視窗置頂、關閉手機螢幕、只看不控制、不開視窗（純錄影） |
| 模式預設集 | 下拉「模式」一鍵套用常用組合：**看劇（虛擬螢幕）／玩遊戲／錄影（純錄影）／虛擬攝影機（手機鏡頭）**；手動改任何參數會自動跳回「自訂」，不會出現顯示與實際不一致 |
| 音訊 | 不擷取／電腦出聲（手機靜音）／兩邊都出聲／麥克風（手機收音） |
| 剪貼簿 | 電腦↔手機剪貼簿同步（取消勾選即關閉） |
| 無線 | 一鍵 `adb tcpip 5555` → 抓手機 Wi-Fi IP → `adb connect`；另備 **無線配對** 對話框（Android 11+ 的配對碼流程：填 IP:埠＋6 位配對碼） |
| 16:9 虛擬螢幕 | 用 `--new-display` 開一塊真正的 16:9 顯示器（1920x1080 / 1080x1920 / 2560x1440 / 1280x720），可指定要跑在上面的 App |
| App 清單 | 直接讀 APK 的 `android:label`，下拉顯示「红果免费短剧」「蝦皮購物」這種看得懂的名字（送出時自動換回套件名） |
| 多裝置 | 插多支手機可「全部裝置各開一個視窗」，一次全部鏡像 |
| 鏡頭模式 | 把手機鏡頭當 webcam（`--video-source=camera`）：手機轉橫／轉直會自動重開視窗並換 OBS 畫布；虛擬攝影機模式下 Discord／Skype 這類 Chromium 程式也看得到 |
| 擷取／傳輸 | 一鍵**截圖**（存到「圖片\scrcpy」）、**開資料夾**、**從手機取回**（打手機路徑就拉回電腦）、把檔案**拖進視窗**直接丟進手機 |
| 錄影 | 錄影到指定檔名，預設自動帶時間戳 |
| iPhone／iPad | 內建 AirPlay 接收端控制（啟動／停止／設定），iPad 從控制中心選「AirPlay Receiver」就能鏡像 |
| 全螢幕 | 可選要鋪在哪一顆螢幕，並自動先落在該螢幕內的座標（不然 scrcpy 會跑到主螢幕） |
| 無邊框 | `--window-borderless`，加上自製的視窗操作（見下） |
| 外觀 | 深色／淺色／自訂顏色／背景圖；面板為半透明（文字類控制項全透明、輸入框取底圖平均色、按鈕用預先合成的玻璃底圖），換主題不會清掉背景圖 |

## 需求

- Windows 10 / 11
- [scrcpy](https://github.com/Genymobile/scrcpy)（含 `adb.exe`、`scrcpy.exe`）
- 手機已開啟 USB 偵錯
- （選用）iPhone／iPad 鏡像需要 `AirPlayServer.exe`，**不隨本包附上**；放在 `scrcpy-gui.ps1` 同層的 `AirPlayServer\` 資料夾即可

## 安裝

1. 下載 release 的 zip 並解壓。
2. 確認 `scrcpy-win64` 這個資料夾在**和 `scrcpy-gui.ps1` 同一層**：

```
手機鏡像\
├─ scrcpy-gui.ps1
├─ scrcpy-gui.vbs        ← 雙擊這個啟動（不會跳黑色主控台）
├─ MoveAssist.cs
├─ InputGuard.cs
├─ DragMove.cs
├─ bigfish.ico
├─ tools\
│  ├─ apk_label.py
│  └─ build_app_labels.py
└─ scrcpy-win64\         ← 放 scrcpy 解壓後的內容
   ├─ scrcpy.exe
   └─ adb.exe
```

3. 雙擊 `scrcpy-gui.vbs`。

> release 的 zip 已經把 `scrcpy-win64` 一起包好了，解壓即用。
> 若你自己換版本：資料夾叫 `scrcpy` 或 `scrcpy-win64` 都認得；找不到時會再依序找 `%USERPROFILE%\Tools\scrcpy-win64*`、`%LOCALAPPDATA%\scrcpy`、`C:\Tools\scrcpy`，最後退回程式所在資料夾。

## 無邊框視窗怎麼操作

無邊框時沒有標題列，所以移動／縮放靠把手（都要按住 **Alt**）：

| 動作 | 操作 |
|---|---|
| 移動視窗 | 按住 Alt，拖視窗**上緣 32px** |
| 調整大小 | 按住 Alt，拖**左／右／下邊緣 16px** |
| 改鏡像視窗大小（免滑鼠） | **Alt+Ctrl+方向鍵**（虛擬螢幕模式下最可靠） |
| 全螢幕 | **Alt+F**（鋪滿視窗所在的那顆螢幕；再按一次還原） |
| 一般點擊 | 直接點，事件照常送進手機（內容區域不攔截任何滑鼠事件） |

## 常見問題

**Q：每次開啟都跳「Windows 已保護您的電腦」（SmartScreen）？**
因為啟動器沒有數位簽章。建議用 `scrcpy-gui.vbs` 啟動（不經過 exe）；或自行編譯 `tools\launcher.cs` 並簽章。

**Q：畫面是白的／只有桌布？**
那是「16:9 虛擬螢幕」的正常現象——虛擬螢幕上只有桌布。請在右邊的 App 下拉挑一個 App，程式會用 `--start-app` 讓它跑在虛擬螢幕上。

**Q：App 下拉是套件名，不是中文？**
本機沒有 `app-labels.json` 或沒抓過。清單會退回顯示套件名，功能不受影響。要產生對照表：手機插好後在 `tools\` 目錄執行

```
python build_app_labels.py
```

它會用 adb 從每個 APK 抽出 `AndroidManifest.xml`／`resources.arsc` 解析 `android:label`，寫出 `app-labels.json`（放到和 `scrcpy-gui.ps1` 同一層或 `assets\` 底下都行）。

**Q：手機鏡頭模式在 Discord／OBS 看不到？**
要選「虛擬攝影機（手機鏡頭）」模式並先裝好 OBS（OBS 虛擬攝影機）；Chromium 系程式把相機擷取關在受限權杖沙箱裡，需要走 OBS 這條路。

**Q：AirPlay 那個「啟動接收端」沒反應？**
需要自備 `AirPlayServer.exe`（見「需求」）。另外接收器名稱不支援中文；改完設定要重新啟動接收端才會生效。

**Q：拖不動？**
按住 Alt 要從**上緣 32px**（移動）或**邊緣 16px**（縮放）開始；中間畫面區域刻意不拖曳，這樣點擊才不會被吃掉。

## 授權

本專案的程式碼以 MIT 授權釋出，見 [LICENSE](LICENSE)。
[scrcpy](https://github.com/Genymobile/scrcpy) 由 Genymobile 開發，授權為 Apache-2.0，**未**包含在本 repo 內。
