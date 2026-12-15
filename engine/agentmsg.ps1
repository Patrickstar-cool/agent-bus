# agentmsg.ps1 — AGENT-BUS v2 唯一对外入口（DSH / Claude Code / Codex 通用）
#
# 常用命令：
#   send   -From <agent> -To <agent> -Cwd "<目录>" (-Body "文本" | -BodyFile <UTF8文件>)
#          [-Action task|rework|objection|followup] [-Parent <msgId>] [-TaskTag "<标签>"]
#          [-WriteScope "<允许写范围>"] [-ReadOnly] [-NewSession] [-NewRoot] [-WaitSeconds 90] [-NoWait]
#   sessions [-For <agent>] [-TaskTag "<标签>"] [-IncludeLegacy]
#          查看任务级会话账本（每个任务挂的 sessionId、已跑批次、是否该交接）
#   wait   -Id <msgId> [-Seconds 180]
#   result -Id <msgId>
#   progress -Id <msgId> -Status working|waiting|blocked|done [-Reason approval|answer|decision|tool|external|split|other] [-Comment "一句话"]
#   trace  -Id <msgId或rootId>
#   audit  [-Days 7] [-OutDir "<报告输出目录>"]
#   doctor
#   status
#   inbox  [-For <agent>] [-Limit 10]
#   pause | resume | whoami | help
#
# 会话隔离（v2.2.0）：会话键 = 发件人->收件人@规范目录#<taskScope>。
#   taskScope 优先取 -TaskTag（同一任务可跨天复用）；没写则取消息链 root。
#   不同任务绝不共用会话；rework/objection/followup 共享父消息 root；-NewSession 仍强制新开。
#
# 兼容 Windows PowerShell 5.1 与 PowerShell 7。

param(
  [Parameter(Position = 0)]
  [ValidateSet('send', 'wait', 'result', 'progress', 'inbox', 'status', 'trace', 'audit', 'doctor', 'version', 'pause', 'resume', 'whoami', 'help', 'sessions', 'lead')]
  [string]$Command = 'status',

  [string]$From,
  [string]$To,
  [string]$Body,
  [string]$BodyFile,
  [string]$Parent,
  [string]$Root,
  [string]$Type = 'task',
  [ValidateSet('task', 'rework', 'objection', 'followup', 'amend')]
  [string]$Action = 'task',
  [string]$Cwd,
  [string]$TaskTag,
  [string]$WriteScope,
  [int]$TimeoutMinutes = 0,
  [string]$Pool,
  [string]$Target,
  [string[]]$InputFiles = @(),
  [string[]]$DenyPaths = @(),
  [string]$Agent,
  [string]$LeadReason,
  [string]$DecisionRef,
  [string]$By,
  [string]$CallerSession,
  [int]$MaxDepth = 0,
  [int]$WaitSeconds = 90,
  [string]$Id,
  [string]$For,
  [int]$Seconds = 180,
  [int]$Limit = 10,
  [int]$Days = 7,
  [string]$OutDir,
  [ValidateSet('working', 'waiting', 'blocked', 'done')]
  [string]$Status,
  [ValidateSet('approval', 'answer', 'decision', 'tool', 'external', 'split', 'other')]
  [string]$Reason,
  [string]$Comment,
  [switch]$NoWait,
  [switch]$NewSession,
  [switch]$NewRoot,
  [switch]$IncludeLegacy,
  [switch]$ReadOnly,
  [switch]$Blind,
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib.ps1')

function Write-Result($Obj) {
  $Obj | ConvertTo-Json -Depth 12
}

function Show-Help {
  @'
AGENT-BUS v2 用法
  send    -From <dsh|claude|codex> -To <...> -Cwd "<目标目录>" (-Body "文本" | -BodyFile <UTF8文件>)
          [-Action task|rework|objection|followup|amend] [-Parent <msgId>] [-TaskTag "<标签>"]
          [-WriteScope "<允许写目录>"] [-ReadOnly] [-TimeoutMinutes 90] [-WaitSeconds 90] [-NoWait] [-NewSession] [-NewRoot]
          [-DryRun]  只预演不派单：报给谁、多少字、复用哪个会话、预计几轮、任务书缺哪几项
          amend = 只投递“新增要求的差分”，收件方只做局部修订，不重读原文（最省 token 的追问方式）
          [-Pool "<池名>"] [-Target "<目录>"]  自动在正文最前面写【池】声明，避免标题占首行被拒
          [-Blind -InputFiles "<文件1>;<文件2>" [-DenyPaths "<禁读1>;<禁读2>"]]  盲判：强制只读 + 输入哈希 + 禁读清单
          TaskTag = 任务身份：同一任务跨天复用时写同一个标签；不写则用消息链 root 区分任务
          TimeoutMinutes = 本轮执行时限（分钟，1..240）；不写按收件方默认 codex/claude 90、dsh 30。
                           到时限前留出收尾窗口（10%，最少 60 秒），总线会要求执行方立即交卷；超时记 partial 并回传 touchedFiles
  lead    -TaskTag "<标签>" -Agent <dsh|claude|codex> -LeadReason "<谁/何时/为什么换主导>" [-DecisionRef "<决策记录>"] [-By <agent>]
          登记/更换任务主导；send 时非主导发 task 会在返回里带 leadMismatchWarning（只警告不拦）
  sessions [-For <agent>] [-TaskTag "<标签>"] [-IncludeLegacy]
          查看任务级会话账本（每个任务挂的 sessionId、已跑批次、是否该交接）
  wait    -Id <msgId> [-Seconds 180]
  result  -Id <msgId>
  progress -Id <msgId> -Status working|waiting|blocked|done
           [-Reason approval|answer|decision|tool|external|split|other] [-Comment "一句话"]
           接单 Agent 自报进度；看板显示最新一条与时间线（60 秒 1 条、单任务 50 条）
  trace   -Id <msgId或rootId>     查看整条调用链、返工轮次、原生日志路径与改动文件
  audit   [-Days 7] [-OutDir "<目录>"]  生成多 Agent 协作审计摘要（指定 OutDir 输出 Markdown 报告）
  doctor                         全链路体检（守护/自启/三端通道/会话健康/日志占用）
  version                        输出总线单一事实源版本号（取自 lib.ps1）
  status                         快速看守护心跳、队列积压与最近 5 条
  inbox   [-For <agent>] [-Limit 10]   查看发给某 Agent 的最近已完成回包
  pause | resume | whoami
'@
}

function Resolve-AgentIdentity {
  $envLocked = $env:AGENT_BUS_AGENT
  $a = $From
  if (-not $a) { $a = $envLocked }
  if (-not $a) { $a = $env:AGENT_MSG_FROM }
  if (-not $a) {
    if ($env:CLAUDECODE -or $env:CLAUDE_CODE_ENTRYPOINT) { $a = 'claude' }
    elseif ($env:CODEX_THREAD_ID -or $env:CODEX_SANDBOX -or $env:CODEX_HOME) { $a = 'codex' }
  }
  if (-not $a) {
    throw '无法判断发送方身份。请显式加 -From dsh|claude|codex'
  }
  if ($script:Agents -notcontains $a) { throw "未知身份 '$a'（当前配置只允许 $script:AgentsHint）" }
  if ($envLocked -and ($script:Agents -contains $envLocked) -and ($a -ne $envLocked)) {
    throw "身份伪造拦截：当前进程由总线以 '$envLocked' 身份拉起，禁止冒用 -From '$a'"
  }
  return $a
}

function Resolve-CallerSession {
  if (-not [string]::IsNullOrWhiteSpace($CallerSession)) { return $CallerSession.Trim() }
  foreach ($v in @($env:AGENT_BUS_CALLER_SESSION, $env:CODEX_THREAD_ID, $env:CLAUDE_SESSION_ID, $env:DSH_SESSION_ID, $env:AGENT_BUS_MSG_ID)) {
    if (-not [string]::IsNullOrWhiteSpace($v)) { return $v.Trim() }
  }
  return ''
}

function Try-WakeDaemon {
  # 尝试通过计划任务唤醒看门狗；它会在心跳卡死时先受控重启旧守护。
  try {
    $null = & schtasks.exe /Run /TN 'AGENT-BUS-Daemon' 2>$null
    if ($LASTEXITCODE -eq 0) {
      for ($i = 0; $i -lt 24; $i++) {
        Start-Sleep -Milliseconds 500
        $h = Get-DaemonHealth
        if ($h.alive -and $h.healthy) { return $true }
      }
    }
  } catch { }
  return $false
}

# ============ send ============
# -DryRun（v2.4.0）：只看不派 —— 报给谁、带多少字、会不会复用会话、预计几轮、任务书缺什么。
function Get-SendDryRunPreview {
  param($Req, [string]$GuardError, $Brief)
  $cwd = Normalize-BusPath ([string]$Req.cwd)
  $scope = Get-SessionTaskScope ([string]$Req.taskTag) ([string]$Req.root)
  $sKey = Get-SessionKey ([string]$Req.from) ([string]$Req.to) $cwd $scope
  $prev = if ([string]$Req.session -ne 'new') { Get-ReusableSession $sKey } else { $null }
  $queued = Get-QueuedSessionCount $sKey
  $envelope = New-EnvelopeText -Req $Req -SessionKey $sKey
  $bodyChars = ([string]$Req.body).Length

  $mergeCandidates = @()
  if (@('followup', 'amend') -contains ([string]$Req.action)) {
    $inbox = Join-Bus 'queue\inbox'
    if (Test-Path -LiteralPath $inbox) {
      foreach ($f in (Get-ChildItem -LiteralPath $inbox -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        $r = Read-JsonFile $f.FullName
        if (-not $r) { continue }
        if (@('followup', 'amend') -notcontains ([string]$r.action)) { continue }
        if ([string]$r.root -ne [string]$Req.root) { continue }
        $mergeCandidates += [string]$r.id
      }
    }
  }

  $preview = [ordered]@{
    dryRun             = $true
    note               = '预演结果：没有写入队列、没有派单、没有占用单号'
    wouldDeliver       = (-not [bool]$GuardError)
    guardError         = $(if ($GuardError) { $GuardError } else { $null })
    to                 = [string]$Req.to
    cwd                = $cwd
    action             = [string]$Req.action
    taskTag            = [string]$Req.taskTag
    sessionKey         = $sKey
    sessionMode        = [string]$Req.session
    willReuseSession   = [bool]$prev
    reuseSessionId     = $(if ($prev) { [string]$prev.sessionId } else { $null })
    reuseTurnCount     = $(if ($prev) { [int]$prev.turnCount } else { $null })
    queuedSameSession  = $queued
    estimatedTurns     = (1 + $queued)
    bodyChars          = $bodyChars
    envelopeChars      = $envelope.Length
    totalChars         = ($bodyChars + $envelope.Length)
    timeoutMinutes     = (Resolve-TaskTimeout -Req $Req)
    readOnly           = [bool]$Req.readOnly
    writeScope         = [string]$Req.writeScope
    mergeableInQueue   = @($mergeCandidates)
    mergeWindowMinutes = $script:FollowupMergeMinutes
    brief              = $Brief
  }
  $hints = @()
  if ($GuardError) { $hints += '按现状发会被拒单（见 guardError），先改再发。' }
  if ($queued -gt 0) { $hints += ("目标会话现有 $queued 条在队/在跑，本条发出去会排在后面（预计第 " + (1 + $queued) + " 轮）。") }
  if ($mergeCandidates.Count -gt 0) { $hints += ("队里已有同链补丁 " + $mergeCandidates.Count + " 条，本条会与它们合并成一轮。") }
  if ($Brief -and $Brief.incomplete) { $hints += [string]$Brief.hint }
  if ($hints.Count -gt 0) { $preview.hint = ($hints -join ' ') }
  return $preview
}

function Invoke-Send {
  Ensure-BusDirs -InboxOnly

  $fromAgent = Resolve-AgentIdentity
  if (-not $To) { throw "缺少 -To（当前配置：$script:AgentsHint）" }
  if ($script:Agents -notcontains $To) { throw "未知接收方 '$To'（当前配置只允许 $script:AgentsHint）" }
  if ($fromAgent -eq $To) { throw "不能发给自己（from=$fromAgent to=$To）" }
  if ($TimeoutMinutes -ne 0 -and ($TimeoutMinutes -lt 1 -or $TimeoutMinutes -gt $script:MaxTimeoutMinutes)) {
    throw "TimeoutMinutes 非法（$TimeoutMinutes）：只允许 1..$($script:MaxTimeoutMinutes) 分钟；不写则按收件方默认（codex/claude 90、dsh 30）"
  }

  if ([string]::IsNullOrWhiteSpace($Cwd)) {
    throw ('缺少 -Cwd "<目标目录>"：v2 协议禁止静默继承当前目录（防串池）。请显式传入规范路径，例如 "' + $script:WorkPoolDir + '"（全部池目录见 bus.config.json）。')
  }
  $normCwd = Normalize-BusPath $Cwd

  if ($BodyFile) {
    if (-not (Test-Path -LiteralPath $BodyFile)) { throw "BodyFile 不存在：$BodyFile" }
    $Body = Read-TextBomless $BodyFile
  }
  if ([string]::IsNullOrWhiteSpace($Body)) { throw '正文为空（用 -Body 或 -BodyFile）' }

  # -Pool / -Target：自动生成/替换正文首行池声明（v2.3.0，避免标题占首行被拒）
  if ($Pool -or $Target) {
    $effTarget = if ($Target) { Normalize-BusPath $Target } else { $normCwd }
    if (-not $effTarget) { throw '使用 -Pool/-Target 时目标目录不能为空' }
    $effPool = if ($Pool) { $Pool.Trim() } else { Resolve-PoolName $effTarget }
    $decl = ('【池】{0}｜目标目录 {1}' -f $effPool, $effTarget)
    $bodyLines = $Body -split "`r?`n", 2
    if ($bodyLines.Count -gt 1 -and $bodyLines[0] -match '^\s*【池】') {
      $Body = $decl + "`r`n" + $bodyLines[1]
    } else {
      $Body = $decl + "`r`n`r`n" + $Body
    }
  }

  # -Blind：强制只读 + 输入文件哈希 + 禁读清单（v2.3.0）
  $isReadOnly = [bool]$ReadOnly -or [bool]$Blind
  if ($Blind -and $WriteScope) { throw '盲判任务不能指定 -WriteScope；-Blind 已强制只读' }

  $blindInputs = @()
  $denyList = @()
  if ($Blind) {
    if (@($InputFiles).Count -eq 0) { throw '盲判任务必须用 -InputFiles 记录输入文件（含 SHA256）' }
    foreach ($f in @($InputFiles)) {
      foreach ($one in ([string]$f -split '[;；]')) {
        if ([string]::IsNullOrWhiteSpace($one)) { continue }
        $full = if ([IO.Path]::IsPathRooted($one.Trim())) { [IO.Path]::GetFullPath($one.Trim()) } else { [IO.Path]::GetFullPath((Join-Path $normCwd $one.Trim())) }
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { throw "盲判输入文件不存在：$full" }
        $blindInputs += [ordered]@{
          path      = $full
          sha256    = (Get-FileHash -LiteralPath $full -Algorithm SHA256).Hash
          sizeBytes = (Get-Item -LiteralPath $full).Length
        }
      }
    }
    foreach ($d in @($DenyPaths)) {
      foreach ($one in ([string]$d -split '[;；]')) {
        if (-not [string]::IsNullOrWhiteSpace($one)) { $denyList += $one.Trim() }
      }
    }
  }

  # 自动继承父消息上下文（防止总线拉起的子 Agent 忘记带 -Parent 断链）
  $effectiveParent = $Parent
  $autoInheritedParent = $false
  if ([string]::IsNullOrWhiteSpace($effectiveParent) -and (-not $NewRoot) -and (-not [string]::IsNullOrWhiteSpace($env:AGENT_BUS_MSG_ID))) {
    $effectiveParent = $env:AGENT_BUS_MSG_ID.Trim()
    $autoInheritedParent = $true
  }

  # ---- 链路推导：root / depth / hop / maxDepth ----
  $rootId = $null; $depth = 1; $hop = @($fromAgent); $effMax = 2
  $effTaskTag = $TaskTag
  if (-not [string]::IsNullOrWhiteSpace($effectiveParent)) {
    $prec = Get-MsgRecord $effectiveParent
    if (-not $prec) { throw "找不到父消息 '$effectiveParent'（可能 id 写错，或那条消息不是本总线发的）" }
    $rootId = [string]$prec.root
    if ([string]::IsNullOrWhiteSpace($effTaskTag) -and $prec.taskTag) {
      $effTaskTag = [string]$prec.taskTag
    }
    $effMax = if ($prec.maxDepth) { [int]$prec.maxDepth } else { 2 }
    if ($Action -eq 'task') {
      # 向下游转发新任务：depth + 1
      $depth = [int]$prec.depth + 1
      $hop = @()
      if ($prec.hop) { $hop = @(@($prec.hop) | ForEach-Object { [string]$_ }) }
      if ($prec.to -and ($hop -notcontains [string]$prec.to)) { $hop += [string]$prec.to }
      if ($hop -notcontains $fromAgent) { $hop += $fromAgent }
    } else {
      # rework / objection / followup：属于同一任务闭环交互，保持原 depth
      $depth = [int]$prec.depth
      $hop = @()
      if ($prec.hop) { $hop = @(@($prec.hop) | ForEach-Object { [string]$_ }) }
      if ($hop -notcontains $fromAgent) { $hop += $fromAgent }
    }
  } else {
    if ($Action -ne 'task') {
      throw "动作 '$Action' 必须指定 -Parent <msgId> 以关联原任务"
    }
    if ($Root) { $rootId = $Root } else { $rootId = New-MsgId }
    if ($MaxDepth -gt 0) { $effMax = $MaxDepth }
    elseif ($env:AGENT_MSG_MAXDEPTH) { $effMax = [int]$env:AGENT_MSG_MAXDEPTH }
    else { $effMax = 2 }
  }
  if ($effMax -gt $script:MaxDepthCap) { $effMax = $script:MaxDepthCap }

  # ---- 任务级会话范围（v2.2.0）：TaskTag 优先，否则用本条链的 root ----
  $taskScope = Get-SessionTaskScope $effTaskTag $rootId

  # ---- 主导登记检查（v2.3.0）：非主导发 task 只警告、不拦 ----
  $leadWarning = $null
  if ($Action -eq 'task' -and -not [string]::IsNullOrWhiteSpace($effTaskTag)) {
    $leadEntry = Get-TaskLead -TaskTag $effTaskTag
    if ($leadEntry -and $leadEntry.lead -and ([string]$leadEntry.lead -ne $fromAgent)) {
      $leadWarning = ('非主导派单：任务「{0}」登记的主导是 {1}，本条 task 由 {2} 发出；如已换主导，请先跑 lead 命令更新登记，并让新主导用 -NewSession 首发' -f $effTaskTag, [string]$leadEntry.lead, $fromAgent)
    }
  }

  $msgId = New-MsgId
  $callerSid = Resolve-CallerSession
  $declaredDir = Get-BodyDeclaredDir $Body
  $autoDeclared = [string]::IsNullOrWhiteSpace($declaredDir)

  $req = [ordered]@{
    id                     = $msgId
    from                   = $fromAgent
    to                     = $To
    type                   = $Type
    action                 = $Action
    root                   = $rootId
    parent                 = $effectiveParent
    depth                  = $depth
    maxDepth               = $effMax
    hop                    = @($hop)
    cwd                    = $normCwd
    autoDeclared           = $autoDeclared
    poolDeclarationMissing = $autoDeclared
    taskTag                = $effTaskTag
    taskScope              = $taskScope
    writeScope             = $WriteScope
    readOnly               = $isReadOnly
    pool                   = $Pool
    target                 = $Target
    blind                  = [bool]$Blind
    blindInputs            = @($blindInputs)
    denyPaths              = @($denyList)
    leadWarning            = $leadWarning
    callerSession          = $callerSid
    session                = $(if ($NewSession) { 'new' } else { 'reuse' })
    timeoutMinutes         = $(if ($TimeoutMinutes -ge 1) { $TimeoutMinutes } else { $null })
    body                   = $Body
    created                = (Get-Date).ToString('o')
    status                 = 'pending'
  }

  # ---- 任务书完整性（v2.4.0）：只记录、不拦单 ----
  $brief = Get-BriefAssessment -Req $req -WriteScope $WriteScope -ReadOnly -TimeoutMinutes $TimeoutMinutes
  $req['brief'] = $brief
  $req['incompleteBrief'] = [bool]$brief.incomplete

  # ---- 软校验（只读校验，早报错）----
  $err = Test-MsgGuard $req
  if ($DryRun) { return (Write-Result (Get-SendDryRunPreview -Req $req -GuardError $err -Brief $brief)) }
  if ($err) { throw $err }

  # ---- 检查守护健康（进程死掉或心跳不健康时，先让计划任务/watchdog 自恢复一次）----
  $dh = Get-DaemonHealth
  if (-not $dh.alive -or -not $dh.healthy) {
    $woke = Try-WakeDaemon
    $dh = Get-DaemonHealth
  }

  # ---- 唯一写盘：只落 queue\inbox\<msgId>.json（bus-daemon 接手后统一写 msgs 与 ledger）----
  Write-JsonAtomic (Join-BusIdPath 'queue\inbox' $msgId '.json') $req

  # 预查复用会话健康状态（任务级键，v2.2.0）
  $sKey = Get-SessionKey $fromAgent $To $normCwd $taskScope
  $prevSess = if (-not $NewSession) { Get-ReusableSession $sKey } else { $null }
  $preWarn = $null
  if ($prevSess -and $prevSess.turnCount -and ([int]$prevSess.turnCount -ge $script:SessionWarnTurn)) {
    $preWarn = "注意：同一任务（$taskScope）的复用会话已连续执行 $($prevSess.turnCount) 批；按 65–70% 交接规矩，建议本轮结束后用 -NewSession 换新，换前先留三样（做到哪 / 下一步 / 踩过哪些坑）"
  }

  $summary = [ordered]@{
    msgId                  = $msgId
    from                   = $fromAgent
    to                     = $To
    type                   = $Type
    action                 = $Action
    root                   = $rootId
    parent                 = $effectiveParent
    autoInheritedParent    = $autoInheritedParent
    depth                  = $depth
    maxDepth               = $effMax
    cwd                    = $normCwd
    autoDeclared           = $autoDeclared
    poolDeclarationMissing = $autoDeclared
    taskTag                = $effTaskTag
    taskScope              = $taskScope
    pool                   = $Pool
    target                 = $Target
    readOnly               = $isReadOnly
    blind                  = [bool]$Blind
    blindInputCount        = @($blindInputs).Count
    denyPathCount          = @($denyList).Count
    leadMismatchWarning    = $leadWarning
    sessionKey             = $sKey
    session                = $(if ($NewSession) { 'new' } else { 'reuse' })
    timeoutMinutes         = (Resolve-TaskTimeout -Req $req)
    briefScore             = [int]$brief.score
    incompleteBrief        = [bool]$brief.incomplete
    briefMissing           = @($brief.missing)
    brief                  = $brief
    daemonAlive            = $dh.alive
    status                 = 'queued'
  }
  if ($preWarn) { $summary.sessionHealthWarning = $preWarn }
  if ($brief -and $brief.incomplete) { $summary.briefWarning = [string]$brief.hint }
  if ($autoDeclared) {
    $summary.poolWarning = "注意：正文首行未声明「【池】…｜目标目录 <路径>」，v2.0.2 已自动补齐【自动补声明】并记入审计（后续切换硬拒后将直接拒单）。"
  }

  if (-not $dh.alive) {
    $summary.hint = "警告：消息已入队，但总线守护进程当前未运行！请先运行 install-daemon.ps1 或启动计划任务 AGENT-BUS-Daemon；启动后消息会自动被接走。"
    return (Write-Result $summary)
  }

  if ($NoWait) {
    $summary.hint = "已投递。取结果：agentmsg.ps1 result -Id $msgId ；追踪链路：agentmsg.ps1 trace -Id $msgId"
    return (Write-Result $summary)
  }

  # ---- 等结果 ----
  $outPath = Join-BusIdPath 'queue\outbox' $msgId '.json'
  $inboxPath = Join-BusIdPath 'queue\inbox' $msgId '.json'
  $deadline = (Get-Date).AddSeconds([math]::Max(5, $WaitSeconds))
  $startWait = Get-Date
  $lastHealthCheck = $startWait
  $last = $null
  while ((Get-Date) -lt $deadline) {
    $r = Read-JsonFile $outPath
    if ($r) {
      $last = $r
      if ([string]$r.status -ne 'running') { break }
    } elseif (((Get-Date).Subtract($lastHealthCheck).TotalSeconds -ge 12) -and (Test-Path -LiteralPath $inboxPath)) {
      # 每 12 秒检查一次仍在 inbox 的消息：区分同会话排队还是守护意外掉线（避免高频查 WMI）
      $lastHealthCheck = Get-Date
      $dh2 = Get-DaemonHealth
      if (-not $dh2.alive) {
        $summary.daemonAlive = $false
        $summary.hint = '等待中止：总线守护进程已停止运行，消息滞留在 queue\inbox。请重启守护进程后用 wait/result 复查。'
        return (Write-Result $summary)
      }
    }
    Start-Sleep -Milliseconds 700
  }

  if ($last) {
    $last | Add-Member -Force -NotePropertyName msgId -NotePropertyValue $msgId
    return (Write-Result $last)
  }

  $summary.status = $(if (Test-Path -LiteralPath $inboxPath) { 'queued' } else { 'running' })
  $summary.hint = "等待超时（仍为 $($summary.status)，可能同会话排队或长任务运行中）。稍后：agentmsg.ps1 wait -Id $msgId -Seconds 180"
  return (Write-Result $summary)
}

# ============ lead ============
function Invoke-Lead {
  if ([string]::IsNullOrWhiteSpace($TaskTag)) { throw '缺少 -TaskTag "<标签>"' }
  if ([string]::IsNullOrWhiteSpace($Agent)) { throw '缺少 -Agent <dsh|claude|codex>' }
  $leadAgent = $Agent.Trim().ToLowerInvariant()
  if ($script:Agents -notcontains $leadAgent) { throw "未知 Agent '$leadAgent'（当前配置只允许 $script:AgentsHint）" }
  if ([string]::IsNullOrWhiteSpace($LeadReason)) { throw '缺少 -LeadReason（写清谁/何时/为什么换主导）' }
  $by = $By
  if (-not $by) { $by = if ($env:AGENT_BUS_AGENT) { $env:AGENT_BUS_AGENT } elseif ($env:AGENT_MSG_FROM) { $env:AGENT_MSG_FROM } else { 'unknown' } }

  $res = Set-TaskLead -TaskTag $TaskTag -LeadAgent $leadAgent -LeadReason $LeadReason -DecisionRef $DecisionRef -By $by
  return (Write-Result $res)
}

# ============ wait / result ============
function Invoke-Wait {
  if (-not $Id) { throw '缺少 -Id' }
  Assert-SafeBusId $Id '消息标识' | Out-Null
  $outPath = Join-BusIdPath 'queue\outbox' $Id '.json'
  $deadline = (Get-Date).AddSeconds([math]::Max(3, $Seconds))
  $last = $null
  while ((Get-Date) -lt $deadline) {
    $r = Read-JsonFile $outPath
    if ($r) {
      $last = $r
      if ([string]$r.status -ne 'running') { break }
    }
    Start-Sleep -Milliseconds 700
  }
  if ($last) {
    $last | Add-Member -Force -NotePropertyName msgId -NotePropertyValue $Id
    return (Write-Result $last)
  }
  $dh = Get-DaemonHealth
  return (Write-Result ([ordered]@{
    msgId = $Id; status = 'pending'; daemonAlive = $dh.alive
    hint = $(if ($dh.alive) { '还没结果；可能排队或执行中，稍后用 result 再看' } else { '总线守护未运行，请先拉起守护进程' })
  }))
}

function Invoke-Result {
  if (-not $Id) { throw '缺少 -Id' }
  Assert-SafeBusId $Id '消息标识' | Out-Null
  $r = Read-JsonFile (Join-BusIdPath 'queue\outbox' $Id '.json')
  if (-not $r) {
    $st = if (Test-Path -LiteralPath (Join-BusIdPath 'queue\processing' $Id '.json')) { 'running' }
          elseif (Test-Path -LiteralPath (Join-BusIdPath 'queue\inbox' $Id '.json')) { 'queued' }
          else { 'pending' }
    return (Write-Result ([ordered]@{ msgId = $Id; status = $st; hint = '还没有最终结果文件' }))
  }
  $r | Add-Member -Force -NotePropertyName msgId -NotePropertyValue $Id
  return (Write-Result $r)
}

# ============ inbox（查看已完成的回包历史） ============
# ============ progress（P0-2 进度自报） ============
function Invoke-Progress {
  if ([string]::IsNullOrWhiteSpace($Id)) { throw '缺少 -Id' }
  Assert-SafeBusId $Id '消息标识' | Out-Null
  if ([string]::IsNullOrWhiteSpace($Status)) { throw '缺少 -Status（working / waiting / blocked / done）' }

  $rec = Get-MsgRecord $Id
  if (-not $rec) { throw "找不到消息 $Id" }

  # 身份：优先环境变量，其次 -From + 消息收件人核对（先验身份，再看状态，避免冒用者探测消息）
  $fromAgent = Resolve-AgentIdentity
  $envMsg = $env:AGENT_BUS_MSG_ID
  if (-not [string]::IsNullOrWhiteSpace($envMsg) -and $envMsg -ne $Id) {
    throw "身份校验失败：当前进程属于消息 $envMsg，与 -Id $Id 不一致"
  }
  $toAgent = [string]$rec.to
  if (-not [string]::IsNullOrWhiteSpace($toAgent) -and $toAgent -ne $fromAgent) {
    throw "身份校验失败：消息 $Id 是发给 $toAgent 的，不是 $fromAgent"
  }

  # 只有 running 才允许报进度；done/failed 后一律拒绝
  $out = Read-JsonFile (Join-BusIdPath 'queue\outbox' $Id '.json')
  $outStatus = if ($out) { [string]$out.status } else { '' }
  if ($outStatus -eq 'done' -or $outStatus -eq 'failed') {
    throw "拒绝：消息已 $outStatus，本轮已结束，不能再报进度"
  }
  $running = ($outStatus -eq 'running') -or (Test-Path -LiteralPath (Join-BusIdPath 'queue\processing' $Id '.json'))
  if (-not $running) {
    if (Test-Path -LiteralPath (Join-BusIdPath 'queue\inbox' $Id '.json')) {
      throw '拒绝：消息还在排队（queue\inbox），尚未开始执行'
    }
    throw '拒绝：消息当前不是 running，不能报进度'
  }

  $reasonOut = $null
  if ($Status -eq 'waiting' -or $Status -eq 'blocked') {
    $reasonOut = if ([string]::IsNullOrWhiteSpace($Reason)) { 'other' } else { $Reason }
  } elseif (-not [string]::IsNullOrWhiteSpace($Reason)) {
    $reasonOut = $Reason
  }

  $commentOut = ''
  if (-not [string]::IsNullOrWhiteSpace($Comment)) {
    $commentOut = ([regex]::Replace($Comment, '[\r\n]+', ' ')).Trim()
    if ($commentOut.Length -gt 200) { $commentOut = $commentOut.Substring(0, 200) }
  }

  # 限流：同一消息 60 秒 1 条、单任务最多 50 条
  $p = Join-BusIdPath 'state\progress' $Id '.jsonl'
  $entries = @()
  if (Test-Path -LiteralPath $p) {
    foreach ($line in ((Read-TextBomless $p) -split "`n")) {
      $t = $line.Trim()
      if (-not $t) { continue }
      try { $entries += ($t | ConvertFrom-Json) } catch { }
    }
  }
  if ($entries.Count -ge 50) { throw '拒绝：该消息已报满 50 条进度（防刷屏）' }
  if ($entries.Count -gt 0) {
    $lastTs = ConvertTo-BusDateTime $entries[$entries.Count - 1].ts
    if ($lastTs) {
      $gap = ((Get-Date) - $lastTs).TotalSeconds
      if ($gap -lt 60) {
        $wait = [int][math]::Ceiling(60 - $gap)
        throw "拒绝：同一消息 60 秒最多 1 条，请 ${wait} 秒后再报"
      }
    }
  }

  $entry = [ordered]@{
    ts      = (Format-BusTimestamp (Get-Date))
    agent   = $fromAgent
    status  = $Status
    reason  = $reasonOut
    comment = $commentOut
  }
  $written = Add-ProgressEntry -Id $Id -Entry $entry
  if (-not $written) { throw '写进度文件失败（重试 6 次仍失败）' }

  return (Write-Result ([ordered]@{
    ok      = $true
    id      = $Id
    status  = $Status
    reason  = $reasonOut
    comment = $commentOut
    count   = ($entries.Count + 1)
    path    = $p
  }))
}

function Invoke-Inbox {
  $target = $For
  if (-not $target) { $target = $From }
  $items = @()
  $dir = Join-Bus 'queue\outbox'
  $files = Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue |
           Sort-Object LastWriteTime -Descending | Select-Object -First 200
  foreach ($f in $files) {
    $r = Read-JsonFile $f.FullName
    if (-not $r) { continue }
    if ($target -and [string]$r.to -ne $target) { continue }
    $items += [ordered]@{
      msgId      = [string]$r.id
      from       = [string]$r.from
      to         = [string]$r.to
      action     = $(if ($r.action) { [string]$r.action } else { 'task' })
      status     = [string]$r.status
      type       = [string]$r.type
      cwd        = [string]$r.cwd
      sessionId  = [string]$r.sessionId
      finishedAt = (Format-BusTimestamp $r.finishedAt)
      replyHead  = (Get-ReplyHead ([string]$r.reply))
    }
    if ($items.Count -ge $Limit) { break }
  }
  return (Write-Result $items)
}

function Get-ReplyHead {
  param([string]$Text)
  if (-not $Text) { return '' }
  $t = $Text -replace "`r?`n", ' '
  if ($t.Length -gt 80) { return $t.Substring(0, 80) + '…' }
  return $t
}

# ============ trace（端到端全链路溯源） ============
function Invoke-Trace {
  if (-not $Id) { throw '缺少 -Id（可传任意 msgId 或 rootId）' }
  Assert-SafeBusId $Id '消息标识或 rootId' | Out-Null
  $rootId = $Id
  $seed = Get-MsgRecord $Id
  if ($seed -and $seed.root) { $rootId = [string]$seed.root }
  Assert-SafeBusId $rootId 'root' | Out-Null

  $rootState = Read-JsonFile (Join-BusIdPath 'state\roots' $rootId '.json')
  $allMsgs = Get-ChildItem -LiteralPath (Join-Bus 'state\msgs') -Filter '*.json' -File -ErrorAction SilentlyContinue
  $chain = @()
  foreach ($mf in $allMsgs) {
    $m = Read-JsonFile $mf.FullName
    if (-not $m) { continue }
    $msgId = [string]$m.id
    if (-not (Test-SafeBusId $msgId)) { continue }
    if (([string]$m.root -ne $rootId) -and ($msgId -ne $Id)) { continue }
    $o = Read-JsonFile (Join-BusIdPath 'queue\outbox' $msgId '.json')
    $touched = @()
    $usage = $null
    $costUsd = $null
    $model = $null
    if ($o -and $o.audit) {
      if ($o.audit.touchedFiles) { $touched = @($o.audit.touchedFiles) }
      if ($o.audit.usage)   { $usage = $o.audit.usage }
      if ($o.audit.costUsd) { $costUsd = $o.audit.costUsd }
      if ($o.audit.model)   { $model = $o.audit.model }
    }
    $nativeLog = if ($o -and $o.nativeLogPath) { [string]$o.nativeLogPath } elseif ($m.nativeLogPath) { [string]$m.nativeLogPath } else { $null }
    if (-not $nativeLog -and [string]$m.to -eq 'codex') {
      $th = Read-JsonFile (Join-BusIdPath 'codex\threads' $msgId '.json')
      if ($th -and $th.rolloutPath) { $nativeLog = ([string]$th.rolloutPath) -replace '^\\\\\?\\', '' }
    }
    $chain += [ordered]@{
      msgId           = $msgId
      parent          = [string]$m.parent
      from            = [string]$m.from
      to              = [string]$m.to
      action          = $(if ($m.action) { [string]$m.action } else { 'task' })
      depth           = [int]$m.depth
      reworkRound     = $(if ($m.reworkRound) { [int]$m.reworkRound } else { 0 })
      cwd             = [string]$m.cwd
      taskTag         = [string]$m.taskTag
      callerSession   = [string]$m.callerSession
      sessionId       = $(if ($o -and $o.sessionId) { [string]$o.sessionId } else { [string]$m.sessionId })
      reusedSession   = $(if ($o) { $o.reusedSession } else { $null })
      status          = $(if ($o) { [string]$o.status } else { [string]$m.status })
      failedPhase     = $(if ($o) { $o.failedPhase } else { $null })
      created         = (Format-BusTimestamp $m.created)
      finishedAt      = $(if ($o) { Format-BusTimestamp $o.finishedAt } else { Format-BusTimestamp $m.finishedAt })
      durationSeconds = $(if ($o -and $null -ne $o.durationSeconds) { $o.durationSeconds } else { $null })
      model           = $model
      costUsd         = $costUsd
      usage           = $usage
      nativeLogPath          = $nativeLog
      touchedFiles           = $touched
      autoDeclared           = $(if ($o -and $null -ne $o.autoDeclared) { [bool]$o.autoDeclared } elseif ($null -ne $m.autoDeclared) { [bool]$m.autoDeclared } else { $false })
      writeViolation         = $(if ($o -and $null -ne $o.writeViolation) { [bool]$o.writeViolation } else { $false })
      violation              = $(if ($o) { $o.violation } else { $null })
      writeVerification      = $(if ($o) { $o.writeVerification } else { $null })
      warning                = $(if ($o) { $o.warning } else { $null })
      bodyHead               = (Get-ReplyHead ([string]$m.body))
      replyHead       = $(if ($o) { Get-ReplyHead ([string]$o.reply) } else { '' })
      error           = $(if ($o) { $o.error } else { $m.error })
    }
  }
  $chain = @($chain | Sort-Object { $_.created })
  return (Write-Result ([ordered]@{
    queryId   = $Id
    root      = $rootId
    rootState = $rootState
    count     = $chain.Count
    chain     = $chain
  }))
}

# ============ audit（多 Agent 协作审计报表） ============
function Invoke-Audit {
  $cut = (Get-Date).AddDays(-1 * [math]::Max(1, $Days))
  $msgFiles = Get-ChildItem -LiteralPath (Join-Bus 'state\msgs') -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object Name

  $total = 0; $doneCnt = 0; $errCnt = 0; $otherCnt = 0
  $poolMissingCnt = 0
  $writeViolations = @()
  $byDir = [ordered]@{}
  $byAction = [ordered]@{}
  $durList = @()
  $failures = @()
  $touchedAll = @()
  $rows = @()

  foreach ($mf in $msgFiles) {
    $m = Read-JsonFile $mf.FullName
    if (-not $m) { continue }
    $ts = $null
    try { if ($m.created) { $ts = ConvertTo-BusDateTime $m.created } } catch { }
    if ($ts -and $ts -lt $cut) { continue }

    $o = Read-JsonFile (Join-Bus ("queue\outbox\$($m.id).json"))
    $st = if ($o) { [string]$o.status } else { [string]$m.status }
    $act = if ($m.action) { [string]$m.action } else { 'task' }
    $dirKey = "$($m.from)->$($m.to)"

    $total++
    if ($st -eq 'done') { $doneCnt++ } elseif ($st -in @('error', 'rejected', 'interrupted')) { $errCnt++ } else { $otherCnt++ }
    $byDir[$dirKey] = $(if ($byDir.Contains($dirKey)) { [int]$byDir[$dirKey] + 1 } else { 1 })
    $byAction[$act] = $(if ($byAction.Contains($act)) { [int]$byAction[$act] + 1 } else { 1 })

    $dur = $null
    if ($o -and $null -ne $o.durationSeconds) {
      $dur = [double]$o.durationSeconds
    } elseif ($o -and $o.startedAt -and $o.finishedAt) {
      try { $dur = [math]::Round(((ConvertTo-BusDateTime $o.finishedAt) - (ConvertTo-BusDateTime $o.startedAt)).TotalSeconds, 1) } catch { }
    }
    if ($null -ne $dur) { $durList += $dur }

    $createdIso = Format-BusTimestamp $m.created
    if (($o -and [bool]$o.poolDeclarationMissing) -or ([bool]$m.poolDeclarationMissing)) { $poolMissingCnt++ }
    if ($o -and [bool]$o.writeViolation) {
      $writeViolations += [ordered]@{
        msgId     = [string]$m.id
        dir       = $dirKey
        violation = [string]$o.violation
        warning   = ([string]$o.warning -replace "`r?`n", ' ')
        created   = $createdIso
      }
    }
    $touched = @()
    if ($o -and $o.audit -and $o.audit.touchedFiles) { $touched = @($o.audit.touchedFiles) }
    foreach ($tf in $touched) {
      $touchedAll += [ordered]@{ msgId = [string]$m.id; agent = [string]$m.to; file = [string]$tf; ts = $createdIso }
    }

    if ($st -ne 'done') {
      $errRaw = if ($o -and $o.error) { [string]$o.error } else { [string]$m.error }
      $failures += [ordered]@{
        msgId = [string]$m.id; dir = $dirKey; status = $st
        error = ($errRaw -replace "`r?`n", ' ')
        created = $createdIso
      }
    }

    $rows += [ordered]@{
      msgId   = [string]$m.id
      ts      = $createdIso
      dir     = $dirKey
      action  = $act
      status  = $st
      durSec  = $dur
      cwd     = [string]$m.cwd
      taskTag = [string]$m.taskTag
      sid     = $(if ($o -and $o.sessionId) { [string]$o.sessionId } else { '' })
      reused  = $(if ($o) { $o.reusedSession } else { $null })
      touched = $touched.Count
    }
  }

  # 会话健康度
  $reg = Read-SessionRegistry
  $sessHealth = @()
  foreach ($k in $reg.sessions.Keys) {
    $v = $reg.sessions[$k]
    $tc = if ($v.turnCount) { [int]$v.turnCount } else { 1 }
    $sessHealth += [ordered]@{
      sessionKey = $k
      sessionId  = [string]$v.sessionId
      turnCount  = $tc
      warn       = ($tc -ge $script:SessionWarnTurn)
      updatedAt  = (Format-BusTimestamp $v.updatedAt)
    }
  }

  $avgDur = if ($durList.Count -gt 0) { [math]::Round(($durList | Measure-Object -Average).Average, 1) } else { 0 }
  $maxDur = if ($durList.Count -gt 0) { [math]::Round(($durList | Measure-Object -Maximum).Maximum, 1) } else { 0 }

  $reportPath = $null
  if (-not [string]::IsNullOrWhiteSpace($OutDir)) {
    if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null }
    $reportPath = Join-Path $OutDir ('audit-' + (Get-Date -Format 'yyyy-MM-dd_HHmm') + '.md')
    $md = New-Object System.Collections.Generic.List[string]
    $md.Add("# AGENT-BUS 协作溯源审计报告")
    $md.Add("")
    $md.Add("- 生成时间：$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')")
    $md.Add("- 统计窗口：最近 $Days 天")
    $md.Add("- 总计消息：**$total** 条（成功 **$doneCnt** / 失败或中断 **$errCnt** / 进行中 **$otherCnt**）")
    $md.Add("- 耗时统计：平均 **${avgDur}s** / 最长 **${maxDur}s**")
    $md.Add("- 合规审计：首行缺池声明（自动补声明）**$poolMissingCnt** 条｜写域违规 **$($writeViolations.Count)** 条")
    $md.Add("")
    $md.Add("## 一、按方向与动作分布")
    $md.Add("")
    $md.Add("| 方向 | 次数 |")
    $md.Add("|---|---|")
    foreach ($k in $byDir.Keys) { $md.Add("| $k | $($byDir[$k]) |") }
    $md.Add("")
    $md.Add("## 二、复用会话健康度（按任务记账；>=3 批建议按 65–70% 交接）")
    $md.Add("")
    $md.Add("| 会话键 | sessionId | 累计批次 | 建议 | 最近活跃 |")
    $md.Add("|---|---|---|---|---|")
    foreach ($sh in $sessHealth) {
      $flag = if ($sh.warn) { '⚠️ 建议按 65–70% 交接' } else { '✅ 正常' }
      $md.Add("| ``$($sh.sessionKey)`` | ``$($sh.sessionId)`` | $($sh.turnCount) | $flag | $($sh.updatedAt) |")
    }
    $md.Add("")
    $md.Add("## 三、消息明细（按时间）")
    $md.Add("")
    $md.Add("| msgId | 方向 | 动作 | 状态 | 耗时(s) | 改动文件数 | 目录 |")
    $md.Add("|---|---|---|---|---|---|---|")
    foreach ($row in $rows) {
      $md.Add("| ``$($row.msgId)`` | $($row.dir) | $($row.action) | $($row.status) | $($row.durSec) | $($row.touched) | $($row.cwd) |")
    }
    if ($touchedAll.Count -gt 0) {
      $md.Add("")
      $md.Add("## 四、文件变更归因清单")
      $md.Add("")
      $md.Add("| 时间 | 执行 Agent | msgId | 文件路径 |")
      $md.Add("|---|---|---|---|")
      foreach ($tf in $touchedAll) {
        $md.Add("| $($tf.ts) | $($tf.agent) | ``$($tf.msgId)`` | ``$($tf.file)`` |")
      }
    }
    if ($failures.Count -gt 0) {
      $md.Add("")
      $md.Add("## 五、失败与异常记录")
      $md.Add("")
      foreach ($fl in $failures) {
        $md.Add("- ``$($fl.msgId)`` ($($fl.dir), $($fl.status)): $($fl.error)")
      }
    }
    if ($writeViolations.Count -gt 0) {
      $md.Add("")
      $md.Add("## 六、写域 / 只读违规记录")
      $md.Add("")
      foreach ($wv in $writeViolations) {
        $md.Add("- ``$($wv.msgId)`` ($($wv.dir), $($wv.violation)): $($wv.warning)")
      }
    }
    Write-TextAtomic $reportPath ($md -join "`r`n")
  }

  return (Write-Result ([ordered]@{
    days                      = $Days
    total                     = $total
    done                      = $doneCnt
    failed                    = $errCnt
    inProgress                = $otherCnt
    avgSeconds                = $avgDur
    maxSeconds                = $maxDur
    poolDeclarationMissing    = $poolMissingCnt
    writeViolationCount       = $writeViolations.Count
    writeViolations           = $writeViolations
    byDirection               = $byDir
    byAction      = $byAction
    sessionHealth = $sessHealth
    touchedFiles  = $touchedAll
    failures      = $failures
    reportPath    = $reportPath
  }))
}

# ============ sessions（任务级会话账本查询，v2.2.0） ============
function New-SessionRow {
  param([string]$Key, $Entry, [bool]$Legacy = $false)
  $agents = Get-SessionKeyAgents $Key
  $tc = 1
  try { if ($Entry.turnCount) { $tc = [int]$Entry.turnCount } } catch { $tc = 1 }
  return [ordered]@{
    sessionKey      = $Key
    from            = [string]$agents[0]
    to              = [string]$agents[1]
    cwd             = [string]$Entry.cwd
    taskScope       = $(if ($Entry.taskScope) { [string]$Entry.taskScope } else { '' })
    sessionId       = [string]$Entry.sessionId
    turnCount       = $tc
    totalReplyChars = $(if ($Entry.totalReplyChars) { [int]$Entry.totalReplyChars } else { 0 })
    createdAt       = (Format-BusTimestamp $Entry.createdAt)
    updatedAt       = (Format-BusTimestamp $Entry.updatedAt)
    health          = $(if ($tc -ge $script:SessionWarnTurn) { 'warn' } else { 'ok' })
    legacy          = $Legacy
  }
}

function Invoke-Sessions {
  $reg = Read-SessionRegistry
  $agentFilter = $For
  $tagFilter = $TaskTag
  $active = @()
  foreach ($k in $reg.sessions.Keys) {
    $row = New-SessionRow $k $reg.sessions[$k] $false
    if ($agentFilter -and ($row.from -ne $agentFilter) -and ($row.to -ne $agentFilter)) { continue }
    if ($tagFilter -and ($row.taskScope -notlike ('*' + $tagFilter + '*'))) { continue }
    $active += $row
  }
  $legacy = @()
  if ($IncludeLegacy) {
    foreach ($k in $reg.legacySessions.Keys) {
      $row = New-SessionRow $k $reg.legacySessions[$k] $true
      if ($agentFilter -and ($row.from -ne $agentFilter) -and ($row.to -ne $agentFilter)) { continue }
      $legacy += $row
    }
  }
  $active = @($active | Sort-Object { $_.updatedAt } -Descending)
  $legacy = @($legacy | Sort-Object { $_.updatedAt } -Descending)
  return (Write-Result ([ordered]@{
    version       = $script:BusVersion
    schemaVersion = $reg.version
    generatedAt   = (Get-Date).ToString('o')
    taskRule      = '会话键=from->to@cwd#<taskScope>；taskScope 优先 TaskTag，否则 root；-NewSession 强制新开'
    handoffRule   = '被派单侧到 65–70% 主动 -NewSession；换前留三样（做到哪 / 下一步 / 踩过哪些坑）；由人类主导的会话是否换新由他决定'
    activeCount   = $active.Count
    active        = $active
    legacyCount   = $reg.legacySessions.Count
    legacyNote    = '旧目录级键仅用于追溯，不再参与复用（v2.2.0 一次性换新）'
    legacy        = $(if ($IncludeLegacy) { $legacy } else { $null })
  }))
}

# ============ doctor（全链路健康体检） ============
function Invoke-Doctor {
  $dh = Get-DaemonHealth
  $paused = Test-Pause
  $coreIntegrity = Get-CoreStateIntegrity

  # 检查计划任务 & 启动文件夹
  $taskInstalled = $false
  $taskState = 'missing'
  try {
    $t = Get-ScheduledTask -TaskName 'AGENT-BUS-Daemon' -ErrorAction SilentlyContinue
    if ($t) { $taskInstalled = $true; $taskState = [string]$t.State }
  } catch { }
  $startup = [Environment]::GetFolderPath('Startup')
  $vbsStartup = Join-Path $startup 'AGENT-BUS-Daemon.vbs'
  $startupInstalled = Test-Path -LiteralPath $vbsStartup

  # 检查 DSH 桌面端是否运行
  $dshProcs = @(Get-Process -Name 'DeepSeek Harness' -ErrorAction SilentlyContinue)
  $dshRunning = ($dshProcs.Count -gt 0)

  # 检查 Claude / Codex 可执行文件
  $claudeExe = $null
  $codexExe = $null
  $extRoot = Join-Path $env:USERPROFILE '.vscode\extensions'
  if (Test-Path -LiteralPath $extRoot) {
    $cd = Get-ChildItem -LiteralPath $extRoot -Directory -Filter 'anthropic.claude-code-*' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
    foreach ($d in $cd) {
      $cand = Join-Path $d.FullName 'resources\native-binary\claude.exe'
      if (Test-Path -LiteralPath $cand) { $claudeExe = $cand; break }
    }
    $xd = Get-ChildItem -LiteralPath $extRoot -Directory -Filter 'openai.chatgpt-*' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
    foreach ($d in $xd) {
      $cand = Join-Path $d.FullName 'bin\windows-x86_64\codex.exe'
      if (Test-Path -LiteralPath $cand) { $codexExe = $cand; break }
    }
  }
  if (-not $codexExe) {
    $c = Get-Command codex -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($c) { $codexExe = $c.Source }
  }

  # 检查 Codex runner（P0-1：doctor 不能只看 codex.exe，还要看 Python 与 appserver 是否可启动）
  $codexRunner = [ordered]@{
    scriptPath = $null
    python     = $null
    launcher   = $null
    ok         = $false
    error      = $null
  }
  $runnerScript = Join-Path $script:BinDir 'run-codex.ps1'
  $appserverScript = Join-Path $script:BinDir 'run-codex-appserver.py'
  if (Test-Path -LiteralPath $runnerScript) { $codexRunner.scriptPath = $runnerScript }
  if (-not (Test-Path -LiteralPath $runnerScript)) {
    $codexRunner.error = '缺少 run-codex.ps1'
  } elseif (-not (Test-Path -LiteralPath $appserverScript)) {
    $codexRunner.error = '缺少 run-codex-appserver.py'
  } else {
    $pythonExe = $null
    $pythonArgs = @()
    $pythonCmd = Get-Command python.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $pythonCmd) { $pythonCmd = Get-Command python -ErrorAction SilentlyContinue | Select-Object -First 1 }
    if ($pythonCmd) {
      $pythonExe = $pythonCmd.Source
      $codexRunner.launcher = 'python'
    } else {
      $pyCmd = Get-Command py.exe -ErrorAction SilentlyContinue | Select-Object -First 1
      if (-not $pyCmd) { $pyCmd = Get-Command py -ErrorAction SilentlyContinue | Select-Object -First 1 }
      if ($pyCmd) {
        $pythonExe = $pyCmd.Source
        $pythonArgs = @('-3')
        $codexRunner.launcher = 'py -3'
      }
    }
    if (-not $pythonExe) {
      $codexRunner.error = '找不到 Python 解释器（python.exe / python / py.exe 均不可用）'
    } else {
      $codexRunner.python = $pythonExe
      try {
        & $pythonExe @pythonArgs $appserverScript '--help' 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) {
          $codexRunner.error = "appserver --help 退出码 $LASTEXITCODE"
        } else {
          $codexRunner.ok = $true
        }
      } catch {
        $codexRunner.error = $_.Exception.Message
      }
    }
  }

  # 检查队列积压；失败单同时取明细（P1-1：失败队列至少 WARN，并列出失败单）
  $failedItems = @(Get-FailedQueueItems -FailedDir (Join-Bus 'queue\failed') -OutboxDir (Join-Bus 'queue\outbox'))

  # 检查看板计划任务与健康文件（P1-1：看板异常不再假绿）
  $dashTaskInstalled = $false
  $dashTaskState = 'missing'
  $dashLastResult = $null
  $dashLastRunTime = $null
  try {
    $dt = Get-ScheduledTask -TaskName $script:DashboardTaskName -ErrorAction SilentlyContinue
    if ($dt) {
      $dashTaskInstalled = $true
      $dashTaskState = [string]$dt.State
      $dti = Get-ScheduledTaskInfo -TaskName $script:DashboardTaskName -ErrorAction SilentlyContinue
      if ($dti) {
        $dashLastResult = $dti.LastTaskResult
        if ($dti.LastRunTime -and $dti.LastRunTime -gt [datetime]'2000-01-01') {
          $dashLastRunTime = $dti.LastRunTime.ToString('o')
        }
      }
    }
  } catch { }
  if ($script:HubRoot) {
    $dashHealthFile = Join-Path $script:HubRoot '_inbox\dashboard-health.json'
    $dashHealth = Get-DashboardHealthFileStatus -Path $dashHealthFile -MaxAgeSeconds $script:DashboardHealthMaxAgeSec
    $dashProblems = @(Get-DoctorDashboardAssessment -TaskInstalled $dashTaskInstalled -TaskState $dashTaskState -LastTaskResult $dashLastResult -HealthStatus $dashHealth)
  } else {
    # 没有配置 hubDir：说明这个安装没装看板/档案目录，看板相关检查整体跳过，避免新装用户一开 doctor 就吃警告
    $dashHealthFile = ''
    $dashHealth = Get-DashboardHealthFileStatus -Path '' -MaxAgeSeconds $script:DashboardHealthMaxAgeSec
    $dashProblems = @()
  }

  $qCounts = [ordered]@{
    busInbox        = @(Get-ChildItem -LiteralPath (Join-Bus 'queue\inbox') -Filter '*.json' -File -ErrorAction SilentlyContinue).Count
    busProcessing   = @(Get-ChildItem -LiteralPath (Join-Bus 'queue\processing') -Filter '*.json' -File -ErrorAction SilentlyContinue).Count
    busFailed       = $failedItems.Count
    dshInbox        = @(Get-ChildItem -LiteralPath (Join-Path $env:USERPROFILE '.dsh\dispatch\inbox') -Filter '*.json' -File -ErrorAction SilentlyContinue).Count
    claudeInbox     = @(Get-ChildItem -LiteralPath (Join-Path $env:USERPROFILE '.claude\dispatch\inbox') -Filter '*.json' -File -ErrorAction SilentlyContinue).Count
    codexInbox      = @(Get-ChildItem -LiteralPath (Join-Bus 'codex\inbox') -Filter '*.json' -File -ErrorAction SilentlyContinue).Count
  }

  # 检查旧直连通道是否已收口
  $legacySkillsPresent = @()
  foreach ($ls in @('dsh-dispatch', 'claude-dispatch')) {
    if (Test-Path -LiteralPath (Join-Path $env:USERPROFILE (".claude\skills\$ls\SKILL.md"))) {
      $legacySkillsPresent += $ls
    }
  }

  # 检查磁盘占用
  $busFiles = @(Get-ChildItem -LiteralPath $script:BusRoot -Recurse -File -ErrorAction SilentlyContinue)
  $busSizeMB = if ($busFiles.Count -gt 0) { [math]::Round((($busFiles | Measure-Object Length -Sum).Sum / 1MB), 2) } else { 0 }

  # 会话健康度预警（v2.2.0：按任务记账，>=3 批提示按 65–70% 交接）
  $reg = Read-SessionRegistry -AllowCorrupt
  $staleSessions = @()
  foreach ($k in $reg.sessions.Keys) {
    $v = $reg.sessions[$k]
    if ($v.turnCount -and [int]$v.turnCount -ge $script:SessionWarnTurn) {
      $label = if ($v.taskScope) { [string]$v.taskScope } else { $k }
      $staleSessions += "$label（$($v.turnCount) 批）"
    }
  }

  $issues = @()
  $warns = @()
  if (-not $dh.alive) { $issues += '总线守护进程未运行（需运行 install-daemon.ps1 拉起）' }
  elseif (-not $dh.healthy) { $issues += ('守护进程存活但心跳不健康：' + $(if ($dh.healthReason) { $dh.healthReason } else { '原因未知' })) }
  elseif ([string]$dh.version -ne $script:BusVersion) { $issues += ("守护版本 $($dh.version) 与当前总线 $($script:BusVersion) 不一致，需让 watchdog 重启守护") }
  if (-not $coreIntegrity.ok) { $issues += ('核心状态 JSON 损坏（已拒绝写入，需人工修复或恢复备份）：' + ($coreIntegrity.problems -join '；')) }
  if (-not $taskInstalled -and -not $startupInstalled) { $issues += '缺少开机自启与保活机制' }
  # 只检查配置里启用的 Agent：只装 Claude 的人不该因为没装 Codex 而吃 ERROR
  if (($script:Agents -contains 'claude') -and (-not $claudeExe)) { $issues += '未找到 claude.exe（配置里启用了 claude）' }
  if (($script:Agents -contains 'codex') -and (-not $codexExe)) { $issues += '未找到 codex.exe（配置里启用了 codex）' }
  if (($script:Agents -contains 'codex') -and (-not $codexRunner.ok)) { $issues += ('Codex runner 不可用：' + $codexRunner.error) }
  if ($paused)         { $warns += '总线当前处于 PAUSE 暂停状态' }
  if (($script:Agents -contains 'dsh') -and (-not $dshRunning)) { $warns += 'DSH 桌面端未运行（发给 DSH 的消息会排队等待）' }
  if ($legacySkillsPresent.Count -gt 0) { $warns += ('检测到旧直连 Skill 仍在活跃目录：' + ($legacySkillsPresent -join ', ')) }
  if ($staleSessions.Count -gt 0) { $warns += ('以下任务复用会话已满 3 批，建议按 65–70% 交接（换前留三样；新任务会自动新开会话）：' + ($staleSessions -join '；')) }
  if ($busSizeMB -gt 100) { $warns += ".agent-bus 目录已占 ${busSizeMB} MB，建议归档清理历史日志" }
  if ($failedItems.Count -gt 0) {
    $failedDesc = ($failedItems | ForEach-Object { '{0}（{1}）' -f $_.id, $_.reason }) -join '；'
    $warns += ("失败队列有 {0} 条失败单：{1}" -f $failedItems.Count, $failedDesc)
  }
  if ($dashProblems.Count -gt 0) {
    $warns += ('看板不健康：' + ($dashProblems -join '；'))
  }

  $overall = if ($issues.Count -gt 0) { 'ERROR' } elseif ($warns.Count -gt 0) { 'WARN' } else { 'OK' }

  return (Write-Result ([ordered]@{
    version    = $script:BusVersion
    overall    = $overall
    checkedAt  = (Get-Date).ToString('o')
    daemon     = $dh
    autostart  = [ordered]@{ scheduledTask = $taskInstalled; taskState = $taskState; startupVbs = $startupInstalled }
    endpoints  = [ordered]@{ dshRunning = $dshRunning; claudeExe = $claudeExe; codexExe = $codexExe; codexRunner = $codexRunner }
    queues     = $qCounts
    failedQueue = [ordered]@{ count = $failedItems.Count; items = @($failedItems) }
    dashboard  = [ordered]@{
      taskName      = $script:DashboardTaskName
      taskInstalled = $dashTaskInstalled
      taskState     = $dashTaskState
      lastTaskResult = $dashLastResult
      lastRunTime   = $dashLastRunTime
      healthFile    = $dashHealthFile
      healthExists  = $dashHealth.exists
      healthy       = [bool]($dashProblems.Count -eq 0)
      ageSeconds    = $dashHealth.ageSeconds
      lastAttempt   = $dashHealth.lastAttempt
      lastSuccess   = $dashHealth.lastSuccess
      exitCode      = $dashHealth.exitCode
      corruptFiles  = @($dashHealth.corruptFiles)
      lastError     = $dashHealth.lastError
      problems      = @($dashProblems)
    }
    sessionLedger = [ordered]@{ schemaVersion = $reg.version; active = $reg.sessions.Count; legacy = $reg.legacySessions.Count }
    coreState  = $coreIntegrity
    diskMB     = $busSizeMB
    legacySkillsPresent = $legacySkillsPresent
    issues     = $issues
    warnings   = $warns
  }))
}

# ============ status ============
function Invoke-Status {
  $dh = Get-DaemonHealth
  $inboxCount = @(Get-ChildItem -LiteralPath (Join-Bus 'queue\inbox') -Filter '*.json' -File -ErrorAction SilentlyContinue).Count
  $procCount  = @(Get-ChildItem -LiteralPath (Join-Bus 'queue\processing') -Filter '*.json' -File -ErrorAction SilentlyContinue).Count
  $failCount  = @(Get-ChildItem -LiteralPath (Join-Bus 'queue\failed') -Filter '*.json' -File -ErrorAction SilentlyContinue).Count

  $recent = @()
  $dir = Join-Bus 'queue\outbox'
  $files = Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue |
           Sort-Object LastWriteTime -Descending | Select-Object -First 5
  foreach ($f in $files) {
    $r = Read-JsonFile $f.FullName
    if (-not $r) { continue }
    $recent += [ordered]@{
      msgId  = [string]$r.id
      from   = [string]$r.from
      to     = [string]$r.to
      action = $(if ($r.action) { [string]$r.action } else { 'task' })
      status = [string]$r.status
    }
  }

  return (Write-Result ([ordered]@{
    version = $script:BusVersion
    busRoot = $script:BusRoot
    hubRoot = $script:HubRoot
    paused  = (Test-Pause)
    daemon  = $dh
    queue   = [ordered]@{ inbox = $inboxCount; processing = $procCount; failed = $failCount }
    recent  = $recent
    me      = $(if ($env:AGENT_BUS_AGENT) { $env:AGENT_BUS_AGENT } else { $env:AGENT_MSG_FROM })
  }))
}

# ============ main ============
try {
  switch ($Command) {
    'send'   { Invoke-Send }
    'lead'   { Invoke-Lead }
    'wait'   { Invoke-Wait }
    'result' { Invoke-Result }
    'progress' { Invoke-Progress }
    'inbox'  { Invoke-Inbox }
    'status' { Invoke-Status }
    'sessions' { Invoke-Sessions }
    'trace'  { Invoke-Trace }
    'audit'  { Invoke-Audit }
    'doctor' { Invoke-Doctor }
    'version' {
      Write-Result ([ordered]@{
        version = $script:BusVersion
        busRoot = $script:BusRoot
        source  = (Join-Path $PSScriptRoot 'lib.ps1')
      })
    }
    'pause'  {
      [System.IO.File]::WriteAllText((Join-Bus 'PAUSE'), ("paused at " + (Get-Date).ToString('o')), $script:Utf8NoBom)
      Write-Result ([ordered]@{ ok = $true; paused = $true })
    }
    'resume' {
      if (Test-Path -LiteralPath (Join-Bus 'PAUSE')) { Remove-Item -LiteralPath (Join-Bus 'PAUSE') -Force }
      Write-Result ([ordered]@{ ok = $true; paused = $false })
    }
    'whoami' {
      $who = $null
      try { $who = Resolve-AgentIdentity } catch { $who = $null }
      Write-Result ([ordered]@{
        identity    = $who
        explicit    = $From
        busEnvAgent = $env:AGENT_BUS_AGENT
        busEnvMsgId = $env:AGENT_BUS_MSG_ID
        envFrom     = $env:AGENT_MSG_FROM
        busRoot     = $script:BusRoot
      })
    }
    default { Show-Help }
  }
} catch {
  $msg = $_.Exception.Message
  Write-Result ([ordered]@{ ok = $false; error = $msg })
  exit 1
}
