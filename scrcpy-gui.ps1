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

# scrcpy 路徑：優先用本資料夾裡的 scrcpy-win64\，其次找常見位置，最後找 PATH。
$ScrcpyDir = ''
$cands = @(
  (Join-Path $PSScriptRoot 'scrcpy-win64'),
  (Join-Path $PSScriptRoot 'scrcpy'),
  (Join-Path $PSScriptRoot 'scrcpy-win64-v5.0.1'),
  (Join-Path $env:LOCALAPPDATA 'scrcpy'),
  (Join-Path $env:USERPROFILE 'Tools\scrcpy-win64-v5.0.1'),
  'C:\Tools\scrcpy'
)
foreach ($d in $cands) { if (Test-Path (Join-Path $d 'scrcpy.exe')) { $ScrcpyDir = $d; break } }
if (-not $ScrcpyDir) { $ScrcpyDir = $PSScriptRoot }
$ScrcpyExe = Join-Path $ScrcpyDir 'scrcpy.exe'
$AdbExe    = Join-Path $ScrcpyDir 'adb.exe'
$SettingsFile = Join-Path $PSScriptRoot 'settings.json'

$settings = [ordered]@{ Theme = 'light'; Color = '#FFF7FAFF'; Image = ''; OnTop = '0'; NewDisplay = '0'; NewDisplaySize = '1920x1080'; NewDisplayApp = ''; FullscreenMonitor = '0'; Borderless = '0' }
if (Test-Path $SettingsFile) {
  try {
    $loaded = Get-Content $SettingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($k in @('Theme', 'Color', 'Image', 'OnTop', 'NewDisplay', 'NewDisplaySize', 'NewDisplayApp', 'FullscreenMonitor', 'Borderless')) {
      if ($null -ne $loaded.$k -and "$($loaded.$k)" -ne '') { $settings[$k] = "$($loaded.$k)" }
    }
  } catch { }
}

$script:frost = @{}
$script:bgKey = ''
$script:appListBusy = $false
$script:bgBmp = $null

# App 中文名稱對照表（build_app_labels.py 產生：套件名 -> 顯示名稱）
$script:appLabels = @{}
$script:appPick = @{}
$appLabelFile = Join-Path $PSScriptRoot 'app-labels.json'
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
  $dll = Join-Path $PSScriptRoot 'winid.dll'
  # 從位元組載入：Add-Type -Path 會被 .NET 當成「網路來源組件」而拒絕（0x80131515）
  [void][Reflection.Assembly]::Load([IO.File]::ReadAllBytes($dll))
  [void][WinAppId]::SetCurrentProcessExplicitAppUserModelID($AppId)
} catch {
  try { "[$(Get-Date -Format HH:mm:ss)] LOAD ERR $($_.Exception.Message)" | Add-Content (Join-Path $PSScriptRoot 'aumid.log') } catch { }
}

# 把 AUMID 掛到視窗本身，工作列才會去撿「開始功能表裡同 AUMID 捷徑」的圖示
function Set-WindowAppId($hwnd) {
  try { [void][WinAppId]::Set([IntPtr]$hwnd, $AppId) } catch {
    try { "[$(Get-Date -Format HH:mm:ss)] ERR $($_.Exception.Message)" | Add-Content (Join-Path $PSScriptRoot 'aumid.log') } catch { }
  }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = '手機鏡像 — scrcpy 啟動器'
$form.Size = New-Object System.Drawing.Size(600, 1026)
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

# 視窗圖示（標題列 / 工作列 / Alt-Tab）：放一個 bigfish.ico 在腳本旁邊就會自動套用
$IconFile = Join-Path $PSScriptRoot 'bigfish.ico'
if (Test-Path $IconFile) {
  try { $form.Icon = New-Object System.Drawing.Icon($IconFile) } catch { }
}

# 無邊框視窗的「Alt+左鍵拖曳移動」：Windows 沒有內建這個手勢。
# 做法是 GUI 自己用計時器輪詢游標與按鍵（不用全域勾子，避免有些機器上勾子收不到事件）。
$script:moveOk = $false
try {
  $csPath = Join-Path $PSScriptRoot 'MoveAssist.cs'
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
  $guardPath = Join-Path $PSScriptRoot 'InputGuard.cs'
  if (Test-Path $guardPath) {
    if (-not ('Dsh.InputGuard' -as [type])) {
      Add-Type -TypeDefinition ([IO.File]::ReadAllText($guardPath)) -ReferencedAssemblies 'System.Windows.Forms', 'System.Drawing'
    }
    # 低階滑鼠勾子預設不啟用：吞事件會凍結游標（實測），改用「邊框把手」拖曳。
    $script:guardOk = $false
  }
} catch {
  $script:guardErr = $_.Exception.Message
}

# 低階滑鼠勾子只當「實驗選項」：它會吞掉 Alt+左鍵，跟下面的輪詢拖曳同時跑會互相搶，
# 實測會變成兩邊各搬一半、看起來像拖不動。預設關閉，要試勾子才設 SCRCPY_GUI_HOOK=1。
$script:dragOk = $false
try {
  $hookPath = Join-Path $PSScriptRoot 'DragMove.cs'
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

# 「Alt+左鍵拖曳移動鏡像視窗」：用計時器輪詢游標，不依賴全域滑鼠勾子。
function Trace($m) {
  try { ('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss.fff'), $m) | Add-Content -Path (Join-Path $PSScriptRoot 'move.log') } catch { }
}

# 「Alt+左鍵拖曳移動鏡像視窗」：用計時器輪詢游標，不依賴全域滑鼠勾子。
function Start-MoveWatcher {
  if ($script:tMove) { $script:tMove.Start(); return }
  Trace 'watcher: start'
  $script:tMove = New-Object System.Windows.Forms.Timer
  $script:tMove.Interval = 25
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
        $nw = [Dsh.MoveAssist]::FindMirrorWindow()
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
              $script:maEdge = [Dsh.MoveAssist]::EdgeAt($h, $cx, $cy, 16)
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
              $inTop = (($cy - $script:maStartY) -le 32)
              if ($script:maEdge -eq 0 -and -not $inTop) {
                # 內容區域：不拖曳、也不攔截，點擊照樣送給手機
                $script:maActive = $false
                if ($script:maHintAt -eq [datetime]::MinValue -or ((Get-Date) - $script:maHintAt).TotalSeconds -gt 6) {
                  $script:maHintAt = Get-Date
                  Add-Log '移動：請從邊框（16px）或頂端（28px）拖，內容區域不拖曳、點擊照常給手機'
                  Trace 'move skipped (content area)'
                }
              } elseif ($script:maEdge -eq 0) {
                $m = '移動：開始拖曳，視窗 ' + [Dsh.MoveAssist]::Rect($h)
              } else {
                $m = '調整大小：抓住邊緣 ' + $script:maEdge + '，視窗 ' + [Dsh.MoveAssist]::Rect($h)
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
$gDevice.Size = New-Object System.Drawing.Size(560, 68)

$cmbDevice = New-Object System.Windows.Forms.ComboBox
$cmbDevice.Location = New-Object System.Drawing.Point(12, 26)
$cmbDevice.Size = New-Object System.Drawing.Size(420, 26)
$cmbDevice.DropDownStyle = 'DropDownList'

$btnRefresh = New-Object System.Windows.Forms.Button
$btnRefresh.Text = '重新整理'
$btnRefresh.Location = New-Object System.Drawing.Point(444, 24)
$btnRefresh.Size = New-Object System.Drawing.Size(104, 30)

$gDevice.Controls.AddRange(@($cmbDevice, $btnRefresh))

# ── 畫面 ─────────────────────────────────────────────
$gVideo = New-Object System.Windows.Forms.GroupBox
$gVideo.Text = '畫面'
$gVideo.Location = New-Object System.Drawing.Point(12, 82)
$gVideo.Size = New-Object System.Drawing.Size(560, 184)

# 每一列都用一個透明 Panel 包起來：WinForms 的單選鈕只認「同一個父容器」為一組，
# 全部塞進 $gVideo 會被當成同一組 —— 點一列，其他列的選擇就被清掉。
function New-RadioRow($y) {
  $p = New-Object System.Windows.Forms.Panel
  $p.Location = New-Object System.Drawing.Point(125, $y)
  $p.Size = New-Object System.Drawing.Size(330, 28)
  $p.BackColor = [System.Drawing.Color]::Transparent
  return $p
}

$lblSize = New-Label '解析度上限' 12 24
$rowSize = New-RadioRow 20
$rbSizeRaw  = New-Radio '原始'   5 4 $true
$rbSize1920 = New-Radio '1920'  85 4
$rbSize1080 = New-Radio '1080' 165 4
$rbSize720  = New-Radio '720'  245 4
$rowSize.Controls.AddRange(@($rbSizeRaw, $rbSize1920, $rbSize1080, $rbSize720))

$lblFps = New-Label '幀率上限' 12 54
$rowFps = New-RadioRow 50
$rbFpsRaw = New-Radio '不限'  5 4 $true
$rbFps120 = New-Radio '120'  85 4
$rbFps60  = New-Radio '60'  165 4
$rbFps30  = New-Radio '30'  245 4
$rowFps.Controls.AddRange(@($rbFpsRaw, $rbFps120, $rbFps60, $rbFps30))

$lblBr = New-Label '位元率' 12 84
$rowBr = New-RadioRow 80
$rbBr16 = New-Radio '16M'   5 4
$rbBr8  = New-Radio '8M'   85 4 $true
$rbBr4  = New-Radio '4M'  165 4
$rbBr2  = New-Radio '2M'  245 4
$rowBr.Controls.AddRange(@($rbBr16, $rbBr8, $rbBr4, $rbBr2))

$chkFullscreen = New-Object System.Windows.Forms.CheckBox
$chkFullscreen.Text = '全螢幕顯示'
$chkFullscreen.Location = New-Object System.Drawing.Point(130, 146)
$chkFullscreen.AutoSize = $true

# 全螢幕要落在哪一顆螢幕：scrcpy 沒有「指定螢幕」的參數，
# 但先給一個落在該螢幕內的初始視窗位置，它就會在那一顆上全螢幕。
$cmbMon = New-Object System.Windows.Forms.ComboBox
$cmbMon.Location = New-Object System.Drawing.Point(230, 143)
$cmbMon.Size = New-Object System.Drawing.Size(232, 26)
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

# 16:9 虛擬螢幕（scrcpy --new-display）：另開一個 16:9 的顯示器，滿版不裁切。
$chkNewDisp = New-Object System.Windows.Forms.CheckBox
$chkNewDisp.Text = '16:9 虛擬螢幕'
$chkNewDisp.Location = New-Object System.Drawing.Point(14, 116)
$chkNewDisp.AutoSize = $true

$cmbNewDisp = New-Object System.Windows.Forms.ComboBox
$cmbNewDisp.Location = New-Object System.Drawing.Point(160, 113)
$cmbNewDisp.Size = New-Object System.Drawing.Size(190, 26)
$cmbNewDisp.DropDownStyle = 'DropDownList'
foreach ($it in @('1920x1080（橫）', '1080x1920（直）', '2560x1440（橫）', '1280x720（橫）')) { [void]$cmbNewDisp.Items.Add($it) }
$cmbNewDisp.SelectedIndex = 0
$cmbNewDisp.Enabled = $false

# 虛擬螢幕本身只有桌布，要指定 App 才有畫面；下拉可以挑已安裝 App，也可以直接打套件名。
$txtNdApp = New-Object System.Windows.Forms.ComboBox
$txtNdApp.Location = New-Object System.Drawing.Point(358, 113)
$txtNdApp.Size = New-Object System.Drawing.Size(186, 26)
$txtNdApp.DropDownStyle = 'DropDown'
$txtNdApp.Enabled = $false

$gVideo.Controls.AddRange(@($lblSize, $rowSize,
  $lblFps, $rowFps,
  $lblBr, $rowBr, $chkNewDisp, $cmbNewDisp, $txtNdApp, $chkFullscreen, $cmbMon))

# ── 選項 ─────────────────────────────────────────────
$gOpt = New-Object System.Windows.Forms.GroupBox
$gOpt.Text = '選項'
$gOpt.Location = New-Object System.Drawing.Point(12, 270)
$gOpt.Size = New-Object System.Drawing.Size(560, 136)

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

$chkNoAudio = New-Object System.Windows.Forms.CheckBox
$chkNoAudio.Text = '關閉音訊轉發'
$chkNoAudio.Location = New-Object System.Drawing.Point(300, 24)
$chkNoAudio.AutoSize = $true

$chkNoControl = New-Object System.Windows.Forms.CheckBox
$chkNoControl.Text = '只看不控制（唯讀）'
$chkNoControl.Location = New-Object System.Drawing.Point(300, 52)
$chkNoControl.AutoSize = $true

$chkRecordOnly = New-Object System.Windows.Forms.CheckBox
$chkRecordOnly.Text = '不開視窗（純錄影）'
$chkRecordOnly.Location = New-Object System.Drawing.Point(300, 80)
$chkRecordOnly.AutoSize = $true

# 無邊框：scrcpy --window-borderless，鏡像視窗不會有標題列與邊框（拖曳要靠 Alt+左鍵）。
$chkBorderless = New-Object System.Windows.Forms.CheckBox
$chkBorderless.Text = '無邊框視窗（Alt+拖上緣移動、拖邊緣縮放）'
$chkBorderless.Location = New-Object System.Drawing.Point(14, 108)
$chkBorderless.AutoSize = $true

$gOpt.Controls.AddRange(@($chkAwake, $chkOnTop, $chkScreenOff, $chkNoAudio, $chkNoControl, $chkRecordOnly, $chkBorderless))

# ── 錄影 ─────────────────────────────────────────────
$gRec = New-Object System.Windows.Forms.GroupBox
$gRec.Text = '錄影'
$gRec.Location = New-Object System.Drawing.Point(12, 410)
$gRec.Size = New-Object System.Drawing.Size(560, 62)

$chkRecord = New-Object System.Windows.Forms.CheckBox
$chkRecord.Text = '錄影到'
$chkRecord.Location = New-Object System.Drawing.Point(14, 24)
$chkRecord.AutoSize = $true

$txtRec = New-Object System.Windows.Forms.TextBox
$txtRec.Location = New-Object System.Drawing.Point(90, 22)
$txtRec.Size = New-Object System.Drawing.Size(454, 26)
$txtRec.Text = (Join-Path ([Environment]::GetFolderPath('MyVideos')) 'scrcpy.mp4')

$gRec.Controls.AddRange(@($chkRecord, $txtRec))

# ── 外觀 ─────────────────────────────────────────────
$gLook = New-Object System.Windows.Forms.GroupBox
$gLook.Text = '外觀（背景）'
$gLook.Location = New-Object System.Drawing.Point(12, 478)
$gLook.Size = New-Object System.Drawing.Size(560, 96)

$btnThemeLight = New-Object System.Windows.Forms.Button
$btnThemeLight.Text = '淺色'
$btnThemeLight.Location = New-Object System.Drawing.Point(14, 24)
$btnThemeLight.Size = New-Object System.Drawing.Size(88, 30)

$btnThemeDark = New-Object System.Windows.Forms.Button
$btnThemeDark.Text = '深色'
$btnThemeDark.Location = New-Object System.Drawing.Point(110, 24)
$btnThemeDark.Size = New-Object System.Drawing.Size(88, 30)

$btnThemeColor = New-Object System.Windows.Forms.Button
$btnThemeColor.Text = '選顏色…'
$btnThemeColor.Location = New-Object System.Drawing.Point(206, 24)
$btnThemeColor.Size = New-Object System.Drawing.Size(100, 30)

$btnPickImage = New-Object System.Windows.Forms.Button
$btnPickImage.Text = '選背景圖…'
$btnPickImage.Location = New-Object System.Drawing.Point(14, 58)
$btnPickImage.Size = New-Object System.Drawing.Size(110, 30)

$btnClearImage = New-Object System.Windows.Forms.Button
$btnClearImage.Text = '清除背景圖'
$btnClearImage.Location = New-Object System.Drawing.Point(132, 58)
$btnClearImage.Size = New-Object System.Drawing.Size(110, 30)

$lblLook = New-Object System.Windows.Forms.Label
$lblLook.Text = '目前：淺色'
$lblLook.Location = New-Object System.Drawing.Point(316, 28)
$lblLook.Size = New-Object System.Drawing.Size(228, 52)
$lblLook.TextAlign = 'MiddleLeft'

$gLook.Controls.AddRange(@($btnThemeLight, $btnThemeDark, $btnThemeColor, $btnPickImage, $btnClearImage, $lblLook))

# ── iOS / iPad（AirPlay 接收端）──────────────────────
$AirPlayExe = ''
foreach ($a in @((Join-Path $PSScriptRoot 'AirPlayServer\AirPlayServer.exe'), (Join-Path $env:USERPROFILE 'Tools\AirPlayServer\AirPlayServer.exe'))) {
  if (Test-Path $a) { $AirPlayExe = $a; break }
}

$gIos = New-Object System.Windows.Forms.GroupBox
$gIos.Text = 'iPhone / iPad（AirPlay）'
$gIos.Location = New-Object System.Drawing.Point(12, 582)
$gIos.Size = New-Object System.Drawing.Size(560, 122)

$btnIosStart = New-Object System.Windows.Forms.Button
$btnIosStart.Text = '▶  啟動接收端'
$btnIosStart.Location = New-Object System.Drawing.Point(14, 24)
$btnIosStart.Size = New-Object System.Drawing.Size(150, 30)

$btnIosStop = New-Object System.Windows.Forms.Button
$btnIosStop.Text = '■  停止接收端'
$btnIosStop.Location = New-Object System.Drawing.Point(172, 24)
$btnIosStop.Size = New-Object System.Drawing.Size(150, 30)

$btnIosCfg = New-Object System.Windows.Forms.Button
$btnIosCfg.Text = '接收端設定…'
$btnIosCfg.Location = New-Object System.Drawing.Point(330, 24)
$btnIosCfg.Size = New-Object System.Drawing.Size(150, 30)

$lblIos = New-Object System.Windows.Forms.Label
$lblIos.Location = New-Object System.Drawing.Point(196, 60)
$lblIos.Size = New-Object System.Drawing.Size(240, 24)
$lblIos.TextAlign = 'MiddleLeft'
$lblIos.Text = '未啟動'

$lblIosHint = New-Object System.Windows.Forms.Label
$lblIosHint.Location = New-Object System.Drawing.Point(16, 92)
$lblIosHint.Size = New-Object System.Drawing.Size(534, 20)
$lblIosHint.Text = 'iPad／iPhone：控制中心 → 螢幕鏡像輸出 → 選「AirPlay Receiver」（同一個 WiFi）'
$lblIosHint.Font = New-Object System.Drawing.Font('Microsoft JhengHei UI', 8.5)
$lblIosHint.ForeColor = [System.Drawing.Color]::FromArgb(90, 90, 90)

$chkIosMin = New-Object System.Windows.Forms.CheckBox
$chkIosMin.Text = '接收端最小化啟動'
$chkIosMin.Location = New-Object System.Drawing.Point(16, 33)
$chkIosMin.AutoSize = $true
$chkIosMin.Checked = $true

$gIos.Controls.AddRange(@($btnIosStart, $btnIosStop, $btnIosCfg, $lblIos, $lblIosHint, $chkIosMin))

# ── 按鈕 ─────────────────────────────────────────────
$btnStart = New-Object System.Windows.Forms.Button
$btnStart.Text = '▶  啟動鏡像'
$btnStart.Location = New-Object System.Drawing.Point(12, 714)
$btnStart.Size = New-Object System.Drawing.Size(210, 42)
$btnStart.BackColor = [System.Drawing.Color]::FromArgb(228, 240, 255)
$btnStart.ForeColor = [System.Drawing.Color]::FromArgb(20, 20, 20)

$btnStop = New-Object System.Windows.Forms.Button
$btnStop.Text = '■  停止'
$btnStop.Location = New-Object System.Drawing.Point(232, 714)
$btnStop.Size = New-Object System.Drawing.Size(130, 42)

$btnWifi = New-Object System.Windows.Forms.Button
$btnWifi.Text = '無線連線'
$btnWifi.Location = New-Object System.Drawing.Point(372, 714)
$btnWifi.Size = New-Object System.Drawing.Size(200, 42)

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

    public Color Tint { get; set; }

    public MLog() {
      SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint |
               ControlStyles.OptimizedDoubleBuffer | ControlStyles.SupportsTransparentBackColor |
               ControlStyles.ResizeRedraw, true);
      BackColor = Color.Transparent;
      ForeColor = Color.FromArgb(20, 20, 20);
      Tint = Color.FromArgb(190, 248, 248, 248);
      Font = new Font("Consolas", 9.5f);
    }

    public void AppendText(string s) {
      if (string.IsNullOrEmpty(s)) return;
      foreach (var l in s.Replace("\r\n", "\n").Split('\n')) _lines.Add(l);
      if (_lines.Count > 800) _lines.RemoveRange(0, _lines.Count - 800);
      _scroll = 0;
      Invalidate();
    }

    public void ClearLog() { _lines.Clear(); _scroll = 0; Invalidate(); }

    private int LineHeight { get { return (int)Math.Ceiling(Font.GetHeight()) + 1; } }
    private int VisibleLines { get { return Math.Max(1, (Height - 14) / LineHeight); } }

    protected override void OnMouseWheel(MouseEventArgs e) {
      int maxScroll = Math.Max(0, _lines.Count - VisibleLines);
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

    protected override void OnPaint(PaintEventArgs e) {
      var g = e.Graphics;
      var rect = new Rectangle(0, 0, Width - 1, Height - 1);
      g.SmoothingMode = SmoothingMode.AntiAlias;
      using (var path = RoundRect(rect, 9)) {
        using (var b = new SolidBrush(Tint)) g.FillPath(b, path);
        using (var p = new Pen(Color.FromArgb(110, 255, 255, 255))) g.DrawPath(p, path);
      }
      g.SmoothingMode = SmoothingMode.None;
      int lh = LineHeight;
      int end = _lines.Count - _scroll;
      if (end < 0) end = 0;
      int start = Math.Max(0, end - VisibleLines);
      int y = 7;
      using (var brush = new SolidBrush(ForeColor)) {
        for (int i = start; i < end; i++) {
          g.DrawString(_lines[i], Font, brush, 9, y);
          y += lh;
        }
      }
    }
  }
}
"@

$txtLog = New-Object Dsh.MLog
$txtLog.Location = New-Object System.Drawing.Point(8, 764)
$txtLog.Size = New-Object System.Drawing.Size(566, 196)
$txtLog.BackColor = [System.Drawing.Color]::Transparent

$form.Controls.AddRange(@($gDevice, $gVideo, $gOpt, $gRec, $gLook, $gIos, $btnStart, $btnStop, $btnWifi, $txtLog))
foreach ($c in @($gDevice, $gVideo, $gOpt, $gRec, $gLook, $gIos, $txtLog)) { Enable-DoubleBuffer $c }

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
  $fg = [System.Drawing.Color]::FromArgb(20, 20, 20)
  $panel = [System.Drawing.Color]::FromArgb(128, 255, 255, 255)
  if ($dark) {
    $fg = [System.Drawing.Color]::FromArgb(240, 240, 240)
    $panel = [System.Drawing.Color]::FromArgb(60, 12, 14, 20)
  }
  if (-not $hasImage) { $panel = [System.Drawing.Color]::FromArgb(255, $back.R, $back.G, $back.B) }
  $a = $panel.A / 255.0
  $solid = [System.Drawing.Color]::FromArgb(255,
    [int][Math]::Round($panel.R * $a + $back.R * (1 - $a)),
    [int][Math]::Round($panel.G * $a + $back.G * (1 - $a)),
    [int][Math]::Round($panel.B * $a + $back.B * (1 - $a)))
  $tip = [System.Drawing.Color]::FromArgb(110, 110, 110)
  if ($dark) { $tip = [System.Drawing.Color]::FromArgb(158, 164, 178) }
  return [pscustomobject]@{
    Back = $back; Fore = $fg; Panel = $panel; PanelSolid = $solid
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

function Apply-Look {
  $containers = @($gDevice, $gVideo, $gOpt, $gRec, $gLook, $gIos)
  $t = Get-ThemeInfo
  $imgPath = [string]$settings.Image
  $btnStart.BackColor = [System.Drawing.Color]::FromArgb(228, 240, 255)
  $btnStart.ForeColor = [System.Drawing.Color]::FromArgb(20, 20, 20)
  $lblLook.ForeColor = $t.Fore

  if ($t.HasImage) {
    try {
      # 背景圖快取：只有路徑／尺寸／底色變了才重新縮圖（原本每次套用外觀都重畫一次 600x966）
      $key = '{0}|{1}x{2}|{3}' -f $imgPath, [Math]::Max(200, $form.ClientSize.Width), [Math]::Max(200, $form.ClientSize.Height), $t.Back.ToArgb()
      if ($script:bgKey -ne $key -or -not $script:bgBmp) {
        $script:bgBmp = New-BgImage $imgPath $t.Back
        $script:bgKey = $key
        Clear-FrostCache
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
    # 文字類控制項：底色改成透明
    # 輸入框：WinForms 不支援真透明，取底圖平均色當底色，看起來就像透過去
    # 按鈕：用預先合成的護膜小圖當 BackgroundImage，半透明且不會卡
    $btnTint = [System.Drawing.Color]::FromArgb(165, 14, 18, 26)
    $btnEdge = [System.Drawing.Color]::FromArgb(150, 255, 255, 255)
    if (-not $t.Dark) {
      $btnTint = [System.Drawing.Color]::FromArgb(150, 252, 252, 252)
      $btnEdge = [System.Drawing.Color]::FromArgb(110, 0, 0, 0)
    }
    foreach ($c in $containers) {
      foreach ($k in $c.Controls) {
        if ($k -is [System.Windows.Forms.Label] -or $k -is [System.Windows.Forms.CheckBox] -or $k -is [System.Windows.Forms.RadioButton]) {
          try { $k.BackColor = [System.Drawing.Color]::Transparent } catch { }
        } elseif ($k -is [System.Windows.Forms.TextBox] -or $k -is [System.Windows.Forms.ComboBox]) {
          $kp = $form.PointToClient($k.PointToScreen((New-Object System.Drawing.Point(0, 0))))
          try {
            $ac = Get-AreaColor $kp.X $kp.Y $k.Width $k.Height
            $mix = [System.Drawing.Color]::FromArgb(
              [int](($ac.R + $t.Back.R) / 2), [int](($ac.G + $t.Back.G) / 2), [int](($ac.B + $t.Back.B) / 2))
            $k.BackColor = $mix
            $k.ForeColor = $t.Fore
            if ($k -is [System.Windows.Forms.ComboBox]) { $k.FlatStyle = 'Flat' }
          } catch { }
        } elseif ($k -is [System.Windows.Forms.Button]) {
          $kp = $form.PointToClient($k.PointToScreen((New-Object System.Drawing.Point(0, 0))))
          if ($script:bgBmp) {
            $bk = $script:bgKey + '|btn|' + $kp.X + ',' + $kp.Y + ',' + $k.Width + ',' + $k.Height + '|' + $btnTint.ToArgb()
            if (-not $script:frost.ContainsKey($bk)) {
              $br = New-Object System.Drawing.Rectangle($kp.X, $kp.Y, $k.Width, $k.Height)
              $script:frost[$bk] = New-FrostCrop $script:bgBmp $br $btnTint
            }
            $k.BackgroundImage = $script:frost[$bk]
            $k.BackgroundImageLayout = 'Stretch'
            $k.FlatStyle = 'Flat'
            $k.UseVisualStyleBackColor = $false
            $k.FlatAppearance.BorderSize = 1
            $k.FlatAppearance.BorderColor = $btnEdge
            $k.BackColor = $t.PanelSolid
            $k.ForeColor = $t.Fore
          }
        }
      }
    }
    $logTint = [System.Drawing.Color]::FromArgb(205, 250, 250, 250)
    $txtLog.ForeColor = [System.Drawing.Color]::FromArgb(20, 20, 20)
    if ($t.Dark) {
      $logTint = [System.Drawing.Color]::FromArgb(130, 14, 16, 22)
      $txtLog.ForeColor = [System.Drawing.Color]::FromArgb(230, 230, 230)
    }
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
  # 切回純色主題時，把子控制項上残留的製作圖片清掉，否則會卡在格子裡。
  foreach ($c in $containers) {
    foreach ($k in $c.Controls) {
      if ($k -is [System.Windows.Forms.Button]) {
        try {
          $k.BackgroundImage = $null
          $k.FlatStyle = 'Standard'
          $k.UseVisualStyleBackColor = $true
          $k.BackColor = [System.Drawing.Color]::FromArgb(240, 240, 240)
          if ($t.Dark) { $k.BackColor = [System.Drawing.Color]::FromArgb(60, 64, 74); $k.ForeColor = $t.Fore } else { $k.ForeColor = [System.Drawing.Color]::FromArgb(20, 20, 20) }
        } catch { }
      } elseif ($k -is [System.Windows.Forms.TextBox] -or $k -is [System.Windows.Forms.ComboBox]) {
        try {
          $k.BackgroundImage = $null
          $k.BackColor = $t.Back
          $k.ForeColor = $t.Fore
        } catch { }
      }
    }
  }
  if ($t.Dark) {
    $txtLog.Tint = [System.Drawing.Color]::FromArgb(185, 34, 38, 46)
    $txtLog.ForeColor = [System.Drawing.Color]::FromArgb(228, 228, 228)
  } else {
    $txtLog.Tint = [System.Drawing.Color]::FromArgb(185, 250, 250, 250)
    $txtLog.ForeColor = [System.Drawing.Color]::FromArgb(20, 20, 20)
  }
  $label = '自訂顏色'
  if ([string]$settings.Theme -eq 'light') { $label = '淺色' }
  if ([string]$settings.Theme -eq 'dark') { $label = '深色' }
  $lblLook.ForeColor = $t.Fore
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

$btnStart.Add_Click({
  $serial = Get-Serial
  if (-not $serial) { Add-Log '沒有可用裝置：先插好 USB，並在手機上允許 USB 偵錯'; return }

  $scrcpyArgs = @('-s', $serial)

  $size = Get-Choice @($rbSizeRaw, $rbSize1920, $rbSize1080, $rbSize720)
  if ($chkNewDisp.Checked) {
    # 虛擬螢幕已經是指定尺寸，再套 --max-size 只會被二次縮小，所以跳過
    $nd = ([string]$cmbNewDisp.SelectedItem) -replace '（.*$', ''
    $scrcpyArgs += "--new-display=$nd"
    $ndApp = $txtNdApp.Text.Trim()
    # 清單顯示中文名稱，這裡換回套件名丟給 scrcpy
    if ($script:appPick -and $script:appPick.ContainsKey($ndApp)) { $ndApp = $script:appPick[$ndApp] }
    elseif ($ndApp -match '[（(]([A-Za-z0-9_.]+)[）)]\s*$') { $ndApp = $Matches[1] }
    if ($ndApp -and $chkNoControl.Checked) {
      # scrcpy 會直接拒絕：ERROR: Cannot start an Android app if control is disabled
      Add-Log '提醒：「只看不控制」不能指定 App（scrcpy 會拒絕啟動），已忽略 App'
      $ndApp = ''
    }
    if ($ndApp) { $scrcpyArgs += "--start-app=$ndApp" }
  } elseif ($size -and $size -ne '原始') { $scrcpyArgs += "--max-size=$size" }

  $fps = Get-Choice @($rbFpsRaw, $rbFps120, $rbFps60, $rbFps30)
  if ($fps -and $fps -ne '不限') { $scrcpyArgs += "--max-fps=$fps" }

  $br = Get-Choice @($rbBr16, $rbBr8, $rbBr4, $rbBr2)
  if ($br) { $scrcpyArgs += "--video-bit-rate=$br" }

  if ($chkAwake.Checked)      { $scrcpyArgs += '--stay-awake' }
  if ($chkOnTop.Checked)      { $scrcpyArgs += '--always-on-top' }
  if ($chkScreenOff.Checked)  { $scrcpyArgs += '--turn-screen-off' }
  if ($chkNoAudio.Checked)    { $scrcpyArgs += '--no-audio' }
  if ($chkNoControl.Checked)  { $scrcpyArgs += '--no-control' }
  if ($chkRecordOnly.Checked) { $scrcpyArgs += '--no-window' }
  if ($chkBorderless.Checked) { $scrcpyArgs += '--window-borderless' }
  # 無邊框時把 scrcpy 的快捷鍵修飾鍵改成「只用 Win 鍵」，
  # 這樣 Alt+F 就完全由啟動器處理（Alt+F 鋪滿螢幕／再按還原），不會和 scrcpy 自己的全螢幕互搶。
  if ($chkBorderless.Checked) { $scrcpyArgs += '--shortcut-mod=lsuper' }
  if ($chkFullscreen.Checked) {
    # scrcpy 沒得直接指定螢幕，改成先把視窗丟到目標螢幕內再要求全螢幕
    $mi = 0
    [void][int]::TryParse([string]$settings.FullscreenMonitor, [ref]$mi)
    $scrAll2 = [System.Windows.Forms.Screen]::AllScreens
    if ($mi -lt 0 -or $mi -ge $scrAll2.Count) { $mi = 0 }
    $sb = $scrAll2[$mi].Bounds
    $px = $sb.X + [Math]::Min(80, [int]($sb.Width / 2))
    $py = $sb.Y + [Math]::Min(80, [int]($sb.Height / 2))
    $scrcpyArgs += ("--window-x=$px")
    $scrcpyArgs += ("--window-y=$py")
    $scrcpyArgs += '--fullscreen'
  }
  if ($chkRecord.Checked -and $txtRec.Text.Trim()) {
    $scrcpyArgs += ('--record="{0}"' -f $txtRec.Text.Trim())
  }

  Add-Log ('啟動：' + ($scrcpyArgs -join ' '))
  try {
    $script:outLog = Join-Path $PSScriptRoot 'scrcpy-out.log'
    $script:errLog = Join-Path $PSScriptRoot 'scrcpy-err.log'
    Start-Process -FilePath $ScrcpyExe -ArgumentList $scrcpyArgs -WorkingDirectory $ScrcpyDir `
      -WindowStyle Hidden -RedirectStandardOutput $outLog -RedirectStandardError $errLog
    Add-Log '（主控台隱藏，輸出寫到 scrcpy-err.log）'
    $script:tErr = New-Object System.Windows.Forms.Timer
    $script:tErr.Interval = 4500
    $script:tErr.Add_Tick({
      $script:tErr.Stop()
      if (Test-Path $script:errLog) {
        $bad = @(Get-Content $script:errLog -Tail 40 -ErrorAction SilentlyContinue | Where-Object { $_ -match 'ERROR|WARN|failed|could not' })
        foreach ($b in ($bad | Select-Object -Last 4)) { Add-Log ('[scrcpy] ' + $b.Trim()) }
      }
      $script:tErr.Dispose()
    })
    $script:tErr.Start()
    Add-Log '已送出啟動指令'
    if ($chkOnTop.Checked) {
      $script:tTop = New-Object System.Windows.Forms.Timer
      $script:tTop.Interval = 1800
      $script:tTop.Add_Tick({
        $script:tTop.Stop()
        if ($chkOnTop.Checked) { Add-Log ('置頂已套用：' + (Set-TopMostAll $true) + ' 個視窗') }
        $script:tTop.Dispose()
      })
      $script:tTop.Start()
    }
  } catch {
    Add-Log ('啟動失敗：' + $_.Exception.Message)
  }
})

$btnStop.Add_Click({
  $procs = Get-Process scrcpy -ErrorAction SilentlyContinue
  if ($procs) {
    $n = @($procs).Count
    $procs | Stop-Process -Force
    Add-Log "已停止 $n 個鏡像視窗"
  } else {
    Add-Log '目前沒有在跑的鏡像'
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
$btnWifi.Add_Click({
  $serial = Get-Serial
  if (-not $serial) { Add-Log '先插線連上裝置（或先按「重新整理」抓到無線裝置），才能切無線'; return }
  if ($script:wifiPs) { Add-Log '上一個無線切換還在進行，請稍等'; return }
  if ($serial -match '^\d+\.\d+\.\d+\.\d+:\d+$') {
    Add-Log "選到的已經是無線位址：$serial"
    $o = ((& $AdbExe connect $serial 2>&1) -join ' ')
    Add-Log $o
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
function Update-IosState {
  $p = Get-Process AirPlayServer -ErrorAction SilentlyContinue
  if ($p) {
    $lblIos.Text = '接收中（等裝置連線）'
    $lblIos.ForeColor = [System.Drawing.Color]::FromArgb(32, 140, 80)
  } else {
    $lblIos.Text = '未啟動'
    $lblIos.ForeColor = [System.Drawing.Color]::FromArgb(110, 110, 110)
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

  [void]$dlg.Handle
  Set-TitleBarDark $t.Dark $dlg

  if ($dlg.ShowDialog($form) -ne 'OK') { return }

  $name = $tbName.Text.Trim()
  if ($name -match '[^\x20-\x7E]') { Add-Log '接收器名稱只能用英數（AirPlayServer 不支援中文）'; return }
  if (-not $name) { $name = 'AirPlay Receiver' }

  $gen['DeviceName'] = $name
  if ($rCustom.Checked) {
    $dis['MatchReceiverMonitor'] = '0'
    $dis['CustomWidth'] = [string]([int]$tbW.Text)
    $dis['CustomHeight'] = [string]([int]$tbH.Text)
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
    Add-Content -LiteralPath (Join-Path $PSScriptRoot 'gui-err.log') -Value ((Get-Date -Format 'HH:mm:ss') + ' ' + $_.Exception.Message + ' @ ' + $_.InvocationInfo.PositionMessage) -Encoding UTF8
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
    Add-Log ('16:9 虛擬螢幕：開（' + [string]$cmbNewDisp.SelectedItem + '）')
    if ($txtNdApp.Items.Count -eq 0) { Update-AppList }
    if (-not $txtNdApp.Text.Trim()) { Add-Log '提醒：虛擬螢幕本身只有桌布，請在右邊下拉挑一個 App，否則畫面是空白的' }
  } else { Add-Log '16:9 虛擬螢幕：關（回到手機原畫面）' }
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
  if (-not $chkNewDisp.Checked) { return }
  $settings.NewDisplaySize = (([string]$cmbNewDisp.SelectedItem) -replace '（.*$', '')
  Save-Settings
})

$chkBorderless.Add_CheckedChanged({
  if ($chkBorderless.Checked) { $settings.Borderless = '1' } else { $settings.Borderless = '0' }
  Save-Settings
  if ($chkBorderless.Checked) {
    if ($script:moveOk) {
      # 點擊攔截只在無邊框模式需要（要 Alt+左鍵拖曳鏡像），取消勾選就把它關掉，免得以後 Alt+左鍵不能點東西。
      if ($script:guardOk) {
        try { [void][Dsh.InputGuard]::Start() } catch { }
      }
      Add-Log '無邊框：按住 Alt 從「上緣 32px」拖＝移動、左/右/下邊緣 16px 拖＝調整大小；中間點擊照常給手機；Alt+F 鋪滿所在螢幕'
      if ($script:guardOk) { Add-Log '無邊框：拖曳的那串點擊會被攔下，不會誤觸手機畫面' }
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
})

$cmbMon.Add_SelectedIndexChanged({
  if (-not $chkFullscreen.Checked) { return }
  $settings.FullscreenMonitor = [string]$cmbMon.SelectedIndex
  Save-Settings
})

$form.Add_Shown({
  Add-Log 'scrcpy 啟動器就緒'
  Set-WindowAppId $form.Handle
  Apply-Look
  if ([string]$settings.OnTop -eq '1') { $chkOnTop.Checked = $true }
  $ndSize = [string]$settings.NewDisplaySize
  for ($i = 0; $i -lt $cmbNewDisp.Items.Count; $i++) {
    if (([string]$cmbNewDisp.Items[$i]) -like ($ndSize + '*')) { $cmbNewDisp.SelectedIndex = $i; break }
  }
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
  $cmbMon.Enabled = $chkFullscreen.Checked
  if ([string]$settings.Borderless -eq '1') { $chkBorderless.Checked = $true }
  if (-not (Test-Path $ScrcpyExe)) { Add-Log "找不到 scrcpy：$ScrcpyExe"; return }
  Get-Devices
  if ($chkNewDisp.Checked -and $txtNdApp.Items.Count -eq 0) { Update-AppList }
  if ($script:moveOk) { Start-MoveWatcher }
})

$form.Add_ResizeEnd({
  if ([string]$settings.Theme -eq 'image') { Apply-Look }
})

[void]$form.ShowDialog()
