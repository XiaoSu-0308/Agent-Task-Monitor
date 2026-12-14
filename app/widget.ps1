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
$Config = @{ corner = 'top-right'; margin = 18; width = 376; maxRows = 5; theme = 'auto'; autoJump = $true; position = $null }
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
    foreach ($key in @('corner', 'margin', 'width', 'maxRows', 'theme', 'autoJump', 'position')) {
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
  public static class Shell {
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);
  }

  [ComImport, Guid("56FDF342-FD6D-11d0-958A-006097C9A090"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  public interface ITaskbarList {
    void HrInit();
    void AddTab(IntPtr hwnd);
    void DeleteTab(IntPtr hwnd);
    void ActivateTab(IntPtr hwnd);
    void SetActiveAlt(IntPtr hwnd);
  }

  public static class Taskbar {
    static ITaskbarList list;
    public static void Ensure() {
      if (list != null) return;
      Type t = Type.GetTypeFromCLSID(new Guid("56FDF344-FD6D-11d0-958A-006097C9A090"));
      list = (ITaskbarList)Activator.CreateInstance(t);
      list.HrInit();
    }
    public static void AddTab(IntPtr hwnd) { Ensure(); list.AddTab(hwnd); }
    public static void DeleteTab(IntPtr hwnd) { try { Ensure(); list.DeleteTab(hwnd); } catch {} }
  }

  public static class Win {
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] static extern IntPtr GetWindowLongPtr(IntPtr h, int i);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")] static extern IntPtr SetWindowLongPtr(IntPtr h, int i, IntPtr v);

    public static void MakeToolWindow(IntPtr h) {
      try {
        IntPtr style = GetWindowLongPtr(h, -20);  // GWL_EXSTYLE
        SetWindowLongPtr(h, -20, (IntPtr)(style.ToInt64() | 0x80L));  // WS_EX_TOOLWINDOW
      } catch {}
    }
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr lp);
    delegate bool EnumProc(IntPtr h, IntPtr lp);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsWindow(IntPtr h);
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
    private static IntPtr hiddenTitled = IntPtr.Zero;
    private static IntPtr hiddenAny = IntPtr.Zero;
    private static IntPtr cached = IntPtr.Zero;
    private static uint cachedPid = 0;
    private static string wanted = "";

    public static bool Activate(string processNamePart) {
      wanted = processNamePart;
      target = IntPtr.Zero;
      hiddenTitled = IntPtr.Zero;
      hiddenAny = IntPtr.Zero;
      // A window found once survives "show desktop"; GetWindowText can also time
      // out while the shell animates, so never trust a single enumeration.
      if (cached != IntPtr.Zero && IsWindow(cached)) {
        uint cp;
        GetWindowThreadProcessId(cached, out cp);
        if (cp != 0 && cp == cachedPid) target = cached;
      }
      if (target == IntPtr.Zero) {
        EnumWindows(new EnumProc(onWindow), IntPtr.Zero);
        if (target == IntPtr.Zero) target = hiddenTitled;
        if (target == IntPtr.Zero) target = hiddenAny;
      }
      if (target == IntPtr.Zero) {
        cached = IntPtr.Zero;
        return false;
      }
      cached = target;
      uint tp;
      GetWindowThreadProcessId(target, out tp);
      cachedPid = tp;
      ShowWindow(target, 9); // SW_RESTORE: un-minimizes and shows
      ShowWindow(target, 5); // SW_SHOW
      if (SetForegroundWindow(target)) return true;
      // Foreground lock workaround: attach to the thread that owns the foreground
      // window, retry once, then detach.
      uint fgPid = 0;
      IntPtr fg = GetForegroundWindow();
      uint fgThread = fg == IntPtr.Zero ? 0 : GetWindowThreadProcessId(fg, out fgPid);
      uint me = GetCurrentThreadId();
      bool ok = false;
      if (fgThread != 0 && fgThread != me) {
        AttachThreadInput(me, fgThread, true);
        ok = SetForegroundWindow(target);
        AttachThreadInput(me, fgThread, false);
      } else {
        ok = SetForegroundWindow(target);
      }
      return ok;
    }

    public static bool IsForeground(string processNamePart) {
      IntPtr h = GetForegroundWindow();
      if (h == IntPtr.Zero) return false;
      uint pid;
      GetWindowThreadProcessId(h, out pid);
      if (pid == 0) return false;
      try {
        Process p = Process.GetProcessById((int)pid);
        return p != null && p.ProcessName.IndexOf(processNamePart, StringComparison.OrdinalIgnoreCase) >= 0;
      } catch { return false; }
    }

    private static bool onWindow(IntPtr h, IntPtr lp) {
      uint pid;
      GetWindowThreadProcessId(h, out pid);
      Process p = null;
      try { p = Process.GetProcessById((int)pid); } catch { return true; }
      if (p == null) return true;
      if (p.ProcessName.IndexOf(wanted, StringComparison.OrdinalIgnoreCase) < 0) return true;
      bool visible = IsWindowVisible(h);
      var sb = new StringBuilder(256);
      int len = GetWindowTextW(h, sb, 256);
      if (len <= 0) {
        // Title lookups can time out while the shell animates; remember the
        // handle anyway so show-desktop recovery still has something to show.
        if (!visible && hiddenAny == IntPtr.Zero) hiddenAny = h;
        return true;
      }
      if (visible) { target = h; return false; }
      if (hiddenTitled == IntPtr.Zero) hiddenTitled = h;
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
$script:PrevStatus = @{}
$script:Dismissed = $false
$script:DismissedIds = @()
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

$jumpOnBrush = New-MutableBrush '#4F84FF'
$jumpOffBrush = New-MutableBrush '#8A8F98'

function Update-JumpPill {
  if ($null -eq $script:JumpPill) { return }
  $on = ($Config.autoJump -ne $false)
  if ($on) {
    $script:JumpDot.Fill = $jumpOnBrush
    $script:JumpLabel.Text = '完成跳转'
    $script:JumpLabel.Foreground = $jumpOnBrush
    $script:JumpPill.BorderBrush = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromArgb(130, 79, 132, 255))
  } else {
    $script:JumpDot.Fill = $jumpOffBrush
    $script:JumpLabel.Text = '跳转已关'
    $script:JumpLabel.Foreground = $mutedBrush
    $script:JumpPill.BorderBrush = $dividerBrush
  }
}
function Resolve-Theme {
  $setting = [string]$Config.theme
  if ($setting -eq 'dark') { return $true }
  if ($setting -eq 'light') { return $false }
  return (Test-SystemDark)
}

# --- window -----------------------------------------------------------------
function New-WindowIcon {
  $visual = New-Object System.Windows.Media.DrawingVisual
  $dc = $visual.RenderOpen()
  $edge = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.Color]::FromRgb(0xD4, 0xD4, 0xD4))
  $rect = New-Object System.Windows.Rect 2, 2, 60, 60
  $dc.DrawRoundedRectangle([System.Windows.Media.Brushes]::White, (New-Object System.Windows.Media.Pen $edge, 1), $rect, 14, 14)
  $pen = New-Object System.Windows.Media.Pen ([System.Windows.Media.Brushes]::Black), 7
  $pen.StartLineCap = [System.Windows.Media.PenLineCap]::Round
  $pen.EndLineCap = [System.Windows.Media.PenLineCap]::Round
  $pen.LineJoin = [System.Windows.Media.PenLineJoin]::Round
  $dc.DrawLine($pen, (New-Object System.Windows.Point 19, 34), (New-Object System.Windows.Point 28, 44))
  $dc.DrawLine($pen, (New-Object System.Windows.Point 28, 44), (New-Object System.Windows.Point 46, 22))
  $dc.Close()
  $bmp = New-Object System.Windows.Media.Imaging.RenderTargetBitmap 64, 64, 96, 96, ([System.Windows.Media.PixelFormats]::Pbgra32)
  $bmp.Render($visual)
  $bmp.Freeze()
  return $bmp
}

try { [DshTaskWidget.Shell]::SetCurrentProcessExplicitAppUserModelID('XiaoSu.AgentTaskMonitor') | Out-Null } catch { }

$window = New-Object System.Windows.Window
$window.WindowStyle = [System.Windows.WindowStyle]::None
$window.AllowsTransparency = $true
$window.Background = [System.Windows.Media.Brushes]::Transparent
$window.Topmost = $true
$window.ShowInTaskbar = $false
try { $window.Icon = New-WindowIcon } catch { }
$window.Title = 'Agent Task Monitor'
$window.ShowActivated = $false
$window.ResizeMode = [System.Windows.ResizeMode]::NoResize
$window.WindowStartupLocation = [System.Windows.WindowStartupLocation]::Manual
$window.SizeToContent = [System.Windows.SizeToContent]::Height
$window.UseLayoutRounding = $true
$window.Width = [double]$Config.width
[System.Windows.Media.TextOptions]::SetTextFormattingMode($window, [System.Windows.Media.TextFormattingMode]::Display)

$script:TabShown = $false
$script:ToolStyled = $false
$script:Tray = $null

# --- tray icon (the reliable place to close / toggle the widget) -------------
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

function New-TrayIcon {
  $root = Split-Path -Parent $PSScriptRoot
  $candidate = Join-Path $root 'app.ico'
  if (Test-Path -LiteralPath $candidate) {
    try { return (New-Object System.Drawing.Icon $candidate) } catch { }
  }
  $bmp = New-Object System.Drawing.Bitmap 32, 32
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
  $g.Clear([System.Drawing.Color]::Transparent)
  $bg = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 247, 248, 250))
  $g.FillEllipse($bg, 1, 1, 30, 30)
  $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(255, 32, 42, 60)), 3.4
  $pen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
  $pen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
  $pts = @((New-Object System.Drawing.PointF 9, 17), (New-Object System.Drawing.PointF 14, 22), (New-Object System.Drawing.PointF 23, 10))
  $g.DrawLines($pen, $pts)
  $g.Dispose()
  return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

function Toggle-Card {
  if ($window.IsVisible) {
    Hide-Widget
  } else {
    $script:Dismissed = $false
    Show-Widget
    $script:NeedLayout = $true
    Update-Widget
  }
}

function Quit-Widget {
  Write-Log 'quit requested from tray'
  try { Save-Position $window.Left $window.Top } catch { }
  try { Set-Content -LiteralPath $DisabledPath -Value ('stopped at ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) -Encoding ASCII } catch { }
  if ($null -ne $script:Tray) {
    try { $script:Tray.Visible = $false; $script:Tray.Dispose() } catch { }
    $script:Tray = $null
  }
  Stop-Self 'quit from tray'
}

function Ensure-Tray {
  if ($null -ne $script:Tray) { return }
  try {
    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $toggle = New-Object System.Windows.Forms.ToolStripMenuItem '显示 / 隐藏卡片'
    $toggle.Add_Click({ Toggle-Card })
    $quitItem = New-Object System.Windows.Forms.ToolStripMenuItem '退出小组件'
    $quitItem.Add_Click({ Quit-Widget })
    [void]$menu.Items.Add($toggle)
    [void]$menu.Items.Add($quitItem)

    $tray = New-Object System.Windows.Forms.NotifyIcon
    $tray.Icon = New-TrayIcon
    $tray.Text = 'Agent Task Monitor'
    $tray.ContextMenuStrip = $menu
    $tray.Visible = $true
    $tray.Add_MouseClick({ param($s, $e) if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) { Toggle-Card } })
    $script:Tray = $tray
    Write-Log 'tray icon created'
  } catch {
    Write-Log ('tray icon failed: ' + $_.Exception.Message)
  }
}

function Get-WidgetHandle {
  try { return (New-Object System.Windows.Interop.WindowInteropHelper $window).Handle } catch { return [IntPtr]::Zero }
}

function Show-Widget {
  if (-not $window.IsVisible) { $window.Show() }
  Ensure-Tray
  $h = Get-WidgetHandle
  if ($h -eq [IntPtr]::Zero) { return }
  if (-not $script:ToolStyled) {
    # WS_EX_TOOLWINDOW: keeps the card out of Alt+Tab, then ITaskbarList forces a taskbar button back.
    [DshTaskWidget.Win]::MakeToolWindow($h)
    $script:ToolStyled = $true
  }
  if (-not $script:TabShown) {
    try {
      [DshTaskWidget.Taskbar]::AddTab($h)
      $script:TabShown = $true
    } catch { Write-Log ('taskbar add failed: ' + $_.Exception.Message) }
  }
}

function Hide-Widget {
  $h = Get-WidgetHandle
  if ($script:TabShown -and $h -ne [IntPtr]::Zero) {
    try { [DshTaskWidget.Taskbar]::DeleteTab($h) } catch { }
    $script:TabShown = $false
  }
  if ($window.IsVisible) { $window.Hide() }
}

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

$summaryLabel = New-Object System.Windows.Controls.TextBlock
$summaryLabel.Text = ''
$summaryLabel.FontFamily = $cardFont
$summaryLabel.FontSize = 11
$summaryLabel.Foreground = $mutedBrush
$summaryLabel.Margin = New-Object System.Windows.Thickness 0, 2, 0, 0
$summaryLabel.VerticalAlignment = [System.Windows.VerticalAlignment]::Center

# Title on top, count underneath — keeps the header from crowding.
$titleStack = New-Object System.Windows.Controls.StackPanel
$titleStack.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
[void]$titleStack.Children.Add($titleBlock)
[void]$titleStack.Children.Add($summaryLabel)
[System.Windows.Controls.Grid]::SetColumn($titleStack, 0)
$header.Children.Add($titleStack) | Out-Null

# Auto-jump switch, on the card itself — right where the eye lands.
$jumpPill = New-Object System.Windows.Controls.Border
$jumpPill.CornerRadius = New-Object System.Windows.CornerRadius 9
$jumpPill.BorderThickness = New-Object System.Windows.Thickness 1
$jumpPill.Height = 19
$jumpPill.Padding = New-Object System.Windows.Thickness 7, 0, 8, 0
$jumpPill.Margin = New-Object System.Windows.Thickness 0, 0, 0, 0
$jumpPill.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
$jumpPill.Cursor = [System.Windows.Input.Cursors]::Hand
$jumpPill.ToolTip = '任务完成时自动跳回 DSH 并切到该会话（点击开关）'

$jumpInner = New-Object System.Windows.Controls.StackPanel
$jumpInner.Orientation = [System.Windows.Controls.Orientation]::Horizontal
$jumpInner.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
$jumpDot = New-Object System.Windows.Shapes.Ellipse
$jumpDot.Width = 6
$jumpDot.Height = 6
$jumpDot.Margin = New-Object System.Windows.Thickness 0, 0, 5, 0
$jumpDot.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
$jumpLabel = New-Object System.Windows.Controls.TextBlock
$jumpLabel.FontFamily = $cardFont
$jumpLabel.FontSize = 11
$jumpLabel.Text = '完成跳转'
$jumpLabel.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
[void]$jumpInner.Children.Add($jumpDot)
[void]$jumpInner.Children.Add($jumpLabel)
$jumpPill.Child = $jumpInner
$script:JumpPill = $jumpPill
$script:JumpDot = $jumpDot
$script:JumpLabel = $jumpLabel
$jumpPill.Add_MouseLeftButtonDown({ $_.Handled = $true })
$jumpPill.Add_MouseLeftButtonUp({
  try {
    $Config.autoJump = -not ($Config.autoJump -ne $false)
    Save-Config
    Update-JumpPill
    Reset-Signature
    Write-Log ('autoJump -> ' + [string]$Config.autoJump)
    $_.Handled = $true
  } catch { }
})

# × : tuck the card away until the next task shows up (tray icon stays).
$closeBtn = New-Object System.Windows.Controls.Border
$closeBtn.Width = 20
$closeBtn.Height = 20
$closeBtn.CornerRadius = New-Object System.Windows.CornerRadius 5
$closeBtn.BorderThickness = New-Object System.Windows.Thickness 1
$closeBtn.BorderBrush = [System.Windows.Media.Brushes]::Transparent
$closeBtn.Background = [System.Windows.Media.Brushes]::Transparent
$closeBtn.Margin = New-Object System.Windows.Thickness 7, 0, 0, 0
$closeBtn.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
$closeBtn.Cursor = [System.Windows.Input.Cursors]::Hand
$closeBtn.ToolTip = '先收起来：下次有任务出现会自己回来，点托盘图标也能打开'
$closeGlyph = New-Object System.Windows.Controls.TextBlock
$closeGlyph.Text = '✕'
$closeGlyph.FontFamily = $cardFont
$closeGlyph.FontSize = 12
$closeGlyph.Foreground = $mutedBrush
$closeGlyph.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Center
$closeGlyph.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
$closeBtn.Child = $closeGlyph
$script:CloseBtn = $closeBtn
$script:CloseGlyph = $closeGlyph
$closeBtn.Add_MouseEnter({
  try {
    $script:CloseGlyph.Foreground = $titleBrush
    $script:CloseBtn.BorderBrush = $borderBrush
  } catch { }
})
$closeBtn.Add_MouseLeave({
  try {
    $script:CloseGlyph.Foreground = $mutedBrush
    $script:CloseBtn.BorderBrush = [System.Windows.Media.Brushes]::Transparent
  } catch { }
})
$closeBtn.Add_MouseLeftButtonDown({ $_.Handled = $true })
$closeBtn.Add_MouseLeftButtonUp({
  try {
    $_.Handled = $true
    $script:DismissedIds = @($script:LastGoodRows | ForEach-Object { [string]$_.id })
    $script:Dismissed = $true
    Hide-Widget
    Write-Log ('dismissed until a new task appears (remembered ' + $script:DismissedIds.Count + ' ids)')
  } catch {
    Write-Log ('dismiss failed: ' + $_.Exception.Message)
  }
})

$headerRight = New-Object System.Windows.Controls.StackPanel
$headerRight.Orientation = [System.Windows.Controls.Orientation]::Horizontal
$headerRight.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Right
$headerRight.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
[void]$headerRight.Children.Add($jumpPill)
[void]$headerRight.Children.Add($closeBtn)
[System.Windows.Controls.Grid]::SetColumn($headerRight, 1)
$header.Children.Add($headerRight) | Out-Null
$root.Children.Add($header) | Out-Null
Update-JumpPill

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

  foreach ($width in @('16', '*', '58', '58')) {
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

function Save-Config {
  try {
    $data = @{}
    if (Test-Path -LiteralPath $ConfigPath) {
      $existing = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
      foreach ($prop in $existing.PSObject.Properties) { $data[$prop.Name] = $prop.Value }
    }
    foreach ($key in $Config.Keys) { $data[$key] = $Config[$key] }
    $json = $data | ConvertTo-Json -Depth 6
    $tmp = $ConfigPath + '.tmp'
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    if (Test-Path -LiteralPath $ConfigPath) { Remove-Item -LiteralPath $ConfigPath -Force }
    Move-Item -LiteralPath $tmp -Destination $ConfigPath -Force
  } catch { }
}

function Save-Position([double]$left, [double]$top) {
  try {
    $Config.position = @{ left = [Math]::Round($left, 1); top = [Math]::Round($top, 1) }
    Save-Config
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
function Test-DshForeground {
  try { return [DshTaskWidget.Win]::IsForeground('DeepSeek') } catch { return $false }
}

# A row that was running last tick and is not running now has just settled.
# While the user is elsewhere, pull DSH back to the front so they see it.
function Invoke-AutoJump {
  param($Rows)
  $settled = $false
  $live = New-Object 'System.Collections.Generic.HashSet[string]'
  foreach ($row in $Rows) {
    $id = [string]$row.id
    $status = [string]$row.status
    [void]$live.Add($id)
    if ($script:PrevStatus.ContainsKey($id)) {
      $prev = [string]$script:PrevStatus[$id]
      if ($prev -in @('running', 'stopping') -and $status -in @('completed', 'failed')) { $settled = $true }
    }
    $script:PrevStatus[$id] = $status
  }
  foreach ($key in @($script:PrevStatus.Keys)) {
    if (-not $live.Contains([string]$key)) { [void]$script:PrevStatus.Remove($key) }
  }
  if (-not $settled) { return }
  if ($script:DragActive) { Write-Log 'autoJump skipped: dragging'; return }
  if ($Config.autoJump -eq $false) { Write-Log 'autoJump skipped: pill is off'; return }
  if (Test-DshForeground) { Write-Log 'autoJump skipped: dsh already in front'; return }
  # Foreground locks and shell animations make a single attempt unreliable; retry briefly.
  for ($attempt = 1; $attempt -le 3; $attempt++) {
    $ok = $false
    try { $ok = [DshTaskWidget.Win]::Activate('DeepSeek') } catch { $ok = $false }
    if ($ok -and (Test-DshForeground)) { Write-Log 'autoJump raised dsh window'; return }
    if ($attempt -lt 3) { Start-Sleep -Milliseconds 350 }
  }
  Write-Log 'autoJump failed: dsh window not found'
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
    Hide-Widget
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
  Invoke-AutoJump -Rows $rows

  if ($script:Dismissed) {
    $newTask = $false
    foreach ($row in $rows) {
      if (-not ($script:DismissedIds -contains [string]$row.id)) { $newTask = $true; break }
    }
    if ($newTask) {
      $script:Dismissed = $false
      Write-Log 'dismiss cleared: a new task appeared'
    } else {
      if ($window.IsVisible) { Hide-Widget }
      return
    }
  }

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
      Show-Widget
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
  Show-Widget
  Ensure-Tray
  Update-Widget
  [System.Windows.Threading.Dispatcher]::Run()
} finally {
  if (-not $SelfTest) { try { Remove-Item -LiteralPath $PidPath -Force -ErrorAction SilentlyContinue } catch { } }
  Write-Log 'widget stopped'
}
