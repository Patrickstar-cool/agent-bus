# install-daemon.ps1 — AGENT-BUS v2.3.3 稳态保活、心跳看门狗与开机自启安装脚本
# 双保险机制：
#   1. Windows 启动文件夹放置无窗口 VBS（调用 watchdog，再由 watchdog 拉起守护）
#   2. 注册当前用户级计划任务 AGENT-BUS-Daemon（每 5 分钟静默跑 watchdog）
#   3. watchdog 不再只看 PID：心跳缺失/卡死或版本过期时，先记录证据，再受控终止旧进程并拉起新守护

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib.ps1')
Ensure-BusDirs

$wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'
$vbsLaunch = Join-Path $PSScriptRoot 'launch-daemon.vbs'
$vbsWatchdog = Join-Path $PSScriptRoot 'watchdog-daemon.vbs'
if (-not (Test-Path -LiteralPath $vbsLaunch)) { throw "缺少无窗口守护启动器：$vbsLaunch" }
if (-not (Test-Path -LiteralPath $vbsWatchdog)) { throw "缺少无窗口看门狗：$vbsWatchdog" }

# 1. 启动文件夹写入无窗口 VBS 包装器（不依赖旧 .lnk，彻底零闪窗）
$startup = [Environment]::GetFolderPath('Startup')
$oldLnk = Join-Path $startup 'AGENT-BUS 投递守护.lnk'
if (Test-Path -LiteralPath $oldLnk) { Remove-Item -LiteralPath $oldLnk -Force -ErrorAction SilentlyContinue }
$startupVbs = Join-Path $startup 'AGENT-BUS-Daemon.vbs'
$vbsBody = "Set sh = CreateObject(""WScript.Shell"")`r`nsh.Run """"""$wscript"""" //B """"$vbsWatchdog"""""", 0, False`r`n"
[System.IO.File]::WriteAllText($startupVbs, $vbsBody, $script:Utf8NoBom)
Write-Output ("[ok] 启动文件夹无窗口自启已就位: " + $startupVbs)

# 2. 注册 Windows 计划任务（每 5 分钟心跳看门狗 + 尝试加登录触发器）
$taskName = 'AGENT-BUS-Daemon'
$taskReady = $false
try {
  $action = New-ScheduledTaskAction -Execute $wscript -Argument ('//B "' + $vbsWatchdog + '"') -WorkingDirectory $script:BusRoot
  $settings = New-ScheduledTaskSettingsSet `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit ([TimeSpan]::Zero)

  # 尝试同时挂 登录触发器 + 每 5 分钟重复保活；若非管理员无法建 Logon 触发器，则回退为定时保活触发器
  $tRepeat = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
  try {
    $tLogon = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger @($tLogon, $tRepeat) -Settings $settings -Description 'AGENT-BUS v2 常驻投递守护与心跳看门狗' -Force | Out-Null
    Write-Output ("[ok] 计划任务已注册（登录自启 + 每5分钟心跳看门狗）: " + $taskName)
    $taskReady = $true
  } catch {
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $tRepeat -Settings $settings -Description 'AGENT-BUS v2 每5分钟心跳看门狗' -Force | Out-Null
    Write-Output ("[ok] 计划任务已注册（每5分钟心跳看门狗；开机由 Startup VBS 负责）: " + $taskName)
    $taskReady = $true
  }
} catch {
  Write-Output ("[warn] 计划任务注册受限（将依赖 Startup VBS）：" + $_.Exception.Message)
}

# 3. 让 watchdog 判定：正常不动；缺失/卡死/版本过期则受控重启
$dh = Get-DaemonHealth
$needsWatch = ((-not $dh.alive) -or (-not $dh.healthy) -or ([string]$dh.version -ne $script:BusVersion))
if ($needsWatch) {
  if ($taskReady) {
    try {
      Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
    } catch {
      & $wscript //B $vbsWatchdog
    }
  } else {
    & $wscript //B $vbsWatchdog
  }
}

for ($i = 0; $i -lt 60; $i++) {
  Start-Sleep -Milliseconds 500
  $dh = Get-DaemonHealth
  if ($dh.alive -and $dh.healthy -and ([string]$dh.version -eq $script:BusVersion)) { break }
}

if ($dh.alive -and $dh.healthy -and ([string]$dh.version -eq $script:BusVersion)) {
  Write-Output ("[ok] 守护进程健康 pid=" + $dh.pid + " version=" + $dh.version + " lastBeat=" + $dh.lastBeat)
} else {
  Write-Output ("[warn] 守护未达到健康状态：alive=" + $dh.alive + " healthy=" + $dh.healthy + " version=" + $dh.version + " reason=" + $dh.healthReason)
  Write-Output '[warn] 可手工前台运行排查：'
  Write-Output ('  powershell.exe -NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $PSScriptRoot 'bus-daemon.ps1') + '"')
  exit 1
}
