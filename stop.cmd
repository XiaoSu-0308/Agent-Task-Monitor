@echo off
setlocal
set "DIR=%LOCALAPPDATA%\DshTaskWidget"
if not exist "%DIR%" mkdir "%DIR%"
type nul > "%DIR%\disabled"
set "PID="
if exist "%DIR%\widget.pid" set /p PID=<"%DIR%\widget.pid"
if defined PID taskkill /PID %PID% /F >nul 2>&1
echo Widget paused. Double-click the desktop shortcut to show it again.
