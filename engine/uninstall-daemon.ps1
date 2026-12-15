# uninstall-daemon.ps1 — 停掉 AGENT-BUS 守护、移除计划任务与自启脚本（保留所有队列与历史）

$ErrorActionPreference = 'Continue'
. (Join-Path $PSScriptRoot 'lib.ps1')

$startup = [Environment]::GetFolderPath('Startup')
foreach ($name in @('AGENT-BUS-Daemon.vbs', 'AGENT-BUS 投递守护.lnk')) {
  $p = Join-Path $startup $name
  if (Test-Path -LiteralPath $p) {
    Remove-Item -LiteralPath $p -Force
    Write-Output ('[ok] 已删自启项: ' + $p)
  }
}

$taskName = 'AGENT-BUS-Daemon'
try {
  $t = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
  if ($t) {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
    Write-Output ('[ok] 已卸计划任务: ' + $taskName)
  } else {
    Write-Output '[--] 没有计划任务'
  }
} catch {
  Write-Output ('[warn] 卸载计划任务失败: ' + $_.Exception.Message)
}

# 严格校验命令行后再终止，绝不因 PID 复用误杀无辜进程
$procs = @(Get-BusDaemonProcesses)
if ($procs.Count -gt 0) {
  foreach ($p in $procs) {
    try {
      Stop-Process -Id ([int]$p.ProcessId) -Force -ErrorAction Stop
      Write-Output ('[ok] 已停守护 pid=' + $p.ProcessId)
    } catch {
      Write-Output ('[warn] 停止 pid=' + $p.ProcessId + ' 失败: ' + $_.Exception.Message)
    }
  }
} else {
  Write-Output '[--] 守护本来就没在跑'
}

$lock = Join-Bus 'state\daemon.lock'
if (Test-Path -LiteralPath $lock) { Remove-Item -LiteralPath $lock -Force }
Write-Output '[done] 队列、账本、历史全部保留'
