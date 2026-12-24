# lib.ps1 — AGENT-BUS v2 公共库
# 兼容 Windows PowerShell 5.1 与 PowerShell 7。
# 被 agentmsg.ps1 / bus-daemon.ps1 / deliver-one.ps1 / install-daemon.ps1 / uninstall-daemon.ps1 dot-source 使用。

$ErrorActionPreference = 'Stop'

$script:BusVersion    = '2.7.0'
$script:BinDir        = $PSScriptRoot
$script:AgentMsgPath  = Join-Path $PSScriptRoot 'agentmsg.ps1'

# 运行态目录（队列 / 状态 / 日志 / 配置）：
#   默认与代码同级的父目录（历史布局：<root>\bin\*.ps1 → <root>）；
#   装到用户目录后用 AGENT_BUS_HOME 指定（install.ps1 会写计划任务的环境，不用你手改）。
if ([string]::IsNullOrWhiteSpace($env:AGENT_BUS_HOME)) {
  $script:BusRoot = Split-Path -Parent $PSScriptRoot
} else {
  $script:BusRoot = [System.IO.Path]::GetFullPath($env:AGENT_BUS_HOME)
}
$script:BusConfigFile = Join-Path $script:BusRoot 'bus.config.json'

# ---------------- 配置读取（bus.config.json 缺失时用内置默认，保持向后兼容） ----------------
function Read-BusConfigFile {
  param([string]$Path)
  if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
  $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
  if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
  try {
    return ($raw | ConvertFrom-Json)
  } catch {
    throw ("配置文件解析失败：{0}`n{1}`n请修正 JSON，或删除该文件后重新运行 install.ps1。" -f $Path, $_.Exception.Message)
  }
}

function Get-BusCfgValue {
  param($Config, [string]$Path, $Default = $null)
  if ($null -eq $Config) { return $Default }
  $cur = $Config
  foreach ($seg in ($Path -split '\.')) {
    if ($null -eq $cur) { return $Default }
    $prop = $cur.PSObject.Properties[$seg]
    if ($null -eq $prop) { return $Default }
    $cur = $prop.Value
  }
  if ($null -eq $cur) { return $Default }
  return $cur
}

# ---------- 路径与规范化 ----------
function Join-Bus {
  param([Parameter(Mandatory = $true)][string]$Rel)
  return (Join-Path $script:BusRoot $Rel)
}

function Normalize-BusPath {
  param([string]$Path)
  if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
  $p = ([string]$Path).Trim().Trim('"', "'")
  $p = $p -replace '/', '\'
  try {
    $full = [System.IO.Path]::GetFullPath($p)
    # 盘符根如 D:\ 保留尾部反斜杠；其他路径去除所有尾部反斜杠
    if ($full.Length -gt 3) { $full = $full.TrimEnd('\') }
    return $full
  } catch {
    $p = $p.TrimEnd('\')
    return $p
  }
}

# 由 bus.config.json 初始化路径与名单；没有配置文件时与旧版行为一致。
function Initialize-BusConfig {
  $cfg = Read-BusConfigFile $script:BusConfigFile
  $script:BusConfig = $cfg
  $known = @('dsh', 'claude', 'codex')
  $userHome = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
  $defaultRoot = Join-Path $userHome 'agent-bus'

  # ---- 任务池：两个池，名字与目录都可配 ----
  $script:WorkPoolName    = [string](Get-BusCfgValue $cfg 'pools.work.name' '工作任务')
  $script:GeneralPoolName = [string](Get-BusCfgValue $cfg 'pools.general.name' '通用任务')
  if ([string]::IsNullOrWhiteSpace($script:WorkPoolName) -or [string]::IsNullOrWhiteSpace($script:GeneralPoolName)) {
    throw '配置错误：pools.work.name / pools.general.name 不能为空'
  }
  if ($script:WorkPoolName -eq $script:GeneralPoolName) {
    throw '配置错误：pools.work.name 与 pools.general.name 不能相同'
  }
  $script:PoolNames = @($script:WorkPoolName, $script:GeneralPoolName)

  $script:WorkPoolDir = Normalize-BusPath ([string](Get-BusCfgValue $cfg 'pools.work.dir' (Join-Path $defaultRoot 'shared')))

  $generalCfg = Get-BusCfgValue $cfg 'pools.general.dirs' $null
  $generalMap = [ordered]@{}
  foreach ($a in $known) {
    $v = ''
    if ($generalCfg) {
      $prop = $generalCfg.PSObject.Properties[$a]
      if ($prop) { $v = [string]$prop.Value }
    }
    if ([string]::IsNullOrWhiteSpace($v)) { $v = Join-Path $defaultRoot $a }
    $generalMap[$a] = Normalize-BusPath $v
  }
  $script:GeneralPoolDirs = $generalMap

  # ---- Agent 名单（决定 -From / -To 的合法取值） ----
  $agentsRaw = @(Get-BusCfgValue $cfg 'agents' @('dsh', 'claude', 'codex'))
  $agents = @()
  foreach ($a in $agentsRaw) {
    $n = ([string]$a).Trim().ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($n)) { continue }
    if ($known -notcontains $n) {
      throw ("配置错误：未知 Agent '{0}'，只允许 {1}" -f $a, ($known -join ' / '))
    }
    if ($agents -notcontains $n) { $agents += $n }
  }
  if ($agents.Count -eq 0) { throw '配置错误：agents 至少保留一个（dsh / claude / codex）' }
  $script:Agents = $agents
  $script:AgentsHint = ($script:Agents -join ' / ')

  # ---- 人类控制台 / 档案目录（可选，留空表示只用总线本身） ----
  $hub = [string](Get-BusCfgValue $cfg 'hubDir' '')
  $script:HubRoot = if ([string]::IsNullOrWhiteSpace($hub)) { '' } else { Normalize-BusPath $hub }

  # ---- 单轮时限：默认按收件方，可被配置覆盖 ----
  $defaults = @{ dsh = 30; claude = 90; codex = 90 }
  $tcfg = Get-BusCfgValue $cfg 'timeouts' $null
  foreach ($a in $known) {
    $v = 0
    if ($tcfg) {
      $prop = $tcfg.PSObject.Properties[$a]
      if ($prop) { $v = [int]$prop.Value }
    }
    if ($v -ge 1) { $defaults[$a] = $v }
  }
  $script:DefaultTimeoutMinutes = $defaults
}

Initialize-BusConfig

$script:Actions         = @('task', 'rework', 'objection', 'followup', 'amend')
$script:MaxDepthCap     = 3
$script:MaxReworkRounds = 2
$script:MaxRootMsgs     = 10
$script:RateLimit       = 20
$script:DupMinutes      = 5
$script:FollowupMergeMinutes = 5    # v2.4.0：同链排队补丁的合并窗口（分钟）
$script:FollowupMergeMaxCount = 6   # 单次最多合并几条，防止一次性灌爆
# v2.7.0：40%–50% 交接阈值下的批次数兜底与自动换新。
#   同一任务同一会话最多连做 SessionAutoNewTurn 批；再派下一单时，总线自动开新会话并把上一轮答复节选带进信封。
#   可在 bus.config.json 的 session.warnTurns / session.autoNewTurns 覆盖（autoNewTurns=0 关闭自动换新）。
$script:SessionWarnTurn    = 2
$script:SessionAutoNewTurn = 2
try {
  $cfgWarn = Get-BusCfgValue $script:BusConfig 'session.warnTurns' $null
  if ($null -ne $cfgWarn -and [int]$cfgWarn -ge 1) { $script:SessionWarnTurn = [int]$cfgWarn }
  $cfgAuto = Get-BusCfgValue $script:BusConfig 'session.autoNewTurns' $null
  if ($null -ne $cfgAuto -and [int]$cfgAuto -ge 0) { $script:SessionAutoNewTurn = [int]$cfgAuto }
} catch { }
$script:BodyMaxChars    = 120000

# ---- 单轮执行时限（上限与收尾窗口；默认值由配置决定）----
$script:MaxTimeoutMinutes     = 240
# 收尾窗口：到达 (预算 - 收尾窗口) 时向执行方投“收尾交卷”指令，留出写结论的时间。
$script:HandInRatio           = 0.1    # 预算的 10%
$script:HandInMinGraceSec     = 60     # 最少 60 秒
$script:HandInMaxGraceSec     = 600    # 最多 10 分钟

$script:DashboardTaskName       = 'AGENT-BUS-Dashboard'
$script:DashboardHealthMaxAgeSec = 600
$script:DaemonHealthyMaxAgeSec = 30
$script:DaemonWatchdogTimeoutSec = 90
$script:Utf8NoBom       = New-Object System.Text.UTF8Encoding($false)

# 消息标识安全校验：msgId / root / parent 会拼进 state\msgs、state\roots、queue\outbox 等路径。
# 只允许字母、数字、下划线、短横线，长度 1-128，且必须以字母或数字开头。
function Test-SafeBusId {
  param([string]$Id)
  if ([string]::IsNullOrWhiteSpace($Id)) { return $false }
  if ($Id.Length -gt 128) { return $false }
  return ($Id -match '^[A-Za-z0-9][A-Za-z0-9_-]*$')
}

function Assert-SafeBusId {
  param([string]$Id, [string]$Label = '消息标识')
  if (-not (Test-SafeBusId $Id)) {
    throw "非法${Label} '$Id'：只允许字母、数字、下划线、短横线，长度 1-128，且必须以字母或数字开头"
  }
  return $Id
}

# 只允许把已校验的标识拼到指定总线子目录下，并再次确认最终路径没有越界。
function Join-BusIdPath {
  param(
    [Parameter(Mandatory = $true)][string]$DirRel,
    [Parameter(Mandatory = $true)][string]$Id,
    [string]$Extension = '.json'
  )
  if (-not (Test-SafeBusId $Id)) {
    throw "非法消息标识 '$Id'：只允许字母、数字、下划线、短横线，长度 1-128，且必须以字母或数字开头"
  }
  $base = [System.IO.Path]::GetFullPath((Join-Bus $DirRel))
  $full = [System.IO.Path]::GetFullPath((Join-Path $base ($Id + $Extension)))
  $prefix = $base.TrimEnd('\') + '\'
  if (-not $full.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "路径越界：$full 不在 $base 下"
  }
  return $full
}

function Ensure-BusDirs {
  param([switch]$InboxOnly)
  $dirs = if ($InboxOnly) {
    @('queue\inbox')
  } else {
    @(
      'queue\inbox', 'queue\processing', 'queue\outbox', 'queue\done', 'queue\failed',
      'codex\inbox', 'codex\processing', 'codex\outbox', 'codex\done', 'codex\logs', 'codex\threads',
      'state', 'state\msgs', 'state\roots', 'state\rate', 'state\tmp', 'state\workers', 'state\progress', 'state\receipts',
      'logs'
    )
  }
  foreach ($d in $dirs) {
    $p = Join-Bus $d
    if (-not (Test-Path -LiteralPath $p)) {
      New-Item -ItemType Directory -Force -Path $p | Out-Null
    }
  }
}

# ---------- 跨进程命名互斥锁 ----------
function Invoke-WithBusLock {
  param(
    [Parameter(Mandatory = $true)][string]$LockName,
    [Parameter(Mandatory = $true)][scriptblock]$LockScript,
    [int]$TimeoutMs = 15000
  )
  $_lockSafe = ($LockName -replace '[^A-Za-z0-9_.-]', '_')
  $_lockMutex = New-Object System.Threading.Mutex($false, ('Local\AgentBus_' + $_lockSafe))
  $_lockAcquired = $false
  try {
    try {
      $_lockAcquired = $_lockMutex.WaitOne($TimeoutMs)
    } catch [System.Threading.AbandonedMutexException] {
      $_lockAcquired = $true
    }
    if (-not $_lockAcquired) {
      throw ("获取总线互斥锁超时：" + $_lockSafe)
    }
    return (& $LockScript)
  } finally {
    if ($_lockAcquired) {
      try { $_lockMutex.ReleaseMutex() } catch { }
    }
    try { $_lockMutex.Dispose() } catch { }
  }
}

# ---------- JSON / 文本原子读写 ----------
function Read-JsonFileStatus {
  param([string]$Path)
  $result = [pscustomobject]@{
    path   = $Path
    exists = $false
    valid  = $false
    empty  = $false
    value  = $null
    error  = $null
  }
  if ([string]::IsNullOrWhiteSpace($Path)) {
    $result.error = '路径为空'
    return $result
  }
  for ($i = 0; $i -lt 3; $i++) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
      if ($i -lt 2) { Start-Sleep -Milliseconds 50; continue }
      $result.error = '文件不存在'
      return $result
    }
    $result.exists = $true
    try {
      $txt = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
      if ($null -eq $txt) { throw '读取结果为空' }
      if ($txt.Length -gt 0 -and $txt[0] -eq [char]0xFEFF) { $txt = $txt.Substring(1) }
      if ([string]::IsNullOrWhiteSpace($txt)) {
        $result.empty = $true
        throw '文件内容为空'
      }
      $result.value = ($txt | ConvertFrom-Json)
      $result.valid = $true
      $result.empty = $false
      $result.error = $null
      return $result
    } catch {
      $result.value = $null
      $result.valid = $false
      $result.error = $_.Exception.Message
      if ($i -lt 2) { Start-Sleep -Milliseconds 50 }
    }
  }
  return $result
}

function Read-JsonFile {
  param([string]$Path)
  $st = Read-JsonFileStatus $Path
  if (-not $st.valid) { return $null }
  return $st.value
}

# 核心状态文件：缺失与损坏必须区分；损坏时抛错，调用方不得当空表覆盖。
function Read-CoreJsonFile {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [string]$Label = '核心状态文件',
    [switch]$AllowMissing
  )
  $st = Read-JsonFileStatus $Path
  if (-not $st.exists) {
    if ($AllowMissing) { return $null }
    throw ("$Label 不存在：$Path")
  }
  if (-not $st.valid) {
    throw ("$Label 损坏或无法解析：$Path；$($st.error)。已拒绝写入，请修复或恢复备份，禁止自动重置。")
  }
  return $st.value
}

function Get-CoreStateIntegrity {
  $problems = @()
  $checked = 0
  $coreFiles = @(
    [pscustomobject]@{ Path = (Join-Bus 'state\tasks.json'); Label = 'tasks.json' },
    [pscustomobject]@{ Path = (Join-Bus 'state\sessions.json'); Label = 'sessions.json' }
  )
  foreach ($item in $coreFiles) {
    if (Test-Path -LiteralPath $item.Path -PathType Leaf) {
      $checked++
      $st = Read-JsonFileStatus $item.Path
      if (-not $st.valid) { $problems += ($item.Label + ': ' + $st.error) }
    }
  }
  $rootsDir = Join-Bus 'state\roots'
  if (Test-Path -LiteralPath $rootsDir -PathType Container) {
    foreach ($f in @(Get-ChildItem -LiteralPath $rootsDir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
      $checked++
      $st = Read-JsonFileStatus $f.FullName
      if (-not $st.valid) { $problems += ('roots\' + $f.Name + ': ' + $st.error) }
    }
  }
  return [ordered]@{ ok = ($problems.Count -eq 0); checked = $checked; problems = @($problems) }
}

function Get-TaskLead {
  param([string]$TaskTag)
  if ([string]::IsNullOrWhiteSpace($TaskTag)) { return $null }
  $j = Read-CoreJsonFile (Join-Bus 'state\tasks.json') -Label 'tasks.json' -AllowMissing
  if (-not $j -or -not $j.tasks) { return $null }
  $p = $j.tasks.PSObject.Properties[$TaskTag]
  if (-not $p) { return $null }
  return $p.Value
}

function Write-JsonAtomic {
  param([string]$Path, $Obj, [int]$Depth = 12)
  $dir = Split-Path -Parent $Path
  if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  $leaf = [System.IO.Path]::GetFileName($Path)
  $rand = -join (1..4 | ForEach-Object { '0123456789abcdef'[(Get-Random -Maximum 16)] })
  $tmp = Join-Path $dir ('.' + $leaf + '.' + $PID + '.' + $rand + '.tmp')
  $json = $Obj | ConvertTo-Json -Depth $Depth -Compress
  [System.IO.File]::WriteAllText($tmp, $json, $script:Utf8NoBom)
  $lastErr = $null
  for ($i = 0; $i -lt 5; $i++) {
    try {
      Move-Item -LiteralPath $tmp -Destination $Path -Force -ErrorAction Stop
      return
    } catch {
      $lastErr = $_
      Start-Sleep -Milliseconds (50 * ($i + 1))
    }
  }
  try { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } } catch { }
  throw $lastErr
}

function Set-TaskLead {
  param(
    [Parameter(Mandatory = $true)][string]$TaskTag,
    [Parameter(Mandatory = $true)][string]$LeadAgent,
    [Parameter(Mandatory = $true)][string]$LeadReason,
    [string]$DecisionRef = '',
    [string]$By = 'unknown'
  )
  $key = $TaskTag.Trim()
  return (Invoke-WithBusLock -LockName 'tasks' -LockScript {
    $path = Join-Bus 'state\tasks.json'
    $j = Read-CoreJsonFile $path -Label 'tasks.json' -AllowMissing
    if (-not $j) {
      $j = [pscustomobject]@{ version = 1; updatedAt = $null; tasks = [pscustomobject]@{} }
    }
    if (-not $j.PSObject.Properties['version']) { $j | Add-Member -NotePropertyName version -NotePropertyValue 1 }
    if (-not $j.PSObject.Properties['updatedAt']) { $j | Add-Member -NotePropertyName updatedAt -NotePropertyValue $null }
    if (-not $j.tasks) { $j | Add-Member -Force -NotePropertyName tasks -NotePropertyValue ([pscustomobject]@{}) }

    $prop = $j.tasks.PSObject.Properties[$key]
    if ($prop) {
      $entry = $prop.Value
    } else {
      $entry = [pscustomobject]@{ taskTag = $key; lead = $null; updatedAt = $null; history = @() }
    }
    if (-not $entry.PSObject.Properties['taskTag']) { $entry | Add-Member -NotePropertyName taskTag -NotePropertyValue $key }
    if (-not $entry.PSObject.Properties['lead']) { $entry | Add-Member -NotePropertyName lead -NotePropertyValue $null }
    if (-not $entry.PSObject.Properties['updatedAt']) { $entry | Add-Member -NotePropertyName updatedAt -NotePropertyValue $null }
    if (-not $entry.PSObject.Properties['history']) { $entry | Add-Member -NotePropertyName history -NotePropertyValue @() }

    $old = if ($entry.lead) { [string]$entry.lead } else { '' }
    $now = (Get-Date).ToString('o')
    $history = @()
    if ($entry.history) { $history = @($entry.history) }
    $history += [pscustomobject]@{
      at          = $now
      from        = $old
      to          = $LeadAgent
      reason      = $LeadReason
      decisionRef = $DecisionRef
      by          = $By
    }
    $entry.lead = $LeadAgent
    $entry.updatedAt = $now
    $entry.history = @($history)
    $j.tasks | Add-Member -Force -NotePropertyName $key -NotePropertyValue $entry
    $j.updatedAt = $now
    Write-JsonAtomic $path $j
    [ordered]@{
      ok           = $true
      taskTag      = $key
      lead         = $LeadAgent
      previousLead = $old
      updatedAt    = $now
      by           = $By
    }
  })
}
function Write-TextAtomic {
  param([string]$Path, [string]$Text)
  $dir = Split-Path -Parent $Path
  if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  $leaf = [System.IO.Path]::GetFileName($Path)
  $rand = -join (1..4 | ForEach-Object { '0123456789abcdef'[(Get-Random -Maximum 16)] })
  $tmp = Join-Path $dir ('.' + $leaf + '.' + $PID + '.' + $rand + '.tmp')
  [System.IO.File]::WriteAllText($tmp, $Text, $script:Utf8NoBom)
  $lastErr = $null
  for ($i = 0; $i -lt 5; $i++) {
    try {
      Move-Item -LiteralPath $tmp -Destination $Path -Force -ErrorAction Stop
      return
    } catch {
      $lastErr = $_
      Start-Sleep -Milliseconds (50 * ($i + 1))
    }
  }
  try { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } } catch { }
  throw $lastErr
}

function Read-TextBomless {
  param([string]$Path)
  $t = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
  if ($t.Length -gt 0 -and $t[0] -eq [char]0xFEFF) { $t = $t.Substring(1) }
  return $t
}

# 兼容 PS 5.1（JSON 日期保持 string）与 PS 7（ConvertFrom-Json 自动解析为 DateTime）
function Format-BusTimestamp {
  param($Val)
  if ($null -eq $Val) { return $null }
  if ($Val -is [datetime]) {
    if ($Val.Kind -eq [System.DateTimeKind]::Unspecified) {
      return ([datetime]::SpecifyKind($Val, [System.DateTimeKind]::Local)).ToString('o')
    }
    return $Val.ToLocalTime().ToString('o')
  }
  if ($Val -is [datetimeoffset]) { return $Val.ToLocalTime().ToString('o') }
  return [string]$Val
}

function ConvertTo-BusDateTime {
  param($Val)
  if ($null -eq $Val) { return $null }
  if ($Val -is [datetime]) {
    if ($Val.Kind -eq [System.DateTimeKind]::Utc) { return $Val.ToLocalTime() }
    return $Val
  }
  if ($Val -is [datetimeoffset]) { return $Val.LocalDateTime }
  $dt = [datetime]::Parse([string]$Val)
  if ($dt.Kind -eq [System.DateTimeKind]::Utc) { return $dt.ToLocalTime() }
  return $dt
}

# ---------- 会话复用账本（v3：任务级键 + 轮次统计 + 互斥锁） ----------
# 任务范围（taskScope）：优先 -TaskTag（同一任务可跨天复用），否则用消息链 root。
# 两者都没有时返回空串（仅存量/异常消息会走到，退化为目录级旧键）。
function Get-SessionTaskScope {
  param([string]$TaskTag, [string]$Root)
  if (-not [string]::IsNullOrWhiteSpace($TaskTag)) {
    $t = $TaskTag.Trim().ToLowerInvariant()
    $t = $t -replace '[#@]+', '-'
    $t = $t -replace '\s+', '-'
    $t = $t.Trim('-', '.', '_')
    if (-not [string]::IsNullOrWhiteSpace($t)) { return ('tag:' + $t) }
  }
  if (-not [string]::IsNullOrWhiteSpace($Root)) {
    return ('root:' + $Root.Trim().ToLowerInvariant())
  }
  return ''
}

function Get-SessionKey {
  param([string]$From, [string]$To, [string]$Cwd, [string]$TaskScope = '')
  $c = Normalize-BusPath $Cwd
  $k = ('{0}->{1}@' -f $From, $To) + $c
  if (-not [string]::IsNullOrWhiteSpace($TaskScope)) { $k += '#' + $TaskScope.Trim() }
  return $k.ToLowerInvariant()
}

function Get-TargetScopeKey {
  param([string]$To, [string]$Cwd)
  $c = Normalize-BusPath $Cwd
  return (('{0}@' -f $To) + $c).ToLowerInvariant()
}

# 从会话键前缀解析发件人/收件人（cwd 里可能含 @，只取第一个 @ 之前）
function Get-SessionKeyAgents {
  param([string]$Key)
  if ([string]::IsNullOrWhiteSpace($Key)) { return @('', '') }
  $i = $Key.IndexOf('->')
  if ($i -lt 0) { return @('', '') }
  $from = $Key.Substring(0, $i)
  $rest = $Key.Substring($i + 2)
  $j = $rest.IndexOf('@')
  $to = if ($j -ge 0) { $rest.Substring(0, $j) } else { $rest }
  return @($from, $to)
}

function Read-SessionRegistry {
  param([switch]$AllowCorrupt)
  $read = Read-JsonFileStatus (Join-Bus 'state\sessions.json')
  $j = $null
  $integrityError = $null
  if ($read.valid) {
    $j = $read.value
  } elseif ($read.exists) {
    $integrityError = ('sessions.json 损坏或无法解析：' + $read.error)
    if (-not $AllowCorrupt) {
      throw ($integrityError + '。已拒绝写入，请修复或恢复备份，禁止自动重置。')
    }
  }
  $s = [ordered]@{}
  $legacy = [ordered]@{}
  $ver = 0
  if ($j) {
    try { if ($null -ne $j.version) { $ver = [int]$j.version } } catch { $ver = 0 }
    if ($j.sessions) {
      foreach ($p in $j.sessions.PSObject.Properties) {
        # v1/v2 是目录级旧键：保留只读，不再参与匹配（一次性全员换新，见 CHANGELOG）
        if ($ver -ge 3) { $s[$p.Name] = $p.Value } else { $legacy[$p.Name] = $p.Value }
      }
    }
    if ($j.legacySessions) {
      foreach ($p in $j.legacySessions.PSObject.Properties) { $legacy[$p.Name] = $p.Value }
    }
  }
  return @{
    version        = $ver
    updatedAt      = $(if ($j) { Format-BusTimestamp $j.updatedAt } else { $null })
    sessions       = $s
    legacySessions = $legacy
    sourceExists   = [bool]$read.exists
    integrityError = $integrityError
  }
}

function Get-ReusableSession {
  param([string]$Key)
  if ([string]::IsNullOrWhiteSpace($Key)) { return $null }
  $reg = Read-SessionRegistry
  if (-not $reg.sessions.Contains($Key)) { return $null }
  $s = $reg.sessions[$Key]
  if (-not $s) { return $null }
  if ([string]::IsNullOrWhiteSpace([string]$s.sessionId)) { return $null }
  return $s
}

# v2.7.0：交接节选与判定 —— 答复里的「交接三样」优先截取，否则取答复开头。
function Get-HandoffExcerpt {
  param([string]$Reply, [int]$MaxChars = 1500)
  if ([string]::IsNullOrWhiteSpace($Reply)) { return '' }
  $t = $Reply.Trim()
  $idx = $t.IndexOf('交接三样')
  if ($idx -gt 0) { $t = $t.Substring($idx) }
  if ($t.Length -gt $MaxChars) { $t = $t.Substring(0, $MaxChars) + '…' }
  return $t
}

function Test-ReplyHandoffDue {
  param([string]$Reply)
  if ([string]::IsNullOrWhiteSpace($Reply)) { return $false }
  return [bool]($Reply -match '(?im)^\s*handoff\s*[:：]\s*due\b')
}

# 返回 @{ autoNew; warn; reason; turnCount }
function Get-SessionHandoffDecision {
  param($Entry)
  $r = @{ autoNew = $false; warn = $false; reason = $null; turnCount = 0 }
  if (-not $Entry) { return $r }
  $tc = 1
  try { if ($Entry.turnCount) { $tc = [int]$Entry.turnCount } } catch { $tc = 1 }
  $r.turnCount = $tc
  if ($Entry.handoffDue -eq $true) {
    $r.autoNew = $true; $r.warn = $true
    $r.reason = '上一会话已标记交接（handoff: due）'
  } elseif (($script:SessionAutoNewTurn -ge 1) -and ($tc -ge $script:SessionAutoNewTurn)) {
    $r.autoNew = $true; $r.warn = $true
    $r.reason = ('同一任务会话已连续执行 {0} 批（达到 40%–50% 交接阈值）' -f $tc)
  } elseif (($script:SessionWarnTurn -ge 1) -and ($tc -ge $script:SessionWarnTurn)) {
    $r.warn = $true
    $r.reason = ('同一任务会话已连续执行 {0} 批' -f $tc)
  }
  return $r
}

function Set-ReusableSession {
  param(
    [string]$Key,
    [string]$SessionId,
    [string]$Cwd,
    [string]$TaskId,
    [string]$TaskScope = '',
    [int]$ReplyChars = 0,
    [bool]$Reused = $false,
    [string]$ReplyText = '',
    [bool]$HandoffDue = $false,
    [string]$HandoffFrom = ''
  )
  if ([string]::IsNullOrWhiteSpace($Key) -or [string]::IsNullOrWhiteSpace($SessionId)) { return $null }
  $normCwd = Normalize-BusPath $Cwd
  return (Invoke-WithBusLock -LockName 'state_sessions' -LockScript {
    $reg = Read-SessionRegistry
    $now = (Get-Date).ToString('o')
    $prev = if ($reg.sessions.Contains($Key)) { $reg.sessions[$Key] } else { $null }
    $sameSession = ($prev -and ([string]$prev.sessionId -eq $SessionId))
    $turnCount = 1
    $totalChars = [math]::Max(0, $ReplyChars)
    $firstTaskId = $TaskId
    $createdAt = $now
    $prevExcerpt = ''
    $prevExcerptAt = $null
    if ($sameSession -and $Reused) {
      $oldTurns = 1
      try { if ($prev.turnCount) { $oldTurns = [int]$prev.turnCount } } catch { $oldTurns = 1 }
      $turnCount = $oldTurns + 1
      $oldChars = 0
      try { if ($prev.totalReplyChars) { $oldChars = [int]$prev.totalReplyChars } } catch { $oldChars = 0 }
      $totalChars = $oldChars + [math]::Max(0, $ReplyChars)
      if ($prev.firstTaskId) { $firstTaskId = [string]$prev.firstTaskId }
      if ($prev.createdAt) { $createdAt = Format-BusTimestamp $prev.createdAt } elseif ($prev.updatedAt) { $createdAt = Format-BusTimestamp $prev.updatedAt }
      if ($prev.lastReplyExcerpt) { $prevExcerpt = [string]$prev.lastReplyExcerpt; $prevExcerptAt = $prev.lastReplyAt }
    }
    $excerpt = Get-HandoffExcerpt $ReplyText
    if ([string]::IsNullOrWhiteSpace($excerpt)) { $excerpt = $prevExcerpt; if (-not $excerpt) { $excerpt = '' } } else { $prevExcerptAt = $now }
    $entry = [ordered]@{
      sessionId        = $SessionId
      cwd              = $normCwd
      taskScope        = $TaskScope
      taskId           = $TaskId
      firstTaskId      = $firstTaskId
      createdAt        = $createdAt
      updatedAt        = $now
      turnCount        = $turnCount
      totalReplyChars  = $totalChars
      lastReplyExcerpt = $excerpt
      lastReplyAt      = $(if ($excerpt) { $prevExcerptAt } else { $null })
      handoffDue       = [bool]$HandoffDue
    }
    if (-not [string]::IsNullOrWhiteSpace($HandoffFrom)) { $entry['handoffFrom'] = $HandoffFrom }
    $reg.sessions[$Key] = $entry
    Write-JsonAtomic (Join-Bus 'state\sessions.json') ([ordered]@{
      version        = 3
      updatedAt      = $now
      sessions       = $reg.sessions
      legacySessions = $reg.legacySessions
    })
    return $entry
  })
}

function Clear-ReusableSession {
  param([string]$Key)
  if ([string]::IsNullOrWhiteSpace($Key)) { return }
  Invoke-WithBusLock -LockName 'state_sessions' -LockScript {
    $reg = Read-SessionRegistry
    if ($reg.sessions.Contains($Key)) { $reg.sessions.Remove($Key) }
    Write-JsonAtomic (Join-Bus 'state\sessions.json') ([ordered]@{
      version        = 3
      updatedAt      = (Get-Date).ToString('o')
      sessions       = $reg.sessions
      legacySessions = $reg.legacySessions
    })
  } | Out-Null
}

# ---------- 账本与消息记录 ----------
function Append-Ledger {
  param($Obj)
  $p = Join-Bus 'state\ledger.jsonl'
  $line = ($Obj | ConvertTo-Json -Depth 10 -Compress) + "`n"
  Invoke-WithBusLock -LockName 'state_ledger' -LockScript {
    for ($i = 0; $i -lt 6; $i++) {
      try {
        [System.IO.File]::AppendAllText($p, $line, $script:Utf8NoBom)
        return
      } catch {
        Start-Sleep -Milliseconds 100
      }
    }
  } | Out-Null
}

function Add-ProgressEntry {
  param([string]$Id, $Entry)
  if (-not (Test-SafeBusId $Id)) { return $false }
  $p = Join-BusIdPath 'state\progress' $Id '.jsonl'
  $line = (($Entry | ConvertTo-Json -Depth 6 -Compress) + "`n")
  return (Invoke-WithBusLock -LockName ('progress_' + $Id) -LockScript {
    for ($i = 0; $i -lt 6; $i++) {
      try {
        [System.IO.File]::AppendAllText($p, $line, $script:Utf8NoBom)
        return $true
      } catch {
        Start-Sleep -Milliseconds 100
      }
    }
    return $false
  })
}

function New-MsgId {
  for ($attempt = 0; $attempt -lt 20; $attempt++) {
    $rand = -join (1..6 | ForEach-Object { '0123456789abcdef'[(Get-Random -Maximum 16)] })
    $cand = ('msg-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $rand)
    $exists = (Test-Path -LiteralPath (Join-Bus ("state\msgs\$cand.json"))) -or
              (Test-Path -LiteralPath (Join-Bus ("queue\inbox\$cand.json"))) -or
              (Test-Path -LiteralPath (Join-Bus ("queue\processing\$cand.json"))) -or
              (Test-Path -LiteralPath (Join-Bus ("queue\done\$cand.json"))) -or
              (Test-Path -LiteralPath (Join-Bus ("queue\outbox\$cand.json")))
    if (-not $exists) { return $cand }
  }
  return ('msg-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + ([guid]::NewGuid().ToString('N').Substring(0, 8)))
}

function Get-MsgRecord {
  param([string]$Id)
  if (-not (Test-SafeBusId $Id)) { return $null }
  foreach ($dirRel in @('state\msgs', 'queue\inbox', 'queue\processing', 'queue\done', 'queue\failed')) {
    $r = Read-JsonFile (Join-BusIdPath $dirRel $Id '.json')
    if ($r) { return $r }
  }
  return $null
}

function Save-MsgRecord {
  param($Rec)
  if (-not $Rec -or -not $Rec.id) { return }
  $id = [string]$Rec.id
  if (-not (Test-SafeBusId $id)) { return }
  Write-JsonAtomic (Join-BusIdPath 'state\msgs' $id '.json') $Rec
}

# ---------- 急停 ----------
function Test-Pause {
  return (Test-Path -LiteralPath (Join-Bus 'PAUSE'))
}

# ---------- 进程与守护存活校验（防 PID 复用） ----------
function Get-BusDaemonProcesses {
  # 只认本总线目录下的守护进程，避免同一台机器上的第二套安装互相误判
  $daemonPath = Join-Path $script:BusRoot 'bin\bus-daemon.ps1'
  try {
    return @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
      ($_.ProcessId -ne $PID) -and
      ($_.Name -match '^(powershell|pwsh)(\.exe)?$') -and
      $_.CommandLine -and
      ($_.CommandLine -match '(?i)(?:^|\s)-File\s+["'']?[^"'']*bus-daemon\.ps1(?:["'']|\s|$)') -and
      ($_.CommandLine.IndexOf($daemonPath, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
    })
  } catch {
    return @()
  }
}

function Test-BusDaemonProcess {
  param([int]$PidVal)
  if ($PidVal -le 0) { return $false }
  $daemonPath = Join-Path $script:BusRoot 'bin\bus-daemon.ps1'
  try {
    $p = Get-CimInstance Win32_Process -Filter ("ProcessId=" + $PidVal) -ErrorAction SilentlyContinue
    if (-not $p) { return $false }
    if (($p.Name -match '^(powershell|pwsh)(\.exe)?$') -and $p.CommandLine -and
        ($p.CommandLine -match '(?i)(?:^|\s)-File\s+["'']?[^"'']*bus-daemon\.ps1(?:["'']|\s|$)') -and
        ($p.CommandLine.IndexOf($daemonPath, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)) { return $true }
    return $false
  } catch {
    return $false
  }
}

function Get-DaemonHealth {
  $hbPath = Join-Bus 'state\daemon.json'
  $hbRead = Read-JsonFileStatus $hbPath
  $hb = if ($hbRead.valid) { $hbRead.value } else { $null }
  $hbState = if (-not $hbRead.exists) { 'missing' } elseif (-not $hbRead.valid) { 'invalid' } else { 'ok' }

  $reportedPid = $null
  if ($hb -and $hb.pid) {
    try { $reportedPid = [int]$hb.pid } catch { $hbState = 'invalid_pid' }
  } elseif ($hb) {
    $hbState = 'invalid_pid'
  }

  $pidVal = $null
  $alive = $false
  if ($reportedPid) {
    $alive = Test-BusDaemonProcess $reportedPid
    if ($alive) { $pidVal = $reportedPid }
  }
  if (-not $alive) {
    $procs = @(Get-BusDaemonProcesses | Where-Object { $_ -and $_.ProcessId })
    if ($procs.Count -gt 0) {
      $alive = $true
      $pidVal = [int]$procs[0].ProcessId
    }
  }

  $pidMatches = [bool]($alive -and $reportedPid -and ($pidVal -eq $reportedPid))
  $beatAgeSec = $null
  if ($alive -and $pidMatches -and $hb -and $hb.lastBeat) {
    try {
      $beatAgeSec = [math]::Round((Get-Date).Subtract((ConvertTo-BusDateTime $hb.lastBeat)).TotalSeconds, 1)
    } catch {
      $hbState = 'invalid_timestamp'
    }
  }

  $reason = $null
  if (-not $alive) {
    $reason = '守护进程不存在'
  } elseif ($hbState -eq 'missing') {
    $reason = 'daemon.json 缺失'
  } elseif ($hbState -eq 'invalid') {
    $reason = 'daemon.json 损坏或无法解析'
  } elseif ($hbState -eq 'invalid_pid') {
    $reason = '心跳 pid 缺失或非法'
  } elseif ($hbState -eq 'invalid_timestamp') {
    $reason = '心跳时间戳非法'
  } elseif (-not $pidMatches) {
    $reason = '心跳 pid 与存活进程不一致'
  } elseif ($null -eq $beatAgeSec) {
    $reason = '心跳时间缺失'
  } elseif ($beatAgeSec -ge $script:DaemonHealthyMaxAgeSec) {
    $reason = "心跳已停滞 $beatAgeSec 秒（健康阈值 $($script:DaemonHealthyMaxAgeSec) 秒）"
  } elseif ($beatAgeSec -lt -10) {
    $reason = "心跳时间异常（未来 $([math]::Abs($beatAgeSec)) 秒）"
  }

  $fresh = [bool]($alive -and ($null -eq $reason))
  return [ordered]@{
    version             = $(if ($hb -and $pidMatches) { [string]$hb.version } else { $null })
    alive               = $alive
    healthy             = $fresh
    pid                 = $pidVal
    lastBeat            = $(if ($hb) { Format-BusTimestamp $hb.lastBeat } else { $null })
    beatAgeSeconds      = $beatAgeSec
    startedAt           = $(if ($hb -and $pidMatches) { Format-BusTimestamp $hb.startedAt } else { $null })
    heartbeatState      = $hbState
    heartbeatPidMatches = $pidMatches
    heartbeatError      = $hbRead.error
    healthReason        = $reason
  }
}

# 看门狗只负责判定和终止卡死旧进程；拉起新守护由 watchdog-daemon.ps1 / install-daemon.ps1 完成。
# ---------- doctor 辅助：失败队列与看板健康（P1-1） ----------
function Get-FailedQueueItems {
  param([string]$FailedDir, [string]$OutboxDir)
  $items = @()
  if ([string]::IsNullOrWhiteSpace($FailedDir) -or -not (Test-Path -LiteralPath $FailedDir -PathType Container)) { return @() }
  foreach ($f in @(Get-ChildItem -LiteralPath $FailedDir -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
    $id = [IO.Path]::GetFileNameWithoutExtension($f.Name)
    $rec = $null
    $parseError = $null
    try {
      $txt = [IO.File]::ReadAllText($f.FullName, [Text.Encoding]::UTF8)
      if ([string]::IsNullOrWhiteSpace($txt)) { $parseError = '失败单为空' }
      else { $rec = $txt | ConvertFrom-Json }
    } catch {
      $parseError = $_.Exception.Message
    }
    $out = $null
    if (-not [string]::IsNullOrWhiteSpace($OutboxDir) -and (Test-SafeBusId $id)) {
      $op = Join-Path $OutboxDir ($id + '.json')
      if (Test-Path -LiteralPath $op -PathType Leaf) {
        try { $out = ([IO.File]::ReadAllText($op, [Text.Encoding]::UTF8) | ConvertFrom-Json) } catch { }
      }
    }
    $reason = $null
    if ($out -and $out.error) { $reason = [string]$out.error }
    elseif ($parseError) { $reason = "失败单无法解析：$parseError" }
    elseif ($rec -and $rec.error) { $reason = [string]$rec.error }
    else { $reason = '原因见 logs\daemon-*.log' }
    $items += [pscustomobject]@{
      id      = $id
      from    = $(if ($rec -and $rec.from) { [string]$rec.from } else { '' })
      to      = $(if ($rec -and $rec.to) { [string]$rec.to } else { '' })
      action  = $(if ($rec -and $rec.action) { [string]$rec.action } else { 'task' })
      taskTag = $(if ($rec -and $rec.taskTag) { [string]$rec.taskTag } else { '' })
      reason  = $reason
      file    = $f.FullName
      parseOk = [bool]($null -ne $rec)
    }
  }
  return @($items)
}

function Get-DashboardHealthFileStatus {
  param([string]$Path, [int]$MaxAgeSeconds = 600)
  $problems = @()
  $result = [pscustomobject]@{
    path        = $Path
    exists      = $false
    parseOk     = $false
    fresh       = $false
    ageSeconds  = $null
    lastAttempt = $null
    lastSuccess = $null
    exitCode    = $null
    corruptFiles = @()
    lastError   = $null
    problems    = @()
  }
  if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
    $result.problems = @('看板健康文件不存在：' + $Path)
    return $result
  }
  $result.exists = $true
  try {
    $txt = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($txt)) { throw '文件为空' }
    $h = $txt | ConvertFrom-Json
    $result.parseOk = $true
  } catch {
    $result.problems = @('看板健康文件无法解析：' + $_.Exception.Message)
    return $result
  }
  $result.exitCode = if ($null -ne $h.exitCode) { [int]$h.exitCode } else { $null }
  $result.lastSuccess = if ($h.lastSuccess) { [string]$h.lastSuccess } else { $null }
  $result.lastError = if ($h.lastError) { [string]$h.lastError } else { $null }
  if ($h.corruptFiles) { $result.corruptFiles = @(@($h.corruptFiles) | ForEach-Object { [string]$_ }) }
  $lastAttemptRaw = if ($h.lastAttempt) { [string]$h.lastAttempt } else { $null }
  $result.lastAttempt = $lastAttemptRaw
  if ([string]::IsNullOrWhiteSpace($lastAttemptRaw)) {
    $problems += '看板健康文件缺少 lastAttempt'
  } else {
    try {
      $attempt = [DateTimeOffset]::Parse($lastAttemptRaw, [Globalization.CultureInfo]::InvariantCulture)
      $age = [Math]::Round(([DateTimeOffset]::Now - $attempt).TotalSeconds, 1)
      $result.ageSeconds = $age
      if ($age -gt $MaxAgeSeconds) {
        $problems += ("看板健康文件已过期：最近生成于 {0}，已 {1} 秒未更新（阈值 {2} 秒）" -f $attempt.ToString('o'), [int]$age, $MaxAgeSeconds)
      } elseif ($age -lt -300) {
        $problems += "看板健康文件 lastAttempt 明显在未来：$lastAttemptRaw"
      } else {
        $result.fresh = $true
      }
    } catch {
      $problems += ('看板健康文件 lastAttempt 无法解析：' + $lastAttemptRaw)
    }
  }
  if ($null -ne $result.exitCode -and $result.exitCode -ne 0) {
    $problems += ("看板最近一次生成失败（exitCode={0}）：{1}" -f $result.exitCode, $(if ($result.lastError) { $result.lastError } else { '未记录错误' }))
  }
  if ($result.corruptFiles.Count -gt 0) {
    $problems += ('看板发现损坏文件：' + ($result.corruptFiles -join '；'))
  }
  if ([string]::IsNullOrWhiteSpace($result.lastSuccess)) {
    $problems += '看板健康文件缺少 lastSuccess（从未成功生成）'
  }
  $result.problems = @($problems)
  return $result
}

function Get-DoctorDashboardAssessment {
  param(
    [bool]$TaskInstalled,
    [string]$TaskState,
    [object]$LastTaskResult,
    $HealthStatus
  )
  $problems = @()
  if (-not $TaskInstalled) {
    $problems += '看板计划任务未安装'
  } elseif ($TaskState -and @('Ready', 'Running') -notcontains $TaskState) {
    $problems += ("看板计划任务状态异常：{0}" -f $TaskState)
  }
  if ($null -ne $LastTaskResult -and -not [string]::IsNullOrWhiteSpace([string]$LastTaskResult)) {
    $ltr = [int]$LastTaskResult
    # 0=成功；267009=正在运行；267011=尚未运行（由健康文件新鲜度兜底）
    if ($ltr -ne 0 -and $ltr -ne 267009 -and $ltr -ne 267011) {
      $problems += ("看板计划任务上次运行失败（LastTaskResult={0}）" -f $LastTaskResult)
    }
  }
  if ($HealthStatus -and $HealthStatus.problems) {
    $problems += @($HealthStatus.problems)
  }
  return @($problems)
}
function Invoke-DaemonWatchdog {
  param(
    [int]$HeartbeatTimeoutSeconds = $script:DaemonWatchdogTimeoutSec,
    [int]$GraceSeconds = 3
  )
  $initial = Get-DaemonHealth
  if ($initial.alive -and $initial.healthy -and ([string]$initial.version -eq $script:BusVersion)) {
    return [ordered]@{
      action = 'none'; reason = $null; killed = $false; pid = $initial.pid
      health = $initial
    }
  }
  if ($GraceSeconds -gt 0) { Start-Sleep -Seconds $GraceSeconds }
  $dh = Get-DaemonHealth
  if (-not $dh.alive) {
    return [ordered]@{ action = 'start'; reason = '守护未运行'; killed = $false; pid = $null; health = $dh }
  }
  if ($dh.healthy -and ([string]$dh.version -eq $script:BusVersion)) {
    return [ordered]@{ action = 'none'; reason = $null; killed = $false; pid = $dh.pid; health = $dh }
  }

  $reason = $null
  $currentVersion = [string]$dh.version
  if (-not $currentVersion -or ($currentVersion -ne $script:BusVersion)) {
    $reason = "守护版本 '$currentVersion' 与当前 '$($script:BusVersion)' 不一致"
  } elseif ($null -eq $dh.beatAgeSeconds) {
    $reason = [string]$dh.healthReason
  } elseif ([double]$dh.beatAgeSeconds -ge [double]$HeartbeatTimeoutSeconds) {
    $reason = "心跳已停滞 $($dh.beatAgeSeconds) 秒（看门狗阈值 $HeartbeatTimeoutSeconds 秒）"
  } elseif ([double]$dh.beatAgeSeconds -ge [double]$script:DaemonHealthyMaxAgeSec) {
    return [ordered]@{
      action = 'wait'; reason = "心跳 $($dh.beatAgeSeconds) 秒未刷新，但未到看门狗阈值 $HeartbeatTimeoutSeconds 秒"
      killed = $false; pid = $dh.pid; health = $dh
    }
  } else {
    $reason = [string]$dh.healthReason
  }

  if (-not $dh.pid -or -not (Test-BusDaemonProcess ([int]$dh.pid))) {
    Write-DaemonLog ("WATCHDOG ERROR 无法确认待终止守护身份 pid=$($dh.pid) reason=$reason")
    return [ordered]@{ action = 'error'; reason = ('无法确认待终止守护身份：' + $reason); killed = $false; pid = $dh.pid; health = $dh }
  }

  Write-DaemonLog ("WATCHDOG EVIDENCE pid={0} version={1} lastBeat={2} beatAge={3}s state={4} reason={5}" -f $dh.pid, $(if ($dh.version) { $dh.version } else { '-' }), $(if ($dh.lastBeat) { $dh.lastBeat } else { '-' }), $(if ($null -ne $dh.beatAgeSeconds) { $dh.beatAgeSeconds } else { '-' }), $dh.heartbeatState, $reason)
  try {
    Stop-Process -Id ([int]$dh.pid) -Force -ErrorAction Stop
  } catch {
    $msg = '终止旧守护失败：' + $_.Exception.Message
    Write-DaemonLog ('WATCHDOG ERROR ' + $msg)
    return [ordered]@{ action = 'error'; reason = $msg; killed = $false; pid = $dh.pid; health = $dh }
  }

  $stopped = $false
  for ($i = 0; $i -lt 20; $i++) {
    if (-not (Test-BusDaemonProcess ([int]$dh.pid))) { $stopped = $true; break }
    Start-Sleep -Milliseconds 250
  }
  if (-not $stopped) {
    $msg = "旧守护 pid=$($dh.pid) 在 Stop-Process 后仍未退出"
    Write-DaemonLog ('WATCHDOG ERROR ' + $msg)
    return [ordered]@{ action = 'error'; reason = $msg; killed = $false; pid = $dh.pid; health = $dh }
  }

  Write-DaemonLog ("WATCHDOG terminated pid={0} reason={1}" -f $dh.pid, $reason)
  return [ordered]@{ action = 'restart'; reason = $reason; killed = $true; pid = $dh.pid; health = $dh }
}
# ---------- 语义与池目录校验 ----------
function Get-TextHash {
  param([string]$Text)
  $sha = [System.Security.Cryptography.SHA256]::Create()
  $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
  $hash = $sha.ComputeHash($bytes)
  $sha.Dispose()
  return (($hash | ForEach-Object { $_.ToString('x2') }) -join '').Substring(0, 16)
}

function Get-BodyDeclaredDir {
  param([string]$Body)
  if ([string]::IsNullOrWhiteSpace($Body)) { return $null }
  $firstLine = (([string]$Body) -split "`r?`n")[0].Trim()
  # 匹配： 【池】<池名>｜目标目录 <路径>   （兼容 | / ｜ / 冒号 / 尾部括号注释）
  if ($firstLine -match '目标目录\s*[：:]?\s*(.+)$') {
    $raw = $Matches[1].Trim()
    # 去掉可能的尾部全角/半角注释（如 "（说明）" 或 "｜..."）
    $raw = ($raw -split '\s*[｜|]\s*')[0].Trim()
    $raw = $raw.Trim('`', '"', "'")
    if (-not [string]::IsNullOrWhiteSpace($raw)) {
      return (Normalize-BusPath $raw)
    }
  }
  return $null
}

function Resolve-PoolName {
  param([string]$Cwd)
  $n = Normalize-BusPath $Cwd
  if ($n -ieq $script:WorkPoolDir) { return $script:WorkPoolName }
  return $script:GeneralPoolName
}

# 严格解析正文首行池声明：必须同时有合法【池】名称与目标目录。
# 返回对象：Ok / FirstLine / Pool / Target / Error。Ok=false 时 Error 为可读的中文原因。
function Get-BodyPoolDeclaration {
  param([string]$Body)
  $result = [pscustomobject]@{
    Ok        = $false
    FirstLine = ''
    Pool      = $null
    Target    = $null
    Error     = $null
  }
  if ([string]::IsNullOrWhiteSpace($Body)) {
    $result.Error = '正文为空，无法校验池声明'
    return $result
  }
  $firstLine = (([string]$Body) -split "`r?`n")[0].Trim()
  $result.FirstLine = $firstLine
  if ($firstLine -notmatch '【池】') {
    $result.Error = '正文首行缺少【池】声明'
    return $result
  }
  if ($firstLine -notmatch '目标目录') {
    $result.Error = '正文首行缺少「目标目录」'
    return $result
  }
  $m = [regex]::Match($firstLine, '^\s*【池】\s*(?<pool>[^｜|]+?)\s*[｜|]\s*目标目录\s*[：:]?\s*(?<dir>.+?)\s*$')
  if (-not $m.Success) {
    $result.Error = '正文首行格式非法（应写：【池】工作任务｜目标目录 <路径>）'
    return $result
  }
  $pool = $m.Groups['pool'].Value.Trim()
  if ($script:PoolNames -notcontains $pool) {
    $result.Error = ("池名非法 '{0}'：只允许 {1}" -f $pool, ($script:PoolNames -join ' / '))
    return $result
  }
  $rawDir = $m.Groups['dir'].Value.Trim()
  # 去掉路径后的全角/半角注释（如 “｜说明”）
  $rawDir = ($rawDir -split '\s*[｜|]\s*')[0].Trim().Trim('`', '"', "'")
  if ([string]::IsNullOrWhiteSpace($rawDir)) {
    $result.Error = '正文首行池声明的目标目录为空'
    return $result
  }
  $result.Pool = $pool
  $result.Target = Normalize-BusPath $rawDir
  $result.Ok = $true
  return $result
}

# 池名 / 目录 / 收件方统一校验：通过返回 $null，拒绝返回中文原因。
function Test-BusPoolTarget {
  param([string]$Pool, [string]$Target, [string]$To)
  if ($script:PoolNames -notcontains $Pool) {
    return ("池名非法 '{0}'：只允许 {1}" -f $Pool, ($script:PoolNames -join ' / '))
  }
  $t = Normalize-BusPath $Target
  if ([string]::IsNullOrWhiteSpace($t)) { return '池声明的目标目录为空' }
  if ($Pool -eq $script:WorkPoolName) {
    if ($t -ine $script:WorkPoolDir) {
      return ("串池拦截：工作任务池只能落在 {0}，当前为 {1}" -f $script:WorkPoolDir, $t)
    }
    return $null
  }
  # 通用任务池
  if ($t -ieq $script:WorkPoolDir) {
    return ("串池拦截：{0} 属于工作任务池，池名应写「工作任务」" -f $script:WorkPoolDir)
  }
  $expect = $null
  switch ($To) {
    'dsh' {
      if (-not (Test-DshWorkspace $t)) {
        return ("通用任务池发给 DSH 的目录不在 DSH 已登记工作区里：{0}。可用：{1}" -f $t, ((Get-DshWorkspaces) -join ' | '))
      }
    }
    'claude' {
      $expect = [string]$script:GeneralPoolDirs['claude']
      if ($t -ine $expect) { return ("通用任务池发给 Claude 只能落在 {0}，当前为 {1}" -f $expect, $t) }
    }
    'codex' {
      $expect = [string]$script:GeneralPoolDirs['codex']
      if ($t -ine $expect) { return ("通用任务池发给 Codex 只能落在 {0}，当前为 {1}" -f $expect, $t) }
    }
    default { return ("未知接收方 '{0}'" -f $To) }
  }
  return $null
}

function Test-NormalizedPathWithinBase {
  param([string]$Path, [string]$BasePath)
  $p = Normalize-BusPath $Path
  $b = Normalize-BusPath $BasePath
  if ([string]::IsNullOrWhiteSpace($p) -or [string]::IsNullOrWhiteSpace($b)) { return $false }
  if ($p -ieq $b) { return $true }
  $prefix = if ($b.EndsWith('\')) { $b } else { $b + '\' }
  return $p.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)
}

# 写域统一解析：非空时必须至少有一个合法项，且任一项越界/非法即整单拒绝，绝不回落整个 cwd。
function Resolve-WriteScope {
  param([string]$ScopeRaw, [string]$BaseCwd)
  $base = Normalize-BusPath $BaseCwd
  $result = [ordered]@{
    ok      = $true
    roots   = @()
    invalid = @()
    error   = $null
    baseCwd = $base
  }
  if ([string]::IsNullOrWhiteSpace($ScopeRaw)) { return $result }
  if ([string]::IsNullOrWhiteSpace($base)) {
    $result.ok = $false
    $result.error = '写域校验缺少任务 cwd'
    return $result
  }
  $roots = @()
  $invalid = @()
  foreach ($part in @($ScopeRaw -split '[;,|；]+')) {
    $s = ([string]$part).Trim().Trim('"', "'")
    if ([string]::IsNullOrWhiteSpace($s)) { continue }
    $cand = if ([System.IO.Path]::IsPathRooted($s)) { $s } else { Join-Path $base $s }
    $norm = Normalize-BusPath $cand
    if ([string]::IsNullOrWhiteSpace($norm)) {
      $invalid += ("'$s'：无法规范化")
      continue
    }
    if (-not (Test-NormalizedPathWithinBase $norm $base)) {
      $invalid += ("'$s'：越出任务 cwd（$base）")
      continue
    }
    if ($roots -notcontains $norm) { $roots += $norm }
  }
  $result.roots = @($roots)
  $result.invalid = @($invalid)
  if ($roots.Count -eq 0) {
    $result.ok = $false
    $result.error = '写域非空但没有解析出任何合法子目录'
  } elseif ($invalid.Count -gt 0) {
    $result.ok = $false
    $result.error = ('写域包含非法项：' + ($invalid -join '；'))
  }
  return $result
}

function Test-PathInScope {
  param(
    [Parameter(Mandatory = $true)][string]$FilePath,
    [Parameter(Mandatory = $true)][string]$ScopeRaw,
    [string]$BaseCwd = ''
  )
  if ([string]::IsNullOrWhiteSpace($FilePath) -or [string]::IsNullOrWhiteSpace($ScopeRaw)) { return $false }
  $resolved = Resolve-WriteScope -ScopeRaw $ScopeRaw -BaseCwd $BaseCwd
  if (-not $resolved.ok) { return $false }
  $cleanFile = $FilePath.Trim().Trim('"', "'")
  if (-not [System.IO.Path]::IsPathRooted($cleanFile) -and (-not [string]::IsNullOrWhiteSpace($BaseCwd))) {
    $cleanFile = Join-Path $BaseCwd $cleanFile
  }
  $normFile = Normalize-BusPath $cleanFile
  foreach ($normScope in @($resolved.roots)) {
    if (Test-NormalizedPathWithinBase $normFile $normScope) { return $true }
  }
  return $false
}

# ---------- 单轮时限（v2.3.6） ----------
# 解析本轮执行时限（分钟）：显式 -TimeoutMinutes 优先，否则按收件方默认值。
function Resolve-TaskTimeout {
  param($Req, [string]$Target = '')
  $t = 0
  if ($Req) {
    $raw = $null
    try { $raw = $Req.timeoutMinutes } catch { }
    if ($null -ne $raw -and [int]::TryParse([string]$raw, [ref]$t) -and $t -ge 1) {
      if ($t -gt $script:MaxTimeoutMinutes) { return $script:MaxTimeoutMinutes }
      return $t
    }
  }
  $tg = if ($Target) { $Target } else { $(if ($Req) { [string]$Req.to } else { '' }) }
  if ($script:DefaultTimeoutMinutes.ContainsKey($tg)) { return [int]$script:DefaultTimeoutMinutes[$tg] }
  return 30
}

# 收尾窗口（秒）：预算的 10%，夹在 60 秒 ~ 10 分钟之间；窗口内投“收尾交卷”指令。
function Get-HandInGraceSeconds {
  param([int]$TimeoutSeconds)
  if ($TimeoutSeconds -le 0) { return 0 }
  $g = [int][math]::Round($TimeoutSeconds * [double]$script:HandInRatio)
  if ($g -lt $script:HandInMinGraceSec) { $g = $script:HandInMinGraceSec }
  if ($g -gt $script:HandInMaxGraceSec) { $g = $script:HandInMaxGraceSec }
  if ($g -ge $TimeoutSeconds) { return 0 }   # 预算太小，留不出窗口就别发收尾指令
  return $g
}

# 落盘扫描（v2.3.6）：代理没回传 touchedFiles 时，用修改时间反推“这轮到底动了哪些文件”。
# 只扫写域目录（不扫整个 cwd，避免代价过大、误伤过多），判定窗口 [Since, Until]。
function Get-FilesModifiedBetween {
  param(
    [string[]]$Paths = @(),
    [datetime]$Since,
    [datetime]$Until,
    [int]$MaxEntries = 20000
  )
  $sinceUtc = $Since.ToUniversalTime()
  $untilUtc = $Until.ToUniversalTime()
  $hits = New-Object System.Collections.Generic.List[string]
  $scanned = 0
  $truncated = $false
  $errors = 0
  foreach ($p in @($Paths)) {
    if ([string]::IsNullOrWhiteSpace($p)) { continue }
    if (-not (Test-Path -LiteralPath $p -PathType Container)) { continue }
    $stack = New-Object System.Collections.Stack
    $stack.Push($p)
    while ($stack.Count -gt 0) {
      $dir = [string]$stack.Pop()
      try {
        foreach ($sub in [System.IO.Directory]::EnumerateDirectories($dir)) { $stack.Push($sub) }
        foreach ($file in [System.IO.Directory]::EnumerateFiles($dir)) {
          $scanned++
          if ($scanned -gt $MaxEntries) { $truncated = $true; break }
          try {
            $t = [System.IO.File]::GetLastWriteTimeUtc($file)
            if ($t -ge $sinceUtc -and $t -le $untilUtc) { $hits.Add($file) }
          } catch { $errors++ }
        }
      } catch { $errors++ }
      if ($truncated) { break }
    }
    if ($truncated) { break }
  }
  return [ordered]@{
    files     = @($hits)
    scanned   = $scanned
    truncated = $truncated
    errors    = $errors
    since     = $Since.ToString('o')
    until     = $Until.ToString('o')
  }
}

# ---------- 任务书完整性（v2.4.0，只记录不拦单） ----------
# 结构化七项：目标 / 交付物 / 写域 / 格式与口径 / 参考材料 / 验收标准 / 时限。
# 只对 action=task 评估；followup / amend / rework / objection 天然只有增量，不评估。
function Get-BriefAssessment {
  param($Req, [string]$WriteScope = '', [switch]$ReadOnly, [int]$TimeoutMinutes = 0)
  $action = if ($Req -and $Req.action) { [string]$Req.action } else { 'task' }
  $acceptedHeadings = [ordered]@{
    '目标'       = @('目标', '任务目标', '背景与目标', '目的')
    '交付物'     = @('交付物', '必须交付', '交付', '产物', '输出', '目标文件', '成果')
    '写域'       = @('写域', '允许写', '写入范围', '只改（或发送时带 -WriteScope）')
    '格式与口径' = @('格式与口径', '格式', '口径', '体例', '风格', '模板', '字数', '篇幅')
    '参考材料'   = @('参考材料', '参考', '材料', '依据', '输入', '底账', '资料', '数据源')
    '验收标准'   = @('验收标准', '验收', '合格', '完成标准', '质量要求', '必须包含', '判定标准')
    '时限'       = @('时限', '截止', '工期', '时间要求', 'deadline（或发送时带 -TimeoutMinutes）')
  }
  $result = [ordered]@{
    checked          = $false
    action           = $action
    score            = 0
    total            = 7
    found            = @()
    missing          = @()
    critical         = @()
    incomplete       = $false
    hint             = $null
    acceptedHeadings = $acceptedHeadings
  }
  if ($action -ne 'task') {
    $result.hint = '非首发任务（增量/返工/异议），不做任务书完整性评估'
    return $result
  }
  $body = ''
  if ($Req) { $body = [string]$Req.body }
  $ws = [string]$WriteScope
  if ([string]::IsNullOrWhiteSpace($ws) -and $Req) { $ws = [string]$Req.writeScope }
  $ro = [bool]$ReadOnly -or [bool]($Req -and $Req.readOnly)

  $lines = $body -split "`r?`n"

  $items = [ordered]@{}
  $items['目标'] = [bool]((Test-BriefHeading -Lines $lines -Names @('目标', '任务目标', '目的', '背景与目标')) -or ($body -match '请(你)?(帮我)?(完成|整理|输出|做|把)'))
  $items['交付物'] = [bool]((Test-BriefHeading -Lines $lines -Names @('交付', '交付物', '产物', '输出', '目标文件', '成果')) -or ($body -match '\.(md|docx|xlsx|pptx|csv|json|txt|pdf)\b') -or ($body -match '写入\s*[`"'']?\S+'))
  $items['写域'] = [bool]((-not [string]::IsNullOrWhiteSpace($ws)) -or (Test-BriefHeading -Lines $lines -Names @('写域', '允许写', '写入范围', '只改')))
  $items['格式与口径'] = [bool]((Test-BriefHeading -Lines $lines -Names @('格式', '口径', '体例', '风格', '模板', '字数', '篇幅')) -or ($body -match '统一稿约|模板|体例'))
  $items['参考材料'] = [bool]((Test-BriefHeading -Lines $lines -Names @('参考', '材料', '依据', '输入', '底账', '资料', '数据源')) -or ($body -match '[A-Za-z]:\\') -or ($body -match '见\s*\S+\.(md|docx|xlsx|pdf)'))
  $items['验收标准'] = [bool]((Test-BriefHeading -Lines $lines -Names @('验收', '合格', '完成标准', '质量要求', '必须包含', '判定标准')) -or ($body -match '验收(标准)?[：:]'))
  $items['时限'] = [bool](($TimeoutMinutes -ge 1) -or (Test-BriefHeading -Lines $lines -Names @('时限', '截止', '工期', '时间要求', 'deadline')))

  $found = @()
  $missing = @()
  foreach ($k in $items.Keys) {
    if ($items[$k]) { $found += $k } else { $missing += $k }
  }
  $critical = @()
  if ($missing -contains '交付物') { $critical += '交付物（产物路径/文件名）' }
  if ($missing -contains '验收标准') { $critical += '验收标准（怎么算做完）' }
  if ((-not $ro) -and ($missing -contains '写域')) { $critical += '写域（允许改哪些目录）' }

  $result.checked = $true
  $result.found = @($found)
  $result.missing = @($missing)
  $result.score = $found.Count
  $result.critical = @($critical)
  $result.incomplete = ($critical.Count -gt 0)
  # v2.6.0：标题可带 Markdown / 中文序号 / 小数编号 / 括号编号；提示里直接给出可照抄的写法。
  $examples = @{
    '目标'       = '## 一、目标'
    '交付物'     = '## 四、必须交付（列明文件名）'
    '写域'       = '## 写域（或发送时带 -WriteScope）'
    '格式与口径' = '## 二、口径'
    '参考材料'   = '## 参考材料'
    '验收标准'   = '## 4.6 验收标准（怎样算做完）'
    '时限'       = '## 时限（或发送时带 -TimeoutMinutes）'
  }
  $missingTips = @()
  foreach ($mk in @($missing)) {
    if ($examples.ContainsKey([string]$mk)) { $missingTips += ($examples[[string]$mk]) }
  }
  if ($result.incomplete) {
    $result.hint = ('任务书缺关键项：' + ($critical -join '；') + '。写法示例：' + ($missingTips -join '；') + '。标题可带 Markdown/中文序号/括号或小数编号（如 一、/（一）/1./4.6），也可写成「验收标准：…」这样的字段行。现在发也不会被拦，但收件方大概率要靠追问补齐。')
  } elseif ($missing.Count -gt 0) {
    $result.hint = ('任务书基本可用，仍可补：' + ($missing -join '、') + '。写法示例：' + ($missingTips -join '；'))
  }
  return $result
}

function ConvertTo-BriefHeadingText {
  param([string]$Line)
  $t = ([string]$Line).Trim()
  if (-not $t) { return '' }
  for ($i = 0; $i -lt 3; $i++) {
    $before = $t
    $t = $t -replace '^>\s*', ''
    $t = $t -replace '^#{1,6}\s*', ''
    $t = $t -replace '^[-*•·]\s+', ''
    if ($t -eq $before) { break }
  }
  $t = $t.Trim()
  # 标题行里的粗体标记可能在冒号前（**验收标准**：…），直接全部去掉 ** 更稳
  $t = $t -replace '\*\*', ''
  $t = $t -replace '^\*{1,2}', '' -replace '\*{1,2}$', ''
  for ($i = 0; $i -lt 2; $i++) {
    $before = $t
    $t = $t -replace '^(?:第?[一二三四五六七八九十百零〇]+[章节部分条]?[、.．:：)）]\s*)', ''
    $t = $t -replace '^(?:[（(][一二三四五六七八九十百零〇0-9]+[)）]\s*)', ''
    # 小数编号整体剥离（4.6 / 4.6. / 4.6 ），避免只剥掉 "4." 留下 "6 验收标准"
    $t = $t -replace '^(?:[0-9]+(?:\.[0-9]+)+(?:[、.．:：)）])?\s*(?=\S)|[0-9]+[、.．:：)）]\s*|[0-9]+\s+(?=\S))', ''
    $t = $t -replace '^(?:[A-Za-z][、.．:：)）]\s*)', ''
    $t = $t.Trim()
    $t = $t -replace '\*\*', ''
    $t = $t -replace '^\*{1,2}', '' -replace '\*{1,2}$', ''
    $t = $t.Trim()
    if ($t -eq $before) { break }
  }
  return $t.Trim()
}

function Test-BriefHeading {
  param([string[]]$Lines = @(), [string[]]$Names = @())
  foreach ($ln in @($Lines)) {
    $t = ConvertTo-BriefHeadingText ([string]$ln)
    if (-not $t) { continue }
    foreach ($n in @($Names)) {
      if ($t.StartsWith($n, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
      if ($t -match ('^' + [regex]::Escape($n) + '\s*[：:]')) { return $true }
      # 标题行里关键词靠后也算（如「4.6 验收标准（怎样算做完）」「关于本任务的验收标准」）；
      # 只对短行生效，避免把长段落里的“目标/依据/模板”等普通用词误判成小节标题。
      if ($t.Length -le 36 -and ($t.IndexOf($n, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)) { return $true }
    }
  }
  return $false
}

# ---------- 阶段交卷（v2.6.0） ----------
# 默认在时限的 1/4 处（夹在 5~30 分钟）安排一次“阶段交卷”：先落盘当前版本 + stage 进度，再继续。
# 时限不足 10 分钟的小任务不自动加阶段提醒（收尾窗口本身已够用）。
function Get-AutoCheckpointMinutes {
  param([int]$TimeoutMinutes)
  if ($TimeoutMinutes -lt 10) { return 0 }
  $m = [int][math]::Floor($TimeoutMinutes * 0.25)
  if ($m -lt 5) { $m = 5 }
  if ($m -gt 30) { $m = 30 }
  return $m
}

# 阶段交卷点必须早于收尾窗口起点，否则交卷指令会和收尾指令撞车。
function Test-CheckpointWindowFits {
  param([int]$CheckpointMinutes, [int]$TimeoutMinutes)
  if ($CheckpointMinutes -le 0) { return $true }
  $timeoutSec = $TimeoutMinutes * 60
  $grace = Get-HandInGraceSeconds $timeoutSec
  if ($grace -le 0) { return (($CheckpointMinutes * 60) -lt $timeoutSec) }
  return (($CheckpointMinutes * 60) -lt ($timeoutSec - $grace))
}

function Get-ProgressEntries {
  param([string]$Id)
  $list = New-Object System.Collections.Generic.List[object]
  if (-not (Test-SafeBusId $Id)) { return @() }
  $p = Join-BusIdPath 'state\progress' $Id '.jsonl'
  if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return @() }
  try {
    $raw = Read-TextBomless $p
    foreach ($line in ($raw -split "`n")) {
      $t = ([string]$line).Trim()
      if (-not $t) { continue }
      try {
        $o = $t | ConvertFrom-Json
        if ($o) {
          # PS 5.1 会把 ISO 时间字符串自动转成 DateTime；统一回 ISO 字符串，避免 outbox 里出现本地化的 "12/20/2026 ..."。
          if ($o.ts) { $o | Add-Member -Force -NotePropertyName ts -NotePropertyValue (Format-BusTimestamp $o.ts) }
          $list.Add($o)
        }
      } catch { }
    }
  } catch { }
  return @($list.ToArray())
}

function Get-LatestProgressEntry {
  param([string]$Id)
  $all = @(Get-ProgressEntries -Id $Id)
  if ($all.Count -eq 0) { return $null }
  return $all[$all.Count - 1]
}

# ---------- 自动回执 receipt.json 与产物核验（v2.6.0） ----------
# CSV/TSV 的记录数：按 RFC 4180 的引号规则逐字符数，正确处理字段内换行与双引号转义。
function Get-DelimitedRecordCount {
  param([string]$Text)
  if ([string]::IsNullOrEmpty($Text)) { return 0 }
  $quote = [char]34
  $cr = [char]13
  $lf = [char]10
  $records = 0
  $inQuotes = $false
  $hasContent = $false
  $i = 0
  $len = $Text.Length
  if ($len -gt 0 -and $Text[0] -eq [char]0xFEFF) { $i = 1 }
  while ($i -lt $len) {
    $ch = $Text[$i]
    if ($inQuotes) {
      if ($ch -eq $quote) {
        if (($i + 1 -lt $len) -and ($Text[$i + 1] -eq $quote)) { $i += 2; continue }
        $inQuotes = $false
      }
      $i++
      continue
    }
    if ($ch -eq $quote) { $inQuotes = $true; $hasContent = $true; $i++; continue }
    if ($ch -eq $cr -or $ch -eq $lf) {
      if ($ch -eq $cr -and ($i + 1 -lt $len) -and ($Text[$i + 1] -eq $lf)) { $i++ }
      if ($hasContent) { $records++ }
      $hasContent = $false
      $i++
      continue
    }
    if (-not [char]::IsWhiteSpace($ch)) { $hasContent = $true }
    $i++
  }
  if ($hasContent) { $records++ }
  return $records
}

function Get-TextFileMetrics {
  param([string]$Path)
  $res = [ordered]@{ recordCount = $null; countKind = $null; lineCount = $null }
  try {
    $ext = [System.IO.Path]::GetExtension([string]$Path).ToLowerInvariant()
    if (@('.csv', '.tsv') -contains $ext) {
      $txt = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
      $total = Get-DelimitedRecordCount $txt
      $dataRows = if ($total -gt 0) { $total - 1 } else { 0 }
      $res.recordCount = [int]$dataRows
      $res.countKind = 'csvDataRows'
    } elseif (@('.jsonl', '.ndjson') -contains $ext) {
      $n = 0
      foreach ($ln in [System.IO.File]::ReadLines($Path, [System.Text.Encoding]::UTF8)) {
        if (-not [string]::IsNullOrWhiteSpace($ln)) { $n++ }
      }
      $res.recordCount = [int]$n
      $res.countKind = 'jsonlLines'
    } elseif ($ext -eq '.json') {
      try {
        $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
        if ($raw.Length -gt 0 -and $raw[0] -eq [char]0xFEFF) { $raw = $raw.Substring(1) }
        $o = $raw | ConvertFrom-Json
        if ($o -is [System.Array]) {
          $res.recordCount = [int]@($o).Count
          $res.countKind = 'jsonArrayItems'
        }
      } catch { }
    } elseif (@('.md', '.markdown', '.txt', '.log', '.rst') -contains $ext) {
      $lines = [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)
      $res.lineCount = [int]@($lines).Count
      $res.countKind = 'lines'
    }
  } catch { }
  return $res
}

function New-BusAutoReceipt {
  param(
    [string]$MsgId = '',
    [string[]]$Files = @(),
    [string]$Status = 'done',
    [string]$Cwd = '',
    [string]$WriteScope = '',
    [string]$GeneratedAt = '',
    [string]$ErrorText = '',
    [string[]]$Warnings = @(),
    [string]$Quality = ''
  )
  if ([string]::IsNullOrWhiteSpace($GeneratedAt)) { $GeneratedAt = (Get-Date).ToString('o') }
  $outcome = switch ([string]$Status) {
    'done'    { 'succeeded' }
    'partial' { 'partial' }
    default   { 'failed' }
  }
  $warnList = @(@($Warnings) | ForEach-Object { [string]$_ } | Where-Object { $_ })
  if ([string]::IsNullOrWhiteSpace($Quality)) {
    $Quality = if (([string]$Status -eq 'done') -and ($warnList.Count -eq 0)) { 'pass' } else { 'warn' }
  }
  $fileList = New-Object System.Collections.Generic.List[object]
  $hashMap = [ordered]@{}
  $missing = @()
  $seen = @{}
  $cwdFull = if ([string]::IsNullOrWhiteSpace($Cwd)) { '' } else { (Normalize-BusPath $Cwd).TrimEnd('\') }
  foreach ($raw in @($Files)) {
    if ([string]::IsNullOrWhiteSpace([string]$raw)) { continue }
    $full = ''
    try { $full = [System.IO.Path]::GetFullPath([string]$raw) } catch { continue }
    $key = $full.ToLowerInvariant()
    if ($seen.ContainsKey($key)) { continue }
    $seen[$key] = $true
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { $missing += $full; continue }
    try {
      $fi = Get-Item -LiteralPath $full
      $sha = (Get-FileHash -LiteralPath $full -Algorithm SHA256).Hash
      $metrics = Get-TextFileMetrics -Path $full
      $rel = $null
      if ($cwdFull -and $full.StartsWith($cwdFull + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        $rel = $full.Substring($cwdFull.Length).TrimStart('\')
      }
      $entry = [ordered]@{
        path        = $full
        relativePath = $rel
        sizeBytes   = [long]$fi.Length
        sha256      = $sha
        modifiedAt  = $fi.LastWriteTime.ToString('o')
        recordCount = $metrics.recordCount
        countKind   = $metrics.countKind
        lineCount   = $metrics.lineCount
      }
      $fileList.Add($entry)
      $hashMap[$full] = $sha
    } catch {
      $missing += ('读取失败：' + $full + '（' + $_.Exception.Message + '）')
    }
  }
  $filesArr = @($fileList.ToArray())
  $blockers = @()
  if (-not [string]::IsNullOrWhiteSpace($ErrorText)) { $blockers += $ErrorText }
  $ver = ('总线自动生成（agent-bus v{0}，{1}）：逐个文件实算大小/SHA256；CSV/TSV=数据行（不含表头、正确处理引号内换行）、JSONL=非空行、JSON 数组=元素数、Markdown/文本=行数。' -f $script:BusVersion, $GeneratedAt)
  return [ordered]@{
    schema        = 'agentbus-auto-receipt/1'
    kind          = 'agentbus-auto-receipt'
    autoGenerated = $true
    msgId         = $MsgId
    status        = [string]$Status
    outcome       = $outcome
    quality       = $Quality
    generatedAt   = $GeneratedAt
    generatedBy   = ('agent-bus ' + $script:BusVersion)
    cwd           = $Cwd
    writeScope    = $WriteScope
    artifactCount = $filesArr.Count
    files         = $filesArr
    hashes        = $hashMap
    verification  = $ver
    blockers      = @($blockers)
    warnings      = @($warnList)
    missingFiles  = @($missing)
    note          = '本回执由总线在收口时按磁盘最终文件自动生成；正文/中文回执里的数字若与本回执不一致，以本回执和磁盘最终文件为准。'
  }
}

function Resolve-BusRelativePath {
  param([string]$PathText, [string]$BaseDir = '')
  $p = ([string]$PathText).Trim().Trim('`').Trim('"').Trim("'")
  if ([string]::IsNullOrWhiteSpace($p)) { return '' }
  if ($p -match '^[A-Za-z]:[\\/]' -or [System.IO.Path]::IsPathRooted($p)) { return [System.IO.Path]::GetFullPath($p) }
  if (-not [string]::IsNullOrWhiteSpace($BaseDir)) { return [System.IO.Path]::GetFullPath((Join-Path $BaseDir $p)) }
  return [System.IO.Path]::GetFullPath($p)
}

# 用回执里记录的大小/时间/SHA256/记录数核对现在的磁盘文件。
# 不带 -Deep：先看存在性、大小、mtime（以及记录数，若有）；-Deep：实算 SHA256 与记录数。
function Test-ReceiptFiles {
  param($Receipt, [switch]$Deep)
  $problems = @()
  $items = @()
  $files = @()
  if ($Receipt -and $Receipt.files) { $files = @($Receipt.files) }
  $baseDir = ''
  if ($Receipt -and $Receipt.cwd) { $baseDir = [string]$Receipt.cwd }
  foreach ($f in $files) {
    $pathText = ''
    $expSha = ''
    $expSize = $null
    $expCount = $null
    $expMod = ''
    $expKind = ''
    if ($f -is [string]) {
      $pathText = [string]$f
    } else {
      $pathText = [string]$f.path
      if ($f.sha256) { $expSha = ([string]$f.sha256).ToUpperInvariant() }
      if ($null -ne $f.sizeBytes) { $expSize = [long]$f.sizeBytes }
      if ($null -ne $f.recordCount) { $expCount = [long]$f.recordCount }
      if ($f.modifiedAt) { $expMod = [string]$f.modifiedAt }
      if ($f.countKind) { $expKind = [string]$f.countKind }
    }
    if ([string]::IsNullOrWhiteSpace($pathText)) { $problems += '回执里有一项文件缺 path'; continue }
    $full = ''
    try { $full = Resolve-BusRelativePath -PathText $pathText -BaseDir $baseDir } catch { $problems += ('回执里的路径非法：' + $pathText); continue }
    $item = [ordered]@{
      path = $full; status = 'ok'; expectedSizeBytes = $expSize; actualSizeBytes = $null
      expectedSha256 = $expSha; actualSha256 = $null; expectedRecordCount = $expCount; actualRecordCount = $null
      mtimeChanged = $false; hashChecked = $false
    }
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
      $item.status = 'missing'
      $problems += ('产物缺失：' + $full)
      $items += $item
      continue
    }
    try {
      $fi = Get-Item -LiteralPath $full
      $item.actualSizeBytes = [long]$fi.Length
      if ($null -ne $expSize -and $expSize -ne [long]$fi.Length) {
        $item.status = 'size_mismatch'
        $problems += ('大小不一致：' + $full + '（回执 ' + $expSize + ' 字节 / 现在 ' + $fi.Length + ' 字节）')
      }
      if ($expMod) {
        try {
          $expDt = ConvertTo-BusDateTime $expMod
          $diff = [math]::Abs(($fi.LastWriteTime - $expDt).TotalSeconds)
          if ($diff -gt 1.0) { $item.mtimeChanged = $true }
        } catch { }
      }
      $needHash = [bool]$Deep -or ($expSha -and (-not $expMod))
      if ($needHash -and $expSha) {
        $actualSha = (Get-FileHash -LiteralPath $full -Algorithm SHA256).Hash.ToUpperInvariant()
        $item.actualSha256 = $actualSha
        $item.hashChecked = $true
        if ($actualSha -ne $expSha) {
          if ($item.status -eq 'ok') { $item.status = 'hash_mismatch' }
          $problems += ('SHA256 不一致（内容已变）：' + $full)
        }
      }
      $needMetrics = [bool]$Deep -or ($null -ne $expCount)
      if ($needMetrics) {
        $metrics = Get-TextFileMetrics -Path $full
        if ($null -ne $metrics.recordCount) {
          $item.actualRecordCount = $metrics.recordCount
          if ($null -ne $expCount -and [long]$expCount -ne [long]$metrics.recordCount) {
            if ($item.status -eq 'ok') { $item.status = 'count_mismatch' }
            $problems += ('记录数不一致：' + $full + '（回执 ' + $expCount + ' / 现在 ' + $metrics.recordCount + '，' + [string]$metrics.countKind + '）')
          }
        }
      }
      if ($item.status -eq 'ok' -and $item.mtimeChanged) {
        if (-not $item.hashChecked) {
          $item.status = 'changed_since_receipt'
          $problems += ('文件修改时间与收口回执不符（可能被改写；加 -VerifyFiles 可复核哈希）：' + $full)
        } else {
          $problems += ('提示（内容哈希未变，仅修改时间变了）：' + $full)
        }
      }
    } catch {
      $item.status = 'read_error'
      $problems += ('读取核验失败：' + $full + '（' + $_.Exception.Message + '）')
    }
    $items += $item
  }
  $fatalProblems = @($problems | Where-Object { $_ -notmatch '^提示（' })
  $ok = ($fatalProblems.Count -eq 0)
  $msg = if ($ok) {
    ('产物与收口回执一致（' + @($items).Count + ' 个文件；' + $(if ($Deep) { '已核对 SHA256/记录数/大小/时间' } else { '已核对存在性/大小/时间/记录数' }) + '）')
  } else {
    ('回执与产物不一致，请以最终文件为准：' + ($fatalProblems -join '；'))
  }
  return [ordered]@{
    ok = $ok; verdict = $(if ($ok) { 'ok' } else { 'mismatch' }); deep = [bool]$Deep
    checkedAt = (Get-Date).ToString('o'); fileCount = @($items).Count
    files = @($items); problems = @($fatalProblems); notes = @($problems | Where-Object { $_ -match '^提示（' }); message = $msg
  }
}

function Get-DeclaredReceiptFromReply {
  param([string]$Reply)
  if ([string]::IsNullOrWhiteSpace($Reply)) { return $null }
  $m = [regex]::Match($Reply, '(?im)^\s*receipt\s*[:：]\s*(.+?)\s*$')
  if (-not $m.Success) { return $null }
  $raw = $m.Groups[1].Value.Trim().Trim('`').Trim('"').Trim("'")
  if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
  return $raw
}

function Test-DeclaredReceipt {
  param([string]$PathRaw, [string]$BaseDir = '', [switch]$Deep)
  $out = [ordered]@{
    declaredPath = $PathRaw; resolvedPath = $null; exists = $false; valid = $false
    ok = $false; verdict = 'missing'; fileCount = 0; problems = @(); message = ''
  }
  try { $out.resolvedPath = Resolve-BusRelativePath -PathText $PathRaw -BaseDir $BaseDir } catch { $out.message = ('回执路径非法：' + $PathRaw); return $out }
  if (-not (Test-Path -LiteralPath $out.resolvedPath -PathType Leaf)) {
    $out.message = ('中文回执声明的 receipt 文件不存在：' + $out.resolvedPath)
    return $out
  }
  $out.exists = $true
  $decl = Read-JsonFile $out.resolvedPath
  if (-not $decl) { $out.message = ('回执文件无法解析为 JSON：' + $out.resolvedPath); return $out }
  $out.valid = $true
  $base = if (-not [string]::IsNullOrWhiteSpace($BaseDir)) { $BaseDir } else { Split-Path -Parent $out.resolvedPath }
  $files = @()
  if ($decl.files) { $files = @($decl.files) }
  $out.fileCount = @($files).Count
  $problems = @()
  $items = @()
  $seen = 0
  foreach ($f in $files) {
    $pathText = ''; $sha = ''; $size = $null; $rc = $null
    if ($f -is [string]) { $pathText = [string]$f }
    else {
      $pathText = [string]$f.path
      if ($f.sha256) { $sha = ([string]$f.sha256).ToUpperInvariant() }
      if ($null -ne $f.sizeBytes) { $size = [long]$f.sizeBytes }
      if ($null -ne $f.recordCount) { $rc = [long]$f.recordCount }
    }
    if ([string]::IsNullOrWhiteSpace($pathText)) { $problems += '声明回执里有一项缺 path'; continue }
    $full = ''
    try { $full = Resolve-BusRelativePath -PathText $pathText -BaseDir $base } catch { $problems += ('声明回执路径非法：' + $pathText); continue }
    $it = [ordered]@{ path = $full; status = 'ok'; expectedSha256 = $sha; actualSha256 = $null; expectedRecordCount = $rc; actualRecordCount = $null }
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
      $it.status = 'missing'; $problems += ('声明回执列出的产物不存在：' + $full); $items += $it; continue
    }
    try {
      $fi = Get-Item -LiteralPath $full
      if ($null -ne $size -and $size -ne [long]$fi.Length) {
        $it.status = 'size_mismatch'; $problems += ('声明回执大小与实际不符：' + $full + '（声明 ' + $size + ' / 实际 ' + $fi.Length + '）')
      }
      if ($sha) {
        $actual = (Get-FileHash -LiteralPath $full -Algorithm SHA256).Hash.ToUpperInvariant()
        $it.actualSha256 = $actual
        if ($actual -ne $sha) { if ($it.status -eq 'ok') { $it.status = 'hash_mismatch' }; $problems += ('声明回执 SHA256 与实际不符：' + $full) }
      }
      if ($null -ne $rc) {
        $metrics = Get-TextFileMetrics -Path $full
        $it.actualRecordCount = $metrics.recordCount
        if ($null -ne $metrics.recordCount -and [long]$metrics.recordCount -ne $rc) {
          if ($it.status -eq 'ok') { $it.status = 'count_mismatch' }; $problems += ('声明回执记录数与实际不符：' + $full + '（声明 ' + $rc + ' / 实际 ' + $metrics.recordCount + '）')
        }
      }
    } catch { $problems += ('声明回执核验失败：' + $full + '（' + $_.Exception.Message + '）'); $it.status = 'read_error' }
    $items += $it
    $seen++
  }
  $out.ok = ($problems.Count -eq 0)
  $out.verdict = if ($out.ok) { 'ok' } else { 'mismatch' }
  $out.problems = @($problems)
  $out['files'] = @($items)
  $out.message = if ($out.ok) { ('中文回执声明的 receipt 文件与磁盘一致（' + $seen + ' 个文件）') } else { ('回执与产物不一致，请以最终文件为准：' + ($problems -join '；')) }
  return $out
}

# result/watch 的统一核验入口：自动 receipt.json + 回复里声明的 receipt: <路径>。
function Get-BusReceiptCheck {
  param($OutMsg, [string]$MsgId = '', [switch]$Deep)
  $id = if (-not [string]::IsNullOrWhiteSpace($MsgId)) { $MsgId } else { [string]$OutMsg.id }
  $receiptPath = ''
  try { $receiptPath = if ($OutMsg -and $OutMsg.receiptPath) { [string]$OutMsg.receiptPath } else { Join-BusIdPath 'state\receipts' $id '.json' } } catch { $receiptPath = '' }
  $auto = $null
  if ($receiptPath -and (Test-Path -LiteralPath $receiptPath -PathType Leaf)) { $auto = Read-JsonFile $receiptPath }
  $autoCheck = if ($auto) { Test-ReceiptFiles -Receipt $auto -Deep:$Deep } else { $null }
  $declaredRaw = if ($OutMsg) { Get-DeclaredReceiptFromReply ([string]$OutMsg.reply) } else { $null }
  $declaredCheck = $null
  if ($declaredRaw) {
    $base = if ($OutMsg -and $OutMsg.cwd) { Normalize-BusPath ([string]$OutMsg.cwd) } else { '' }
    $declaredCheck = Test-DeclaredReceipt -PathRaw $declaredRaw -BaseDir $base -Deep:$Deep
  }
  $problems = @()
  if ($autoCheck -and (-not $autoCheck.ok)) { $problems += @($autoCheck.problems) }
  if ($declaredCheck -and (-not $declaredCheck.ok)) { $problems += @($declaredCheck.problems) }
  $ok = ($problems.Count -eq 0)
  $verdict = if (-not $auto -and -not $declaredCheck) { 'no_receipt' } elseif ($ok) { 'ok' } else { 'mismatch' }
  $message = ''
  if ($verdict -eq 'no_receipt') {
    $message = '该消息没有自动 receipt.json，也没有声明 receipt 文件（旧版本消息，无法核验）'
  } elseif ($verdict -eq 'ok') {
    $parts = @()
    if ($autoCheck) { $parts += ('自动回执：' + $autoCheck.message) }
    if ($declaredCheck) { $parts += ('声明回执：' + $declaredCheck.message) }
    $message = ($parts -join '；')
  } else {
    $message = ('回执与产物不一致，请以最终文件为准：' + (($problems | Select-Object -Unique) -join '；'))
  }
  return [ordered]@{
    ok = $ok; verdict = $verdict; deep = [bool]$Deep; checkedAt = (Get-Date).ToString('o')
    message = $message; problems = @($problems | Select-Object -Unique)
    receiptPath = $(if ($receiptPath) { $receiptPath } else { $null })
    receipt = $auto
    auto = $autoCheck
    declared = $declaredCheck
  }
}

# 同会话在队/在跑的消息数（-DryRun 用）
function Get-QueuedSessionCount {
  param([string]$SessionKey)
  $n = 0
  if ([string]::IsNullOrWhiteSpace($SessionKey)) { return 0 }
  foreach ($dir in @('queue\inbox', 'queue\processing')) {
    $p = Join-Bus $dir
    if (-not (Test-Path -LiteralPath $p)) { continue }
    foreach ($f in (Get-ChildItem -LiteralPath $p -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
      $r = Read-JsonFile $f.FullName
      if (-not $r) { continue }
      $cwd2 = Normalize-BusPath ([string]$r.cwd)
      $scope2 = Get-SessionTaskScope ([string]$r.taskTag) ([string]$r.root)
      $k = Get-SessionKey ([string]$r.from) ([string]$r.to) $cwd2 $scope2
      if ($k -eq $SessionKey) { $n++ }
    }
  }
  return $n
}

# 合并补丁正文（v2.4.0）：把排队中的同链补丁并成一条，附逐条来源标注
function New-MergedBody {
  param([string]$HeadBody, [object[]]$Additions = @(), [int]$MaxChars = 0)
  $limit = if ($MaxChars -gt 0) { $MaxChars } else { 120000 }
  $body = [string]$HeadBody
  $applied = @()
  $skipped = @()
  $i = 0
  foreach ($a in @($Additions)) {
    $i++
    $tag = ('{0}（{1}，原 {2}）' -f $i, [string]$a.id, [string]$a.createdLabel)
    $block = "`r`n`r`n──────── 追补 $tag ────────`r`n" + [string]$a.body
    if (($body.Length + $block.Length) -gt $limit) { $skipped += [string]$a.id; continue }
    $body += $block
    $applied += [string]$a.id
  }
  return [ordered]@{ body = $body; applied = @($applied); skipped = @($skipped) }
}

function Get-DshWorkspaces {
  $f = Join-Path $env:USERPROFILE '.dsh\storages\workspace.json'
  $out = @()
  $j = Read-JsonFile $f
  if ($j -and $j.tables -and $j.tables.workspaces) {
    foreach ($p in $j.tables.workspaces.PSObject.Properties) {
      if ($p.Value -and $p.Value.path) { $out += (Normalize-BusPath ([string]$p.Value.path)) }
    }
  }
  return $out
}

function Test-DshWorkspace {
  param([string]$Path)
  $ws = Get-DshWorkspaces
  $norm = Normalize-BusPath $Path
  foreach ($w in $ws) {
    if ($w -ieq $norm) { return $true }
  }
  return $false
}

function Get-DedupHash {
  param($Req)
  $from = [string]$Req.from
  $to   = [string]$Req.to
  $cwd  = (Normalize-BusPath ([string]$Req.cwd)).ToLowerInvariant()
  $act  = if ($Req.action) { [string]$Req.action } else { 'task' }
  return (Get-TextHash ($from + '|' + $to + '|' + $cwd + '|' + $act + '|' + [string]$Req.body))
}

# 返回 $null = 通过；返回字符串 = 拒绝原因
function Test-MsgGuard {
  param($Req, [switch]$SkipPauseCheck)

  if ((-not $SkipPauseCheck) -and (Test-Pause)) {
    return '总线已暂停（PAUSE 开关存在），所有派单被拒'
  }
  if (-not $Req) { return '请求内容无法解析' }

  $reqId = [string]$Req.id
  if (-not (Test-SafeBusId $reqId)) {
    return "非法消息 id '$reqId'：只允许字母、数字、下划线、短横线，长度 1-128，且必须以字母或数字开头"
  }
  $rootId = [string]$Req.root
  if (-not (Test-SafeBusId $rootId)) {
    return "非法 root '$rootId'：只允许字母、数字、下划线、短横线，长度 1-128，且必须以字母或数字开头"
  }
  $reqParent = [string]$Req.parent
  if (-not [string]::IsNullOrWhiteSpace($reqParent) -and -not (Test-SafeBusId $reqParent)) {
    return "非法 parent '$reqParent'：只允许字母、数字、下划线、短横线，长度 1-128，且必须以字母或数字开头"
  }

  $from   = [string]$Req.from
  $to     = [string]$Req.to
  $action = if ($Req.action) { [string]$Req.action } else { 'task' }

  if ($script:Agents -notcontains $from) { return "未知发送方 '$from'（只允许 dsh / claude / codex）" }
  if ($script:Agents -notcontains $to)   { return "未知接收方 '$to'（只允许 dsh / claude / codex）" }
  if ($from -eq $to) { return "不能把任务派给自己（from=$from to=$to）" }
  if ($script:Actions -notcontains $action) { return "未知动作类型 '$action'（只允许 task / rework / objection / followup）" }
  if ([string]::IsNullOrWhiteSpace([string]$Req.body)) { return '正文为空' }
  if (([string]$Req.body).Length -gt $script:BodyMaxChars) { return "正文超长（上限 $($script:BodyMaxChars) 字符）" }

  # 单轮时限（v2.3.6）：可省略（按收件方默认），写了就必须是 1..上限的整数
  if ($null -ne $Req.timeoutMinutes -and -not [string]::IsNullOrWhiteSpace([string]$Req.timeoutMinutes)) {
    $tm = 0
    if (-not [int]::TryParse([string]$Req.timeoutMinutes, [ref]$tm)) { return ("timeoutMinutes 非法（'{0}' 不是整数）" -f [string]$Req.timeoutMinutes) }
    if ($tm -lt 1 -or $tm -gt $script:MaxTimeoutMinutes) { return "timeoutMinutes 越界（$tm，允许 1..$($script:MaxTimeoutMinutes)）" }
  }

  # 阶段交卷（v2.6.0）：0=关闭，正整数=开工后第 N 分钟先交一版；必须早于收尾窗口起点。
  if ($null -ne $Req.checkpointMinutes -and -not [string]::IsNullOrWhiteSpace([string]$Req.checkpointMinutes)) {
    $cpm = 0
    if (-not [int]::TryParse([string]$Req.checkpointMinutes, [ref]$cpm)) { return ("checkpointMinutes 非法（'{0}' 不是整数）" -f [string]$Req.checkpointMinutes) }
    if ($cpm -lt 0 -or $cpm -gt $script:MaxTimeoutMinutes) { return "checkpointMinutes 越界（$cpm，允许 0..$($script:MaxTimeoutMinutes)，0=关闭）" }
    if ($cpm -gt 0) {
      $effTimeout = Resolve-TaskTimeout -Req $Req
      if (-not (Test-CheckpointWindowFits -CheckpointMinutes $cpm -TimeoutMinutes $effTimeout)) {
        return ("checkpointMinutes 太晚（第 $cpm 分钟）：必须早于本轮 $effTimeout 分钟时限的收尾窗口起点，给最终收尾留时间")
      }
    }
  }

  if ($Req.blind) {
    if (-not $Req.readOnly) { return '盲判任务必须只读（-Blind 会自动置 readOnly；请勿绕过）' }
    if ($Req.writeScope) { return '盲判任务不能指定写域（-WriteScope）；盲判必须 -ReadOnly' }
    $bi = if ($Req.blindInputs) { @($Req.blindInputs) } else { @() }
    if ($bi.Count -eq 0) { return '盲判任务必须用 -InputFiles 记录输入文件（含 SHA256）' }
  }

  # 写域 fail-closed（v2.3.3）：非空但非法时整单拒绝，不能在 Codex runner 回落到整个 cwd
  if (-not [string]::IsNullOrWhiteSpace([string]$Req.writeScope)) {
    $wr = Resolve-WriteScope -ScopeRaw ([string]$Req.writeScope) -BaseCwd (Normalize-BusPath ([string]$Req.cwd))
    if (-not $wr.ok) { return ('写域非法：' + $wr.error) }
  }

  # Claude 写任务边界（v2.3.2）：非只读必须显式划写域，避免默认写整个 cwd
  if ($to -eq 'claude' -and -not $Req.readOnly -and [string]::IsNullOrWhiteSpace([string]$Req.writeScope)) {
    return 'Claude 写任务必须指定 -WriteScope（v2.3.2 起硬校验）；只读任务请用 -ReadOnly'
  }

  # 收件目录校验（强制必填 + 存在 + 与正文首行声明一致）
  $normCwd = Normalize-BusPath ([string]$Req.cwd)
  if ([string]::IsNullOrWhiteSpace($normCwd)) {
    return '缺少目标工作目录（-Cwd 必填，禁止隐式继承发件人当前目录以防串池）'
  }
  if (-not (Test-Path -LiteralPath $normCwd -PathType Container)) {
    return "工作目录不存在：$normCwd"
  }
  $decl = Get-BodyPoolDeclaration ([string]$Req.body)
  if (-not $decl.Ok) {
    $poolHint = if ($normCwd -ieq $script:WorkPoolDir) { $script:WorkPoolName } else { $script:GeneralPoolName }
    if ($decl.Error -match '缺少|格式非法') {
      return ($decl.Error + "。请在正文第一行写：【池】" + $poolHint + "｜目标目录 " + $normCwd)
    }
    return $decl.Error
  }
  if ([string]$decl.Target -ine $normCwd) {
    return "串池拦截：正文首行声明的目标目录（$($decl.Target)）与 -Cwd（$normCwd）不一致，请修正后再发"
  }
  $poolErr = Test-BusPoolTarget -Pool $decl.Pool -Target $normCwd -To $to
  if ($poolErr) { return $poolErr }

  # 链路与返工闭环校验
  # v2.3.5（F-02）：类型畸形的 depth/maxDepth 必须优雅拒单，绝不抛异常打断守护扫描
  $d = 0; $m = 0
  if (-not [int]::TryParse([string]$Req.depth, [ref]$d)) { return ("depth 非法（'{0}' 不是整数）" -f [string]$Req.depth) }
  if (-not [int]::TryParse([string]$Req.maxDepth, [ref]$m)) { return ("maxDepth 非法（'{0}' 不是整数）" -f [string]$Req.maxDepth) }
  if ($d -lt 1) { return "depth 非法（$d）" }
  if ($m -lt 1 -or $m -gt $script:MaxDepthCap) { return "maxDepth 非法（$m，允许 1..$($script:MaxDepthCap)）" }

  try {
    $rootState = Read-CoreJsonFile (Join-BusIdPath 'state\roots' $rootId '.json') -Label ("root 状态 $rootId") -AllowMissing
  } catch {
    return ('核心状态损坏，拒绝派单：' + $_.Exception.Message)
  }
  $rootTotal = 0
  if ($rootState -and $rootState.msgCount) { $rootTotal = [int]$rootState.msgCount }
  if ($rootTotal -ge $script:MaxRootMsgs) {
    return "同一任务链路总交互数已达上限（$rootTotal / $($script:MaxRootMsgs)，root=$($Req.root)），请停下来人工确认"
  }

  $hop = @()
  if ($Req.hop) { $hop = @(@($Req.hop) | ForEach-Object { [string]$_ }) }

  if ($action -eq 'task') {
    if ($d -gt $m) {
      return "超出层级预算：depth=$d / maxDepth=$m —— 你已经是最后一棒，必须自己做完并把结果返回，不许再派"
    }
    if ($hop -contains $to) {
      return "回环拦截：目标 '$to' 已经在链路（$($hop -join ' > ')）上，禁止派回去（若要提异议请用 -Action objection，若要返工请用 -Action rework）"
    }
    if ($d -gt 1 -and ($hop -notcontains $from)) {
      return "链路不连续：depth>1 时发送方 '$from' 必须出现在链路（$($hop -join ' > ')）里"
    }
    if ($rootState -and $rootState.visited) {
      $visited = @(@($rootState.visited) | ForEach-Object { [string]$_ })
      if ($visited -contains $to) {
        return "同一任务已派发过给 '$to'（root=$($Req.root)）；若为打回返工请显式使用 -Action rework -Parent <msgId>，若为补充追问请用 -Action followup -Parent <msgId>，禁止无声明重复派发"
      }
    }
  } else {
    # rework / objection / followup 必须带有效 Parent
    $parentId = $reqParent
    if ([string]::IsNullOrWhiteSpace($parentId)) {
      return "动作 '$action' 必须指定 -Parent <msgId> 以关联原任务链路"
    }
    $prec = Get-MsgRecord $parentId
    if (-not $prec) {
      return "动作 '$action' 找不到父消息 '$parentId'"
    }
    if ($action -eq 'rework') {
      # 派发方（或同链路发起侧）打回执行方，限最多 2 轮返工
      $pairKey = "$from->$to"
      $used = 0
      if ($rootState -and $rootState.reworkCounts) {
        $prop = $rootState.reworkCounts.PSObject.Properties[$pairKey]
        if ($prop) { $used = [int]$prop.Value }
      }
      if ($used -ge $script:MaxReworkRounds) {
        return "返工上限拦截：$pairKey 在 root=$($Req.root) 下已完成 $used 轮返工（上限 $($script:MaxReworkRounds) 轮）。按质量闭环规定，第 3 轮必须停下来上报负责人！"
      }
    } elseif ($action -eq 'objection') {
      # 接单方就该父消息向原发件人提出异议（仅允许回给直接父消息的 from，且每条父消息限 1 次）
      if ([string]$prec.to -ne $from -or [string]$prec.from -ne $to) {
        return "异议回传方向非法：父消息 '$parentId' 是 $($prec.from)->$($prec.to)，只允许 $($prec.to) 向 $($prec.from) 提异议"
      }
      if ($rootState -and $rootState.objectionParents) {
        $obList = @(@($rootState.objectionParents) | ForEach-Object { [string]$_ })
        if ($obList -contains $parentId) {
          return "异议上限拦截：针对消息 '$parentId' 已提交过一次异议，禁止反复踢皮球"
        }
      }
    }
  }

  # 限流（每小时上限）
  $rateFile = Join-Bus ("state\rate\$from.json")
  $rate = Read-JsonFile $rateFile
  $hits = @()
  if ($rate -and $rate.hits) { $hits = @($rate.hits) }
  $cut = (Get-Date).AddHours(-1)
  $recent = @()
  foreach ($h in $hits) {
    try {
      if ((ConvertTo-BusDateTime $h) -gt $cut) { $recent += (Format-BusTimestamp $h) }
    } catch { }
  }
  if ($recent.Count -ge $script:RateLimit) {
    return "限流：'$from' 最近 1 小时已派 $($recent.Count) 条（上限 $($script:RateLimit)），等一会儿再派"
  }

  # 短窗防手抖内容去重（5 分钟，仅含 running/done；失败会被清除允许立即重试）
  $hash = Get-DedupHash $Req
  $seen = Read-JsonFile (Join-Bus 'state\seen.json')
  if ($seen) {
    $prop = $seen.PSObject.Properties[$hash]
    if ($prop) {
      try {
        $ts = ConvertTo-BusDateTime $prop.Value
        if ((Get-Date).Subtract($ts).TotalMinutes -lt $script:DupMinutes) {
          return "重复投递拦截：$($script:DupMinutes) 分钟内已发过完全相同的内容给 '$to'（目录 $normCwd）；如确需重发请稍等或调整正文说明"
        }
      } catch { }
    }
  }

  return $null
}

# 记录一次投递（daemon 接受后带锁调用）
function Register-Accepted {
  param($Req)
  $acceptedId = [string]$Req.id
  $acceptedRoot = [string]$Req.root
  $acceptedFrom = [string]$Req.from
  if (-not (Test-SafeBusId $acceptedId) -or -not (Test-SafeBusId $acceptedRoot)) {
    throw "拒绝登记非法消息标识（id=$acceptedId root=$acceptedRoot）"
  }
  if ($script:Agents -notcontains $acceptedFrom) {
    throw "拒绝登记未知发送方 '$acceptedFrom'"
  }
  $msgAction = if ($Req.action) { [string]$Req.action } else { 'task' }
  $now = (Get-Date).ToString('o')

  Invoke-WithBusLock -LockName 'state_guard' -LockScript {
    # 1. roots/<root>.json
    $rootFile = Join-BusIdPath 'state\roots' $acceptedRoot '.json'
    $rootState = Read-CoreJsonFile $rootFile -Label ("root 状态 $acceptedRoot") -AllowMissing
    $visited = @()
    $reworkMap = [ordered]@{}
    $obParents = @()
    $msgCount = 0
    $created = $now
    if ($rootState) {
      if ($rootState.created) { $created = Format-BusTimestamp $rootState.created }
      if ($rootState.visited) { $visited = @(@($rootState.visited) | ForEach-Object { [string]$_ }) }
      if ($rootState.msgCount) { $msgCount = [int]$rootState.msgCount }
      if ($rootState.reworkCounts) {
        foreach ($p in $rootState.reworkCounts.PSObject.Properties) { $reworkMap[$p.Name] = [int]$p.Value }
      }
      if ($rootState.objectionParents) { $obParents = @(@($rootState.objectionParents) | ForEach-Object { [string]$_ }) }
    }
    if ($msgAction -eq 'task' -and ($visited -notcontains [string]$Req.to)) {
      $visited += [string]$Req.to
    }
    if ($msgAction -eq 'rework') {
      $pk = "$([string]$Req.from)->$([string]$Req.to)"
      $cur = if ($reworkMap.Contains($pk)) { [int]$reworkMap[$pk] } else { 0 }
      $reworkMap[$pk] = $cur + 1
    }
    if ($msgAction -eq 'objection' -and $Req.parent) {
      $pidStr = [string]$Req.parent
      if ($obParents -notcontains $pidStr) { $obParents += $pidStr }
    }
    $newRootState = [ordered]@{
      root             = [string]$Req.root
      created          = $created
      updated          = $now
      msgCount         = $msgCount + 1
      visited          = @($visited)
      reworkCounts     = $reworkMap
      objectionParents = @($obParents)
    }
    Write-JsonAtomic $rootFile $newRootState

    # 2. rate/<from>.json
    $rateFile = Join-BusIdPath 'state\rate' $acceptedFrom '.json'
    $rate = Read-JsonFile $rateFile
    $hits = @()
    if ($rate -and $rate.hits) { $hits = @($rate.hits) }
    $cut = (Get-Date).AddHours(-2)
    $kept = @()
    foreach ($h in $hits) {
      try { if ((ConvertTo-BusDateTime $h) -gt $cut) { $kept += (Format-BusTimestamp $h) } } catch { }
    }
    $kept += $now
    Write-JsonAtomic $rateFile ([ordered]@{ agent = [string]$Req.from; hits = @($kept) })

    # 3. seen.json
    $hash = Get-DedupHash $Req
    $seen = Read-JsonFile (Join-Bus 'state\seen.json')
    $map = [ordered]@{}
    $cut2 = (Get-Date).AddHours(-1)
    if ($seen) {
      foreach ($p in $seen.PSObject.Properties) {
        try { if ((ConvertTo-BusDateTime $p.Value) -gt $cut2) { $map[$p.Name] = Format-BusTimestamp $p.Value } } catch { }
      }
    }
    $map[$hash] = $now
    Write-JsonAtomic (Join-Bus 'state\seen.json') $map
  } | Out-Null
}

function Clear-SeenDedup {
  param($Req)
  if (-not $Req) { return }
  $hash = Get-DedupHash $Req
  Invoke-WithBusLock -LockName 'state_guard' -LockScript {
    $seen = Read-JsonFile (Join-Bus 'state\seen.json')
    if (-not $seen) { return }
    $map = [ordered]@{}
    $changed = $false
    foreach ($p in $seen.PSObject.Properties) {
      if ($p.Name -eq $hash) { $changed = $true; continue }
      $map[$p.Name] = Format-BusTimestamp $p.Value
    }
    if ($changed) {
      Write-JsonAtomic (Join-Bus 'state\seen.json') $map
    }
  } | Out-Null
}

# ---------- 信封（v2：明确携带 cwd / action / writeScope / 完整 -Cwd 模板） ----------
function New-EnvelopeText {
  param($Req, [string]$SessionKey = '')
  $d = [int]$Req.depth
  $m = [int]$Req.maxDepth
  $remain = $m - $d
  $action = if ($Req.action) { [string]$Req.action } else { 'task' }
  $normCwd = Normalize-BusPath ([string]$Req.cwd)
  $hop = @()
  if ($Req.hop) { $hop = @(@($Req.hop) | ForEach-Object { [string]$_ }) }
  $hopStr = $hop -join ' > '

  if ($remain -gt 0) {
    $redispatch = "还能向下转发 $remain 次；禁止作为 task 派回：$hopStr（有方案异议可用 -Action objection 回给发件方）"
  } else {
    $redispatch = '不能再向下转发 task（你是最后一棒，自己做完返回；若发现致命错误/更优路径，可用 -Action objection 提异议）'
  }

  $me = [string]$Req.to
  $cmdForward = ('powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{0}" send -From ' -f $script:AgentMsgPath) +
                $me + ' -To <' + $script:AgentsHint + '> -Parent ' + [string]$Req.id + ' -Cwd "' + $normCwd + '" -BodyFile "<UTF8正文文件>"'
  $cmdObject  = ('powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{0}" send -From ' -f $script:AgentMsgPath) +
                $me + ' -To ' + [string]$Req.from + ' -Action objection -Parent ' + [string]$Req.id + ' -Cwd "' + $normCwd + '" -BodyFile "<UTF8正文文件>"'

  $nl = "`r`n"
  $lines = @(
    '════════ AGENT-BUS v2 信封（勿删；再派活已自动关联本 msg_id，仍建议显式带 -Parent 与 -Cwd）════════',
    ('msg_id   : ' + [string]$Req.id),
    ('发件人   : ' + [string]$Req.from + '      收件人: ' + $me + '      动作: ' + $action),
    ('工作目录 : ' + $normCwd),
    ('root     : ' + [string]$Req.root + $(if ($Req.parent) { '      parent: ' + [string]$Req.parent } else { '' })),
    ('层级     : ' + $d + ' / ' + $m + $(if ($Req.reworkRound -and [int]$Req.reworkRound -gt 0) { '      返工轮次: 第 ' + [int]$Req.reworkRound + ' / ' + $script:MaxReworkRounds + ' 轮' } else { '' })),
    ('链路     : ' + $hopStr)
  )
  if ($Req.taskTag)    { $lines += ('任务标签 : ' + [string]$Req.taskTag) }
  if ($SessionKey)     { $lines += ('会话键   : ' + $SessionKey) }
  # v2.7.0：把会话批次与交接要求直接写进信封，被派单方不再靠猜；到点由总线自动换新会话
  $batchNum = 0
  try { if ($Req.sessionBatch) { $batchNum = [int]$Req.sessionBatch } } catch { $batchNum = 0 }
  if ($batchNum -ge 1) {
    $autoTurnsTxt = if ($script:SessionAutoNewTurn -ge 1) { ('同一任务同一会话最多连做 ' + $script:SessionAutoNewTurn + ' 批，下一单总线会自动换新会话，不必 -NewSession') } else { '满额后由派单方用 -NewSession 换新' }
    $lines += ('会话批次 : 本任务同会话第 ' + $batchNum + ' 批（上下文到 40%–50% 是交接阈值；' + $autoTurnsTxt + '）')
  }
  if ($Req.autoHandoff) {
    $hReason = if ($Req.handoffReason) { [string]$Req.handoffReason } else { '上一会话已到 40%–50% 交接阈值' }
    $lines += ('会话交接 : ' + $hReason + '——总线已自动开新会话；以下为上一会话最后答复节选，请据此衔接（产物仍在原路径，必要时直接读，不要重复已完成的活）')
    $hExcerpt = ''
    try { if ($Req.handoffExcerpt) { $hExcerpt = ([string]$Req.handoffExcerpt -replace "`r?`n", ' / ') } } catch { $hExcerpt = '' }
    if (-not [string]::IsNullOrWhiteSpace($hExcerpt)) { $lines += ('交接节选 : ' + $hExcerpt) }
  }
  if ($Req.handoffLastTurn) {
    $lines += '交接要求 : 本轮是本会话最后一轮（下一单总线会自动换新会话）：请务必在答复最开头写「交接三样：做到哪 / 下一步 / 踩过哪些坑」，总线会原样带给新会话'
  } elseif (-not $Req.autoHandoff) {
    $lines += '交接提示 : 若本轮结束你估计上下文已到 40%–50%，请把答复开头写成「交接三样：做到哪 / 下一步 / 踩过哪些坑」，并在答复末尾单独一行写 handoff: due；总线下一单会自动换新会话并把这段带给新会话'
  }
  $timeoutMin = 0
  try { if ($Req.timeoutMinutes) { $timeoutMin = [int]$Req.timeoutMinutes } } catch { $timeoutMin = 0 }
  if ($timeoutMin -ge 1) {
    $handInSec = Get-HandInGraceSeconds ([int]$timeoutMin * 60)
    if ($handInSec -gt 0) {
      $handInMin = [math]::Round((($timeoutMin * 60) - $handInSec) / 60, 1)
      $lines += ('时限     : 本轮 ' + $timeoutMin + ' 分钟；到第 ' + $handInMin + ' 分钟总线会要求你立即收尾交卷（请边做边把成果落盘，未落盘的内容超时即丢失）')
    } else {
      $lines += ('时限     : 本轮 ' + $timeoutMin + ' 分钟（超时会被强制收尾，请边做边落盘）')
    }
  }
  $cpMin = 0
  try { if ($Req.checkpointMinutes) { $cpMin = [int]$Req.checkpointMinutes } } catch { $cpMin = 0 }
  if ($cpMin -ge 1) {
    $lines += ('阶段交卷 : 约第 ' + $cpMin + ' 分钟先交一版——把已确认成果先落盘并标清当前版本/未决项，用 progress -Status stage 报一次「阶段交付」（≠最终完成），然后继续做完；最终仍以最后答复为准。总线会自动记录写域内最近落盘产物')
  }
  if ($Req.readOnly)   { $lines += '写权限   : 【只读任务】禁止修改、创建或删除任何业务文件（已启用技术限制/事后审计核验）' }
  elseif ($Req.writeScope) { $lines += ('允许写域 : ' + [string]$Req.writeScope + '（严禁越界修改范围外文件，事后自动核验越界写操作）') }
  $declCheck = Get-BodyDeclaredDir ([string]$Req.body)
  if ($Req.autoDeclared -or [string]::IsNullOrWhiteSpace($declCheck)) {
    $autoPool = Resolve-PoolName $normCwd
    $lines += ("【自动补声明】池：$autoPool｜目标目录 $normCwd（原正文首行未声明，v2.0.2 自动补齐并已记入审计）")
  }
  if ($Req.leadWarning) {
    $lines += ('主导提示 : ' + [string]$Req.leadWarning)
  }
  if ($Req.blind) {
    $lines += '盲判模式 : 【只读】禁止写入；禁止读取下列禁读路径；输入文件哈希见下'
    $biList = if ($Req.blindInputs) { @($Req.blindInputs) } else { @() }
    foreach ($bi in $biList) {
      $lines += ('输入哈希 : ' + [string]$bi.path + '  sha256=' + [string]$bi.sha256 + '  size=' + [string]$bi.sizeBytes)
    }
    $denyList = if ($Req.denyPaths) { @($Req.denyPaths) } else { @() }
    if ($denyList.Count -gt 0) {
      $deny = ($denyList | ForEach-Object { [string]$_ }) -join ' ; '
      $lines += ('禁止读取 : ' + $deny)
    }
    $lines += '盲判回执 : 在 verification 里写“盲判且未读取禁读件”；如已看到禁读件，开头如实写明'
  }
  if ($action -eq 'amend') {
    $lines += '增量补丁 : 【本条只是差分】不要重读原任务书、不要整章重写；只按下面的新增/变更要求做局部修订，其余保持原样'
    if ($Req.parent) { $lines += ('补丁针对 : ' + [string]$Req.parent) }
    $lines += '回执要求 : 说明这次差分改了哪些文件 / 章节，别的不用重复'
  }
  $mergedIds = @()
  if ($Req.mergedFrom) { $mergedIds = @(@($Req.mergedFrom) | ForEach-Object { [string]$_ } | Where-Object { $_ }) }
  if ($mergedIds.Count -gt 0) {
    $lines += ('合并投递 : 本条已合并 ' + $mergedIds.Count + ' 条排队中的同链补丁（' + ($mergedIds -join '、') + '），正文按时间顺序拼接，请一并处理、只回一次')
  }
  $lines += @(
    ('可再派   : ' + $redispatch),
    ('转发命令 : ' + $cmdForward),
    ('异议命令 : ' + $cmdObject),
    ('进度自报 : ... agentmsg.ps1 progress -Id ' + [string]$Req.id + ' -Status working|waiting|blocked|stage|done [-Comment "一句话"]（开工/等待/阻塞/阶段交付/最终交付各报一次；stage=阶段交付≠最终完成）'),
    '回执要求 : 收口时总线会按写域最终落盘文件自动生成 receipt.json（大小/SHA256/记录数）；正文里的数字必须与落盘文件一致。如你另写 receipt.json，请在答复里单独写一行 receipt: <路径>，总线会与磁盘对照',
    '回复方式 : 直接把结果作为本次会话的最后一条答复返回（回信须标明【池】与产出路径；不要再单独发一条消息）',
    '══════════════════════════════════════════════════════════════════════════════════════════════'
  )
  return ($lines -join $nl)
}

# ---------- 进程与日志 ----------
function Get-PwshPath {
  $c = Get-Command pwsh -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($c -and (Test-Path -LiteralPath $c.Source)) { return $c.Source }
  return (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
}

function Start-HiddenWorker {
  param([string]$ScriptPath, [string[]]$Arguments = @())
  $pwsh = Get-PwshPath
  $argList = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $ScriptPath + '"'))
  foreach ($a in $Arguments) { $argList += ('"' + $a + '"') }
  $p = Start-Process -FilePath $pwsh -ArgumentList $argList -WindowStyle Hidden -PassThru
  return $p
}

function Write-DaemonLog {
  param([string]$Message)
  $p = Join-Bus ('logs\daemon-' + (Get-Date -Format 'yyyyMMdd') + '.log')
  $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '  ' + $Message + "`n"
  try {
    for ($i = 0; $i -lt 4; $i++) {
      try { [System.IO.File]::AppendAllText($p, $line, $script:Utf8NoBom); return } catch { Start-Sleep -Milliseconds 80 }
    }
  } catch { }
}
