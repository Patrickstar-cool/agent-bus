# run-claude.ps1 — AGENT-BUS v2 Claude Code 执行器
# 职责：读 ~/.claude/dispatch/inbox/<Id>.json → 跑 claude -p → 提取完整审计信息 → 写 outbox
# 兼容 Windows PowerShell 5.1 与 PowerShell 7。

param(
  [Parameter(Mandatory = $true)][string]$Id,
  [int]$TaskTimeoutMinutes = 90
)

$ErrorActionPreference = 'Stop'
if ($Id -notmatch '^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$') {
  throw "非法消息 id '$Id'：只允许字母、数字、下划线、短横线，长度 1-128，且必须以字母或数字开头"
}
$utf8 = New-Object System.Text.UTF8Encoding($false)

$root       = Join-Path $env:USERPROFILE '.claude\dispatch'
$inbox      = Join-Path $root 'inbox'
$processing = Join-Path $root 'processing'
$done       = Join-Path $root 'done'
$outbox     = Join-Path $root 'outbox'
$logDir     = Join-Path $root 'logs'
foreach ($d in @($inbox, $processing, $done, $outbox, $logDir)) {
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

function Format-LocalTs($Val) {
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

function Invoke-WithClaudeLock([scriptblock]$LockScript) {
  $_lockMutex = New-Object System.Threading.Mutex($false, 'Local\AgentBus_ClaudeSessions')
  $_lockAcq = $false
  try {
    try { $_lockAcq = $_lockMutex.WaitOne(15000) } catch [System.Threading.AbandonedMutexException] { $_lockAcq = $true }
    if (-not $_lockAcq) { throw '获取 Claude 会话账本锁超时' }
    & $LockScript
  } finally {
    if ($_lockAcq) { try { $_lockMutex.ReleaseMutex() } catch { } }
    try { $_lockMutex.Dispose() } catch { }
  }
}

function Find-ClaudeTranscript([string]$sid) {
  if ([string]::IsNullOrWhiteSpace($sid)) { return $null }
  $projRoot = Join-Path $env:USERPROFILE '.claude\projects'
  if (-not (Test-Path -LiteralPath $projRoot)) { return $null }
  foreach ($d in (Get-ChildItem -LiteralPath $projRoot -Directory -ErrorAction SilentlyContinue)) {
    $cand = Join-Path $d.FullName "$sid.jsonl"
    if (Test-Path -LiteralPath $cand) { return $cand }
  }
  return $null
}

# 安全修正 entrypoint 并提取本轮改动的文件与工具调用统计：
# - 逐行 JSON 解析，仅修改顶层 entrypoint 字段（绝不盲替换对话正文），并追加 agentBusOrigin=true 保留溯源标记
# - 顺便扫描本次执行时间窗内的 Write/Edit/MultiEdit/NotebookEdit 工具调用，生成 touchedFiles
# Claude 转录的时间戳有两种写法：
#   旧版：ISO 8601，带 Z 或 +08:00（带时区，直接转 UTC 即可）
#   新版：本地化字符串 "12/08/2026 03:33:15"（UTC 墙钟、**不带时区**）
# 不带时区的一律按 UTC 解释。按本地解释会整体早 8 小时：本轮改动全部落到时间窗外，
# 而旧的 api-request-blob 回放反而被算进来。
function ConvertFrom-TranscriptTimestamp {
  param($Value)
  if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime }
  if ($Value -is [datetime]) {
    if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return [datetime]::SpecifyKind($Value, [System.DateTimeKind]::Utc) }
    return $Value.ToUniversalTime()
  }
  $dt = [datetime]::Parse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture)
  if ($dt.Kind -eq [System.DateTimeKind]::Unspecified) { return [datetime]::SpecifyKind($dt, [System.DateTimeKind]::Utc) }
  return $dt.ToUniversalTime()
}

function Process-TranscriptAndAudit([string]$file, [datetime]$sinceTime) {
  $touched = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
  $bashCount = 0
  $modelSeen = $null
  $rateLimitHits = 0
  $rateLimitKind = $null
  $rateLimitDetail = $null
  $rateLimitLastAt = $null
  if (-not $file -or -not (Test-Path -LiteralPath $file)) {
    return [ordered]@{ touchedFiles = @(); bashCount = 0; model = $null; rateLimited = $false; rateLimitHits = 0; rateLimitKind = $null; rateLimitDetail = $null; rateLimitLastAt = $null }
  }
  try {
    $fi = Get-Item -LiteralPath $file
    $canRewrite = ($fi.Length -le 50MB)
    $lines = [System.IO.File]::ReadAllLines($file, [System.Text.Encoding]::UTF8)
    $outLines = New-Object System.Collections.Generic.List[string]
    $modified = $false

    foreach ($rawLine in $lines) {
      if ([string]::IsNullOrWhiteSpace($rawLine)) {
        if ($canRewrite) { $outLines.Add($rawLine) }
        continue
      }
      $obj = $null
      try { $obj = $rawLine | ConvertFrom-Json } catch { $obj = $null }
      if (-not $obj) {
        if ($canRewrite) { $outLines.Add($rawLine) }
        continue
      }

      # 0. api-request-blob 是同一 assistant 消息的请求回放副本（没有 timestamp）。
      #    旧逻辑把它当“本轮”扫描，导致复用会话里上一轮的 Write/Edit 被算进 touchedFiles。
      if ([string]$obj.type -eq 'api-request-blob') {
        if ($canRewrite) { $outLines.Add($rawLine) }
        continue
      }

      # 1. 安全修改顶层 entrypoint（只动顶层字段，并打 agentBusOrigin 溯源标）
      $epProp = $obj.PSObject.Properties['entrypoint']
      if ($canRewrite -and $epProp -and ($epProp.Value -in @('sdk-cli', 'sdk-ts', 'sdk-py'))) {
        $obj | Add-Member -Force -NotePropertyName entrypoint -NotePropertyValue 'cli'
        $obj | Add-Member -Force -NotePropertyName agentBusOrigin -NotePropertyValue $true
        $outLines.Add(($obj | ConvertTo-Json -Depth 20 -Compress))
        $modified = $true
      } elseif ($canRewrite) {
        $outLines.Add($rawLine)
      }

      # 2. 提取本轮改动文件与模型名（统一转 UTC 比较时间窗 >= sinceTimeUtc - 5s，避免 PS 7 下 UTC DateTime 与 Local DateTime 直接比 Ticks 差 8 小时）
      $inWindow = $true
      $tsProp = $obj.PSObject.Properties['timestamp']
      $lineUtc = $null
      if ($tsProp -and $tsProp.Value) {
        try {
          $lineUtc = ConvertFrom-TranscriptTimestamp $tsProp.Value
          if ($lineUtc -lt $sinceTime.ToUniversalTime().AddSeconds(-5)) { $inWindow = $false }
        } catch { }
      } else {
        # 没有时间戳就无法证明属于本轮：宁可少算（后续标 unverified），也不要把旧改动算成越界
        $inWindow = $false
      }
      if ($inWindow) {
        # v2.9.0：从原生 transcript 识别 429 / rate_limit / overloaded 错误事件（零代理）
        $isApiErr = $false
        $errProp = $obj.PSObject.Properties['isApiErrorMessage']
        if ($errProp -and [bool]$errProp.Value) { $isApiErr = $true }
        $errField = if ($obj.PSObject.Properties['error'] -and $obj.error) { [string]$obj.error } else { '' }
        $subtypeField = if ($obj.PSObject.Properties['subtype'] -and $obj.subtype) { [string]$obj.subtype } else { '' }
        if ($isApiErr -or ($errField -match '(?i)\b429\b|rate[\s_-]?limit|too many requests|overloaded|\b529\b') -or ($subtypeField -match '(?i)api_error|rate_limit|retry')) {
          $probeTxt = $errField
          if ([string]::IsNullOrWhiteSpace($probeTxt) -and $obj.message -and $obj.message.content) {
            if ($obj.message.content -is [string]) { $probeTxt = [string]$obj.message.content }
            else {
              $probeTxt = (@($obj.message.content | ForEach-Object { if ($_ -and $_.text) { [string]$_.text } }) -join ' ')
            }
          }
          if ($probeTxt -match '(?i)\b429\b|rate[\s_-]?limit|too many requests|overloaded_error|\b529\b') {
            $rateLimitHits++
            $rateLimitKind = if ($probeTxt -match '(?i)\b529\b|overloaded') { 'overloaded_529' } else { 'http_429' }
            $dClean = ($probeTxt -replace '\s+', ' ').Trim()
            if ($dClean.Length -gt 180) { $dClean = $dClean.Substring(0, 180) + '…' }
            $rateLimitDetail = $dClean
            if ($lineUtc) { $rateLimitLastAt = $lineUtc.ToLocalTime().ToString('o') }
          }
        }
      }
      if ($inWindow -and $obj.message) {
        if ($obj.message.model) { $modelSeen = [string]$obj.message.model }
        if ($obj.message.content -and ($obj.message.content -is [System.Collections.IEnumerable]) -and -not ($obj.message.content -is [string])) {
          foreach ($part in $obj.message.content) {
            if ($part -and $part.type -eq 'tool_use') {
              $tname = [string]$part.name
              if ($tname -in @('Write', 'Edit', 'MultiEdit', 'NotebookEdit', 'write_file', 'edit_file')) {
                if ($part.input) {
                  foreach ($k in @('file_path', 'path', 'notebook_path')) {
                    $kp = $part.input.PSObject.Properties[$k]
                    if ($kp -and $kp.Value) { [void]$touched.Add([string]$kp.Value) }
                  }
                }
              } elseif ($tname -in @('Bash', 'PowerShell', 'run_command')) {
                $bashCount++
              }
            }
          }
        }
      }
    }

    if ($canRewrite -and $modified) {
      $tmpFix = "$file.$PID.tmpfix"
      [System.IO.File]::WriteAllText($tmpFix, (($outLines.ToArray()) -join "`n") + "`n", $utf8)
      Move-Item -LiteralPath $tmpFix -Destination $file -Force
      Write-Log "entrypoint safely normalized to cli (with agentBusOrigin=true)"
    }
  } catch {
    Write-Log ("transcript audit/fix warning: " + $_.Exception.Message)
  }

  return [ordered]@{
    touchedFiles    = @($touched)
    bashCount       = $bashCount
    model           = $modelSeen
    rateLimited     = ($rateLimitHits -gt 0)
    rateLimitHits   = $rateLimitHits
    rateLimitKind   = $rateLimitKind
    rateLimitDetail = $rateLimitDetail
    rateLimitLastAt = $rateLimitLastAt
  }
}

# v2.6.0 / v2.8.0：运行中轻量读取 transcript 末尾，给总线 running 快照提供“最近活动时间 + 最后一条工具/进度摘要 + 活动类型(activityKind)”。
# 只读最后 256KB、只解析最近 200 条 JSON 行；任何异常都吞掉，绝不影响主流程。
function Get-ClaudeLiveActivity {
  param([string]$file)
  $out = [ordered]@{ lastActivityAt = $null; lastSummary = $null; activityKind = 'awaiting_model'; tailEvents = 0 }
  if ([string]::IsNullOrWhiteSpace($file) -or (-not (Test-Path -LiteralPath $file -PathType Leaf))) { return $out }
  $fs = $null
  try {
    $fi = Get-Item -LiteralPath $file
    $out.lastActivityAt = $fi.LastWriteTime.ToString('o')
    $fs = [System.IO.File]::Open($file, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
    $len = $fs.Length
    $take = [int][math]::Min([long]262144, $len)
    if ($take -le 0) { return $out }
    [void]$fs.Seek(-$take, [System.IO.SeekOrigin]::End)
    $buf = New-Object byte[] $take
    $read = 0
    while ($read -lt $take) {
      $n = $fs.Read($buf, $read, $take - $read)
      if ($n -le 0) { break }
      $read += $n
    }
    $txt = [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
    $lines = @($txt -split "`n")
    if (($take -lt $len) -and ($lines.Count -gt 0)) { $lines = @($lines | Select-Object -Skip 1) }

    # 先按正序扫最近 200 条 JSON 行，准确判断是否有未返回的 tool_use（tool_running）还是已交回模型（awaiting_model）
    $parsed = @()
    $startIdx = [math]::Max(0, $lines.Count - 200)
    $pendingTools = New-Object System.Collections.Generic.HashSet[string]
    $lastRole = ''
    $lastPartType = ''
    for ($j = $startIdx; $j -lt $lines.Count; $j++) {
      $line = ([string]$lines[$j]).Trim()
      if (-not $line.StartsWith('{')) { continue }
      $obj = $null
      try { $obj = $line | ConvertFrom-Json } catch { continue }
      if (-not $obj -or [string]$obj.type -eq 'api-request-blob') { continue }
      $parsed += $obj
      if ($obj.message) {
        if ($obj.message.role) { $lastRole = [string]$obj.message.role }
        $cList = $obj.message.content
        if ($cList -and ($cList -isnot [string])) {
          foreach ($part in @($cList)) {
            if (-not $part) { continue }
            $pt = [string]$part.type
            $lastPartType = $pt
            if ($pt -eq 'tool_use' -and $part.id) {
              [void]$pendingTools.Add([string]$part.id)
            } elseif ($pt -eq 'tool_result' -and $part.tool_use_id) {
              [void]$pendingTools.Remove([string]$part.tool_use_id)
            }
          }
        }
      }
    }
    if ($pendingTools.Count -gt 0) {
      $out.activityKind = 'tool_running'
    } elseif ($lastPartType -eq 'tool_result' -or $lastRole -eq 'user') {
      $out.activityKind = 'awaiting_model'
    } elseif ($lastPartType -eq 'text') {
      $out.activityKind = 'writing_reply'
    } else {
      $out.activityKind = 'awaiting_model'
    }

    $summary = $null
    $count = $parsed.Count
    for ($i = $parsed.Count - 1; $i -ge 0; $i--) {
      $obj = $parsed[$i]
      if (-not $obj -or -not $obj.message) { continue }
      $content = $obj.message.content
      if ($content -and ($content -isnot [string])) {
        foreach ($part in @($content)) {
          if (-not $part) { continue }
          $pt = [string]$part.type
          if ($pt -eq 'tool_use') {
            $tn = [string]$part.name
            $inp = $part.input
            $excerpt = ''
            if ($tn -in @('Bash', 'PowerShell')) {
              $cmd = if ($inp -and $inp.command) { ([string]$inp.command) -replace '\s+', ' ' } else { '' }
              $excerpt = '执行命令：' + $cmd
            } elseif ($tn -in @('Write', 'Edit', 'MultiEdit', 'NotebookEdit')) {
              $fp = ''
              if ($inp) {
                foreach ($k in @('file_path', 'path', 'notebook_path')) {
                  $kp = $inp.PSObject.Properties[$k]
                  if ($kp -and $kp.Value) { $fp = [string]$kp.Value; break }
                }
              }
              $excerpt = '编辑文件：' + [System.IO.Path]::GetFileName($fp)
            } elseif ($tn -eq 'Read') {
              $fp = if ($inp -and $inp.file_path) { [string]$inp.file_path } else { '' }
              $excerpt = '读取文件：' + [System.IO.Path]::GetFileName($fp)
            } elseif ($tn -in @('Glob', 'Grep')) {
              $q = ''
              if ($inp) {
                if ($inp.pattern) { $q = [string]$inp.pattern } elseif ($inp.path) { $q = [string]$inp.path }
              }
              $excerpt = '检索：' + $q
            } elseif ($tn -in @('WebFetch', 'WebSearch')) {
              $q = if ($inp -and $inp.query) { [string]$inp.query } elseif ($inp -and $inp.url) { [string]$inp.url } else { '' }
              $excerpt = '联网检索：' + $q
            } else {
              $excerpt = '调用工具：' + $tn
            }
            if ($excerpt.Length -gt 110) { $excerpt = $excerpt.Substring(0, 110) + '…' }
            $out.lastSummary = $excerpt
            $out.tailEvents = $count
            return $out
          } elseif (($pt -eq 'text') -and $part.text) {
            if (-not $summary) {
              $t = ([string]$part.text) -replace '\s+', ' '
              if ($t.Length -gt 80) { $t = $t.Substring(0, 80) + '…' }
              $summary = '撰写：' + $t
            }
          }
        }
      }
    }
    if ($summary) { $out.lastSummary = $summary }
    $out.tailEvents = $count
  } catch {
  } finally {
    if ($fs) { try { $fs.Dispose() } catch { } }
  }
  return $out
}

$task = $null
$promptFile = Join-Path $processing ".$Id.$PID.prompt.txt"
$stdoutFile = Join-Path $processing ".$Id.$PID.stdout.txt"
$stderrFile = Join-Path $processing ".$Id.$PID.stderr.txt"

trap {
  try { Write-Log "UNHANDLED: $($_.Exception.Message) @ line $($_.InvocationInfo.ScriptLineNumber)" } catch { }
  try {
    Write-Outbox ([ordered]@{
      id = $Id; status = 'error'; phase = 'finished'; failedPhase = 'runner_exception'
      sessionId = $(if ($task) { $task.sessionId } else { $null })
      reply = $null; error = "runner 内部错误：$($_.Exception.Message)"
      mode = $(if ($task) { $task.mode } else { $null })
      source = $(if ($task) { $task.source } else { $null })
      cwd = $(if ($task) { $task.cwd } else { $null })
      startedAt = $startedAt; finishedAt = (Get-Date).ToString('o')
    })
    if (Test-Path -LiteralPath $work) { Move-Item -LiteralPath $work -Destination (Join-Path $done "$Id.json") -Force }
    Remove-Item -LiteralPath $promptFile, $stdoutFile, $stderrFile -Force -ErrorAction SilentlyContinue
  } catch { }
  exit 1
}

$taskRaw = [System.IO.File]::ReadAllText($work, [System.Text.Encoding]::UTF8)
if ($taskRaw.Length -gt 0 -and $taskRaw[0] -eq [char]0xFEFF) { $taskRaw = $taskRaw.Substring(1) }
$task = $taskRaw | ConvertFrom-Json
Write-Log "runner v2 start; cwd=$($task.cwd); mode=$($task.mode); sid=$($task.sessionId)"

# 校验工作目录必须存在
if ([string]::IsNullOrWhiteSpace([string]$task.cwd) -or (-not (Test-Path -LiteralPath ([string]$task.cwd) -PathType Container))) {
  Write-Outbox ([ordered]@{
    id = $Id; status = 'error'; phase = 'finished'; failedPhase = 'workspace'; sessionId = $task.sessionId
    reply = $null; error = "工作目录不存在：$($task.cwd)"; mode = $task.mode; source = $task.source
    cwd = $task.cwd; startedAt = $startedAt; finishedAt = (Get-Date).ToString('o')
  })
  Move-Item -LiteralPath $work -Destination (Join-Path $done "$Id.json") -Force
  exit 1
}

Write-Outbox ([ordered]@{
  id = $Id; status = 'running'; phase = 'starting'; sessionId = $task.sessionId
  reply = $null; error = $null; mode = $task.mode; source = $task.source
  cwd = $task.cwd; startedAt = $startedAt; finishedAt = $null
})

# ---- 定位 claude.exe ----
$claudeExe = $null
$extRoot = Join-Path $env:USERPROFILE '.vscode\extensions'
if (Test-Path -LiteralPath $extRoot) {
  $extDirs = Get-ChildItem -LiteralPath $extRoot -Directory -Filter 'anthropic.claude-code-*' -ErrorAction SilentlyContinue |
             Sort-Object LastWriteTime -Descending
  foreach ($d in $extDirs) {
    $cand = Join-Path $d.FullName 'resources\native-binary\claude.exe'
    if (Test-Path -LiteralPath $cand) { $claudeExe = $cand; break }
  }
}
if (-not $claudeExe) {
  $npmExe = Join-Path $env:APPDATA 'npm\node_modules\@anthropic-ai\claude-code\bin\claude.exe'
  if (Test-Path -LiteralPath $npmExe) { $claudeExe = $npmExe }
}
if (-not $claudeExe) {
  $c = Get-Command claude -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($c) { $claudeExe = $c.Source }
}
Write-Log "claude binary: $claudeExe"
if (-not $claudeExe -or (-not (Test-Path -LiteralPath $claudeExe))) {
  Write-Outbox ([ordered]@{
    id = $Id; status = 'error'; phase = 'finished'; failedPhase = 'binary_missing'; sessionId = $task.sessionId
    reply = $null; error = '找不到 claude 可执行文件'; mode = $task.mode; source = $task.source
    cwd = $task.cwd; startedAt = $startedAt; finishedAt = (Get-Date).ToString('o')
  })
  Move-Item -LiteralPath $work -Destination (Join-Path $done "$Id.json") -Force
  exit 1
}

# ---- 子进程环境：隔离 IDE 挂接 + 注入全链路溯源身份 ----
foreach ($v in @('CLAUDECODE', 'CLAUDE_CODE_ENTRYPOINT', 'CLAUDE_CODE_SSE_PORT', 'CLAUDE_CODE_SSE_PORT_FILE')) {
  Remove-Item "Env:$v" -ErrorAction SilentlyContinue
}
$env:AGENT_BUS_AGENT = 'claude'
$env:AGENT_MSG_FROM  = 'claude'
$busMsgId = if ($task.busMeta -and $task.busMeta.msgId) { [string]$task.busMeta.msgId } else { $Id }
$busRootId = if ($task.busMeta -and $task.busMeta.root) { [string]$task.busMeta.root } else { '' }
$env:AGENT_BUS_MSG_ID = $busMsgId
$env:AGENT_BUS_ROOT   = $busRootId
$env:AGENT_BUS_CALLER_SESSION = [string]$task.sessionId

[System.IO.File]::WriteAllText($promptFile, [string]$task.prompt, $utf8)

$cliArgs = @('-p', '--output-format', 'json', '--dangerously-skip-permissions')
$isReadOnly = ($task.busMeta -and [bool]$task.busMeta.readOnly)
$disallowedTools = @()
if ($isReadOnly) {
  # v2.3.5（F-03）：只读改为「工具白名单」——只给 Read/Glob/Grep。
  # 跑命令(Bash/PowerShell)、写文件(Write/Edit/...)、联网(WebFetch)、子代理(Agent) 与全部 MCP 一律不给。
  # 说明：未使用 --restricted，因为它会忽略 ~/.claude/settings.json；有些环境把网关地址与令牌
  #       配在那个文件里，加上 --restricted 会直接变成 “Not logged in”。
  $cliArgs += @('--tools', 'Read,Glob,Grep', '--strict-mcp-config')
  $disallowedTools = @('Write', 'Edit', 'MultiEdit', 'NotebookEdit', 'Bash', 'PowerShell', 'WebFetch', 'Agent', 'mcp__*')
  Write-Log 'readOnly enforced via --tools Read,Glob,Grep + --strict-mcp-config (whitelist)'
}
if ($task.mode -eq 'resume') { $cliArgs += @('--resume', [string]$task.sessionId) }
else { $cliArgs += @('--session-id', [string]$task.sessionId) }

$exitCode = $null
$proc = $null
$transcriptPath = $null
try {
  Write-Log "launch: $claudeExe $($cliArgs -join ' ')"
  $proc = Start-Process -FilePath $claudeExe -ArgumentList $cliArgs `
    -WorkingDirectory ([string]$task.cwd) -NoNewWindow -PassThru `
    -RedirectStandardInput $promptFile -RedirectStandardOutput $stdoutFile -RedirectStandardError $stderrFile
  $deadlineDt = (Get-Date).AddMinutes($TaskTimeoutMinutes)
  $lastBeat = [datetime]::MinValue
  $lastActivity = $startedAt
  $lastSummary = 'Claude 已启动，等待首个工具/答复事件…'
  # v2.6.0：以 500ms 为片轮询子进程；每约 3 秒写一次 running 快照（sessionId / 原生 transcript / 最近活动 / 最后一条工具摘要）。
  while (-not $proc.WaitForExit(500)) {
    $now = Get-Date
    if ($now -ge $deadlineDt) {
      # 兼容 PS 5.1 / PS 7 的整棵进程树强杀
      try { & taskkill.exe /PID $proc.Id /T /F 2>$null | Out-Null } catch { }
      try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
      Write-Log "killed process tree on timeout pid=$($proc.Id)"
      $finishedAt = (Get-Date).ToString('o')
      Write-Outbox ([ordered]@{
        id = $Id; status = 'error'; phase = 'finished'; failedPhase = 'timeout'; sessionId = $task.sessionId
        reply = $null; error = "任务超时（$TaskTimeoutMinutes 分钟），已终止进程树"; mode = $task.mode; source = $task.source
        cwd = $task.cwd; startedAt = $startedAt; finishedAt = $finishedAt
      })
      Move-Item -LiteralPath $work -Destination (Join-Path $done "$Id.json") -Force
      Remove-Item -LiteralPath $promptFile, $stdoutFile, $stderrFile -Force -ErrorAction SilentlyContinue
      exit 1
    }
    if ((($now - $lastBeat).TotalSeconds -ge 3)) {
      $act = $null
      try {
        if (-not $transcriptPath) { $transcriptPath = Find-ClaudeTranscript ([string]$task.sessionId) }
        if ($transcriptPath) { $act = Get-ClaudeLiveActivity -file $transcriptPath }
      } catch { }
      $actKind = 'awaiting_model'
      if ($act) {
        if ($act.lastActivityAt) { $lastActivity = [string]$act.lastActivityAt }
        if ($act.lastSummary) { $lastSummary = [string]$act.lastSummary }
        if ($act.activityKind) { $actKind = [string]$act.activityKind }
      }
      $writeOk = $true
      try {
        Write-Outbox ([ordered]@{
          id = $Id; status = 'running'; phase = 'working'; sessionId = [string]$task.sessionId
          reply = $null; error = $null; mode = $task.mode; source = $task.source
          cwd = $task.cwd; startedAt = $startedAt; finishedAt = $null
          nativeLogPath = $transcriptPath; lastActivityAt = $lastActivity; lastSummary = $lastSummary
          activityKind = $actKind
          heartbeatAt = $now.ToString('o')
          activity = [ordered]@{
            phase = 'working'; activityKind = $actKind; lastActivityAt = $lastActivity; lastSummary = $lastSummary
            eventsSeen = $(if ($act) { [int]$act.tailEvents } else { 0 })
          }
        })
      } catch { $writeOk = $false }
      if ($writeOk) { $lastBeat = $now }
    }
  }
  $proc.WaitForExit()
  $exitCode = $proc.ExitCode
  Write-Log "child exit=$exitCode"
} catch {
  Write-Log "launch failed: $($_.Exception.Message)"
  $finishedAt = (Get-Date).ToString('o')
  Write-Outbox ([ordered]@{
    id = $Id; status = 'error'; phase = 'finished'; failedPhase = 'launch'; sessionId = $task.sessionId
    reply = $null; error = $_.Exception.Message; mode = $task.mode; source = $task.source
    cwd = $task.cwd; startedAt = $startedAt; finishedAt = $finishedAt
  })
  Move-Item -LiteralPath $work -Destination (Join-Path $done "$Id.json") -Force
  Remove-Item -LiteralPath $promptFile, $stdoutFile, $stderrFile -Force -ErrorAction SilentlyContinue
  exit 1
}

# ---- 解析 stdout 末行 JSON（保留全部审计字段） ----
$result = $null
try {
  if (Test-Path -LiteralPath $stdoutFile) {
    $lines = [System.IO.File]::ReadAllLines($stdoutFile, [System.Text.Encoding]::UTF8)
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
      $line = ([string]$lines[$i]).Trim()
      if (-not $line.StartsWith('{')) { continue }
      try { $result = $line | ConvertFrom-Json; break } catch { }
    }
  }
  Write-Log ("parsed result: " + ($(if ($result) { "ok is_error=$($result.is_error)" } else { 'none' })))
} catch {
  Write-Log "parse failed: $($_.Exception.Message)"
}

$finishedAt = (Get-Date).ToString('o')
$status = 'done'; $reply = $null; $errorMsg = $null; $failedPhase = $null
$costUsd = $null; $durationMs = $null; $numTurns = $null; $usageObj = $null

if ($result) {
  if ($result.session_id) { $task.sessionId = [string]$result.session_id }
  if ($null -ne $result.total_cost_usd) { $costUsd = $result.total_cost_usd }
  elseif ($null -ne $result.cost_usd) { $costUsd = $result.cost_usd }
  if ($null -ne $result.duration_ms) { $durationMs = $result.duration_ms }
  if ($null -ne $result.num_turns) { $numTurns = $result.num_turns }
  if ($result.usage) { $usageObj = $result.usage }

  if ($result.is_error -eq $true) {
    $status = 'error'
    $errorMsg = [string]$result.result
    if ($task.mode -eq 'resume' -and ($errorMsg -match 'No conversation found|session.*not found|could not find session|invalid session')) {
      $failedPhase = 'resume'
    } else {
      $failedPhase = 'run'
    }
  } else {
    $reply = [string]$result.result
  }
} else {
  $status = 'error'
  $errTail = ''
  if (Test-Path -LiteralPath $stderrFile) {
    $errLines = [System.IO.File]::ReadAllLines($stderrFile, [System.Text.Encoding]::UTF8)
    $startIdx = [math]::Max(0, $errLines.Count - 20)
    $slice = @()
    for ($k = $startIdx; $k -lt $errLines.Count; $k++) { $slice += $errLines[$k] }
    $errTail = ($slice -join ' / ')
  }
  $errorMsg = "claude 未返回可解析结果（exit=$exitCode）。stderr: $errTail"
  if ($task.mode -eq 'resume' -and ($errTail -match 'No conversation found|session.*not found|could not find session|invalid session')) {
    $failedPhase = 'resume'
  } else {
    $failedPhase = 'parse'
  }
}

# ---- 定位原生 transcript，安全修正 entrypoint 并提取改动文件与限流信号 ----
$transcriptPath = Find-ClaudeTranscript ([string]$task.sessionId)
$txAudit = Process-TranscriptAndAudit -file $transcriptPath -sinceTime $startTimeObj

$rlHit = [bool]$txAudit.rateLimited
$rlHits = [int]$txAudit.rateLimitHits
$rlKind = $txAudit.rateLimitKind
$rlDetail = $txAudit.rateLimitDetail
$rlLastAt = $txAudit.rateLimitLastAt
$stderrProbe = ''
try {
  if (Test-Path -LiteralPath $stderrFile) {
    $sLines = [System.IO.File]::ReadAllLines($stderrFile, [System.Text.Encoding]::UTF8)
    $sStart = [math]::Max(0, $sLines.Count - 40)
    $sSlice = @()
    for ($sk = $sStart; $sk -lt $sLines.Count; $sk++) { $sSlice += $sLines[$sk] }
    $stderrProbe = ($sSlice -join ' ')
  }
} catch { }
$combinedErrProbe = (($errorMsg + ' ' + $stderrProbe) -replace '\s+', ' ').Trim()
if ((-not $rlHit) -and ($combinedErrProbe -match '(?i)\b429\b|rate[\s_-]?limit|too many requests|overloaded_error|\b529\b')) {
  $rlHit = $true
  $rlHits = 1
  $rlKind = if ($combinedErrProbe -match '(?i)\b529\b|overloaded') { 'overloaded_529' } else { 'http_429' }
  $rlDetail = if ($combinedErrProbe.Length -gt 180) { $combinedErrProbe.Substring(0, 180) + '…' } else { $combinedErrProbe }
  $rlLastAt = $finishedAt
}

$modelResolved = $txAudit.model
if (-not $modelResolved -and $result -and $result.modelUsage) {
  $firstM = $result.modelUsage.PSObject.Properties | Select-Object -First 1
  if ($firstM) { $modelResolved = [string]$firstM.Name }
}
$auditBlock = [ordered]@{
  deliveryId       = $Id
  model            = $modelResolved
  costUsd          = $costUsd
  durationMs       = $durationMs
  numTurns         = $numTurns
  usage            = $usageObj
  bashCount        = $txAudit.bashCount
  touchedFiles     = $txAudit.touchedFiles
  readOnly         = $isReadOnly
  disallowedTools  = $disallowedTools
  rateLimited      = $rlHit
  rateLimitHits    = $rlHits
  rateLimitRetries = 0
  rateLimitKind    = $rlKind
  rateLimitDetail  = $rlDetail
  rateLimitLastAt  = $rlLastAt
}

Write-Outbox ([ordered]@{
  id            = $Id
  status        = $status
  phase         = 'finished'
  failedPhase   = $failedPhase
  sessionId     = [string]$task.sessionId
  reply         = $reply
  error         = $errorMsg
  mode          = $task.mode
  source        = $task.source
  cwd           = $task.cwd
  nativeLogPath = $transcriptPath
  audit         = $auditBlock
  startedAt     = $startedAt
  finishedAt    = $finishedAt
})

# ---- 加锁更新 ~/.claude/dispatch/sessions.json（失败不影响已经成功的 outbox！）----
try {
  Invoke-WithClaudeLock {
    $ledgerPath = Join-Path $root 'sessions.json'
    $sessions = [ordered]@{}
    if (Test-Path -LiteralPath $ledgerPath) {
      try {
        $rawTxt = [System.IO.File]::ReadAllText($ledgerPath, [System.Text.Encoding]::UTF8)
        if ($rawTxt.Length -gt 0 -and $rawTxt[0] -eq [char]0xFEFF) { $rawTxt = $rawTxt.Substring(1) }
        $raw = $rawTxt | ConvertFrom-Json
        if ($raw -and $raw.sessions) {
          foreach ($p in $raw.sessions.PSObject.Properties) { $sessions[$p.Name] = $p.Value }
        }
      } catch { }
    }
    $sidKey = [string]$task.sessionId
    if (-not [string]::IsNullOrWhiteSpace($sidKey)) {
      $prevEntry = if ($sessions.Contains($sidKey)) { $sessions[$sidKey] } else { $null }
      $origCreated = if ($prevEntry -and $prevEntry.createdAt) { Format-LocalTs $prevEntry.createdAt } else { $startedAt }
      $sessions[$sidKey] = [ordered]@{
        taskId        = $Id
        cwd           = $task.cwd
        mode          = $task.mode
        source        = $task.source
        nativeLogPath = $transcriptPath
        createdAt     = $origCreated
        lastUsedAt    = $finishedAt
      }
      $ledgerTmp = Join-Path $root (".sessions.$PID.tmp")
      [System.IO.File]::WriteAllText($ledgerTmp, ([ordered]@{ version = 1; updatedAt = $finishedAt; sessions = $sessions } | ConvertTo-Json -Depth 8), $utf8)
      Move-Item -LiteralPath $ledgerTmp -Destination $ledgerPath -Force
    }
  }
} catch {
  Write-Log ("session ledger update warning: " + $_.Exception.Message)
}

try { Move-Item -LiteralPath $work -Destination (Join-Path $done "$Id.json") -Force } catch { }
Remove-Item -LiteralPath $promptFile, $stdoutFile, $stderrFile -Force -ErrorAction SilentlyContinue
exit 0
