<#
    把 Agent Task Monitor 设为「登录时自动启动」，或取消。

    用法：
        powershell -ExecutionPolicy Bypass -File autostart.ps1
        powershell -ExecutionPolicy Bypass -File autostart.ps1 -Remove
        powershell -ExecutionPolicy Bypass -File autostart.ps1 -ExePath "D:\xxx\Agent Task Monitor.exe"

    实现方式是往当前用户的 Startup 文件夹里放一个快捷方式（不写注册表、不需要管理员）。
    启动器 exe 会先清掉"已暂停自动拉起"的标记，再隐藏窗口起卡片，重复启动不会叠出第二张。
#>
param(
    [switch]$Remove,
    [string]$ExePath = (Join-Path $PSScriptRoot 'Agent Task Monitor.exe')
)

$ErrorActionPreference = 'Stop'
$startup = [Environment]::GetFolderPath('Startup')
$lnk = Join-Path $startup 'Agent Task Monitor.lnk'

if ($Remove) {
    if (Test-Path $lnk) {
        Remove-Item $lnk -Force
        Write-Host "[autostart] 已取消开机自启：$lnk"
    } else {
        Write-Host '[autostart] 未设置开机自启，无需取消'
    }
    exit 0
}

if (-not (Test-Path $ExePath)) {
    throw "找不到启动器：$ExePath（可先运行 build.cmd，或用 -ExePath 指定）"
}

$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut($lnk)
$shortcut.TargetPath = (Resolve-Path $ExePath).Path
$shortcut.WorkingDirectory = Split-Path -Parent (Resolve-Path $ExePath).Path
$shortcut.IconLocation = ((Resolve-Path $ExePath).Path) + ',0'
$shortcut.WindowStyle = 7   # 最小化启动；卡片本身是托盘常驻，不弹窗口
$shortcut.Description = '桌面任务状态小组件 - 登录时自动启动'
$shortcut.Save()

Write-Host "[autostart] 已设置开机自启：$lnk"
Write-Host "[autostart] 目标：$($shortcut.TargetPath)"
