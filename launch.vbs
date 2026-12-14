' DshTaskWidget launcher: clears the pause marker, then starts the card
' without a console window. Safe to run repeatedly (one window at a time).
Dim sh, fso, base, marker, cmd
Set sh = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
base = Left(WScript.ScriptFullName, InStrRev(WScript.ScriptFullName, "\"))
marker = sh.ExpandEnvironmentStrings("%LOCALAPPDATA%") & "\DshTaskWidget\disabled"
If fso.FileExists(marker) Then fso.DeleteFile marker, True
cmd = "powershell.exe -NoProfile -NonInteractive -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & base & "app\widget.ps1"""
sh.Run cmd, 0, False
