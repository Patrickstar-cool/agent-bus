# watchdog-daemon.ps1 — AGENT-BUS v2.3.3 心跳看门狗
# 计划任务每 5 分钟静默调用；只处理“进程活着但心跳缺失/卡死/版本过期”，正常守护不动。
param(
  [int]$HeartbeatTimeoutSeconds = 90,
  [int]$GraceSeconds = 3,
  [switch]$NoStart
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib.ps1')
Ensure-BusDirs

$result = Invoke-DaemonWatchdog -HeartbeatTimeoutSeconds $HeartbeatTimeoutSeconds -GraceSeconds $GraceSeconds
Write-DaemonLog ("WATCHDOG action={0} killed={1} pid={2} reason={3}" -f $result.action, $result.killed, $(if ($result.pid) { $result.pid } else { '-' }), $(if ($result.reason) { $result.reason } else { '-' }))

$started = $false
if (($result.action -eq 'start' -or $result.action -eq 'restart') -and -not $NoStart) {
  $wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'
  $launchVbs = Join-Path $PSScriptRoot 'launch-daemon.vbs'
  if (-not (Test-Path -LiteralPath $launchVbs)) { throw "缺少无窗口启动器：$launchVbs" }
  & $wscript //B $launchVbs
  $started = $true
}

$dh = Get-DaemonHealth
if ($started) {
  for ($i = 0; $i -lt 60; $i++) {
    Start-Sleep -Milliseconds 500
    $dh = Get-DaemonHealth
    if ($dh.alive -and $dh.healthy -and ([string]$dh.version -eq $script:BusVersion)) { break }
  }
}

$healthyVersion = [bool]($dh.alive -and $dh.healthy -and ([string]$dh.version -eq $script:BusVersion))
$ok = if ($NoStart) {
  ($result.action -ne 'error')
} elseif ($started) {
  $healthyVersion
} else {
  ($result.action -ne 'error' -and $dh.alive)
}

$out = [ordered]@{
  version   = $script:BusVersion
  checkedAt = (Get-Date).ToString('o')
  action    = $result.action
  reason    = $result.reason
  killed    = [bool]$result.killed
  started   = $started
  healthy   = $healthyVersion
  daemon    = $dh
  ok        = $ok
}
$out | ConvertTo-Json -Depth 8
if ($ok) { exit 0 }
exit 1
