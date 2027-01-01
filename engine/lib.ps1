# lib.ps1 — AGENT-BUS v2 公共库
# 兼容 Windows PowerShell 5.1 与 PowerShell 7。
# 被 agentmsg.ps1 / bus-daemon.ps1 / deliver-one.ps1 / install-daemon.ps1 / uninstall-daemon.ps1 dot-source 使用。

$ErrorActionPreference = 'Stop'

$script:BusVersion    = '2.10.4'
$script:KnownAgents   = @('dsh', 'claude', 'codex', 'opencode')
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

# v2.10.3（P2-2）：配置类型严格判断——加载器（Initialize-BusConfig）与校验器（Test-BusConfig）共用。
function Test-BusJsonObject {
  param($Value)
  if ($null -eq $Value) { return $false }
  if ($Value -is [string] -or $Value -is [System.Array] -or $Value -is [ValueType]) { return $false }
  return ($Value -is [System.Management.Automation.PSCustomObject])
}

# v2.10.3（P2-1 / P2-2）：pools.work.roots 必须是 JSON 字符串数组；拒绝对象/数字/布尔/嵌套数组/空数组/空项。
# 加载器与校验器共用本函数，保证“新进程能加载”和“doctor/热重载接受”永远是同一口径。
function Test-BusWorkRootsDeclaration {
  param($Value)
  $errors = New-Object System.Collections.Generic.List[string]
  $roots = @()
  if ($null -eq $Value -or ($Value -isnot [System.Array])) {
    $errors.Add('pools.work.roots 必须是路径字符串数组（例如 ["D:\\"]）')
    return [pscustomobject]@{ Ok = $false; Roots = @(); Errors = @($errors.ToArray()) }
  }
  $items = @($Value)
  if ($items.Count -eq 0) {
    $errors.Add('pools.work.roots 不能为空数组；至少写一个项目根目录（例如 ["D:\\"]）')
    return [pscustomobject]@{ Ok = $false; Roots = @(); Errors = @($errors.ToArray()) }
  }
  $idx = 0
  foreach ($item in $items) {
    $idx++
    if ($item -isnot [string]) {
      $typeName = if ($null -eq $item) { 'null' } else { $item.GetType().Name }
      $errors.Add(("pools.work.roots 第 {0} 项必须是路径字符串（当前类型：{1}）" -f $idx, $typeName))
      continue
    }
    if ([string]::IsNullOrWhiteSpace([string]$item)) {
      $errors.Add(("pools.work.roots 第 {0} 项为空" -f $idx))
      continue
    }
    $n = Normalize-BusPath ([string]$item)
    if ((-not [string]::IsNullOrWhiteSpace($n)) -and ($roots -notcontains $n)) { $roots += $n }
  }
  if ($errors.Count -eq 0 -and $roots.Count -eq 0) {
    $errors.Add('pools.work.roots 至少包含一个有效路径')
  }
  return [pscustomobject]@{ Ok = ($errors.Count -eq 0); Roots = @($roots); Errors = @($errors.ToArray()) }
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
  if ($cfg -and (-not (Test-BusJsonObject $cfg))) {
    throw '配置错误：bus.config.json 顶层必须是 JSON 对象'
  }
  $known = @($script:KnownAgents)
  $userHome = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
  $defaultRoot = Join-Path $userHome 'agent-bus'

  # ---- 任务池：两个池，名字与目录都可配 ----
  # v2.10.3（P2-1 / P2-2）：pools / pools.work / pools.general / pools.general.dirs 写成非对象一律拒绝（不再静默回退默认）。
  # v2.10.4（P2-1）：显式 name 为 null/非字符串/空串、非字符串路径、非对象配置节与 Test-BusConfig 同口径直接拒。
  $workRoots = @()
  $rootsMode = $false
  $workCfgObj = $null
  $generalCfgObj = $null
  if ($cfg) {
    $poolsPropCfg = $cfg.PSObject.Properties['pools']
    if ($poolsPropCfg) {
      if (-not (Test-BusJsonObject $poolsPropCfg.Value)) { throw '配置错误：pools 必须是 JSON 对象' }
      $poolsObjCfg = $poolsPropCfg.Value
      $workPropCfg = $poolsObjCfg.PSObject.Properties['work']
      if ($workPropCfg) {
        if (-not (Test-BusJsonObject $workPropCfg.Value)) { throw '配置错误：pools.work 必须是 JSON 对象' }
        $workCfgObj = $workPropCfg.Value
      }
      $generalPropCfg = $poolsObjCfg.PSObject.Properties['general']
      if ($generalPropCfg) {
        if (-not (Test-BusJsonObject $generalPropCfg.Value)) { throw '配置错误：pools.general 必须是 JSON 对象' }
        $generalCfgObj = $generalPropCfg.Value
        $dirsPropCfg = $generalCfgObj.PSObject.Properties['dirs']
        if ($dirsPropCfg -and (-not (Test-BusJsonObject $dirsPropCfg.Value))) {
          throw '配置错误：pools.general.dirs 必须是 JSON 对象'
        }
      }
    }
  }
  # v2.10.4（P2-1）：timeouts / opencode / session / queue / monitor / guard / memory 显式存在且非 null 时必须是 JSON 对象
  if ($cfg) {
    foreach ($objKeyCfg in @('timeouts', 'opencode', 'session', 'queue', 'monitor', 'guard', 'memory')) {
      $objPropCfg = $cfg.PSObject.Properties[$objKeyCfg]
      if ($objPropCfg -and ($null -ne $objPropCfg.Value) -and (-not (Test-BusJsonObject $objPropCfg.Value))) {
        throw ("配置错误：{0} 必须是 JSON 对象" -f $objKeyCfg)
      }
    }
  }
  $script:WorkPoolName = '任务项目'
  if ($workCfgObj) {
    $workNamePropCfg = $workCfgObj.PSObject.Properties['name']
    if ($workNamePropCfg) {
      if (($workNamePropCfg.Value -isnot [string]) -or [string]::IsNullOrWhiteSpace([string]$workNamePropCfg.Value)) {
        throw '配置错误：pools.work.name 必须是非空字符串'
      }
      $script:WorkPoolName = [string]$workNamePropCfg.Value
    }
  }
  $script:GeneralPoolName = '通用任务'
  if ($generalCfgObj) {
    $generalNamePropCfg = $generalCfgObj.PSObject.Properties['name']
    if ($generalNamePropCfg) {
      if (($generalNamePropCfg.Value -isnot [string]) -or [string]::IsNullOrWhiteSpace([string]$generalNamePropCfg.Value)) {
        throw '配置错误：pools.general.name 必须是非空字符串'
      }
      $script:GeneralPoolName = [string]$generalNamePropCfg.Value
    }
  }
  if ([string]::IsNullOrWhiteSpace($script:WorkPoolName) -or [string]::IsNullOrWhiteSpace($script:GeneralPoolName)) {
    throw '配置错误：pools.work.name / pools.general.name 不能为空'
  }
  if ($script:WorkPoolName -eq $script:GeneralPoolName) {
    throw '配置错误：pools.work.name 与 pools.general.name 不能相同'
  }
  $script:PoolNames = @($script:WorkPoolName, $script:GeneralPoolName)

  # v2.10.0：原工作任务池改为「任务项目池」——支持多个项目根（pools.work.roots 数组），
  # 项目目录可以是任意根之下的子目录（目录本身就是项目）；仍兼容旧配置的单值 pools.work.dir（视为单根）。
  # v2.10.3（P2-1 / P2-2）：显式 roots 必须是严格 JSON 字符串数组，且与 Test-BusConfig 共用判断逻辑。
  $rootsExplicit = $false
  if ($workCfgObj) {
    $rootsPropCfg = $workCfgObj.PSObject.Properties['roots']
    if ($rootsPropCfg) {
      $rootsExplicit = $true
      $rootsCheckCfg = Test-BusWorkRootsDeclaration $rootsPropCfg.Value
      if (-not $rootsCheckCfg.Ok) {
        throw ('配置错误：' + (@($rootsCheckCfg.Errors) -join '；'))
      }
      $workRoots = @($rootsCheckCfg.Roots)
      # v2.10.1：显式 roots 即为“根白名单模式”（此时禁用项目根本身作 -Cwd；同时忽略旧 dir 键，包括空串）
      $rootsMode = $true
    }
  }
  if (-not $rootsExplicit) {
    $dirPropCfg = if ($workCfgObj) { $workCfgObj.PSObject.Properties['dir'] } else { $null }
    if ($dirPropCfg) {
      # v2.10.4（P2-1）：无有效 roots 时 dir 必须是字符串（拒绝对象/数字/布尔/数组强转怪路径）
      if ($dirPropCfg.Value -isnot [string]) {
        throw '配置错误：pools.work.dir 必须是字符串路径（写目录，或改用 pools.work.roots）'
      }
      $dirRawCfg = [string]$dirPropCfg.Value
      if ([string]::IsNullOrWhiteSpace($dirRawCfg)) { throw '配置错误：pools.work.dir 不能为空（写目录，或改用 pools.work.roots）' }
      $singleRoot = Normalize-BusPath $dirRawCfg
    } else {
      $singleRoot = Normalize-BusPath ([string](Get-BusCfgValue $cfg 'pools.work.dir' (Join-Path $defaultRoot 'shared')))
    }
    if (-not [string]::IsNullOrWhiteSpace($singleRoot)) { $workRoots = @($singleRoot) }
  }
  $script:WorkPoolRoots = @($workRoots)
  $script:WorkPoolRootsMode = $rootsMode
  $script:WorkPoolDir = if ($workRoots.Count -gt 0) { [string]$workRoots[0] } else { '' }

  $generalCfg = Get-BusCfgValue $cfg 'pools.general.dirs' $null
  $generalMap = [ordered]@{}
  foreach ($a in $known) {
    $v = ''
    if ($generalCfg) {
      $prop = $generalCfg.PSObject.Properties[$a]
      if ($prop) {
        # v2.10.4（P2-1）：dirs.<agent> 必须是字符串（拒绝对象/数字/布尔/数组）；空串仍按原逻辑回退默认目录
        if ($prop.Value -isnot [string]) {
          throw ("配置错误：pools.general.dirs.{0} 必须是字符串路径（或留空字符串回退默认目录）" -f $a)
        }
        $v = [string]$prop.Value
      }
    }
    if ([string]::IsNullOrWhiteSpace($v)) { $v = Join-Path $defaultRoot $a }
    $generalMap[$a] = Normalize-BusPath $v
  }
  $script:GeneralPoolDirs = $generalMap

  # ---- Agent 名单（决定 -From / -To 的合法取值） ----
  # v2.10.4（P2-1）：显式 agents 必须是字符串数组（拒绝字符串/对象/数字/数组项非字符串），与 Test-BusConfig 同口径
  $agentsPropCfg = if ($cfg) { $cfg.PSObject.Properties['agents'] } else { $null }
  if ($agentsPropCfg) {
    $agentsValCfg = $agentsPropCfg.Value
    if (($null -eq $agentsValCfg) -or ($agentsValCfg -isnot [System.Array])) {
      throw '配置错误：agents 必须是字符串数组（例如 ["dsh","claude","codex","opencode"]）'
    }
    $agentsRaw = @($agentsValCfg)
  } else {
    $agentsRaw = @($known)
  }
  $agents = @()
  foreach ($a in $agentsRaw) {
    if ($a -isnot [string]) {
      throw '配置错误：agents 数组项必须是字符串'
    }
    $n = ([string]$a).Trim().ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($n)) {
      throw '配置错误：agents 数组项不能为空'
    }
    if ($known -notcontains $n) {
      throw ("配置错误：未知 Agent '{0}'，只允许 {1}" -f $a, ($known -join ' / '))
    }
    if ($agents -notcontains $n) { $agents += $n }
  }
  if ($agents.Count -eq 0) { throw ('配置错误：agents 至少保留一个（{0}）' -f ($known -join ' / ')) }
  $script:Agents = $agents
  $script:AgentsHint = ($script:Agents -join ' / ')

  # ---- 人类控制台 / 档案目录（可选，留空或 null 表示只用总线本身） ----
  $hubPropCfg = if ($cfg) { $cfg.PSObject.Properties['hubDir'] } else { $null }
  if ($hubPropCfg -and ($null -ne $hubPropCfg.Value) -and ($hubPropCfg.Value -isnot [string])) {
    throw '配置错误：hubDir 必须是字符串路径（或留空字符串 "" / null）'
  }
  $hub = if ($hubPropCfg -and ($null -ne $hubPropCfg.Value)) { [string]$hubPropCfg.Value } else { '' }
  $script:HubRoot = if ([string]::IsNullOrWhiteSpace($hub)) { '' } else { Normalize-BusPath $hub }

  # ---- 单轮时限：默认按收件方，可被配置覆盖 ----
  $defaults = @{ dsh = 30; claude = 90; codex = 90; opencode = 90 }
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
  # v2.10.1：运行时重载时同步重算 session/queue/guard/memory/pricing 等派生配置（首调时该函数尚未定义，由下方显式调用）
  if (Get-Command Initialize-BusDerivedConfig -ErrorAction SilentlyContinue) { Initialize-BusDerivedConfig }
}

# v2.10.1：配置热重载（守护改配置立即生效）——快照所有配置派生变量，校验/加载失败时完整回滚保留旧配置
function Invoke-BusConfigReload {
  $snapNames = @(
    'BusConfig', 'WorkPoolName', 'GeneralPoolName', 'PoolNames', 'WorkPoolRoots', 'WorkPoolRootsMode', 'WorkPoolDir',
    'GeneralPoolDirs', 'Agents', 'AgentsHint', 'HubRoot', 'DefaultTimeoutMinutes',
    'SessionWarnTurn', 'SessionAutoNewTurn', 'QueuePauseOnFailure', 'QueuePauseOnWriteViolation', 'StallThresholdSeconds',
    'PingPongWindowMinutes', 'PingPongWarnCount', 'PingPongMaxCount', 'BaseDriftDefaultPolicy', 'MemoryMaxHardBytes', 'PricingTable'
  )
  $snap = @{}
  foreach ($n in $snapNames) {
    $snap[$n] = Get-Variable -Name $n -Scope Script -ValueOnly -ErrorAction SilentlyContinue
  }
  try {
    $chk = Test-BusConfig
    if ($chk -and $chk.exists -and (-not $chk.valid)) {
      throw ('配置校验失败：' + (@($chk.errors) -join '；'))
    }
    Initialize-BusConfig
  } catch {
    foreach ($n in $snapNames) {
      if ($snap.ContainsKey($n)) { Set-Variable -Name $n -Scope Script -Value $snap[$n] }
    }
    throw
  }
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
$script:QueuePauseOnFailure        = $true
$script:QueuePauseOnWriteViolation = $true
$script:StallThresholdSeconds      = 90
$script:PingPongWindowMinutes      = 5
$script:PingPongWarnCount          = 4
$script:PingPongMaxCount           = 6
$script:SteerMaxChars              = 8000
$script:MemoryMaxHardBytes         = 1024
$script:BaseDriftDefaultPolicy     = 'warn'
$script:PricingTable               = @{}

function ConvertTo-BusStrictBool {
  param($Value, [bool]$Default)
  if ($null -eq $Value) { return $Default }
  if ($Value -is [bool]) { return $Value }
  if ($Value -is [string]) {
    $s = $Value.Trim().ToLowerInvariant()
    if ($s -eq 'true') { return $true }
    if ($s -eq 'false') { return $false }
  }
  return $Default
}

# v2.10.1：配置派生项（session / queue / guard / memory / pricing 等）——每次重载先回默认值再套用 bus.config.json，
# 这样删掉某个配置键也能恢复默认；Initialize-BusConfig 末尾会自动调用它（守护热重载时同步生效）。
function Initialize-BusDerivedConfig {
  $script:SessionWarnTurn    = 2
  $script:SessionAutoNewTurn = 2
  $script:QueuePauseOnFailure        = $true
  $script:QueuePauseOnWriteViolation = $true
  $script:StallThresholdSeconds      = 90
  $script:PingPongWindowMinutes      = 5
  $script:PingPongWarnCount          = 4
  $script:PingPongMaxCount           = 6
  $script:SteerMaxChars              = 8000
  $script:MemoryMaxHardBytes         = 1024
  $script:BaseDriftDefaultPolicy     = 'warn'
  $script:PricingTable               = @{}
  try {
    $cfgWarn = Get-BusCfgValue $script:BusConfig 'session.warnTurns' $null
    if ($null -ne $cfgWarn -and [int]$cfgWarn -ge 1) { $script:SessionWarnTurn = [int]$cfgWarn }
    $cfgAuto = Get-BusCfgValue $script:BusConfig 'session.autoNewTurns' $null
    if ($null -ne $cfgAuto -and [int]$cfgAuto -ge 0) { $script:SessionAutoNewTurn = [int]$cfgAuto }
    $cfgQFail = Get-BusCfgValue $script:BusConfig 'queue.pauseOnFailure' $null
    if ($null -ne $cfgQFail) { $script:QueuePauseOnFailure = ConvertTo-BusStrictBool $cfgQFail $true }
    $cfgQViol = Get-BusCfgValue $script:BusConfig 'queue.pauseOnWriteViolation' $null
    if ($null -ne $cfgQViol) { $script:QueuePauseOnWriteViolation = ConvertTo-BusStrictBool $cfgQViol $true }
    $cfgStall = Get-BusCfgValue $script:BusConfig 'monitor.stallThresholdSeconds' $null
    if ($null -ne $cfgStall -and [int]$cfgStall -ge 10) { $script:StallThresholdSeconds = [int]$cfgStall }
    $cfgPPWin = Get-BusCfgValue $script:BusConfig 'guard.pingPongWindowMinutes' $null
    if ($null -ne $cfgPPWin -and [int]$cfgPPWin -ge 1) { $script:PingPongWindowMinutes = [int]$cfgPPWin }
    $cfgPPWarn = Get-BusCfgValue $script:BusConfig 'guard.pingPongWarnCount' $null
    if ($null -ne $cfgPPWarn -and [int]$cfgPPWarn -ge 1) { $script:PingPongWarnCount = [int]$cfgPPWarn }
    $cfgPPMax = Get-BusCfgValue $script:BusConfig 'guard.pingPongMaxCount' $null
    if ($null -ne $cfgPPMax -and [int]$cfgPPMax -ge 0) { $script:PingPongMaxCount = [int]$cfgPPMax }
    $cfgDriftPol = Get-BusCfgValue $script:BusConfig 'guard.defaultBaseDriftPolicy' $null
    if ($cfgDriftPol -is [string] -and (@('warn', 'block') -contains $cfgDriftPol.Trim().ToLowerInvariant())) {
      $script:BaseDriftDefaultPolicy = $cfgDriftPol.Trim().ToLowerInvariant()
    }
    $cfgMemMax = Get-BusCfgValue $script:BusConfig 'memory.maxHardBytes' $null
    if ($null -ne $cfgMemMax -and [int]$cfgMemMax -ge 128 -and [int]$cfgMemMax -le 16384) {
      $script:MemoryMaxHardBytes = [int]$cfgMemMax
    }
    $cfgPricing = Get-BusCfgValue $script:BusConfig 'pricing' $null
    if ($cfgPricing -and ($cfgPricing -isnot [string]) -and ($cfgPricing -isnot [System.Array])) {
      $pMap = @{}
      foreach ($pp in $cfgPricing.PSObject.Properties) {
        if ($pp.Value) { $pMap[$pp.Name.ToLowerInvariant()] = $pp.Value }
      }
      $script:PricingTable = $pMap
    }
  } catch { }
}
Initialize-BusDerivedConfig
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
      'opencode\inbox', 'opencode\processing', 'opencode\outbox', 'opencode\done', 'opencode\logs', 'opencode\tmp',
      'state', 'state\msgs', 'state\roots', 'state\rate', 'state\tmp', 'state\workers', 'state\progress', 'state\receipts', 'state\steer',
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
    [pscustomobject]@{ Path = (Join-Bus 'state\sessions.json'); Label = 'sessions.json' },
    [pscustomobject]@{ Path = (Join-Bus 'state\queue-pauses.json'); Label = 'queue-pauses.json' }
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

# ---------- v2.8.0：同会话队列暂停（失败/违规熔断）与队列检索 ----------
function Read-SessionQueuePauses {
  param([switch]$AllowCorrupt)
  $path = Join-Bus 'state\queue-pauses.json'
  $read = Read-JsonFileStatus $path
  $j = $null
  $integrityError = $null
  if ($read.valid) {
    $j = $read.value
  } elseif ($read.exists) {
    $integrityError = ('queue-pauses.json 损坏或无法解析：' + $read.error)
    if (-not $AllowCorrupt) {
      throw ($integrityError + '。已拒绝写入，请修复或恢复备份，禁止自动重置。')
    }
  }
  $pauses = [ordered]@{}
  if ($j -and $j.pauses) {
    foreach ($p in $j.pauses.PSObject.Properties) {
      if ($p.Value) { $pauses[$p.Name] = $p.Value }
    }
  }
  return @{
    version        = $(if ($j -and $j.version) { [int]$j.version } else { 1 })
    updatedAt      = $(if ($j) { Format-BusTimestamp $j.updatedAt } else { $null })
    pauses         = $pauses
    sourceExists   = [bool]$read.exists
    integrityError = $integrityError
  }
}

function Get-SessionQueuePause {
  param([string]$SessionKey)
  if ([string]::IsNullOrWhiteSpace($SessionKey)) { return $null }
  $k = $SessionKey.Trim().ToLowerInvariant()
  $reg = Read-SessionQueuePauses -AllowCorrupt
  if ($reg.pauses.Contains($k)) { return $reg.pauses[$k] }
  return $null
}

function Test-SessionQueuePaused {
  param([string]$SessionKey)
  return ($null -ne (Get-SessionQueuePause -SessionKey $SessionKey))
}

function Set-SessionQueuePaused {
  param(
    [Parameter(Mandatory = $true)][string]$SessionKey,
    [string]$TriggerMsgId = '',
    [string]$Reason = '',
    [string]$TriggerStatus = 'error',
    [string]$TriggerPhase = '',
    [bool]$WriteViolation = $false,
    [string[]]$QueuedIds = @(),
    [switch]$Manual
  )
  $k = $SessionKey.Trim().ToLowerInvariant()
  if ([string]::IsNullOrWhiteSpace($k)) { return $null }
  return (Invoke-WithBusLock -LockName 'state_queue_pauses' -LockScript {
    $reg = Read-SessionQueuePauses
    $now = (Get-Date).ToString('o')
    $entry = [ordered]@{
      sessionKey     = $k
      pausedAt       = $now
      manual         = [bool]$Manual
      triggerMsgId   = $(if ($TriggerMsgId) { $TriggerMsgId } else { $null })
      triggerStatus  = $TriggerStatus
      triggerPhase   = $(if ($TriggerPhase) { $TriggerPhase } else { $null })
      writeViolation = [bool]$WriteViolation
      queuedIdsAtPause = @($QueuedIds | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
      reason         = $(if ($Reason) { $Reason } else { '同会话队列已暂停' })
    }
    $reg.pauses[$k] = $entry
    Write-JsonAtomic (Join-Bus 'state\queue-pauses.json') ([ordered]@{
      version   = 1
      updatedAt = $now
      pauses    = $reg.pauses
    })
    return $entry
  })
}

function Clear-SessionQueuePaused {
  param([Parameter(Mandatory = $true)][string]$SessionKey)
  $k = $SessionKey.Trim().ToLowerInvariant()
  if ([string]::IsNullOrWhiteSpace($k)) { return $false }
  return (Invoke-WithBusLock -LockName 'state_queue_pauses' -LockScript {
    $reg = Read-SessionQueuePauses
    $removed = $false
    if ($reg.pauses.Contains($k)) {
      $reg.pauses.Remove($k)
      $removed = $true
      Write-JsonAtomic (Join-Bus 'state\queue-pauses.json') ([ordered]@{
        version   = 1
        updatedAt = (Get-Date).ToString('o')
        pauses    = $reg.pauses
      })
    }
    return $removed
  })
}

function Get-QueuedSessionInboxItems {
  param([string]$SessionKey = '', [string]$ForAgent = '')
  $inbox = Join-Bus 'queue\inbox'
  if (-not (Test-Path -LiteralPath $inbox -PathType Container)) { return @() }
  $wantKey = if (-not [string]::IsNullOrWhiteSpace($SessionKey)) { $SessionKey.Trim().ToLowerInvariant() } else { '' }
  $wantAgent = if (-not [string]::IsNullOrWhiteSpace($ForAgent)) { $ForAgent.Trim().ToLowerInvariant() } else { '' }
  $items = @()
  foreach ($f in @(Get-ChildItem -LiteralPath $inbox -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime, Name)) {
    if ($f.Name.StartsWith('.')) { continue }
    $r = Read-JsonFile $f.FullName
    if (-not $r -or -not $r.id) { continue }
    $cwd2 = Normalize-BusPath ([string]$r.cwd)
    $scope2 = Get-SessionTaskScope ([string]$r.taskTag) ([string]$r.root)
    $k = Get-SessionKey ([string]$r.from) ([string]$r.to) $cwd2 $scope2
    if ($wantKey -and ($k -ne $wantKey)) { continue }
    if ($wantAgent -and ([string]$r.to -ne $wantAgent) -and ([string]$r.from -ne $wantAgent)) { continue }
    $items += [pscustomobject]@{
      id         = [string]$r.id
      file       = $f.Name
      path       = $f.FullName
      from       = [string]$r.from
      to         = [string]$r.to
      action     = $(if ($r.action) { [string]$r.action } else { 'task' })
      root       = [string]$r.root
      parent     = [string]$r.parent
      cwd        = $cwd2
      taskTag    = [string]$r.taskTag
      taskScope  = $scope2
      sessionKey = $k
      created    = $(if ($r.created) { Format-BusTimestamp $r.created } else { $f.LastWriteTime.ToString('o') })
      req        = $r
    }
  }
  return @($items)
}

# ---------- v2.8.0：运行中主动引导（steer） ----------
function Get-SteerEntries {
  param([string]$Id)
  if (-not (Test-SafeBusId $Id)) { return @() }
  $dir = Join-BusIdPath 'state\steer' $Id ''
  if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return @() }
  $out = @()
  foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
    if ($f.Name.StartsWith('.')) { continue }
    $j = Read-JsonFile $f.FullName
    if ($j) { $out += $j }
  }
  return @($out)
}

function Add-SteerEntry {
  param(
    [Parameter(Mandatory = $true)][string]$Id,
    [Parameter(Mandatory = $true)][string]$From,
    [Parameter(Mandatory = $true)][string]$To,
    [Parameter(Mandatory = $true)][string]$Body
  )
  Assert-SafeBusId $Id '消息标识' | Out-Null
  return (Invoke-WithBusLock -LockName ('steer_' + $Id) -LockScript {
    $dir = Join-BusIdPath 'state\steer' $Id ''
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
      New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $existing = @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue)
    $seq = $existing.Count + 1
    $rand = -join (1..4 | ForEach-Object { '0123456789abcdef'[(Get-Random -Maximum 16)] })
    $steerId = ('steer-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + $rand)
    $fileName = ('{0:D3}-{1}.json' -f $seq, $steerId)
    $fullPath = Join-Path $dir $fileName
    $now = (Get-Date).ToString('o')
    $entry = [ordered]@{
      steerId          = $steerId
      seq              = $seq
      msgId            = $Id
      from             = $From
      to               = $To
      body             = $Body
      createdAt        = $now
      status           = 'pending'
      appliedAt        = $null
      appliedAtSeconds = $null
      error            = $null
    }
    Write-JsonAtomic $fullPath $entry
    $entry['path'] = $fullPath
    return $entry
  })
}

function Expire-PendingSteers {
  param([string]$Id, [string]$Reason = '本轮已在引导注入前结束')
  if (-not (Test-SafeBusId $Id)) { return 0 }
  $dir = Join-BusIdPath 'state\steer' $Id ''
  if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return 0 }
  return (Invoke-WithBusLock -LockName ('steer_' + $Id) -LockScript {
    $cnt = 0
    $now = (Get-Date).ToString('o')
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name)) {
      if ($f.Name.StartsWith('.')) { continue }
      $j = Read-JsonFile $f.FullName
      if (-not $j) { continue }
      if ([string]$j.status -eq 'pending') {
        $j | Add-Member -Force -NotePropertyName status -NotePropertyValue 'expired'
        $j | Add-Member -Force -NotePropertyName appliedAt -NotePropertyValue $now
        $j | Add-Member -Force -NotePropertyName error -NotePropertyValue $Reason
        Write-JsonAtomic $f.FullName $j
        $cnt++
      }
    }
    return $cnt
  })
}

# ---------- v2.8.0：停滞四态细分 ----------
function Get-StallDiagnostics {
  param(
    $LastActivityAt,
    [string]$ActivityKind = '',
    [datetime]$Now = (Get-Date),
    [int]$ThresholdSeconds = 0
  )
  $thresh = if ($ThresholdSeconds -gt 0) { $ThresholdSeconds } else { $script:StallThresholdSeconds }
  $silentSec = 0
  if ($LastActivityAt) {
    try {
      $dt = ConvertTo-BusDateTime $LastActivityAt
      $silentSec = [int][math]::Max(0, [math]::Round(($Now - $dt).TotalSeconds))
    } catch { $silentSec = 0 }
  }
  $kind = if ([string]::IsNullOrWhiteSpace($ActivityKind)) { 'silent_alive' } else { $ActivityKind.Trim().ToLowerInvariant() }
  $stalled = ($silentSec -ge $thresh)
  $reason = 'normal'
  $label = ''
  if ($stalled) {
    $durStr = if ($silentSec -lt 120) { ("$silentSec 秒") } else { ("$([int][math]::Floor($silentSec / 60)) 分 $($silentSec % 60) 秒") }
    switch ($kind) {
      'tool_running' {
        $reason = 'tool_running'
        $label  = "已静默 $durStr · 工具/命令仍在运行"
      }
      'awaiting_model' {
        $reason = 'awaiting_model'
        $label  = "已静默 $durStr · 正在等待模型返回（留意网关延迟或 429）"
      }
      'writing_reply' {
        $reason = 'awaiting_model'
        $label  = "已静默 $durStr · 答复输出停顿（等待模型续吐）"
      }
      default {
        $reason = 'silent_alive'
        $label  = "已静默 $durStr · 进程仍存活但无细粒度事件"
      }
    }
  } else {
    $label = switch ($kind) {
      'tool_running'   { '工具/命令运行中' }
      'awaiting_model' { '等待模型返回' }
      'writing_reply'  { '撰写答复中' }
      default          { '正常推进' }
    }
  }
  return [ordered]@{
    stallReason      = $reason
    activityKind     = $kind
    silentSeconds    = $silentSec
    thresholdSeconds = $thresh
    stalled          = $stalled
    label            = $label
  }
}

# ---------- v2.8.0：定向乒乓熔断 ----------
function Get-PingPongStatus {
  param(
    $RootState,
    [string]$From,
    [string]$To,
    [datetime]$Now = (Get-Date)
  )
  $win = [int]$script:PingPongWindowMinutes
  $warnN = [int]$script:PingPongWarnCount
  $maxN = [int]$script:PingPongMaxCount
  $pairCount = 0
  $sameDirCount = 0
  if ($RootState -and $RootState.recentSends -and ($win -gt 0)) {
    $cut = $Now.AddMinutes(-1 * $win)
    foreach ($e in @($RootState.recentSends)) {
      if (-not $e -or -not $e.ts) { continue }
      $et = $null
      try { $et = ConvertTo-BusDateTime $e.ts } catch { continue }
      if ($et -lt $cut) { continue }
      $ef = [string]$e.from
      $etgt = [string]$e.to
      if (($ef -eq $From -and $etgt -eq $To) -or ($ef -eq $To -and $etgt -eq $From)) {
        $pairCount++
        if ($ef -eq $From -and $etgt -eq $To) { $sameDirCount++ }
      }
    }
  }
  $tripped = (($maxN -ge 1) -and ($pairCount -ge $maxN))
  $warn = ((-not $tripped) -and ($warnN -ge 1) -and ($pairCount -ge $warnN))
  $msg = $null
  if ($tripped) {
    $msg = ("乒乓熔断拦截：{0} 与 {1} 在同一任务链最近 {2} 分钟内已连续交互 {3} 条（上限 {4} 条，同向 {5} 条）。请停下来人工确认，或把多条补丁合并为一条 amend 后再派。" -f $From, $To, $win, $pairCount, $maxN, $sameDirCount)
  } elseif ($warn) {
    $msg = ("乒乓预警：{0} 与 {1} 在同一任务链最近 {2} 分钟内已交互 {3} 条（满 {4} 条将触发熔断），建议合并后续补丁或等当前轮完成。" -f $From, $To, $win, $pairCount, $maxN)
  }
  return [ordered]@{
    count         = $pairCount
    sameDirCount  = $sameDirCount
    windowMinutes = $win
    warnCount     = $warnN
    maxCount      = $maxN
    warn          = $warn
    tripped       = $tripped
    message       = $msg
  }
}

# ---------- v2.8.0：统一去敏函数（供 doctor -Bundle 与日志导出复用） ----------
function Protect-BusSecrets {
  param([string]$Text)
  if ([string]::IsNullOrEmpty($Text)) { return $Text }
  $t = $Text
  $t = [regex]::Replace($t, 'sk-[A-Za-z0-9_\-]{12,}', 'sk-***')
  $t = [regex]::Replace($t, 'gh[pousr]_[A-Za-z0-9]{20,}', 'gh*_***')
  $t = [regex]::Replace($t, 'xox[baprs]-[A-Za-z0-9\-]{10,}', 'xox*-***')
  $t = [regex]::Replace($t, 'AKIA[0-9A-Z]{16}', 'AKIA***')
  $t = [regex]::Replace($t, '(?i)bearer\s+[A-Za-z0-9\._\-]{12,}', 'Bearer ***')
  $t = [regex]::Replace($t, '(?i)("?(?:api[_-]?key|auth[_-]?token|access[_-]?token|secret|password|token)"?\s*[:=]\s*"?)([^"\s,;}{]{8,})', '$1***')
  return $t
}

# ---------- v2.9.0：bus.config.json 合法性预检（防拼错键名或非法类型静默回退默认值） ----------
function Test-BusJsonInt {
  param($Value, [ref]$Parsed)
  if ($null -eq $Value -or ($Value -is [bool]) -or ($Value -is [string])) { return $false }
  if ($Value -is [int] -or $Value -is [long] -or $Value -is [int16] -or $Value -is [byte]) {
    $Parsed.Value = [int]$Value
    return $true
  }
  if ($Value -is [double] -or $Value -is [decimal]) {
    $d = [double]$Value
    if ([math]::Floor($d) -eq $d -and $d -ge [int]::MinValue -and $d -le [int]::MaxValue) {
      $Parsed.Value = [int]$d
      return $true
    }
  }
  return $false
}

function Test-BusJsonNumber {
  param($Value, [ref]$Parsed)
  if ($null -eq $Value -or ($Value -is [bool]) -or ($Value -is [string])) { return $false }
  try {
    $d = [double]$Value
    if (-not [double]::IsNaN($d) -and -not [double]::IsInfinity($d)) {
      $Parsed.Value = $d
      return $true
    }
  } catch { }
  return $false
}

function Test-BusConfig {
  param([string]$Path = $script:BusConfigFile)
  $errors = New-Object System.Collections.Generic.List[string]
  $warnings = New-Object System.Collections.Generic.List[string]
  $unknownKeys = New-Object System.Collections.Generic.List[string]

  $result = [ordered]@{
    path             = $Path
    exists           = $false
    usingDefaults    = $false
    valid            = $true
    errors           = @()
    warnings         = @()
    unknownKeys      = @()
    effectiveSummary = [ordered]@{
      agents                 = @($script:Agents)
      workPoolName           = $script:WorkPoolName
      generalPoolName        = $script:GeneralPoolName
      workPoolDir            = $script:WorkPoolDir
      workPoolRoots          = @($script:WorkPoolRoots)
      hubDir                 = $script:HubRoot
      sessionWarnTurns       = $script:SessionWarnTurn
      sessionAutoNewTurns    = $script:SessionAutoNewTurn
      stallThresholdSeconds  = $script:StallThresholdSeconds
      defaultBaseDriftPolicy = $script:BaseDriftDefaultPolicy
      memoryMaxHardBytes     = $script:MemoryMaxHardBytes
      pricingModelsCount     = $script:PricingTable.Count
    }
  }

  if ([string]::IsNullOrWhiteSpace($Path) -or (-not (Test-Path -LiteralPath $Path -PathType Leaf))) {
    $result.usingDefaults = $true
    return $result
  }
  $result.exists = $true
  $st = Read-JsonFileStatus $Path
  if (-not $st.valid) {
    $errors.Add(('bus.config.json 损坏或无法解析：' + [string]$st.error))
    $result.valid = $false
    $result.errors = @($errors.ToArray())
    return $result
  }
  $cfg = $st.value
  if (($null -eq $cfg) -or ($cfg -is [string]) -or ($cfg -is [System.Array]) -or ($cfg -is [ValueType])) {
    $errors.Add('bus.config.json 顶层必须是 JSON 对象')
    $result.valid = $false
    $result.errors = @($errors.ToArray())
    return $result
  }

  $checkAllowed = {
    param($Obj, [string]$Prefix, [string[]]$Allowed)
    if ($null -eq $Obj -or ($Obj -is [string]) -or ($Obj -is [System.Array]) -or ($Obj -is [ValueType])) { return }
    foreach ($p in $Obj.PSObject.Properties) {
      if ($Allowed -notcontains $p.Name) {
        $fullKey = if ($Prefix) { "$Prefix.$($p.Name)" } else { $p.Name }
        $unknownKeys.Add($fullKey)
        $warnings.Add(("bus.config.json 存在未识别配置键 '{0}'（允许：{1}），该项会被忽略，请确认是否拼写错误" -f $fullKey, ($Allowed -join ' / ')))
      }
    }
  }

  $knownAgents = @($script:KnownAgents)
  & $checkAllowed $cfg '' @('version', 'agents', 'pools', 'hubDir', 'timeouts', 'session', 'queue', 'monitor', 'guard', 'memory', 'pricing', 'opencode')

  # version
  $verProp = $cfg.PSObject.Properties['version']
  if ($verProp) {
    $vInt = 0
    if (-not (Test-BusJsonInt $verProp.Value ([ref]$vInt)) -or $vInt -ne 1) {
      $warnings.Add(("bus.config.json 的 version 应为整数 1（当前：'{0}'）" -f [string]$verProp.Value))
    }
  }

  # agents
  $enabledAgents = @($knownAgents)
  $agProp = $cfg.PSObject.Properties['agents']
  if ($agProp) {
    if (($null -eq $agProp.Value) -or ($agProp.Value -isnot [System.Array])) {
      $errors.Add('bus.config.json 的 agents 必须是非空数组（例如 ["dsh","claude","codex","opencode"]）')
    } else {
      $agList = @()
      $agIdx = 0
      foreach ($a in @($agProp.Value)) {
        $agIdx++
        if ($a -isnot [string]) {
          $aType = if ($null -eq $a) { 'null' } else { $a.GetType().Name }
          $errors.Add(("bus.config.json 的 agents 第 {0} 项必须是字符串（当前类型：{1}）" -f $agIdx, $aType))
          continue
        }
        $n = ([string]$a).Trim().ToLowerInvariant()
        if ([string]::IsNullOrWhiteSpace($n)) {
          $errors.Add(("bus.config.json 的 agents 第 {0} 项不能为空" -f $agIdx))
          continue
        }
        if ($knownAgents -notcontains $n) {
          $errors.Add(("bus.config.json 的 agents 包含未知 Agent '{0}'（只允许 {1}）" -f [string]$a, ($knownAgents -join ' / ')))
        } elseif ($agList -notcontains $n) {
          $agList += $n
        }
      }
      if ($agList.Count -eq 0) { $errors.Add('bus.config.json 的 agents 不能为空数组') }
      else { $enabledAgents = $agList }
    }
  }

  # pools（v2.10.3 P2-2：非对象显式报 error，不再静默回退默认；与 Initialize-BusConfig 同口径）
  $poolsProp = $cfg.PSObject.Properties['pools']
  if ($poolsProp) {
    if (-not (Test-BusJsonObject $poolsProp.Value)) {
      $errors.Add('bus.config.json 的 pools 必须是 JSON 对象')
    } else {
      $pools = $poolsProp.Value
      & $checkAllowed $pools 'pools' @('work', 'general')
      $wName = '任务项目'; $gName = '通用任务'; $wRootNorms = @()
      $workProp = $pools.PSObject.Properties['work']
      if ($workProp) {
        if (-not (Test-BusJsonObject $workProp.Value)) {
          $errors.Add('bus.config.json 的 pools.work 必须是 JSON 对象')
        } else {
          $workObj = $workProp.Value
          & $checkAllowed $workObj 'pools.work' @('name', 'dir', 'roots')
          $workNameProp = $workObj.PSObject.Properties['name']
          if ($workNameProp) {
            # v2.10.4（P2-1）：显式 name 为 null/非字符串/空串都报错，与 Initialize-BusConfig 同口径
            if (($workNameProp.Value -isnot [string]) -or [string]::IsNullOrWhiteSpace([string]$workNameProp.Value)) {
              $errors.Add('bus.config.json 的 pools.work.name 必须是非空字符串')
            } else {
              $wName = [string]$workNameProp.Value
            }
          }
          $rootsDeclared = $false
          $rootsProp = $workObj.PSObject.Properties['roots']
          if ($rootsProp) {
            $rootsCheck = Test-BusWorkRootsDeclaration $rootsProp.Value
            if (-not $rootsCheck.Ok) {
              foreach ($re in @($rootsCheck.Errors)) { $errors.Add(('bus.config.json 的 ' + $re)) }
            } else {
              $rootsDeclared = $true
              $wRootNorms = @($rootsCheck.Roots)
              foreach ($rn in @($wRootNorms)) {
                if (-not (Test-Path -LiteralPath $rn -PathType Container)) {
                  $warnings.Add(("bus.config.json 的 pools.work.roots 目录不存在：{0}" -f $rn))
                }
              }
            }
          }
          if ($workObj.PSObject.Properties['dir']) {
            if ($rootsDeclared) {
              # v2.10.3（P2-1）：roots 有效时以 roots 为准，dir（包括空串）一律忽略，与 Initialize-BusConfig 同口径
              $warnings.Add('bus.config.json 同时配置了 pools.work.roots 与 pools.work.dir，以 roots 为准（dir 将被忽略）')
            } else {
              $wdProp = $workObj.PSObject.Properties['dir']
              # v2.10.4（P2-1）：无有效 roots 时 dir 必须是字符串（拒绝对象/数字/布尔/数组）
              if ($wdProp.Value -isnot [string]) {
                $errors.Add('bus.config.json 的 pools.work.dir 必须是字符串路径')
              } elseif ([string]::IsNullOrWhiteSpace([string]$wdProp.Value)) {
                $errors.Add('bus.config.json 的 pools.work.dir 不能为空')
              } else {
                $wd = [string]$wdProp.Value
                $wDirNorm = Normalize-BusPath $wd
                if ($wRootNorms -notcontains $wDirNorm) { $wRootNorms += $wDirNorm }
                if (-not (Test-Path -LiteralPath $wDirNorm -PathType Container)) {
                  $warnings.Add(("bus.config.json 的 pools.work.dir 目录不存在：{0}" -f $wDirNorm))
                }
              }
            }
          }
        }
      }
      $genProp = $pools.PSObject.Properties['general']
      if ($genProp) {
        if (-not (Test-BusJsonObject $genProp.Value)) {
          $errors.Add('bus.config.json 的 pools.general 必须是 JSON 对象')
        } else {
          $genObj = $genProp.Value
          & $checkAllowed $genObj 'pools.general' @('name', 'dirs')
          $genNameProp = $genObj.PSObject.Properties['name']
          if ($genNameProp) {
            # v2.10.4（P2-1）：显式 name 为 null/非字符串/空串都报错，与 Initialize-BusConfig 同口径
            if (($genNameProp.Value -isnot [string]) -or [string]::IsNullOrWhiteSpace([string]$genNameProp.Value)) {
              $errors.Add('bus.config.json 的 pools.general.name 必须是非空字符串')
            } else {
              $gName = [string]$genNameProp.Value
            }
          }
          # v2.10.4（P2-1）：按属性是否存在判断（与 workProp/genProp 同写法）；显式 "dirs": null 报配置 error
          $gDirsProp = $genObj.PSObject.Properties['dirs']
          if ($gDirsProp) {
            if (-not (Test-BusJsonObject $gDirsProp.Value)) {
              $errors.Add('bus.config.json 的 pools.general.dirs 必须是 JSON 对象')
            } else {
              $gDirs = $gDirsProp.Value
              & $checkAllowed $gDirs 'pools.general.dirs' $knownAgents
              foreach ($ka in $knownAgents) {
                $dp = $gDirs.PSObject.Properties[$ka]
                if (-not $dp) { continue }
                # v2.10.4（P2-1）：dirs.<agent> 必须是字符串（拒绝对象/数字/布尔/数组）；空串仍 warning 回退默认目录
                if ($dp.Value -isnot [string]) {
                  $errors.Add(("bus.config.json 的 pools.general.dirs.{0} 必须是字符串路径（或留空字符串回退默认目录）" -f $ka))
                  continue
                }
                $gd = [string]$dp.Value
                if ([string]::IsNullOrWhiteSpace($gd)) {
                  if ($enabledAgents -contains $ka) { $warnings.Add(("bus.config.json 的 pools.general.dirs.{0} 为空，将回退默认目录" -f $ka)) }
                  continue
                }
                $gdNorm = Normalize-BusPath $gd
                if ($wRootNorms -contains $gdNorm) {
                  $errors.Add(("bus.config.json 的 pools.general.dirs.{0} 与项目根（pools.work.roots / dir）指向同一目录（{1}），会破坏两池隔离" -f $ka, $gdNorm))
                }
                if (($enabledAgents -contains $ka) -and (-not (Test-Path -LiteralPath $gdNorm -PathType Container))) {
                  $warnings.Add(("bus.config.json 的 pools.general.dirs.{0} 目录不存在：{1}" -f $ka, $gdNorm))
                }
              }
            }
          }
        }
      }
      if ((-not [string]::IsNullOrWhiteSpace($wName)) -and ($wName -eq $gName)) {
        $errors.Add(("bus.config.json 的 pools.work.name 与 pools.general.name 不能相同（均为 '{0}'）" -f $wName))
      }
    }
  }

  # hubDir
  $hubProp = $cfg.PSObject.Properties['hubDir']
  if ($hubProp -and $null -ne $hubProp.Value) {
    if ($hubProp.Value -isnot [string]) {
      $errors.Add('bus.config.json 的 hubDir 必须是字符串路径（或留空字符串 ""）')
    } elseif (-not [string]::IsNullOrWhiteSpace([string]$hubProp.Value)) {
      $hubNorm = Normalize-BusPath ([string]$hubProp.Value)
      if (-not (Test-Path -LiteralPath $hubNorm -PathType Container)) {
        $warnings.Add(("bus.config.json 的 hubDir 目录不存在：{0}" -f $hubNorm))
      }
    }
  }

  # timeouts
  $toProp = $cfg.PSObject.Properties['timeouts']
  if ($toProp -and $null -ne $toProp.Value) {
    if (-not (Test-BusJsonObject $toProp.Value)) {
      $errors.Add('bus.config.json 的 timeouts 必须是 JSON 对象')
    } else {
      & $checkAllowed $toProp.Value 'timeouts' $knownAgents
      foreach ($ka in $knownAgents) {
        $tp = $toProp.Value.PSObject.Properties[$ka]
        if (-not $tp) { continue }
        $tv = 0
        if (-not (Test-BusJsonInt $tp.Value ([ref]$tv))) {
          $errors.Add(("bus.config.json 的 timeouts.{0} 必须是整数（当前：'{1}'）" -f $ka, [string]$tp.Value))
        } elseif ($tv -lt 1 -or $tv -gt $script:MaxTimeoutMinutes) {
          $warnings.Add(("bus.config.json 的 timeouts.{0}={1} 超出允许范围（1..{2} 分钟）" -f $ka, $tv, $script:MaxTimeoutMinutes))
        }
      }
    }
  }

  # opencode（v2.10.0：第 4 席位执行参数）
  $ocProp = $cfg.PSObject.Properties['opencode']
  if ($ocProp -and $null -ne $ocProp.Value) {
    if (-not (Test-BusJsonObject $ocProp.Value)) {
      $errors.Add('bus.config.json 的 opencode 必须是 JSON 对象')
    } else {
      & $checkAllowed $ocProp.Value 'opencode' @('model', 'cli')
      if ($ocProp.Value.PSObject.Properties['model']) {
        $om = [string]$ocProp.Value.model
        if ([string]::IsNullOrWhiteSpace($om)) { $warnings.Add('bus.config.json 的 opencode.model 为空，将回退默认模型 opencode-go/deepseek-v4.1-flash') }
      }
      if ($ocProp.Value.PSObject.Properties['cli']) {
        $ocli = [string]$ocProp.Value.cli
        # v2.10.1（P2）：cli 留空 = 允许自动查找，不再报 warning
        if ((-not [string]::IsNullOrWhiteSpace($ocli)) -and (-not (Test-Path -LiteralPath $ocli -PathType Leaf))) { $warnings.Add(("bus.config.json 的 opencode.cli 文件不存在：{0}" -f $ocli)) }
      }
    }
  }

  # session
  $sessProp = $cfg.PSObject.Properties['session']
  if ($sessProp -and $null -ne $sessProp.Value) {
    if (-not (Test-BusJsonObject $sessProp.Value)) {
      $errors.Add('bus.config.json 的 session 必须是 JSON 对象')
    } else {
      & $checkAllowed $sessProp.Value 'session' @('warnTurns', 'autoNewTurns')
      $wt = $script:SessionWarnTurn; $at = $script:SessionAutoNewTurn
      $wtProp = $sessProp.Value.PSObject.Properties['warnTurns']
      if ($wtProp) {
        $v = 0
        if (-not (Test-BusJsonInt $wtProp.Value ([ref]$v)) -or $v -lt 1) {
          $warnings.Add(("bus.config.json 的 session.warnTurns 必须是 >=1 的整数（当前：'{0}'），将回退默认值" -f [string]$wtProp.Value))
        } else { $wt = $v }
      }
      $atProp = $sessProp.Value.PSObject.Properties['autoNewTurns']
      if ($atProp) {
        $v = 0
        if (-not (Test-BusJsonInt $atProp.Value ([ref]$v)) -or $v -lt 0) {
          $warnings.Add(("bus.config.json 的 session.autoNewTurns 必须是 >=0 的整数（0=关闭，当前：'{0}'），将回退默认值" -f [string]$atProp.Value))
        } else { $at = $v }
      }
      if ($at -ge 1 -and $wt -gt $at) {
        $warnings.Add(("bus.config.json 的 session.warnTurns（{0}）大于 autoNewTurns（{1}），建议 warnTurns <= autoNewTurns" -f $wt, $at))
      }
    }
  }

  # queue
  $qProp = $cfg.PSObject.Properties['queue']
  if ($qProp -and $null -ne $qProp.Value) {
    if (-not (Test-BusJsonObject $qProp.Value)) {
      $errors.Add('bus.config.json 的 queue 必须是 JSON 对象')
    } else {
      & $checkAllowed $qProp.Value 'queue' @('pauseOnFailure', 'pauseOnWriteViolation')
      foreach ($bk in @('pauseOnFailure', 'pauseOnWriteViolation')) {
        $bp = $qProp.Value.PSObject.Properties[$bk]
        if ($bp -and ($bp.Value -isnot [bool])) {
          $warnings.Add(("bus.config.json 的 queue.{0} 必须是 JSON 布尔值 true/false（当前为 {1}：'{2}'），切勿写成带引号的字符串" -f $bk, $bp.Value.GetType().Name, [string]$bp.Value))
        }
      }
    }
  }

  # monitor
  $mProp = $cfg.PSObject.Properties['monitor']
  if ($mProp -and $null -ne $mProp.Value) {
    if (-not (Test-BusJsonObject $mProp.Value)) {
      $errors.Add('bus.config.json 的 monitor 必须是 JSON 对象')
    } else {
      & $checkAllowed $mProp.Value 'monitor' @('stallThresholdSeconds')
      $sp = $mProp.Value.PSObject.Properties['stallThresholdSeconds']
      if ($sp) {
        $sv = 0
        if (-not (Test-BusJsonInt $sp.Value ([ref]$sv)) -or $sv -lt 10) {
          $warnings.Add(("bus.config.json 的 monitor.stallThresholdSeconds 必须是 >=10 的整数（当前：'{0}'），否则会静默回退默认值 90" -f [string]$sp.Value))
        }
      }
    }
  }

  # guard
  $gProp = $cfg.PSObject.Properties['guard']
  if ($gProp -and $null -ne $gProp.Value) {
    if (-not (Test-BusJsonObject $gProp.Value)) {
      $errors.Add('bus.config.json 的 guard 必须是 JSON 对象')
    } else {
      & $checkAllowed $gProp.Value 'guard' @('pingPongWindowMinutes', 'pingPongWarnCount', 'pingPongMaxCount', 'defaultBaseDriftPolicy')
      $ppWarnVal = $script:PingPongWarnCount; $ppMaxVal = $script:PingPongMaxCount
      $pwp = $gProp.Value.PSObject.Properties['pingPongWindowMinutes']
      if ($pwp) {
        $v = 0
        if (-not (Test-BusJsonInt $pwp.Value ([ref]$v)) -or $v -lt 1) {
          $warnings.Add(("bus.config.json 的 guard.pingPongWindowMinutes 必须是 >=1 的整数（当前：'{0}'）" -f [string]$pwp.Value))
        }
      }
      $pwr = $gProp.Value.PSObject.Properties['pingPongWarnCount']
      if ($pwr) {
        $v = 0
        if (-not (Test-BusJsonInt $pwr.Value ([ref]$v)) -or $v -lt 1) {
          $warnings.Add(("bus.config.json 的 guard.pingPongWarnCount 必须是 >=1 的整数（当前：'{0}'）" -f [string]$pwr.Value))
        } else { $ppWarnVal = $v }
      }
      $pmx = $gProp.Value.PSObject.Properties['pingPongMaxCount']
      if ($pmx) {
        $v = 0
        if (-not (Test-BusJsonInt $pmx.Value ([ref]$v)) -or $v -lt 0) {
          $warnings.Add(("bus.config.json 的 guard.pingPongMaxCount 必须是 >=0 的整数（0=关闭，当前：'{0}'）" -f [string]$pmx.Value))
        } else { $ppMaxVal = $v }
      }
      if ($ppMaxVal -ge 1 -and $ppWarnVal -ge $ppMaxVal) {
        $warnings.Add(("bus.config.json 的 guard.pingPongWarnCount（{0}）不小于 pingPongMaxCount（{1}），预警不会先于熔断触发" -f $ppWarnVal, $ppMaxVal))
      }
      $dp = $gProp.Value.PSObject.Properties['defaultBaseDriftPolicy']
      if ($dp) {
        $ds = if ($dp.Value -is [string]) { $dp.Value.Trim().ToLowerInvariant() } else { '' }
        if (@('warn', 'block') -notcontains $ds) {
          $warnings.Add(("bus.config.json 的 guard.defaultBaseDriftPolicy 只允许 warn / block（当前：'{0}'）" -f [string]$dp.Value))
        }
      }
    }
  }

  # memory
  $memProp = $cfg.PSObject.Properties['memory']
  if ($memProp -and $null -ne $memProp.Value) {
    if (-not (Test-BusJsonObject $memProp.Value)) {
      $errors.Add('bus.config.json 的 memory 必须是 JSON 对象')
    } else {
      & $checkAllowed $memProp.Value 'memory' @('maxHardBytes')
      $mhp = $memProp.Value.PSObject.Properties['maxHardBytes']
      if ($mhp) {
        $mv = 0
        if (-not (Test-BusJsonInt $mhp.Value ([ref]$mv)) -or $mv -lt 128 -or $mv -gt 16384) {
          $warnings.Add(("bus.config.json 的 memory.maxHardBytes 必须是 128..16384 的整数（当前：'{0}'）" -f [string]$mhp.Value))
        } elseif ($mv -gt 4096) {
          $warnings.Add(("bus.config.json 的 memory.maxHardBytes={0} 偏大，硬口径记忆建议控制在 1024 字节以内以防膨胀上下文" -f $mv))
        }
      }
    }
  }

  # pricing（可选本地单价表，每百万 token 美元价）
  $prProp = $cfg.PSObject.Properties['pricing']
  if ($prProp -and $null -ne $prProp.Value) {
    if (($prProp.Value -is [string]) -or ($prProp.Value -is [System.Array]) -or ($prProp.Value -is [ValueType])) {
      $warnings.Add('bus.config.json 的 pricing 必须是对象（键为模型名，值为单价配置）')
    } else {
      foreach ($mp in $prProp.Value.PSObject.Properties) {
        $mv = $mp.Value
        if ($null -eq $mv -or ($mv -is [string]) -or ($mv -is [System.Array]) -or ($mv -is [ValueType])) {
          $warnings.Add(("bus.config.json 的 pricing.{0} 必须是对象" -f $mp.Name))
          continue
        }
        & $checkAllowed $mv ("pricing." + $mp.Name) @('inputPer1M', 'cacheReadPer1M', 'cacheWritePer1M', 'outputPer1M')
        foreach ($pk in @('inputPer1M', 'cacheReadPer1M', 'cacheWritePer1M', 'outputPer1M')) {
          $pp2 = $mv.PSObject.Properties[$pk]
          if (-not $pp2) { continue }
          $num = 0.0
          if (-not (Test-BusJsonNumber $pp2.Value ([ref]$num)) -or $num -lt 0) {
            $warnings.Add(("bus.config.json 的 pricing.{0}.{1} 必须是非负数字（当前：'{2}'）" -f $mp.Name, $pk, [string]$pp2.Value))
          }
        }
      }
    }
  }

  $result.errors = @($errors.ToArray())
  $result.warnings = @($warnings.ToArray())
  $result.unknownKeys = @($unknownKeys.ToArray())
  $result.valid = ($errors.Count -eq 0)
  return $result
}

# ---------- v2.9.0：共享文件防覆盖（乐观锁基线快照 + 开工前漂移核验） ----------
function Resolve-BaseFilesSnapshot {
  param(
    [string[]]$Paths = @(),
    [string]$BaseCwd = ''
  )
  $cwdFull = if ([string]::IsNullOrWhiteSpace($BaseCwd)) { '' } else { (Normalize-BusPath $BaseCwd).TrimEnd('\') }
  $items = New-Object System.Collections.Generic.List[object]
  $seen = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
  foreach ($raw in @($Paths)) {
    foreach ($part in (([string]$raw) -split '[;；]')) {
      $p = $part.Trim().Trim('"', "'")
      if ([string]::IsNullOrWhiteSpace($p)) { continue }
      $full = Resolve-BusRelativePath -PathText $p -BaseDir $cwdFull
      if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
        throw ("基线文件不存在（-BaseFiles）：{0}" -f $full)
      }
      if (-not $seen.Add($full)) { continue }
      $fi = Get-Item -LiteralPath $full
      $sha = (Get-FileHash -LiteralPath $full -Algorithm SHA256).Hash.ToUpperInvariant()
      $rel = $null
      if ($cwdFull -and $full.StartsWith($cwdFull + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        $rel = $full.Substring($cwdFull.Length).TrimStart('\')
      }
      $items.Add([ordered]@{
        path         = $full
        relativePath = $rel
        sha256       = $sha
        sizeBytes    = [long]$fi.Length
        modifiedAt   = $fi.LastWriteTime.ToString('o')
      })
    }
  }
  return @($items.ToArray())
}

function Test-BaseFilesDrift {
  param(
    [object[]]$BaseFiles = @(),
    [string]$Policy = ''
  )
  $effPol = if (-not [string]::IsNullOrWhiteSpace($Policy)) { $Policy.Trim().ToLowerInvariant() } else { $script:BaseDriftDefaultPolicy }
  if (@('warn', 'block') -notcontains $effPol) { $effPol = 'warn' }
  $list = @($BaseFiles | Where-Object { $null -ne $_ })
  $checkedItems = New-Object System.Collections.Generic.List[object]
  $drifted = New-Object System.Collections.Generic.List[object]
  foreach ($bf in $list) {
    $path = [string]$bf.path
    if ([string]::IsNullOrWhiteSpace($path)) { continue }
    $expSha = if ($bf.sha256) { ([string]$bf.sha256).ToUpperInvariant() } else { '' }
    $expSize = if ($null -ne $bf.sizeBytes) { [long]$bf.sizeBytes } else { $null }
    $expMod = if ($bf.modifiedAt) { Format-BusTimestamp $bf.modifiedAt } else { $null }
    $entry = [ordered]@{
      path               = $path
      relativePath       = $(if ($bf.PSObject.Properties['relativePath']) { $bf.relativePath } else { $null })
      status             = 'ok'
      reason             = $null
      expectedSha256     = $expSha
      actualSha256       = $null
      expectedSizeBytes  = $expSize
      actualSizeBytes    = $null
      expectedModifiedAt = $expMod
      actualModifiedAt   = $null
    }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
      $entry.status = 'missing'
      $entry.reason = '文件已删除或移动'
      $drifted.Add($entry)
      $checkedItems.Add($entry)
      continue
    }
    try {
      $fi = Get-Item -LiteralPath $path
      $actSha = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToUpperInvariant()
      $entry.actualSha256 = $actSha
      $entry.actualSizeBytes = [long]$fi.Length
      $entry.actualModifiedAt = $fi.LastWriteTime.ToString('o')
      if ($expSha -and ($actSha -ne $expSha)) {
        $entry.status = 'hash_changed'
        $entry.reason = ('文件内容已变更（SHA256 {0}→{1}）' -f $expSha.Substring(0, [math]::Min(8, $expSha.Length)), $actSha.Substring(0, [math]::Min(8, $actSha.Length)))
        $drifted.Add($entry)
      }
    } catch {
      $entry.status = 'read_error'
      $entry.reason = ('读取校验失败：' + $_.Exception.Message)
      $drifted.Add($entry)
    }
    $checkedItems.Add($entry)
  }
  $driftedArr = @($drifted.ToArray())
  $summary = $null
  if ($driftedArr.Count -gt 0) {
    $parts = @($driftedArr | ForEach-Object {
      $disp = if ($_.relativePath) { [string]$_.relativePath } else { [string]$_.path }
      ('{0}（{1}）' -f $disp, [string]$_.reason)
    })
    $summary = ($parts -join '；')
  }
  return [ordered]@{
    checked      = ($list.Count -gt 0)
    checkedAt    = (Get-Date).ToString('o')
    policy       = $effPol
    fileCount    = $checkedItems.Count
    drifted      = ($driftedArr.Count -gt 0)
    driftedCount = $driftedArr.Count
    driftedFiles = $driftedArr
    items        = @($checkedItems.ToArray())
    summary      = $summary
  }
}

# ---------- v2.9.0：按产物文件反查原产出会话（基于 state\receipts\*.json，兜底 outbox.touchedFiles） ----------
function Find-FileSourceReceipt {
  param(
    [Parameter(Mandatory = $true)][string]$FilePath,
    [string]$BaseCwd = '',
    [switch]$All,
    [bool]$IncludeOutboxFallback = $true
  )
  $raw = $FilePath.Trim().Trim('"', "'")
  if ([string]::IsNullOrWhiteSpace($raw)) {
    return [ordered]@{ found = $false; ambiguous = $false; query = $FilePath; resolvedPath = $null; latest = $null; matches = @(); candidates = @(); error = '文件路径为空' }
  }
  $hasSep = ($raw.IndexOf('\') -ge 0) -or ($raw.IndexOf('/') -ge 0) -or ($raw -match '^[A-Za-z]:')
  $resolvedQuery = $null
  if ($hasSep) {
    $resolvedQuery = Resolve-BusRelativePath -PathText $raw -BaseDir $BaseCwd
  } elseif (-not [string]::IsNullOrWhiteSpace($BaseCwd)) {
    $cand = Resolve-BusRelativePath -PathText $raw -BaseDir $BaseCwd
    if (Test-Path -LiteralPath $cand -PathType Leaf) { $resolvedQuery = $cand }
  }
  $leafWanted = [System.IO.Path]::GetFileName($raw)

  $matches = New-Object System.Collections.Generic.List[object]
  $seenMsg = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)

  $buildMatch = {
    param([string]$MsgId, [string]$Source, [string]$HitPath, [string]$Sha, $Size, $RecCount, [string]$Stamp, [string]$RecCwd, [string]$RecScope)
    $mRec = Get-MsgRecord $MsgId
    $oRec = Read-JsonFile (Join-BusIdPath 'queue\outbox' $MsgId '.json')
    $toAgent = if ($oRec -and $oRec.to) { [string]$oRec.to } elseif ($mRec -and $mRec.to) { [string]$mRec.to } else { '' }
    $fromAgent = if ($oRec -and $oRec.from) { [string]$oRec.from } elseif ($mRec -and $mRec.from) { [string]$mRec.from } else { '' }
    $effCwd = if (-not [string]::IsNullOrWhiteSpace($RecCwd)) { Normalize-BusPath $RecCwd } elseif ($oRec -and $oRec.cwd) { Normalize-BusPath ([string]$oRec.cwd) } elseif ($mRec -and $mRec.cwd) { Normalize-BusPath ([string]$mRec.cwd) } else { '' }
    $effTag = if ($oRec -and $oRec.taskTag) { [string]$oRec.taskTag } elseif ($mRec -and $mRec.taskTag) { [string]$mRec.taskTag } else { '' }
    $effScope = if (-not [string]::IsNullOrWhiteSpace($RecScope)) { $RecScope } elseif ($oRec -and $oRec.writeScope) { [string]$oRec.writeScope } elseif ($mRec -and $mRec.writeScope) { [string]$mRec.writeScope } else { '' }
    $effRoot = if ($oRec -and $oRec.root) { [string]$oRec.root } elseif ($mRec -and $mRec.root) { [string]$mRec.root } else { $MsgId }
    $effStatus = if ($oRec -and $oRec.status) { [string]$oRec.status } elseif ($mRec -and $mRec.status) { [string]$mRec.status } else { '' }
    $effSid = if ($oRec -and $oRec.sessionId) { [string]$oRec.sessionId } elseif ($mRec -and $mRec.sessionId) { [string]$mRec.sessionId } else { $null }
    $effSKey = if ($oRec -and $oRec.PSObject.Properties['sessionKey'] -and $oRec.sessionKey) { [string]$oRec.sessionKey } else { '' }
    $effMemFile = $null
    $effMemSourceId = $null
    if ($oRec -and $oRec.PSObject.Properties['memoryFile'] -and -not [string]::IsNullOrWhiteSpace([string]$oRec.memoryFile)) {
      $effMemFile = [string]$oRec.memoryFile
      $effMemSourceId = $MsgId
    } elseif ($mRec -and $mRec.PSObject.Properties['memoryFile'] -and -not [string]::IsNullOrWhiteSpace([string]$mRec.memoryFile)) {
      $effMemFile = [string]$mRec.memoryFile
      $effMemSourceId = $MsgId
    } else {
      $walkVisited = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
      $null = $walkVisited.Add($MsgId)
      $walkParent = if ($mRec -and $mRec.parent) { [string]$mRec.parent } elseif ($oRec -and $oRec.parent) { [string]$oRec.parent } else { '' }
      $walkHops = 0
      while (-not [string]::IsNullOrWhiteSpace($walkParent) -and ($walkHops -lt 8)) {
        $walkHops++
        if (-not (Test-SafeBusId $walkParent)) { break }
        if (-not $walkVisited.Add($walkParent)) { break }
        $pRec = Get-MsgRecord $walkParent
        $pOut = Read-JsonFile (Join-BusIdPath 'queue\outbox' $walkParent '.json')
        $pRoot = if ($pRec -and $pRec.root) { [string]$pRec.root } elseif ($pOut -and $pOut.root) { [string]$pOut.root } else { '' }
        if ($effRoot -and $pRoot -and ($pRoot -ne $effRoot)) { break }
        if ($pOut -and $pOut.PSObject.Properties['memoryFile'] -and -not [string]::IsNullOrWhiteSpace([string]$pOut.memoryFile)) {
          $effMemFile = [string]$pOut.memoryFile
          $effMemSourceId = $walkParent
          break
        }
        if ($pRec -and $pRec.PSObject.Properties['memoryFile'] -and -not [string]::IsNullOrWhiteSpace([string]$pRec.memoryFile)) {
          $effMemFile = [string]$pRec.memoryFile
          $effMemSourceId = $walkParent
          break
        }
        $walkParent = if ($pRec -and $pRec.parent) { [string]$pRec.parent } elseif ($pOut -and $pOut.parent) { [string]$pOut.parent } else { '' }
      }
    }
    $effStamp = $Stamp
    if ([string]::IsNullOrWhiteSpace($effStamp)) {
      if ($oRec -and $oRec.finishedAt) { $effStamp = Format-BusTimestamp $oRec.finishedAt }
      elseif ($mRec -and $mRec.created) { $effStamp = Format-BusTimestamp $mRec.created }
    }
    $sortDt = [datetime]::MinValue
    try { if ($effStamp) { $sortDt = ConvertTo-BusDateTime $effStamp } } catch { }
    return [pscustomobject]@{
      msgId                 = $MsgId
      source                = $Source
      filePath              = (Normalize-BusPath $HitPath)
      from                  = $fromAgent
      to                    = $toAgent
      action                = $(if ($oRec -and $oRec.action) { [string]$oRec.action } elseif ($mRec -and $mRec.action) { [string]$mRec.action } else { 'task' })
      status                = $effStatus
      root                  = $effRoot
      cwd                   = $effCwd
      taskTag               = $effTag
      writeScope            = $effScope
      sessionKey            = $effSKey
      sessionId             = $effSid
      memoryFile            = $effMemFile
      memoryFileSourceMsgId = $effMemSourceId
      generatedAt           = $effStamp
      sha256                = $(if ($Sha) { $Sha.ToUpperInvariant() } else { $null })
      sizeBytes             = $Size
      recordCount           = $RecCount
      _sortDt               = $sortDt
    }
  }

  $matchFilePath = {
    param([string]$CandPath)
    if ([string]::IsNullOrWhiteSpace($CandPath)) { return $false }
    $normCand = Normalize-BusPath $CandPath
    if ($resolvedQuery) { return ($normCand -ieq $resolvedQuery) }
    $candLeaf = [System.IO.Path]::GetFileName($normCand)
    return ($candLeaf -ieq $leafWanted)
  }

  # 1. 优先扫描自动回执 state\receipts\*.json
  $recDir = Join-Bus 'state\receipts'
  if (Test-Path -LiteralPath $recDir -PathType Container) {
    foreach ($rf in @(Get-ChildItem -LiteralPath $recDir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
      $r = Read-JsonFile $rf.FullName
      if (-not $r -or -not $r.msgId -or -not $r.files) { continue }
      $mid = [string]$r.msgId
      if (-not (Test-SafeBusId $mid)) { continue }
      foreach ($f in @($r.files)) {
        $fp = if ($f -is [string]) { [string]$f } else { [string]$f.path }
        if (-not (& $matchFilePath $fp)) { continue }
        if ($seenMsg.Add($mid)) {
          $sha = if ($f -isnot [string] -and $f.sha256) { [string]$f.sha256 } else { '' }
          $sz = if ($f -isnot [string] -and $null -ne $f.sizeBytes) { [long]$f.sizeBytes } else { $null }
          $rc = if ($f -isnot [string] -and $null -ne $f.recordCount) { $f.recordCount } else { $null }
          $matches.Add((& $buildMatch $mid 'auto_receipt' $fp $sha $sz $rc (Format-BusTimestamp $r.generatedAt) ([string]$r.cwd) ([string]$r.writeScope)))
        }
        break
      }
    }
  }

  # 2. 若自动回执无命中（或查全部历史），只读兜底扫描 queue\outbox\*.json 的 audit.touchedFiles
  if ($IncludeOutboxFallback -and ($All -or $matches.Count -eq 0)) {
    $obDir = Join-Bus 'queue\outbox'
    if (Test-Path -LiteralPath $obDir -PathType Container) {
      foreach ($of in @(Get-ChildItem -LiteralPath $obDir -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 300)) {
        $o = Read-JsonFile $of.FullName
        if (-not $o -or -not $o.id) { continue }
        $mid = [string]$o.id
        if (-not (Test-SafeBusId $mid)) { continue }
        if ($seenMsg.Contains($mid)) { continue }
        if (@('done', 'partial') -notcontains [string]$o.status) { continue }
        if ([bool]$o.readOnly -or [bool]$o.writeViolation) { continue }
        $tfList = @()
        if ($o.audit -and $o.audit.touchedFiles) { $tfList = @($o.audit.touchedFiles) }
        foreach ($tf in $tfList) {
          $fp = [string]$tf
          if (-not (& $matchFilePath $fp)) { continue }
          if ($seenMsg.Add($mid)) {
            $matches.Add((& $buildMatch $mid 'outbox_touched' $fp '' $null $null (Format-BusTimestamp $o.finishedAt) ([string]$o.cwd) ([string]$o.writeScope)))
          }
          break
        }
      }
    }
  }

  $sorted = @($matches.ToArray() | Sort-Object -Property _sortDt -Descending)
  $distinctPaths = @($sorted | ForEach-Object { $_.filePath } | Select-Object -Unique)
  $cleanMatches = @($sorted | ForEach-Object {
    [ordered]@{
      msgId                 = $_.msgId
      source                = $_.source
      filePath              = $_.filePath
      from                  = $_.from
      to                    = $_.to
      action                = $_.action
      status                = $_.status
      root                  = $_.root
      cwd                   = $_.cwd
      taskTag               = $_.taskTag
      writeScope            = $_.writeScope
      sessionKey            = $_.sessionKey
      sessionId             = $_.sessionId
      memoryFile            = $_.memoryFile
      memoryFileSourceMsgId = $_.memoryFileSourceMsgId
      generatedAt           = $_.generatedAt
      sha256                = $_.sha256
      sizeBytes             = $_.sizeBytes
      recordCount           = $_.recordCount
    }
  })

  if (($distinctPaths.Count -gt 1) -and (-not $All)) {
    return [ordered]@{
      found        = $false
      ambiguous    = $true
      query        = $FilePath
      resolvedPath = $resolvedQuery
      latest       = $null
      matches      = $cleanMatches
      candidates   = $distinctPaths
      error        = ('文件名命中了多个不同路径，请传入更完整路径以免派错：' + ($distinctPaths -join '；'))
    }
  }

  $latest = if ($cleanMatches.Count -gt 0) { $cleanMatches[0] } else { $null }
  $targetPath = if ($latest) { [string]$latest.filePath } elseif ($resolvedQuery) { $resolvedQuery } else { $null }
  $existsDisk = $false; $curSha = $null; $changedSince = $null
  if ($targetPath -and (Test-Path -LiteralPath $targetPath -PathType Leaf)) {
    $existsDisk = $true
    try {
      $curSha = (Get-FileHash -LiteralPath $targetPath -Algorithm SHA256).Hash.ToUpperInvariant()
      if ($latest -and $latest.sha256) { $changedSince = ($curSha -ne ([string]$latest.sha256).ToUpperInvariant()) }
    } catch { }
  }

  return [ordered]@{
    found                = ($null -ne $latest)
    ambiguous            = $false
    query                = $FilePath
    resolvedPath         = $targetPath
    existsOnDisk         = $existsDisk
    currentSha256        = $curSha
    modifiedSinceReceipt = $changedSince
    count                = $cleanMatches.Count
    latest               = $latest
    matches              = $cleanMatches
    candidates           = $distinctPaths
    error                = $(if ($null -eq $latest) { '未在自动回执或近期产出记录中找到该文件的来源记录' } else { $null })
  }
}

# ---------- v2.9.0：轻量纯 Markdown 双层项目记忆（硬口径 <= 1KB 显式带入） ----------
function Read-HardMemoryFile {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [string]$BaseCwd = '',
    [int]$MaxBytes = 0
  )
  $limit = if ($MaxBytes -gt 0) { $MaxBytes } else { $script:MemoryMaxHardBytes }
  $cwdFull = if ([string]::IsNullOrWhiteSpace($BaseCwd)) { '' } else { (Normalize-BusPath $BaseCwd).TrimEnd('\') }
  $full = Resolve-BusRelativePath -PathText $Path -BaseDir $cwdFull
  if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
    throw ("硬口径记忆文件不存在（-MemoryFile）：{0}" -f $full)
  }
  $content = (Read-TextBomless $full).Trim()
  if ([string]::IsNullOrWhiteSpace($content)) {
    throw ("硬口径记忆文件为空：{0}" -f $full)
  }
  $bytes = [System.Text.Encoding]::UTF8.GetByteCount($content)
  if ($bytes -gt $limit) {
    throw ("硬口径记忆文件超长（{0} 字节，上限 {1} 字节）：{2}。请保持硬口径精炼（约 300-500 汉字），将背景/踩坑细节拆分到按需查阅的长期笔记文件。" -f $bytes, $limit, $full)
  }
  $rel = $null
  if ($cwdFull -and $full.StartsWith($cwdFull + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
    $rel = $full.Substring($cwdFull.Length).TrimStart('\')
  }
  $sha = (Get-FileHash -LiteralPath $full -Algorithm SHA256).Hash.ToUpperInvariant()
  return [ordered]@{
    path         = $full
    relativePath = $rel
    bytes        = [int]$bytes
    chars        = [int]$content.Length
    sha256       = $sha
    content      = $content
  }
}

# ---------- v2.9.0：原生日志成本、缓存命中率与 429 限流精算（零代理） ----------
function Get-NormalizedTokenAudit {
  param(
    $Audit,
    [string]$To = '',
    [string]$ErrorText = '',
    [string]$OutboxStatus = '',
    $Pricing = $null
  )
  $pTable = if ($null -ne $Pricing) { $Pricing } else { $script:PricingTable }
  $getP = {
    param($Obj, [string]$Name)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [System.Collections.IDictionary]) {
      if ($Obj.Contains($Name)) { return $Obj[$Name] }
      return $null
    }
    $prop = $Obj.PSObject.Properties[$Name]
    if ($prop) { return $prop.Value }
    return $null
  }
  $toLong = {
    param($Val)
    if ($null -eq $Val) { return [long]0 }
    try { return [long]$Val } catch { return [long]0 }
  }

  $model = [string](& $getP $Audit 'model')
  if ([string]::IsNullOrWhiteSpace($model)) { $model = $null }

  $nativeCost = $null
  $rawCost = & $getP $Audit 'costUsd'
  if ($null -ne $rawCost) { try { $nativeCost = [double]$rawCost } catch { $nativeCost = $null } }

  $hasUsage = $false
  $usageScope = 'none'
  [long]$inputTok = 0
  [long]$uncachedTok = 0
  [long]$cacheReadTok = 0
  [long]$cacheWriteTok = 0
  [long]$outputTok = 0
  [long]$reasoningTok = 0
  [long]$totalTok = 0
  $ctxUsed = $null
  $ctxWin = $null

  $existingSummary = & $getP $Audit 'tokenSummary'
  $rawUsage = & $getP $Audit 'usage'
  $turnUsage = & $getP $Audit 'turnUsage'

  if ($existingSummary -and (& $getP $existingSummary 'hasUsage') -eq $true) {
    $hasUsage = $true
    $usageScope = [string](& $getP $existingSummary 'usageScope')
    if (-not $usageScope) { $usageScope = 'turn' }
    $inputTok = & $toLong (& $getP $existingSummary 'inputTokens')
    $uncachedTok = & $toLong (& $getP $existingSummary 'uncachedInputTokens')
    $cacheReadTok = & $toLong (& $getP $existingSummary 'cacheReadTokens')
    $cacheWriteTok = & $toLong (& $getP $existingSummary 'cacheWriteTokens')
    $outputTok = & $toLong (& $getP $existingSummary 'outputTokens')
    $reasoningTok = & $toLong (& $getP $existingSummary 'reasoningTokens')
    $totalTok = & $toLong (& $getP $existingSummary 'totalTokens')
    $ctxUsed = & $getP $existingSummary 'contextUsedTokens'
    $ctxWin = & $getP $existingSummary 'contextWindow'
  } elseif ($turnUsage) {
    $hasUsage = $true
    $usageScope = [string](& $getP $Audit 'usageScope')
    if (-not $usageScope) { $usageScope = 'turn_delta' }
    $inputTok = & $toLong (& $getP $turnUsage 'inputTokens')
    $cacheReadTok = & $toLong (& $getP $turnUsage 'cachedInputTokens')
    $cacheWriteTok = & $toLong (& $getP $turnUsage 'cacheWriteInputTokens')
    $uncachedTok = [long][math]::Max(0, $inputTok - $cacheReadTok - $cacheWriteTok)
    $outputTok = & $toLong (& $getP $turnUsage 'outputTokens')
    $reasoningTok = & $toLong (& $getP $turnUsage 'reasoningOutputTokens')
    $totalTok = & $toLong (& $getP $turnUsage 'totalTokens')
    if ($totalTok -le 0) { $totalTok = $inputTok + $outputTok }
  } elseif ($rawUsage) {
    # 判断是 Claude 格式（input_tokens / cache_read_input_tokens）还是 Codex 格式（total.inputTokens / cachedInputTokens）
    $clIn = & $getP $rawUsage 'input_tokens'
    $cxTotal = & $getP $rawUsage 'total'
    $cxDirectIn = & $getP $rawUsage 'inputTokens'
    if ($null -ne $clIn) {
      $hasUsage = $true
      $usageScope = 'turn'
      $uncachedTok = & $toLong $clIn
      $cacheReadTok = & $toLong (& $getP $rawUsage 'cache_read_input_tokens')
      $cacheWriteTok = & $toLong (& $getP $rawUsage 'cache_creation_input_tokens')
      $inputTok = $uncachedTok + $cacheReadTok + $cacheWriteTok
      $outputTok = & $toLong (& $getP $rawUsage 'output_tokens')
      $outDet = & $getP $rawUsage 'output_tokens_details'
      if ($outDet) { $reasoningTok = & $toLong (& $getP $outDet 'thinking_tokens') }
      $totalTok = $inputTok + $outputTok
    } elseif ($cxTotal -or ($null -ne $cxDirectIn)) {
      $src = if ($cxTotal) { $cxTotal } else { $rawUsage }
      $hasUsage = $true
      $uScopeHint = [string](& $getP $Audit 'usageScope')
      $usageScope = if ($uScopeHint) { $uScopeHint } else { 'thread_cumulative' }
      $inputTok = & $toLong (& $getP $src 'inputTokens')
      $cacheReadTok = & $toLong (& $getP $src 'cachedInputTokens')
      $cacheWriteTok = & $toLong (& $getP $src 'cacheWriteInputTokens')
      $uncachedTok = [long][math]::Max(0, $inputTok - $cacheReadTok - $cacheWriteTok)
      $outputTok = & $toLong (& $getP $src 'outputTokens')
      $reasoningTok = & $toLong (& $getP $src 'reasoningOutputTokens')
      $totalTok = & $toLong (& $getP $src 'totalTokens')
      if ($totalTok -le 0) { $totalTok = $inputTok + $outputTok }
    }
  }

  # Codex 上下文水位（可选）
  if ($rawUsage) {
    $lastU = & $getP $rawUsage 'last'
    if ($lastU -and ($null -eq $ctxUsed)) {
      $li = & $getP $lastU 'inputTokens'
      if ($null -ne $li) { $ctxUsed = [long]$li }
    }
    if ($null -eq $ctxWin) {
      $cw = & $getP $rawUsage 'modelContextWindow'
      if ($null -ne $cw) { $ctxWin = [long]$cw }
    }
  }

  $hitRatio = $null
  if ($hasUsage -and $inputTok -gt 0) {
    $hitRatio = [math]::Round([double]$cacheReadTok / [double]$inputTok, 4)
  }

  # 可选本地估算花费（仅当 bus.config.json 显式配置了 pricing.<model> 且有 usage 时才算，与原生 costUsd 严格分离）
  $estCost = $null
  if ($hasUsage -and $model -and $pTable -and $pTable.Count -gt 0) {
    $mKey = $model.ToLowerInvariant()
    $rateRow = $null
    if ($pTable.ContainsKey($mKey)) {
      $rateRow = $pTable[$mKey]
    } else {
      foreach ($pk in $pTable.Keys) {
        if ($mKey.StartsWith($pk, [System.StringComparison]::OrdinalIgnoreCase)) { $rateRow = $pTable[$pk]; break }
      }
    }
    if ($rateRow) {
      $rIn = 0.0; $rCr = 0.0; $rCw = 0.0; $rOut = 0.0
      $v = & $getP $rateRow 'inputPer1M'; if ($null -ne $v) { $rIn = [double]$v }
      $v = & $getP $rateRow 'cacheReadPer1M'; if ($null -ne $v) { $rCr = [double]$v }
      $v = & $getP $rateRow 'cacheWritePer1M'; if ($null -ne $v) { $rCw = [double]$v }
      $v = & $getP $rateRow 'outputPer1M'; if ($null -ne $v) { $rOut = [double]$v }
      $estCost = [math]::Round((($uncachedTok * $rIn) + ($cacheReadTok * $rCr) + ($cacheWriteTok * $rCw) + ($outputTok * $rOut)) / 1000000.0, 6)
    }
  }

  # 429 / 限流判定（优先 runner 细粒度遥测，兜底正则匹配 errorText）
  $rlHit = $false; $rlCount = 0; $rlRetries = 0; $rlKind = $null; $rlDetail = $null; $rlLastAt = $null
  $rlObj = & $getP $Audit 'rateLimit'
  if ($rlObj) {
    $rlHit = [bool](& $getP $rlObj 'hit')
    $rlCount = [int](& $toLong (& $getP $rlObj 'count'))
    $rlRetries = [int](& $toLong (& $getP $rlObj 'retries'))
    $rlKind = & $getP $rlObj 'kind'
    $rlDetail = & $getP $rlObj 'detail'
    $rlLastAt = & $getP $rlObj 'lastAt'
  } else {
    $aRl = & $getP $Audit 'rateLimited'
    $aHits = & $getP $Audit 'rateLimitHits'
    $aRet = & $getP $Audit 'rateLimitRetries'
    if ($aRl -eq $true -or ($null -ne $aHits -and [int]$aHits -gt 0)) {
      $rlHit = $true
      $rlCount = if ($null -ne $aHits -and [int]$aHits -gt 0) { [int]$aHits } else { 1 }
      $rlRetries = if ($null -ne $aRet) { [int]$aRet } else { 0 }
      $rlKind = & $getP $Audit 'rateLimitKind'
      $rlDetail = & $getP $Audit 'rateLimitDetail'
      $rlLastAt = & $getP $Audit 'rateLimitLastAt'
    }
  }
  if ((-not $rlHit) -and (-not [string]::IsNullOrWhiteSpace($ErrorText))) {
    if ($ErrorText -match '(?i)\b429\b|too many requests|rate[\s_-]?limit|overloaded_error|\b529\b') {
      $rlHit = $true
      $rlCount = 1
      $rlKind = if ($ErrorText -match '(?i)\b529\b|overloaded') { 'overloaded_529' } else { 'http_429' }
      $det = ($ErrorText -replace '\s+', ' ').Trim()
      if ($det.Length -gt 180) { $det = $det.Substring(0, 180) + '…' }
      $rlDetail = $det
    }
  }
  if ($rlHit -and $rlCount -lt 1) { $rlCount = 1 }
  if ($rlHit -and (-not $rlKind)) { $rlKind = 'http_429' }

  return [ordered]@{
    hasUsage            = $hasUsage
    model               = $model
    usageScope          = $usageScope
    inputTokens         = $inputTok
    uncachedInputTokens = $uncachedTok
    cacheReadTokens     = $cacheReadTok
    cacheWriteTokens    = $cacheWriteTok
    outputTokens        = $outputTok
    reasoningTokens     = $reasoningTok
    totalTokens         = $totalTok
    cacheHitRatio       = $hitRatio
    contextUsedTokens   = $ctxUsed
    contextWindow       = $ctxWin
    costUsd             = $nativeCost
    estimatedCostUsd    = $estCost
    rateLimit           = [ordered]@{
      hit     = $rlHit
      count   = $rlCount
      retries = $rlRetries
      kind    = $(if ($rlKind) { [string]$rlKind } else { $null })
      detail  = $(if ($rlDetail) { [string]$rlDetail } else { $null })
      lastAt  = $(if ($rlLastAt) { Format-BusTimestamp $rlLastAt } else { $null })
    }
  }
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

function Get-HallSubdirInfo {
  # v2.10.2（P2-3）：识别“某席位门厅的子目录”。分类属通用池域；准入按池/席位判定（v2.10.3 起 DSH 已登记工作区例外）。
  param([string]$Path)
  $n = Normalize-BusPath $Path
  if ([string]::IsNullOrWhiteSpace($n)) { return $null }
  foreach ($seat in @($script:GeneralPoolDirs.Keys)) {
    $gdir = [string]$script:GeneralPoolDirs[$seat]
    if ((-not [string]::IsNullOrWhiteSpace($gdir)) -and ($n -ine $gdir) -and (Test-NormalizedPathWithinBase $n $gdir)) {
      return [pscustomobject]@{ Seat = [string]$seat; HallDir = $gdir }
    }
  }
  return $null
}

function Get-HallSubdirRejectMessage {
  # v2.10.3（P2-3）：项目池拒绝门厅子目录时的统一文案；DSH 通用池按已登记工作区判定，不能再说“通用池只接受门厅目录本身”。
  # v2.10.4（P2-3）：按收件方 $To 分流——仅发给 DSH 时提示 DSH 例外；发给 Claude/Codex/opencode 指向别席位门厅子目录时明确不可作为其 -Cwd。
  param([string]$Seat, [string]$HallDir, [string]$To = '')
  if ($To -eq 'dsh') {
    return ("该目录位于 {0} 的通用任务门厅目录（{1}）之内；不能作为任务项目池 -Cwd（DSH 例外：若已登记为 DSH 工作区，通用任务池允许，但任务项目池仍拒），任务项目请改选项目文件夹" -f $Seat, $HallDir)
  }
  if ($To -and ($To -ne $Seat)) {
    return ("该目录位于 {0} 的通用任务门厅目录（{1}）之内；该门厅子目录不能作为 {2} 的 -Cwd（通用任务池只接受各席位自己的门厅目录本身，DSH 按已登记工作区判定），请改用 {2} 自己的门厅目录或任务项目目录" -f $Seat, $HallDir, $To)
  }
  return ("该目录位于 {0} 的通用任务门厅目录（{1}）之内；门厅子目录不能作为 -Cwd（通用任务池只接受门厅目录本身 {1}），请改用门厅目录本身或任务项目目录" -f $Seat, $HallDir)
}

function Resolve-PoolName {
  param([string]$Cwd)
  $n = Normalize-BusPath $Cwd
  # 先认席位门厅（通用任务池）域：门厅目录及其任意子目录在分类上都归通用任务池域（用于看板/提示）；
  # 注意：准入上通用任务池只接受门厅目录本身，门厅子目录会被 Test-BusPoolTarget 明确拒绝（v2.10.2）。
  foreach ($seat in @($script:GeneralPoolDirs.Keys)) {
    $gdir = [string]$script:GeneralPoolDirs[$seat]
    if ((-not [string]::IsNullOrWhiteSpace($gdir)) -and (Test-NormalizedPathWithinBase $n $gdir)) { return $script:GeneralPoolName }
  }
  # 再认任务项目池：项目根之下的任意目录
  foreach ($root in @($script:WorkPoolRoots)) {
    if ((-not [string]::IsNullOrWhiteSpace([string]$root)) -and (Test-NormalizedPathWithinBase $n ([string]$root))) { return $script:WorkPoolName }
  }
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
    $result.Error = ('正文首行格式非法（应写：【池】' + $script:WorkPoolName + '｜目标目录 <路径>）')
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
    # v2.10.0：任务项目池 = 项目根（可多个）之下的任意目录——目录本身就是项目，不再要求等于池根
    $within = $false
    foreach ($root in @($script:WorkPoolRoots)) {
      if ((-not [string]::IsNullOrWhiteSpace([string]$root)) -and (Test-NormalizedPathWithinBase $t ([string]$root))) { $within = $true; break }
    }
    if (-not $within) {
      return ("串池拦截：{0} 只能落在项目根（{1}）之下，当前为 {2}" -f $Pool, (@($script:WorkPoolRoots) -join ' / '), $t)
    }
    # v2.10.1（P1-7）：roots 白名单模式下禁止直接用项目根本身（如 D:\）作 -Cwd，必须是其下的具体项目文件夹；
    # 仅旧配置单值 pools.work.dir（非 roots 模式）兼容相等。
    if ($script:WorkPoolRootsMode) {
      foreach ($root in @($script:WorkPoolRoots)) {
        if ($t -ieq (Normalize-BusPath ([string]$root))) {
          return ("任务项目池的 -Cwd 必须是项目根之下的具体项目文件夹，不能直接用项目根本身：{0}（请写它下面的项目目录）" -f $t)
        }
      }
    }
    # 席位门厅目录（通用任务池）及其子目录不能冒充项目目录；包含门厅的祖先目录也会与通用池重叠（v2.10.2）
    foreach ($seat in @($script:GeneralPoolDirs.Keys)) {
      $gdir = [string]$script:GeneralPoolDirs[$seat]
      if ([string]::IsNullOrWhiteSpace($gdir)) { continue }
      if ($t -ieq $gdir) {
        # v2.10.4（P2-3）：精确命中他席位门厅且收件方不是该席位也不是 DSH 时，不再建议改写「通用任务」（照改仍会失败）
        if ($To -and ($To -ne $seat) -and ($To -ne 'dsh')) {
          return ("该目录属于 {0} 的通用任务门厅目录（{1}），不能派给 {2}（{2} 的通用任务只能落在自己的门厅目录本身）；请改用 {2} 自己的门厅目录或任务项目目录" -f $seat, $gdir, $To)
        }
        if ($seat -eq 'dsh') {
          return ("该目录是 dsh 的通用任务门厅目录，池名应写「{0}」（且目录须为 DSH 已登记工作区），当前写的是「{1}」" -f $script:GeneralPoolName, $Pool)
        }
        return ("该目录是 {0} 的通用任务门厅目录，池名应写「{1}」，当前写的是「{2}」" -f $seat, $script:GeneralPoolName, $Pool)
      }
      if (Test-NormalizedPathWithinBase $t $gdir) {
        return (Get-HallSubdirRejectMessage -Seat $seat -HallDir $gdir -To $To)
      }
      if (Test-NormalizedPathWithinBase $gdir $t) {
        return ("该目录包含 {0} 的通用任务门厅目录（{1}），与通用任务池目录重叠，不能作为任务项目池 -Cwd；请改选更具体的项目文件夹" -f $seat, $gdir)
      }
    }
    # v2.10.1（P0-2）：发给 DSH 的目录两池皆须在 DSH 已登记工作区里
    if ($To -eq 'dsh' -and (-not (Test-DshWorkspace $t))) {
      return ("发给 DSH 的任务项目池目录不在 DSH 已登记工作区里：{0}。请先在 DSH 中打开该目录登记为工作区后再派单" -f $t)
    }
    return $null
  }
  # 通用任务池（席位门厅）：每个席位只能落在自己的门厅目录 / DSH 已登记工作区
  switch ($To) {
    'dsh' {
      if (-not (Test-DshWorkspace $t)) {
        return ("通用任务池发给 DSH 的目录不在 DSH 已登记工作区里：{0}。请先在 DSH 中打开该目录登记为工作区后再派单" -f $t)
      }
    }
    'claude' {
      $expect = [string]$script:GeneralPoolDirs['claude']
      if ($t -ine $expect) { return ("通用任务池发给 Claude 只能落在门厅目录本身 {0}（不接受其子目录），当前为 {1}" -f $expect, $t) }
    }
    'codex' {
      $expect = [string]$script:GeneralPoolDirs['codex']
      if ($t -ine $expect) { return ("通用任务池发给 Codex 只能落在门厅目录本身 {0}（不接受其子目录），当前为 {1}" -f $expect, $t) }
    }
    'opencode' {
      $expect = [string]$script:GeneralPoolDirs['opencode']
      if ($t -ine $expect) { return ("通用任务池发给 opencode 只能落在门厅目录本身 {0}（不接受其子目录），当前为 {1}" -f $expect, $t) }
    }
    default { return ("未知接收方 '{0}'（只允许 {1}）" -f $To, (@($script:KnownAgents) -join ' / ')) }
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

# v2.10.3（P2-4）：某 cwd 对目标席位有哪些合法池（直接用 Test-BusPoolTarget 逐一判定，保证“建议的首行”一定能通过 send）。
function Get-BusLegalPoolNamesForCwd {
  param([string]$Cwd, [string]$To)
  $names = @()
  foreach ($p in @($script:WorkPoolName, $script:GeneralPoolName)) {
    if ($null -eq (Test-BusPoolTarget -Pool $p -Target $Cwd -To $To)) { $names += $p }
  }
  return @($names)
}

# v2.10.3（P2-4）：cwd 对目标席位没有任何合法池时的最具体拒绝原因（前置检测，避免输出会二次失败的“修正后的首行”）。
function Get-BusCwdBlockMessage {
  param([string]$Cwd, [string]$To)
  $n = Normalize-BusPath $Cwd
  if ($script:WorkPoolRootsMode) {
    foreach ($root in @($script:WorkPoolRoots)) {
      if ($n -ieq (Normalize-BusPath ([string]$root))) {
        return ("任务项目池的 -Cwd 必须是项目根之下的具体项目文件夹，不能直接用项目根本身：{0}（请写它下面的项目目录）" -f $n)
      }
    }
  }
  $hallSub = Get-HallSubdirInfo $n
  if ($hallSub) {
    if ($To -eq 'dsh') {
      return ("发给 DSH 的目录不在 DSH 已登记工作区里：{0}。请先在 DSH 中打开该目录登记为工作区后再派单" -f $n)
    }
    return (Get-HallSubdirRejectMessage -Seat $hallSub.Seat -HallDir $hallSub.HallDir -To $To)
  }
  foreach ($seat in @($script:GeneralPoolDirs.Keys)) {
    $gdir = [string]$script:GeneralPoolDirs[$seat]
    if ([string]::IsNullOrWhiteSpace($gdir)) { continue }
    if ($n -ieq $gdir) {
      $errHall = Test-BusPoolTarget -Pool $script:GeneralPoolName -Target $n -To $To
      if ($errHall) { return $errHall }
    }
    if (($n -ine $gdir) -and (Test-NormalizedPathWithinBase $gdir $n)) {
      return ("该目录包含 {0} 的通用任务门厅目录（{1}），与通用任务池目录重叠，不能作为任务项目池 -Cwd；请改选更具体的项目文件夹" -f $seat, $gdir)
    }
  }
  if ($To -eq 'dsh' -and (-not (Test-DshWorkspace $n))) {
    return ("发给 DSH 的目录不在 DSH 已登记工作区里：{0}。请先在 DSH 中打开该目录登记为工作区后再派单" -f $n)
  }
  return ("当前 -Cwd 不属于任一任务池合法目录：{0}（任务项目池需为项目根下的具体项目文件夹；通用任务池需为对应席位门厅目录本身，DSH 为已登记工作区）" -f $n)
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

# v2.10.1（P1-8）：Get-DshWorkspaces 过滤不存在目录与 %TEMP% 临时目录，并加进程内缓存
# （缓存键 = USERPROFILE + workspace.json / 会话缓存目录的 LastWriteTimeUtc，命中后 30 秒 TTL 内直接复用）。
$script:DshWsCache = $null
$script:DshWsCacheStamp = ''
$script:DshWsCacheAt = [datetime]::MinValue
function Get-DshWorkspaces {
  $up = [string]$env:USERPROFILE
  if ([string]::IsNullOrWhiteSpace($up)) { return @() }
  $f = Join-Path $up '.dsh\storages\workspace.json'
  $cacheDir = Join-Path $up '.dsh\storages\session_projcache\sessions'
  $stampParts = @($up)
  try {
    if (Test-Path -LiteralPath $f -PathType Leaf) { $stampParts += ('ws:' + (Get-Item -LiteralPath $f).LastWriteTimeUtc.Ticks) } else { $stampParts += 'ws:none' }
  } catch { $stampParts += 'ws:err' }
  try {
    if (Test-Path -LiteralPath $cacheDir -PathType Container) { $stampParts += ('dir:' + (Get-Item -LiteralPath $cacheDir).LastWriteTimeUtc.Ticks) } else { $stampParts += 'dir:none' }
  } catch { $stampParts += 'dir:err' }
  $stamp = $stampParts -join '|'
  if (($script:DshWsCacheStamp -eq $stamp) -and ((Get-Date).Subtract($script:DshWsCacheAt).TotalSeconds -lt 30)) {
    return @($script:DshWsCache)
  }

  $tempNorms = @()
  foreach ($tv in @($env:TEMP, $env:TMP)) {
    if (-not [string]::IsNullOrWhiteSpace([string]$tv)) {
      $tn = Normalize-BusPath ([string]$tv)
      if ($tn -and ($tempNorms -notcontains $tn)) { $tempNorms += $tn }
    }
  }
  $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
  $out = New-Object 'System.Collections.Generic.List[string]'
  $addCand = {
    param([string]$raw)
    $norm = Normalize-BusPath $raw
    if ([string]::IsNullOrWhiteSpace($norm)) { return }
    if ($seen.Contains($norm)) { return }
    foreach ($tn in @($tempNorms)) {
      if (Test-NormalizedPathWithinBase $norm $tn) { return }
    }
    # v2.10.1：剔除已删除/不存在的历史目录，只返回真实存在的文件夹
    try { if (-not (Test-Path -LiteralPath $norm -PathType Container)) { return } } catch { return }
    [void]$seen.Add($norm)
    [void]$out.Add($norm)
  }
  $j = Read-JsonFile $f
  if ($j -and $j.tables -and $j.tables.workspaces) {
    foreach ($p in $j.tables.workspaces.PSObject.Properties) {
      if ($p.Value -and $p.Value.path) { & $addCand ([string]$p.Value.path) }
    }
  }
  # v2.10.0：新版 DSH 的 workspace.json 已不含 path 字段；从会话缓存的 identity.cwd 反推 DSH 用过的工作区目录
  if (Test-Path -LiteralPath $cacheDir -PathType Container) {
    try {
      foreach ($file in @(Get-ChildItem -LiteralPath $cacheDir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        $txt = ''
        try {
          $fs = [System.IO.File]::Open($file.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
          try {
            $buf = New-Object byte[] 8192
            $n = $fs.Read($buf, 0, $buf.Length)
            if ($n -gt 0) { $txt = [System.Text.Encoding]::UTF8.GetString($buf, 0, $n) }
          } finally { $fs.Dispose() }
        } catch { $txt = '' }
        if (-not $txt) { continue }
        $m = [regex]::Match($txt, '"cwd"\s*:\s*"((?:[^"\\]|\\.)*)"')
        if ($m.Success) {
          $rawCwd = $m.Groups[1].Value
          try { $rawCwd = [regex]::Unescape($rawCwd) } catch { }
          & $addCand $rawCwd
        }
      }
    } catch { }
  }
  $script:DshWsCache = @($out.ToArray())
  $script:DshWsCacheStamp = $stamp
  $script:DshWsCacheAt = Get-Date
  return @($script:DshWsCache)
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

  if ($script:Agents -notcontains $from) { return ("未知发送方 '{0}'（只允许 {1}）" -f $from, $script:AgentsHint) }
  if ($script:Agents -notcontains $to)   { return ("未知接收方 '{0}'（只允许 {1}）" -f $to, $script:AgentsHint) }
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

  # v2.9.0：基线漂移策略与硬口径记忆体积硬校验
  if ($Req.PSObject.Properties['onBaseDrift'] -and -not [string]::IsNullOrWhiteSpace([string]$Req.onBaseDrift)) {
    $obd = ([string]$Req.onBaseDrift).Trim().ToLowerInvariant()
    if (@('warn', 'block') -notcontains $obd) { return ("onBaseDrift 非法（'{0}'，只允许 warn / block）" -f [string]$Req.onBaseDrift) }
  }
  if ($Req.PSObject.Properties['memoryHard'] -and $Req.memoryHard -and $Req.memoryHard.content) {
    $mBytes = [System.Text.Encoding]::UTF8.GetByteCount([string]$Req.memoryHard.content)
    if ($mBytes -gt $script:MemoryMaxHardBytes) {
      return ("硬口径记忆内容超长（{0} 字节，上限 {1} 字节），请拆分细节至按需查阅的长期笔记" -f $mBytes, $script:MemoryMaxHardBytes)
    }
  }

  # 写域 fail-closed（v2.3.3）：非空但非法时整单拒绝，不能在 Codex runner 回落到整个 cwd
  if (-not [string]::IsNullOrWhiteSpace([string]$Req.writeScope)) {
    $wr = Resolve-WriteScope -ScopeRaw ([string]$Req.writeScope) -BaseCwd (Normalize-BusPath ([string]$Req.cwd))
    if (-not $wr.ok) { return ('写域非法：' + $wr.error) }
  }

  # 写任务边界（v2.3.2 Claude / v2.10.0 opencode）：非只读必须显式划写域，避免默认写整个 cwd
  if ((@('claude', 'opencode') -contains $to) -and (-not $Req.readOnly) -and [string]::IsNullOrWhiteSpace([string]$Req.writeScope)) {
    return ("{0} 写任务必须指定 -WriteScope（v2.10.0 起 claude / opencode 硬校验）；只读任务请用 -ReadOnly" -f $to)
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
    if ($decl.Error -match '缺少|格式非法') {
      # v2.10.3（P2-3 / P2-4）：先按真实准入规则判断 cwd 是否有合法池；无合法池时前置报具体原因，绝不给出会二次失败的首行。
      $legalPools = @(Get-BusLegalPoolNamesForCwd -Cwd $normCwd -To $to)
      if ($legalPools.Count -eq 0) {
        return (Get-BusCwdBlockMessage -Cwd $normCwd -To $to)
      }
      $poolHint = Resolve-PoolName $normCwd
      if ($legalPools -notcontains $poolHint) { $poolHint = $legalPools[0] }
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

  # v2.8.0：定向乒乓熔断（短窗内同对 Agent 高频互发/连发拦截）
  $pp = Get-PingPongStatus -RootState $rootState -From $from -To $to
  if ($pp.tripped) {
    return [string]$pp.message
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
    $recentSends = @()
    $msgCount = 0
    $created = $now
    $ppKeepMinutes = [math]::Max(60, ($script:PingPongWindowMinutes * 2))
    $ppCut = (Get-Date).AddMinutes(-1 * $ppKeepMinutes)
    if ($rootState) {
      if ($rootState.created) { $created = Format-BusTimestamp $rootState.created }
      if ($rootState.visited) { $visited = @(@($rootState.visited) | ForEach-Object { [string]$_ }) }
      if ($rootState.msgCount) { $msgCount = [int]$rootState.msgCount }
      if ($rootState.reworkCounts) {
        foreach ($p in $rootState.reworkCounts.PSObject.Properties) { $reworkMap[$p.Name] = [int]$p.Value }
      }
      if ($rootState.objectionParents) { $obParents = @(@($rootState.objectionParents) | ForEach-Object { [string]$_ }) }
      if ($rootState.recentSends) {
        foreach ($rs in @($rootState.recentSends)) {
          if (-not $rs -or -not $rs.ts) { continue }
          try {
            if ((ConvertTo-BusDateTime $rs.ts) -gt $ppCut) { $recentSends += $rs }
          } catch { }
        }
      }
    }
    $recentSends += [ordered]@{
      ts     = $now
      id     = $acceptedId
      from   = $acceptedFrom
      to     = [string]$Req.to
      action = $msgAction
    }
    if ($recentSends.Count -gt 50) {
      $recentSends = @($recentSends | Select-Object -Last 50)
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
      recentSends      = @($recentSends)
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
  $getReqVal = {
    param([string]$Key)
    if ($null -eq $Req) { return $null }
    if ($Req -is [System.Collections.IDictionary]) {
      if ($Req.Contains($Key)) { return $Req[$Key] }
      return $null
    }
    $p = $Req.PSObject.Properties[$Key]
    if ($p) { return $p.Value }
    return $null
  }
  if ($action -eq 'amend') {
    $lines += '增量补丁 : 【本条只是差分】不要重读原任务书、不要整章重写；只按下面的新增/变更要求做局部修订，其余保持原样'
    if ($Req.parent) { $lines += ('补丁针对 : ' + [string]$Req.parent) }
    $ffVal = & $getReqVal 'forFile'
    if ($ffVal) {
      $lines += ('定向文件 : ' + [string]$ffVal + '（总线已按产物回执自动定位至原产出会话，请聚焦修订该文件）')
    }
    $lines += '回执要求 : 说明这次差分改了哪些文件 / 章节，别的不用重复'
  }
  # v2.9.0：共享基线文件乐观锁核验提示
  $bd = & $getReqVal 'baseDrift'
  $bfVal = & $getReqVal 'baseFiles'
  if ($bd -and $bd.drifted) {
    $lines += ('基线漂移 : 【警告】派单后、开工前检测到 ' + [int]$bd.driftedCount + ' 个共享基线文件已变化！开工前必须先重新读取磁盘最新版，严禁凭旧记忆覆盖已有改动：')
    foreach ($df in @($bd.driftedFiles)) {
      $dName = if ($df.relativePath) { [string]$df.relativePath } else { [string]$df.path }
      $lines += ('  - ' + $dName + ' ：' + [string]$df.reason)
    }
  } elseif ($bfVal -and @($bfVal).Count -gt 0) {
    $lines += ('基线文件 : 已核验 ' + @($bfVal).Count + ' 个共享文件与派单时一致（乐观锁通过）')
  }
  # v2.9.0 / v2.9.1：项目硬口径（<=1KB 显式带入；-ForFile 可自动继承原任务硬口径；长期笔记按需自查）
  $mh = & $getReqVal 'memoryHard'
  if ($mh -and $mh.content) {
    $mLabel = if ($mh.relativePath) { [string]$mh.relativePath } else { [string]$mh.path }
    $inhTag = ''
    if ([bool](& $getReqVal 'memoryFileInherited')) {
      $inhSrc = [string](& $getReqVal 'memoryFileSourceMsgId')
      $inhTag = if ($inhSrc) { ('自动继承自 ' + $inhSrc + '；') } else { '自动继承；' }
    }
    $lines += ('项目硬口径 : 来源 ' + $mLabel + '（' + $inhTag + [int]$mh.bytes + ' 字节；以下为每次开工必守口径，长期背景/避坑日志请按需自行查阅）：')
    foreach ($mln in (([string]$mh.content) -split "`r?`n")) {
      $lines += ('  | ' + $mln)
    }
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
    '需人拍板 : 遇需人类拍板、授权、补材料或登录时，先报 progress -Status waiting -Reason decision|answer|approval|external，再立即结束本轮并把待决选项/链接放在回复最前面（禁止在轮内空等耗尽时限）',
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
