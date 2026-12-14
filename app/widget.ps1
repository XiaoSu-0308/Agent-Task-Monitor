<#
  DshTaskWidget — desktop surface.

  A borderless, always-on-top card pinned to a corner of the primary work area.
  It renders %LOCALAPPDATA%\DshTaskWidget\state.json (written once a second by
  the dsh-task-widget plugin) and hides itself when no task is live.

  One instance per desktop (global mutex). Closing the window exits the process
  so the launcher / plugin can start a fresh one.

  Features: per-row status dots with a breathing pulse while running, colour
  transitions on status change, collapse after `maxRows`, dark mode following
  Windows, drag to move (position remembered in config.json), double-click a row
  to bring the DSH window forward.
#>
param(
  [string]$StatePath = (Join-Path $env:LOCALAPPDATA 'DshTaskWidget\state.json'),
  [string]$PreviewPath = '',
  [string]$Theme = '',
  [switch]$SelfTest
)

$ProjectDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$Config = @{ corner = 'top-right'; margin = 18; width = 344; maxRows = 5; theme = 'auto'; position = $null }
# One config per user, shared by every copy of this script (the project copy
# launched by the desktop shortcut and the copy bundled with the DSH plugin).
# The old per-directory lookup meant a drag saved the position into a file the
# other copy never read, so the card seemed to forget where it was.
$ConfigPath = Join-Path $env:LOCALAPPDATA 'DshTaskWidget\config.json'
if (-not (Test-Path -LiteralPath $ConfigPath)) {
  foreach ($legacyConfig in @((Join-Path (Split-Path -Parent $ProjectDir) 'config.json'), (Join-Path $ProjectDir 'config.json'))) {
    if (Test-Path -LiteralPath $legacyConfig) { Copy-Item -LiteralPath $legacyConfig -Destination $ConfigPath -Force; break }
  }
}
if (Test-Path -LiteralPath $ConfigPath) {
  try {
    $raw = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($key in @('corner', 'margin', 'width', 'maxRows', 'theme', 'position')) {
      if ($raw.PSObject.Properties.Name -contains $key -and $raw.$key -ne $null) { $Config[$key] = $raw.$key }
    }
  } catch { }
}
if ($Theme -ne '') { $Config.theme = $Theme }

# --- Win32 helpers: DPI awareness + activate the DSH window ------------------
try {
  Add-Type -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

namespace DshTaskWidget {
  public static class Win {
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr lp);
    delegate bool EnumProc(IntPtr h, IntPtr lp);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern bool AttachThreadInput(uint attach, uint attachTo, bool attachFlag);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);

    public static void EnableDpiAwareness() {
      try { if (SetProcessDpiAwarenessContext(new IntPtr(-4))) return; } catch {}
      try { SetProcessDPIAware(); } catch {}
    }

    private static IntPtr target = IntPtr.Zero;
    private static string wanted = "";

    public static bool Activate(string processNamePart) {
      wanted = processNamePart;
      target = IntPtr.Zero;
      EnumWindows(new EnumProc(onWindow), IntPtr.Zero);
      if (target == IntPtr.Zero) return false;
      if (IsIconic(target)) ShowWindow(target, 9);
      ShowWindow(target, 5);
      if (SetForegroundWindow(target)) return true;
      // Foreground lock workaround: temporarily attach to the current foreground thread.
      uint fgPid;
      IntPtr fg = GetForegroundWindow();
      GetWindowThreadProcessId(fg, out fgPid);
      uint fgThread = GetWindowThreadProcessId(fg, out fgPid);
      uint me = GetCurrentThreadId();
      AttachThreadInput(me, fgThread, true);
      bool ok = SetForegroundWindow(target);
      AttachThreadInput(me, fgThread, false);
      return ok;
    }

    private static bool onWindow(IntPtr h, IntPtr lp) {
      if (!IsWindowVisible(h)) return true;
      var sb = new StringBuilder(256);
      if (GetWindowTextW(h, sb, 256) <= 0) return true;
      uint pid;
      GetWindowThreadProcessId(h, out pid);
      Process p = null;
      try { p = Process.GetProcessById((int)pid); } catch { return true; }
      if (p == null) return true;
      if (p.ProcessName.IndexOf(wanted, StringComparison.OrdinalIgnoreCase) >= 0) {
        target = h;
        return false;
      }
      return true;
    }
  }
}
'@
  [DshTaskWidget.Win]::EnableDpiAwareness()
} catch { }

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms

# --- log (rotates at 1 MB, throttles identical storm lines) -----------------
$LogPath = Join-Path (Split-Path -Parent $StatePath) 'widget.log'
function Write-Log([string]$Message) {
  try {
    $now = Get-Date
    if (Test-Path -LiteralPath $LogPath) {
      $info = Get-Item -LiteralPath $LogPath
      if ($info.Length -gt 1MB) {
        $keep = @(Get-Content -LiteralPath $LogPath -Tail 500 -Encoding UTF8)
        [System.IO.File]::WriteAllLines($LogPath, $keep, (New-Object System.Text.UTF8Encoding($false)))
      }
      # A respawn storm (several processes killed by the mutex) must not flood
      # the log: identical consecutive messages are kept once per minute.
      $tail = @(Get-Content -LiteralPath $LogPath -Tail 1 -Encoding UTF8)
      if ($tail.Count -gt 0 -and $tail[0] -match '^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d) (.*)$') {
        if ($Matches[2] -eq $Message) {
          $last = [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', $null)
          if (($now - $last).TotalSeconds -lt 60) { return }
        }
      }
    }
    $entry = '{0:yyyy-MM-dd HH:mm:ss} {1}' -f $now, $Message
    [System.IO.File]::AppendAllText($LogPath, $entry + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false)))
  } catch { }
}

$StateDir = Split-Path -Parent $StatePath
$PidPath = Join-Path $StateDir 'widget.pid'
$DisabledPath = Join-Path $StateDir 'disabled'

if (-not $SelfTest -and (Test-Path -LiteralPath $DisabledPath)) {
  Write-Log 'disabled marker present; exiting'
  try { Remove-Item -LiteralPath $PidPath -Force -ErrorAction SilentlyContinue } catch { }
  exit 0
}

if (-not $SelfTest) {
  $script:Mutex = New-Object System.Threading.Mutex($false, 'Global\DshTaskWidgetWindow')
  if (-not $script:Mutex.WaitOne(0)) {
    Write-Log 'another instance is already running; exiting'
    exit 0
  }
  try { Set-Content -LiteralPath $PidPath -Value $PID -Encoding ASCII } catch { }
}

$script:Closed = $false
$script:StaleAfterMs = 20000
$script:ExitAfterMs = 900000
$script:EmptySince = [DateTime]::UtcNow
$script:RowMap = @{}
$script:LastSignature = ''
$script:NeedLayout = $true
$script:Placed = $false
$script:Expanded = $false
$script:LastGoodRows = @()
$script:LastGoodAt = [DateTime]::MinValue
$script:KnownIds = @{}
$script:Dark = $false
$script:LastThemeCheck = [DateTime]::MinValue

function Get-State {
  try {
    if (-not (Test-Path -LiteralPath $StatePath)) { return $null }
    return (Get-Content -LiteralPath $StatePath -Raw -Encoding UTF8) | ConvertFrom-Json
  } catch { return $null }
}

function Get-StatusColor([string]$Status) {
  switch ($Status) {
    'running'   { return [System.Windows.Media.Color]::FromRgb(0x2F, 0x6B, 0xE8) }
    'stopping'  { return [System.Windows.Media.Color]::FromRgb(0xE8, 0x9B, 0x2F) }
    'completed' { return [System.Windows.Media.Color]::FromRgb(0x1E, 0x9E, 0x5A) }
    'failed'    { return [System.Windows.Media.Color]::FromRgb(0xD9, 0x3A, 0x3A) }
    default     { return [System.Windows.Media.Color]::FromRgb(0x94, 0x9A, 0xA6) }
  }
}

function Get-StatusText([string]$Status) {
  switch ($Status) {
    'running'   { return '执行中' }
    'stopping'  { return '正在停止' }
    'completed' { return '执行完毕' }
    'failed'    { return '失败' }
    default     { return '已取消' }
  }
}

function Format-Duration($Milliseconds) {
  if ($Milliseconds -eq $null) { return '' }
  $ms = [double]$Milliseconds
  if ($ms -lt 0) { $ms = 0 }
  $total = [int][Math]::Floor($ms / 1000)
  if ($total -lt 60) { return ('{0}s' -f $total) }
  $minutes = [int][Math]::Floor($total / 60)
  if ($minutes -lt 60) { return ('{0}m{1:00}s' -f $minutes, ($total % 60)) }
  $hours = [int][Math]::Floor($minutes / 60)
  if ($hours -lt 24) { return ('{0}h{1:00}m' -f $hours, ($minutes % 60)) }
  return ('{0}d{1}h' -f [int][Math]::Floor($hours / 24), ($hours % 24))
}

function Get-ElapsedText($job, [int64]$Now) {
  if ($job.startedAt -ne $null -and [int64]$job.startedAt -gt 0) {
    if ($job.status -eq 'running' -or $job.status -eq 'stopping') {
      return Format-Duration ([Math]::Max(0, $Now - [int64]$job.startedAt))
    }
    if ($job.finishedAt -ne $null -and [int64]$job.finishedAt -gt 0) {
      return Format-Duration ([Math]::Max(0, [int64]$job.finishedAt - [int64]$job.startedAt))
    }
  }
  return ''
}

# --- palette (mutable brushes so the theme can be switched live) --------------
function New-MutableBrush([string]$Hex) {
  $brush = New-Object System.Windows.Media.SolidColorBrush
  $brush.Color = [System.Windows.Media.ColorConverter]::ConvertFromString($Hex)
  return $brush
}

$bgBrush = New-MutableBrush '#FFFFFF'
$borderBrush = New-MutableBrush '#E6E9EF'
$titleBrush = New-MutableBrush '#1C2430'
$nameBrush = New-MutableBrush '#2B3442'
$mutedBrush = New-MutableBrush '#8B93A1'
$dividerBrush = New-MutableBrush '#EEF1F5'
$cardFont = New-Object System.Windows.Media.FontFamily 'Microsoft YaHei UI, Segoe UI'

function Apply-Palette {
  if ($script:Dark) {
    $bgBrush.Color = [System.Windows.Media.Color]::FromRgb(0x1E, 0x1F, 0x22)
    $borderBrush.Color = [System.Windows.Media.Color]::FromRgb(0x34, 0x37, 0x3D)
    $titleBrush.Color = [System.Windows.Media.Color]::FromRgb(0xF2, 0xF4, 0xF7)
    $nameBrush.Color = [System.Windows.Media.Color]::FromRgb(0xE6, 0xE9, 0xEF)
    $mutedBrush.Color = [System.Windows.Media.Color]::FromRgb(0x9A, 0xA1, 0xAC)
    $dividerBrush.Color = [System.Windows.Media.Color]::FromRgb(0x30, 0x33, 0x38)
    if ($shadow) {
      $shadow.Color = [System.Windows.Media.Color]::FromRgb(0x00, 0x00, 0x00)
      $shadow.Opacity = 0.55
    }
  } else {
    $bgBrush.Color = [System.Windows.Media.Color]::FromRgb(0xFF, 0xFF, 0xFF)
    $borderBrush.Color = [System.Windows.Media.Color]::FromRgb(0xE6, 0xE9, 0xEF)
    $titleBrush.Color = [System.Windows.Media.Color]::FromRgb(0x1C, 0x24, 0x30)
    $nameBrush.Color = [System.Windows.Media.Color]::FromRgb(0x2B, 0x34, 0x42)
    $mutedBrush.Color = [System.Windows.Media.Color]::FromRgb(0x8B, 0x93, 0xA1)
    $dividerBrush.Color = [System.Windows.Media.Color]::FromRgb(0xEE, 0xF1, 0xF5)
    if ($shadow) {
      $shadow.Color = [System.Windows.Media.Color]::FromRgb(0x0F, 0x17, 0x2A)
      $shadow.Opacity = 0.22
    }
  }
}

function Test-SystemDark {
  try {
    $value = (Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name 'AppsUseLightTheme' -ErrorAction Stop).AppsUseLightTheme
    return ([int]$value -eq 0)
  } catch { return $false }
}

function Resolve-Theme {
  $setting = [string]$Config.theme
  if ($setting -eq 'dark') { return $true }
  if ($setting -eq 'light') { return $false }
  return (Test-SystemDark)
}

# --- window -----------------------------------------------------------------
$window = New-Object System.Windows.Window
$window.WindowStyle = [System.Windows.WindowStyle]::None
$window.AllowsTransparency = $true
$window.Background = [System.Windows.Media.Brushes]::Transparent
$window.Topmost = $true
$window.ShowInTaskbar = $false
$window.Title = 'Agent Task Monitor'
$window.ShowActivated = $false
$window.ResizeMode = [System.Windows.ResizeMode]::NoResize
$window.WindowStartupLocation = [System.Windows.WindowStartupLocation]::Manual
$window.SizeToContent = [System.Windows.SizeToContent]::Height
$window.UseLayoutRounding = $true
$window.Width = [double]$Config.width
[System.Windows.Media.TextOptions]::SetTextFormattingMode($window, [System.Windows.Media.TextFormattingMode]::Display)

$card = New-Object System.Windows.Controls.Border
$card.Background = $bgBrush
$card.BorderBrush = $borderBrush
$card.BorderThickness = New-Object System.Windows.Thickness 1
$card.CornerRadius = New-Object System.Windows.CornerRadius 14
$card.Margin = New-Object System.Windows.Thickness ([double]$Config.margin)
$card.MinWidth = 300
$card.SnapsToDevicePixels = $true
$card.Padding = New-Object System.Windows.Thickness 16, 12, 16, 12

$shadow = New-Object System.Windows.Media.Effects.DropShadowEffect
$shadow.BlurRadius = 18
$shadow.ShadowDepth = 4
$shadow.Direction = 270
$shadow.Opacity = 0.22
$shadow.Color = [System.Windows.Media.Color]::FromRgb(0x0F, 0x17, 0x2A)
$card.Effect = $shadow

$root = New-Object System.Windows.Controls.StackPanel
$card.Child = $root

$header = New-Object System.Windows.Controls.Grid
$titleBlock = New-Object System.Windows.Controls.TextBlock
$titleBlock.Text = 'Agent Task Monitor'
$titleBlock.FontFamily = $cardFont
$titleBlock.FontSize = 13.5
$titleBlock.FontWeight = [System.Windows.FontWeights]::SemiBold
$titleBlock.Foreground = $titleBrush
$titleBlock.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
[System.Windows.Controls.Grid]::SetColumn($titleBlock, 0)
$header.Children.Add($titleBlock) | Out-Null

$summaryLabel = New-Object System.Windows.Controls.TextBlock
$summaryLabel.Text = ''
$summaryLabel.FontFamily = $cardFont
$summaryLabel.FontSize = 11.5
$summaryLabel.Foreground = $mutedBrush
$summaryLabel.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Right
$summaryLabel.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
[System.Windows.Controls.Grid]::SetColumn($summaryLabel, 1)
$header.Children.Add($summaryLabel) | Out-Null
$root.Children.Add($header) | Out-Null

$dividerLine = New-Object System.Windows.Controls.Border
$dividerLine.Height = 1
$dividerLine.Background = $dividerBrush
$dividerLine.Margin = New-Object System.Windows.Thickness 0, 8, 0, 6
$root.Children.Add($dividerLine) | Out-Null

$items = New-Object System.Windows.Controls.StackPanel
$scroll = New-Object System.Windows.Controls.ScrollViewer
$scroll.Content = $items
$scroll.VerticalScrollBarVisibility = [System.Windows.Controls.ScrollBarVisibility]::Auto
$scroll.HorizontalScrollBarVisibility = [System.Windows.Controls.ScrollBarVisibility]::Disabled
$scroll.MaxHeight = 300
$root.Children.Add($scroll) | Out-Null

$footer = New-Object System.Windows.Controls.TextBlock
$footer.FontFamily = $cardFont
$footer.FontSize = 11.5
$footer.Foreground = $mutedBrush
$footer.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Center
$footer.Margin = New-Object System.Windows.Thickness 0, 6, 0, 0
$footer.Cursor = [System.Windows.Input.Cursors]::Hand
$footer.Visibility = [System.Windows.Visibility]::Collapsed
$root.Children.Add($footer) | Out-Null

$window.Content = $card

function New-Row($job) {
  $row = New-Object System.Windows.Controls.Grid
  $row.Margin = New-Object System.Windows.Thickness 0, 4, 0, 4
  $row.UseLayoutRounding = $true
  $row.Background = [System.Windows.Media.Brushes]::Transparent

  foreach ($width in @('16', '*', '60', '64')) {
    $col = New-Object System.Windows.Controls.ColumnDefinition
    switch ($width) {
      'Auto' { $col.Width = [System.Windows.GridLength]::Auto }
      '*'    { $col.Width = [System.Windows.GridLength]::new(1.0, [System.Windows.GridUnitType]::Star) }
      default { $col.Width = [System.Windows.GridLength]::new([double]$width) }
    }
    $row.ColumnDefinitions.Add($col)
  }

  $dotBrush = New-Object System.Windows.Media.SolidColorBrush (Get-StatusColor $job.status)
  $dot = New-Object System.Windows.Shapes.Ellipse
  $dot.Width = 7
  $dot.Height = 7
  $dot.Fill = $dotBrush
  $dot.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
  $dot.Margin = New-Object System.Windows.Thickness 0, 0, 6, 0
  [System.Windows.Controls.Grid]::SetColumn($dot, 0)
  $row.Children.Add($dot) | Out-Null

  $label = New-Object System.Windows.Controls.TextBlock
  $label.Text = [string]$job.label
  $label.FontFamily = $cardFont
  $label.FontSize = 12.5
  $label.Foreground = $nameBrush
  $label.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
  $label.TextTrimming = [System.Windows.TextTrimming]::CharacterEllipsis
  [System.Windows.Media.TextOptions]::SetTextFormattingMode($label, [System.Windows.Media.TextFormattingMode]::Display)
  [System.Windows.Controls.Grid]::SetColumn($label, 1)
  $row.Children.Add($label) | Out-Null

  $statusLabel = New-Object System.Windows.Controls.TextBlock
  $statusLabel.Text = Get-StatusText $job.status
  $statusLabel.FontFamily = $cardFont
  $statusLabel.FontSize = 12
  $statusLabel.Foreground = $dotBrush
  $statusLabel.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Center
  $statusLabel.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
  [System.Windows.Media.TextOptions]::SetTextFormattingMode($statusLabel, [System.Windows.Media.TextFormattingMode]::Display)
  [System.Windows.Controls.Grid]::SetColumn($statusLabel, 2)
  $row.Children.Add($statusLabel) | Out-Null

  $elapsedLabel = New-Object System.Windows.Controls.TextBlock
  $elapsedLabel.Text = ''
  $elapsedLabel.FontFamily = $cardFont
  $elapsedLabel.FontSize = 11
  $elapsedLabel.Foreground = $mutedBrush
  $elapsedLabel.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Right
  $elapsedLabel.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
  [System.Windows.Media.TextOptions]::SetTextFormattingMode($elapsedLabel, [System.Windows.Media.TextFormattingMode]::Display)
  [System.Windows.Controls.Grid]::SetColumn($elapsedLabel, 3)
  $row.Children.Add($elapsedLabel) | Out-Null

  $entry = @{ row = $row; dot = $dot; dotBrush = $dotBrush; status = $statusLabel; elapsed = $elapsedLabel; lastStatus = [string]$job.status }
  if ($job.status -eq 'running' -or $job.status -eq 'stopping') { Start-Pulse $entry }
  return $entry
}

function Start-Pulse($entry) {
  $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
  $anim.From = 1.0
  $anim.To = 0.35
  $anim.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(900))
  $anim.AutoReverse = $true
  $anim.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
  $entry.dot.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $anim)
}

function Stop-Pulse($entry) {
  $entry.dot.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
  $entry.dot.Opacity = 1
}

function Set-Status($entry, $job) {
  $status = [string]$job.status
  if ($entry.lastStatus -eq $status) { return }
  $from = $entry.dotBrush.Color
  $to = Get-StatusColor $status
  $entry.status.Text = Get-StatusText $status
  $anim = New-Object System.Windows.Media.Animation.ColorAnimation
  $anim.From = $from
  $anim.To = $to
  $anim.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(260))
  $entry.dotBrush.BeginAnimation([System.Windows.Media.SolidColorBrush]::ColorProperty, $anim)
  if ($status -eq 'running' -or $status -eq 'stopping') { Start-Pulse $entry } else { Stop-Pulse $entry }
  $entry.lastStatus = $status
}

function Add-FadeIn($element) {
  $element.Opacity = 0
  $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
  $anim.From = 0.0
  $anim.To = 1.0
  $anim.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(220))
  $element.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $anim)
}

function Save-Position([double]$left, [double]$top) {
  try {
    $data = @{}
    if (Test-Path -LiteralPath $ConfigPath) {
      $existing = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
      foreach ($prop in $existing.PSObject.Properties) { $data[$prop.Name] = $prop.Value }
    }
    $data['position'] = @{ left = [Math]::Round($left, 1); top = [Math]::Round($top, 1) }
    $json = $data | ConvertTo-Json -Depth 6
    $tmp = $ConfigPath + '.tmp'
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    if (Test-Path -LiteralPath $ConfigPath) { Remove-Item -LiteralPath $ConfigPath -Force }
    Move-Item -LiteralPath $tmp -Destination $ConfigPath -Force
    $Config.position = @{ left = [Math]::Round($left, 1); top = [Math]::Round($top, 1) }
    Write-Log ('position saved {0},{1}' -f [Math]::Round($left, 1), [Math]::Round($top, 1))
  } catch { Write-Log ('position save failed: ' + $_.Exception.Message) }
}

function Get-DisplayRows($rows) {
  $max = [int]$Config.maxRows
  if ($max -le 0) { $max = 5 }
  if ($script:Expanded -or $rows.Count -le $max) { return @{ visible = $rows; hidden = 0 } }
  return @{ visible = @($rows[0..($max - 1)]); hidden = $rows.Count - $max }
}

function Reset-Signature { $script:LastSignature = ''; $script:NeedLayout = $true }

function Focus-Dsh {
  try {
    if ([DshTaskWidget.Win]::Activate('DeepSeek')) { Write-Log 'dsh window activated' }
    else { Write-Log 'dsh window not found' }
  } catch { Write-Log ('activate failed: ' + $_.Exception.Message) }
}

function Stop-Self([string]$reason) {
  Write-Log $reason
  $script:Closed = $true
  try { Remove-Item -LiteralPath $PidPath -Force -ErrorAction SilentlyContinue } catch { }
  [System.Environment]::Exit(0)
}

$footer.Add_MouseLeftButtonUp({
  try {
    $script:Expanded = -not $script:Expanded
    Reset-Signature
    Update-Widget
  } catch { Write-Log ('toggle failed: ' + $_.Exception.Message) }
})

# --- drag to move -----------------------------------------------------------
$script:DragActive = $false
$script:DragMoved = $false
$script:DragStart = $null
$script:DragOrigin = $null

# Custom drag. MouseEventArgs.GetPosition(null) is relative to the window root,
# not the screen, so the reference frame moved with the window and the card
# oscillated against the cursor. Read the real cursor in physical pixels
# (WinForms.Cursor.Position) and divide the delta by the window DPI scale to get
# DIPs, which is what Window.Left/Top expect.
$card.Add_MouseLeftButtonDown({
  try {
    $script:DragStart = [System.Windows.Forms.Cursor]::Position
    $script:DragOrigin = New-Object System.Windows.Point $window.Left, $window.Top
    $dpi = [System.Windows.Media.VisualTreeHelper]::GetDpi($window)
    $script:DragScaleX = $dpi.DpiScaleX
    $script:DragScaleY = $dpi.DpiScaleY
    $script:DragActive = $true
    $script:DragMoved = $false
    $script:DragLastX = [int]$window.Left
    $script:DragLastY = [int]$window.Top
    $_.Handled = $true
  } catch { }
})

$card.Add_MouseMove({
  try {
    if (-not $script:DragActive) { return }
    if ($_.LeftButton -ne [System.Windows.Input.MouseButtonState]::Pressed) { return }
    $cur = [System.Windows.Forms.Cursor]::Position
    $dxDip = ($cur.X - $script:DragStart.X) / $script:DragScaleX
    $dyDip = ($cur.Y - $script:DragStart.Y) / $script:DragScaleY
    if (-not $script:DragMoved -and ([Math]::Abs($dxDip) -gt 3 -or [Math]::Abs($dyDip) -gt 3)) { $script:DragMoved = $true; [void]$card.CaptureMouse() }
    if ($script:DragMoved) {
      $x = [int][Math]::Round($script:DragOrigin.X + $dxDip)
      $y = [int][Math]::Round($script:DragOrigin.Y + $dyDip)
      if ($x -ne $script:DragLastX) { $window.Left = $x; $script:DragLastX = $x }
      if ($y -ne $script:DragLastY) { $window.Top = $y; $script:DragLastY = $y }
    }
    $_.Handled = $true
  } catch { }
})
$card.Add_MouseLeftButtonUp({
  try {
    if (-not $script:DragActive) { return }
    $script:DragActive = $false
    if ([System.Windows.Input.Mouse]::Captured -eq $card) { [void]$card.ReleaseMouseCapture() }
    if ($script:DragMoved) {
      Save-Position $window.Left $window.Top
      $script:Placed = $true
    }
  } catch { }
})

function Place-Window {
  # Screen.WorkingArea is in physical pixels, which is unambiguous; convert with
  # the window's own DPI scale instead of trusting SystemParameters.WorkArea,
  # which reported an offset work area inside this process.
  $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
  $scale = 1.0
  $src = [System.Windows.PresentationSource]::FromVisual($window)
  if ($src -ne $null -and $src.CompositionTarget -ne $null) { $scale = $src.CompositionTarget.TransformToDevice.M11 }
  if ($scale -le 0) { $scale = 1.0 }
  $gap = [double]$Config.margin
  $w = $window.ActualWidth
  $h = $window.ActualHeight
  $saved = $Config.position
  if ($saved -ne $null -and $saved.left -ne $null -and $saved.top -ne $null) {
    $left = [double]$saved.left
    $top = [double]$saved.top
    $source = 'saved'
  } else {
    $source = [string]$Config.corner
    switch ($source) {
      'top-left'     { $left = ($wa.Left / $scale) + $gap;  $top = ($wa.Top / $scale) + $gap }
      'bottom-right' { $left = ($wa.Right / $scale) - $w - $gap; $top = ($wa.Bottom / $scale) - $h - $gap }
      'bottom-left'  { $left = ($wa.Left / $scale) + $gap;  $top = ($wa.Bottom / $scale) - $h - $gap }
      default        { $left = ($wa.Right / $scale) - $w - $gap; $top = ($wa.Top / $scale) + $gap }
    }
  }
  $window.Left = [Math]::Round($left)
  $window.Top = [Math]::Round($top)
  Write-Log ('place source={0} work={1} dpiScale={2} w={3} h={4} -> {5},{6}' -f $source, $wa, $scale, $w, $h, $window.Left, $window.Top)
}
function Update-Widget {
  if ($script:Closed) { return }

  # theme: follow Windows unless pinned in config.json
  if (([DateTime]::UtcNow - $script:LastThemeCheck).TotalSeconds -gt 5) {
    $script:LastThemeCheck = [DateTime]::UtcNow
    $dark = Resolve-Theme
    if ($dark -ne $script:Dark) {
      $script:Dark = $dark
      Apply-Palette
    }
  }

  $state = Get-State
  $rows = @()
  $fresh = $false
  if ($state -ne $null -and $state.ts -ne $null) {
    $age = -1
    try { $age = [int64]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) - [int64]$state.ts } catch { $age = -1 }
    if ($age -lt 0) { $fresh = $true } else { $fresh = $age -lt $script:StaleAfterMs }
    if ($fresh) {
      $rows = if ($state.rows -ne $null) { @($state.rows) } else { @() }
      $script:LastGoodRows = $rows
      $script:LastGoodAt = [DateTime]::UtcNow
    }
  }
  if (-not $fresh -and $state -eq $null -and $script:LastGoodRows.Count -gt 0 -and ([DateTime]::UtcNow - $script:LastGoodAt).TotalSeconds -lt 8) {
    # transient read (state.json being replaced): keep the previous frame instead of blinking away
    $rows = $script:LastGoodRows
    $fresh = $true
  }

  if (-not $fresh -or $rows.Count -eq 0) {
    if ($window.IsVisible) { $window.Hide() }
    if (-not $fresh) {
      if ($state -eq $null) {
        if (([DateTime]::UtcNow - $script:EmptySince).TotalMilliseconds -gt $script:ExitAfterMs) {
          Stop-Self 'exit requested: no state source for too long'
        }
      } else {
        $script:EmptySince = [DateTime]::UtcNow
      }
    }
    return
  }

  $script:EmptySince = [DateTime]::UtcNow
  $now = [int64]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
  $display = Get-DisplayRows $rows

  $signature = (($display.visible | ForEach-Object { '{0}|{1}' -f $_.id, $_.label }) -join ';') + '#' + $script:Expanded + '#' + $display.hidden
  if ($signature -ne $script:LastSignature) {
    $script:LastSignature = $signature
    $script:RowMap = @{}
    $items.Children.Clear()
    foreach ($job in $display.visible) {
      $entry = New-Row $job
      $script:RowMap[[string]$job.id] = $entry
      if (-not $script:KnownIds.ContainsKey([string]$job.id)) { Add-FadeIn $entry.row }
      $items.Children.Add($entry.row) | Out-Null
    }
    $script:KnownIds = @{}
    foreach ($job in $rows) { $script:KnownIds[[string]$job.id] = $true }
    if ($display.hidden -gt 0) {
      $footer.Text = ('还有 {0} 个任务…' -f $display.hidden)
      $footer.Visibility = [System.Windows.Visibility]::Visible
    } elseif ($script:Expanded -and $rows.Count -gt ([int]$Config.maxRows)) {
      $footer.Text = '收起'
      $footer.Visibility = [System.Windows.Visibility]::Visible
    } else {
      $footer.Visibility = [System.Windows.Visibility]::Collapsed
    }
    $script:NeedLayout = $true
  }

  foreach ($job in $display.visible) {
    $entry = $script:RowMap[[string]$job.id]
    if ($entry -eq $null) { continue }
    Set-Status $entry $job
    $entry.elapsed.Text = Get-ElapsedText $job $now
  }

  $live = @($rows | Where-Object { $_.status -eq 'running' -or $_.status -eq 'stopping' }).Count
  $done = $rows.Count - $live
  $summaryLabel.Text = if ($live -gt 0) { "$live 个执行中" } else { "$done 个已完成" }

  if (-not $window.IsVisible) {
    try {
      $window.Show()
    } catch {
      Stop-Self ('window can no longer be shown (' + $_.Exception.Message + '); exiting for respawn')
    }
    $script:NeedLayout = $true
  }

  if ($script:NeedLayout) {
    $script:NeedLayout = $false
    $window.UpdateLayout()
    Place-Window
  }

  if (-not $script:Placed) {
    $script:Placed = $true
    Write-Log ('window placed at {0},{1} size {2}x{3} dpi{4} theme={5}' -f $window.Left, $window.Top, $window.ActualWidth, $window.ActualHeight, ([System.Windows.Media.VisualTreeHelper]::GetDpi($window).DpiScaleX * 100), $(if ($script:Dark) { 'dark' } else { 'light' }))
  }
}

$script:Dark = Resolve-Theme
Apply-Palette

$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(250)
$timer.Add_Tick({ try { Update-Widget } catch { Write-Log ('tick failed: ' + $_.Exception.Message) } })
$timer.Start()

$window.Add_Closed({
  if ($script:Closed) { return }
  Stop-Self 'window closed; exiting for respawn'
})

if ($SelfTest) {
  $script:ProbeTicks = 0
  $probe = New-Object System.Windows.Threading.DispatcherTimer
  $probe.Interval = [TimeSpan]::FromMilliseconds(1200)
  $probe.Add_Tick({
    try {
      $script:ProbeTicks = [int]$script:ProbeTicks + 1
      $work = [System.Windows.SystemParameters]::WorkArea
      Write-Log ('selftest tick={0} visible={1} left={2} top={3} width={4} height={5} workArea={6},{7},{8},{9}' -f $script:ProbeTicks, $window.IsVisible, $window.Left, $window.Top, $window.ActualWidth, $window.ActualHeight, $work.Left, $work.Top, $work.Right, $work.Bottom)
      $target = ''
      if ($PreviewPath -ne '' -and $script:ProbeTicks -eq 1) { $target = $PreviewPath }
      if ($PreviewPath -ne '' -and $script:ProbeTicks -eq 5) { $target = $PreviewPath + '.2.png' }
      if ($target -ne '') {
        $card.Margin = New-Object System.Windows.Thickness 0
        $window.UpdateLayout()
        $bmp = New-Object System.Windows.Media.Imaging.RenderTargetBitmap ([int][Math]::Ceiling($card.ActualWidth)), ([int][Math]::Ceiling($card.ActualHeight)), 96, 96, ([System.Windows.Media.PixelFormats]::Pbgra32)
        $bmp.Render($card)
        $encoder = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
        $encoder.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($bmp)) | Out-Null
        $stream = [System.IO.File]::Create($target)
        $encoder.Save($stream)
        $stream.Dispose()
        Write-Log ('preview written to ' + $target)
      }
      if ($script:ProbeTicks -lt 5) { return }
    } catch { Write-Log ('selftest failed: ' + $_.Exception.Message) }
    $script:Closed = $true
    $timer.Stop()
    $probe.Stop()
    $window.Close()
    [System.Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown()
  })
  $probe.Start()
}

try {
  $window.Show()
  Update-Widget
  [System.Windows.Threading.Dispatcher]::Run()
} finally {
  if (-not $SelfTest) { try { Remove-Item -LiteralPath $PidPath -Force -ErrorAction SilentlyContinue } catch { } }
  Write-Log 'widget stopped'
}
