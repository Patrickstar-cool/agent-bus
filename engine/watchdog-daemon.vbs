' watchdog-daemon.vbs - invoke silent AGENT-BUS v2.3.3 heartbeat watchdog (ASCII only)
Dim fso, sh, busRoot, watchdog, psExe, cmd
Set fso = CreateObject("Scripting.FileSystemObject")
Set sh  = CreateObject("WScript.Shell")
busRoot = fso.GetParentFolderName(fso.GetParentFolderName(WScript.ScriptFullName))
watchdog = busRoot & "\bin\watchdog-daemon.ps1"
psExe = sh.ExpandEnvironmentStrings("%SystemRoot%") & "\System32\WindowsPowerShell\v1.0\powershell.exe"
cmd = """" & psExe & """ -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & watchdog & """"
sh.CurrentDirectory = busRoot
sh.Run cmd, 0, False
