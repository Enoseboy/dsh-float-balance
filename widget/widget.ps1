param([switch]$Expanded, [switch]$TestBubble, [switch]$TestBurst, [string]$TestStyle = '')

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$hookCode = @'
using System;
using System.Runtime.InteropServices;

public class MouseWatch {
    public delegate IntPtr HookProc(int nCode, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll", SetLastError = true)]
    static extern IntPtr SetWindowsHookEx(int idHook, HookProc lpfn, IntPtr hMod, uint dwThreadId);
    [DllImport("user32.dll", SetLastError = true)]
    static extern bool UnhookWindowsHookEx(IntPtr hhk);
    [DllImport("user32.dll")]
    static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);
    [StructLayout(LayoutKind.Sequential)]
    public struct POINT { public int X; public int Y; }
    [StructLayout(LayoutKind.Sequential)]
    public struct MSLLHOOKSTRUCT { public POINT pt; public uint mouseData; public uint flags; public uint time; public IntPtr dwExtraInfo; }

    static HookProc _proc;
    static IntPtr _hook = IntPtr.Zero;
    public static Action<int, int> OnDown;

    public static bool Install() {
        if (_hook != IntPtr.Zero) { return true; }
        _proc = new HookProc(Callback);
        _hook = SetWindowsHookEx(14, _proc, IntPtr.Zero, 0);
        return _hook != IntPtr.Zero;
    }
    public static void Uninstall() {
        if (_hook != IntPtr.Zero) { UnhookWindowsHookEx(_hook); _hook = IntPtr.Zero; }
        _proc = null;
    }
    static IntPtr Callback(int nCode, IntPtr wParam, IntPtr lParam) {
        if (nCode >= 0) {
            int msg = wParam.ToInt32();
            if (msg == 0x0201 || msg == 0x0204 || msg == 0x0207) {
                MSLLHOOKSTRUCT d = (MSLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(MSLLHOOKSTRUCT));
                Action<int, int> cb = OnDown;
                if (cb != null) { try { cb(d.pt.X, d.pt.Y); } catch { } }
            }
        }
        return CallNextHookEx(_hook, nCode, wParam, lParam);
    }
}
'@
try { Add-Type -TypeDefinition $hookCode -ErrorAction Stop } catch { if ("$_" -notmatch 'already exists') { throw } }

$root     = Split-Path -Parent $MyInvocation.MyCommand.Path
$cfgPath  = Join-Path $root 'config.json'
$histPath = Join-Path $root 'history.json'
$logPath  = Join-Path $root 'widget.log'

# 同一文件夹只允许一个实例：双击两次不会出现两个球。名字取自文件夹路径，不同副本可以并存。
try {
  $md5 = [System.Security.Cryptography.MD5]::Create()
  $bytes = $md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($root.ToLower()))
  $tag = ([System.BitConverter]::ToString($bytes) -replace '-', '').Substring(0, 12)
  $script:single = New-Object System.Threading.Mutex($false, "Local\DSWidget_$tag")
  if (-not $script:single.WaitOne(0)) { exit }
} catch [System.Threading.AbandonedMutexException] { } catch { }

[AppDomain]::CurrentDomain.add_UnhandledException({
  param($s, $e)
  try { "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  FATAL: $($e.ExceptionObject)" | Add-Content -Path (Join-Path $root 'widget.log') -Encoding UTF8 } catch {}
})

function Write-Log($m) {
  try { "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  $m" | Add-Content -Path $logPath -Encoding UTF8 } catch {}
}

# ---------------- config ----------------
$cfg = [ordered]@{
  keyFile = ''   # 留空则用脚本同目录的 key.dat / key.txt，或环境变量 DEEPSEEK_API_KEY
  refreshMinutes = 10; size = 64; x = -1; y = -1
  iconIdle = 'icon-idle.png'; iconActive = 'icon-active.png'
  holidays = @()   # 中国法定假日 yyyy-MM-dd，这些日期全天按平价（同周末）
  watchSeconds = 30   # 检查余额变动的间隔（秒）
  quietSeconds = 45   # 余额多久没再动就算“这次用完了”，弹气泡
  bubbleSeconds = 7   # 气泡停留时长
  bubbleStyle = 'glass'   # 气泡样式：glass / card / tail / stamp
}
if (Test-Path $cfgPath) {
  try {
    (Get-Content $cfgPath -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $cfg[$_.Name] = $_.Value }
  } catch { Write-Log "config read failed: $_" }
}
function Save-Cfg {
  try { ($cfg | ConvertTo-Json) | Set-Content -Path $cfgPath -Encoding UTF8 } catch { Write-Log "config save failed: $_" }
}

# ---------------- data ----------------
# key 来源三选一：config 里的 keyFile、脚本同目录的 key.dat / key.txt、环境变量 DEEPSEEK_API_KEY
# key.dat 是 DPAPI 加密串（只有当前 Windows 用户能解开），key.txt 是明文，都支持
function Read-KeyFile([string]$path) {
  if (-not $path) { return $null }
  if (-not (Test-Path -LiteralPath $path)) { return $null }
  $raw = (Get-Content -LiteralPath $path -Raw)
  if (-not $raw) { return $null }
  $raw = $raw.Trim()
  if (-not $raw) { return $null }
  if ($raw -match '^sk-') { return $raw }
  # 不是明文就是 DPAPI 密文：解不开说明换了 Windows 账户
  try {
    $sec = ConvertTo-SecureString $raw
    $b = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b) }
  } catch { return $null }
}

function Get-Key {
  $paths = @()
  if ($cfg.keyFile) { $paths += [string]$cfg.keyFile }
  $paths += (Join-Path $root 'key.dat')
  $paths += (Join-Path $root 'key.txt')
  foreach ($p in $paths) {
    $k = Read-KeyFile $p
    if ($k -and $k.Length -gt 12) { return $k }
  }
  if ($env:DEEPSEEK_API_KEY) { return $env:DEEPSEEK_API_KEY }
  return $null
}

function Save-Key([string]$key) {
  $key = $key.Trim()
  if (-not $key) { throw '空 key' }
  $enc = ConvertFrom-SecureString (ConvertTo-SecureString $key -AsPlainText -Force)
  Set-Content -LiteralPath (Join-Path $root 'key.dat') -Value $enc -Encoding ASCII
}

function Get-Balance([string]$useKey = '') {
  $key = if ($useKey) { $useKey } else { Get-Key }
  if (-not $key) { throw 'no key' }
  $h = @{ Authorization = "Bearer $key"; Accept = 'application/json' }
  $r = Invoke-RestMethod -Uri 'https://api.deepseek.com/user/balance' -Headers $h -TimeoutSec 20
  $b = @($r.balance_infos)[0]
  return [pscustomobject]@{
    available = [bool]$r.is_available
    total     = [double]$b.total_balance
    granted   = [double]$b.granted_balance
    topped    = [double]$b.topped_up_balance
    currency  = [string]$b.currency
  }
}

function To-Date($v) {
  if ($v -is [datetime]) { return $v }
  return [datetime]::Parse([string]$v, [System.Globalization.CultureInfo]::InvariantCulture)
}
function Read-Hist {
  if (Test-Path $histPath) {
    try {
      $j = Get-Content $histPath -Raw | ConvertFrom-Json
      return @($j | ForEach-Object { $_ })
    } catch { return @() }
  }
  return @()
}
function Add-Hist($total) {
  $h = @(Read-Hist)
  $h += [pscustomobject]@{ t = (Get-Date).ToString('s'); v = $total }
  $cut = (Get-Date).AddDays(-31)
  $h = @($h | Where-Object { (To-Date $_.t) -gt $cut } | Select-Object -Last 3000)
  try { ($h | ConvertTo-Json -Depth 3) | Set-Content -Path $histPath -Encoding UTF8 } catch {}
  return $h
}
# 高峰时段：北京时间 09:00-12:00、14:00-18:00，仅周一到周五且非法定假日
# 对应官方文档的 UTC 01:00-04:00 / 06:00-10:00（周一至周五，中国法定假日除外）
function Get-PeakBlocks([datetime]$day) {
  if ($day.DayOfWeek -eq [System.DayOfWeek]::Saturday -or $day.DayOfWeek -eq [System.DayOfWeek]::Sunday) { return @() }
  $hol = @($cfg['holidays'] | Where-Object { $_ })
  if ($hol -contains $day.ToString('yyyy-MM-dd')) { return @() }
  return @(
    [pscustomobject]@{ s = 9.0;  e = 12.0 },
    [pscustomobject]@{ s = 14.0; e = 18.0 }
  )
}

function Get-Spent($hist, [int]$hours) {
  if (-not $hist -or @($hist).Count -eq 0) { return $null }
  $since = (Get-Date).AddHours(-$hours)
  $old = @($hist | Where-Object { (To-Date $_.t) -ge $since } | Sort-Object { To-Date $_.t })
  if ($old.Count -lt 2) { return $null }
  return [math]::Round([double]$old[0].v - [double]$old[-1].v, 2)
}

function Load-Icon($name) {
  if (-not $name) { return $null }
  $p = if ([System.IO.Path]::IsPathRooted($name)) { $name } else { Join-Path $root $name }
  if (-not (Test-Path $p)) { return $null }
  try {
    $b = New-Object System.Windows.Media.Imaging.BitmapImage
    $b.BeginInit(); $b.CacheOption = 'OnLoad'; $b.UriSource = (New-Object System.Uri($p)); $b.EndInit()
    $b.Freeze()
    return $b
  } catch { Write-Log "icon load failed: $p"; return $null }
}

# ---------------- colors ----------------
function Br([int]$a, [int]$r, [int]$g, [int]$b) {
  return New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromArgb($a, $r, $g, $b))
}
$brushPanelBg   = Br 246 240 231 252   # 淡紫
$brushPanelEdge = Br 255 214 196 242
$brushFg        = Br 255  42  35  64
$brushDim       = Br 255 110 102 136
$brushOk        = Br 255  16 185 129
$brushWarn      = Br 255 217 119   6
$brushBad       = Br 255 220  38  38
$brushDark      = Br 240  24  28  38
$brushPeak      = Br 255 176  56  44   # 高峰 暗砖红（比平价深）
$brushOff       = Br 255 242 170  60   # 平价 琥珀
$brushOffText   = Br 255 170 102  16
$brushTrack     = Br 255 234 224 245
$brushNow       = Br 255  40 214 110   # 当前时刻游标（亮绿）
$font = New-Object System.Windows.Media.FontFamily 'Microsoft YaHei UI'

# ---------------- ui ----------------
$win = New-Object System.Windows.Window
$win.WindowStyle = 'None'
$win.AllowsTransparency = $true
$win.Background = [System.Windows.Media.Brushes]::Transparent
$win.Topmost = $true
$win.ShowActivated = $false
$win.ShowInTaskbar = $false
$win.ResizeMode = 'NoResize'
$win.Title = 'DeepSeek 余额'
$win.SnapsToDevicePixels = $true

$panel = New-Object System.Windows.Controls.Border
$panel.CornerRadius = New-Object System.Windows.CornerRadius 16
$panel.Background = [System.Windows.Media.Brushes]::Transparent
$panel.Cursor = [System.Windows.Input.Cursors]::Hand
$win.Content = $panel

$outer = New-Object System.Windows.Controls.Grid
$panel.Child = $outer
$grid = New-Object System.Windows.Controls.Grid
$outer.Children.Add($grid) | Out-Null
$c0 = New-Object System.Windows.Controls.ColumnDefinition; $c0.Width = 'Auto'
$c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = 'Auto'
$grid.ColumnDefinitions.Add($c0); $grid.ColumnDefinitions.Add($c1)

$img = New-Object System.Windows.Controls.Image
$img.Stretch = 'Uniform'
$img.VerticalAlignment = 'Center'
$img.HorizontalAlignment = 'Center'
[System.Windows.Controls.Grid]::SetColumn($img, 0)
$grid.Children.Add($img) | Out-Null

$txtAmount = New-Object System.Windows.Controls.TextBlock
$txtAmount.FontFamily = $font; $txtAmount.FontWeight = 'Bold'
$txtAmount.Foreground = Br 255 235 240 248
$txtAmount.HorizontalAlignment = 'Center'; $txtAmount.VerticalAlignment = 'Center'
$txtAmount.Text = '--'
$txtAmount.Visibility = 'Collapsed'
[System.Windows.Controls.Grid]::SetColumn($txtAmount, 0)
$grid.Children.Add($txtAmount) | Out-Null

$detail = New-Object System.Windows.Controls.StackPanel
$detail.VerticalAlignment = 'Center'
$detail.MinWidth = 168
[System.Windows.Controls.Grid]::SetColumn($detail, 1)
$grid.Children.Add($detail) | Out-Null

$txtHead = New-Object System.Windows.Controls.TextBlock
$txtHead.FontFamily = $font; $txtHead.FontSize = 12; $txtHead.FontWeight = 'Bold'
$txtHead.Foreground = $brushFg; $txtHead.Text = 'DeepSeek 余额'
$txtHead.Margin = New-Object System.Windows.Thickness 0, 0, 0, 6
$detail.Children.Add($txtHead) | Out-Null

function Add-Detail([string]$name) {
  $g = New-Object System.Windows.Controls.Grid
  $g.Margin = New-Object System.Windows.Thickness 0, 2, 0, 2
  $a = New-Object System.Windows.Controls.ColumnDefinition; $a.Width = 'Auto'
  $b = New-Object System.Windows.Controls.ColumnDefinition; $b.Width = '*'
  $g.ColumnDefinitions.Add($a); $g.ColumnDefinitions.Add($b)
  $l = New-Object System.Windows.Controls.TextBlock
  $l.FontFamily = $font; $l.FontSize = 11; $l.Foreground = $brushDim; $l.Text = $name
  [System.Windows.Controls.Grid]::SetColumn($l, 0)
  $v = New-Object System.Windows.Controls.TextBlock
  $v.FontFamily = $font; $v.FontSize = 12; $v.FontWeight = 'Bold'; $v.Foreground = $brushFg; $v.Text = '--'
  $v.HorizontalAlignment = 'Right'; $v.Margin = New-Object System.Windows.Thickness 12, 0, 0, 0
  [System.Windows.Controls.Grid]::SetColumn($v, 1)
  $g.Children.Add($l) | Out-Null; $g.Children.Add($v) | Out-Null
  $detail.Children.Add($g) | Out-Null
  return $v
}
$vTotal   = Add-Detail '总余额'
$vGranted = Add-Detail '赠送余额'
$vTopped  = Add-Detail '充值余额'
$vUsed24  = Add-Detail '24 小时消耗'
$vUsed7   = Add-Detail '7 天消耗'

# ---- 今日计费时段条 ----
$phaseBox = New-Object System.Windows.Controls.StackPanel
$phaseBox.Margin = New-Object System.Windows.Thickness 0, 8, 0, 0
$phaseBox.Width = 168
$detail.Children.Add($phaseBox) | Out-Null

$barCanvas = New-Object System.Windows.Controls.Canvas
$barCanvas.Width = 168; $barCanvas.Height = 8
$barCanvas.ClipToBounds = $false
$barCanvas.Margin = New-Object System.Windows.Thickness 0, 2, 0, 4
$phaseBox.Children.Add($barCanvas) | Out-Null

$txtPhase = New-Object System.Windows.Controls.TextBlock
$txtPhase.FontFamily = $font; $txtPhase.FontSize = 10; $txtPhase.FontWeight = 'Bold'
$txtPhase.TextWrapping = 'NoWrap'
$txtPhase.Foreground = $brushDim
$txtPhase.Text = '--'
$phaseBox.Children.Add($txtPhase) | Out-Null

$foot = New-Object System.Windows.Controls.StackPanel
$foot.Orientation = 'Horizontal'
$foot.Margin = New-Object System.Windows.Thickness 0, 6, 0, 0
$detail.Children.Add($foot) | Out-Null

$dot = New-Object System.Windows.Shapes.Ellipse
$dot.Width = 7; $dot.Height = 7; $dot.Fill = $brushWarn
$dot.VerticalAlignment = 'Center'; $dot.Margin = New-Object System.Windows.Thickness 0, 0, 6, 0
$foot.Children.Add($dot) | Out-Null

$vTime = New-Object System.Windows.Controls.TextBlock
$vTime.FontFamily = $font; $vTime.FontSize = 10; $vTime.Foreground = $brushDim; $vTime.Text = '--'
$vTime.VerticalAlignment = 'Center'
$foot.Children.Add($vTime) | Out-Null

# ---------------- 缩放手柄 ----------------
$grip = New-Object System.Windows.Controls.Border
$grip.Width = 18; $grip.Height = 18
$grip.CornerRadius = New-Object System.Windows.CornerRadius 9
$grip.Background = Br 220 255 255 255
$grip.HorizontalAlignment = 'Right'; $grip.VerticalAlignment = 'Bottom'
$grip.Margin = New-Object System.Windows.Thickness 0, 0, -2, -2
$grip.Cursor = [System.Windows.Input.Cursors]::SizeNWSE
$grip.Visibility = 'Collapsed'
$grip.ToolTip = '拖动调整大小'
$gripPath = New-Object System.Windows.Shapes.Path
$gripPath.Stroke = Br 255 60 64 78
$gripPath.StrokeThickness = 1.6
$gripPath.StrokeStartLineCap = 'Round'; $gripPath.StrokeEndLineCap = 'Round'
$gripPath.Data = [System.Windows.Media.Geometry]::Parse('M4,13 L13,4 M8,13 L13,8 M12,13 L13,12')
$gripPath.HorizontalAlignment = 'Center'; $gripPath.VerticalAlignment = 'Center'
$grip.Child = $gripPath
$outer.Children.Add($grip) | Out-Null

# ---------------- state ----------------
$script:panelPad   = 12
$script:anchorX    = $null
$script:anchorY    = $null
$script:expanded   = [bool]$Expanded
$script:iconSize   = [double]$cfg.size
$script:iconIdle   = Load-Icon $cfg.iconIdle
$script:iconActive = Load-Icon $cfg.iconActive
if (-not $script:iconIdle)   { $script:iconIdle = $script:iconActive }
if (-not $script:iconActive) { $script:iconActive = $script:iconIdle }
if (-not $script:iconIdle)   { Write-Log 'no icon images found, text fallback' }

# ---------------- 消耗气泡（四种预设） ----------------
$script:styleNames = [ordered]@{ glass = '玻璃胶囊'; card = '白卡'; tail = '尖角气泡'; stamp = '方章' }
$script:bubbleStyle = if ($cfg.bubbleStyle -and $script:styleNames.Contains([string]$cfg.bubbleStyle)) { [string]$cfg.bubbleStyle } else { 'glass' }
$script:lastCost  = $null
$script:lastTotal = $null
$script:bubbleUntil = [datetime]::MinValue
$script:bubblePhys = $null
$script:bubbleFollow = $false
$script:bubbleSec = $null   # 仅测试用，避免把测试时长写进配置
$script:bubbleTailDown = $true
$script:bubCostTxt = $null
$script:bubBalTxt = $null

$bubble = New-Object System.Windows.Window
$bubble.WindowStyle = 'None'
$bubble.AllowsTransparency = $true
$bubble.Background = [System.Windows.Media.Brushes]::Transparent
$bubble.Topmost = $true
$bubble.ShowActivated = $false
$bubble.ShowInTaskbar = $false
$bubble.ResizeMode = 'NoResize'
$bubble.Title = 'DeepSeek 本次消耗'

$brushGlassBg   = Br 232  26  20  40
$brushGlassEdge = Br  46 255 255 255
$brushGlassFg   = Br 255 255 255 255
$brushGlassDim  = Br 255 186 178 206
$brushCardBg    = Br 248 255 255 255
$brushCardEdge  = Br  40 167 140 224
$brushCardFg    = Br 255  42  35  64
$brushCardDim   = Br 255 110 102 136

$bubShadow = New-Object System.Windows.Media.Effects.DropShadowEffect
$bubShadow.BlurRadius = 12; $bubShadow.ShadowDepth = 2; $bubShadow.Opacity = 0.28
$bubShadow.Color = [System.Windows.Media.Color]::FromArgb(255, 24, 16, 40)

function Tb([string]$text, [double]$size, $brush, [string]$weight = 'Normal') {
  $t = New-Object System.Windows.Controls.TextBlock
  $t.FontFamily = $font; $t.FontSize = $size; $t.Foreground = $brush
  $t.Text = $text; $t.FontWeight = $weight
  $t.VerticalAlignment = 'Center'
  return $t
}

function Build-Bubble([string]$style, [string]$costTxt, [string]$balTxt, [bool]$tailDown) {
  switch ($style) {
    'card' {
      $g = New-Object System.Windows.Controls.Grid
      $c0 = New-Object System.Windows.Controls.ColumnDefinition; $c0.Width = 'Auto'
      $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = '*'
      $g.ColumnDefinitions.Add($c0); $g.ColumnDefinitions.Add($c1)
      $barB = New-Object System.Windows.Controls.Border
      $barB.Width = 3
      $barB.CornerRadius = New-Object System.Windows.CornerRadius 2
      $barB.Background = $txtPhase.Foreground
      $barB.VerticalAlignment = 'Stretch'
      [System.Windows.Controls.Grid]::SetColumn($barB, 0)
      $g.Children.Add($barB) | Out-Null

      $sp = New-Object System.Windows.Controls.StackPanel
      $sp.Margin = New-Object System.Windows.Thickness 9, 5, 11, 6
      [System.Windows.Controls.Grid]::SetColumn($sp, 1)
      $g.Children.Add($sp) | Out-Null

      $row = New-Object System.Windows.Controls.StackPanel
      $row.Orientation = 'Horizontal'
      $row.Children.Add((Tb '本次' 9 $brushCardDim)) | Out-Null
      $amt = Tb $costTxt 13 $brushCardFg 'Bold'
      $amt.Margin = New-Object System.Windows.Thickness 5, 0, 0, 0
      $row.Children.Add($amt) | Out-Null
      $sp.Children.Add($row) | Out-Null
      $b2 = Tb ('余额 ' + $balTxt) 9.5 $brushCardDim
      $b2.Margin = New-Object System.Windows.Thickness 0, 1, 0, 0
      $sp.Children.Add($b2) | Out-Null

      $bd = New-Object System.Windows.Controls.Border
      $bd.CornerRadius = New-Object System.Windows.CornerRadius 10
      $bd.Background = $brushCardBg
      $bd.BorderBrush = $brushCardEdge
      $bd.BorderThickness = New-Object System.Windows.Thickness 1
      $bd.Child = $g
      $bd.Effect = $bubShadow
      return $bd
    }
    'tail' {
      $outer = New-Object System.Windows.Controls.StackPanel
      $bd = New-Object System.Windows.Controls.Border
      $bd.CornerRadius = New-Object System.Windows.CornerRadius 12
      $bd.Background = $brushGlassBg
      $bd.BorderBrush = $brushGlassEdge
      $bd.BorderThickness = New-Object System.Windows.Thickness 1
      $bd.Padding = New-Object System.Windows.Thickness 10, 5, 11, 6
      $bd.Effect = $bubShadow
      $sp = New-Object System.Windows.Controls.StackPanel
      $bd.Child = $sp
      $sp.Children.Add((Tb ('本次 ' + $costTxt) 11.5 $brushGlassFg 'Bold')) | Out-Null
      $l2 = Tb ('余 ' + $balTxt) 9.5 $brushGlassDim
      $l2.Margin = New-Object System.Windows.Thickness 0, 1, 0, 0
      $sp.Children.Add($l2) | Out-Null

      $cv = New-Object System.Windows.Controls.Canvas
      $cv.Width = 13; $cv.Height = 6
      $cv.Margin = New-Object System.Windows.Thickness 14, 0, 0, 0
      $poly = New-Object System.Windows.Shapes.Polygon
      $poly.Fill = $brushGlassBg
      $pc = New-Object System.Windows.Media.PointCollection
      if ($tailDown) {
        [void]$pc.Add([System.Windows.Point]::new(0, 0)); [void]$pc.Add([System.Windows.Point]::new(13, 0)); [void]$pc.Add([System.Windows.Point]::new(5, 6))
      } else {
        [void]$pc.Add([System.Windows.Point]::new(0, 6)); [void]$pc.Add([System.Windows.Point]::new(13, 6)); [void]$pc.Add([System.Windows.Point]::new(5, 0))
      }
      $poly.Points = $pc
      $cv.Children.Add($poly) | Out-Null

      if ($tailDown) { $outer.Children.Add($bd) | Out-Null; $outer.Children.Add($cv) | Out-Null }
      else { $outer.Children.Add($cv) | Out-Null; $outer.Children.Add($bd) | Out-Null }
      return $outer
    }
    'stamp' {
      $bd = New-Object System.Windows.Controls.Border
      $bd.Width = 62; $bd.Height = 50
      $bd.CornerRadius = New-Object System.Windows.CornerRadius 11
      $bd.Background = $brushCardBg
      $bd.BorderBrush = $brushCardEdge
      $bd.BorderThickness = New-Object System.Windows.Thickness 1
      $bd.Effect = $bubShadow
      $sp = New-Object System.Windows.Controls.StackPanel
      $sp.VerticalAlignment = 'Center'; $sp.HorizontalAlignment = 'Center'
      $bd.Child = $sp
      $a1 = Tb '本次' 8 $brushCardDim
      $a1.HorizontalAlignment = 'Center'
      $sp.Children.Add($a1) | Out-Null
      $a2 = Tb $costTxt 12 $brushCardFg 'Bold'
      $a2.HorizontalAlignment = 'Center'
      $a2.Margin = New-Object System.Windows.Thickness 0, -1, 0, 0
      $sp.Children.Add($a2) | Out-Null
      $a3 = Tb ('余 ' + $balTxt) 8 $brushCardDim
      $a3.HorizontalAlignment = 'Center'
      $sp.Children.Add($a3) | Out-Null
      return $bd
    }
    default {
      $bd = New-Object System.Windows.Controls.Border
      $bd.CornerRadius = New-Object System.Windows.CornerRadius 12
      # 渐变玻璃：左上偏紫、右下深、外加顶部高光
      $gb = New-Object System.Windows.Media.LinearGradientBrush
      $gb.StartPoint = New-Object System.Windows.Point 0, 0
      $gb.EndPoint = New-Object System.Windows.Point 1, 1
      $gb.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb(240, 104, 82, 152)), 0.0))
      $gb.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb(238, 44, 33, 70)), 0.52))
      $gb.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb(246, 14, 10, 24)), 1.0))
      $gb.Freeze()
      $bd.Background = $gb
      $bd.BorderBrush = Br 64 255 255 255
      $bd.BorderThickness = New-Object System.Windows.Thickness 1
      $bd.Effect = $bubShadow

      $lay = New-Object System.Windows.Controls.Grid
      $bd.Child = $lay
      $hl = New-Object System.Windows.Controls.Border
      $hl.CornerRadius = New-Object System.Windows.CornerRadius 12
      $hb = New-Object System.Windows.Media.LinearGradientBrush
      $hb.StartPoint = New-Object System.Windows.Point 0.5, 0
      $hb.EndPoint = New-Object System.Windows.Point 0.5, 1
      $hb.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb(56, 255, 255, 255)), 0.0))
      $hb.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.Color]::FromArgb(0, 255, 255, 255)), 1.0))
      $hb.Freeze()
      $hl.Background = $hb
      $hl.Height = 10
      $hl.Margin = New-Object System.Windows.Thickness 1, 1, 1, 0
      $hl.VerticalAlignment = 'Top'
      $hl.IsHitTestVisible = $false
      $lay.Children.Add($hl) | Out-Null

      $sp = New-Object System.Windows.Controls.StackPanel
      $sp.Orientation = 'Horizontal'
      $sp.Margin = New-Object System.Windows.Thickness 8, 3, 10, 3
      $lay.Children.Add($sp) | Out-Null
      $dot2 = New-Object System.Windows.Shapes.Ellipse
      $dot2.Width = 5; $dot2.Height = 5; $dot2.Fill = $brushOk
      $dot2.Margin = New-Object System.Windows.Thickness 0, 0, 5, 0
      $sp.Children.Add($dot2) | Out-Null
      $amt = Tb $costTxt 10.5 $brushGlassFg 'Bold'
      $amt.Margin = New-Object System.Windows.Thickness 0, 0, 7, 0
      $amt.ToolTip = '本次消耗'
      $sp.Children.Add($amt) | Out-Null
      $sep = New-Object System.Windows.Shapes.Rectangle
      $sep.Width = 1; $sep.Height = 9
      $sep.Fill = Br 70 255 255 255
      $sep.Margin = New-Object System.Windows.Thickness 0, 0, 7, 0
      $sp.Children.Add($sep) | Out-Null
      $bal = Tb $balTxt 9.5 $brushGlassFg
      $bal.ToolTip = '账户余额'
      $sp.Children.Add($bal) | Out-Null
      return $bd
    }
  }
}

function Set-BubbleStyle([string]$s) {
  if (-not $script:styleNames.Contains($s)) { return }
  $script:bubbleStyle = $s
  $cfg.bubbleStyle = $s
  Save-Cfg
  try { foreach ($it in $miStyle.Items) { $it.IsChecked = ([string]$it.Tag -eq $s) } } catch {}
  $c = if ($null -ne $script:lastCost) { [double]$script:lastCost } else { 0.0843 }
  $t = if ($null -ne $script:lastTotal) { [double]$script:lastTotal } else { 58.53 }
  Show-Bubble $c $t
}

function Set-Quiet([double]$s) {
  $cfg.quietSeconds = [double]$s
  Save-Cfg
  try { foreach ($it in $script:miQuiet.Items) { $it.IsChecked = ([double]$it.Tag -eq [double]$s) } } catch {}
  Write-Log ("quiet -> {0}s" -f $s)
}

function Flush-Render {
  # 把待处理的布局/渲染强制跑完，让分层窗口的 alpha 真正提交到屏幕
  try { $win.UpdateLayout() | Out-Null } catch {}
  try { $win.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Render) } catch {}
}

function Apply-Layout {
  # 只处理收起状态：只剩图标，窗口 = 图标大小
  $detail.Visibility = 'Collapsed'
  if ($script:iconIdle) {
    $panel.Background = [System.Windows.Media.Brushes]::Transparent
    $panel.BorderBrush = [System.Windows.Media.Brushes]::Transparent
    $panel.BorderThickness = New-Object System.Windows.Thickness 0
    $panel.Padding = New-Object System.Windows.Thickness 0
    $img.Visibility = 'Visible'
    $img.Source = $script:iconIdle
    $img.Width = $script:iconSize
    $img.Height = $script:iconSize
    $img.Margin = New-Object System.Windows.Thickness 0
    $img.VerticalAlignment = 'Center'
    $img.HorizontalAlignment = 'Center'
    [System.Windows.Controls.Grid]::SetColumn($img, 0)
    [System.Windows.Controls.Grid]::SetColumn($detail, 1)
    $txtAmount.Visibility = 'Collapsed'
    $gs = [math]::Min(22, [math]::Max(13, $script:iconSize * 0.32))
    $grip.Width = $gs; $grip.Height = $gs
    $grip.CornerRadius = New-Object System.Windows.CornerRadius ($gs / 2)
  } else {
    $panel.Background = $brushDark
    $panel.BorderBrush = [System.Windows.Media.Brushes]::Transparent
    $panel.BorderThickness = New-Object System.Windows.Thickness 0
    $panel.Padding = New-Object System.Windows.Thickness 4
    $img.Visibility = 'Collapsed'
    $txtAmount.Visibility = 'Visible'
    $txtAmount.FontSize = [math]::Max(9, $script:iconSize * 0.17)
  }
  $grip.Visibility = 'Collapsed'
  $win.SizeToContent = 'Manual'
  $win.Width = $script:iconSize
  $win.Height = $script:iconSize
}

function Set-ExpandedLayout([string]$dirX, [string]$dirY, [double]$w = 0, [double]$h = 0) {
  $script:dirX = $dirX; $script:dirY = $dirY
  # 每次给一份可动画的副本（冻结过的画刷不能做动画）
  $panel.Background = $brushPanelBg.Clone()
  $panel.BorderBrush = $brushPanelEdge.Clone()
  $panel.BorderThickness = New-Object System.Windows.Thickness 1
  $panel.Padding = New-Object System.Windows.Thickness $script:panelPad
  $detail.Visibility = 'Visible'
  $img.Visibility = 'Visible'
  $img.Source = $script:iconActive
  $img.Width = $script:iconSize
  $img.Height = $script:iconSize
  if ($dirX -eq 'right') {
    [System.Windows.Controls.Grid]::SetColumn($img, 0)
    [System.Windows.Controls.Grid]::SetColumn($detail, 1)
    $img.Margin = New-Object System.Windows.Thickness 0, 0, 12, 0
  } else {
    [System.Windows.Controls.Grid]::SetColumn($img, 1)
    [System.Windows.Controls.Grid]::SetColumn($detail, 0)
    $img.Margin = New-Object System.Windows.Thickness 12, 0, 0, 0
  }
  if ($dirY -eq 'down') { $img.VerticalAlignment = 'Top' } else { $img.VerticalAlignment = 'Bottom' }
  $txtAmount.Visibility = 'Collapsed'
  $grip.Visibility = 'Collapsed'
  # 显式尺寸，不用 SizeToContent（它会把改尺寸推迟到下一次布局，产生中间帧）
  $win.SizeToContent = 'Manual'
  if ($w -gt 0 -and $h -gt 0) { $win.Width = $w; $win.Height = $h }
}

function Point-InWidget([int]$x, [int]$y) {
  $scale = 1.0
  try { $scale = [System.Windows.PresentationSource]::FromVisual($win).CompositionTarget.TransformToDevice.M11 } catch {}
  if ($scale -le 0) { $scale = 1.0 }
  $origin = $win.PointToScreen((New-Object System.Windows.Point 0, 0))
  $w = $win.ActualWidth * $scale; $h = $win.ActualHeight * $scale
  if ($w -le 1) { $w = $win.Width * $scale }
  if ($h -le 1) { $h = $win.Height * $scale }
  return ($x -ge $origin.X -and $x -le ($origin.X + $w) -and $y -ge $origin.Y -and $y -le ($origin.Y + $h))
}

function Point-InIcon([int]$x, [int]$y) {
  # 图标在屏幕上的实际位置（物理像素）：窗口坐标是 DIP，光标是物理像素，要乘缩放
  $dpi = Get-DpiScale
  $o = Get-IconOrigin
  $x0 = [double]$o[0] * $dpi; $y0 = [double]$o[1] * $dpi
  $s = [double]$script:iconSize * $dpi
  return ($x -ge $x0 -and $x -le ($x0 + $s) -and $y -ge $y0 -and $y -le ($y0 + $s))
}

function Point-InGrip([int]$x, [int]$y) {
  # 图标右下角的缩放手柄区域（物理像素）。不依赖 $grip.IsMouseOver：
  # 那个属性要等鼠标再动一下才更新，光标不动的测例里会把展开误当成正常悬停。
  $dpi = Get-DpiScale
  $o = Get-IconOrigin
  $x0 = [double]$o[0] * $dpi; $y0 = [double]$o[1] * $dpi
  $s = [double]$script:iconSize * $dpi
  $gs = [math]::Min(22, [math]::Max(13, $script:iconSize * 0.32)) * $dpi
  $z = $gs + 3 * $dpi
  return ($x -ge ($x0 + $s - $z) -and $y -ge ($y0 + $s - $z))
}

# ---------------- 动画 ----------------
function New-EaseAnim([double]$ms, [double]$from, [double]$to) {
  $a = New-Object System.Windows.Media.Animation.DoubleAnimation
  $a.From = $from; $a.To = $to
  $a.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds($ms))
  $ez = New-Object System.Windows.Media.Animation.CubicEase
  $ez.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
  $a.EasingFunction = $ez
  return $a
}

function Get-PopOrigin {
  # 图标在框的哪一角，缩放就从那一角长出来
  $ox = if ($script:dirX -eq 'right') { 0.0 } else { 1.0 }
  $oy = if ($script:dirY -eq 'down') { 0.0 } else { 1.0 }
  return @($ox, $oy)
}

function Set-PopAlpha([double]$ms, [double]$from, [double]$to) {
  # 只淡背景和文字层，绝不动图标：整块面板一起淡会把图标也弄没，看起来就是图标在闪
  foreach ($b in @($panel.Background, $panel.BorderBrush)) {
    if ($b -and -not $b.IsFrozen) { $b.BeginAnimation([System.Windows.Media.Brush]::OpacityProperty, (New-EaseAnim $ms $from $to)) }
  }
  $detail.BeginAnimation([System.Windows.UIElement]::OpacityProperty, (New-EaseAnim $ms $from $to))
}

function Set-PopScale([double]$ms, [double]$from, [double]$to) {
  # 缩放同样只给文字层；只用 ≤1 的值，不会裁掉内容
  $o = Get-PopOrigin
  $detail.RenderTransformOrigin = New-Object System.Windows.Point $o[0], $o[1]
  $st = $detail.RenderTransform
  if (-not ($st -is [System.Windows.Media.ScaleTransform])) {
    $st = New-Object System.Windows.Media.ScaleTransform $from, $from
    $detail.RenderTransform = $st
  }
  $st.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, (New-EaseAnim $ms $from $to))
  $st.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, (New-EaseAnim $ms $from $to))
}

function Start-PopIn { Set-PopScale 120 0.96 1.0; Set-PopAlpha 120 0.0 1.0 }

function Start-PopOut { Set-PopScale 90 1.0 0.97; Set-PopAlpha 90 1.0 0.0 }

function Cancel-PopOut {
  # 收缩动画刚播一半用户又回来了：反向补回去，不要直接硬切
  Set-PopScale 100 0.97 1.0
  Set-PopAlpha 100 0.0 1.0
}

function Reset-PanelAnim {
  # 清掉动画时钟：背景和文字层回到满透明（收起时窗口会整体不可见，图标不受影响）
  $detail.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
  $detail.RenderTransform = $null
  foreach ($b in @($panel.Background, $panel.BorderBrush)) {
    if ($b -and -not $b.IsFrozen) { $b.BeginAnimation([System.Windows.Media.Brush]::OpacityProperty, $null) }
  }
}

function Collapse-Widget {
  if (-not $script:expanded) { return }
  if ($script:collapsePending) { return }
  # 先播 110ms 收缩淡出，播完再改几何（改几何期间窗口整体不可见）
  $script:collapsePending = $true
  Start-PopOut
  $collapseTimer.Start()
}

function Collapse-Now {
  $collapseTimer.Stop()
  $script:collapsePending = $false
  if (-not $script:expanded) { return }
  $script:expanded = $false
  try { [MouseWatch]::Uninstall() } catch {}
  # 先真正把窗口变全透明并提交一帧，再改几何，中间不会露出过渡形状
  $win.Opacity = 0.0
  Flush-Render
  Apply-Layout
  Reset-PanelAnim
  if ($null -ne $script:anchorX) { $win.Left = [double]$script:anchorX }
  if ($null -ne $script:anchorY) { $win.Top = [double]$script:anchorY }
  Clamp-Window
  Flush-Render
  $win.Opacity = 1.0
  Flush-Render
}

function Expand-Widget {
  # 以图标左上角为锚点，框朝有空位的一侧长
  $script:anchorX = $win.Left
  $script:anchorY = $win.Top
  $script:expanded = $true
  $P = [double]$script:panelPad
  $S = [double]$script:iconSize
  $wa = [System.Windows.SystemParameters]::WorkArea

  # 0) 先变全透明并提交一帧；后面所有几何变化都在这层不可见的状态下完成
  $win.Opacity = 0.0
  Flush-Render

  # 1) 只排内容、不改窗口尺寸，量出框的宽高
  Set-ExpandedLayout 'right' 'down'
  $panel.InvalidateMeasure()
  $inf = New-Object System.Windows.Size ([double]::PositiveInfinity), ([double]::PositiveInfinity)
  $panel.Measure($inf) | Out-Null
  $W = [math]::Ceiling($panel.DesiredSize.Width)
  $H = [math]::Ceiling($panel.DesiredSize.Height)
  if ($W -le 1 -or $H -le 1) { $W = 246; $H = 168 }

  # 2) 选方向，并把最终坐标一次算完（含边界收敛），避免“先撑开再挪走”
  $dirX = 'right'; $dirY = 'down'
  if (($script:anchorX - $P + $W) -gt $wa.Right)  { $dirX = 'left' }
  if (($script:anchorY - $P + $H) -gt $wa.Bottom) { $dirY = 'up' }
  $left = if ($dirX -eq 'right') { $script:anchorX - $P } else { $script:anchorX + $S + $P - $W }
  $top  = if ($dirY -eq 'down')  { $script:anchorY - $P } else { $script:anchorY + $S + $P - $H }
  if ($left + $W -gt $wa.Right)  { $left = $wa.Right - $W }
  if ($top + $H -gt $wa.Bottom)  { $top = $wa.Bottom - $H }
  if ($left -lt $wa.Left) { $left = $wa.Left }
  if ($top -lt $wa.Top)   { $top = $wa.Top }

  # 3) 排版 + 一次性定位改尺寸（此时窗口不可见）
  Set-ExpandedLayout $dirX $dirY $W $H
  $win.Left = $left; $win.Top = $top
  $win.Width = $W; $win.Height = $H
  Flush-Render

  # 4) 内容已按最终尺寸画好，带着“从图标那角放大淡入”的动画恢复不透明
  Start-PopIn
  $win.Opacity = 1.0
  Flush-Render
  Refresh-Balance
  try {
    if (-not [MouseWatch]::Install()) { Write-Log 'mouse hook install failed' }
  } catch { Write-Log "mouse hook error: $_" }
}

function Clamp-Window {
  $wa = [System.Windows.SystemParameters]::WorkArea
  $w = $win.ActualWidth; $h = $win.ActualHeight
  if (-not $script:expanded) { $w = $script:iconSize; $h = $script:iconSize }
  if ($w -le 1) { $w = $win.Width }; if ($h -le 1) { $h = $win.Height }
  if ($win.Left + $w -gt $wa.Right)  { $win.Left = $wa.Right - $w }
  if ($win.Top + $h -gt $wa.Bottom)  { $win.Top = $wa.Bottom - $h }
  if ($win.Left -lt $wa.Left) { $win.Left = $wa.Left }
  if ($win.Top -lt $wa.Top)   { $win.Top = $wa.Top }
}
function Place-Window {
  $wa = [System.Windows.SystemParameters]::WorkArea
  if ($cfg.x -ge 0 -and $cfg.y -ge 0 -and $cfg.x -lt $wa.Width - 20 -and $cfg.y -lt $wa.Height - 20) {
    $win.Left = [double]$cfg.x; $win.Top = [double]$cfg.y
  } else {
    $win.Left = $wa.Right - $script:iconSize - 40
    $win.Top = $wa.Bottom - $script:iconSize - 160
  }
}

function Refresh-Balance {
  try {
    $b = Get-Balance
    $cur = if ($b.currency -eq 'CNY') { '¥' } else { '$' }
    $txtAmount.Text = '{0}{1:N2}' -f $cur, $b.total
    $vTotal.Text   = '{0}{1:N2}' -f $cur, $b.total
    $vGranted.Text = '{0}{1:N2}' -f $cur, $b.granted
    $vTopped.Text  = '{0}{1:N2}' -f $cur, $b.topped
    $hist = Add-Hist $b.total
    $s24 = Get-Spent $hist 24
    $s7  = Get-Spent $hist 168
    if ($null -eq $s24) { $vUsed24.Text = '记录中' } elseif ($s24 -lt 0) { $vUsed24.Text = '{0}{1:N2}' -f $cur, 0 } else { $vUsed24.Text = '{0}{1:N2}' -f $cur, $s24 }
    if ($null -eq $s7)  { $vUsed7.Text  = '记录中' } elseif ($s7 -lt 0)  { $vUsed7.Text  = '{0}{1:N2}' -f $cur, 0 } else { $vUsed7.Text  = '{0}{1:N2}' -f $cur, $s7 }
    if ($b.total -le 5) { $vTotal.Foreground = $brushBad } elseif ($b.total -le 20) { $vTotal.Foreground = $brushWarn } else { $vTotal.Foreground = $brushFg }
    if ($b.available) { $dot.Fill = $brushOk } else { $dot.Fill = $brushBad }
    $vTime.Text = (Get-Date -Format 'HH:mm:ss')
    Update-Phase
    Write-Log ("ok total={0} {1}" -f $b.total, $b.currency)
  } catch {
    $msg = "$_"
    Write-Log "refresh failed: $msg"
    $dot.Fill = $brushBad
    if ($msg -match 'no key') {
      $txtAmount.Text = '需 key'
      $vTime.Text = '未配置 key'
    } else {
      $txtAmount.Text = '离线'
      $vTime.Text = '刷新失败'
    }
  }
}

function Get-DpiScale {
  $d = 1.0
  try { $d = [System.Windows.PresentationSource]::FromVisual($win).CompositionTarget.TransformToDevice.M11 } catch {}
  if ($d -le 0) { $d = 1.0 }
  return $d
}

function Get-IconOrigin {
  $P = [double]$script:panelPad; $S = [double]$script:iconSize
  $ix = $win.Left; $iy = $win.Top
  if ($script:expanded) {
    $ix = if ($script:dirX -eq 'right') { $win.Left + $P } else { $win.Left + $win.Width - $P - $S }
    $iy = if ($script:dirY -eq 'down')  { $win.Top + $P }  else { $win.Top + $win.Height - $P - $S }
  }
  return @($ix, $iy)
}

function Place-Bubble {
  $o = Get-IconOrigin
  $ix = [double]$o[0]; $iy = [double]$o[1]
  $S = [double]$script:iconSize
  $wa = [System.Windows.SystemParameters]::WorkArea
  $td = (($iy - $wa.Top) -gt 60)

  # 尾巴方向变了（拖到屏幕顶部/底部）就重排内容
  if ($td -ne $script:bubbleTailDown) {
    $script:bubbleTailDown = $td
    if ($null -ne $script:bubCostTxt) {
      $bubble.Content = Build-Bubble $script:bubbleStyle $script:bubCostTxt $script:bubBalTxt $td
      $inf = New-Object System.Windows.Size ([double]::PositiveInfinity), ([double]::PositiveInfinity)
      $bubble.Content.Measure($inf) | Out-Null
      $bw2 = [math]::Ceiling($bubble.Content.DesiredSize.Width)
      $bh2 = [math]::Ceiling($bubble.Content.DesiredSize.Height)
      if ($bw2 -gt 1 -and $bh2 -gt 1) { $bubble.Width = $bw2; $bubble.Height = $bh2 }
    }
  }

  $bw = [double]$bubble.Width; $bh = [double]$bubble.Height
  $bx = $ix + $S / 2 - $bw / 2
  $by = if ($td) { $iy - $bh - 7 } else { $iy + $S + 7 }
  if ($by -lt $wa.Top) { $by = $iy + $S + 7 }
  if ($by + $bh -gt $wa.Bottom) { $by = $iy - $bh - 7 }
  if ($bx -lt $wa.Left) { $bx = $wa.Left }
  if ($bx + $bw -gt $wa.Right) { $bx = $wa.Right - $bw }

  $bubble.Left = $bx; $bubble.Top = $by
  $dpi = Get-DpiScale
  # 每个乘法都要单独括号：PS 里逗号优先级高于乘号
  $script:bubblePhys = @(($bx * $dpi), ($by * $dpi), (($bx + $bw) * $dpi), (($by + $bh) * $dpi))
}

function Update-BubblePosition {
  if (-not $bubble.IsVisible) { return }
  if ($script:bubbleFollow) { Place-Bubble }
}

function Show-Bubble([double]$cost, [double]$total) {
  $c = if ($cost -ge 0.01) { '¥{0:N2}' -f $cost } else { '¥{0:N4}' -f $cost }
  $b = '¥{0:N2}' -f $total

  $o = Get-IconOrigin
  $iy = [double]$o[1]
  $wa = [System.Windows.SystemParameters]::WorkArea
  $script:bubbleTailDown = (($iy - $wa.Top) -gt 60)
  $script:bubCostTxt = $c
  $script:bubBalTxt = $b

  $el = Build-Bubble $script:bubbleStyle $c $b $script:bubbleTailDown
  $bubble.Content = $el
  $inf = New-Object System.Windows.Size ([double]::PositiveInfinity), ([double]::PositiveInfinity)
  $el.Measure($inf) | Out-Null
  $bw = [math]::Ceiling($el.DesiredSize.Width)
  $bh = [math]::Ceiling($el.DesiredSize.Height)
  if ($bw -le 1) { $bw = 90 }
  if ($bh -le 1) { $bh = 34 }
  $bubble.Width = $bw; $bubble.Height = $bh

  $script:bubbleFollow = $false     # 先定位再打开跟随，避免初弹时跳位
  Place-Bubble
  # 淡入 + 从尾巴那侧轻微放大，别硬生生地冒出来
  $tailOr = if ($script:bubbleTailDown) { 1.0 } else { 0.0 }
  $el.RenderTransformOrigin = New-Object System.Windows.Point 0.5, $tailOr
  $bst = New-Object System.Windows.Media.ScaleTransform 0.9, 0.9
  $el.RenderTransform = $bst
  $bst.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, (New-EaseAnim 170 0.9 1.0))
  $bst.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, (New-EaseAnim 170 0.9 1.0))
  $bubble.BeginAnimation([System.Windows.Window]::OpacityProperty, (New-EaseAnim 170 0.0 1.0))
  $bubble.Show()
  $script:bubbleFollow = $true

  $dur = if ($null -ne $script:bubbleSec) { [double]$script:bubbleSec } else { [double]$cfg.bubbleSeconds }
  $script:bubbleUntil = (Get-Date).AddSeconds([math]::Max(2, $dur))
  $script:lastCost = $cost; $script:lastTotal = $total
  Write-Log ("bubble[{0}] cost={1:N4} total={2:N2} pos={3},{4} {5}x{6}" -f $script:bubbleStyle, $cost, $total, $bubble.Left, $bubble.Top, $bw, $bh)
}

function Hide-Bubble {
  try { $bubble.Hide() } catch {}
  $script:bubblePhys = $null
  $script:bubbleUntil = [datetime]::MinValue
}

function Point-InBubble([int]$x, [int]$y) {
  $r = $script:bubblePhys
  if (-not $r) { return $false }
  return ($x -ge $r[0] -and $x -le $r[2] -and $y -ge $r[1] -and $y -le $r[3])
}

# 每 watchSeconds 查一次余额；跌了就记进“本次”，安静 quietSeconds 后弹气泡
$script:watchBase  = $null
$script:burstCost  = 0.0
$script:lastDropAt = $null

function Watch-Balance {
  try { $b = Get-Balance } catch { return }
  $t = [double]$b.total
  if ($null -eq $script:watchBase) { $script:watchBase = $t; Write-Log ("watch base={0}" -f $t); return }
  $d = [double]$script:watchBase - $t
  if ($d -gt 0.0005) {
    $script:burstCost += $d
    Write-Log ("burst +{0:N4} -> {1:N4}" -f $d, $script:burstCost)
    $script:lastDropAt = Get-Date
    $script:watchBase = $t
  } elseif ($d -lt -0.0005) {
    # 充值：本次作废，重新起算
    $script:burstCost = 0.0
    $script:lastDropAt = $null
    $script:watchBase = $t
  } else {
    $script:watchBase = $t
  }
  if ($script:burstCost -gt 0 -and $null -ne $script:lastDropAt) {
    $quiet = [math]::Max(20, [double]$cfg.quietSeconds)
    if (((Get-Date) - $script:lastDropAt).TotalSeconds -ge $quiet) {
      Show-Bubble $script:burstCost $t
      $script:burstCost = 0.0
      $script:lastDropAt = $null
    }
  }
}

function Update-Phase {
  # 北京时间；注意 PowerShell 变量名不区分大小写，$h/$H 会互相覆盖，这里用 $hourNow/$barW/$barH
  $bj = [datetime]::UtcNow.AddHours(8)
  $day = $bj.Date
  $blocks = @(Get-PeakBlocks $day)
  $hourNow = $bj.Hour + $bj.Minute / 60.0 + $bj.Second / 3600.0

  $isPeak = $false; $nextAt = $null
  foreach ($b in $blocks) {
    if ($hourNow -ge $b.s -and $hourNow -lt $b.e) { $isPeak = $true; $nextAt = $b.e; break }
  }
  if (-not $isPeak) {
    $up = @($blocks | Where-Object { $_.s -gt $hourNow } | Sort-Object s)
    if ($up.Count -gt 0) { $nextAt = $up[0].s }
    else {
      for ($i = 1; $i -le 10; $i++) {
        $nb = @(Get-PeakBlocks $day.AddDays($i))
        if ($nb.Count -gt 0) { $nextAt = 24.0 * $i + $nb[0].s; break }
        if ($i -eq 10) { $nextAt = $hourNow }   # 极端兜底，不应发生
      }
    }
  }

  # 先四舍五入到分钟再拆时分，否则会出现“2小时60分”
  $leftSec = [int][math]::Round(($nextAt - $hourNow) * 3600)
  if ($leftSec -lt 0) { $leftSec = 0 }
  $tm = [int][math]::Floor($leftSec / 60)
  $t = if ($tm -ge 1440) {
    $d = [int][math]::Floor($tm / 1440); $hh2 = [int][math]::Floor(($tm % 1440) / 60)
    if ($hh2 -gt 0) { '{0}天{1}小时' -f $d, $hh2 } else { '{0}天' -f $d }
  } elseif ($tm -ge 60) {
    $hh2 = [int][math]::Floor($tm / 60); $mm2 = $tm % 60
    if ($mm2 -gt 0) { '{0}小时{1}分' -f $hh2, $mm2 } else { '{0}小时' -f $hh2 }
  } elseif ($tm -ge 1) {
    '{0}分' -f $tm
  } else {
    '{0}秒' -f $leftSec
  }

  if ($isPeak) {
    $txtPhase.Text = '高峰 · {0}后进入平价' -f $t
    $txtPhase.Foreground = $brushPeak
  } else {
    $txtPhase.Text = '平价 · {0}后进入高峰' -f $t
    $txtPhase.Foreground = $brushOffText
  }

  # 24 小时条：平价/高峰分段 + 当前时刻游标
  $barW = [double]$barCanvas.Width; $barH = [double]$barCanvas.Height
  $barCanvas.Children.Clear()
  $base = New-Object System.Windows.Shapes.Rectangle
  $base.Width = $barW; $base.Height = $barH; $base.Fill = $brushTrack
  [System.Windows.Controls.Canvas]::SetLeft($base, 0); [System.Windows.Controls.Canvas]::SetTop($base, 0)
  $barCanvas.Children.Add($base) | Out-Null

  $pieces = New-Object System.Collections.ArrayList
  $cur = 0.0
  foreach ($b in $blocks) {
    if ($b.s -gt $cur) { [void]$pieces.Add([pscustomobject]@{ s = $cur; e = $b.s; peak = $false }) }
    [void]$pieces.Add([pscustomobject]@{ s = $b.s; e = $b.e; peak = $true })
    $cur = $b.e
  }
  if ($cur -lt 24) { [void]$pieces.Add([pscustomobject]@{ s = $cur; e = 24.0; peak = $false }) }

  foreach ($p in $pieces) {
    $r = New-Object System.Windows.Shapes.Rectangle
    $r.Height = $barH
    $r.Width = [math]::Max(0.5, ($p.e - $p.s) / 24.0 * $barW)
    $r.Fill = if ($p.peak) { $brushPeak } else { $brushOff }
    [System.Windows.Controls.Canvas]::SetLeft($r, $p.s / 24.0 * $barW)
    [System.Windows.Controls.Canvas]::SetTop($r, 0)
    $lab = if ($p.peak) { '高峰' } else { '平价' }
    $r.ToolTip = '{0}  {1:00}:{2:00}–{3:00}:{4:00}' -f $lab, [int][math]::Floor($p.s), [int](($p.s % 1) * 60), [int][math]::Floor($p.e), [int](($p.e % 1) * 60)
    $barCanvas.Children.Add($r) | Out-Null
  }

  # 亮绿竖线：高出条带上下，一眼看出现在落在哪个时段
  $nowMark = New-Object System.Windows.Shapes.Rectangle
  $nowMark.Width = 4; $nowMark.Height = $barH + 8; $nowMark.Fill = $brushNow
  $nowMark.RadiusX = 2; $nowMark.RadiusY = 2
  [System.Windows.Controls.Canvas]::SetLeft($nowMark, [math]::Min($barW - 4, [math]::Max(0, $hourNow / 24.0 * $barW - 2)))
  [System.Windows.Controls.Canvas]::SetTop($nowMark, -4)
  $nowMark.ToolTip = '现在 {0:HH:mm}' -f $bj
  $barCanvas.Children.Add($nowMark) | Out-Null
}

# ---------------- interaction ----------------
$script:downPt = $null
$script:suppressClick = $false
$script:dragging = $false
$script:resizing = $false
$script:wheelAt = (Get-Date).AddSeconds(-10)
$script:hoverIn = 0     # 光标停在图标上的连续拍数
$script:hoverOut = 0    # 光标离开展开框的连续拍数
$script:collapsePending = $false   # 正在播收缩动画，几何还没改
$script:keyDialogOpen = $false     # 设置 API Key 的对话框开着，悬停和点框外收起都让路
$panel.Add_MouseLeftButtonDown({ $script:downPt = $_.GetPosition($win); $script:suppressClick = $false })
$panel.Add_MouseMove({
  if ($_.LeftButton -eq 'Pressed' -and $script:downPt) {
    $p = $_.GetPosition($win)
    if ([math]::Abs($p.X - $script:downPt.X) -gt 4 -or [math]::Abs($p.Y - $script:downPt.Y) -gt 4) {
      $script:suppressClick = $true
      $script:downPt = $null
      $script:dragging = $true
      try { $win.DragMove() } catch { Write-Log "dragmove failed: $_" }
      $script:dragging = $false
      Clamp-Window
      if ($script:expanded) {
        # 展开态拖动：记住的是图标位置，收起时才回到这里
        $io = Get-IconOrigin
        $script:anchorX = [double]$io[0]; $script:anchorY = [double]$io[1]
        $cfg.x = [int]$io[0]; $cfg.y = [int]$io[1]
      } else {
        $cfg.x = [int]$win.Left; $cfg.y = [int]$win.Top
      }
      Save-Cfg
    }
  }
})
$panel.Add_MouseLeftButtonUp({
  # 主要靠悬停展开；点一下只是更快的入口，点框内任何位置都不收起
  if (-not $script:suppressClick -and -not $script:expanded) {
    Expand-Widget
  }
  $script:downPt = $null
  $script:suppressClick = $false
})
$panel.Add_MouseWheel({
  $script:wheelAt = Get-Date      # 刚滚过滚轮，1.2 秒内不因悬停弹开
  if ($script:expanded) { return }
  $step = if ($_.Delta -gt 0) { 8 } else { -8 }
  Set-IconSize ($script:iconSize + $step)
  if (-not $script:expanded) { $grip.Visibility = 'Visible' }
})

$panel.Add_MouseEnter({ if (-not $script:expanded) { $grip.Visibility = 'Visible' } })
$panel.Add_MouseLeave({ if (-not $script:resizing) { $grip.Visibility = 'Collapsed' } })

$grip.Add_MouseLeftButtonDown({
  $script:suppressClick = $true
  $script:resizing = $true
  $script:resizeStartSize = $script:iconSize
  $script:dpi = 1.0
  try { $script:dpi = [System.Windows.PresentationSource]::FromVisual($win).CompositionTarget.TransformToDevice.M11 } catch {}
  if ($script:dpi -le 0) { $script:dpi = 1.0 }
  $script:resizeStartPt = $win.PointToScreen([System.Windows.Input.Mouse]::GetPosition($win))
  $grip.CaptureMouse() | Out-Null
  $_.Handled = $true
})
$grip.Add_MouseMove({
  if (-not $script:resizing) { return }
  $pt = $win.PointToScreen([System.Windows.Input.Mouse]::GetPosition($win))
  $d = ($pt.X - $script:resizeStartPt.X) / $script:dpi
  $newSize = [math]::Min(180, [math]::Max(40, $script:resizeStartSize + $d))
  if ([math]::Abs($newSize - $script:iconSize) -ge 1) {
    $script:iconSize = $newSize
    Apply-Layout
  }
  $_.Handled = $true
})
$grip.Add_MouseLeftButtonUp({
  if ($script:resizing) {
    $grip.ReleaseMouseCapture()
    $script:resizing = $false
    $script:iconSize = [math]::Round($script:iconSize)
    $cfg.size = [int]$script:iconSize
    Save-Cfg
    Apply-Layout
    Clamp-Window
  }
  $script:suppressClick = $true
  $_.Handled = $true
})

function Set-IconSize([double]$sz) {
  $script:iconSize = [math]::Min(180, [math]::Max(40, $sz))
  $cfg.size = [int]$script:iconSize
  Save-Cfg
  if ($script:expanded) { $script:expanded = $false }
  Reset-PanelAnim
  Apply-Layout
  Clamp-Window
}

[MouseWatch]::OnDown = [Action[int, int]]{
  param($mx, $my)
  $script:hookPt = @($mx, $my)
  try {
    $win.Dispatcher.BeginInvoke([Action]{
      if ($script:keyDialogOpen) { return }
      if (-not $script:expanded) { return }
      if ($menu.IsOpen) { return }
      $hx = $script:hookPt[0]; $hy = $script:hookPt[1]
      if (Point-InBubble $hx $hy) { return }
      if (-not (Point-InWidget $hx $hy)) { Collapse-Widget }
    }) | Out-Null
  } catch {}
}

$menu = New-Object System.Windows.Controls.ContextMenu
$miRefresh = New-Object System.Windows.Controls.MenuItem; $miRefresh.Header = '立即刷新'
$miRefresh.add_Click({ Refresh-Balance })
$miKey = New-Object System.Windows.Controls.MenuItem; $miKey.Header = '设置 API Key…'
$miKey.add_Click({ Show-KeyDialog })
$miAuto = New-Object System.Windows.Controls.MenuItem
$miAuto.Header = '开机自动启动'
$miAuto.IsCheckable = $true
$startup = Join-Path ([Environment]::GetFolderPath('Startup')) 'DeepSeekWidget.lnk'
$miAuto.IsChecked = Test-Path $startup
$miAuto.add_Click({
  try {
    if (Test-Path $startup) { Remove-Item $startup -Force }
    else {
      $ws = New-Object -ComObject WScript.Shell
      $sc = $ws.CreateShortcut($startup)
      $sc.TargetPath = (Join-Path $root 'start-hidden.vbs')
      $sc.WorkingDirectory = $root
      $sc.Save()
    }
    $miAuto.IsChecked = Test-Path $startup
  } catch { Write-Log "autostart failed: $_" }
})
$miSize = New-Object System.Windows.Controls.MenuItem; $miSize.Header = '图标大小'
foreach ($sz in 48, 64, 80, 100, 128, 160) {
  $mi = New-Object System.Windows.Controls.MenuItem
  $mi.Header = "$sz px"
  if ([int]$script:iconSize -eq $sz) { $mi.IsChecked = $true }
  $mi.Tag = $sz
  $mi.add_Click({ Set-IconSize ([double]$this.Tag) })
  $miSize.Items.Add($mi) | Out-Null
}
$miQuit = New-Object System.Windows.Controls.MenuItem; $miQuit.Header = '退出'
$miQuit.add_Click({ $win.Close() })
$menu.Items.Add($miRefresh) | Out-Null
$menu.Items.Add($miKey) | Out-Null
$miStyle = New-Object System.Windows.Controls.MenuItem; $miStyle.Header = '气泡样式'
foreach ($k in $script:styleNames.Keys) {
  $mi = New-Object System.Windows.Controls.MenuItem
  $mi.Header = $script:styleNames[$k]
  $mi.Tag = $k
  $mi.IsCheckable = $true
  $mi.IsChecked = ($k -eq $script:bubbleStyle)
  $mi.add_Click({ Set-BubbleStyle ([string]$this.Tag) })
  $miStyle.Items.Add($mi) | Out-Null
}
# 气泡延迟：余额停下多久算“这一轮结束”。改动立即生效，Watch-Balance 每拍都读配置。
$miQuietValues = @(30, 45, 60, 90)
$script:miQuiet = New-Object System.Windows.Controls.MenuItem
$script:miQuiet.Header = '气泡延迟'
foreach ($q in $miQuietValues) {
  $mi = New-Object System.Windows.Controls.MenuItem
  $mi.Header = "$q 秒"
  $mi.Tag = $q
  $mi.IsCheckable = $true
  $mi.IsChecked = ([double]$cfg.quietSeconds -eq [double]$q)
  $mi.add_Click({ Set-Quiet ([double]$this.Tag) })
  $script:miQuiet.Items.Add($mi) | Out-Null
}
$miPreview = New-Object System.Windows.Controls.MenuItem; $miPreview.Header = '预览气泡'
$miPreview.add_Click({
  $c = if ($null -ne $script:lastCost) { [double]$script:lastCost } else { 0.0843 }
  $t = if ($null -ne $script:lastTotal) { [double]$script:lastTotal } else { 58.53 }
  Show-Bubble $c $t
})
$menu.Items.Add($miStyle) | Out-Null
$menu.Items.Add($script:miQuiet) | Out-Null
$menu.Items.Add($miPreview) | Out-Null
$menu.Items.Add($miSize) | Out-Null
$menu.Items.Add($miAuto) | Out-Null
$menu.Items.Add((New-Object System.Windows.Controls.Separator)) | Out-Null
$menu.Items.Add($miQuit) | Out-Null
$panel.ContextMenu = $menu

# ---------------- API Key 设置 ----------------
# 首次运行没有 key 时自动弹；右键「设置 API Key」可以随时换。
# 先验证再落盘：验证失败不保存，避免存进一个打不通的 key。
function Show-KeyDialog {
  if ($script:keyDialogOpen) { return }
  $script:keyDialogOpen = $true
  try {
    $dlg = New-Object System.Windows.Window
    $dlg.Title = 'DeepSeek 余额挂件 - 设置 API Key'
    $dlg.Width = 470
    $dlg.SizeToContent = 'Height'
    $dlg.WindowStartupLocation = 'CenterScreen'
    $dlg.Topmost = $true
    $dlg.ResizeMode = 'NoResize'
    $dlg.Background = (Br 255 250 247 253)
    $dlg.FontFamily = $font
    $dlg.FontSize = 12

    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Margin = New-Object System.Windows.Thickness 18, 16, 18, 16
    $dlg.Content = $sp

    function Add-KeyText([string]$t, [double]$size, $brush, [string]$weight, [double]$top) {
      $tb = New-Object System.Windows.Controls.TextBlock
      $tb.Text = $t; $tb.FontSize = $size; $tb.Foreground = $brush
      $tb.FontWeight = $weight; $tb.TextWrapping = 'Wrap'
      $tb.Margin = New-Object System.Windows.Thickness 0, $top, 0, 0
      $sp.Children.Add($tb) | Out-Null
      return $tb
    }

    Add-KeyText 'DeepSeek API Key' 13 $brushFg 'Bold' 0 | Out-Null
    Add-KeyText '粘贴 sk- 开头的 Key。只保存在本机 key.dat，用当前 Windows 账户加密；换电脑或换账户要重新填。' 11 $brushDim 'Normal' 5 | Out-Null
    Add-KeyText '获取地址：platform.deepseek.com/api_keys' 11 $brushDim 'Normal' 3 | Out-Null

    $box = New-Object System.Windows.Controls.PasswordBox
    $box.Margin = New-Object System.Windows.Thickness 0, 10, 0, 0
    $box.Padding = New-Object System.Windows.Thickness 8, 6, 8, 6
    $box.FontFamily = $font
    $box.Background = [System.Windows.Media.Brushes]::White
    $sp.Children.Add($box) | Out-Null

    $hint = Add-KeyText ' ' 11 $brushBad 'Normal' 6

    $row = New-Object System.Windows.Controls.StackPanel
    $row.Orientation = 'Horizontal'
    $row.HorizontalAlignment = 'Right'
    $row.Margin = New-Object System.Windows.Thickness 0, 10, 0, 0
    $sp.Children.Add($row) | Out-Null

    $btnCancel = New-Object System.Windows.Controls.Button
    $btnCancel.Content = '稍后'
    $btnCancel.MinWidth = 72
    $btnCancel.Padding = New-Object System.Windows.Thickness 10, 4, 10, 4
    $btnOk = New-Object System.Windows.Controls.Button
    $btnOk.Content = '保存并验证'
    $btnOk.MinWidth = 96
    $btnOk.Padding = New-Object System.Windows.Thickness 10, 4, 10, 4
    $btnOk.Margin = New-Object System.Windows.Thickness 8, 0, 0, 0
    $btnOk.IsDefault = $true
    $row.Children.Add($btnCancel) | Out-Null
    $row.Children.Add($btnOk) | Out-Null

    $btnCancel.add_Click({ $dlg.Close() })
    $btnOk.add_Click({
      $k = $box.Password.Trim()
      if (-not $k) { $hint.Text = '请先粘贴 API Key'; return }
      if ($k -notmatch '^sk-') { $hint.Text = 'Key 应以 sk- 开头，别把空格或引号一起粘进来'; return }
      $hint.Text = '验证中…'
      try { $null = Get-Balance $k } catch { $hint.Text = "验证失败：$($_.Exception.Message)"; return }
      try { Save-Key $k } catch { $hint.Text = "保存失败：$_"; return }
      $cfg.keyFile = (Join-Path $root 'key.dat')
      Save-Cfg
      $dlg.Close()
      Refresh-Balance
    })

    $dlg.Add_Loaded({ $box.Focus() | Out-Null })
    $dlg.ShowDialog() | Out-Null
  } finally {
    $script:keyDialogOpen = $false
  }
}

$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMinutes([math]::Max(1, [double]$cfg.refreshMinutes))
$timer.add_Tick({ Refresh-Balance })

# 时段条每 20 秒走一次，倒计时不会停
$phaseTimer = New-Object System.Windows.Threading.DispatcherTimer
$phaseTimer.Interval = [TimeSpan]::FromSeconds(20)
$phaseTimer.add_Tick({ Update-Phase })

# 余额变动监视 + 气泡自动消失
$watchTimer = New-Object System.Windows.Threading.DispatcherTimer
$watchTimer.Interval = [TimeSpan]::FromSeconds([math]::Max(15, [double]$cfg.watchSeconds))
$watchTimer.add_Tick({ Watch-Balance })

$bubbleTimer = New-Object System.Windows.Threading.DispatcherTimer
$bubbleTimer.Interval = [TimeSpan]::FromMilliseconds(400)
$bubbleTimer.add_Tick({
  if ($bubble.IsVisible -and (Get-Date) -gt $script:bubbleUntil) { Hide-Bubble }
})

# 悬停展开 / 移开收起。用光标轮询而不是 MouseEnter/MouseLeave：
# 展开要改窗口尺寸和位置，WPF 会在这时误报 Leave，一误报就立刻收，闪个不停。
$hoverTimer = New-Object System.Windows.Threading.DispatcherTimer
$hoverTimer.Interval = [TimeSpan]::FromMilliseconds(100)
$hoverTimer.add_Tick({
  if ($script:keyDialogOpen) { return }
  if ($script:dragging -or $script:resizing -or $menu.IsOpen) {
    $script:hoverIn = 0; $script:hoverOut = 0; return
  }
  $c = [System.Windows.Forms.Cursor]::Position
  $cx = [int]$c.X; $cy = [int]$c.Y
  if ($script:collapsePending) {
    # 收着收着又回来了：把动画反向补回去，别硬切
    if ((Point-InWidget $cx $cy) -or (Point-InBubble $cx $cy)) { $script:collapseTimer.Stop(); $script:collapsePending = $false; Cancel-PopOut }
    return
  }
  if (-not $script:expanded) {
    # 指针压在缩放手柄上时不展开，否则手柄刚出现就被框盖住，没法拖
    $onIcon = (Point-InIcon $cx $cy) -and -not (Point-InGrip $cx $cy)
    if ($onIcon) { $script:hoverIn = $script:hoverIn + 1 } else { $script:hoverIn = 0 }
    if ($script:hoverIn -ge 1 -and ((Get-Date) - $script:wheelAt).TotalSeconds -gt 1.2) { Expand-Widget }
  } else {
    if ((Point-InWidget $cx $cy) -or (Point-InBubble $cx $cy)) { $script:hoverOut = 0 }
    else { $script:hoverOut = $script:hoverOut + 1 }
    if ($script:hoverOut -ge 2) { Collapse-Widget; $script:hoverOut = 0 }
  }
})

# 收缩动画的收尾：动画播完再改几何
$collapseTimer = New-Object System.Windows.Threading.DispatcherTimer
$collapseTimer.Interval = [TimeSpan]::FromMilliseconds(95)
$collapseTimer.add_Tick({ Collapse-Now })

$win.Dispatcher.add_UnhandledException({
  param($s, $e)
  try { Write-Log ("DISPATCHER FATAL: {0} @ {1}" -f $e.Exception.Message, $e.Exception.InvocationInfo.PositionMessage) } catch { Write-Log ("DISPATCHER FATAL: {0}" -f $e.Exception) }
  $e.Handled = $true
})

$win.Add_Loaded({
  Place-Window
  Apply-Layout
  Clamp-Window
  if (-not (Get-Key)) { Show-KeyDialog }
  Refresh-Balance
  Update-Phase
  if ($script:expanded) { Expand-Widget }
  $timer.Start()
  $phaseTimer.Start()
  $watchTimer.Start()
  $bubbleTimer.Start()
  $hoverTimer.Start()
  if ($TestBubble) { Show-Bubble 0.1234 59.20; $script:bubbleUntil = (Get-Date).AddSeconds(60) }
  if ($TestStyle) { $script:bubbleStyle = $TestStyle; $script:bubbleSec = 60; Show-Bubble 0.0843 58.53 }
  if ($TestBurst) { $cfg.watchSeconds = 10; $cfg.quietSeconds = 12; $cfg.bubbleSeconds = 40; $watchTimer.Interval = [TimeSpan]::FromSeconds(10) }
})

$bubble.Add_MouseLeftButtonUp({ Hide-Bubble })
$win.Add_LocationChanged({ Update-BubblePosition })
$win.Add_SizeChanged({ Update-BubblePosition })
$win.Add_Closed({ try { [MouseWatch]::Uninstall() } catch {}; try { $bubble.Close() } catch {} })

Write-Log 'widget start'
[void]$win.ShowDialog()
Write-Log 'widget exit'
