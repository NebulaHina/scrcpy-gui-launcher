# scrcpy 圖形啟動器（v3：加外觀／背景設定，單選鈕避免下拉截字）
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# 只允許一個實例：兩個啟動器同時跑會有兩套拖曳邏輯搶同一個鏡像視窗。
$script:guiMutex = New-Object System.Threading.Mutex($false, 'Local\ScrcpyGuiLauncher.SingleInstance')
if (-not $script:guiMutex.WaitOne(0)) {
  [void][System.Windows.Forms.MessageBox]::Show('啟動器已經在執行了，請先關掉舊的視窗。', '手機鏡像 — scrcpy 啟動器')
  exit
}

function Find-ScrcpyDir {
  $cands = @(
    (Join-Path $PSScriptRoot 'scrcpy-win64'),
    (Join-Path $PSScriptRoot 'scrcpy')
  )
  $toolsRoot = Join-Path $env:USERPROFILE 'Tools'
  if (Test-Path -LiteralPath $toolsRoot) {
    $cands += @(Get-ChildItem -LiteralPath $toolsRoot -Directory -Filter 'scrcpy-win64*' -ErrorAction SilentlyContinue |
      Sort-Object Name -Descending | ForEach-Object { $_.FullName })
  }
  $cands += @(
    (Join-Path $env:LOCALAPPDATA 'scrcpy'),
    'C:\Tools\scrcpy'
  )
  foreach ($d in $cands) {
    if ($d -and (Test-Path -LiteralPath (Join-Path $d 'scrcpy.exe'))) { return $d }
  }
  $cmd = Get-Command scrcpy.exe -ErrorAction SilentlyContinue
  if ($cmd) { return (Split-Path $cmd.Source -Parent) }
  return $PSScriptRoot
}

$ScrcpyDir = Find-ScrcpyDir
$ScrcpyExe = Join-Path $ScrcpyDir 'scrcpy.exe'
$AdbExe    = Join-Path $ScrcpyDir 'adb.exe'
$SettingsFile = Join-Path $PSScriptRoot 'settings.json'
$AssetsDir    = Join-Path $PSScriptRoot 'assets'
$LibDir       = Join-Path $PSScriptRoot 'lib'
$LogDir       = Join-Path $PSScriptRoot 'logs'
if (-not (Test-Path -LiteralPath $LogDir)) { [void](New-Item -ItemType Directory -Path $LogDir -Force) }

function Resolve-AppFile([string]$subDir, [string]$fileName) {
  $p = Join-Path (Join-Path $PSScriptRoot $subDir) $fileName
  if (Test-Path -LiteralPath $p) { return $p }
  return (Join-Path $PSScriptRoot $fileName)
}
$AppVersion = '1.2.0'
$script:ghExe = ''
foreach ($g in @((Join-Path $env:ProgramFiles 'GitHub CLI\gh.exe'),
                 (Join-Path $env:LOCALAPPDATA 'GitHubCLI\bin\gh.exe'),
                 (Join-Path $env:USERPROFILE 'Tools\gh\bin\gh.exe'))) {
  if ($g -and (Test-Path -LiteralPath $g)) { $script:ghExe = $g; break }
}
if (-not $script:ghExe) {
  $gcmd = Get-Command gh.exe -ErrorAction SilentlyContinue
  if ($gcmd) { $script:ghExe = $gcmd.Source }
}

$settings = [ordered]@{ Theme = 'light'; Color = '#FFF7FAFF'; Image = ''; OnTop = '0'; NewDisplay = '0'; NewDisplaySize = '1920x1080'; NewDisplayApp = ''; Fullscreen = '0'; FullscreenMonitor = '0'; Borderless = '0'; Mode = '0'; WinX = ''; WinY = ''; Size = '原始'; Fps = '不限'; Br = '8M'; Audio = '1'; Clipboard = '1'; MultiAll = '0'; IosMin = '1'; Record = '0'; RecordPath = ''; CamId = '1'; RecStamp = '1'; RecOpen = '1'; ShotDir = '' }
if (Test-Path $SettingsFile) {
  try {
    $loaded = Get-Content $SettingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($k in @('Theme', 'Color', 'Image', 'OnTop', 'NewDisplay', 'NewDisplaySize', 'NewDisplayApp', 'Fullscreen', 'FullscreenMonitor', 'Borderless', 'Mode', 'WinX', 'WinY', 'Size', 'Fps', 'Br', 'Audio', 'Clipboard', 'MultiAll', 'IosMin', 'Record', 'RecordPath', 'CamId', 'RecStamp', 'RecOpen', 'ShotDir')) {
      if ($null -ne $loaded.$k -and "$($loaded.$k)" -ne '') { $settings[$k] = "$($loaded.$k)" }
    }
  } catch { }
}
if ($settings.Image -and -not (Test-Path -LiteralPath ([string]$settings.Image))) {
  $fallbackImg = Join-Path $AssetsDir ([IO.Path]::GetFileName([string]$settings.Image))
  if (Test-Path -LiteralPath $fallbackImg) { $settings.Image = $fallbackImg }
}

$script:frost = @{}
$script:bgKey = ''
$script:appListBusy = $false
$script:ndBusy = $false   # 還原設定時不要被事件覆寫
$script:bgBmp = $null

# App 中文名稱對照表（build_app_labels.py 產生：套件名 -> 顯示名稱）
$script:appLabels = @{}
$script:appPick = @{}
$appLabelFile = Resolve-AppFile 'assets' 'app-labels.json'
if (Test-Path $appLabelFile) {
  try {
    $map = Get-Content $appLabelFile -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($k in $map.PSObject.Properties) { $script:appLabels[$k.Name] = [string]$k.Value }
  } catch { }
}

function Save-Settings {
  try {
    $json = $settings | ConvertTo-Json
    if ($json -ne $script:lastSavedJson) {
      $json | Set-Content -Path $SettingsFile -Encoding UTF8
      $script:lastSavedJson = $json
    }
  } catch { }
}

# 工作列要當成獨立程式，否則會被歸到 powershell.exe 用它那個藍色 PS 圖示。
# 程序層級的 AUMID 對 powershell 宿主的視窗常常無效，所以主要靠「視窗層級」的 AUMID。
# 註：這裡用事先編好的 winid.dll（Add-Type 在本機某些情境會因暫存檔權限失敗）。
$AppId = 'NebulaHina.ScrcpyGui'
try {
  $dll = Resolve-AppFile 'lib' 'winid.dll'
  # 從位元組載入：Add-Type -Path 會被 .NET 當成「網路來源組件」而拒絕（0x80131515）
  [void][Reflection.Assembly]::Load([IO.File]::ReadAllBytes($dll))
  [void][WinAppId]::SetCurrentProcessExplicitAppUserModelID($AppId)
} catch {
  try { "[$(Get-Date -Format HH:mm:ss)] LOAD ERR $($_.Exception.Message)" | Add-Content (Join-Path $LogDir 'aumid.log') } catch { }
}

# 把 AUMID 掛到視窗本身，工作列才會去撿「開始功能表裡同 AUMID 捷徑」的圖示
function Set-WindowAppId($hwnd) {
  try { [void][WinAppId]::Set([IntPtr]$hwnd, $AppId) } catch {
    try { "[$(Get-Date -Format HH:mm:ss)] ERR $($_.Exception.Message)" | Add-Content (Join-Path $LogDir 'aumid.log') } catch { }
  }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = '手機鏡像 — scrcpy 啟動器'
$form.ClientSize = New-Object System.Drawing.Size(584, 942)
$form.StartPosition = 'CenterScreen'
$form.MaximizeBox = $false
$form.FormBorderStyle = 'FixedDialog'
$form.Font = New-Object System.Drawing.Font('Microsoft JhengHei UI', 10)

# ── 效能：雙緩衝（減少重繪閃爍與按鈕反應延遲） ──────
function Enable-DoubleBuffer($ctrl) {
  try {
    $pi = $ctrl.GetType().GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance,NonPublic')
    if ($pi) { $pi.SetValue($ctrl, $true, $null) }
  } catch { }
}
Enable-DoubleBuffer $form

# 視窗圖示（標題列 / 工作列 / Alt-Tab）：放一個 bigfish.ico 在 assets\ 或腳本旁邊就會自動套用
$IconFile = Resolve-AppFile 'assets' 'bigfish.ico'
if (Test-Path $IconFile) {
  try { $form.Icon = New-Object System.Drawing.Icon($IconFile) } catch { }
}

# 無邊框視窗的「Alt+左鍵拖曳移動」：Windows 沒有內建這個手勢。
# 做法是 GUI 自己用計時器輪詢游標與按鍵（不用全域勾子，避免有些機器上勾子收不到事件）。
$script:moveOk = $false
try {
  $csPath = Resolve-AppFile 'lib' 'MoveAssist.cs'
  if (Test-Path $csPath) {
    if (-not ('Dsh.MoveAssist' -as [type])) {
      Add-Type -TypeDefinition ([IO.File]::ReadAllText($csPath)) -ReferencedAssemblies 'System.Windows.Forms', 'System.Drawing'
    }
    $script:moveOk = $true
  }
} catch {
  $script:moveErr = $_.Exception.Message
}

# InputGuard：只負責「吞掉」Alt+左鍵那串事件，讓拖曳時不會在手機上點到東西。
# 它不搬視窗（搬視窗還是靠上面的計時器輪詢），所以兩套邏輯不會互搶。
$script:guardOk = $false
try {
  $guardPath = Resolve-AppFile 'lib' 'InputGuard.cs'
  if (Test-Path $guardPath) {
    if (-not ('Dsh.InputGuard' -as [type])) {
      Add-Type -TypeDefinition ([IO.File]::ReadAllText($guardPath)) -ReferencedAssemblies 'System.Windows.Forms', 'System.Drawing'
    }
    # 只吞「按下/放開」、不吞「移動」→ 游標照樣會動（吞移動才會凍結，實測過），
    # 所以 Alt+拖曳時手機端不會收到點擊。
    $script:guardOk = $true
  }
} catch {
  $script:guardErr = $_.Exception.Message
}

# 低階滑鼠勾子只當「實驗選項」：它會吞掉 Alt+左鍵，跟下面的輪詢拖曳同時跑會互相搶，
# 實測會變成兩邊各搬一半、看起來像拖不動。預設關閉，要試勾子才設 SCRCPY_GUI_HOOK=1。
$script:dragOk = $false
try {
  $hookPath = Resolve-AppFile 'lib' 'DragMove.cs'
  if ((Test-Path $hookPath) -and $env:SCRCPY_GUI_HOOK -eq '1') {
    if (-not ('Dsh.DragMove' -as [type])) {
      Add-Type -TypeDefinition ([IO.File]::ReadAllText($hookPath)) -ReferencedAssemblies 'System.Windows.Forms', 'System.Drawing'
    }
    $script:dragOk = [Dsh.DragMove]::Start()
  }
} catch {
  $script:dragErr = $_.Exception.Message
}
$script:maActive = $false
$script:maTarget = [IntPtr]::Zero
$script:maOffX = 0
$script:maOffY = 0
$script:maFixes = 0
$script:maFixTarget = [IntPtr]::Zero
$script:maFixX = 0
$script:maFixY = 0
$script:maFixUntil = [datetime]::MinValue
$script:maSawPress = $false
$script:maNeedRelease = $false
$script:maEdge = 0
$script:maStartX = 0
$script:maStartY = 0
$script:maStartW = 0
$script:maStartH = 0
$script:maGrabX = 0
$script:maGrabY = 0
$script:maFixW = 0
$script:maFixH = 0
$script:maFsSeen = $false
$script:maFsAt = [datetime]::MinValue
$script:maNormalX = 0
$script:maNormalY = 0
$script:maNormalW = 0
$script:maNormalH = 0
$script:diagAt = [datetime]::MinValue
$script:maHintAt = [datetime]::MinValue
$script:maMirror = [IntPtr]::Zero
$script:maMirrorAt = [datetime]::MinValue
$script:keyPrev = @{}
$script:keyAt = [datetime]::MinValue

# 「Alt+左鍵拖曳移動鏡像視窗」：用計時器輪詢游標，不依賴全域滑鼠勾子。
# 僅在設了 SCRCPY_GUI_TRACE=1 時寫入 move.log，避免日常使用不斷寫盤。
function Trace($m) {
  if ($env:SCRCPY_GUI_TRACE -ne '1') { return }
  try { ('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss.fff'), $m) | Add-Content -Path (Join-Path $LogDir 'move.log') } catch { }
}

# 「Alt+左鍵拖曳移動鏡像視窗」：用計時器輪詢游標，不依賴全域滑鼠勾子。
function Start-MoveWatcher {
  if ($script:tMove) { $script:tMove.Start(); return }
  Trace 'watcher: start'
  $script:tMove = New-Object System.Windows.Forms.Timer
  $script:tMove.Interval = 16   # 60fps 等級的輪詢，拖起來才不會一格一格
  $script:tMove.Add_Tick({
    try {
      if (-not $chkBorderless.Checked) { return }
      $alt = [Dsh.MoveAssist]::AltDown()
      # 左鍵狀態：有 InputGuard 時，被吞掉的那次按下只有 Guard 看得到（GetAsyncKeyState 會是「沒按」），
      # 所以兩個來源取聯集；兩者都沒有才算放開。
      $down = [Dsh.MoveAssist]::LeftDown()
      if ($script:guardOk) {
        try { if ([Dsh.InputGuard]::PressActive) { $down = $true } } catch { }
      }
      $cx = [Dsh.MoveAssist]::CursorX()
      $cy = [Dsh.MoveAssist]::CursorY()

      # 診斷（只在按住 Alt 時每 0.5 秒寫一行），用來確認「攔截後按鍵狀態」與輪詢看到的一致。
      if ($alt) {
        $nowd = Get-Date
        if (($nowd - $script:diagAt).TotalMilliseconds -gt 500) {
          $script:diagAt = $nowd
          $pa = $false
          if ($script:guardOk) { try { $pa = [Dsh.InputGuard]::PressActive } catch { } }
          Trace ('diag alt=1 left=' + [int]$down + ' press=' + [int]$pa + ' guard=' + [int]$script:guardOk + ' saw=' + [int]$script:maSawPress + ' active=' + [int]$script:maActive + ' cursor=' + $cx + ',' + $cy)
        }
      }

      # Alt+Ctrl+方向鍵：直接改鏡像視窗大小（不需要滑鼠，虛擬螢幕模式下最可靠的路）。
      # ←/→ 改寬、↑/↓ 改高，一次 80px；長按會連續觸發（每次跨越「由放開到按住」才動一格）。
      if ($alt -and [Dsh.MoveAssist]::KeyDown(0x11)) {
        $kh = $script:maMirror
        if (($kh -eq [IntPtr]::Zero) -or (-not [Dsh.MoveAssist]::Alive($kh))) {
          $kh = [Dsh.MoveAssist]::FindMirrorWindow()
          $script:maMirror = $kh
          $script:maMirrorAt = Get-Date
        }
        if ($kh -ne [IntPtr]::Zero) {
          $nowk = Get-Date
          $step = 80
          foreach ($spec in @(, @(0x25, -1, 0)) + @(, @(0x27, 1, 0)) + @(, @(0x26, 0, -1)) + @(, @(0x28, 0, 1))) {
            $vk = [int]$spec[0]
            $dx = [int]$spec[1]
            $dy = [int]$spec[2]
            if ([Dsh.MoveAssist]::KeyDown($vk)) {
              $held = $false
              if ($script:keyPrev.ContainsKey($vk)) { $held = [bool]$script:keyPrev[$vk] }
              $repeat = ($held -and (($nowk - $script:keyAt).TotalMilliseconds -gt 220))
              if (-not $held -or $repeat) {
                $script:keyPrev[$vk] = $true
                $script:keyAt = $nowk
                $kl = [Dsh.MoveAssist]::RectLeft($kh)
                $kt = [Dsh.MoveAssist]::RectTop($kh)
                $kw = [Dsh.MoveAssist]::RectRight($kh) - $kl
                $khh = [Dsh.MoveAssist]::RectBottom($kh) - $kt
                if ($dx -ne 0) { $kw = $kw + ($dx * $step) }
                if ($dy -ne 0) { $khh = $khh + ($dy * $step) }
                if ($kw -lt 240) { $kw = 240 }
                if ($khh -lt 240) { $khh = 240 }
                [Dsh.MoveAssist]::Resize($kh, $kl, $kt, $kw, $khh)
                $script:maFixTarget = $kh
                $script:maFixX = $kl
                $script:maFixY = $kt
                $script:maFixW = $kw
                $script:maFixH = $khh
                $script:maFixUntil = (Get-Date).AddSeconds(2.5)
                $script:maFixes = 0
                $mm = '鍵盤調整大小：' + [Dsh.MoveAssist]::Rect($kh)
                Trace $mm
                Add-Log $mm
              }
            } else {
              $script:keyPrev[$vk] = $false
            }
          }
        }
      } else {
        $script:keyPrev = @{}
      }

      # Alt+F：由我們自己把鏡像鋪滿它所在的那顆螢幕（再按一次還原）。
      # 狀態以「視窗實際有沒有鋪滿」為準，而不是只靠自己的旗標：
      # scrcpy 自己也會吃掉 Alt+F，若它先一步鋪滿，我們仍能正確還原。
      if ($alt -and [Dsh.MoveAssist]::KeyDown(0x46)) {
        if (-not $script:maFsSeen) {
          $script:maFsSeen = $true
          $fh = [Dsh.MoveAssist]::FindMirrorWindow()
          if ($fh -ne [IntPtr]::Zero) {
            $full = [Dsh.MoveAssist]::LooksFullscreen($fh)
            if ($script:maFsOn -or $full) {
              $px = $script:maFsPrevX; $py = $script:maFsPrevY
              $pw = $script:maFsPrevW; $ph = $script:maFsPrevH
              if ($pw -le 0 -or $ph -le 0) { $px = $script:maNormalX; $py = $script:maNormalY; $pw = $script:maNormalW; $ph = $script:maNormalH }
              if ($pw -gt 0 -and $ph -gt 0) {
                [Dsh.MoveAssist]::Resize($fh, $px, $py, $pw, $ph)
                $script:maFsOn = $false
                $script:maFsPrevW = 0
                $script:maFixTarget = $fh
                $script:maFixX = $px
                $script:maFixY = $py
                $script:maFixW = $pw
                $script:maFixH = $ph
                $script:maFixUntil = (Get-Date).AddSeconds(2.5)
                $script:maFixes = 0
                $m = '全螢幕：還原成 ' + [Dsh.MoveAssist]::Rect($fh)
                Trace $m
                Add-Log $m
              }
            } else {
              $script:maFsPrevX = [Dsh.MoveAssist]::RectLeft($fh)
              $script:maFsPrevY = [Dsh.MoveAssist]::RectTop($fh)
              $script:maFsPrevW = [Dsh.MoveAssist]::RectRight($fh) - $script:maFsPrevX
              $script:maFsPrevH = [Dsh.MoveAssist]::RectBottom($fh) - $script:maFsPrevY
              [Dsh.MoveAssist]::SnapToMonitor($fh)
              $script:maFsOn = $true
              $script:maFixTarget = $fh
              $script:maFixX = [Dsh.MoveAssist]::RectLeft($fh)
              $script:maFixY = [Dsh.MoveAssist]::RectTop($fh)
              $script:maFixW = [Dsh.MoveAssist]::RectRight($fh) - $script:maFixX
              $script:maFixH = [Dsh.MoveAssist]::RectBottom($fh) - $script:maFixY
              $script:maFixUntil = (Get-Date).AddSeconds(2.5)
              $script:maFixes = 0
              $m = '全螢幕：鋪滿所在螢幕，' + [Dsh.MoveAssist]::Rect($fh)
              Trace $m
              Add-Log $m
            }
          }
        }
      } else {
        $script:maFsSeen = $false
      }

      # 隨時記住「最近一次不是全螢幕」的大小，供 Alt+F 還原用（就算 scrcpy 先動手也還原得回去）。
      if (-not $script:maActive) {
        # 控制代碼快取：列舉視窗很貴，沒必要每 25ms 做一次（這正是拖曳卡頓的來源）
        $nw = $script:maMirror
        $stale = ($nw -eq [IntPtr]::Zero) -or (-not [Dsh.MoveAssist]::Alive($nw)) -or (((Get-Date) - $script:maMirrorAt).TotalMilliseconds -gt 900)
        if ($stale) {
          $nw = [Dsh.MoveAssist]::FindMirrorWindow()
          $script:maMirror = $nw
          $script:maMirrorAt = Get-Date
        }
        if ($nw -ne [IntPtr]::Zero -and -not [Dsh.MoveAssist]::LooksFullscreen($nw)) {
          $script:maNormalX = [Dsh.MoveAssist]::RectLeft($nw)
          $script:maNormalY = [Dsh.MoveAssist]::RectTop($nw)
          $script:maNormalW = [Dsh.MoveAssist]::RectRight($nw) - $script:maNormalX
          $script:maNormalH = [Dsh.MoveAssist]::RectBottom($nw) - $script:maNormalY
        }
      }

      if (-not $script:maActive) {
        if (-not $down) { $script:maNeedRelease = $false }
        if ($down -and $alt -and -not $script:maNeedRelease) {
          if (-not $script:maSawPress) {
            $script:maSawPress = $true
            $h = [Dsh.MoveAssist]::SdlWindowUnderCursor()
            if ($h -ne [IntPtr]::Zero) {
              $script:maTarget = $h
              $script:maEdge = [Dsh.MoveAssist]::EdgeAt($h, $cx, $cy, 28)
              # Alt+Ctrl：不管抓在畫面哪裡，一律當成「右下角縮放」。
              # 原因：虛擬螢幕的視窗常常和螢幕一樣大（甚至更大）、而且畫面常有黑邊，
              # 實際視窗邊緣和眼睛看到的影片邊緣不是同一條線，16~20px 的邊緣判定常常抓不到。
              # （不用 Alt+Shift：這台裝了日/英/繁三種輸入法，Alt+Shift 會切輸入語言。）
              if ([Dsh.MoveAssist]::KeyDown(0x11)) { $script:maEdge = 10 }
              if ($script:maEdge -band 4) { $script:maEdge = $script:maEdge -band 3 }  # 上緣不用來縮放，改用來移動
              $script:maStartX = [Dsh.MoveAssist]::RectLeft($h)
              $script:maStartY = [Dsh.MoveAssist]::RectTop($h)
              $script:maStartW = [Dsh.MoveAssist]::RectRight($h) - $script:maStartX
              $script:maStartH = [Dsh.MoveAssist]::RectBottom($h) - $script:maStartY
              $script:maGrabX = $cx
              $script:maGrabY = $cy
              $script:maActive = $true
              $script:maFixes = 0
              $script:maFixTarget = [IntPtr]::Zero
              $script:maFixX = $script:maStartX
              $script:maFixY = $script:maStartY
              $script:maFixW = $script:maStartW
              $script:maFixH = $script:maStartH
              if ($script:maEdge -eq 0) {
                $m = '移動：開始拖曳，視窗 ' + [Dsh.MoveAssist]::Rect($h) + ' cursor=' + $cx + ',' + $cy + ' edge=0'
              } else {
                $m = '調整大小：' + $(if ($script:maEdge -eq 10) { 'Alt+Ctrl 任意位置' } else { '抓住邊緣 ' + $script:maEdge }) + '，視窗 ' + [Dsh.MoveAssist]::Rect($h) + ' cursor=' + $cx + ',' + $cy + ' edge=' + $script:maEdge
              }
              Trace $m
              Add-Log $m
            } else {
              $why = [Dsh.MoveAssist]::DescribeAtCursor()
              Trace ('Alt+左鍵，但游標下不是鏡像視窗 -> ' + $why)
              Add-Log ('移動：有按 Alt+左鍵，但沒抓到鏡像視窗（游標下是 ' + $why + '）')
            }
          }
        } else {
          $script:maSawPress = $false
        }
      } else {
        if ($down) {
          if ($alt -and [Dsh.MoveAssist]::Alive($script:maTarget)) {
            $dx = $cx - $script:maGrabX
            $dy = $cy - $script:maGrabY
            if ($script:maEdge -eq 0) {
              $tx = $script:maStartX + $dx
              $ty = $script:maStartY + $dy
              [Dsh.MoveAssist]::Move($script:maTarget, $tx, $ty)
              $script:maFixX = $tx
              $script:maFixY = $ty
              $script:maFixW = $script:maStartW
              $script:maFixH = $script:maStartH
            } else {
              $nx = $script:maStartX
              $ny = $script:maStartY
              $nw = $script:maStartW
              $nh = $script:maStartH
              if ($script:maEdge -band 1) { $nx = $script:maStartX + $dx; $nw = $script:maStartW - $dx }
              if ($script:maEdge -band 2) { $nw = $script:maStartW + $dx }
              if ($script:maEdge -band 4) { $ny = $script:maStartY + $dy; $nh = $script:maStartH - $dy }
              if ($script:maEdge -band 8) { $nh = $script:maStartH + $dy }
              if ($nw -lt 200) { $nw = 200 }
              if ($nh -lt 200) { $nh = 200 }
              [Dsh.MoveAssist]::Resize($script:maTarget, $nx, $ny, $nw, $nh)
              $script:maFixX = $nx
              $script:maFixY = $ny
              $script:maFixW = $nw
              $script:maFixH = $nh
            }
          }
        } else {
          $script:maActive = $false
          $script:maSawPress = $false
          $script:maNeedRelease = $true
          $script:maFixTarget = $script:maTarget
          $script:maFixUntil = (Get-Date).AddSeconds(2.5)
          $m = '放開：目標 (' + $script:maFixX + ',' + $script:maFixY + ') ' + $script:maFixW + 'x' + $script:maFixH
          Trace $m
          Add-Log $m
          # Alt+拖曳結束就把位置記進 settings.json，下次啟動直接回到同一個地方
          Save-MirrorPos
        }
      }

      if ($script:maFixTarget -ne [IntPtr]::Zero) {
        if ((Get-Date) -lt $script:maFixUntil) {
          if ([Dsh.MoveAssist]::Alive($script:maFixTarget)) {
            $l = [Dsh.MoveAssist]::RectLeft($script:maFixTarget)
            $t = [Dsh.MoveAssist]::RectTop($script:maFixTarget)
            $w2 = [Dsh.MoveAssist]::RectRight($script:maFixTarget) - $l
            $h2 = [Dsh.MoveAssist]::RectBottom($script:maFixTarget) - $t
            if (($l -ne $script:maFixX) -or ($t -ne $script:maFixY) -or ($w2 -ne $script:maFixW) -or ($h2 -ne $script:maFixH)) {
              [Dsh.MoveAssist]::Resize($script:maFixTarget, $script:maFixX, $script:maFixY, $script:maFixW, $script:maFixH)
              $script:maFixes++
            }
          } else {
            Trace ('補位結束（視窗已關），共 ' + $script:maFixes + ' 次')
            $script:maFixTarget = [IntPtr]::Zero
          }
        } else {
          Trace ('補位完成，共 ' + $script:maFixes + ' 次')
          $script:maFixTarget = [IntPtr]::Zero
        }
      }
    } catch {
      Trace ('tick err: ' + $_.Exception.Message)
    }
  })
  $script:tMove.Start()
}

function New-Label($text, $x, $y, $w = 110) {
  $l = New-Object System.Windows.Forms.Label
  $l.Text = $text
  $l.Location = New-Object System.Drawing.Point($x, $y)
  $l.Size = New-Object System.Drawing.Size($w, 24)
  $l.TextAlign = 'MiddleLeft'
  return $l
}

function New-Radio($text, $x, $y, $checked = $false) {
  $r = New-Object System.Windows.Forms.RadioButton
  $r.Text = $text
  $r.Location = New-Object System.Drawing.Point($x, $y)
  $r.AutoSize = $true
  $r.Checked = $checked
  return $r
}

# ── 裝置 ─────────────────────────────────────────────
$gDevice = New-Object System.Windows.Forms.GroupBox
$gDevice.Text = '裝置'
$gDevice.Location = New-Object System.Drawing.Point(12, 8)
$gDevice.Size = New-Object System.Drawing.Size(560, 64)

$cmbDevice = New-Object System.Windows.Forms.ComboBox
$cmbDevice.Location = New-Object System.Drawing.Point(14, 24)
$cmbDevice.Size = New-Object System.Drawing.Size(422, 26)
$cmbDevice.DropDownStyle = 'DropDownList'

$btnRefresh = New-Object System.Windows.Forms.Button
$btnRefresh.Text = '重新整理'
$btnRefresh.Location = New-Object System.Drawing.Point(444, 22)
$btnRefresh.Size = New-Object System.Drawing.Size(102, 28)

$gDevice.Controls.AddRange(@($cmbDevice, $btnRefresh))

# ── 畫面 ─────────────────────────────────────────────
$gVideo = New-Object System.Windows.Forms.GroupBox
$gVideo.Text = '畫面'
$gVideo.Location = New-Object System.Drawing.Point(12, 78)
$gVideo.Size = New-Object System.Drawing.Size(560, 172)

# 每一列都用一個透明 Panel 包起來：WinForms 的單選鈕只認「同一個父容器」為一組，
# 全部塞進 $gVideo 會被當成同一組 —— 點一列，其他列的選擇就被清掉。
function New-RadioRow($y) {
  $p = New-Object System.Windows.Forms.Panel
  $p.Location = New-Object System.Drawing.Point(136, $y)
  $p.Size = New-Object System.Drawing.Size(410, 26)
  $p.BackColor = [System.Drawing.Color]::Transparent
  return $p
}

$lblSize = New-Label '解析度上限' 14 22 116
$rowSize = New-RadioRow 19
$rbSizeRaw  = New-Radio '原始'   4 3 $true
$rbSize1920 = New-Radio '1920'  98 3
$rbSize1080 = New-Radio '1080' 198 3
$rbSize720  = New-Radio '720'  298 3
$rowSize.Controls.AddRange(@($rbSizeRaw, $rbSize1920, $rbSize1080, $rbSize720))

$lblFps = New-Label '幀率上限' 14 50 116
$rowFps = New-RadioRow 47
$rbFpsRaw = New-Radio '不限'   4 3 $true
$rbFps120 = New-Radio '120'   98 3
$rbFps60  = New-Radio '60'   198 3
$rbFps30  = New-Radio '30'   298 3
$rowFps.Controls.AddRange(@($rbFpsRaw, $rbFps120, $rbFps60, $rbFps30))

$lblBr = New-Label '位元率' 14 78 116
$rowBr = New-RadioRow 75
$rbBr16 = New-Radio '16M'   4 3
$rbBr8  = New-Radio '8M'   98 3 $true
$rbBr4  = New-Radio '4M'  198 3
$rbBr2  = New-Radio '2M'  298 3
$rowBr.Controls.AddRange(@($rbBr16, $rbBr8, $rbBr4, $rbBr2))

# 虛擬螢幕（scrcpy --new-display）：另開一個指定比例的顯示器，滿版不裁切。
$chkNewDisp = New-Object System.Windows.Forms.CheckBox
$chkNewDisp.Text = '虛擬螢幕'
$chkNewDisp.Location = New-Object System.Drawing.Point(14, 109)
$chkNewDisp.AutoSize = $true

$cmbNewDisp = New-Object System.Windows.Forms.ComboBox
$cmbNewDisp.Location = New-Object System.Drawing.Point(140, 106)
$cmbNewDisp.Size = New-Object System.Drawing.Size(198, 26)
$cmbNewDisp.DropDownStyle = 'DropDown'  # 可打字：想用別的解析度就直接輸入，例如 1600x900 或 2560x1600/240
foreach ($it in @(
    '1024x768（4:3）', '1600x1200（4:3）',
    '2160x1440（3:2）',
    '1920x1200（16:10）', '2560x1600（16:10）',
    '1280x720（16:9）', '1600x900（16:9）', '1920x1080（16:9）', '2560x1440（16:9）', '3840x2160（16:9）',
    '2160x1080（18:9）', '2340x1080（19.5:9）',
    '2560x1080（21:9）', '3440x1440（21:9）',
    '3840x1080（32:9）', '5120x1440（32:9）',
    '1080x1920（直 9:16）', '1440x2560（直 9:16）',
    '2560x1600/240（字大一點）'
  )) { [void]$cmbNewDisp.Items.Add($it) }
$cmbNewDisp.SelectedIndex = 0
$cmbNewDisp.Enabled = $false

# 虛擬螢幕本身只有桌布，要指定 App 才有畫面；下拉可以挑已安裝 App，也可以直接打套件名。
$txtNdApp = New-Object System.Windows.Forms.ComboBox
$txtNdApp.Location = New-Object System.Drawing.Point(346, 106)
$txtNdApp.Size = New-Object System.Drawing.Size(200, 26)
$txtNdApp.DropDownStyle = 'DropDown'
$txtNdApp.Enabled = $false

$chkFullscreen = New-Object System.Windows.Forms.CheckBox
$chkFullscreen.Text = '全螢幕顯示'
$chkFullscreen.Location = New-Object System.Drawing.Point(14, 139)
$chkFullscreen.AutoSize = $true

# 全螢幕要落在哪一顆螢幕：scrcpy 沒有「指定螢幕」的參數，
# 但先給一個落在該螢幕內的初始視窗位置，它就會在那一顆上全螢幕。
$cmbMon = New-Object System.Windows.Forms.ComboBox
$cmbMon.Location = New-Object System.Drawing.Point(140, 136)
$cmbMon.Size = New-Object System.Drawing.Size(406, 26)
$cmbMon.DropDownStyle = 'DropDownList'
$cmbMon.Enabled = $false
$scrAll = [System.Windows.Forms.Screen]::AllScreens
for ($i = 0; $i -lt $scrAll.Count; $i++) {
  $b = $scrAll[$i].Bounds
  $tag = '{0}  {1}x{2}' -f ($i + 1), $b.Width, $b.Height
  if ($b.Height -gt $b.Width) { $tag += ' 直' }
  if ($scrAll[$i].Primary) { $tag += ' 主' }
  [void]$cmbMon.Items.Add($tag)
}
if ($cmbMon.Items.Count -gt 0) { $cmbMon.SelectedIndex = 0 }

$gVideo.Controls.AddRange(@($lblSize, $rowSize,
  $lblFps, $rowFps,
  $lblBr, $rowBr, $chkNewDisp, $cmbNewDisp, $txtNdApp, $chkFullscreen, $cmbMon))

# ── 選項 ─────────────────────────────────────────────
$gOpt = New-Object System.Windows.Forms.GroupBox
$gOpt.Text = '選項'
$gOpt.Location = New-Object System.Drawing.Point(12, 256)
$gOpt.Size = New-Object System.Drawing.Size(560, 134)

$chkAwake = New-Object System.Windows.Forms.CheckBox
$chkAwake.Text = '保持裝置常亮（插線不睡）'
$chkAwake.Location = New-Object System.Drawing.Point(14, 24)
$chkAwake.AutoSize = $true
$chkAwake.Checked = $true

$chkOnTop = New-Object System.Windows.Forms.CheckBox
$chkOnTop.Text = '視窗置頂'
$chkOnTop.Location = New-Object System.Drawing.Point(14, 52)
$chkOnTop.AutoSize = $true

$chkScreenOff = New-Object System.Windows.Forms.CheckBox
$chkScreenOff.Text = '關閉手機螢幕（省電）'
$chkScreenOff.Location = New-Object System.Drawing.Point(14, 80)
$chkScreenOff.AutoSize = $true

# 音訊：聲音要不要轉到電腦、手機要不要同時出聲（scrcpy --audio-source / --audio-dup）
$cmbAudio = New-Object System.Windows.Forms.ComboBox
$cmbAudio.Location = New-Object System.Drawing.Point(290, 21)
$cmbAudio.Size = New-Object System.Drawing.Size(256, 26)
$cmbAudio.DropDownStyle = 'DropDownList'
foreach ($it in @('音訊：不擷取', '音訊：電腦出聲（手機靜音）', '音訊：兩邊都出聲', '音訊：麥克風（手機收音）')) { [void]$cmbAudio.Items.Add($it) }
$cmbAudio.SelectedIndex = 1

$chkNoControl = New-Object System.Windows.Forms.CheckBox
$chkNoControl.Text = '只看不控制（唯讀）'
$chkNoControl.Location = New-Object System.Drawing.Point(290, 52)
$chkNoControl.AutoSize = $true

$chkRecordOnly = New-Object System.Windows.Forms.CheckBox
$chkRecordOnly.Text = '不開視窗（純錄影）'
$chkRecordOnly.Location = New-Object System.Drawing.Point(290, 80)
$chkRecordOnly.AutoSize = $true

# 無邊框：scrcpy --window-borderless，鏡像視窗不會有標題列與邊框（完整手勢提示在 ToolTip）。
$chkBorderless = New-Object System.Windows.Forms.CheckBox
$chkBorderless.Text = '無邊框視窗（Alt+拖曳／Alt+F）'
$chkBorderless.Location = New-Object System.Drawing.Point(14, 107)
$chkBorderless.AutoSize = $true

# 模式預設集：一鍵把「解析度／幀率／位元率＋選項」套成常用組合，省得每次重勾。
# 選「自訂」不會動任何設定；手動改下面的勾選時會自動跳回「自訂」。
$lblMode = New-Label '模式' 290 107 42
$cmbMode = New-Object System.Windows.Forms.ComboBox
$cmbMode.Location = New-Object System.Drawing.Point(336, 104)
$cmbMode.Size = New-Object System.Drawing.Size(210, 26)
$cmbMode.DropDownStyle = 'DropDownList'
foreach ($it in @('自訂', '看劇（虛擬螢幕）', '玩遊戲', '錄影（純錄影）', '虛擬攝影機（手機鏡頭）')) { [void]$cmbMode.Items.Add($it) }
$cmbMode.SelectedIndex = 0

$gOpt.Controls.AddRange(@($chkAwake, $chkOnTop, $chkScreenOff, $cmbAudio, $chkNoControl, $chkRecordOnly, $chkBorderless, $lblMode, $cmbMode))

# ── 錄影 ─────────────────────────────────────────────
$gRec = New-Object System.Windows.Forms.GroupBox
$gRec.Text = '錄影'
$gRec.Location = New-Object System.Drawing.Point(12, 396)
$gRec.Size = New-Object System.Drawing.Size(560, 58)

$chkRecord = New-Object System.Windows.Forms.CheckBox
$chkRecord.Text = '錄影到'
$chkRecord.Location = New-Object System.Drawing.Point(14, 23)
$chkRecord.AutoSize = $true

$txtRec = New-Object System.Windows.Forms.TextBox
$txtRec.Location = New-Object System.Drawing.Point(92, 20)
$txtRec.Size = New-Object System.Drawing.Size(376, 26)
$txtRec.Text = (Join-Path ([Environment]::GetFolderPath('MyVideos')) 'scrcpy.mp4')

$btnRecBrowse = New-Object System.Windows.Forms.Button
$btnRecBrowse.Text = '瀏覽…'
$btnRecBrowse.Location = New-Object System.Drawing.Point(476, 19)
$btnRecBrowse.Size = New-Object System.Drawing.Size(70, 27)

$gRec.Controls.AddRange(@($chkRecord, $txtRec, $btnRecBrowse))

# ── 外觀 ─────────────────────────────────────────────
$gLook = New-Object System.Windows.Forms.GroupBox
$gLook.Text = '外觀（背景）'
$gLook.Location = New-Object System.Drawing.Point(12, 460)
$gLook.Size = New-Object System.Drawing.Size(560, 90)

$btnThemeLight = New-Object System.Windows.Forms.Button
$btnThemeLight.Text = '淺色'
$btnThemeLight.Location = New-Object System.Drawing.Point(14, 22)
$btnThemeLight.Size = New-Object System.Drawing.Size(96, 28)

$btnThemeDark = New-Object System.Windows.Forms.Button
$btnThemeDark.Text = '深色'
$btnThemeDark.Location = New-Object System.Drawing.Point(116, 22)
$btnThemeDark.Size = New-Object System.Drawing.Size(96, 28)

$btnThemeColor = New-Object System.Windows.Forms.Button
$btnThemeColor.Text = '選顏色…'
$btnThemeColor.Location = New-Object System.Drawing.Point(218, 22)
$btnThemeColor.Size = New-Object System.Drawing.Size(102, 28)

$btnPickImage = New-Object System.Windows.Forms.Button
$btnPickImage.Text = '選背景圖…'
$btnPickImage.Location = New-Object System.Drawing.Point(14, 54)
$btnPickImage.Size = New-Object System.Drawing.Size(148, 28)

$btnClearImage = New-Object System.Windows.Forms.Button
$btnClearImage.Text = '清除背景圖'
$btnClearImage.Location = New-Object System.Drawing.Point(168, 54)
$btnClearImage.Size = New-Object System.Drawing.Size(152, 28)

$lblLook = New-Object System.Windows.Forms.Label
$lblLook.Text = '目前：淺色'
$lblLook.Location = New-Object System.Drawing.Point(332, 22)
$lblLook.Size = New-Object System.Drawing.Size(214, 60)
$lblLook.TextAlign = 'MiddleLeft'

$gLook.Controls.AddRange(@($btnThemeLight, $btnThemeDark, $btnThemeColor, $btnPickImage, $btnClearImage, $lblLook))

# ── iOS / iPad（AirPlay 接收端）──────────────────────
$AirPlayExe = ''
foreach ($a in @((Join-Path $PSScriptRoot 'AirPlayServer\AirPlayServer.exe'),
                 (Join-Path $env:USERPROFILE 'Tools\AirPlayServer\AirPlayServer.exe'))) {
  if ($a -and (Test-Path -LiteralPath $a)) { $AirPlayExe = $a; break }
}

$gIos = New-Object System.Windows.Forms.GroupBox
$gIos.Text = 'iPhone / iPad（AirPlay）'
$gIos.Location = New-Object System.Drawing.Point(12, 556)
$gIos.Size = New-Object System.Drawing.Size(560, 114)

$btnIosStart = New-Object System.Windows.Forms.Button
$btnIosStart.Text = '▶  啟動接收端'
$btnIosStart.Location = New-Object System.Drawing.Point(14, 22)
$btnIosStart.Size = New-Object System.Drawing.Size(172, 28)

$btnIosStop = New-Object System.Windows.Forms.Button
$btnIosStop.Text = '■  停止接收端'
$btnIosStop.Location = New-Object System.Drawing.Point(194, 22)
$btnIosStop.Size = New-Object System.Drawing.Size(172, 28)

$btnIosCfg = New-Object System.Windows.Forms.Button
$btnIosCfg.Text = '接收端設定…'
$btnIosCfg.Location = New-Object System.Drawing.Point(374, 22)
$btnIosCfg.Size = New-Object System.Drawing.Size(172, 28)

$chkIosMin = New-Object System.Windows.Forms.CheckBox
$chkIosMin.Text = '接收端最小化啟動'
$chkIosMin.Location = New-Object System.Drawing.Point(14, 58)
$chkIosMin.AutoSize = $true
$chkIosMin.Checked = $true

$lblIos = New-Object System.Windows.Forms.Label
$lblIos.Location = New-Object System.Drawing.Point(210, 58)
$lblIos.Size = New-Object System.Drawing.Size(336, 22)
$lblIos.TextAlign = 'MiddleRight'
$lblIos.Text = '● 未啟動'

$lblIosHint = New-Object System.Windows.Forms.Label
$lblIosHint.Location = New-Object System.Drawing.Point(14, 86)
$lblIosHint.Size = New-Object System.Drawing.Size(532, 20)
$lblIosHint.Text = 'iPad／iPhone：控制中心 → 螢幕鏡像輸出 → 選「AirPlay Receiver」（同一個 WiFi）'
$lblIosHint.Font = New-Object System.Drawing.Font('Microsoft JhengHei UI', 8.5)

$gIos.Controls.AddRange(@($btnIosStart, $btnIosStop, $btnIosCfg, $chkIosMin, $lblIos, $lblIosHint))

# ── 擷取／傳輸（截圖、開資料夾、取回檔案、檢查更新、剪貼簿、多裝置）──
$gCap = New-Object System.Windows.Forms.GroupBox
$gCap.Text = '擷取／傳輸'
$gCap.Location = New-Object System.Drawing.Point(12, 846)
$gCap.Size = New-Object System.Drawing.Size(560, 88)

$btnShot = New-Object System.Windows.Forms.Button
$btnShot.Text = '截圖'
$btnShot.Location = New-Object System.Drawing.Point(14, 20)
$btnShot.Size = New-Object System.Drawing.Size(118, 28)

$btnOpenFolder = New-Object System.Windows.Forms.Button
$btnOpenFolder.Text = '開資料夾'
$btnOpenFolder.Location = New-Object System.Drawing.Point(138, 20)
$btnOpenFolder.Size = New-Object System.Drawing.Size(126, 28)

$btnPull = New-Object System.Windows.Forms.Button
$btnPull.Text = '從手機取回…'
$btnPull.Location = New-Object System.Drawing.Point(270, 20)
$btnPull.Size = New-Object System.Drawing.Size(140, 28)

$btnUpdate = New-Object System.Windows.Forms.Button
$btnUpdate.Text = '檢查更新'
$btnUpdate.Location = New-Object System.Drawing.Point(416, 20)
$btnUpdate.Size = New-Object System.Drawing.Size(130, 28)

$chkClipboard = New-Object System.Windows.Forms.CheckBox
$chkClipboard.Text = '剪貼簿同步（電腦↔手機）'
$chkClipboard.Location = New-Object System.Drawing.Point(14, 56)
$chkClipboard.AutoSize = $true
$chkClipboard.Checked = $true

$chkMultiAll = New-Object System.Windows.Forms.CheckBox
$chkMultiAll.Text = '全部裝置各開一個視窗'
$chkMultiAll.Location = New-Object System.Drawing.Point(232, 56)
$chkMultiAll.AutoSize = $true

$lblCapHint = New-Object System.Windows.Forms.Label
$lblCapHint.Text = '拖檔案→手機'
$lblCapHint.Location = New-Object System.Drawing.Point(434, 58)
$lblCapHint.Size = New-Object System.Drawing.Size(112, 18)
$lblCapHint.TextAlign = 'MiddleRight'
$lblCapHint.Font = New-Object System.Drawing.Font('Microsoft JhengHei UI', 8.5)

$gCap.Controls.AddRange(@($btnShot, $btnOpenFolder, $btnPull, $btnUpdate, $chkClipboard, $chkMultiAll, $lblCapHint))

# ── 按鈕 ─────────────────────────────────────────────
$btnStart = New-Object System.Windows.Forms.Button
$btnStart.Text = '▶  啟動鏡像'
$btnStart.Location = New-Object System.Drawing.Point(12, 678)
$btnStart.Size = New-Object System.Drawing.Size(214, 40)
$btnStart.Font = New-Object System.Drawing.Font('Microsoft JhengHei UI', 10.5, [System.Drawing.FontStyle]::Bold)

$btnStop = New-Object System.Windows.Forms.Button
$btnStop.Text = '■  停止'
$btnStop.Location = New-Object System.Drawing.Point(234, 678)
$btnStop.Size = New-Object System.Drawing.Size(134, 40)

$btnWifi = New-Object System.Windows.Forms.Button
$btnWifi.Text = '無線連線'
$btnWifi.Location = New-Object System.Drawing.Point(376, 678)
$btnWifi.Size = New-Object System.Drawing.Size(196, 40)

# ── log ──────────────────────────────────────────────
Add-Type -ReferencedAssemblies 'System.Windows.Forms', 'System.Drawing' -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

namespace Dsh {
  public class MLog : Control {
    private readonly List<string> _lines = new List<string>();
    private int _scroll = 0;
    private int _visualCount = 0;

    public Color Tint { get; set; }
    public Color BorderColor { get; set; }

    public MLog() {
      SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint |
               ControlStyles.OptimizedDoubleBuffer | ControlStyles.SupportsTransparentBackColor |
               ControlStyles.ResizeRedraw, true);
      BackColor = Color.Transparent;
      ForeColor = Color.FromArgb(20, 20, 20);
      Tint = Color.FromArgb(190, 248, 248, 248);
      BorderColor = Color.FromArgb(110, 255, 255, 255);
      Font = new Font("Consolas", 9.5f);
    }

    public void AppendText(string s) {
      if (string.IsNullOrEmpty(s)) return;
      foreach (var l in s.Replace("\r\n", "\n").Split('\n')) _lines.Add(l);
      if (_lines.Count > 800) _lines.RemoveRange(0, _lines.Count - 800);
      _scroll = 0;
      Invalidate();
    }

    public void ClearLog() { _lines.Clear(); _scroll = 0; _visualCount = 0; Invalidate(); }

    private int LineHeight { get { return (int)Math.Ceiling(Font.GetHeight()) + 1; } }
    private int VisibleLines { get { return Math.Max(1, (Height - 14) / LineHeight); } }

    protected override void OnMouseWheel(MouseEventArgs e) {
      int total = Math.Max(_visualCount, _lines.Count);
      int maxScroll = Math.Max(0, total - VisibleLines);
      _scroll += (e.Delta > 0) ? 3 : -3;
      if (_scroll < 0) _scroll = 0;
      if (_scroll > maxScroll) _scroll = maxScroll;
      Invalidate();
    }

    static GraphicsPath RoundRect(Rectangle r, int rad) {
      var p = new GraphicsPath();
      int d = rad * 2;
      p.AddArc(r.X, r.Y, d, d, 180, 90);
      p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
      p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
      p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
      p.CloseFigure();
      return p;
    }

    private List<string> BuildVisualLines(Graphics g) {
      int maxW = Math.Max(120, Width - 22);
      var vis = new List<string>(_lines.Count + 8);
      foreach (var raw in _lines) {
        if (string.IsNullOrEmpty(raw)) { vis.Add(""); continue; }
        int pos = 0;
        while (pos < raw.Length) {
          int lo = 1, hi = raw.Length - pos, fit = 1;
          while (lo <= hi) {
            int mid = (lo + hi) / 2;
            if (g.MeasureString(raw.Substring(pos, mid), Font, 2000).Width <= maxW) {
              fit = mid; lo = mid + 1;
            } else { hi = mid - 1; }
          }
          vis.Add(raw.Substring(pos, fit));
          pos += fit;
        }
      }
      return vis;
    }

    protected override void OnPaint(PaintEventArgs e) {
      var g = e.Graphics;
      var rect = new Rectangle(0, 0, Width - 1, Height - 1);
      g.SmoothingMode = SmoothingMode.AntiAlias;
      using (var path = RoundRect(rect, 9)) {
        using (var b = new SolidBrush(Tint)) g.FillPath(b, path);
        using (var p = new Pen(BorderColor)) g.DrawPath(p, path);
      }
      g.SmoothingMode = SmoothingMode.None;
      var vis = BuildVisualLines(g);
      _visualCount = vis.Count;
      int maxScroll = Math.Max(0, vis.Count - VisibleLines);
      if (_scroll > maxScroll) _scroll = maxScroll;
      int lh = LineHeight;
      int end = vis.Count - _scroll;
      if (end < 0) end = 0;
      int start = Math.Max(0, end - VisibleLines);
      int y = 7;
      using (var brush = new SolidBrush(ForeColor)) {
        for (int i = start; i < end; i++) {
          g.DrawString(vis[i], Font, brush, 9, y);
          y += lh;
        }
      }
    }
  }
}
"@

$txtLog = New-Object Dsh.MLog
$txtLog.Location = New-Object System.Drawing.Point(12, 726)
$txtLog.Size = New-Object System.Drawing.Size(560, 112)
$txtLog.BackColor = [System.Drawing.Color]::Transparent

$form.Controls.AddRange(@($gDevice, $gVideo, $gOpt, $gRec, $gLook, $gIos, $gCap, $btnStart, $btnStop, $btnWifi, $txtLog))
foreach ($c in @($gDevice, $gVideo, $gOpt, $gRec, $gLook, $gIos, $gCap, $txtLog)) { Enable-DoubleBuffer $c }

$script:uiTip = New-Object System.Windows.Forms.ToolTip
$script:uiTip.AutoPopDelay = 9000
$script:uiTip.InitialDelay = 450
$script:uiTip.SetToolTip($chkNewDisp, '使用 scrcpy --new-display 另開虛擬螢幕（可自訂比例與啟動 App）')
$script:uiTip.SetToolTip($txtNdApp, '留空只顯示系統桌面；建議挑選或輸入要啟動的 App 套件名')
$script:uiTip.SetToolTip($chkBorderless, "Alt+拖曳：移動視窗`nAlt+Ctrl+拖曳：調整大小`nAlt+Ctrl+方向鍵：鍵盤微調寬高`nAlt+F：切換鋪滿所在螢幕")
$script:uiTip.SetToolTip($cmbMode, '快速套用常用設定組合；手動改任一選項時會自動切回「自訂」')
$script:uiTip.SetToolTip($btnRecBrowse, '選擇錄影檔案存放位置與檔名')
$script:uiTip.SetToolTip($btnWifi, 'USB 已連線時一鍵切換無線 ADB；無裝置時開啟 Android 11+ 無線配對')
$script:uiTip.SetToolTip($gCap, '支援直接把檔案或資料夾拖放進視窗，自動傳送到手機 /sdcard/Download/')
$script:uiTip.SetToolTip($lblCapHint, '直接把檔案或資料夾拖放進視窗，即可傳送到手機「下載」資料夾')

# 底部兩塊（記錄框＋擷取／傳輸）依實際客戶區高度貼底，換螢幕縮放也不會被切掉
if ($form.ClientSize.Height -gt 400) {
  $gCap.Top = $form.ClientSize.Height - $gCap.Height - 8
  if ($gCap.Top -gt $txtLog.Top + 60) {
    $txtLog.Height = $gCap.Top - $txtLog.Top - 8
  }
}

function Add-Log($msg) {
  $line = ('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $msg)
  $txtLog.AppendText($line + "`r`n")
}

function Get-Devices {
  # 一次 adb devices -l 就拿到序號 + 機型（原本每個裝置再 shell getprop，會多花 60-80ms）
  $prev = $null
  if ($cmbDevice.SelectedIndex -ge 0) { $prev = [string]$cmbDevice.SelectedItem }
  $out = & $AdbExe devices -l 2>$null
  $rows = @()
  foreach ($line in $out) {
    if ($line -match '^(\S+)\s+device\b') {
      $serial = $Matches[1]
      $model = ''
      if ($line -match 'model:(\S+)') { $model = $Matches[1].Replace('_', ' ') }
      $rows += , @($serial, $model)
    }
  }
  $cmbDevice.BeginUpdate()
  try {
    $cmbDevice.Items.Clear()
    if ($rows.Count -eq 0) {
      [void]$cmbDevice.Items.Add('（沒有偵測到裝置）')
    } else {
      foreach ($r in $rows) { [void]$cmbDevice.Items.Add(('{0}  —  {1}' -f $r[0], $r[1])) }
    }
  } finally {
    $cmbDevice.EndUpdate()
  }
  $idx = 0
  if ($prev) {
    for ($i = 0; $i -lt $cmbDevice.Items.Count; $i++) {
      if ([string]$cmbDevice.Items[$i] -eq $prev) { $idx = $i; break }
    }
  }
  $cmbDevice.SelectedIndex = $idx
}

function Get-Serial {
  if ($cmbDevice.SelectedIndex -lt 0) { return $null }
  $t = [string]$cmbDevice.SelectedItem
  if ($t -notmatch '^(\S+)\s+—') { return $null }
  return $Matches[1]
}

function Get-Choice($radios) {
  foreach ($r in $radios) { if ($r.Checked) { return $r.Text } }
  return $null
}

# 把已安裝的第三方 App 套件名列進「App」下拉，讓主人不用背套件名。
function Update-AppList {
  $serial = Get-Serial
  if (-not $serial) { return }
  try {
    $out = & $AdbExe -s $serial shell pm list packages -3 2>$null
    $pkgs = @()
    foreach ($l in $out) {
      if ("$l" -match '^package:(.+)$') { $pkgs += $Matches[1].Trim() }
    }
    if ($pkgs.Count -eq 0) {
      Add-Log 'App 清單：沒有取得任何第三方 App（手機沒解鎖或未連接？）'
      return
    }
    $cur = $txtNdApp.Text
    $script:appListBusy = $true   # 填清單時 ComboBox 會自動選第一項，不能讓它覆蓋主人選的 App
    $txtNdApp.BeginUpdate()
    try {
      $txtNdApp.Items.Clear()
      $rows = @()
      $script:appPick = @{}
      foreach ($p in $pkgs) {
        $lab = $null
        if ($script:appLabels -and $script:appLabels.ContainsKey($p)) { $lab = [string]$script:appLabels[$p] }
        $disp = $p
        if ($lab) { $disp = $lab }
        if ($script:appPick.ContainsKey($disp)) { $disp = ('{0}（{1}）' -f $disp, $p) }
        $script:appPick[$disp] = $p
        $rows += $disp
      }
      foreach ($r in ($rows | Sort-Object)) { [void]$txtNdApp.Items.Add($r) }
    } finally {
      $txtNdApp.EndUpdate()
    }
    if ($cur) { $txtNdApp.Text = $cur }
    $script:appListBusy = $false
    $named = 0
    if ($script:appLabels) { foreach ($p in $pkgs) { if ($script:appLabels.ContainsKey($p)) { $named++ } } }
    if ($named -gt 0) {
      Add-Log ("App 清單：已載入 $($pkgs.Count) 個套件（$named 個有中文名稱），點右邊下拉可以挑")
    } else {
      Add-Log ("App 清單：已載入 $($pkgs.Count) 個套件，點右邊下拉可以挑")
    }
  } catch {
    Add-Log ('App 清單載入失敗：' + $_.Exception.Message)
  }
}

function Set-TitleBarDark([bool]$dark, $target) {
  try {
    if (-not ('WinDarkTitle' -as [type])) {
      Add-Type @"
using System; using System.Runtime.InteropServices;
public class WinDarkTitle {
  [DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(IntPtr h, int attr, ref int val, int size);
}
"@
    }
    $h = $form.Handle
    if ($target) { $h = $target.Handle }
    $v = 0; if ($dark) { $v = 1 }
    [void][WinDarkTitle]::DwmSetWindowAttribute($h, 20, [ref]$v, 4)
    [void][WinDarkTitle]::DwmSetWindowAttribute($h, 19, [ref]$v, 4)
  } catch { }
}

# 目前主題算出來的配色（主視窗與子視窗共用，避免兩邊顏色不一）
function Get-ThemeInfo {
  $imgPath = [string]$settings.Image
  $hasImage = [bool]($imgPath -and (Test-Path $imgPath))
  $back = [System.Drawing.Color]::FromArgb(247, 250, 255)
  try { $back = [System.Drawing.ColorTranslator]::FromHtml([string]$settings.Color) } catch { }
  $luma = 0.299 * $back.R + 0.587 * $back.G + 0.114 * $back.B
  $dark = $luma -lt 128
  $fg = [System.Drawing.Color]::FromArgb(24, 28, 36)
  $panel = [System.Drawing.Color]::FromArgb(168, 255, 255, 255)
  $inputBg = [System.Drawing.Color]::White
  $btnBg = [System.Drawing.Color]::White
  $btnBorder = [System.Drawing.Color]::FromArgb(203, 213, 225)
  $btnHover = [System.Drawing.Color]::FromArgb(238, 245, 255)
  $btnDown = [System.Drawing.Color]::FromArgb(219, 234, 254)
  $logBorder = [System.Drawing.Color]::FromArgb(100, 120, 140, 170)
  if ($dark) {
    $fg = [System.Drawing.Color]::FromArgb(240, 244, 248)
    $panel = [System.Drawing.Color]::FromArgb(132, 12, 16, 24)
    $inputBg = [System.Drawing.Color]::FromArgb(38, 44, 56)
    $btnBg = [System.Drawing.Color]::FromArgb(46, 53, 68)
    $btnBorder = [System.Drawing.Color]::FromArgb(88, 99, 122)
    $btnHover = [System.Drawing.Color]::FromArgb(62, 71, 90)
    $btnDown = [System.Drawing.Color]::FromArgb(36, 42, 54)
    $logBorder = [System.Drawing.Color]::FromArgb(105, 255, 255, 255)
  }
  if (-not $hasImage) { $panel = [System.Drawing.Color]::FromArgb(255, $back.R, $back.G, $back.B) }
  $a = $panel.A / 255.0
  $solid = [System.Drawing.Color]::FromArgb(255,
    [int][Math]::Round($panel.R * $a + $back.R * (1 - $a)),
    [int][Math]::Round($panel.G * $a + $back.G * (1 - $a)),
    [int][Math]::Round($panel.B * $a + $back.B * (1 - $a)))
  $tip = [System.Drawing.Color]::FromArgb(86, 96, 112)
  if ($dark) { $tip = [System.Drawing.Color]::FromArgb(196, 204, 218) }
  return [pscustomobject]@{
    Back = $back; Fore = $fg; Panel = $panel; PanelSolid = $solid
    InputBg = $inputBg; BtnBg = $btnBg; BtnBorder = $btnBorder
    BtnHover = $btnHover; BtnDown = $btnDown; LogBorder = $logBorder
    Tip = $tip; Dark = $dark; HasImage = $hasImage
  }
}

function New-BgImage([string]$path, [System.Drawing.Color]$back) {
  $src = [System.Drawing.Image]::FromFile($path)
  try {
    if ($src.FrameDimensionsList.Count -gt 0) {
      $dim = New-Object System.Drawing.Imaging.FrameDimension($src.FrameDimensionsList[0])
      $n = $src.GetFrameCount($dim)
      if ($n -gt 1) {
        $best = 0; $bestScore = -1.0
        $thumb = New-Object System.Drawing.Bitmap(48, 48)
        $gt = [System.Drawing.Graphics]::FromImage($thumb)
        for ($i = 0; $i -lt $n; $i++) {
          $src.SelectActiveFrame($dim, $i) | Out-Null
          $gt.Clear([System.Drawing.Color]::Transparent)
          $gt.DrawImage($src, 0, 0, 48, 48)
          $score = 0.0
          for ($y = 0; $y -lt 48; $y += 3) {
            for ($x = 0; $x -lt 48; $x += 3) {
              $p = $thumb.GetPixel($x, $y)
              if ($p.A -gt 40) { $score += (255 - (($p.R + $p.G + $p.B) / 3)) / 255.0 }
            }
          }
          if ($score -gt $bestScore) { $bestScore = $score; $best = $i }
        }
        $gt.Dispose(); $thumb.Dispose()
        $src.SelectActiveFrame($dim, $best) | Out-Null
      }
    }
    $cw = [Math]::Max(200, $form.ClientSize.Width)
    $ch = [Math]::Max(200, $form.ClientSize.Height)
    $canvas = New-Object System.Drawing.Bitmap($cw, $ch)
    $g = [System.Drawing.Graphics]::FromImage($canvas)
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.Clear($back)
    $scale = [Math]::Min($cw / $src.Width, $ch / $src.Height)
    $dw = [int]($src.Width * $scale); $dh = [int]($src.Height * $scale)
    # 水平居中、垂直貼齊底部（主人的要求：底邊對齊視窗下緣，留出的邊色在上方）
    $dx = [int](($cw - $dw) / 2); $dy = $ch - $dh
    $g.DrawImage($src, $dx, $dy, $dw, $dh)
    $g.Dispose()
    return $canvas
  } finally {
    $src.Dispose()
  }
}

# 預先合成面板底圖：把背景圖對應區塊先跟面板色（含透明度）混好，變成一張「不透明」的小圖。
# 這樣面板與底下控制項重繪時只要貼這張小圖，不必每次回頭請主視窗畫背景圖再即時混色。
function Get-AreaColor([int]$x, [int]$y, [int]$w, [int]$h) {
  # 取底圖對應區域的平均色，用來讓 TextBox / ComboBox 看起來像透明的
  if (-not $script:bgBmp) { return [System.Drawing.Color]::Black }
  $r = 0; $g = 0; $b = 0; $n = 0
  for ($yy = $y; $yy -lt ($y + $h); $yy += 5) {
    if ($yy -lt 0 -or $yy -ge $script:bgBmp.Height) { continue }
    for ($xx = $x; $xx -lt ($x + $w); $xx += 5) {
      if ($xx -lt 0 -or $xx -ge $script:bgBmp.Width) { continue }
      $c = $script:bgBmp.GetPixel($xx, $yy)
      $r += $c.R; $g += $c.G; $b += $c.B; $n++
    }
  }
  if ($n -eq 0) { return [System.Drawing.Color]::Black }
  return [System.Drawing.Color]::FromArgb([int]($r / $n), [int]($g / $n), [int]($b / $n))
}

function New-FrostCrop([System.Drawing.Bitmap]$src, [System.Drawing.Rectangle]$rect, [System.Drawing.Color]$tint) {
  $w = [Math]::Max(1, [int]$rect.Width)
  $h = [Math]::Max(1, [int]$rect.Height)
  $bmp = New-Object System.Drawing.Bitmap($w, $h)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
  $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
  $g.DrawImage($src, (New-Object System.Drawing.Rectangle(0, 0, $w, $h)), $rect, [System.Drawing.GraphicsUnit]::Pixel)
  $br = New-Object System.Drawing.SolidBrush($tint)
  $g.FillRectangle($br, 0, 0, $w, $h)
  $br.Dispose()
  $g.Dispose()
  return $bmp
}

function Clear-FrostCache {
  if ($script:frost) {
    foreach ($k in @($script:frost.Keys)) {
      try { $script:frost[$k].Dispose() } catch { }
    }
  }
  $script:frost = @{}
}

function Style-FlatButton($btn, $bg, $fg, $border, $hover, $down) {
  $btn.BackgroundImage = $null
  $btn.FlatStyle = 'Flat'
  $btn.UseVisualStyleBackColor = $false
  $btn.BackColor = $bg
  $btn.ForeColor = $fg
  $btn.FlatAppearance.BorderSize = 1
  $btn.FlatAppearance.BorderColor = $border
  $btn.FlatAppearance.MouseOverBackColor = $hover
  $btn.FlatAppearance.MouseDownBackColor = $down
  $btn.Cursor = [System.Windows.Forms.Cursors]::Hand
}

function Style-GlassButton($btn, $t, $btnTint, $btnEdge, $btnHover, $btnDown) {
  if (-not $script:bgBmp) { return }
  $kp = $form.PointToClient($btn.PointToScreen((New-Object System.Drawing.Point(0, 0))))
  $bk = $script:bgKey + '|btn|' + $kp.X + ',' + $kp.Y + ',' + $btn.Width + ',' + $btn.Height + '|' + $btnTint.ToArgb()
  if (-not $script:frost.ContainsKey($bk)) {
    $br = New-Object System.Drawing.Rectangle($kp.X, $kp.Y, $btn.Width, $btn.Height)
    $script:frost[$bk] = New-FrostCrop $script:bgBmp $br $btnTint
  }
  $btn.BackgroundImage = $script:frost[$bk]
  $btn.BackgroundImageLayout = 'Stretch'
  $btn.FlatStyle = 'Flat'
  $btn.UseVisualStyleBackColor = $false
  $btn.FlatAppearance.BorderSize = 1
  $btn.FlatAppearance.BorderColor = $btnEdge
  $btn.FlatAppearance.MouseOverBackColor = $btnHover
  $btn.FlatAppearance.MouseDownBackColor = $btnDown
  $btn.BackColor = $t.PanelSolid
  $btn.ForeColor = $t.Fore
  $btn.Cursor = [System.Windows.Forms.Cursors]::Hand
}

function Apply-DialogTheme($dlg, $t, $hintLabels = @(), $primaryBtn = $null) {
  $dlg.Font = $form.Font
  $dlg.BackColor = $t.Back
  $dlg.ForeColor = $t.Fore
  $applyChild = {
    param($parent)
    foreach ($ctl in $parent.Controls) {
      if ($ctl -is [System.Windows.Forms.GroupBox]) {
        $ctl.BackColor = $t.PanelSolid
        $ctl.ForeColor = $t.Fore
        & $applyChild $ctl
      } elseif ($ctl -is [System.Windows.Forms.TextBox] -or $ctl -is [System.Windows.Forms.ComboBox]) {
        $ctl.BackColor = $t.InputBg
        $ctl.ForeColor = $t.Fore
        if ($ctl -is [System.Windows.Forms.ComboBox]) { $ctl.FlatStyle = 'Flat' }
      } elseif ($ctl -is [System.Windows.Forms.Button]) {
        if ($primaryBtn -and $ctl -eq $primaryBtn) {
          Style-FlatButton $ctl ([System.Drawing.Color]::FromArgb(47, 111, 237)) ([System.Drawing.Color]::White) `
            ([System.Drawing.Color]::FromArgb(125, 182, 255)) ([System.Drawing.Color]::FromArgb(66, 130, 250)) ([System.Drawing.Color]::FromArgb(35, 92, 208))
        } else {
          Style-FlatButton $ctl $t.BtnBg $t.Fore $t.BtnBorder $t.BtnHover $t.BtnDown
        }
      } elseif ($ctl -is [System.Windows.Forms.Label] -or $ctl -is [System.Windows.Forms.CheckBox] -or $ctl -is [System.Windows.Forms.RadioButton]) {
        $ctl.BackColor = [System.Drawing.Color]::Transparent
        if ($hintLabels -contains $ctl) { $ctl.ForeColor = $t.Tip } else { $ctl.ForeColor = $t.Fore }
      }
    }
  }
  & $applyChild $dlg
  [void]$dlg.Handle
  Set-TitleBarDark $t.Dark $dlg
}

function Apply-Look {
  $containers = @($gDevice, $gVideo, $gOpt, $gRec, $gLook, $gIos, $gCap)
  $t = Get-ThemeInfo
  $imgPath = [string]$settings.Image
  # 主啟動按鈕維持高對比鯨魚藍主色，深淺主題都醒目
  Style-FlatButton $btnStart ([System.Drawing.Color]::FromArgb(47, 111, 237)) ([System.Drawing.Color]::White) `
    ([System.Drawing.Color]::FromArgb(125, 182, 255)) ([System.Drawing.Color]::FromArgb(66, 130, 250)) ([System.Drawing.Color]::FromArgb(35, 92, 208))

  if ($t.HasImage) {
    try {
      # 背景圖快取：只有路徑／尺寸／底色變了才重新縮圖（並釋放舊 Bitmap 免洩漏）
      $key = '{0}|{1}x{2}|{3}' -f $imgPath, [Math]::Max(200, $form.ClientSize.Width), [Math]::Max(200, $form.ClientSize.Height), $t.Back.ToArgb()
      if ($script:bgKey -ne $key -or -not $script:bgBmp) {
        $oldBg = $script:bgBmp
        $script:bgBmp = New-BgImage $imgPath $t.Back
        $script:bgKey = $key
        Clear-FrostCache
        if ($oldBg -and $oldBg -ne $script:bgBmp) { try { $oldBg.Dispose() } catch { } }
      }
      $form.BackgroundImage = $script:bgBmp
      $form.BackgroundImageLayout = 'None'
    } catch {
      $form.BackgroundImage = $null
    }
    $form.BackColor = $t.Back
    $form.ForeColor = $t.Fore
    foreach ($c in $containers) {
      $c.BackColor = $t.PanelSolid
      $c.ForeColor = $t.Fore
      if ($script:bgBmp) {
        # GroupBox 的背景圖是從「控制項左上角」開始畫，所以直接換算成主視窗座標裁對應的那一塊。
        $fp = $form.PointToClient($c.PointToScreen((New-Object System.Drawing.Point(0, 0))))
        $rx = $fp.X
        $ry = $fp.Y
        $rk = $script:bgKey + '|' + $c.Name + '|' + $rx + ',' + $ry + ',' + $c.Width + ',' + $c.Height + '|' + $t.Panel.ToArgb()
        if (-not $script:frost.ContainsKey($rk)) {
          $r = New-Object System.Drawing.Rectangle($rx, $ry, $c.Width, $c.Height)
          $script:frost[$rk] = New-FrostCrop $script:bgBmp $r $t.Panel
        }
        $c.BackgroundImage = $script:frost[$rk]
        $c.BackgroundImageLayout = 'None'
      }
    }
    # 文字類控制項：底色改成透明，文字色依主題統一設定
    # 輸入框：WinForms 不支援真透明，取底圖平均色當底色，看起來就像透過去
    # 按鈕：用預先合成的護膜小圖當 BackgroundImage，半透明且不會卡
    $btnTint = [System.Drawing.Color]::FromArgb(184, 14, 18, 26)
    $btnEdge = [System.Drawing.Color]::FromArgb(145, 255, 255, 255)
    $btnHover = [System.Drawing.Color]::FromArgb(45, 255, 255, 255)
    $btnDown = [System.Drawing.Color]::FromArgb(80, 255, 255, 255)
    if (-not $t.Dark) {
      $btnTint = [System.Drawing.Color]::FromArgb(160, 252, 252, 252)
      $btnEdge = [System.Drawing.Color]::FromArgb(100, 30, 41, 59)
      $btnHover = [System.Drawing.Color]::FromArgb(48, 59, 130, 246)
      $btnDown = [System.Drawing.Color]::FromArgb(80, 59, 130, 246)
    }
    foreach ($c in $containers) {
      foreach ($k in $c.Controls) {
        if ($k -is [System.Windows.Forms.Panel]) {
          $k.BackColor = [System.Drawing.Color]::Transparent
          $k.ForeColor = $t.Fore
          foreach ($sub in $k.Controls) {
            try { $sub.BackColor = [System.Drawing.Color]::Transparent } catch { }
            $sub.ForeColor = $t.Fore
          }
        } elseif ($k -is [System.Windows.Forms.Label] -or $k -is [System.Windows.Forms.CheckBox] -or $k -is [System.Windows.Forms.RadioButton]) {
          try { $k.BackColor = [System.Drawing.Color]::Transparent } catch { }
          $k.ForeColor = $t.Fore
        } elseif ($k -is [System.Windows.Forms.TextBox] -or $k -is [System.Windows.Forms.ComboBox]) {
          $kp = $form.PointToClient($k.PointToScreen((New-Object System.Drawing.Point(0, 0))))
          try {
            $ac = Get-AreaColor $kp.X $kp.Y $k.Width $k.Height
            $mix = [System.Drawing.Color]::FromArgb(
              [int](($ac.R + $t.Back.R) / 2), [int](($ac.G + $t.Back.G) / 2), [int](($ac.B + $t.Back.B) / 2))
            $k.BackColor = $mix
            # 依底色的亮度挑字色，不然深色主題的白字壓在亮區上會看不見（例如比例下拉）
            $lum = 0.299 * $mix.R + 0.587 * $mix.G + 0.114 * $mix.B
            if ($lum -gt 140) { $k.ForeColor = [System.Drawing.Color]::FromArgb(30, 32, 40) } else { $k.ForeColor = [System.Drawing.Color]::FromArgb(245, 246, 250) }
            if ($k -is [System.Windows.Forms.ComboBox]) { $k.FlatStyle = 'Flat' }
          } catch { }
        } elseif ($k -is [System.Windows.Forms.Button]) {
          Style-GlassButton $k $t $btnTint $btnEdge $btnHover $btnDown
        }
      }
    }
    foreach ($ab in @($btnStop, $btnWifi)) {
      Style-GlassButton $ab $t $btnTint $btnEdge $btnHover $btnDown
    }
    $logTint = [System.Drawing.Color]::FromArgb(205, 250, 250, 250)
    $txtLog.ForeColor = [System.Drawing.Color]::FromArgb(20, 20, 20)
    if ($t.Dark) {
      $logTint = [System.Drawing.Color]::FromArgb(140, 14, 16, 22)
      $txtLog.ForeColor = [System.Drawing.Color]::FromArgb(232, 236, 242)
    }
    $txtLog.BorderColor = $t.LogBorder
    try { $form.ActiveControl = $null } catch { }  # 取消焦點，避免 ComboBox 出現藍色選取條
    # 記錄框：底色同樣預先合成成一張不透明小圖，外觀與原本的半透明一致，但不用每次重畫背景圖
    $txtLog.BackColor = $t.PanelSolid
    $txtLog.Tint = [System.Drawing.Color]::FromArgb(0, 0, 0, 0)
    if ($script:bgBmp) {
      $lp = $form.PointToClient($txtLog.PointToScreen((New-Object System.Drawing.Point(0, 0))))
      $lk = $script:bgKey + '|log|' + $lp.X + ',' + $lp.Y + ',' + $txtLog.Width + ',' + $txtLog.Height + '|' + $logTint.ToArgb()
      if (-not $script:frost.ContainsKey($lk)) {
        $r = New-Object System.Drawing.Rectangle($lp.X, $lp.Y, $txtLog.Width, $txtLog.Height)
        $script:frost[$lk] = New-FrostCrop $script:bgBmp $r $logTint
      }
      $txtLog.BackgroundImage = $script:frost[$lk]
      $txtLog.BackgroundImageLayout = 'None'
    }
    $lblLook.ForeColor = $t.Fore
    $lblIosHint.ForeColor = $t.Tip
    $lblCapHint.ForeColor = $t.Tip
    Update-IosState $t
    Set-TitleBarDark $t.Dark
    $lblLook.Text = ('目前：背景圖' + [Environment]::NewLine + [IO.Path]::GetFileName($imgPath))
    return
  }

  $form.BackgroundImage = $null
  $form.BackColor = $t.Back
  $form.ForeColor = $t.Fore
  $txtLog.BackgroundImage = $null
  foreach ($c in $containers) {
    $c.BackColor = $t.Panel
    $c.BackgroundImage = $null
    $c.ForeColor = $t.Fore
  }
  # 切回純色主題時，清掉殘留合成圖並套用一致的 Flat 樣式
  foreach ($c in $containers) {
    foreach ($k in $c.Controls) {
      if ($k -is [System.Windows.Forms.Panel]) {
        $k.BackColor = [System.Drawing.Color]::Transparent
        $k.ForeColor = $t.Fore
        foreach ($sub in $k.Controls) {
          try { $sub.BackColor = [System.Drawing.Color]::Transparent } catch { }
          $sub.ForeColor = $t.Fore
        }
      } elseif ($k -is [System.Windows.Forms.Label] -or $k -is [System.Windows.Forms.CheckBox] -or $k -is [System.Windows.Forms.RadioButton]) {
        try { $k.BackColor = [System.Drawing.Color]::Transparent } catch { }
        $k.ForeColor = $t.Fore
      } elseif ($k -is [System.Windows.Forms.Button]) {
        try { Style-FlatButton $k $t.BtnBg $t.Fore $t.BtnBorder $t.BtnHover $t.BtnDown } catch { }
      } elseif ($k -is [System.Windows.Forms.TextBox] -or $k -is [System.Windows.Forms.ComboBox]) {
        try {
          $k.BackgroundImage = $null
          $k.BackColor = $t.InputBg
          $k.ForeColor = $t.Fore
          if ($k -is [System.Windows.Forms.ComboBox]) { $k.FlatStyle = 'Flat' }
        } catch { }
      }
    }
  }
  foreach ($ab in @($btnStop, $btnWifi)) {
    Style-FlatButton $ab $t.BtnBg $t.Fore $t.BtnBorder $t.BtnHover $t.BtnDown
  }
  if ($t.Dark) {
    $txtLog.Tint = [System.Drawing.Color]::FromArgb(195, 28, 33, 42)
    $txtLog.ForeColor = [System.Drawing.Color]::FromArgb(228, 232, 240)
  } else {
    $txtLog.Tint = [System.Drawing.Color]::FromArgb(225, 255, 255, 255)
    $txtLog.ForeColor = [System.Drawing.Color]::FromArgb(24, 28, 36)
  }
  $txtLog.BorderColor = $t.LogBorder
  $label = '自訂顏色'
  if ([string]$settings.Theme -eq 'light') { $label = '淺色' }
  if ([string]$settings.Theme -eq 'dark') { $label = '深色' }
  $lblLook.ForeColor = $t.Fore
  $lblIosHint.ForeColor = $t.Tip
  $lblCapHint.ForeColor = $t.Tip
  Update-IosState $t
  Set-TitleBarDark $t.Dark
  $lblLook.Text = ('目前：' + $label + [Environment]::NewLine + [string]$settings.Color)
}

$btnThemeLight.Add_Click({
  $settings.Color = '#FFF7FAFF'
  # 有背景圖就保留，只換底色；不要順手把封面清掉
  if ([string]$settings.Image) { $settings.Theme = 'image' } else { $settings.Theme = 'light' }
  Save-Settings; Apply-Look; Add-Log '外觀：淺色'
})

$btnThemeDark.Add_Click({
  $settings.Color = '#FF1E2430'
  if ([string]$settings.Image) { $settings.Theme = 'image' } else { $settings.Theme = 'dark' }
  Save-Settings; Apply-Look; Add-Log '外觀：深色'
})

$btnThemeColor.Add_Click({
  $dlg = New-Object System.Windows.Forms.ColorDialog
  try { $dlg.Color = [System.Drawing.ColorTranslator]::FromHtml([string]$settings.Color) } catch { }
  if ($dlg.ShowDialog() -eq 'OK') {
    $settings.Color = ('#FF{0:X2}{1:X2}{2:X2}' -f $dlg.Color.R, $dlg.Color.G, $dlg.Color.B)
    if ([string]$settings.Image) { $settings.Theme = 'image' } else { $settings.Theme = 'custom' }
    Save-Settings; Apply-Look; Add-Log ('外觀：' + $settings.Color)
  }
})

$btnPickImage.Add_Click({
  $dlg = New-Object System.Windows.Forms.OpenFileDialog
  $dlg.Title = '選一張背景圖'
  $dlg.Filter = '圖片|*.png;*.jpg;*.jpeg;*.bmp;*.gif|所有檔案|*.*'
  if ($dlg.ShowDialog() -eq 'OK') {
    $settings.Theme = 'image'
    $settings.Image = $dlg.FileName
    Save-Settings; Apply-Look; Add-Log ('背景圖：' + $dlg.FileName)
  }
})

$btnClearImage.Add_Click({
  $settings.Image = ''
  $settings.Theme = 'light'; $settings.Color = '#FFF7FAFF'
  Save-Settings; Apply-Look; Add-Log '已清除背景圖'
})

$btnRefresh.Add_Click({ Get-Devices; Add-Log '裝置清單已更新' })

# ── 背景工作（runspace + 200ms timer 灌回記錄框，UI 不會凍住）──
$script:jobPs = $null
$script:jobBuf = $null
$script:jobTimer = New-Object System.Windows.Forms.Timer
$script:jobTimer.Interval = 200

$script:jobTimer.Add_Tick({
  # 注意：空的 ArrayList 在 PowerShell 裡是 $false，用 -not 會誤判成 null
  if ($null -eq $script:jobBuf) { $script:jobTimer.Stop(); return }
  while ($script:jobBuf.Count -gt 0) {
    $line = [string]$script:jobBuf[0]
    $script:jobBuf.RemoveAt(0)
    if ($line) { Add-Log $line }
  }
  $running = $false
  if ($script:jobPs) { $running = ([string]$script:jobPs.InvocationStateInfo.State -eq 'Running') }
  if (-not $running) {
    $script:jobTimer.Stop()
    if ($script:jobPs) { try { $script:jobPs.Dispose() } catch { } }
    $script:jobPs = $null
    $script:jobBuf = $null
    $btnShot.Enabled = $true
    $btnPull.Enabled = $true
    $btnUpdate.Enabled = $true
  }
})

function Start-BgJob([string]$title, [scriptblock]$body, [hashtable]$hparams) {
  if ($script:jobPs -and ([string]$script:jobPs.InvocationStateInfo.State -eq 'Running')) {
    Add-Log '還有背景工作在跑，等它結束再試'
    return $false
  }
  $buf = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
  $script:jobBuf = $buf
  Add-Log $title
  $ps = [powershell]::Create()
  [void]$ps.AddScript($body)
  [void]$ps.AddParameter('buf', $buf)
  if ($hparams) { foreach ($k in $hparams.Keys) { [void]$ps.AddParameter($k, $hparams[$k]) } }
  $script:jobPs = $ps
  [void]$ps.BeginInvoke()
  $script:jobTimer.Start()
  return $true
}

# 所有可用裝置序號（多裝置用）
function Get-DeviceSerials {
  $out = @(& $AdbExe devices 2>$null)
  $list = @()
  foreach ($l in $out) {
    $t = ([string]$l).Trim()
    if ($t -match '^(\S+)\s+device') { $list += $Matches[1] }
  }
  return $list
}

# 截圖／取回的存放資料夾（預設「圖片\scrcpy」）
function Get-CaptureDir {
  $d = [string]$settings.ShotDir
  if (-not $d) { $d = Join-Path ([Environment]::GetFolderPath('MyPictures')) 'scrcpy' }
  if (-not (Test-Path $d)) { [void](New-Item -ItemType Directory -Force -Path $d) }
  return $d
}

# 錄影檔名：預設自動帶時間戳（可在「錄影到」填自己的路徑蓋掉）
function New-RecordPath([string]$serial, [bool]$multi) {
  $p = $txtRec.Text.Trim()
  if (-not [string]$settings.RecStamp -or [string]$settings.RecStamp -eq '1') {
    $dir = ''
    if ($p) { $dir = Split-Path $p -Parent }
    if (-not $dir) { $dir = [Environment]::GetFolderPath('MyVideos') }
    $ext = '.mp4'
    if ($p) { $e = [IO.Path]::GetExtension($p); if ($e) { $ext = $e } }
    $tag = ''
    if ($multi) { $tag = '-' + ($serial -replace '[^A-Za-z0-9]', '') }
    return (Join-Path $dir ('scrcpy-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + $tag + $ext))
  }
  if (-not $p) { $p = Join-Path ([Environment]::GetFolderPath('MyVideos')) 'scrcpy.mp4' }
  if ($multi) {
    $dir2 = Split-Path $p -Parent
    $base = [IO.Path]::GetFileNameWithoutExtension($p)
    $ext2 = [IO.Path]::GetExtension($p)
    $p = Join-Path $dir2 ($base + '-' + ($serial -replace '[^A-Za-z0-9]', '') + $ext2)
  }
  return $p
}

# OBS 虛擬攝影機（裝了才自動開；沒裝就給說明）
$script:obsScene = 'シーン'

function Start-ObsVirtualCam {
  $cands = @(
    (Join-Path $env:ProgramFiles 'obs-studio\bin\64bit\obs64.exe'),
    (Join-Path ${env:ProgramFiles(x86)} 'obs-studio\bin\64bit\obs64.exe')
  )
  $obs = $cands | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
  if (-not $obs) {
    Add-Log '虛擬攝影機要先裝 OBS：https://obsproject.com/download'
    Add-Log '現在只開「手機鏡頭鏡像視窗」；裝好 OBS 後這個模式會自動開 OBS 虛擬攝影機'
    return
  }

  # OBS 已經在跑就直接叫它的 websocket 開虛擬攝影機；沒開才用 --startvirtualcam 拉起來
  $portrait = ($script:camDeg -eq 90 -or $script:camDeg -eq 270)
  if (Get-Process obs64 -ErrorAction SilentlyContinue) {
    if (Start-ObsVcamViaWs -Portrait $portrait) { Add-Log 'OBS 已在執行 → 已透過 websocket 開始虛擬攝影機'; return }
    Add-Log 'OBS 已在執行，但 websocket 沒開（工具 → WebSocket 伺服器設定 → 啟用）→ 請手動按「仮想カメラ開始」'
    return
  }

  try {
    Start-Process -FilePath $obs -ArgumentList '--startvirtualcam','--minimize-to-tray','--disable-shutdown-check' -WorkingDirectory (Split-Path $obs -Parent)
    Add-Log '已在背景啟動 OBS（最小化到系統匣，不會跳視窗）並開啟虛擬攝影機'
    Start-Sleep -Milliseconds 1200
    [void](Start-ObsVcamViaWs -Portrait $portrait)
  } catch { Add-Log ('OBS 啟動失敗：' + $_.Exception.Message) }
}

# 透過 obs-websocket（OBS 28+ 內建）請 OBS 開始虛擬攝影機；成功回 $true。
function Start-ObsVcamViaWs([bool]$Portrait = $false) {
  $cfgPath = Join-Path $env:APPDATA 'obs-studio\plugin_config\obs-websocket\config.json'
  if (-not (Test-Path $cfgPath)) { return $false }
  $ws = $null
  try {
    $cfg = Get-Content $cfgPath -Raw | ConvertFrom-Json
    if (-not $cfg.server_enabled) { return $false }
    $port = 4455
    if ($cfg.server_port) { $port = [int]$cfg.server_port }
    $pw = [string]$cfg.server_password

    $ws = New-Object System.Net.WebSockets.ClientWebSocket
    $ct = [System.Threading.CancellationToken]::None
    $ws.ConnectAsync((New-Object Uri ("ws://127.0.0.1:$port")), $ct).Wait(4000) | Out-Null
    if ($ws.State -ne 'Open') { return $false }

    $send = {
      param($obj)
      $b = [Text.Encoding]::UTF8.GetBytes(($obj | ConvertTo-Json -Depth 8 -Compress))
      $ws.SendAsync([ArraySegment[byte]]::new($b), [System.Net.WebSockets.WebSocketMessageType]::Text, $true, $ct).Wait() | Out-Null
    }
    $recv = {
      $buf = New-Object byte[] 65536
      $sb = New-Object System.Text.StringBuilder
      do {
        $r = $ws.ReceiveAsync([ArraySegment[byte]]::new($buf), $ct).Result
        [void]$sb.Append([Text.Encoding]::UTF8.GetString($buf, 0, $r.Count))
      } while (-not $r.EndOfMessage)
      return $sb.ToString()
    }

    $hello = (& $recv) | ConvertFrom-Json
    $auth = $hello.d.authentication
    if ($auth) {
      $sha = [System.Security.Cryptography.SHA256]::Create()
      $b64 = [Convert]::ToBase64String($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($pw + $auth.salt)))
      $chal = [Convert]::ToBase64String($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($b64 + $auth.challenge)))
      & $send @{ op = 1; d = @{ rpcVersion = 1; authentication = $chal } }
    } else {
      & $send @{ op = 1; d = @{ rpcVersion = 1 } }
    }
    [void](& $recv)

    $rid = [guid]::NewGuid().ToString()
    $request = {
      param($type, $data)
      $reqId = [guid]::NewGuid().ToString()
      & $send @{ op = 6; d = @{ requestType = $type; requestId = $reqId; requestData = $data } }
      $sw = [Diagnostics.Stopwatch]::StartNew()
      while ($sw.Elapsed.TotalSeconds -lt 5) {
        $resp = (& $recv) | ConvertFrom-Json
        if ($resp.op -eq 7 -and $resp.d.requestId -eq $reqId) { return $resp.d }
      }
      return $null
    }

    # 畫布跟著手機姿勢走：直立 1080x1920、橫放 1920x1080；換畫布前一定要先停虛擬攝影機（OBS 會回 500）
    $wantW = 1080; $wantH = 1920
    if (-not $Portrait) { $wantW = 1920; $wantH = 1080 }
    $vs = & $request 'GetVideoSettings' @{}
    $curW = 0; $curH = 0
    if ($vs -and $vs.responseData) { $curW = [int]$vs.responseData.baseWidth; $curH = [int]$vs.responseData.baseHeight }
    if ($curW -ne $wantW -or $curH -ne $wantH) {
      $st0 = & $request 'GetVirtualCamStatus' @{}
      if ($st0 -and $st0.responseData.outputActive) {
        [void](& $request 'StopVirtualCam' @{})
        Start-Sleep -Milliseconds 350
      }
      [void](& $request 'SetVideoSettings' @{ baseWidth = $wantW; baseHeight = $wantH; outputWidth = $wantW; outputHeight = $wantH })
      Start-Sleep -Milliseconds 300
      $id = & $request 'GetSceneItemId' @{ sceneName = $script:obsScene; sourceName = 'phone-cam' }
      if ($id -and $id.responseData) {
        [void](& $request 'SetSceneItemTransform' @{
          sceneName = $script:obsScene
          sceneItemId = [int]$id.responseData.sceneItemId
          sceneItemTransform = @{ boundsType = 'OBS_BOUNDS_SCALE_INNER'; boundsWidth = $wantW; boundsHeight = $wantH; boundsAlignment = 0; positionX = 0; positionY = 0 }
        })
      }
    }
    $st = & $request 'GetVirtualCamStatus' @{}
    if ($st -and $st.responseData.outputActive) { return $true }
    $r = & $request 'StartVirtualCam' @{}
    if ($r -and $r.requestStatus.result) { return $true }
    return $false
  } catch { return $false }
  finally {
    if ($ws -and $ws.State -eq 'Open') {
      try { $ws.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, 'bye', [System.Threading.CancellationToken]::None).Wait(2000) | Out-Null } catch { }
    }
  }
}

# ── 鏡頭模式自動轉向 ─────────────────────────────────────────────
# 讀手機螢幕旋轉（dumpsys display 的 "rotation N"）當姿勢依據。
# 對照實測：rot=1（橫放）配 0° 是正的 → 0° 是基準，其餘依序加 90°。
# rot=0 直立要 270°（不是 90°，90° 會上下顛倒，主人回報過）。
function Get-RotDeg([int]$rot) {
  switch ($rot) {
    0 { return 270 }
    1 { return 0 }
    2 { return 90 }
    3 { return 180 }
  }
  return 270
}

function Get-DevRot([string]$serial) {
  # 注意：dumpsys display 第一段是 DisplayDeviceInfo（安裝方向，永遠 0），
  # 要看 mOverrideDisplayInfo 裡的 rotation 才是「目前」轉向。
  try {
    $o = & $AdbExe -s $serial shell "dumpsys display | grep -m1 mOverrideDisplayInfo" 2>$null
    $s = [string]($o -join ' ')
    if ($s -match 'rotation\s+(\d)') { return [int]$Matches[1] }
  } catch { }
  return 0
}

$script:camState = @{ Stop = $true; Rot = -1; Serial = '' }
$script:camPs = $null
$script:camHandle = $null
$script:camArgs = $null
$script:camDeg = -1

function Stop-CamWatch {
  try { $script:camState.Stop = $true } catch { }
  if ($script:camHandle) {
    try { [void]$script:camPs.EndInvoke($script:camHandle) } catch { }
  }
  if ($script:camPs) {
    try { $script:camPs.Dispose() } catch { }
  }
  $script:camPs = $null
  $script:camHandle = $null
  $script:camDeg = -1
}

function Start-CamWatch([string]$serial, [string]$adb) {
  Stop-CamWatch
  $state = @{ Stop = $false; Rot = -1; Serial = $serial }
  $script:camState = $state
  try {
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
      param($adb, $state)
      while (-not $state.Stop) {
        try {
          $o = & $adb -s $state.Serial shell "dumpsys display | grep -m1 mOverrideDisplayInfo" 2>$null
          $s = [string]($o -join ' ')
          if ($s -match 'rotation\s+(\d)') { $state.Rot = [int]$Matches[1] }
        } catch { }
        for ($k = 0; $k -lt 6; $k++) {
          if ($state.Stop) { return }
          Start-Sleep -Milliseconds 250
        }
      }
    })
    [void]$ps.AddParameter('adb', $adb)
    [void]$ps.AddParameter('state', $state)
    $script:camPs = $ps
    $script:camHandle = $ps.BeginInvoke()
  } catch {
    Add-Log ('鏡頭轉向偵測啟動失敗：' + $_.Exception.Message)
  }
}

# 把勾選項／下拉組成 scrcpy 參數；$dx/$dy 是多裝置時的視窗位移
$script:recFiles = @()
function Build-Args([string]$serial, [int]$dx, [int]$dy, [bool]$multi) {
  $list = @('-s', $serial)
  $camMode = ($cmbMode.SelectedIndex -eq 4)
  $size = Get-Choice @($rbSizeRaw, $rbSize1920, $rbSize1080, $rbSize720)
  $fps = Get-Choice @($rbFpsRaw, $rbFps120, $rbFps60, $rbFps30)
  $br = Get-Choice @($rbBr16, $rbBr8, $rbBr4, $rbBr2)

  if ($camMode) {
    # 相機模式不吃 --new-display／--max-size，改用 --camera-size／--camera-fps
    if ($chkNewDisp.Checked) { Add-Log '提醒：相機模式不能同時開虛擬螢幕，已忽略虛擬螢幕' }
    $list += '--video-source=camera'
    $camId = [string]$settings.CamId
    if ($camId -ne '0' -and $camId -ne '1') { $camId = '1' }
    $list += ('--camera-id=' + $camId)
    $list += '--camera-size=1920x1080'
    if ($fps -and $fps -ne '不限') { $list += ('--camera-fps=' + $fps) }
    # 依手機目前的姿勢決定輸出方向：直立→直式畫面、橫放→橫式畫面
    $script:camDeg = Get-RotDeg (Get-DevRot $serial)
    $list += ('--capture-orientation=' + $script:camDeg)
    $list += '--window-title=scrcpy-camera'
  } else {
    if ($chkNewDisp.Checked) {
      # 虛擬螢幕已經是指定尺寸，再套 --max-size 只會被二次縮小，所以跳過
      $nd = ([string]$cmbNewDisp.Text) -replace '（.*$', ''
      $nd = $nd -replace '\s', ''
      if ($nd -notmatch '^[0-9]{2,5}x[0-9]{2,5}(/[0-9]{1,4})?$') {
        Add-Log ('解析度格式不對：「' + $nd + '」，請用 寬x高，例如 1600x900 或 2560x1600/240')
        return $null
      }
      $list += ('--new-display=' + $nd)
      $ndApp = $txtNdApp.Text.Trim()
      # 清單顯示中文名稱，這裡換回套件名丟給 scrcpy
      if ($script:appPick -and $script:appPick.ContainsKey($ndApp)) { $ndApp = $script:appPick[$ndApp] }
      elseif ($ndApp -match '[（(]([A-Za-z0-9_.]+)[）)]\s*$') { $ndApp = $Matches[1] }
      if ($ndApp -and $chkNoControl.Checked) {
        Add-Log '提醒：「只看不控制」不能指定 App（scrcpy 會拒絕啟動），已忽略 App'
        $ndApp = ''
      }
      if ($ndApp) {
        $list += ('--start-app=' + $ndApp)
        # 虛擬螢幕若載入系統裝飾（狀態列＋副螢幕 launcher），Android 會替它再綁一份桌布，
        # 手機本體螢幕的桌布就會被拉黑、關掉 scrcpy 也不會自己回來（Android 17 + vivo 實測）。
        $list += '--no-vd-system-decorations'
      } else {
        Add-Log '提醒：虛擬螢幕沒指定 App → 副螢幕要載入系統裝飾才能顯示桌面，這會讓手機本體桌布變黑（Android 17 bug），建議選一個 App'
      }
    } elseif ($size -and $size -ne '原始') { $list += ('--max-size=' + $size) }

    if ($fps -and $fps -ne '不限') { $list += ('--max-fps=' + $fps) }
    if ($br) { $list += ('--video-bit-rate=' + $br) }
  }

  # 音訊：0 不擷取 / 1 電腦出聲（手機靜音）/ 2 兩邊都出聲 / 3 麥克風
  switch ($cmbAudio.SelectedIndex) {
    0 { $list += '--no-audio' }
    2 { $list += '--audio-source=playback'; $list += '--audio-dup' }
    3 { $list += '--audio-source=mic' }
  }

  # 剪貼簿同步（scrcpy 預設會自動同步，取消勾選才關掉）
  if (-not $chkClipboard.Checked) { $list += '--no-clipboard-autosync' }

  # --stay-awake 需要控制權；相機模式或「只看不控制」時 scrcpy 會直接報錯，所以跳過
  $noCtrl = ($camMode -or $chkNoControl.Checked)
  if ($chkAwake.Checked -and -not $noCtrl) { $list += '--stay-awake' }
  if ($chkOnTop.Checked) { $list += '--always-on-top' }
  if ($chkScreenOff.Checked -and -not $noCtrl) { $list += '--turn-screen-off' }
  if ($chkNoControl.Checked -and -not $camMode) { $list += '--no-control' }
  if ($camMode) { $list += '--no-control' }
  if ($chkRecordOnly.Checked) { $list += '--no-window' }
  if ($chkBorderless.Checked) { $list += '--window-borderless' }
  # 無邊框時把 scrcpy 的快捷鍵修飾鍵改成「只用 Win 鍵」，
  # 這樣 Alt+F 就完全由啟動器處理（Alt+F 鋪滿螢幕／再按還原），不會和 scrcpy 自己的全螢幕互搶。
  if ($chkBorderless.Checked) { $list += '--shortcut-mod=lsuper' }
  if ($chkFullscreen.Checked) {
    # scrcpy 沒得直接指定螢幕，改成先把視窗丟到目標螢幕內再要求全螢幕
    $mi = 0
    [void][int]::TryParse([string]$settings.FullscreenMonitor, [ref]$mi)
    $scrAll2 = [System.Windows.Forms.Screen]::AllScreens
    if ($mi -lt 0 -or $mi -ge $scrAll2.Count) { $mi = 0 }
    $sb = $scrAll2[$mi].Bounds
    $px = $sb.X + [Math]::Min(80, [int]($sb.Width / 2))
    $py = $sb.Y + [Math]::Min(80, [int]($sb.Height / 2))
    $list += ("--window-x=$px")
    $list += ("--window-y=$py")
    $list += '--fullscreen'
  }
  if ($chkRecord.Checked) {
    $rec = New-RecordPath $serial $multi
    $list += ('--record="{0}"' -f $rec)
    $script:recFiles += $rec
  }

  # 記住的視窗位置：全螢幕與純錄影不用（全螢幕有自己要落的位置，純錄影不開視窗）
  if (-not $chkFullscreen.Checked -and -not $chkRecordOnly.Checked) {
    $wx = 0
    $wy = 0
    $hasX = [int]::TryParse([string]$settings.WinX, [ref]$wx)
    $hasY = [int]::TryParse([string]$settings.WinY, [ref]$wy)
    if ($hasX -and $hasY) {
      $list += ("--window-x=" + ($wx + $dx))
      $list += ("--window-y=" + ($wy + $dy))
    }
  }
  return $list
}

$btnStart.Add_Click({
  $devs = @()
  if ($chkMultiAll.Checked) {
    $devs = @(Get-DeviceSerials)
    if ($devs.Count -gt 4) {
      Add-Log ('偵測到 ' + $devs.Count + ' 台裝置，只開前 4 台')
      $devs = @($devs[0..3])
    }
  } else {
    $s = Get-Serial
    if ($s) { $devs = @($s) }
  }
  if ($devs.Count -eq 0) { Add-Log '沒有可用裝置：先插好 USB，並在手機上允許 USB 偵錯'; return }

  $script:recFiles = @()
  $multi = ($devs.Count -gt 1)
  $i = 0
  $any = $false
  foreach ($serial in $devs) {
    $dx = 0
    $dy = 0
    if ($i -gt 0) { $dx = 40 * $i; $dy = 40 * $i }
    $scrcpyArgs = Build-Args $serial $dx $dy $multi
    $i++
    if (-not $scrcpyArgs) { continue }
    Add-Log ('啟動：' + ($scrcpyArgs -join ' '))
    try {
      $tag = ($serial -replace '[^A-Za-z0-9]', '')
      $script:outLog = Join-Path $LogDir ('scrcpy-out-' + $tag + '.log')
      $script:errLog = Join-Path $LogDir ('scrcpy-err-' + $tag + '.log')
      Start-Process -FilePath $ScrcpyExe -ArgumentList $scrcpyArgs -WorkingDirectory $ScrcpyDir `
        -WindowStyle Hidden -RedirectStandardOutput $script:outLog -RedirectStandardError $script:errLog
      $any = $true
      # 鏡頭模式：記住這組參數並開始盯姿勢，手機轉向就自動重開視窗
      if ($cmbMode.SelectedIndex -eq 4) {
        $script:camArgs = @($scrcpyArgs)
        $script:camSerial = $serial
        Start-CamWatch $serial $AdbExe
        Add-Log ('鏡頭方向：' + $script:camDeg + '°（手機轉向會自動調整）')
      }
    } catch {
      Add-Log ('啟動失敗：' + $_.Exception.Message)
    }
  }
  if (-not $any) { return }

  Add-Log '（主控台隱藏，輸出寫到 logs\scrcpy-err-*.log）'
  if ($script:tErr) { try { $script:tErr.Stop(); $script:tErr.Dispose() } catch { } }
  $script:tErr = New-Object System.Windows.Forms.Timer
  $script:tErr.Interval = 4500
  $script:tErr.Add_Tick({
    $script:tErr.Stop()
    foreach ($f in @($script:errLog)) {
      if ($f -and (Test-Path $f)) {
        $bad = @(Get-Content $f -Tail 40 -ErrorAction SilentlyContinue | Where-Object { $_ -match 'ERROR|WARN|failed|could not' })
        foreach ($b in ($bad | Select-Object -Last 4)) { Add-Log ('[scrcpy] ' + $b.Trim()) }
      }
    }
    $script:tErr.Dispose()
    $script:tErr = $null
  })
  $script:tErr.Start()
  Add-Log '已送出啟動指令'
  if ($chkOnTop.Checked) {
    if ($script:tTop) { try { $script:tTop.Stop(); $script:tTop.Dispose() } catch { } }
    $script:tTop = New-Object System.Windows.Forms.Timer
    $script:tTop.Interval = 1800
    $script:tTop.Add_Tick({
      $script:tTop.Stop()
      if ($chkOnTop.Checked) { Add-Log ('置頂已套用：' + (Set-TopMostAll $true) + ' 個視窗') }
      $script:tTop.Dispose()
      $script:tTop = $null
    })
    $script:tTop.Start()
  }
  # 虛擬攝影機模式：Discord/Skype 這類 Chromium 系程式把相機擷取關在受限權杖的沙箱裡，
  # 沙箱行程建立的 kernel 物件我們開不了（ERROR_ACCESS_DENIED），所以 Unity Capture 的
  # 共享記憶體餵不進去。OBS 的驅動沒這問題，而且可以在背景跑（--minimize-to-tray，不跳視窗）。
  if ($cmbMode.SelectedIndex -eq 4) {
    Start-ObsVirtualCam
  }
})

# 鏡頭模式：姿勢變了就自己重開，橫放出橫式、直立出直式
$script:camTimer = New-Object System.Windows.Forms.Timer
$script:camTimer.Interval = 1200
$script:camTimer.Add_Tick({
  if (-not $script:camArgs) { return }
  $rot = -1
  try { $rot = [int]$script:camState.Rot } catch { return }
  if ($rot -lt 0) { return }
  $deg = Get-RotDeg $rot
  if ($deg -eq $script:camDeg) { return }
  $script:camDeg = $deg
  $newArgs = @($script:camArgs | Where-Object { $_ -notlike '--capture-orientation=*' })
  $newArgs += ('--capture-orientation=' + $deg)
  $script:camArgs = $newArgs
  Add-Log ('手機轉向 → 鏡頭改成 ' + $deg + '° 輸出，重開視窗')
  Get-CimInstance Win32_Process -Filter "Name='scrcpy.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and $_.CommandLine -like '*--video-source=camera*' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
  Start-Sleep -Milliseconds 400
  try {
    Start-Process -FilePath $ScrcpyExe -ArgumentList $newArgs -WorkingDirectory $ScrcpyDir -WindowStyle Hidden `
      -RedirectStandardOutput $script:outLog -RedirectStandardError $script:errLog
  } catch {
    Add-Log ('重開鏡頭失敗：' + $_.Exception.Message)
  }
  # 鏡頭視窗換了方向，OBS 的畫布也跟著換（橫放 1920x1080 / 直立 1080x1920）
  if (Get-Process obs64 -ErrorAction SilentlyContinue) { Start-ObsVirtualCam }
})
$script:camTimer.Start()

# ── 截圖 ─────────────────────────────────────────────
$btnShot.Add_Click({
  $serial = Get-Serial
  if (-not $serial) { Add-Log '沒有可用裝置，無法截圖'; return }
  $dir = Get-CaptureDir
  $file = Join-Path $dir ('scrcpy-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.png')
  # 用 ProcessStartInfo 直接把 adb 的標準輸出接到檔案，PNG 位元組才不會被弄壞
  try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $AdbExe
    $psi.Arguments = ('-s "' + $serial + '" exec-out screencap -p')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $fs = [IO.File]::Create($file)
    try { $proc.StandardOutput.BaseStream.CopyTo($fs) } finally { $fs.Dispose() }
    $proc.WaitForExit(15000) | Out-Null
    $ok = $false
    if (Test-Path $file) { if ((Get-Item $file).Length -gt 1024) { $ok = $true } }
    if ($ok) {
      Add-Log ('截圖：' + $file)
      if ([string]$settings.RecOpen -eq '1') { Start-Process explorer.exe -ArgumentList ('/select,"' + $file + '"') }
    } else {
      Add-Log '截圖失敗：檔案是空的，確認手機連線還在'
    }
  } catch {
    Add-Log ('截圖失敗：' + $_.Exception.Message)
  }
})

$btnOpenFolder.Add_Click({
  $dir = Get-CaptureDir
  try { Start-Process explorer.exe -ArgumentList $dir } catch { Add-Log ('開資料夾失敗：' + $_.Exception.Message) }
})

# ── 從手機取回檔案（adb pull）────────────────────────
$btnPull.Add_Click({
  $serial = Get-Serial
  if (-not $serial) { Add-Log '沒有可用裝置'; return }
  $dlg = New-Object System.Windows.Forms.Form
  $dlg.Text = '從手機取回'
  $dlg.FormBorderStyle = 'FixedDialog'
  $dlg.MaximizeBox = $false
  $dlg.MinimizeBox = $false
  $dlg.StartPosition = 'CenterParent'
  $dlg.ClientSize = New-Object System.Drawing.Size(600, 132)
  $dlg.Font = New-Object System.Drawing.Font('Microsoft JhengHei UI', 10)

  $lbl = New-Object System.Windows.Forms.Label
  $lbl.Text = '手機上的路徑（檔案或資料夾都可以）：'
  $lbl.Location = New-Object System.Drawing.Point(12, 12)
  $lbl.Size = New-Object System.Drawing.Size(400, 22)

  $txt = New-Object System.Windows.Forms.TextBox
  $txt.Location = New-Object System.Drawing.Point(12, 38)
  $txt.Size = New-Object System.Drawing.Size(576, 26)
  # vivo 的截圖放在 Pictures/Screenshots，DCIM/Screenshots 不一定存在
  $txt.Text = '/sdcard/Pictures/Screenshots'

  $ok = New-Object System.Windows.Forms.Button
  $ok.Text = '取回'
  $ok.Location = New-Object System.Drawing.Point(340, 80)
  $ok.Size = New-Object System.Drawing.Size(116, 32)
  $ok.DialogResult = 'OK'

  $cancel = New-Object System.Windows.Forms.Button
  $cancel.Text = '取消'
  $cancel.Location = New-Object System.Drawing.Point(472, 80)
  $cancel.Size = New-Object System.Drawing.Size(116, 32)
  $cancel.DialogResult = 'Cancel'

  $dlg.Controls.AddRange(@($lbl, $txt, $ok, $cancel))
  $dlg.AcceptButton = $ok
  $dlg.CancelButton = $cancel
  $t = Get-ThemeInfo
  Apply-DialogTheme $dlg $t @() $ok
  $r = $dlg.ShowDialog($form)
  $remote = $txt.Text.Trim()
  $dlg.Dispose()
  if ($r -ne 'OK' -or -not $remote) { return }

  # 先確認手機上真的有這個路徑，沒有就直接說清楚（adb 的錯誤訊息不好懂）
  $chk = (& $AdbExe -s $serial shell ('ls -d "' + $remote + '" 2>/dev/null') 2>$null)
  if (-not $chk) {
    Add-Log ('取回失敗：手機上找不到「' + $remote + '」，換個路徑試試（例如 /sdcard/Pictures/Screenshots、/sdcard/DCIM/Camera、/sdcard/Download）')
    return
  }

  $dir = Get-CaptureDir
  $started = Start-BgJob ('取回：' + $remote + ' → ' + $dir) {
    param($buf, $adb, $serial, $remote, $dir)
    function W([string]$s) { [void]$buf.Add($s) }
    # 資料夾就抓內容（遠端路徑加 /.），否則會多一層同名資料夾
    $isDir = (& $adb -s $serial shell ('test -d "' + $remote + '" && echo 1') 2>$null)
    $src = $remote
    if (([string]$isDir).Trim() -eq '1') { $src = $remote.TrimEnd('/') + '/.' }
    $out = @(& $adb -s $serial pull $src $dir 2>&1)
    foreach ($o in $out) { W ('  ' + (($o -join ' ').Trim())) }
    W '完成（檔案在「開資料夾」裡）'
  } @{ adb = $AdbExe; serial = $serial; remote = $remote; dir = $dir }
  if ($started) { $btnPull.Enabled = $false; $btnShot.Enabled = $false; $btnUpdate.Enabled = $false }
})

# ── 檢查更新（scrcpy + 啟動器自己）──────────────────
$btnUpdate.Add_Click({
  $started = Start-BgJob '檢查更新…（scrcpy / 啟動器）' {
    param($buf, $scrcpyExe, $ghExe, $appVer)
    function W([string]$s) { [void]$buf.Add($s) }
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

    $cur = ''
    try {
      $v = ((& $scrcpyExe --version 2>&1) -join "`n")
      if ($v -match 'scrcpy\s+([0-9][0-9.]*)') { $cur = $Matches[1] }
    } catch { }
    $latest = ''
    $err = ''
    $json = Join-Path $env:TEMP ('scrcpy-rel-' + [guid]::NewGuid().ToString('N') + '.json')
    try {
      # Invoke-RestMethod 在這台機器會卡住不回來，改用 curl.exe 子行程＋硬性 timeout
      & curl.exe -s -m 12 -H 'User-Agent: scrcpy-gui' -o $json 'https://api.github.com/repos/Genymobile/scrcpy/releases/latest' 2>$null
      $code = $LASTEXITCODE
      if ($code -eq 0 -and (Test-Path $json)) {
        if ((Get-Item $json).Length -gt 0) {
          $j = (Get-Content $json -Raw -Encoding UTF8 | ConvertFrom-Json)
          $latest = ([string]$j.tag_name) -replace '^v', ''
        } else { $err = 'API 回傳空內容' }
      } else { $err = ('curl 退出碼 ' + $code) }
    } catch { $err = $_.Exception.Message } finally { Remove-Item $json -Force -ErrorAction SilentlyContinue }

    if ($err) {
      W ('查 scrcpy 版本失敗：' + $err)
    } elseif ($latest -and $cur) {
      $newer = $false
      try { $newer = ([version]$latest -gt [version]$cur) } catch { }
      if ($newer) {
        W ('scrcpy 有新版本：' + $latest + '（目前 ' + $cur + '）')
        W '  https://github.com/Genymobile/scrcpy/releases/latest'
      } else {
        W ('scrcpy 已是最新（' + $cur + '）')
      }
    } elseif ($latest) {
      W ('scrcpy 最新版：' + $latest + '（本機版本抓不到）')
    } else {
      W '查 scrcpy 版本失敗：沒有拿到版本號'
    }

    $launcherTag = ''
    $lJson = Join-Path $env:TEMP ('scrcpy-gui-rel-' + [guid]::NewGuid().ToString('N') + '.json')
    try {
      & curl.exe -s -m 12 -H 'User-Agent: scrcpy-gui' -o $lJson 'https://api.github.com/repos/NebulaHina/scrcpy-gui-launcher/releases/latest' 2>$null
      if ($LASTEXITCODE -eq 0 -and (Test-Path $lJson) -and (Get-Item $lJson).Length -gt 0) {
        $lj = (Get-Content $lJson -Raw -Encoding UTF8 | ConvertFrom-Json)
        if ($lj.tag_name) { $launcherTag = ([string]$lj.tag_name).Trim() }
      }
    } catch { } finally { Remove-Item $lJson -Force -ErrorAction SilentlyContinue }

    if (-not $launcherTag -and $ghExe -and (Test-Path $ghExe)) {
      try {
        $launcherTag = ((& $ghExe api repos/NebulaHina/scrcpy-gui-launcher/releases/latest --jq '.tag_name' 2>&1) -join '').Trim()
      } catch { }
    }

    if ($launcherTag -match '^v?([0-9][0-9.]*)$') {
      $t = $Matches[1]
      $cmp = 0
      try { $cmp = ([version]$t).CompareTo([version]$appVer) } catch { $cmp = 0 }
      if ($cmp -gt 0) { W ('啟動器有新版本：v' + $t + '（目前 v' + $appVer + '）→ https://github.com/NebulaHina/scrcpy-gui-launcher/releases') }
      elseif ($cmp -eq 0) { W ('啟動器已是最新（v' + $appVer + '）') }
      else { W ('啟動器本機版本較新（v' + $appVer + '，已發布版 v' + $t + '）') }
    } else {
      W '啟動器版本查詢沒有結果（可能為私有專案或尚未連線）'
    }
    W '檢查完成'
  } @{ scrcpyExe = $ScrcpyExe; ghExe = $script:ghExe; appVer = $AppVersion }
  if ($started) { $btnUpdate.Enabled = $false; $btnShot.Enabled = $false; $btnPull.Enabled = $false }
})

# ── 拖放傳檔：檔案／資料夾拖進視窗就 push 到 /sdcard/Download ──
function Push-Files([string[]]$files) {
  $serial = Get-Serial
  if (-not $serial) { Add-Log '拖放：沒有可用裝置'; return }
  $started = Start-BgJob ('傳送到手機：' + $files.Count + ' 個項目 → /sdcard/Download') {
    param($buf, $adb, $serial, $files)
    function W([string]$s) { [void]$buf.Add($s) }
    foreach ($f in $files) {
      # adb push 原生就支援遞迴推送資料夾，不可加 -r（-r 只屬於 adb install）
      $pargs = @('-s', $serial, 'push', $f, '/sdcard/Download/')
      W ('  ' + (Split-Path $f -Leaf) + ' …')
      $out = @(& $adb @pargs 2>&1)
      foreach ($o in $out) { W ('    ' + (($o -join ' ').Trim())) }
    }
    W '傳送完成（手機「下載」資料夾）'
  } @{ adb = $AdbExe; serial = $serial; files = $files }
  return $started
}

$dropEnter = {
  if ($_.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) {
    $_.Effect = [System.Windows.Forms.DragDropEffects]::Copy
  } else {
    $_.Effect = [System.Windows.Forms.DragDropEffects]::None
  }
}
$dropDrop = {
  $fs = @($_.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop) | ForEach-Object { [string]$_ })
  if ($fs.Count -gt 0) { [void](Push-Files $fs) }
}
foreach ($c in @($form, $gDevice, $gVideo, $gOpt, $gRec, $gLook, $gIos, $gCap, $txtLog)) {
  $c.AllowDrop = $true
  $c.Add_DragEnter($dropEnter)
  $c.Add_DragDrop($dropDrop)
}

$btnStop.Add_Click({
  Save-MirrorPos
  Stop-CamWatch
  $script:camArgs = $null
  $procs = Get-Process scrcpy -ErrorAction SilentlyContinue
  if ($procs) {
    $n = @($procs).Count
    $procs | Stop-Process -Force
    Add-Log "已停止 $n 個鏡像視窗"
  } else {
    Add-Log '目前沒有在跑的鏡像'
  }
  # 錄影收尾：等 scrcpy 把檔案寫完，再幫你開資料夾
  if ($script:recFiles.Count -gt 0 -and [string]$settings.RecOpen -eq '1') {
    Start-Sleep -Milliseconds 800
    $last = [string]$script:recFiles[$script:recFiles.Count - 1]
    if ($last -and (Test-Path $last)) {
      try { Start-Process explorer.exe -ArgumentList ('/select,"' + $last + '"') } catch { }
      Add-Log ('錄影：' + $last)
    }
    $script:recFiles = @()
  }
})

# 無線切換丟到背景執行，主視窗才不會凍住；結果一行一行灌回左下的記錄框。
$script:wifiPs = $null
$script:wifiBuf = $null
$script:wifiTimer = New-Object System.Windows.Forms.Timer
$script:wifiTimer.Interval = 200

function Flush-WifiLog {
  if (-not $script:wifiBuf) { return }
  while ($script:wifiBuf.Count -gt 0) {
    $line = [string]$script:wifiBuf[0]
    $script:wifiBuf.RemoveAt(0)
    if ($line.StartsWith('==')) {
      $mm = [regex]::Match($line, '(\d+\.\d+\.\d+\.\d+:\d+)')
      if ($mm.Success) { $script:wifiLastAddr = $mm.Groups[1].Value }
      Add-Log $line.Substring(2)
    } else { Add-Log $line }
  }
  $state = 'Idle'
  if ($script:wifiPs) { $state = [string]$script:wifiPs.InvocationStateInfo.State }
  if ($state -ne 'Running' -and $script:wifiBuf.Count -eq 0) {
    $script:wifiTimer.Stop()
    if ($script:wifiPs) { try { $script:wifiPs.Dispose() } catch { } }
    $script:wifiPs = $null
    $script:wifiBuf = $null
    $btnWifi.Enabled = $true
    Get-Devices
    if ($script:wifiLastAddr) {
      for ($i = 0; $i -lt $cmbDevice.Items.Count; $i++) {
        if ([string]$cmbDevice.Items[$i] -like ('*' + $script:wifiLastAddr + '*')) { $cmbDevice.SelectedIndex = $i; break }
      }
    }
    Add-Log '裝置清單已更新（無線裝置會以 IP:5555 顯示）'
  }
}

$script:wifiTimer.Add_Tick({ Flush-WifiLog })

function Start-WirelessSwitch([string]$serial) {
  $buf = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
  $script:wifiBuf = $buf
  $adb = $AdbExe
  $btnWifi.Enabled = $false
  Add-Log '切換到無線模式…（約 3–6 秒，視窗可以繼續動）'
  $script:wifiPs = [powershell]::Create()
  [void]$script:wifiPs.AddScript({
    param($buf, $adb, $serial)
    function W([string]$s) { [void]$buf.Add($s) }
    W '  adb tcpip 5555 …'
    $r = & $adb -s $serial tcpip 5555 2>&1
    $r | ForEach-Object { W ("  " + $_) }
    Start-Sleep -Seconds 2
    W '  取得手機 WiFi IP …'
    $ipraw = ''
    foreach ($i in 1..3) {
      $ipraw = ((& $adb -s $serial shell 'ip -4 addr show wlan0' 2>&1) -join "`n")
      if ($ipraw -match 'inet\s+(\d+\.\d+\.\d+\.\d+)') { break }
      Start-Sleep -Milliseconds 900
    }
    if ($ipraw -notmatch 'inet\s+(\d+\.\d+\.\d+\.\d+)') {
      # USB 序號在 tcpip 重啟後可能暫時消失，改用不指定裝置再問一次
      $ipraw = ((& $adb shell 'ip -4 addr show wlan0' 2>&1) -join "`n")
    }
    $m = [regex]::Match($ipraw, 'inet\s+(\d+\.\d+\.\d+\.\d+)')
    if (-not $m.Success) {
      W '!抓不到手機 WiFi IP：請先確認手機已連上 WiFi，再試一次'
      return
    }
    $addr = "$($m.Groups[1].Value):5555"
    W "  手機 WiFi IP：$addr，開始連線 …"
    $ok = $false
    foreach ($i in 1..3) {
      $out = ((& $adb connect $addr 2>&1) -join "`n")
      W ("  " + $out)
      if ($out -match 'connected to') { $ok = $true; break }
      Start-Sleep -Milliseconds 1200
    }
    if ($ok) {
      W "==無線位址 $addr — 現在可以拔線，之後用「重新整理」抓連線"
    } else {
      W "!連不上 $addr：確認手機和電腦在同一個 WiFi，且手機沒開熱點隔離"
    }
  })
  [void]$script:wifiPs.AddParameter('buf', $buf)
  [void]$script:wifiPs.AddParameter('adb', $adb)
  [void]$script:wifiPs.AddParameter('serial', $serial)
  [void]$script:wifiPs.BeginInvoke()
  $script:wifiTimer.Start()
}
# ── 無線配對（Android 11+：開發者選項 → 無線偵錯 → 使用配對碼配對）──
# 完全不用插線：先 adb pair，再 adb connect，之後「重新整理」就抓得到 IP:埠。
function Get-MdnsConnectAddr {
  # 手機開著「無線偵錯」時會用 mDNS 廣播一個 IP:埠，直接拿來 adb connect 就不用配對。
  try {
    $o = ((& $AdbExe mdns services 2>&1) -join [Environment]::NewLine)
    foreach ($ln in ($o -split '\r?\n')) {
      if ($ln -match '_adb-tls-connect' -and $ln -match '(\d+\.\d+\.\d+\.\d+:\d+)') { return $Matches[1] }
    }
  } catch { }
  return $null
}

function Show-PairDialog([string]$suggestConn) {
  $t = Get-ThemeInfo

  $dlg = New-Object System.Windows.Forms.Form
  $dlg.Text = '無線配對（Android 11+）'
  $dlg.ClientSize = New-Object System.Drawing.Size(392, 198)
  $dlg.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
  $dlg.MaximizeBox = $false
  $dlg.MinimizeBox = $false
  $dlg.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterParent

  $l1 = New-Object System.Windows.Forms.Label
  $l1.Text = '配對位址 (IP:埠)'
  $l1.Location = New-Object System.Drawing.Point(12, 14)
  $l1.Size = New-Object System.Drawing.Size(130, 22)
  $tbPair = New-Object System.Windows.Forms.TextBox
  $tbPair.Location = New-Object System.Drawing.Point(150, 11)
  $tbPair.Size = New-Object System.Drawing.Size(226, 24)

  $l2 = New-Object System.Windows.Forms.Label
  $l2.Text = '配對碼 (6 位)'
  $l2.Location = New-Object System.Drawing.Point(12, 46)
  $l2.Size = New-Object System.Drawing.Size(130, 22)
  $tbCode = New-Object System.Windows.Forms.TextBox
  $tbCode.Location = New-Object System.Drawing.Point(150, 43)
  $tbCode.Size = New-Object System.Drawing.Size(226, 24)

  $l3 = New-Object System.Windows.Forms.Label
  $l3.Text = '連線位址 (可留空)'
  $l3.Location = New-Object System.Drawing.Point(12, 78)
  $l3.Size = New-Object System.Drawing.Size(130, 22)
  $tbConn = New-Object System.Windows.Forms.TextBox
  $tbConn.Location = New-Object System.Drawing.Point(150, 75)
  $tbConn.Size = New-Object System.Drawing.Size(226, 24)
  if ($suggestConn) { $tbConn.Text = $suggestConn }

  $lblHint = New-Object System.Windows.Forms.Label
  $lblHint.Text = '手機：設定 → 開發者選項 → 無線偵錯，點「使用配對碼配對」抄上面的 IP:埠 與 6 位碼；'
  $lblHint.Text += [Environment]::NewLine + '連線位址是「無線偵錯」主畫面那一組，留空就用 mDNS 自動找。'
  $lblHint.Location = New-Object System.Drawing.Point(12, 106)
  $lblHint.Size = New-Object System.Drawing.Size(368, 36)
  $lblHint.Font = New-Object System.Drawing.Font('Microsoft JhengHei UI', 8.5)

  $btnOk = New-Object System.Windows.Forms.Button
  $btnOk.Text = '配對並連線'
  $btnOk.Location = New-Object System.Drawing.Point(132, 154)
  $btnOk.Size = New-Object System.Drawing.Size(140, 30)
  $btnOk.DialogResult = [System.Windows.Forms.DialogResult]::OK
  $btnCancel = New-Object System.Windows.Forms.Button
  $btnCancel.Text = '取消'
  $btnCancel.Location = New-Object System.Drawing.Point(282, 154)
  $btnCancel.Size = New-Object System.Drawing.Size(94, 30)
  $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel

  $dlg.Controls.AddRange(@($l1, $tbPair, $l2, $tbCode, $l3, $tbConn, $lblHint, $btnOk, $btnCancel))
  $dlg.AcceptButton = $btnOk
  $dlg.CancelButton = $btnCancel
  Apply-DialogTheme $dlg $t @($lblHint) $btnOk
  $lblHint.Font = New-Object System.Drawing.Font('Microsoft JhengHei UI', 8.5)

  $r = $dlg.ShowDialog($form)
  if ($r -ne [System.Windows.Forms.DialogResult]::OK) { $dlg.Dispose(); return $null }
  $pairAddr = $tbPair.Text.Trim()
  $code = $tbCode.Text.Trim()
  $connAddr = $tbConn.Text.Trim()
  $dlg.Dispose()
  if (-not $pairAddr -and -not $connAddr) { Add-Log '!要嘛填「配對位址＋配對碼」，要嘛填「連線位址」'; return $null }
  if ($pairAddr -and $pairAddr -notmatch '^\d{1,3}(\.\d{1,3}){3}:\d+$') { Add-Log '!配對位址一定要含埠號（IP:埠），例如 10.64.1.140:37123 —— 手機配對畫面上那組，不是只有 IP'; return $null }
  if ($pairAddr -and $code -notmatch '^\d{6}$') { Add-Log '!配對碼是手機上顯示的 6 位數字'; return $null }
  if ($connAddr -and $connAddr -notmatch '^\d{1,3}(\.\d{1,3}){3}:\d+$') { Add-Log '!連線位址要寫成 IP:埠'; return $null }
  return [pscustomobject]@{ Pair = $pairAddr; Code = $code; Conn = $connAddr }
}

function Start-WirelessPair([string]$pairAddr, [string]$code, [string]$connAddr) {
  $buf = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
  $script:wifiBuf = $buf
  $adb = $AdbExe
  $btnWifi.Enabled = $false
  Add-Log '無線配對中…（配對碼只在手機畫面上活幾十秒）'
  $script:wifiPs = [powershell]::Create()
  [void]$script:wifiPs.AddScript({
    param($buf, $adb, $pairAddr, $code, $connAddr)
    function W([string]$s) { [void]$buf.Add($s) }
    if (-not $pairAddr) {
      W '  沒有配對位址：直接連線（手機之前已配對過才能成功）'
    } else {
      W ('  adb pair ' + $pairAddr + ' …')
      $o = ((& $adb pair $pairAddr $code 2>&1) -join [Environment]::NewLine)
      W ('  ' + ($o -replace '\r?\n', ' / '))
      if ($o -notmatch 'Successfully paired') {
        W '!配對失敗：確認手機「使用配對碼配對」畫面上的 IP:埠 與 6 位碼，且電腦手機在同一個 WiFi'
        return
      }
      Start-Sleep -Milliseconds 900
    }
    if (-not $connAddr) {
      W '  沒填連線位址，改用 mDNS 自動找 …'
      $md = ((& $adb mdns services 2>&1) -join [Environment]::NewLine)
      foreach ($ln in ($md -split '\r?\n')) {
        if ($ln -match '_adb-tls-connect' -and $ln -match '(\d+\.\d+\.\d+\.\d+:\d+)') { $connAddr = $Matches[1]; break }
      }
      if ($connAddr) { W ('  mDNS 找到 ' + $connAddr) } else { W '!mDNS 找不到，請抄「無線偵錯」主畫面的 IP:埠 再試一次' }
    }
    if (-not $connAddr) { return }
    W ('  adb connect ' + $connAddr + ' …')
    $ok = $false
    foreach ($i in 1..3) {
      $out = ((& $adb connect $connAddr 2>&1) -join [Environment]::NewLine)
      W ('  ' + $out)
      if ($out -match 'connected to|already connected') { $ok = $true; break }
      Start-Sleep -Milliseconds 1200
    }
    if ($ok) { W ('==無線位址 ' + $connAddr + ' — 不用插線，之後用「重新整理」抓連線') }
    else { W ('!連不上 ' + $connAddr + '：確認同一個 WiFi，且手機沒開熱點隔離或 VPN') }
  })
  [void]$script:wifiPs.AddParameter('buf', $buf)
  [void]$script:wifiPs.AddParameter('adb', $adb)
  [void]$script:wifiPs.AddParameter('pairAddr', $pairAddr)
  [void]$script:wifiPs.AddParameter('code', $code)
  [void]$script:wifiPs.AddParameter('connAddr', $connAddr)
  [void]$script:wifiPs.BeginInvoke()
  $script:wifiTimer.Start()
}

$btnWifi.Add_Click({
  $serial = Get-Serial
  if (-not $serial) {
    # 沒有任何裝置：先看 mDNS 有沒有現成可連的無線裝置（預填進視窗），沒有就填配對碼
    if ($script:wifiPs) { Add-Log '上一個無線動作還在進行，請稍等'; return }
    $mdAddr = Get-MdnsConnectAddr
    $p = Show-PairDialog $mdAddr
    if (-not $p) { return }
    Start-WirelessPair $p.Pair $p.Code $p.Conn
    return
  }
  if ($script:wifiPs) { Add-Log '上一個無線切換還在進行，請稍等'; return }
  if ($serial -match '^\d+\.\d+\.\d+\.\d+:\d+$' -or $serial -match '_adb-tls-connect\._tcp') {
    Add-Log "選到的已經是無線裝置：$serial"
    if ($serial -match '^\d+\.\d+\.\d+\.\d+:\d+$') {
      $o = ((& $AdbExe connect $serial 2>&1) -join ' ')
      Add-Log $o
    }
    Get-Devices
    return
  }
  Start-WirelessSwitch $serial
})

function Set-TopMostAll([bool]$on) {
  if (-not ('TopMostApi' -as [type])) {
    Add-Type @"
using System; using System.Runtime.InteropServices;
public class TopMostApi {
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
}
"@
  }
  $after = [IntPtr]::new(-2)
  if ($on) { $after = [IntPtr]::new(-1) }
  $n = 0
  foreach ($pr in @(Get-Process scrcpy, AirPlayServer -ErrorAction SilentlyContinue)) {
    $h = $pr.MainWindowHandle
    if ($h -ne 0) {
      if ([TopMostApi]::SetWindowPos($h, $after, 0, 0, 0, 0, 0x0003)) { $n++ }
    }
  }
  return $n
}
function Update-IosState($t = $null) {
  if (-not $t) { $t = Get-ThemeInfo }
  $p = Get-Process AirPlayServer -ErrorAction SilentlyContinue
  if ($p) {
    $lblIos.Text = '● 接收中（等裝置連線）'
    if ($t.Dark) { $lblIos.ForeColor = [System.Drawing.Color]::FromArgb(74, 222, 128) }
    else { $lblIos.ForeColor = [System.Drawing.Color]::FromArgb(22, 140, 74) }
  } else {
    $lblIos.Text = '● 未啟動'
    $lblIos.ForeColor = $t.Tip
  }
}

$btnIosStart.Add_Click({
  if (Get-Process AirPlayServer -ErrorAction SilentlyContinue) {
    Add-Log 'AirPlay 接收端已在執行'
    Update-IosState
    return
  }
  if (-not (Test-Path $AirPlayExe)) { Add-Log "找不到 AirPlay 接收端：$AirPlayExe"; return }
  $svc = Get-Service -Name 'Bonjour Service' -ErrorAction SilentlyContinue
  if (-not $svc -or $svc.Status -ne 'Running') {
    Add-Log 'Bonjour 服務沒在跑：AirPlay 廣播需要它（需管理員啟動msiexec 安裝的服務）'
  }
  try {
    if ($chkIosMin.Checked) {
      Start-Process -FilePath $AirPlayExe -WorkingDirectory (Split-Path $AirPlayExe) -WindowStyle Minimized
      Start-Sleep -Milliseconds 1200
      Add-Log 'AirPlay 接收端已啟動（最小化，仍會在背景接收）'
    } else {
      Start-Process -FilePath $AirPlayExe -WorkingDirectory (Split-Path $AirPlayExe)
      Start-Sleep -Milliseconds 1200
      Add-Log 'AirPlay 接收端已啟動：iPad／iPhone 控制中心 → 螢幕鏡像輸出'
    }
  } catch {
    Add-Log ('AirPlay 啟動失敗：' + $_.Exception.Message)
  }
  Update-IosState
})

$btnIosStop.Add_Click({
  $p = Get-Process AirPlayServer -ErrorAction SilentlyContinue
  if ($p) { $p | Stop-Process -Force; Add-Log 'AirPlay 接收端已停止' }
  else { Add-Log 'AirPlay 接收端沒有在跑' }
  Update-IosState
})

$AirPlayIni = Join-Path (Split-Path $AirPlayExe) 'airplay_settings.ini'

function Read-IniMap([string]$path) {
  $map = [ordered]@{}
  if (-not (Test-Path $path)) { return $map }
  $section = ''
  foreach ($line in (Get-Content -LiteralPath $path -Encoding UTF8)) {
    $l = $line.Trim()
    if (-not $l) { continue }
    if ($l -match '^\[(.+)\]$') {
      $section = $matches[1]
      if (-not $map.Contains($section)) { $map[$section] = [ordered]@{} }
      continue
    }
    if ($section -and $l -match '^([^=]+)=(.*)$') { $map[$section][$matches[1].Trim()] = $matches[2].Trim() }
  }
  return $map
}

function Write-IniMap([string]$path, $map) {
  $sb = New-Object System.Text.StringBuilder
  foreach ($sec in @($map.Keys)) {
    [void]$sb.AppendLine("[$sec]")
    foreach ($k in @($map[$sec].Keys)) { [void]$sb.AppendLine("$k=$($map[$sec][$k])") }
  }
  [IO.File]::WriteAllText($path, $sb.ToString(), (New-Object Text.UTF8Encoding $false))
}

function Show-IosSettings {
  $map = Read-IniMap $AirPlayIni
  foreach ($sec in @('General', 'Display', 'Security')) {
    if (-not $map.Contains($sec)) { $map[$sec] = [ordered]@{} }
  }
  $gen = $map['General']; $dis = $map['Display']; $sec = $map['Security']

  $t = Get-ThemeInfo

  $dlg = New-Object System.Windows.Forms.Form
  $dlg.Text = 'AirPlay 接收端設定'
  $dlg.Size = New-Object System.Drawing.Size(600, 520)
  $dlg.StartPosition = 'CenterParent'
  $dlg.FormBorderStyle = 'FixedDialog'
  $dlg.MaximizeBox = $false
  $dlg.MinimizeBox = $false
  $dlg.Font = $form.Font
  $dlg.BackColor = $t.Back
  $dlg.ForeColor = $t.Fore

  $lblName = New-Object System.Windows.Forms.Label
  $lblName.Location = New-Object System.Drawing.Point(16, 16)
  $lblName.Size = New-Object System.Drawing.Size(550, 22)
  $lblName.Text = '接收器名稱（iPad 螢幕鏡像清單看到的名字；不支援中文）'

  $tbName = New-Object System.Windows.Forms.TextBox
  $tbName.Location = New-Object System.Drawing.Point(16, 42)
  $tbName.Size = New-Object System.Drawing.Size(360, 26)
  $tbName.Text = [string]$gen['DeviceName']

  $lblRes = New-Object System.Windows.Forms.Label
  $lblRes.Location = New-Object System.Drawing.Point(16, 84)
  $lblRes.Size = New-Object System.Drawing.Size(200, 20)
  $lblRes.Text = 'AirPlay 解析度'

  $rMatch = New-Object System.Windows.Forms.RadioButton
  $rMatch.Location = New-Object System.Drawing.Point(16, 108)
  $rMatch.AutoSize = $true
  $rMatch.Text = '跟隨主螢幕'

  $rCustom = New-Object System.Windows.Forms.RadioButton
  $rCustom.Location = New-Object System.Drawing.Point(150, 108)
  $rCustom.AutoSize = $true
  $rCustom.Text = '自訂'

  $tbW = New-Object System.Windows.Forms.TextBox
  $tbW.Location = New-Object System.Drawing.Point(208, 106)
  $tbW.Size = New-Object System.Drawing.Size(64, 26)
  $tbW.Text = [string]$(if ($dis['CustomWidth']) { $dis['CustomWidth'] } else { '1920' })

  $lblX = New-Object System.Windows.Forms.Label
  $lblX.Location = New-Object System.Drawing.Point(276, 109)
  $lblX.Size = New-Object System.Drawing.Size(16, 20)
  $lblX.Text = 'x'

  $tbH = New-Object System.Windows.Forms.TextBox
  $tbH.Location = New-Object System.Drawing.Point(294, 106)
  $tbH.Size = New-Object System.Drawing.Size(64, 26)
  $tbH.Text = [string]$(if ($dis['CustomHeight']) { $dis['CustomHeight'] } else { '1080' })

  if ([string]$dis['MatchReceiverMonitor'] -eq '0') { $rCustom.Checked = $true } else { $rMatch.Checked = $true }

  $grp = New-Object System.Windows.Forms.GroupBox
  $grp.Text = '行為'
  $grp.Location = New-Object System.Drawing.Point(12, 146)
  $grp.Size = New-Object System.Drawing.Size(560, 250)
  $grp.BackColor = $t.PanelSolid
  $grp.ForeColor = $t.Fore

  $chkFull2 = New-Object System.Windows.Forms.CheckBox
  $chkFull2.Location = New-Object System.Drawing.Point(18, 28)
  $chkFull2.AutoSize = $true
  $chkFull2.Text = '裝置連線時自動全螢幕'
  $chkFull2.Checked = ([string]$gen['AutoFullscreenOnConnect'] -eq '1')

  $chkTrayClose = New-Object System.Windows.Forms.CheckBox
  $chkTrayClose.Location = New-Object System.Drawing.Point(18, 58)
  $chkTrayClose.AutoSize = $true
  $chkTrayClose.Text = '關閉視窗時縮到系統匣（不結束）'
  $chkTrayClose.Checked = ([string]$gen['MinimizeOnClose'] -eq '1')

  $chkTrayDis = New-Object System.Windows.Forms.CheckBox
  $chkTrayDis.Location = New-Object System.Drawing.Point(18, 88)
  $chkTrayDis.AutoSize = $true
  $chkTrayDis.Text = '斷線後縮到系統匣'
  $chkTrayDis.Checked = ([string]$gen['HideToTrayOnDisconnect'] -eq '1')

  $chkPin = New-Object System.Windows.Forms.CheckBox
  $chkPin.Location = New-Object System.Drawing.Point(18, 118)
  $chkPin.AutoSize = $true
  $chkPin.Text = '需要 PIN（別人要先取得你的同意才能連）'
  $chkPin.Checked = ([string]$sec['RequirePin'] -eq '1')

  $chkHidePin = New-Object System.Windows.Forms.CheckBox
  $chkHidePin.Location = New-Object System.Drawing.Point(42, 148)
  $chkHidePin.AutoSize = $true
  $chkHidePin.Text = 'PIN 不要被螢幕錄影拍到'
  $chkHidePin.Checked = ([string]$sec['HidePin'] -eq '1')

  $lblTip = New-Object System.Windows.Forms.Label
  $lblTip.Location = New-Object System.Drawing.Point(18, 180)
  $lblTip.Size = New-Object System.Drawing.Size(520, 46)
  $lblTip.Text = '改完要重新啟動接收端才會生效（接收端啟動中會把舊值寫回）。'
  $lblTip.ForeColor = $t.Tip

  $grp.Controls.AddRange(@($chkFull2, $chkTrayClose, $chkTrayDis, $chkPin, $chkHidePin, $lblTip))

  $btnOk = New-Object System.Windows.Forms.Button
  $btnOk.Text = '儲存'
  $btnOk.Location = New-Object System.Drawing.Point(350, 430)
  $btnOk.Size = New-Object System.Drawing.Size(100, 34)
  $btnOk.DialogResult = 'OK'

  $btnCancel = New-Object System.Windows.Forms.Button
  $btnCancel.Text = '取消'
  $btnCancel.Location = New-Object System.Drawing.Point(460, 430)
  $btnCancel.Size = New-Object System.Drawing.Size(100, 34)
  $btnCancel.DialogResult = 'Cancel'

  $dlg.Controls.AddRange(@($lblName, $tbName, $lblRes, $rMatch, $rCustom, $tbW, $lblX, $tbH, $grp, $btnOk, $btnCancel))
  $dlg.AcceptButton = $btnOk
  $dlg.CancelButton = $btnCancel

  Apply-DialogTheme $dlg $t @($lblTip) $btnOk

  $dlgRes = $dlg.ShowDialog($form)
  if ($dlgRes -ne 'OK') { $dlg.Dispose(); return }

  $name = $tbName.Text.Trim()
  $wVal = 1920; $hVal = 1080
  [void][int]::TryParse($tbW.Text.Trim(), [ref]$wVal)
  [void][int]::TryParse($tbH.Text.Trim(), [ref]$hVal)
  $dlg.Dispose()

  if ($name -match '[^\x20-\x7E]') { Add-Log '接收器名稱只能用英數（AirPlayServer 不支援中文）'; return }
  if (-not $name) { $name = 'AirPlay Receiver' }

  $gen['DeviceName'] = $name
  if ($rCustom.Checked) {
    $dis['MatchReceiverMonitor'] = '0'
    $dis['CustomWidth'] = [string]([Math]::Max(320, $wVal))
    $dis['CustomHeight'] = [string]([Math]::Max(240, $hVal))
  } else {
    $dis['MatchReceiverMonitor'] = '1'
  }
  $gen['AutoFullscreenOnConnect'] = $(if ($chkFull2.Checked) { '1' } else { '0' })
  $gen['MinimizeOnClose'] = $(if ($chkTrayClose.Checked) { '1' } else { '0' })
  $gen['HideToTrayOnDisconnect'] = $(if ($chkTrayDis.Checked) { '1' } else { '0' })
  $sec['RequirePin'] = $(if ($chkPin.Checked) { '1' } else { '0' })
  $sec['HidePin'] = $(if ($chkHidePin.Checked) { '1' } else { '0' })

  Write-IniMap $AirPlayIni $map
  Add-Log ('接收端設定已儲存：' + $name + '／' + $(if ($rMatch.Checked) { '跟隨主螢幕' } else { "$($tbW.Text)x$($tbH.Text)" }))
  if (Get-Process AirPlayServer -ErrorAction SilentlyContinue) {
    Add-Log '接收端正在執行：按「停止接收端」再啟動才會套用新設定'
  }
}

$btnIosCfg.Add_Click({
  try { Show-IosSettings } catch {
    Add-Log ('接收端設定視窗錯誤：' + $_.Exception.Message)
    Add-Content -LiteralPath (Join-Path $LogDir 'gui-err.log') -Value ((Get-Date -Format 'HH:mm:ss') + ' ' + $_.Exception.Message + ' @ ' + $_.InvocationInfo.PositionMessage) -Encoding UTF8
  }
})

$chkOnTop.Add_CheckedChanged({
  $on = $chkOnTop.Checked
  if ($on) { $settings.OnTop = '1' } else { $settings.OnTop = '0' }
  Save-Settings
  $n = Set-TopMostAll $on
  if ($on) { Add-Log "置頂：開（已套用到 $n 個視窗）" } else { Add-Log "置頂：關（已套用到 $n 個視窗）" }
})

$chkNewDisp.Add_CheckedChanged({
  $cmbNewDisp.Enabled = $chkNewDisp.Checked
  $txtNdApp.Enabled = $chkNewDisp.Checked
  if ($chkNewDisp.Checked) { $settings.NewDisplay = '1' } else { $settings.NewDisplay = '0' }
  Save-Settings
  if ($chkNewDisp.Checked) {
    Add-Log ('虛擬螢幕：開（' + [string]$cmbNewDisp.Text + '）')
    if ($txtNdApp.Items.Count -eq 0) { Update-AppList }
    if (-not $txtNdApp.Text.Trim()) { Add-Log '提醒：虛擬螢幕本身只有桌布，請在右邊下拉挑一個 App，否則畫面是空白的' }
  } else { Add-Log '虛擬螢幕：關（回到手機原畫面）' }
})

$txtNdApp.Add_TextUpdate({
  if ($script:appListBusy) { return }
  $t = $txtNdApp.Text.Trim()
  if ($script:appPick -and $script:appPick.ContainsKey($t)) { $settings.NewDisplayApp = $script:appPick[$t] }
  elseif ($t) { $settings.NewDisplayApp = $t }
  Save-Settings
})

$txtNdApp.Add_SelectedIndexChanged({
  if ($script:appListBusy) { return }
  $t = $txtNdApp.Text.Trim()
  if ($script:appPick -and $script:appPick.ContainsKey($t)) { $settings.NewDisplayApp = $script:appPick[$t] }
  elseif ($t) { $settings.NewDisplayApp = $t }
  Save-Settings
})

$txtNdApp.Add_DropDown({
  if ($txtNdApp.Items.Count -eq 0) { Update-AppList }
})

$cmbNewDisp.Add_SelectedIndexChanged({
  if ($script:ndBusy) { return }
  if (-not $chkNewDisp.Checked) { return }
  $v = ([string]$cmbNewDisp.Text) -replace '（.*$', ''
  $v = $v -replace '\s', ''
  if ($v) { $settings.NewDisplaySize = $v; Save-Settings }
})

$cmbNewDisp.Add_TextUpdate({
  if ($script:ndBusy) { return }
  # 手打的解析度：格式對就即時記住（離開焦點時 SelectedIndexChanged 不一定會觸發）
  $v = ([string]$cmbNewDisp.Text) -replace '（.*$', ''
  $v = $v -replace '\s', ''
  if ($v -match '^[0-9]{2,5}x[0-9]{2,5}(/[0-9]{1,4})?$') {
    $settings.NewDisplaySize = $v
    Save-Settings
  }
})


# 把「比例」套用到尺寸：保留目前的高，換算出寬（21:9 這種也接受）

$chkBorderless.Add_CheckedChanged({
  if ($chkBorderless.Checked) { $settings.Borderless = '1' } else { $settings.Borderless = '0' }
  Save-Settings
  if ($chkBorderless.Checked) {
    if ($script:moveOk) {
      # 點擊攔截只在無邊框模式需要（要 Alt+左鍵拖曳鏡像），取消勾選就把它關掉，免得以後 Alt+左鍵不能點東西。
      if ($script:guardOk) {
        try { [void][Dsh.InputGuard]::Start() } catch { }
      }
      Add-Log '無邊框：Alt+拖曳＝移動視窗、Alt+Ctrl+拖曳＝縮放、Alt+Ctrl+↑↓←→＝用鍵盤改大小（虛擬螢幕建議用這個）、Alt+F 鋪滿所在螢幕'
      if ($script:guardOk) { Trace 'guard on' }
      elseif ($script:guardErr) { Add-Log ('無邊框：點擊攔截沒起來（' + $script:guardErr + '），拖曳時可能會點到畫面') }
      Start-MoveWatcher
    } else {
      Add-Log ('無邊框：拖曳功能沒起來（' + $script:moveErr + '）')
    }
  } else {
    if ($script:guardOk) { try { [Dsh.InputGuard]::Stop() } catch { } }
  }
})

$chkFullscreen.Add_CheckedChanged({
  $cmbMon.Enabled = $chkFullscreen.Checked
  if ($script:modeBusy) { return }
  $settings.Fullscreen = $(if ($chkFullscreen.Checked) { '1' } else { '0' })
  Save-Settings
})

$cmbMon.Add_SelectedIndexChanged({
  if (-not $chkFullscreen.Checked) { return }
  $settings.FullscreenMonitor = [string]$cmbMon.SelectedIndex
  Save-Settings
})

$chkIosMin.Add_CheckedChanged({
  if ($script:modeBusy) { return }
  $settings.IosMin = $(if ($chkIosMin.Checked) { '1' } else { '0' })
  Save-Settings
})

$chkRecord.Add_CheckedChanged({
  if ($script:modeBusy) { return }
  $settings.Record = $(if ($chkRecord.Checked) { '1' } else { '0' })
  Save-Settings
})

$txtRec.Add_TextChanged({
  if ($script:modeBusy) { return }
  $settings.RecordPath = $txtRec.Text.Trim()
  Save-Settings
})

$btnRecBrowse.Add_Click({
  $dlg = New-Object System.Windows.Forms.SaveFileDialog
  $dlg.Title = '選擇錄影存檔位置'
  $dlg.Filter = 'MP4 影片|*.mp4|MKV 影片|*.mkv|所有檔案|*.*'
  $cur = $txtRec.Text.Trim()
  try {
    if ($cur) {
      $dir = Split-Path $cur -Parent
      if ($dir -and (Test-Path $dir)) { $dlg.InitialDirectory = $dir }
      $dlg.FileName = Split-Path $cur -Leaf
    }
  } catch { }
  if ($dlg.ShowDialog($form) -eq 'OK') {
    $txtRec.Text = $dlg.FileName
    $settings.RecordPath = $dlg.FileName
    Save-Settings
    Add-Log ('錄影位置：' + $dlg.FileName)
  }
  $dlg.Dispose()
})

# ── 模式預設集 ───────────────────────────────────────
# 手動改任何一個受管的控制項時，模式自動跳回「自訂」，免得下拉顯示的模式和實際參數不一致。
$script:modeBusy = $false

function Set-ModeCustom {
  if ($script:modeBusy) { return }
  if ($cmbMode.SelectedIndex -eq 0) { return }
  $script:modeBusy = $true
  try { $cmbMode.SelectedIndex = 0 } finally { $script:modeBusy = $false }
  $settings.Mode = '0'
  Save-Settings
}

foreach ($c in @($rbSizeRaw, $rbSize1920, $rbSize1080, $rbSize720,
    $rbFpsRaw, $rbFps120, $rbFps60, $rbFps30,
    $rbBr16, $rbBr8, $rbBr4, $rbBr2,
    $chkAwake, $chkOnTop, $chkScreenOff, $chkNoControl, $chkRecordOnly, $chkBorderless, $chkRecord)) {
  $c.Add_CheckedChanged({ Set-ModeCustom })
}

$cmbAudio.Add_SelectedIndexChanged({
  if ($script:modeBusy) { return }
  $settings.Audio = [string]$cmbAudio.SelectedIndex
  Save-Settings
  Set-ModeCustom
})

$chkClipboard.Add_CheckedChanged({
  if ($script:modeBusy) { return }
  if ($chkClipboard.Checked) { $settings.Clipboard = '1' } else { $settings.Clipboard = '0' }
  Save-Settings
})

$chkMultiAll.Add_CheckedChanged({
  if ($script:modeBusy) { return }
  if ($chkMultiAll.Checked) { $settings.MultiAll = '1' } else { $settings.MultiAll = '0' }
  Save-Settings
})

# 解析度／幀率／位元率也要存下來，不然重開後下拉寫著「看劇」、實際卻是預設值，對不上。
function Save-VideoChoices {
  $settings.Size = Get-Choice @($rbSizeRaw, $rbSize1920, $rbSize1080, $rbSize720)
  $settings.Fps = Get-Choice @($rbFpsRaw, $rbFps120, $rbFps60, $rbFps30)
  $settings.Br = Get-Choice @($rbBr16, $rbBr8, $rbBr4, $rbBr2)
  Save-Settings
}

foreach ($c in @($rbSizeRaw, $rbSize1920, $rbSize1080, $rbSize720,
    $rbFpsRaw, $rbFps120, $rbFps60, $rbFps30,
    $rbBr16, $rbBr8, $rbBr4, $rbBr2)) {
  $c.Add_CheckedChanged({ Save-VideoChoices })
}

function Apply-Mode($name) {
  $script:modeBusy = $true
  try {
    switch ($name) {
      '看劇（虛擬螢幕）' {
        $rbSizeRaw.Checked = $true
        $rbFps60.Checked = $true
        $rbBr8.Checked = $true
        $chkNewDisp.Checked = $true
        $cmbNewDisp.Text = '2560x1440（16:9）'
        $chkAwake.Checked = $true
        $chkOnTop.Checked = $true
        $chkScreenOff.Checked = $false
        $cmbAudio.SelectedIndex = 1
        $chkNoControl.Checked = $false
        $chkRecordOnly.Checked = $false
        $chkBorderless.Checked = $true
        $chkRecord.Checked = $false
      }
      '玩遊戲' {
        $chkNewDisp.Checked = $false
        $rbSizeRaw.Checked = $true
        $rbFps120.Checked = $true
        $rbBr16.Checked = $true
        $chkAwake.Checked = $true
        $chkOnTop.Checked = $false
        $chkScreenOff.Checked = $true
        $cmbAudio.SelectedIndex = 1
        $chkNoControl.Checked = $false
        $chkRecordOnly.Checked = $false
        $chkBorderless.Checked = $false
        $chkRecord.Checked = $false
      }
      '錄影（純錄影）' {
        $chkNewDisp.Checked = $false
        $rbSize1080.Checked = $true
        $rbFps60.Checked = $true
        $rbBr8.Checked = $true
        $chkAwake.Checked = $true
        $chkOnTop.Checked = $false
        $chkScreenOff.Checked = $true
        $cmbAudio.SelectedIndex = 0
        $chkNoControl.Checked = $false
        $chkRecordOnly.Checked = $true
        $chkBorderless.Checked = $false
        $chkRecord.Checked = $true
      }
      '虛擬攝影機（手機鏡頭）' {
        # 相機模式不吃 --new-display/--max-size，改用 --camera-size/--camera-fps
        $chkNewDisp.Checked = $false
        $rbSizeRaw.Checked = $true
        $rbFps30.Checked = $true
        $rbBr8.Checked = $true
        $chkAwake.Checked = $true
        $chkOnTop.Checked = $true
        $chkScreenOff.Checked = $false
        $cmbAudio.SelectedIndex = 0
        $chkNoControl.Checked = $true
        $chkRecordOnly.Checked = $false
        $chkBorderless.Checked = $true
        $chkRecord.Checked = $false
      }
    }
  } finally {
    $script:modeBusy = $false
  }
  Add-Log ('模式：' + $name + '（' + (Get-ModeSummary) + '）')
}

# 給記錄框用的一行摘要
function Get-ModeSummary {
  $fpsTxt = Get-Choice @($rbFpsRaw, $rbFps120, $rbFps60, $rbFps30)
  if ($fpsTxt -eq '不限') { $fpsTxt = '不限幀率' }
  $brTxt = Get-Choice @($rbBr16, $rbBr8, $rbBr4, $rbBr2)
  if ($cmbMode.SelectedIndex -eq 4) { $srcTxt = '鏡頭' }
  elseif ($chkNewDisp.Checked) { $srcTxt = '虛擬螢幕 ' + [string]$cmbNewDisp.Text }
  else { $srcTxt = '手機原畫面' }
  if ($chkRecordOnly.Checked) { $winTxt = '不開視窗（純錄影）' }
  elseif ($chkOnTop.Checked) { $winTxt = '視窗置頂' }
  else { $winTxt = '一般視窗' }
  $aud = @('音訊關閉', '音訊電腦出聲', '音訊兩邊出聲', '音訊麥克風')[[Math]::Max(0, [Math]::Min(3, $cmbAudio.SelectedIndex))]
  return ('{0}、{1}、{2}、{3}、{4}' -f $srcTxt, $fpsTxt, $brTxt, $winTxt, $aud)
}

$cmbMode.Add_SelectedIndexChanged({
  if ($script:modeBusy) { return }
  $settings.Mode = [string]$cmbMode.SelectedIndex
  Save-Settings
  if ($cmbMode.SelectedIndex -le 0) { return }
  Apply-Mode ([string]$cmbMode.SelectedItem)
})

# ── 記住鏡像視窗位置 ─────────────────────────────────
# 只記位置（--window-x/--window-y）；大小交給 scrcpy 依影片比例算，免得跟 --max-size 打架。
function Save-MirrorPos {
  if (-not $script:moveOk) { return }
  try {
    $h = [Dsh.MoveAssist]::FindMirrorWindow()
    if ($h -eq [IntPtr]::Zero) { return }
    if (-not [Dsh.MoveAssist]::Alive($h)) { return }
    if ([Dsh.MoveAssist]::LooksFullscreen($h)) { return }
    $px = [Dsh.MoveAssist]::ClientX($h)
    $py = [Dsh.MoveAssist]::ClientY($h)
    $settings.WinX = [string]$px
    $settings.WinY = [string]$py
    Save-Settings
    Trace ('記住視窗位置 ' + $px + ',' + $py)
  } catch { }
}

$form.Add_Shown({
  # 從 .vbs 以隱藏狀態啟動子行程時，明確還原視窗正常顯示並取得焦點
  $form.WindowState = [System.Windows.Forms.FormWindowState]::Normal
  $form.ShowInTaskbar = $true
  $form.Activate()
  Add-Log 'scrcpy 啟動器就緒'
  Set-WindowAppId $form.Handle
  Apply-Look
  $script:modeBusy = $true
  try {
    if ([string]$settings.OnTop -eq '1') { $chkOnTop.Checked = $true }
    if ([string]$settings.IosMin -eq '0') { $chkIosMin.Checked = $false }
    if ([string]$settings.RecordPath) { $txtRec.Text = [string]$settings.RecordPath }
    if ([string]$settings.Record -eq '1') { $chkRecord.Checked = $true }
  } finally {
    $script:modeBusy = $false
  }
  $script:ndBusy = $true
  $ndSize = [string]$settings.NewDisplaySize
  $ndHit = $false
  for ($i = 0; $i -lt $cmbNewDisp.Items.Count; $i++) {
    if (([string]$cmbNewDisp.Items[$i]) -like ($ndSize + '*')) { $cmbNewDisp.SelectedIndex = $i; $ndHit = $true; break }
  }
  if (-not $ndHit -and $ndSize) { $cmbNewDisp.Text = $ndSize }
  $script:ndBusy = $false
  $savedApp = [string]$settings.NewDisplayApp
  $script:appListBusy = $true
  if ($savedApp -and $script:appLabels -and $script:appLabels.ContainsKey($savedApp)) {
    $txtNdApp.Text = [string]$script:appLabels[$savedApp]
  } else {
    $txtNdApp.Text = $savedApp
  }
  $script:appListBusy = $false
  if ([string]$settings.NewDisplay -eq '1') { $chkNewDisp.Checked = $true }
  $mi = 0
  [void][int]::TryParse([string]$settings.FullscreenMonitor, [ref]$mi)
  if ($mi -ge 0 -and $mi -lt $cmbMon.Items.Count) { $cmbMon.SelectedIndex = $mi }
  $script:modeBusy = $true
  try {
    if ([string]$settings.Fullscreen -eq '1') { $chkFullscreen.Checked = $true }
    $cmbMon.Enabled = $chkFullscreen.Checked
    if ([string]$settings.Borderless -eq '1') { $chkBorderless.Checked = $true }
  } finally {
    $script:modeBusy = $false
  }
  if ($chkBorderless.Checked -and $script:guardOk) { try { [void][Dsh.InputGuard]::Start() } catch { } }
  # 還原上次的解析度／幀率／位元率（還原期間不要觸發「模式跳回自訂」）
  $script:modeBusy = $true
  try {
    foreach ($pair in @(
        @($settings.Size, @($rbSizeRaw, $rbSize1920, $rbSize1080, $rbSize720)),
        @($settings.Fps, @($rbFpsRaw, $rbFps120, $rbFps60, $rbFps30)),
        @($settings.Br, @($rbBr16, $rbBr8, $rbBr4, $rbBr2)))) {
      $want = [string]$pair[0]
      if (-not $want) { continue }
      foreach ($r in $pair[1]) { if ([string]$r.Text -eq $want) { $r.Checked = $true; break } }
    }
  } finally {
    $script:modeBusy = $false
  }
  $mIdx = 0
  [void][int]::TryParse([string]$settings.Mode, [ref]$mIdx)
  if ($mIdx -gt 0 -and $mIdx -lt $cmbMode.Items.Count) {
    $script:modeBusy = $true
    try { $cmbMode.SelectedIndex = $mIdx } finally { $script:modeBusy = $false }
  }
  # 音訊／剪貼簿／多裝置
  $script:modeBusy = $true
  try {
    $ai = 1
    [void][int]::TryParse([string]$settings.Audio, [ref]$ai)
    if ($ai -lt 0 -or $ai -gt 3) { $ai = 1 }
    $cmbAudio.SelectedIndex = $ai
    if ([string]$settings.Clipboard -eq '0') { $chkClipboard.Checked = $false }
    if ([string]$settings.MultiAll -eq '1') { $chkMultiAll.Checked = $true }
  } finally {
    $script:modeBusy = $false
  }
  if (-not (Test-Path $ScrcpyExe)) { Add-Log "找不到 scrcpy：$ScrcpyExe"; return }
  Get-Devices
  if ($chkNewDisp.Checked -and $txtNdApp.Items.Count -eq 0) { Update-AppList }
  if ($script:moveOk) { Start-MoveWatcher }
})

$form.Add_ResizeEnd({
  if ([string]$settings.Theme -eq 'image') { Apply-Look }
})

$form.Add_FormClosing({
  Save-MirrorPos
  Stop-CamWatch
  foreach ($tm in @($script:tMove, $script:camTimer, $script:jobTimer, $script:wifiTimer, $script:tErr, $script:tTop)) {
    if ($tm) { try { $tm.Stop(); $tm.Dispose() } catch { } }
  }
  if ($script:guardOk) { try { [Dsh.InputGuard]::Stop() } catch { } }
  Clear-FrostCache
  if ($script:bgBmp) { try { $script:bgBmp.Dispose() } catch { } }
  if ($script:uiTip) { try { $script:uiTip.Dispose() } catch { } }
  if ($script:guiMutex) { try { $script:guiMutex.ReleaseMutex(); $script:guiMutex.Dispose() } catch { } }
})

[void]$form.ShowDialog()
