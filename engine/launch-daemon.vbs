' launch-daemon.vbs - Start AGENT-BUS v2 daemon silently without console window (ASCII only)
Dim fso, sh, busRoot, daemon, psExe, cmd
Set fso = CreateObject("Scripting.FileSystemObject")
Set sh  = CreateObject("WScript.Shell")
busRoot = fso.GetParentFolderName(fso.GetParentFolderName(WScript.ScriptFullName))
daemon  = busRoot & "\bin\bus-daemon.ps1"
psExe   = sh.ExpandEnvironmentStrings("%SystemRoot%") & "\System32\WindowsPowerShell\v1.0\powershell.exe"
cmd     = """" & psExe & """ -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & daemon & """"
sh.CurrentDirectory = busRoot
sh.Run cmd, 0, False
