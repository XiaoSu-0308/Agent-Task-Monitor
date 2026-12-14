@echo off
rem Agent Task Monitor — 重新打包启动器 exe（内嵌 app\widget.ps1）
rem 改完 app\widget.ps1 后必须先跑这个，exe 才会带上新脚本。
setlocal
set "CSC=%WINDIR%\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if not exist "%CSC%" set "CSC=%WINDIR%\Microsoft.NET\Framework\v4.0.30319\csc.exe"
if not exist "%CSC%" (
  echo [build] csc.exe not found, need .NET Framework 4.x
  pause
  exit /b 1
)

rem 若卡片正在运行也无妨：exe 只是启动器，脚本每次启动时同步。
"%CSC%" /nologo /target:winexe /win32icon:app.ico /resource:"app\widget.ps1",WidgetScript /out:"Agent Task Monitor.exe" launcher.cs
if errorlevel 1 (
  echo [build] failed
  pause
  exit /b 1
)
echo [build] ok -^> "Agent Task Monitor.exe"
