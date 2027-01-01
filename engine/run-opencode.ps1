# run-opencode.ps1 — AGENT-BUS v2.10.2 opencode 执行器（第 4 席位）
# 职责：读 .agent-bus\opencode\inbox\<Id>.json → 跑 opencode-cli run（后台无人值守）→ 解析 NDJSON 事件 → 写 outbox
# 兼容 Windows PowerShell 5.1 与 PowerShell 7。
# 实测口径（reports\2027-01-01_opencode席位实测记录.md）：
#   - 必带 --model（显式指定会话号新建时默认模型会掉到免费模型撞限额）
#   - 新任务不带 --session，从事件里取 sessionID；续聊带 --session <id>
#   - --standalone 起私有服务，与桌面版状态隔离
#   - 只读/写域通过 OPENCODE_CONFIG 环境变量指向临时权限配置，不污染用户项目目录
#   - v2.10.1：权限表改为“首条 * deny 默认拒绝 + 白名单放行”（实测 opencode v2.7.0 支持，新增 MCP/新工具自动被拒），
#     并显式 external_directory deny；只读任务不加 --auto；写任务加 --auto 但仅白名单工具/路径生效
#   - v2.10.2（P2-6）：-Final 终态重扫先确认 stdout 读取成功且非空，再清空状态重扫（读取瞬态失败保留轮询状态）

param(
  [Parameter(Mandatory = $true)][string]$Id,
  [int]$TaskTimeoutMinutes = 0
)

$ErrorActionPreference = 'Stop'
if ($Id -notmatch '^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$') {
  throw "非法消息 id '$Id'：只允许字母、数字、下划线、短横线，长度 1-128，且必须以字母或数字开头"
}
$utf8 = New-Object System.Text.UTF8Encoding($false)

$busRoot = if ([string]::IsNullOrWhiteSpace($env:AGENT_BUS_HOME)) { Split-Path -Parent $PSScriptRoot } else { [System.IO.Path]::GetFullPath($env:AGENT_BUS_HOME) }
$root       = Join-Path $busRoot 'opencode'
$inbox      = Join-Path $root 'inbox'
$processing = Join-Path $root 'processing'
$done       = Join-Path $root 'done'
$outbox     = Join-Path $root 'outbox'
$logDir     = Join-Path $root 'logs'
$tmpDir     = Join-Path $root 'tmp'
foreach ($d in @($inbox, $processing, $done, $outbox, $logDir, $tmpDir)) {
  if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
}

$src  = Join-Path $inbox "$Id.json"
$work = Join-Path $processing "$Id.json"

# 原子抢单
try { Move-Item -LiteralPath $src -Destination $work -Force -ErrorAction Stop } catch { exit 0 }

$startedAt = (Get-Date).ToString('o')
$startTimeObj = Get-Date
$outPath   = Join-Path $outbox "$Id.json"
$logPath   = Join-Path $logDir "$Id.log"
$stdoutLog = Join-Path $logDir "$Id.stdout.log"
$stderrLog = Join-Path $logDir "$Id.stderr.log"

function Write-Log([string]$msg) {
  try {
    $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '  ' + $msg + "`n"
    [System.IO.File]::AppendAllText($logPath, $line, $utf8)
  } catch { }
}

function Write-Outbox($obj) {
  $rand = -join (1..4 | ForEach-Object { '0123456789abcdef'[(Get-Random -Maximum 16)] })
  $tmp = Join-Path $outbox (".$Id.$PID.$rand.tmp")
  [System.IO.File]::WriteAllText($tmp, ($obj | ConvertTo-Json -Depth 10 -Compress), $utf8)
  Move-Item -LiteralPath $tmp -Destination $outPath -Force
}

function Finish-WithError {
  param([string]$FailedPhase, [string]$ErrorMsg, $SessionId, [string]$Mode, [string]$Source, [string]$Cwd)
  $finishedAt = (Get-Date).ToString('o')
  try {
    Write-Outbox ([ordered]@{
      id = $Id; status = 'error'; phase = 'finished'; failedPhase = $FailedPhase; sessionId = $SessionId
      reply = $null; error = $ErrorMsg; mode = $Mode; source = $Source
      cwd = $Cwd; startedAt = $startedAt; finishedAt = $finishedAt
    })
  } catch { }
  try { Move-Item -LiteralPath $work -Destination (Join-Path $done "$Id.json") -Force } catch { }
  exit 1
}

function Read-TextShared {
  param([string]$Path, [ref]$ReadOk)
  if ($null -ne $ReadOk) { $ReadOk.Value = $false }
  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
  try {
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
    try {
      $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
      $content = $sr.ReadToEnd()
      if ($null -ne $ReadOk) { $ReadOk.Value = $true }
      return $content
    } finally { $fs.Dispose() }
  } catch { return '' }
}

# ---- 读取任务 ----
$task = $null
try { $task = [System.IO.File]::ReadAllText($work, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { $task = $null }
if (-not $task) { Finish-WithError -FailedPhase 'parse' -ErrorMsg 'opencode 执行器读不到任务 JSON' -SessionId $null -Mode '' -Source '' -Cwd '' }

$taskCwd = [string]$task.cwd
$mode = if ($task.mode) { [string]$task.mode } else { 'new' }
$source = [string]$task.source
$isReadOnly = [bool]$task.readOnly
$writeScopeStr = [string]$task.writeScope
$timeoutMinutes = 90
if ($TaskTimeoutMinutes -ge 1) { $timeoutMinutes = $TaskTimeoutMinutes }
elseif ($task.timeoutMinutes -and ([int]$task.timeoutMinutes -ge 1)) { $timeoutMinutes = [int]$task.timeoutMinutes }
$promptFile = Join-Path $tmpDir ($Id + '.prompt.txt')
$cfgPath = Join-Path $tmpDir ($Id + '.config.json')

# ---- 读取配置：模型与 CLI 路径 ----
$cfgModel = 'opencode-go/deepseek-v4.1-flash'
$cfgCli = ''
try {
  $busCfgPath = Join-Path $busRoot 'bus.config.json'
  if (Test-Path -LiteralPath $busCfgPath -PathType Leaf) {
    $busCfgRaw = [System.IO.File]::ReadAllText($busCfgPath, [System.Text.Encoding]::UTF8)
    if (-not [string]::IsNullOrWhiteSpace($busCfgRaw)) {
      $busCfg = $busCfgRaw | ConvertFrom-Json
      if ($busCfg -and $busCfg.PSObject.Properties['opencode'] -and $busCfg.opencode) {
        if ($busCfg.opencode.PSObject.Properties['model'] -and -not [string]::IsNullOrWhiteSpace([string]$busCfg.opencode.model)) { $cfgModel = [string]$busCfg.opencode.model }
        if ($busCfg.opencode.PSObject.Properties['cli'] -and -not [string]::IsNullOrWhiteSpace([string]$busCfg.opencode.cli)) { $cfgCli = [string]$busCfg.opencode.cli }
      }
    }
  }
} catch { }

function Find-OpencodeCli {
  param([string]$Preferred)
  if ($Preferred -and (Test-Path -LiteralPath $Preferred -PathType Leaf)) { return $Preferred }
  $cands = @()
  if ($env:LOCALAPPDATA) { $cands += (Join-Path $env:LOCALAPPDATA 'Programs\ai.opencode.desktop\opencode-cli.exe') }
  if ($env:APPDATA) {
    $stage = Join-Path $env:APPDATA 'rune-opencode.stable\cli'
    if (Test-Path -LiteralPath $stage) {
      foreach ($d in @(Get-ChildItem -LiteralPath $stage -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending)) { $cands += (Join-Path $d.FullName 'opencode-cli.exe') }
    }
  }
  foreach ($c in $cands) { if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return $c } }
  foreach ($n in @('opencode-cli.exe', 'opencode.exe', 'opencode')) {
    $cmd = Get-Command $n -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source -PathType Leaf)) { return $cmd.Source }
  }
  return $null
}
$cli = Find-OpencodeCli -Preferred $cfgCli
if (-not $cli) { Finish-WithError -FailedPhase 'launcher_missing' -ErrorMsg '找不到 opencode-cli（请安装 opencode 桌面版或在 bus.config.json 的 opencode.cli 指定路径）' -SessionId $null -Mode $mode -Source $source -Cwd $taskCwd }
if (-not (Test-Path -LiteralPath $taskCwd -PathType Container)) { Finish-WithError -FailedPhase 'cwd_missing' -ErrorMsg ("工作目录不存在：$taskCwd") -SessionId $null -Mode $mode -Source $source -Cwd $taskCwd }

# ---- 生成临时权限配置（OPENCODE_CONFIG 注入，不写用户项目目录） ----
function Normalize-PathStr([string]$p) {
  if ([string]::IsNullOrWhiteSpace($p)) { return '' }
  try {
    $full = [System.IO.Path]::GetFullPath($p.Trim().Trim('"', "'"))
    if ($full.Length -gt 3) { $full = $full.TrimEnd('\') }
    return $full
  } catch { return $p.TrimEnd('\') }
}
function Test-PathWithin([string]$p, [string]$base) {
  $p = Normalize-PathStr $p; $base = Normalize-PathStr $base
  if (-not $p -or -not $base) { return $false }
  if ($p -ieq $base) { return $true }
  $prefix = if ($base.EndsWith('\')) { $base } else { $base + '\' }
  return $p.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)
}

try {
$perm = @()
# v2.10.1：先默认拒绝一切（实测 opencode v2.7.0 支持 action='*' 首条默认拒绝），再按模式白名单放行。
# 这样 opencode 升级新增工具或日后新增任意 MCP 都会被默认拒绝，不再依赖逐工具黑名单。
$perm += @{ action = '*'; resource = '*'; effect = 'deny' }
$perm += @{ action = 'external_directory'; resource = '*'; effect = 'deny' }
if ($isReadOnly) {
  # 只读硬锁：只剩 read/glob/grep/skill；其余全部落回首条默认拒绝
  $perm += @{ action = 'read'; resource = '*'; effect = 'allow' }
  $perm += @{ action = 'glob'; resource = '*'; effect = 'allow' }
  $perm += @{ action = 'grep'; resource = '*'; effect = 'allow' }
  $perm += @{ action = 'skill'; resource = '*'; effect = 'allow' }
} else {
  # 写任务：edit 按写域路径白名单硬限制（fail-closed：任一项越界即整单拒）；shell 放行以支持跑命令
  if ([string]::IsNullOrWhiteSpace($writeScopeStr)) {
    Finish-WithError -FailedPhase 'write_scope_missing' -ErrorMsg 'opencode 写任务缺少写域（-WriteScope）；只读任务请用 -ReadOnly' -SessionId $null -Mode $mode -Source $source -Cwd $taskCwd
  }
  $perm += @{ action = 'read'; resource = '*'; effect = 'allow' }
  $perm += @{ action = 'glob'; resource = '*'; effect = 'allow' }
  $perm += @{ action = 'grep'; resource = '*'; effect = 'allow' }
  $perm += @{ action = 'skill'; resource = '*'; effect = 'allow' }
  $perm += @{ action = 'edit'; resource = '*'; effect = 'deny' }
  $scopeValid = @()
  $scopeInvalid = @()
  foreach ($part in @($writeScopeStr -split '[;,|；]+')) {
    $s = ([string]$part).Trim().Trim('"', "'")
    if ([string]::IsNullOrWhiteSpace($s)) { continue }
    $cand = if ([System.IO.Path]::IsPathRooted($s)) { $s } else { Join-Path $taskCwd $s }
    $norm = Normalize-PathStr $cand
    if (-not (Test-PathWithin $norm $taskCwd)) { $scopeInvalid += ("'{0}'：越出任务目录（{1}）" -f $s, $taskCwd); continue }
    if ($scopeValid -notcontains $norm) { $scopeValid += $norm }
  }
  if ($scopeInvalid.Count -gt 0) {
    Finish-WithError -FailedPhase 'write_scope_invalid' -ErrorMsg ('opencode 写域非法（整单拒绝，fail-closed）：' + ($scopeInvalid -join '；')) -SessionId $null -Mode $mode -Source $source -Cwd $taskCwd
  }
  if ($scopeValid.Count -eq 0) {
    Finish-WithError -FailedPhase 'write_scope_invalid' -ErrorMsg ('opencode 写域非法：没有解析出任务目录内的任何合法路径（' + $writeScopeStr + '）') -SessionId $null -Mode $mode -Source $source -Cwd $taskCwd
  }
  $baseNorm = Normalize-PathStr $taskCwd
  foreach ($norm in $scopeValid) {
    $rel = ''
    if ($norm.Length -gt $baseNorm.Length) { $rel = $norm.Substring($baseNorm.Length).TrimStart('\') }
    if ($rel) {
      $relPosix = ($rel -replace '\\', '/')
      # 同时放行精确路径（单文件写域）与其下子树（目录写域）
      $perm += @{ action = 'edit'; resource = $relPosix; effect = 'allow' }
      $perm += @{ action = 'edit'; resource = ($relPosix + '/*'); effect = 'allow' }
    } else {
      $perm += @{ action = 'edit'; resource = '*'; effect = 'allow' }
    }
  }
  $perm += @{ action = 'shell'; resource = '*'; effect = 'allow' }
  $perm += @{ action = 'webfetch'; resource = '*'; effect = 'allow' }
  $perm += @{ action = 'websearch'; resource = '*'; effect = 'allow' }
}
$cfgObj = [ordered]@{ '$schema' = 'https://opencode.ai/config.json'; permissions = $perm }
[System.IO.File]::WriteAllText($cfgPath, ($cfgObj | ConvertTo-Json -Depth 8), $utf8)

# ---- 子进程环境：注入总线身份 + OPENCODE_CONFIG ----
$env:AGENT_BUS_AGENT = 'opencode'
$env:AGENT_MSG_FROM  = 'opencode'
$busMsgId = if ($task.busMeta -and $task.busMeta.msgId) { [string]$task.busMeta.msgId } else { $Id }
$busRootId = if ($task.busMeta -and $task.busMeta.root) { [string]$task.busMeta.root } else { '' }
$env:AGENT_BUS_MSG_ID = $busMsgId
$env:AGENT_BUS_ROOT   = $busRootId
$env:AGENT_BUS_CALLER_SESSION = [string]$task.sessionId
$env:OPENCODE_CONFIG = $cfgPath

[System.IO.File]::WriteAllText($promptFile, [string]$task.prompt, $utf8)

$cliArgs = @('run', '--standalone', '--format', 'json', '--model', $cfgModel)
if (-not $isReadOnly) { $cliArgs += '--auto' }
if (($mode -eq 'resume') -and (-not [string]::IsNullOrWhiteSpace([string]$task.sessionId))) {
  $cliArgs += @('--session', [string]$task.sessionId)
}
Write-Log ("launch: $cli $($cliArgs -join ' ') (cwd=$taskCwd readOnly=$isReadOnly mode=$mode)")

# ---- 事件状态 ----
$state = @{
  sessionId      = ''
  processedLines = 0
  events         = 0
  lastEventType  = ''
  lastTool       = ''
  lastToolStatus = ''
  toolCount      = 0
  shellCount     = 0
  touched        = @()
  curText        = @()
  lastStepText   = ''
  allText        = @()
  lastText       = ''
  tokensInput    = [long]0
  cacheRead      = [long]0
  cacheWrite     = [long]0
  tokensOutput   = [long]0
  reasoning      = [long]0
  cost           = 0.0
  errors         = @()
  retries        = @()
  lastActivityAt = $startedAt
  lastStepFinishAt = $null
}

function Reset-EventState {
  # v2.10.1：-Final 时清空累计状态并从头全量重扫 stdout.log，杜绝流式游标漂移
  $state.processedLines = 0
  $state.events = 0
  $state.lastEventType = ''
  $state.lastTool = ''
  $state.lastToolStatus = ''
  $state.toolCount = 0
  $state.shellCount = 0
  $state.touched = @()
  $state.curText = @()
  $state.lastStepText = ''
  $state.allText = @()
  $state.lastText = ''
  $state.tokensInput = [long]0
  $state.cacheRead = [long]0
  $state.cacheWrite = [long]0
  $state.tokensOutput = [long]0
  $state.reasoning = [long]0
  $state.cost = 0.0
  $state.errors = @()
  $state.retries = @()
  $state.lastStepFinishAt = $null
  $state.lastActivityAt = $startedAt
  $state.sessionId = ''
}

function Add-OpencodeEvent {
  param($ev)
  if ($null -eq $ev) { return }
  $state.events = [int]$state.events + 1
  $nowIso = (Get-Date).ToString('o')
  $state.lastActivityAt = $nowIso
  if ($ev.PSObject.Properties['sessionID'] -and -not [string]::IsNullOrWhiteSpace([string]$ev.sessionID)) {
    $state.sessionId = [string]$ev.sessionID
  }
  $t = [string]$ev.type
  $state.lastEventType = $t
  switch ($t) {
    'step_start' {
      $state.curText = @()
    }
    'text' {
      $txt = ''
      if ($ev.part -and $ev.part.PSObject.Properties['text']) { $txt = [string]$ev.part.text }
      if (-not [string]::IsNullOrWhiteSpace($txt)) {
        $state.curText += $txt
        $state.allText += $txt
        $state.lastText = $txt
      }
    }
    'tool_use' {
      $tool = ''
      $st = ''
      $inp = $null
      if ($ev.part) {
        if ($ev.part.PSObject.Properties['tool']) { $tool = [string]$ev.part.tool }
        if ($ev.part.PSObject.Properties['state']) {
          $inp = $ev.part.state
          if ($inp -and $inp.PSObject.Properties['status']) { $st = [string]$inp.status }
        }
      }
      $state.lastTool = $tool
      $state.lastToolStatus = $st
      $state.toolCount = [int]$state.toolCount + 1
      $toolLower = $tool.ToLowerInvariant()
      if (@('shell', 'bash', 'execute_command', 'run_command') -contains $toolLower) { $state.shellCount = [int]$state.shellCount + 1 }
      if ((@('write', 'edit', 'patch', 'apply_patch', 'multiedit', 'notebookedit') -contains $toolLower) -and ($st -eq 'completed')) {
        $pathVal = ''
        if ($inp -and $inp.PSObject.Properties['input'] -and $inp.input) {
          if ($inp.input.PSObject.Properties['path']) { $pathVal = [string]$inp.input.path }
          elseif ($inp.input.PSObject.Properties['filePath']) { $pathVal = [string]$inp.input.filePath }
          elseif ($inp.input.PSObject.Properties['file_path']) { $pathVal = [string]$inp.input.file_path }
        }
        if (-not [string]::IsNullOrWhiteSpace($pathVal)) {
          $candPath = if ([System.IO.Path]::IsPathRooted($pathVal)) { $pathVal } else { Join-Path $taskCwd $pathVal }
          $np = Normalize-PathStr $candPath
          if ($state.touched -notcontains $np) { $state.touched += $np }
        }
      }
    }
    'step_finish' {
      if ($ev.part) {
        if ($ev.part.PSObject.Properties['cost'] -and $null -ne $ev.part.cost) { try { $state.cost = [double]$state.cost + [double]$ev.part.cost } catch { } }
        if ($ev.part.PSObject.Properties['tokens'] -and $ev.part.tokens) {
          $tk = $ev.part.tokens
          try { if ($tk.PSObject.Properties['input']) { $state.tokensInput = [long]$state.tokensInput + [long]$tk.input } } catch { }
          try { if ($tk.PSObject.Properties['output']) { $state.tokensOutput = [long]$state.tokensOutput + [long]$tk.output } } catch { }
          try { if ($tk.PSObject.Properties['reasoning']) { $state.reasoning = [long]$state.reasoning + [long]$tk.reasoning } } catch { }
          if ($tk.PSObject.Properties['cache'] -and $tk.cache) {
            try { if ($tk.cache.PSObject.Properties['read']) { $state.cacheRead = [long]$state.cacheRead + [long]$tk.cache.read } } catch { }
            try { if ($tk.cache.PSObject.Properties['write']) { $state.cacheWrite = [long]$state.cacheWrite + [long]$tk.cache.write } } catch { }
          }
        }
      }
      if (@($state.curText).Count -gt 0) {
        $joined = (@($state.curText) -join '')
        if (-not [string]::IsNullOrWhiteSpace($joined)) { $state.lastStepText = $joined }
        $state.curText = @()
      }
      $state.lastStepFinishAt = $nowIso
    }
    'retry' {
      $etype = ''; $emsg = ''; $estatus = $null
      if ($ev.PSObject.Properties['error'] -and $ev.error) {
        if ($ev.error.PSObject.Properties['type']) { $etype = [string]$ev.error.type }
        if ($ev.error.PSObject.Properties['message']) { $emsg = [string]$ev.error.message }
        if ($ev.error.PSObject.Properties['status']) { $estatus = $ev.error.status }
      }
      $state.retries += @{ type = $etype; message = $emsg; status = $estatus; at = $nowIso }
    }
    'error' {
      $etype = ''; $emsg = ''; $estatus = $null
      if ($ev.PSObject.Properties['error'] -and $ev.error) {
        if ($ev.error.PSObject.Properties['type']) { $etype = [string]$ev.error.type }
        if ($ev.error.PSObject.Properties['message']) { $emsg = [string]$ev.error.message }
        if ($ev.error.PSObject.Properties['status']) { $estatus = $ev.error.status }
      }
      $state.errors += @{ type = $etype; message = $emsg; status = $estatus; at = $nowIso }
    }
    default { }
  }
}

function Update-StateFromOutput {
  param([switch]$Final)
  if ($Final) {
    # v2.10.2（P2-6）：先确认 stdout 读取成功且非空，再清空状态从头全量重扫；读取瞬态失败时保留轮询已收集状态
    $readOkFinal = $false
    $txt = Read-TextShared $stdoutLog -ReadOk ([ref]$readOkFinal)
    if (-not $readOkFinal) {
      Write-Log 'final parse: stdout read failed; keeping polled state'
      return
    }
    if ([string]::IsNullOrWhiteSpace($txt)) {
      if ([int]$state.events -eq 0) { Write-Log 'final parse: stdout empty' }
      else { Write-Log 'final parse: stdout empty at final read; keeping polled state' }
      return
    }
    Reset-EventState
  } else {
    $txt = Read-TextShared $stdoutLog
    if ([string]::IsNullOrWhiteSpace($txt)) { return }
  }
  $lines = @($txt -split '\r?\n')
  # v2.10.1（P0-1）：以 \n 结尾的文本 -split 后末尾会多一个空槽；
  # 轮询阶段只能把“确定完整”的行计入 processedLines → 永远取 Max(0, Count-1)。
  $complete = if ($Final) { $lines.Count } else { [math]::Max(0, $lines.Count - 1) }
  for ($i = [int]$state.processedLines; $i -lt $complete; $i++) {
    $line = ([string]$lines[$i]).Trim()
    if (-not $line.StartsWith('{')) { continue }
    try {
      $ev = $line | ConvertFrom-Json
      Add-OpencodeEvent $ev
    } catch { Write-Log ("event parse error line " + $i + ": " + $_.Exception.Message) }
  }
  if ($complete -gt [int]$state.processedLines) { $state.processedLines = $complete }
  if ($Final) {
    $nonEmpty = @($lines | Where-Object { $_.Trim() -ne '' }).Count
    Write-Log ("final parse: chars=" + $txt.Length + " lines=" + $lines.Count + " nonEmpty=" + $nonEmpty + " complete=" + $complete + " events=" + $state.events + " replyChars=" + ((Get-ReplyText).Length))
  }
}

function Get-ReplyText {
  $r = [string]$state.lastStepText
  if ([string]::IsNullOrWhiteSpace($r)) { $r = (@($state.allText) -join '') }
  return $r
}

# ---- 启动 ----
$exitCode = $null
$exitKnown = $false
$exitText = 'unknown'
$proc = $null
$timedOut = $false
try {
  $proc = Start-Process -FilePath $cli -ArgumentList $cliArgs `
    -WorkingDirectory $taskCwd -NoNewWindow -PassThru `
    -RedirectStandardInput $promptFile -RedirectStandardOutput $stdoutLog -RedirectStandardError $stderrLog
  # v2.10.1：Windows PowerShell 5.1 的 Start-Process -PassThru 若未访问过 Handle，进程退出后 $proc.ExitCode 会为空；
  # 启动后立刻取一次 Handle 让进程对象保留句柄，非零退出码才可靠可读（PS 5.1 / PS 7 实测均可）。
  try { $null = $proc.Handle } catch { }
  $deadlineDt = $startTimeObj.AddMinutes($timeoutMinutes)
  $lastBeat = [datetime]::MinValue
  $lastSummary = 'opencode 已启动，等待首个事件…'
  while (-not $proc.WaitForExit(500)) {
    $now = Get-Date
    if ($now -ge $deadlineDt) {
      $timedOut = $true
      try { & taskkill.exe /PID $proc.Id /T /F 2>$null | Out-Null } catch { }
      try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
      Write-Log "killed process tree on timeout pid=$($proc.Id)"
      Start-Sleep -Milliseconds 200
      break
    }
    if ((($now - $lastBeat).TotalSeconds -ge 3)) {
      try { Update-StateFromOutput } catch { }
      $actKind = 'awaiting_model'
      if ($state.lastEventType -eq 'tool_use') {
        $actKind = if ($state.lastToolStatus -eq 'completed' -or $state.lastToolStatus -eq 'error') { 'awaiting_model' } else { 'tool_running' }
      }
      if ($state.lastTool) {
        $lastSummary = ("opencode 运行中：已收 $($state.events) 条事件，最后工具 $($state.lastTool)（$($state.lastToolStatus)）")
      } elseif ($state.lastText) {
        $snip = ([string]$state.lastText -replace '\s+', ' ')
        if ($snip.Length -gt 60) { $snip = $snip.Substring(0, 60) + '…' }
        $lastSummary = ('opencode 运行中：已收 ' + $state.events + ' 条事件；' + $snip)
      } else {
        $lastSummary = ("opencode 运行中：已收 $($state.events) 条事件")
      }
      $sidNow = if ($state.sessionId) { $state.sessionId } elseif ($task.sessionId) { [string]$task.sessionId } else { $null }
      $writeOk = $true
      try {
        Write-Outbox ([ordered]@{
          id = $Id; status = 'running'; phase = 'working'; sessionId = $sidNow
          reply = $null; error = $null; mode = $mode; source = $source
          cwd = $taskCwd; startedAt = $startedAt; finishedAt = $null
          nativeLogPath = $stdoutLog; lastActivityAt = $state.lastActivityAt; lastSummary = $lastSummary
          activityKind = $actKind
          heartbeatAt = $now.ToString('o')
          activity = [ordered]@{
            phase = 'working'; activityKind = $actKind; lastActivityAt = $state.lastActivityAt; lastSummary = $lastSummary
            eventsSeen = [int]$state.events
          }
        })
      } catch { $writeOk = $false }
      if ($writeOk) { $lastBeat = $now }
    }
  }
  if (-not $timedOut) {
    $proc.WaitForExit()
    $exitCode = $proc.ExitCode
    # 只有确实拿到退出码才当作“已知退出码”，避免 PS 5.1 拿不到 ExitCode 时把正常单误判成非零退出
    $exitKnown = ($null -ne $exitCode)
    $exitText = if ($exitKnown) { [string]$exitCode } else { 'unknown' }
    Write-Log "child exit=$exitText known=$exitKnown"
  }
} catch {
  Write-Log "launch failed: $($_.Exception.Message)"
  try { Remove-Item -LiteralPath $cfgPath, $promptFile -Force -ErrorAction SilentlyContinue } catch { }
  Finish-WithError -FailedPhase 'launch' -ErrorMsg $_.Exception.Message -SessionId $null -Mode $mode -Source $source -Cwd $taskCwd
}

# ---- 收尾解析 ----
# 子进程退出后 Start-Process 的重定向输出拷贝还会延迟续写：等到输出流出现“终态事件”再最终解析
# （最后一个非空行是 step_finish 且 reason 不是 tool-calls，或 error 事件；最多等约 12 秒）
if (-not $timedOut) {
  try {
    $probe0 = Read-TextShared $stdoutLog
    if ($exitKnown -and ([int]$exitCode -ne 0) -and [string]::IsNullOrWhiteSpace($probe0)) {
      # v2.10.1（P2）：子进程非零秒退且 stdout 为空，不必干等 12 秒
      Write-Log "child exit=$exitText with empty stdout; skip terminal-event wait"
    } else {
    for ($k = 0; $k -lt 40; $k++) {
      $probe = Read-TextShared $stdoutLog
      $doneStream = $false
      if (-not [string]::IsNullOrWhiteSpace($probe)) {
        $plines = @($probe -split '\r?\n' | Where-Object { $_.Trim() -ne '' })
        if ($plines.Count -gt 0) {
          $lastLine = ([string]$plines[$plines.Count - 1]).Trim()
          if ($lastLine.StartsWith('{') -and $lastLine.EndsWith('}')) {
            try {
              $lev = $lastLine | ConvertFrom-Json
              if ($lev.type -eq 'error') { $doneStream = $true }
              elseif ($lev.type -eq 'step_finish') {
                $rsn = ''
                if ($lev.part -and $lev.part.PSObject.Properties['reason']) { $rsn = [string]$lev.part.reason }
                if ($rsn -ne 'tool-calls') { $doneStream = $true }
              }
            } catch { }
          }
        }
      }
      if ($doneStream) { break }
      Start-Sleep -Milliseconds 300
    }
    }
  } catch { }
}
try { Update-StateFromOutput -Final } catch { }
$finishedAt = (Get-Date).ToString('o')
$replyText = Get-ReplyText
$sidFinal = if ($state.sessionId) { $state.sessionId } elseif ($task.sessionId) { [string]$task.sessionId } else { $null }
if (-not $state.sessionId -and $mode -eq 'resume' -and $task.sessionId) { $sidFinal = [string]$task.sessionId }

$stderrTail = ''
try {
  $sRaw = Read-TextShared $stderrLog
  if (-not [string]::IsNullOrWhiteSpace($sRaw)) {
    $sLines = @($sRaw -split '\r?\n' | Where-Object { $_ -ne '' })
    $sStart = [math]::Max(0, $sLines.Count - 20)
    $stderrTail = (@($sLines[$sStart..($sLines.Count - 1)]) -join ' / ')
  }
} catch { }

# 最后一次错误事件
$lastErrMsg = ''
foreach ($e in @($state.errors)) { if ($e.message) { $lastErrMsg = [string]$e.message } }

$status = 'done'; $failedPhase = $null; $errorMsg = $null; $reply = $replyText
if ($timedOut) {
  if (-not [string]::IsNullOrWhiteSpace($replyText)) {
    $status = 'partial'; $failedPhase = 'timeout'; $reply = $replyText
    $errorMsg = "任务超时（$timeoutMinutes 分钟），已终止进程树；已回传已收集的部分答复"
  } else {
    $status = 'error'; $failedPhase = 'timeout'; $reply = $null
    $errorMsg = "任务超时（$timeoutMinutes 分钟），已终止进程树；未收到任何正文"
  }
} elseif ($lastErrMsg -or ($state.errors.Count -gt 0)) {
  $status = 'error'
  $msgNow = if ($lastErrMsg) { $lastErrMsg } else { ($stderrTail) }
  if (-not $msgNow) { $msgNow = ("opencode 未返回可解析结果（exit=$exitText）") }
  $errorMsg = $msgNow
  # v2.10.1（P1-2）：只有“尚未开工（toolCount=0 且无正文）”且错误明确指向会话不存在时，才允许判定 failedPhase=resume；
  # 删除裸 |not found，避免中途 file/model not found 触发 deliver-one 自动新会话重跑写任务（双跑红线）。
  if ($mode -eq 'resume' -and ($state.toolCount -eq 0) -and [string]::IsNullOrWhiteSpace($replyText) -and ($msgNow -match 'session.*not found|invalid session|No conversation found|会话不存在')) {
    $failedPhase = 'resume'
  } elseif ($state.events -eq 0) { $failedPhase = 'parse' }
  else { $failedPhase = 'run' }
} elseif ($exitKnown -and ([int]$exitCode -ne 0) -and (-not [string]::IsNullOrWhiteSpace($replyText))) {
  # v2.10.1（P2）：子进程非零退出但有部分正文 → 落 partial，不静默标 done
  $status = 'partial'; $failedPhase = 'exit'; $reply = $replyText
  $errorMsg = "opencode 退出码 $exitText（非 0），已回传已收集的部分答复" + $(if ($stderrTail) { '；stderr: ' + $stderrTail } else { '' })
} elseif ($exitKnown -and ([int]$exitCode -ne 0)) {
  $status = 'error'
  $msgNow = if ($stderrTail) { $stderrTail } else { "opencode 未返回可解析结果（exit=$exitText）" }
  $errorMsg = $msgNow
  if ($state.events -eq 0) { $failedPhase = 'parse' } else { $failedPhase = 'run' }
} elseif ([string]::IsNullOrWhiteSpace($replyText)) {
  $status = 'error'; $failedPhase = 'parse'
  $errorMsg = "opencode 未返回可解析的答复文本（exit=$exitText）" + $(if ($stderrTail) { '；stderr: ' + $stderrTail } else { '' })
}

# ---- 审计块 ----
# v2.10.1（P2）：只有真正 429 / rate-limit / overloaded 的 retry 才计入限流
$rlRetries = @($state.retries | Where-Object { ($_.status -eq 429) -or ([string]$_.type -match 'rate-limit|free-limit') -or ([string]$_.message -match '429|rate.?limit|overloaded') })
$rlHit = ($rlRetries.Count -gt 0)
$rlKind = $null; $rlDetail = $null; $rlLastAt = $null
foreach ($r in @($rlRetries)) {
  if ($r.type) { $rlKind = [string]$r.type }
  if ($r.message) {
    $d = ([string]$r.message -replace '\s+', ' ').Trim()
    if ($d.Length -gt 180) { $d = $d.Substring(0, 180) + '…' }
    $rlDetail = $d
  }
  if ($r.at) { $rlLastAt = [string]$r.at }
}
$rlErrCount = 0
foreach ($e in @($state.errors)) {
  $is429 = ($e.status -eq 429) -or ($e.type -match 'rate-limit|free-limit') -or ($e.message -match '429|rate.?limit|overloaded')
  if ($is429) {
    $rlErrCount++
    $rlHit = $true
    if ($e.type) { $rlKind = [string]$e.type }
    if ($e.message) { $d = ([string]$e.message -replace '\s+', ' ').Trim(); if ($d.Length -gt 180) { $d = $d.Substring(0, 180) + '…' }; $rlDetail = $d }
    if ($e.at) { $rlLastAt = [string]$e.at }
  }
}
$totalInput = [long]$state.tokensInput + [long]$state.cacheRead + [long]$state.cacheWrite
$totalOut = [long]$state.tokensOutput
$totalTok = [long]($totalInput + $totalOut)
$auditBlock = [ordered]@{
  deliveryId       = $Id
  model            = $cfgModel
  costUsd          = $(if ($state.cost -gt 0) { [math]::Round([double]$state.cost, 6) } else { $null })
  usageScope       = 'turn'
  usage            = [ordered]@{
    inputTokens          = $totalInput
    cachedInputTokens    = [long]$state.cacheRead
    cacheWriteInputTokens = [long]$state.cacheWrite
    outputTokens         = $totalOut
    reasoningOutputTokens = [long]$state.reasoning
    totalTokens          = $totalTok
  }
  bashCount        = [int]$state.shellCount
  touchedFiles     = @($state.touched)
  readOnly         = $isReadOnly
  writeScope       = $writeScopeStr
  toolCount        = [int]$state.toolCount
  eventsSeen       = [int]$state.events
  rateLimited      = [bool]$rlHit
  rateLimitHits    = [int]($rlRetries.Count + $rlErrCount)
  rateLimitRetries = [int]$rlRetries.Count
  rateLimitKind    = $rlKind
  rateLimitDetail  = $rlDetail
  rateLimitLastAt  = $rlLastAt
}

Write-Outbox ([ordered]@{
  id            = $Id
  status        = $status
  phase         = 'finished'
  failedPhase   = $failedPhase
  sessionId     = $sidFinal
  reply         = $reply
  error         = $errorMsg
  mode          = $mode
  source        = $source
  cwd           = $taskCwd
  nativeLogPath = $stdoutLog
  audit         = $auditBlock
  startedAt     = $startedAt
  finishedAt    = $finishedAt
})

try { Move-Item -LiteralPath $work -Destination (Join-Path $done "$Id.json") -Force } catch { }
Remove-Item -LiteralPath $cfgPath, $promptFile -Force -ErrorAction SilentlyContinue
if ((Test-Path -LiteralPath $stderrLog) -and ((Get-Item -LiteralPath $stderrLog -ErrorAction SilentlyContinue).Length -eq 0)) { Remove-Item -LiteralPath $stderrLog -Force -ErrorAction SilentlyContinue }
} finally {
  # v2.10.1（P2）：临时权限配置与任务正文文件无论正常结束、出错还是 exit 都清理
  try { Remove-Item -LiteralPath $cfgPath, $promptFile -Force -ErrorAction SilentlyContinue } catch { }
}
exit 0
