# deliver-one.ps1 — AGENT-BUS v2 单条投递执行器（由 bus-daemon.ps1 派生）
# 核心修复：
#   1. 仅在明确的“启动前会话不可恢复错误”时才退回新会话重试，超时/执行中途报错绝不盲重跑
#   2. 重试时使用派生投递 ID（<msgId>-r1），彻底消除与 DSH duplicate 检查的死锁，保留第一次失败证据
#   3. 严格透传全链路追踪元数据与环境变量（AGENT_BUS_AGENT / AGENT_BUS_MSG_ID / AGENT_BUS_ROOT）
#   4. 聚合各席位审计信息（nativeLogPath / model / usage / costUsd / touchedFiles / turnCount 告警）
#   5. 绝不将 DSH noReply+agentError 或 interrupted 误报为干净成功

param(
  [Parameter(Mandatory = $true)][string]$Id
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib.ps1')
Ensure-BusDirs
Assert-SafeBusId $Id '消息标识' | Out-Null

$reqPath = Join-BusIdPath 'queue\processing' $Id '.json'
$req = Read-JsonFile $reqPath
if (-not $req) { exit 0 }

$startedAt  = (Get-Date).ToString('o')
$normCwd    = Normalize-BusPath ([string]$req.cwd)
# v2.2.0：任务级会话键（TaskTag 优先，否则 root），不同任务绝不共用会话
$taskScope  = Get-SessionTaskScope ([string]$req.taskTag) ([string]$req.root)
$sessionKey = Get-SessionKey ([string]$req.from) ([string]$req.to) $normCwd $taskScope
$scopeKey   = Get-TargetScopeKey ([string]$req.to) $normCwd

# v2.7.0：自动会话交接（派发前判定，不依赖被派单方自我评估）
#   - 同一任务同一会话连做满 SessionAutoNewTurn 批，或上一轮答复带 handoff: due → 本单总线自动开新会话
#   - 新会话信封带上上一会话最后答复节选（优先「交接三样」）
#   - 未到点复用时，信封写明本会话第几批；最后一轮明确要求对方写交接三样
$prevSession = $null
$autoHandoff = $false
$handoffReason = $null
$handoffExcerpt = $null
$autoHandoffFrom = $null
$sessionBatch = 1
$handoffLastTurn = $false
if ([string]$req.session -ne 'new') {
  $prevSession = Get-ReusableSession $sessionKey
  if ($prevSession) {
    $hd = Get-SessionHandoffDecision $prevSession
    # amend 是只做差分的局部补丁，换新会话会丢掉被修订的上下文：不自动换新
    if ($hd.autoNew -and ([string]$req.action -ne 'amend')) {
      $autoHandoff = $true
      $handoffReason = [string]$hd.reason
      $autoHandoffFrom = [string]$prevSession.sessionId
      $handoffExcerpt = if ($prevSession.lastReplyExcerpt) { [string]$prevSession.lastReplyExcerpt } else { '' }
      $sessionBatch = 1
    } else {
      $sessionBatch = [int]$hd.turnCount + 1
      if (($script:SessionAutoNewTurn -ge 1) -and ($sessionBatch -ge $script:SessionAutoNewTurn)) { $handoffLastTurn = $true }
    }
  }
}
try { $req | Add-Member -Force -NotePropertyName sessionBatch -NotePropertyValue $sessionBatch } catch { }
try { $req | Add-Member -Force -NotePropertyName handoffLastTurn -NotePropertyValue $handoffLastTurn } catch { }
if ($autoHandoff) {
  try { $req | Add-Member -Force -NotePropertyName autoHandoff -NotePropertyValue $true } catch { }
  try { $req | Add-Member -Force -NotePropertyName handoffReason -NotePropertyValue $handoffReason } catch { }
  try { $req | Add-Member -Force -NotePropertyName handoffExcerpt -NotePropertyValue $handoffExcerpt } catch { }
}
$logPath    = Join-BusIdPath 'logs' ('msg-' + $Id) '.log'
$workerPath = Join-BusIdPath 'state\workers' $Id '.json'

# v2.3.6 单轮时限：显式 -TimeoutMinutes 优先，否则 codex/claude 90 分钟、dsh 30 分钟。
# 写进信封让执行方看见自己的时限；收尾窗口（10%，最少 60 秒）用于“超时前强制交卷”。
$timeoutMinutes = Resolve-TaskTimeout -Req $req
$timeoutSeconds = [int]$timeoutMinutes * 60
$handInSeconds  = Get-HandInGraceSeconds $timeoutSeconds
try { $req | Add-Member -Force -NotePropertyName timeoutMinutes -NotePropertyValue $timeoutMinutes } catch { }
$checkpointMinutes = 0
try {
  if ($null -ne $req.checkpointMinutes -and -not [string]::IsNullOrWhiteSpace([string]$req.checkpointMinutes)) {
    $checkpointMinutes = [int]$req.checkpointMinutes
  }
} catch { $checkpointMinutes = 0 }
if (($checkpointMinutes -lt 1) -or (-not (Test-CheckpointWindowFits -CheckpointMinutes $checkpointMinutes -TimeoutMinutes $timeoutMinutes))) { $checkpointMinutes = 0 }
$checkpointSeconds = $checkpointMinutes * 60

function Write-MsgLog {
  param([string]$Message)
  $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '  ' + $Message + "`n"
  try { [System.IO.File]::AppendAllText($logPath, $line, $script:Utf8NoBom) } catch { }
}

# 注册活跃 worker 供 daemon 串行锁与异常回收使用
Write-JsonAtomic $workerPath ([ordered]@{
  id         = $Id
  pid        = $PID
  from       = [string]$req.from
  to         = [string]$req.to
  cwd        = $normCwd
  sessionKey = $sessionKey
  taskScope  = $taskScope
  scopeKey   = $scopeKey
  startedAt  = $startedAt
})

try {
  Write-MsgLog ("deliver v$($script:BusVersion) start: {0} -> {1}  action={2}  cwd={3}  timeout={4}m  handIn={5}s  checkpoint={6}m" -f $req.from, $req.to, $(if ($req.action) { $req.action } else { 'task' }), $normCwd, $timeoutMinutes, $handInSeconds, $checkpointMinutes)

  # ---------------- v2.9.0：共享基线文件乐观锁（开工前二次 SHA256 核验防覆盖） ----------------
  $reqBaseFiles = @()
  if ($req.PSObject.Properties['baseFiles'] -and $req.baseFiles) { $reqBaseFiles = @($req.baseFiles) }
  $driftPolicy = if ($req.PSObject.Properties['onBaseDrift'] -and -not [string]::IsNullOrWhiteSpace([string]$req.onBaseDrift)) {
    ([string]$req.onBaseDrift).Trim().ToLowerInvariant()
  } else {
    $script:BaseDriftDefaultPolicy
  }
  $baseDrift = $null
  $inputDrifted = $false
  if ($reqBaseFiles.Count -gt 0) {
    $baseDrift = Test-BaseFilesDrift -BaseFiles $reqBaseFiles -Policy $driftPolicy
    $inputDrifted = [bool]$baseDrift.drifted
    try { $req | Add-Member -Force -NotePropertyName baseDrift -NotePropertyValue $baseDrift } catch { }
    try { $req | Add-Member -Force -NotePropertyName inputDrifted -NotePropertyValue $inputDrifted } catch { }
    if ($inputDrifted) {
      Write-MsgLog ("baseFiles drift detected (policy={0}): {1}" -f $driftPolicy, [string]$baseDrift.summary)
      if ($driftPolicy -eq 'block') {
        $driftErr = ('共享基线文件已在排队期间变动（OnBaseDrift=block 已中止防覆盖）：' + [string]$baseDrift.summary)
        $finishedDriftAt = (Get-Date).ToString('o')
        try { Clear-SeenDedup $req } catch { }
        $qpDrift = $false; $qpDriftReason = $null; $qpDriftIds = @()
        if ($script:QueuePauseOnFailure) {
          try {
            $waitingDrift = @(Get-QueuedSessionInboxItems -SessionKey $sessionKey)
            if ($waitingDrift.Count -gt 0) {
              $qpDriftIds = @($waitingDrift | ForEach-Object { [string]$_.id })
              $qpDriftReason = ("上一轮 {0} 因共享基线文件漂移被阻断（base_drift），已自动暂停同会话后续 {1} 条排队指令；请核查后用 queue resume 或 queue recall 处理" -f $Id, $waitingDrift.Count)
              Set-SessionQueuePaused -SessionKey $sessionKey -TriggerMsgId $Id -Reason $qpDriftReason -TriggerStatus 'error' -TriggerPhase 'base_drift' -QueuedIds $qpDriftIds | Out-Null
              $qpDrift = $true
              Append-Ledger ([ordered]@{ ts = $finishedDriftAt; event = 'queue_paused'; id = $Id; sessionKey = $sessionKey; queuedCount = $waitingDrift.Count; queuedIds = $qpDriftIds; reason = $qpDriftReason })
            }
          } catch { }
        }
        $driftOut = [ordered]@{
          id               = [string]$req.id
          from             = [string]$req.from
          to               = [string]$req.to
          type             = [string]$req.type
          action           = $(if ($req.action) { [string]$req.action } else { 'task' })
          root             = [string]$req.root
          parent           = [string]$req.parent
          depth            = [int]$req.depth
          maxDepth         = [int]$req.maxDepth
          cwd              = $normCwd
          taskTag          = [string]$req.taskTag
          taskScope        = $taskScope
          sessionKey       = $sessionKey
          readOnly         = [bool]$req.readOnly
          writeScope       = [string]$req.writeScope
          baseFiles        = @($reqBaseFiles)
          onBaseDrift      = $driftPolicy
          inputDrifted     = $true
          baseDrift        = $baseDrift
          forFile                = $(if ($req.PSObject.Properties['forFile']) { $req.forFile } else { $null })
          memoryFile             = $(if ($req.PSObject.Properties['memoryFile']) { $req.memoryFile } else { $null })
          memoryFileInherited    = $(if ($req.PSObject.Properties['memoryFileInherited']) { [bool]$req.memoryFileInherited } else { $false })
          memoryFileSourceMsgId  = $(if ($req.PSObject.Properties['memoryFileSourceMsgId']) { $req.memoryFileSourceMsgId } else { $null })
          queuePaused      = $qpDrift
          queuePauseReason = $qpDriftReason
          queuePausedIds   = @($qpDriftIds)
          status           = 'error'
          phase            = 'finished'
          failedPhase      = 'base_drift'
          sessionId        = $null
          reusedSession    = $false
          reply            = $null
          error            = $driftErr
          startedAt        = $startedAt
          finishedAt       = $finishedDriftAt
          durationSeconds  = 0
        }
        Write-JsonAtomic (Join-BusIdPath 'queue\outbox' $Id '.json') $driftOut
        $recD = Get-MsgRecord $Id
        if ($recD) {
          $recD | Add-Member -Force -NotePropertyName status -NotePropertyValue 'error'
          $recD | Add-Member -Force -NotePropertyName inputDrifted -NotePropertyValue $true
          $recD | Add-Member -Force -NotePropertyName error -NotePropertyValue $driftErr
          $recD | Add-Member -Force -NotePropertyName finishedAt -NotePropertyValue $finishedDriftAt
          Save-MsgRecord $recD
        }
        Append-Ledger ([ordered]@{
          ts           = $finishedDriftAt
          event        = 'finished'
          id           = [string]$req.id
          from         = [string]$req.from
          to           = [string]$req.to
          action       = $driftOut.action
          status       = 'error'
          failedPhase  = 'base_drift'
          root         = [string]$req.root
          cwd          = $normCwd
          taskTag      = [string]$req.taskTag
          sessionKey   = $sessionKey
          inputDrifted = $true
          queuePaused  = $qpDrift
          reason       = $driftErr
        })
        try { Move-Item -LiteralPath $reqPath -Destination (Join-BusIdPath 'queue\done' $Id '.json') -Force } catch { }
        exit 0
      }
    }
  }

  $prompt = (New-EnvelopeText -Req $req -SessionKey $sessionKey) + "`r`n`r`n" + [string]$req.body
  $busMeta = [ordered]@{
    msgId         = [string]$req.id
    root          = [string]$req.root
    parent        = [string]$req.parent
    from          = [string]$req.from
    to            = [string]$req.to
    depth         = [int]$req.depth
    maxDepth      = [int]$req.maxDepth
    action        = $(if ($req.action) { [string]$req.action } else { 'task' })
    taskTag       = [string]$req.taskTag
    callerSession = [string]$req.callerSession
    readOnly      = [bool]$req.readOnly
    writeScope    = [string]$req.writeScope
    blind         = [bool]$req.blind
    autoDeclared  = [bool]$req.autoDeclared
    timeoutMinutes = $timeoutMinutes
    handInSeconds = $handInSeconds
    checkpointMinutes = $checkpointMinutes
    checkpointSeconds = $checkpointSeconds
  }

  # ---------------- v2.6.0：运行中实时可见 ----------------
  # 执行器自己的 outbox 是“原始遥测”；总线 outbox 在运行期间持续镜像为 running 快照：
  # sessionId / nativeLogPath / 最后活动时间 / 最后工具或进度摘要 / 最近落盘产物 / 阶段交卷状态。
  $busOutboxPath = Join-BusIdPath 'queue\outbox' $Id '.json'
  $startedDt = ConvertTo-BusDateTime $startedAt
  $monitorRoots = @()
  if ((-not [bool]$req.readOnly) -and (-not [string]::IsNullOrWhiteSpace([string]$req.writeScope))) {
    try {
      $wrLive = Resolve-WriteScope -ScopeRaw ([string]$req.writeScope) -BaseCwd $normCwd
      if ($wrLive.ok) { $monitorRoots = @($wrLive.roots) }
    } catch { }
  }
  $liveState = @{
    lastWriteAt           = [datetime]::MinValue
    lastScanAt            = [datetime]::MinValue
    artifacts             = @()
    artifactCount         = 0
    firstArtifactAt       = $null
    lastArtifactAt        = $null
    artifactsAtCheckpoint = $null
    checkpointMarked      = $false
  }

  function Update-BusLiveState {
    param($Live)
    $now = Get-Date
    if ((($now - $liveState.lastWriteAt).TotalSeconds -lt 2)) { return }

    # 每 5 秒扫一次写域内本轮落盘的文件（不依赖收件方自报）
    if (($monitorRoots.Count -gt 0) -and ((($now - $liveState.lastScanAt).TotalSeconds -ge 5) -or ($liveState.lastScanAt -eq [datetime]::MinValue))) {
      try {
        $scan = Get-FilesModifiedBetween -Paths $monitorRoots -Since ($startedDt.AddSeconds(-3)) -Until $now -MaxEntries 5000
        $items = @()
        foreach ($f in @($scan.files)) {
          try {
            $fi = Get-Item -LiteralPath ([string]$f) -ErrorAction Stop
            $items += [pscustomobject]@{ name = $fi.Name; path = $fi.FullName; sizeBytes = [long]$fi.Length; modifiedAt = $fi.LastWriteTime }
          } catch { }
        }
        $sorted = @($items | Sort-Object -Property modifiedAt -Descending)
        $liveState.artifactCount = $sorted.Count
        $liveState.artifacts = @($sorted | Select-Object -First 8 | ForEach-Object {
          [ordered]@{ name = $_.name; path = $_.path; sizeBytes = $_.sizeBytes; modifiedAt = $_.modifiedAt.ToString('o') }
        })
        if ($sorted.Count -gt 0) {
          $liveState.lastArtifactAt = $sorted[0].modifiedAt.ToString('o')
          $liveState.firstArtifactAt = $sorted[$sorted.Count - 1].modifiedAt.ToString('o')
        } else {
          $liveState.lastArtifactAt = $null
          $liveState.firstArtifactAt = $null
        }
        $liveState.lastScanAt = $now
      } catch { $liveState.lastScanAt = $now }
    }

    $entries = @(Get-ProgressEntries -Id $Id)
    $latestProg = if ($entries.Count -gt 0) { $entries[$entries.Count - 1] } else { $null }
    $stageEntry = $null
    foreach ($pe in $entries) { if ([string]$pe.status -eq 'stage') { $stageEntry = $pe } }

    $sid = $null; $native = $null; $liveSummary = $null; $liveLast = $null; $activity = $null; $hbAt = $null; $cpSent = $false; $cpErr = $null; $actKind = ''
    if ($Live) {
      if ($Live.sessionId) { $sid = [string]$Live.sessionId }
      if ($Live.nativeLogPath) { $native = [string]$Live.nativeLogPath }
      if ($Live.lastSummary) { $liveSummary = [string]$Live.lastSummary }
      if ($Live.PSObject.Properties['activityKind'] -and $Live.activityKind) { $actKind = [string]$Live.activityKind }
      if ($Live.activity) {
        $activity = $Live.activity
        if ((-not $liveSummary) -and $Live.activity.lastSummary) { $liveSummary = [string]$Live.activity.lastSummary }
        if ((-not $actKind) -and $Live.activity.PSObject.Properties['activityKind'] -and $Live.activity.activityKind) { $actKind = [string]$Live.activity.activityKind }
        if ($Live.activity.checkpointSent) { $cpSent = $true }
        if ((-not $cpErr) -and $Live.activity.checkpointError) { $cpErr = [string]$Live.activity.checkpointError }
      }
      if ($Live.lastActivityAt) { $liveLast = $Live.lastActivityAt } elseif ($activity -and $activity.lastActivityAt) { $liveLast = $activity.lastActivityAt }
      if ($Live.heartbeatAt) { $hbAt = $Live.heartbeatAt } elseif ($Live.updatedAt) { $hbAt = $Live.updatedAt }
      if ($Live.checkpointSent) { $cpSent = $true }
      if ((-not $cpErr) -and $Live.checkpointError) { $cpErr = [string]$Live.checkpointError }
    }

    $busPhase = 'dispatching'
    if ($Live -and ([string]$Live.status -eq 'running')) {
      $lp = [string]$Live.phase
      if ($lp -eq 'starting') { $busPhase = 'starting' } else { $busPhase = 'running' }
    } elseif ($latestProg -or ($liveState.artifactCount -gt 0)) {
      $busPhase = 'running'
    }

    $lastDt = $startedDt
    $liveDt = $null; $progDt = $null; $artDt = $null
    if ($liveLast) { try { $liveDt = ConvertTo-BusDateTime $liveLast; if ($liveDt -gt $lastDt) { $lastDt = $liveDt } } catch { } }
    if ($latestProg -and $latestProg.ts) { try { $progDt = ConvertTo-BusDateTime $latestProg.ts; if ($progDt -gt $lastDt) { $lastDt = $progDt } } catch { } }
    if ($liveState.lastArtifactAt) { try { $artDt = ConvertTo-BusDateTime $liveState.lastArtifactAt; if ($artDt -gt $lastDt) { $lastDt = $artDt } } catch { } }

    $lastSummary = ''
    if ($latestProg -and ($null -eq $liveDt -or $null -eq $progDt -or $progDt -ge $liveDt)) {
      $pstatus = [string]$latestProg.status
      $pcomment = [string]$latestProg.comment
      $pLabel = switch ($pstatus) {
        'working' { '进度·在干' }
        'waiting' { '进度·等待' }
        'blocked' { '进度·卡住' }
        'stage'   { '阶段交付' }
        'done'    { '进度·本轮完成' }
        default   { '进度' }
      }
      $lastSummary = if ($pcomment) { '[' + $pLabel + '] ' + $pcomment } else { '[' + $pLabel + ']' }
    } elseif ($liveSummary) {
      $lastSummary = $liveSummary
    } elseif ($liveState.artifactCount -gt 0) {
      $newestName = if ($liveState.artifacts.Count -gt 0) { [string]$liveState.artifacts[0].name } else { '?' }
      $lastSummary = ('写域内已落盘 ' + $liveState.artifactCount + ' 个文件（最近：' + $newestName + '）；执行器未上报工具摘要')
    } elseif ($sid) {
      $lastSummary = '执行器已接单，等待首个工具/进度事件…'
    } else {
      $lastSummary = '已派发，等待执行器接单…'
    }

    $cpEnabled = ($checkpointSeconds -gt 0)
    $cpDueAtDt = if ($cpEnabled) { $startedDt.AddSeconds($checkpointSeconds) } else { $null }
    $cpDue = [bool]($cpEnabled -and ($now -ge $cpDueAtDt))
    $stageReported = $false; $stageReportedAt = $null; $stageComment = $null
    if ($stageEntry) {
      $stageReported = $true
      if ($stageEntry.ts) { $stageReportedAt = [string]$stageEntry.ts }
      if ($stageEntry.comment) { $stageComment = [string]$stageEntry.comment }
    }
    if ($cpDue -and (-not $liveState.checkpointMarked)) {
      $liveState.checkpointMarked = $true
      $liveState.artifactsAtCheckpoint = [int]$liveState.artifactCount
    }
    $cpNote = ''
    if ($cpEnabled) {
      if (-not $cpDue) {
        $cpNote = ('阶段交卷点：约第 ' + $checkpointMinutes + ' 分钟（' + $cpDueAtDt.ToString('HH:mm:ss') + '）到点先交当前版本')
      } elseif ($stageReported) {
        $stageClock = [string]$stageReportedAt
        try { $stageClock = (ConvertTo-BusDateTime $stageReportedAt).ToString('HH:mm:ss') } catch { }
        $cpNote = ('阶段交付已上报（' + $stageClock + '）' + $(if ($stageComment) { '：' + $stageComment } else { '' }))
      } elseif ($liveState.artifactCount -gt 0) {
        $newestName = if ($liveState.artifacts.Count -gt 0) { [string]$liveState.artifacts[0].name } else { '?' }
        $cpNote = ('阶段交卷点已到：写域内已有 ' + $liveState.artifactCount + ' 个文件落盘（最近：' + $newestName + '）；尚未见 stage 阶段回执')
      } else {
        $cpNote = '阶段交卷点已到：写域内暂未发现新落盘文件，也尚未见 stage 阶段回执'
      }
    }
    $checkpointObj = [ordered]@{
      enabled               = $cpEnabled
      minutes               = $checkpointMinutes
      seconds               = $checkpointSeconds
      dueAt                 = $(if ($cpDueAtDt) { $cpDueAtDt.ToString('o') } else { $null })
      due                   = $cpDue
      steerSent             = [bool]$cpSent
      steerError            = $cpErr
      stageReported         = $stageReported
      stageReportedAt       = $stageReportedAt
      stageComment          = $stageComment
      artifactCount         = [int]$liveState.artifactCount
      artifactsAtCheckpoint = $liveState.artifactsAtCheckpoint
      note                  = $cpNote
    }

    # v2.8.0：停滞四态细分 + 运行中引导队列快照
    $stallDiag = Get-StallDiagnostics -LastActivityAt $lastDt -ActivityKind $actKind -Now $now
    $liveSteers = @(Get-SteerEntries -Id $Id)
    $liveSteerSummary = @($liveSteers | ForEach-Object {
      [ordered]@{
        steerId          = [string]$_.steerId
        from             = [string]$_.from
        status           = [string]$_.status
        createdAt        = [string]$_.createdAt
        appliedAt        = $_.appliedAt
        appliedAtSeconds = $_.appliedAtSeconds
        error            = $_.error
      }
    })

    $running = [ordered]@{
      id               = [string]$req.id
      from             = [string]$req.from
      to               = [string]$req.to
      type             = [string]$req.type
      action           = $(if ($req.action) { [string]$req.action } else { 'task' })
      root             = [string]$req.root
      parent           = [string]$req.parent
      depth            = [int]$req.depth
      maxDepth         = [int]$req.maxDepth
      cwd              = $normCwd
      taskTag          = [string]$req.taskTag
      taskScope        = $taskScope
      sessionKey       = $sessionKey
      writeScope       = [string]$req.writeScope
      readOnly         = [bool]$req.readOnly
      timeoutMinutes   = $timeoutMinutes
      handInSeconds    = $handInSeconds
      checkpointMinutes = $checkpointMinutes
      status           = 'running'
      phase            = $busPhase
      sessionId        = $sid
      nativeLogPath    = $native
      reply            = $null
      error            = $null
      startedAt        = $startedAt
      updatedAt        = $now.ToString('o')
      finishedAt       = $null
      lastActivityAt   = $lastDt.ToString('o')
      lastSummary      = $lastSummary
      activityKind     = $stallDiag.activityKind
      stallReason      = $stallDiag.stallReason
      stallLabel       = $stallDiag.label
      silentSeconds    = [int]$stallDiag.silentSeconds
      steersCount      = $liveSteerSummary.Count
      steers           = @($liveSteerSummary)
      lastProgress     = $latestProg
      heartbeatAt      = $hbAt
      liveActivity     = $activity
      recentArtifacts  = @($liveState.artifacts)
      artifactCount    = [int]$liveState.artifactCount
      firstArtifactAt  = $liveState.firstArtifactAt
      lastArtifactAt   = $liveState.lastArtifactAt
      checkpoint       = $checkpointObj
    }
    Write-JsonAtomic $busOutboxPath $running
    $liveState.lastWriteAt = $now
  }

  function Wait-Outbox {
    param([string]$Path, [int]$TimeoutSeconds, [int]$RequireFileSeconds = 0)
    $start = Get-Date
    $seenFile = $false
    while ($true) {
      $elapsed = (Get-Date).Subtract($start).TotalSeconds
      if ($elapsed -gt $TimeoutSeconds) {
        return [ordered]@{ kind = 'timeout'; record = $null }
      }
      $r = Read-JsonFile $Path
      if ($r) {
        $seenFile = $true
        if ([string]$r.status -ne 'running') {
          return [ordered]@{ kind = 'done'; record = $r }
        }
        try { Update-BusLiveState -Live $r } catch { }
      } elseif ($RequireFileSeconds -gt 0 -and (-not $seenFile) -and $elapsed -gt $RequireFileSeconds) {
        return [ordered]@{ kind = 'no_pickup'; record = $null }
      } else {
        try { Update-BusLiveState -Live $null } catch { }
      }
      Start-Sleep -Milliseconds 800
    }
  }

  function Get-PropOrNull {
    param($Obj, [string]$Name)
    if (-not $Obj) { return $null }
    $p = $Obj.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
  }

  # ---------------- DSH ----------------
  function Invoke-DshTransport {
    param([string]$DeliveryId, [string]$SessionId)
    $root = Join-Path $env:USERPROFILE '.dsh\dispatch'
    $inbox = Join-Path $root 'inbox'
    $outbox = Join-Path $root 'outbox'
    New-Item -ItemType Directory -Force -Path $inbox, $outbox | Out-Null

    $task = [ordered]@{
      id        = $DeliveryId
      cwd       = $normCwd
      prompt    = $prompt
      mode      = $(if ($SessionId) { 'resume' } else { 'new' })
      sessionId = $(if ($SessionId) { $SessionId } else { $null })
      source    = [string]$req.from
    }
    $inboxFile = Join-Path $inbox ($DeliveryId + '.json')
    Write-JsonAtomic $inboxFile $task
    Write-MsgLog ('dsh inbox written: ' + $inboxFile)

    # DSH 侧执行时限由桌面端自己控制，这里只负责等回执；显式 -TimeoutMinutes 超过 30 分钟时才放宽等待
    $dshWaitSec = if ($timeoutMinutes -gt 30) { $timeoutSeconds + 300 } else { 1800 }
    $w = Wait-Outbox -Path (Join-Path $outbox ($DeliveryId + '.json')) -TimeoutSeconds $dshWaitSec -RequireFileSeconds 150
    if ($w.kind -eq 'no_pickup') {
      $withdrawn = $false
      if (Test-Path -LiteralPath $inboxFile) {
        try {
          $cancelDir = Join-Path $root 'cancelled'
          if (-not (Test-Path -LiteralPath $cancelDir)) { New-Item -ItemType Directory -Force -Path $cancelDir | Out-Null }
          Move-Item -LiteralPath $inboxFile -Destination (Join-Path $cancelDir ($DeliveryId + '.json')) -Force -ErrorAction Stop
          $withdrawn = $true
          Write-MsgLog ('dsh no_pickup: withdrawn unclaimed task to ' + (Join-Path $cancelDir ($DeliveryId + '.json')))
        } catch { }
      }
      $msgNoPickup = if ($withdrawn) {
        'DSH 未接单（150 秒内没出现接单记录）：DSH 桌面端可能没开，或 external-dispatch 插件未加载。已自动撤回未认领投递至 ~/.dsh/dispatch/cancelled/ 防止事后幽灵执行，请确认 DSH 运行后重发。'
      } else {
        'DSH 未接单（150 秒内没出现接单记录）：DSH 桌面端可能没开，或插件刚认领尚未写回状态。请检查 DSH 桌面端后再决定是否重发。'
      }
      return [ordered]@{
        status = 'error'; failedPhase = 'dsh_no_pickup'; sessionId = $null; reply = $null
        error  = $msgNoPickup
        nativeLogPath = $null; audit = $null
      }
    }
    if ($w.kind -eq 'timeout') {
      return [ordered]@{
        status = 'error'; failedPhase = 'timeout'; sessionId = $null; reply = $null
        error  = ('DSH 已接单但在 ' + [math]::Round($dshWaitSec / 60) + ' 分钟内未完成本轮（timeout），请直接在 DSH 对应会话查看执行进度，切勿盲目重发。')
        nativeLogPath = $null; audit = $null
      }
    }
    $r = $w.record

    $st = [string]$r.status
    $err = [string](Get-PropOrNull $r 'error')
    $fp = [string](Get-PropOrNull $r 'failedPhase')
    $noReply = [bool](Get-PropOrNull $r 'noReply')
    $agentErr = [string](Get-PropOrNull $r 'agentError')
    $interrupted = [bool](Get-PropOrNull $r 'interrupted')

    # 防静默空成功：DSH 若发生 agentError 且无答复，或中途被打断，强制按错误处理
    if ($st -eq 'done' -and $noReply -and (-not [string]::IsNullOrWhiteSpace($agentErr))) {
      $st = 'error'
      $fp = 'agent_error'
      $err = 'DSH 会话执行出错且未产出文本答复：' + $agentErr
    } elseif ($st -eq 'done' -and $interrupted) {
      $st = 'error'
      $fp = 'interrupted'
      $err = 'DSH 本轮答复被中断（interrupted=true），结果可能不完整'
    }

    $sid = [string](Get-PropOrNull $r 'sessionId')
    $nativeHint = Get-PropOrNull $r 'nativeLogPath'
    if (-not $nativeHint -and $sid) {
      # 定位 DSH 原生会话目录
      $dshSessRoot = Join-Path $env:USERPROFILE '.dsh\sessions'
      if (Test-Path -LiteralPath $dshSessRoot) {
        $hit = Get-ChildItem -LiteralPath $dshSessRoot -Recurse -Filter 'session.v4.jsonl.zstd' -ErrorAction SilentlyContinue |
               Where-Object { $_.Directory.Name -eq $sid } | Select-Object -First 1
        if ($hit) { $nativeHint = $hit.FullName }
      }
    }

    return [ordered]@{
      status        = $st
      failedPhase   = $fp
      sessionId     = $sid
      reply         = [string](Get-PropOrNull $r 'reply')
      error         = $err
      nativeLogPath = $nativeHint
      audit         = [ordered]@{
        deliveryId     = $DeliveryId
        workspaceId    = Get-PropOrNull $r 'workspaceId'
        workspaceTitle = Get-PropOrNull $r 'workspaceTitle'
        interrupted    = $interrupted
        noReply        = $noReply
        agentError     = $(if ($agentErr) { $agentErr } else { $null })
      }
    }
  }

  # ---------------- Claude Code ----------------
  function Invoke-ClaudeTransport {
    param([string]$DeliveryId, [string]$SessionId)
    $root = Join-Path $env:USERPROFILE '.claude\dispatch'
    $inbox = Join-Path $root 'inbox'
    $outbox = Join-Path $root 'outbox'
    New-Item -ItemType Directory -Force -Path $inbox, $outbox | Out-Null

    $runner = Join-Path $PSScriptRoot 'run-claude.ps1'
    if (-not (Test-Path -LiteralPath $runner)) {
      return [ordered]@{ status = 'error'; failedPhase = 'runner_missing'; sessionId = $null; reply = $null; error = "找不到 Claude 总线执行器：$runner"; nativeLogPath = $null; audit = $null }
    }

    $task = [ordered]@{
      id        = $DeliveryId
      cwd       = $normCwd
      prompt    = $prompt
      mode      = $(if ($SessionId) { 'resume' } else { 'new' })
      sessionId = $(if ($SessionId) { $SessionId } else { [guid]::NewGuid().ToString() })
      source    = [string]$req.from
      busMeta   = $busMeta
    }
    Write-JsonAtomic (Join-Path $inbox ($DeliveryId + '.json')) $task
    Start-HiddenWorker $runner @('-Id', $DeliveryId, '-TaskTimeoutMinutes', [string]$timeoutMinutes) | Out-Null
    Write-MsgLog ("claude runner spawned deliveryId=" + $DeliveryId)

    $w = Wait-Outbox -Path (Join-Path $outbox ($DeliveryId + '.json')) -TimeoutSeconds ($timeoutSeconds + 300) -RequireFileSeconds 180
    if ($w.kind -ne 'done') {
      $fpClaude = if ($w.kind -eq 'no_pickup') { 'no_pickup' } else { 'timeout' }
      $errClaude = if ($w.kind -eq 'no_pickup') {
        'Claude Code 执行器 180 秒内未写回接单状态（启动失败）。请检查 ~/.claude/dispatch/logs/' + $DeliveryId + '.log。'
      } else {
        ('Claude Code 已启动但在 ' + $timeoutMinutes + ' 分钟内超时未回。请检查 ~/.claude/dispatch/logs/' + $DeliveryId + '.log。')
      }
      return [ordered]@{
        status = 'error'; failedPhase = $fpClaude; sessionId = $null; reply = $null
        error  = $errClaude
        nativeLogPath = $null; audit = $null
      }
    }
    $r = $w.record
    return [ordered]@{
      status        = [string]$r.status
      failedPhase   = [string](Get-PropOrNull $r 'failedPhase')
      sessionId     = [string](Get-PropOrNull $r 'sessionId')
      reply         = [string](Get-PropOrNull $r 'reply')
      error         = [string](Get-PropOrNull $r 'error')
      nativeLogPath = Get-PropOrNull $r 'nativeLogPath'
      audit         = Get-PropOrNull $r 'audit'
    }
  }

  # ---------------- Codex ----------------
  function Invoke-CodexTransport {
    param([string]$DeliveryId, [string]$SessionId)
    $root = Join-Bus 'codex'
    $inbox = Join-Path $root 'inbox'
    $outbox = Join-Path $root 'outbox'
    New-Item -ItemType Directory -Force -Path $inbox, $outbox | Out-Null

    $task = [ordered]@{
      id             = $DeliveryId
      cwd            = $normCwd
      prompt         = $prompt
      source         = [string]$req.from
      timeoutMinutes = $timeoutMinutes
      handInSeconds  = $handInSeconds
      checkpointMinutes = $checkpointMinutes
      checkpointSeconds = $checkpointSeconds
      steerDir       = (Join-BusIdPath 'state\steer' $Id '')
      resumeThreadId = $(if ($SessionId) { $SessionId } else { '' })
      busMeta        = $busMeta
    }
    Write-JsonAtomic (Join-Path $inbox ($DeliveryId + '.json')) $task
    Start-HiddenWorker (Join-Path $PSScriptRoot 'run-codex.ps1') @('-Id', $DeliveryId) | Out-Null
    Write-MsgLog ("codex runner spawned deliveryId=" + $DeliveryId)

    $w = Wait-Outbox -Path (Join-Path $outbox ($DeliveryId + '.json')) -TimeoutSeconds ($timeoutSeconds + 300) -RequireFileSeconds 180
    if ($w.kind -ne 'done') {
      $fpCodex = if ($w.kind -eq 'no_pickup') { 'no_pickup' } else { 'timeout' }
      $errCodex = if ($w.kind -eq 'no_pickup') {
        'Codex 执行器 180 秒内未写回接单状态（启动失败）。请看 codex\logs\' + $DeliveryId + '.log。'
      } else {
        ('Codex 已启动但在 ' + $timeoutMinutes + ' 分钟时限内未回执（执行器可能已崩）。请看 codex\logs\' + $DeliveryId + '.log。')
      }
      return [ordered]@{
        status = 'error'; failedPhase = $fpCodex; sessionId = $null; reply = $null
        error  = $errCodex
        nativeLogPath = $null; audit = $null
      }
    }
    $r = $w.record
    return [ordered]@{
      status        = [string]$r.status
      failedPhase   = [string](Get-PropOrNull $r 'failedPhase')
      sessionId     = [string](Get-PropOrNull $r 'sessionId')
      reply         = [string](Get-PropOrNull $r 'reply')
      error         = [string](Get-PropOrNull $r 'error')
      nativeLogPath = Get-PropOrNull $r 'nativeLogPath'
      audit         = Get-PropOrNull $r 'audit'
    }
  }

  # ---------------- opencode（v2.10.0 第 4 席位） ----------------
  function Invoke-OpencodeTransport {
    param([string]$DeliveryId, [string]$SessionId)
    $root = Join-Bus 'opencode'
    $inbox = Join-Path $root 'inbox'
    $outbox = Join-Path $root 'outbox'
    New-Item -ItemType Directory -Force -Path $inbox, $outbox | Out-Null

    $runner = Join-Path $PSScriptRoot 'run-opencode.ps1'
    if (-not (Test-Path -LiteralPath $runner)) {
      return [ordered]@{ status = 'error'; failedPhase = 'runner_missing'; sessionId = $null; reply = $null; error = "找不到 opencode 总线执行器：$runner"; nativeLogPath = $null; audit = $null }
    }

    $task = [ordered]@{
      id             = $DeliveryId
      cwd            = $normCwd
      prompt         = $prompt
      mode           = $(if ($SessionId) { 'resume' } else { 'new' })
      sessionId      = $(if ($SessionId) { $SessionId } else { '' })
      source         = [string]$req.from
      timeoutMinutes = $timeoutMinutes
      readOnly       = [bool]$req.readOnly
      writeScope     = [string]$req.writeScope
      busMeta        = $busMeta
    }
    Write-JsonAtomic (Join-Path $inbox ($DeliveryId + '.json')) $task
    Start-HiddenWorker $runner @('-Id', $DeliveryId) | Out-Null
    Write-MsgLog ("opencode runner spawned deliveryId=" + $DeliveryId)

    $w = Wait-Outbox -Path (Join-Path $outbox ($DeliveryId + '.json')) -TimeoutSeconds ($timeoutSeconds + 300) -RequireFileSeconds 180
    if ($w.kind -ne 'done') {
      $fpOc = if ($w.kind -eq 'no_pickup') { 'no_pickup' } else { 'timeout' }
      $errOc = if ($w.kind -eq 'no_pickup') {
        'opencode 执行器 180 秒内未写回接单状态（启动失败）。请检查 .agent-bus\opencode\logs\' + $DeliveryId + '.log。'
      } else {
        ('opencode 已启动但在 ' + $timeoutMinutes + ' 分钟时限内未回执（执行器可能已崩）。请检查 .agent-bus\opencode\logs\' + $DeliveryId + '.log。')
      }
      return [ordered]@{
        status = 'error'; failedPhase = $fpOc; sessionId = $null; reply = $null
        error  = $errOc
        nativeLogPath = $null; audit = $null
      }
    }
    $r = $w.record
    return [ordered]@{
      status        = [string]$r.status
      failedPhase   = [string](Get-PropOrNull $r 'failedPhase')
      sessionId     = [string](Get-PropOrNull $r 'sessionId')
      reply         = [string](Get-PropOrNull $r 'reply')
      error         = [string](Get-PropOrNull $r 'error')
      nativeLogPath = Get-PropOrNull $r 'nativeLogPath'
      audit         = Get-PropOrNull $r 'audit'
    }
  }

  function Invoke-TransportOnce {
    param([string]$DeliveryId, [string]$SessionId)
    switch ([string]$req.to) {
      'dsh'      { return (Invoke-DshTransport      -DeliveryId $DeliveryId -SessionId $SessionId) }
      'claude'   { return (Invoke-ClaudeTransport   -DeliveryId $DeliveryId -SessionId $SessionId) }
      'codex'    { return (Invoke-CodexTransport    -DeliveryId $DeliveryId -SessionId $SessionId) }
      'opencode' { return (Invoke-OpencodeTransport -DeliveryId $DeliveryId -SessionId $SessionId) }
      default    { return [ordered]@{ status = 'error'; failedPhase = 'unknown_target'; sessionId = $null; reply = $null; error = ('未知目标 ' + $req.to); nativeLogPath = $null; audit = $null } }
    }
  }

  # 仅当明确属于“启动前会话不可恢复”错误时才允许自动回退新会话重试；
  # 超时、执行中报错、DSH未启动、会话正在运行 一律禁止自动重跑（严防双重执行写坏文件）！
  function Test-IsRecoverableResumeError {
    param([string]$Target, $Res)
    if (-not $Res) { return $false }
    $err = [string]$Res.error
    $fp  = [string]$Res.failedPhase
    if ($fp -in @('timeout', 'no_pickup', 'dsh_no_pickup', 'agent_error', 'interrupted', 'workspace', 'validate', 'parse', 'duplicate')) {
      return $false
    }
    if ($err -match 'is running right now|refusing to interleave|超时|timed out|未接单') {
      return $false
    }
    if ($Target -eq 'dsh') {
      return ($fp -eq 'resume' -and ($err -match 'not owned by this plugin|cannot be read|not found|refuse to cross projects'))
    }
    if ($Target -eq 'codex') {
      return ($fp -eq 'resume' -or ($err -match 'thread/resume 失败'))
    }
    if ($Target -eq 'claude') {
      return ($fp -eq 'resume' -or ($err -match 'No conversation found|session.*not found|could not find session|invalid session'))
    }
    if ($Target -eq 'opencode') {
      # v2.10.1：opencode 执行器只在“尚未开工且明确会话不存在”时才写 failedPhase=resume；
      # 这里只认该标记，不再凭错误文本放行（防中途报错误触发写任务双跑）
      return ($fp -eq 'resume')
    }
    return $false
  }

  # ---------------- 执行（v2.7.0：是否复用/自动换新在派发前已判定；仅明确启动前 resume 失效时用派生 ID 开新会话重试） ----------------
  $prevSid = if ($autoHandoff) { '' } elseif ($prevSession) { [string]$prevSession.sessionId } else { '' }
  $actualReused = (-not [string]::IsNullOrWhiteSpace($prevSid))
  $fallbackRetry = $false
  Write-MsgLog ("session key={0} tryReuse={1} sid={2} autoHandoff={3} batch={4}" -f $sessionKey, $actualReused, $prevSid, $autoHandoff, $sessionBatch)

  $res = $null
  try {
    $res = Invoke-TransportOnce -DeliveryId $Id -SessionId $prevSid
    if ($actualReused -and ([string]$res.status -ne 'done')) {
      if (Test-IsRecoverableResumeError -Target ([string]$req.to) -Res $res) {
        $firstErr = [string]$res.error
        $retryId = $Id + '-r1'
        Write-MsgLog ("检测到可安全恢复的会话失效（$firstErr），清理旧会话并以派生 ID=$retryId 开新会话重试")
        Clear-ReusableSession $sessionKey
        $actualReused = $false
        $fallbackRetry = $true
        $res = Invoke-TransportOnce -DeliveryId $retryId -SessionId ''
        if ([string]$res.status -eq 'done') {
          $res.error = $null
          Write-MsgLog ('派生新会话重试成功 deliveryId=' + $retryId)
        } else {
          Write-MsgLog ('派生新会话重试仍失败：' + [string]$res.error)
          if ($firstErr) { $res.error = ('[复用失败] ' + $firstErr + '；[新会话重试也失败] ' + [string]$res.error) }
        }
      } else {
        Write-MsgLog ('非可安全重试错误（可能已部分执行或超时），拒绝自动重跑以防双重写入：phase=' + [string]$res.failedPhase + ' err=' + [string]$res.error)
      }
    }
  } catch {
    $res = [ordered]@{ status = 'error'; failedPhase = 'transport_exception'; sessionId = $null; reply = $null; error = $_.Exception.Message; nativeLogPath = $null; audit = $null }
    Write-MsgLog ('transport error: ' + $_.Exception.Message)
  }

  # 成功后更新会话账本并检查“3 批换新”健康度；失败则清除 seen 去重锁允许立即重试
  $sessionEntry = $null
  $sessionWarn = $null
  $resStatus = [string]$res.status
  $resPhase  = [string]$res.failedPhase
  $hasSid    = -not [string]::IsNullOrWhiteSpace([string]$res.sessionId)
  # v2.3.6：partial（超时前已交卷）与 timeout（干到一半被切断）也要把 sessionId 记进账本，
  # 下一轮 followup 才能续跑原会话，而不是新开会话把同一批活从零再做一遍。
  $keepSession = $hasSid -and (
    ($resStatus -eq 'done') -or
    ($resStatus -eq 'partial') -or
    (($resStatus -eq 'error') -and ($resPhase -eq 'timeout'))
  )
  if ($keepSession) {
    try {
      $replyStr = if ($res.reply) { [string]$res.reply } else { '' }
      $replyLen = $replyStr.Length
      $replyDue = Test-ReplyHandoffDue $replyStr
      $sessionEntry = Set-ReusableSession -Key $sessionKey -SessionId ([string]$res.sessionId) -Cwd $normCwd -TaskId $Id -TaskScope $taskScope -ReplyChars $replyLen -Reused $actualReused -ReplyText $replyStr -HandoffDue $replyDue -HandoffFrom $(if ($autoHandoff) { $autoHandoffFrom } else { '' })
      if ($sessionEntry -and ([int]$sessionEntry.turnCount -ge $script:SessionWarnTurn)) {
        $sessionWarn = "该任务会话（$taskScope）已连续执行 $($sessionEntry.turnCount) 批（达到 40%–50% 交接阈值）：下一单总线会自动换新会话（无需 -NewSession）；请让答复开头带交接三样（做到哪 / 下一步 / 踩过哪些坑）"
      }
    } catch {
      Write-MsgLog ('session save failed: ' + $_.Exception.Message)
    }
  } else {
    # 超时类不清去重锁：原样重发会造成双跑写坏文件，续跑要走 followup 续同一会话
    if ($resPhase -ne 'timeout') { try { Clear-SeenDedup $req } catch { } }
  }

  $finishedAt = (Get-Date).ToString('o')
  $durationSec = 0
  try { $durationSec = [math]::Round(((ConvertTo-BusDateTime $finishedAt) - (ConvertTo-BusDateTime $startedAt)).TotalSeconds, 2) } catch { }

  # ---------------- A2/A3 事后合规核验（只读 / 写域越界 / 自动补声明预警） ----------------
  $auditOut = [ordered]@{}
  $hasTouchedTelemetry = $false
  $touchedFiles = @()
  $shellCmdCount = 0
  $sandboxPolicyUsed = $null
  if ($res.audit) {
    if ($res.audit -is [System.Collections.IDictionary]) {
      foreach ($k in $res.audit.Keys) { $auditOut[$k] = $res.audit[$k] }
    } else {
      foreach ($p in $res.audit.PSObject.Properties) { $auditOut[$p.Name] = $p.Value }
    }
    if ($auditOut.Contains('touchedFiles')) {
      $hasTouchedTelemetry = $true
      if ($auditOut['touchedFiles']) { $touchedFiles = @($auditOut['touchedFiles'] | ForEach-Object { [string]$_ }) }
    }
    if ($auditOut.Contains('bashCount') -and $null -ne $auditOut['bashCount']) { $shellCmdCount += [int]$auditOut['bashCount'] }
    if ($auditOut.Contains('commandsCount') -and $null -ne $auditOut['commandsCount']) { $shellCmdCount += [int]$auditOut['commandsCount'] }
    if ($auditOut.Contains('sandboxPolicy') -and $auditOut['sandboxPolicy']) { $sandboxPolicyUsed = [string]$auditOut['sandboxPolicy'] }
  }

  # v2.3.6 写域核验兜底：代理压根不回传 touchedFiles 时（Codex 用 exec_command 写盘就属于这种），
  # 用写域目录内文件的修改时间反推本轮落盘文件，避免“改了哪些文件事后无法核验”。
  $telemetryFiles = @($touchedFiles)
  $detectedFiles = @()
  $scanInfo = $null
  if ((-not [bool]$req.readOnly) -and (-not [string]::IsNullOrWhiteSpace([string]$req.writeScope))) {
    $wsResolved = Resolve-WriteScope -ScopeRaw ([string]$req.writeScope) -BaseCwd $normCwd
    if ($wsResolved.ok -and @($wsResolved.roots).Count -gt 0) {
      try {
        $scanSince = (ConvertTo-BusDateTime $startedAt).AddSeconds(-3)
        $scanInfo = Get-FilesModifiedBetween -Paths @($wsResolved.roots) -Since $scanSince -Until (Get-Date)
        if ($scanInfo) { $detectedFiles = @($scanInfo.files) }
      } catch { Write-MsgLog ('write scan failed: ' + $_.Exception.Message) }
    }
  }
  if ($detectedFiles.Count -gt 0) {
    $seenLower = New-Object System.Collections.Generic.HashSet[string]
    $mergedFiles = @()
    foreach ($f in @($telemetryFiles + $detectedFiles)) {
      $s = [string]$f
      if ([string]::IsNullOrWhiteSpace($s)) { continue }
      if ($seenLower.Add($s.ToLowerInvariant())) { $mergedFiles += $s }
    }
    $touchedFiles = @($mergedFiles)
  }
  $touchSource = if ($telemetryFiles.Count -gt 0 -and $detectedFiles.Count -gt 0) { 'telemetry+scan' }
                 elseif ($telemetryFiles.Count -gt 0) { 'telemetry' }
                 elseif ($detectedFiles.Count -gt 0) { 'scan' }
                 elseif ($hasTouchedTelemetry) { 'telemetry_empty' }
                 else { 'none' }
  $auditOut['telemetryTouchedFiles'] = @($telemetryFiles)
  $auditOut['detectedWriteFiles']    = @($detectedFiles)
  $auditOut['touchedFiles']          = @($touchedFiles)
  $auditOut['touchedSource']         = $touchSource
  if ($scanInfo) {
    $auditOut['writeScan'] = [ordered]@{
      scanned   = [int]$scanInfo.scanned
      truncated = [bool]$scanInfo.truncated
      errors    = [int]$scanInfo.errors
      since     = [string]$scanInfo.since
      until     = [string]$scanInfo.until
    }
  }

  $isReadOnly = [bool]$req.readOnly
  $writeScopeStr = [string]$req.writeScope
  $isAutoDeclared = [bool]$req.autoDeclared
  if (-not $isAutoDeclared) {
    $isAutoDeclared = [string]::IsNullOrWhiteSpace((Get-BodyDeclaredDir ([string]$req.body)))
  }

  $writeViolation = $false
  $violationType = $null
  $violationFiles = @()
  $writeVerification = 'not_constrained'
  $warnParts = @()

  if ($isReadOnly) {
    if ($touchedFiles.Count -gt 0) {
      $writeViolation = $true
      $violationType = 'readOnly'
      $violationFiles = @($touchedFiles)
      $writeVerification = 'violation'
      $warnParts += ("本单标记只读（-ReadOnly），但检测到 $($touchedFiles.Count) 个文件被改动，请核对：" + ($touchedFiles -join '; '))
    } elseif (-not $hasTouchedTelemetry) {
      $writeVerification = 'unverified'
      $warnParts += ("只读核验说明：$([string]$req.to) 端暂未回传 touchedFiles 明细，本单只读状态记为 unverified（未核验）")
    } elseif (([string]$req.to -eq 'codex') -and ($sandboxPolicyUsed -eq 'readOnly')) {
      $writeVerification = 'sandbox_enforced'
    } elseif ($shellCmdCount -gt 0) {
      $writeVerification = 'unverified'
      $warnParts += ("只读核验说明：未见文件编辑工具写入，但执行了 $shellCmdCount 次命令行调用，记为 unverified（请按需复核）")
    } else {
      $writeVerification = 'verified_clean'
    }
  } elseif (-not [string]::IsNullOrWhiteSpace($writeScopeStr)) {
    $outOfScope = @()
    foreach ($tf in $touchedFiles) {
      if (-not (Test-PathInScope -FilePath $tf -ScopeRaw $writeScopeStr -BaseCwd $normCwd)) {
        $outOfScope += $tf
      }
    }
    if ($outOfScope.Count -gt 0) {
      $writeViolation = $true
      $violationType = 'writeScope'
      $violationFiles = @($outOfScope)
      $writeVerification = 'violation'
      $warnParts += ("本单允许写域为 '$writeScopeStr'，但检测到 $($outOfScope.Count) 个范围外文件被改动，请核对：" + ($outOfScope -join '; '))
    } elseif ($telemetryFiles.Count -eq 0) {
      # Codex 用 exec_command 写盘时 touchedFiles 恒为空数组（有字段但没内容），不能当成“没改过文件”
      if ($detectedFiles.Count -gt 0) {
        $writeVerification = 'verified_scan'
        $warnParts += ("写域核验说明：$([string]$req.to) 端未回传文件级明细，已按修改时间扫描写域，检出 $($detectedFiles.Count) 个文件改动（均在写域内）；扫描只覆盖写域目录，写域外改动不可见")
      } else {
        $writeVerification = 'unverified'
        $warnParts += ("写域核验说明：$([string]$req.to) 端暂未回传 touchedFiles 明细，且写域内没有检出本轮改动，写域合规状态记为 unverified")
      }
    } elseif ($shellCmdCount -gt 0) {
      $writeVerification = 'unverified'
    } else {
      $writeVerification = 'verified_clean'
    }
  }

  if ($isAutoDeclared) {
    $warnParts += '正文首行缺少「【池】…｜目标目录 <路径>」声明，v2.0.2 已自动补齐【自动补声明】并记入审计（后续切换硬拒后将直接拒单）'
  }
  if ($inputDrifted -and $baseDrift) {
    $warnParts += ('共享基线文件开工前检测到漂移（已通过信封提醒重读磁盘最新版）：' + [string]$baseDrift.summary)
  }

  $auditOut['writeViolation']    = $writeViolation
  $auditOut['violationType']     = $violationType
  $auditOut['violationFiles']    = @($violationFiles)
  $auditOut['writeVerification'] = $writeVerification

  # v2.9.0：原生日志成本、缓存命中率与 429 限流精算（零代理）
  $normToken = $null
  try {
    $normToken = Get-NormalizedTokenAudit -Audit $auditOut -To ([string]$req.to) -ErrorText ([string]$res.error) -OutboxStatus ([string]$res.status)
    $auditOut['tokenSummary'] = [ordered]@{
      hasUsage            = [bool]$normToken.hasUsage
      model               = $normToken.model
      usageScope          = [string]$normToken.usageScope
      inputTokens         = [long]$normToken.inputTokens
      uncachedInputTokens = [long]$normToken.uncachedInputTokens
      cacheReadTokens     = [long]$normToken.cacheReadTokens
      cacheWriteTokens    = [long]$normToken.cacheWriteTokens
      outputTokens        = [long]$normToken.outputTokens
      reasoningTokens     = [long]$normToken.reasoningTokens
      totalTokens         = [long]$normToken.totalTokens
      cacheHitRatio       = $normToken.cacheHitRatio
      contextUsedTokens   = $normToken.contextUsedTokens
      contextWindow       = $normToken.contextWindow
      costUsd             = $normToken.costUsd
      estimatedCostUsd    = $normToken.estimatedCostUsd
    }
    $auditOut['rateLimited']   = [bool]$normToken.rateLimit.hit
    $auditOut['rateLimitHits'] = [int]$normToken.rateLimit.count
    $auditOut['rateLimit']     = $normToken.rateLimit
    if ($normToken.rateLimit.hit) {
      $warnParts += ('本轮触发上游限流（429/529，命中 ' + [int]$normToken.rateLimit.count + ' 次）' + $(if ($normToken.rateLimit.detail) { '：' + [string]$normToken.rateLimit.detail } else { '' }))
    }
  } catch {
    Write-MsgLog ('token/rateLimit audit normalize warning: ' + $_.Exception.Message)
  }

  $warningText = if ($warnParts.Count -gt 0) { ($warnParts -join '；') } else { $null }

  # ---------------- v2.6.0：收口自动回执 + 阶段交卷汇总 ----------------
  # 只把“写域内本轮落盘的文件”列为产物（不把收件方随手写的临时脚本/越界文件当交付物）。
  $artifactFiles = @()
  if (-not $isReadOnly) {
    $seenArt = New-Object System.Collections.Generic.HashSet[string]
    foreach ($f in @($touchedFiles)) {
      $s = [string]$f
      if ([string]::IsNullOrWhiteSpace($s)) { continue }
      $inScope = $false
      if (-not [string]::IsNullOrWhiteSpace($writeScopeStr)) {
        try { $inScope = Test-PathInScope -FilePath $s -ScopeRaw $writeScopeStr -BaseCwd $normCwd } catch { $inScope = $false }
      } elseif ($s.StartsWith($normCwd.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        $inScope = $true
      }
      if ($inScope -and $seenArt.Add($s.ToLowerInvariant())) { $artifactFiles += $s }
    }
  }
  $errorText = if ([string]::IsNullOrWhiteSpace([string]$res.error)) { '' } else { [string]$res.error }
  $autoReceipt = $null
  $autoReceiptPath = $null
  try {
    $receiptQuality = if (([string]$res.status -eq 'done') -and (-not $writeViolation)) { 'pass' } else { 'warn' }
    $autoReceipt = New-BusAutoReceipt -MsgId $Id -Files @($artifactFiles) -Status ([string]$res.status) -Cwd $normCwd -WriteScope $writeScopeStr -GeneratedAt $finishedAt -ErrorText $errorText -Warnings @($warnParts) -Quality $receiptQuality
    $autoReceiptPath = Join-BusIdPath 'state\receipts' $Id '.json'
    Write-JsonAtomic $autoReceiptPath $autoReceipt
  } catch {
    Write-MsgLog ('auto receipt build failed: ' + $_.Exception.Message)
    $autoReceipt = $null
    $autoReceiptPath = $null
  }

  $finalCheckpoint = $null
  try {
    $finEntries = @(Get-ProgressEntries -Id $Id)
    $finStage = $null
    foreach ($pe in $finEntries) { if ([string]$pe.status -eq 'stage') { $finStage = $pe } }
    $finDueAtDt = if ($checkpointSeconds -gt 0) { $startedDt.AddSeconds($checkpointSeconds) } else { $null }
    $finDt = ConvertTo-BusDateTime $finishedAt
    $artFirst = $null; $artLast = $null
    foreach ($af in @($artifactFiles)) {
      try {
        $at = (Get-Item -LiteralPath ([string]$af) -ErrorAction Stop).LastWriteTime
        if ($null -eq $artFirst -or $at -lt $artFirst) { $artFirst = $at }
        if ($null -eq $artLast -or $at -gt $artLast) { $artLast = $at }
      } catch { }
    }
    $finStageAt = if ($finStage -and $finStage.ts) { [string]$finStage.ts } else { $null }
    $finStageComment = if ($finStage -and $finStage.comment) { [string]$finStage.comment } else { $null }
    $finNote = ''
    if ($checkpointSeconds -gt 0) {
      if ($finStage) { $finNote = '已收到阶段交付（stage）回执' }
      elseif ($finDt -ge $finDueAtDt -and $artifactFiles.Count -gt 0) { $finNote = ('到过阶段交卷点，写域内有 ' + $artifactFiles.Count + ' 个文件落盘，但未收到显式 stage 回执') }
      elseif ($finDt -ge $finDueAtDt) { $finNote = '到过阶段交卷点，未见新落盘文件，也未收到 stage 回执' }
      else { $finNote = '本轮在阶段交卷点之前完成，无需阶段交付' }
    }
    $finalCheckpoint = [ordered]@{
      enabled         = ($checkpointSeconds -gt 0)
      minutes         = $checkpointMinutes
      seconds         = $checkpointSeconds
      dueAt           = $(if ($finDueAtDt) { $finDueAtDt.ToString('o') } else { $null })
      due             = [bool]($checkpointSeconds -gt 0 -and ($finDt -ge $finDueAtDt))
      stageReported   = [bool]($null -ne $finStage)
      stageReportedAt = $finStageAt
      stageComment    = $finStageComment
      artifactCount   = @($artifactFiles).Count
      firstArtifactAt = $(if ($artFirst) { $artFirst.ToString('o') } else { $null })
      lastArtifactAt  = $(if ($artLast) { $artLast.ToString('o') } else { $null })
      note            = $finNote
    }
  } catch { Write-MsgLog ('checkpoint summary failed: ' + $_.Exception.Message) }

  # ---------------- v2.8.0：收口清理未消费引导 + 失败/违规自动暂停同会话后续排队 ----------------
  try { Expire-PendingSteers -Id $Id | Out-Null } catch { }
  $finalSteers = @()
  try {
    $finalSteers = @(Get-SteerEntries -Id $Id | ForEach-Object {
      [ordered]@{
        steerId          = [string]$_.steerId
        from             = [string]$_.from
        status           = [string]$_.status
        createdAt        = [string]$_.createdAt
        appliedAt        = $_.appliedAt
        appliedAtSeconds = $_.appliedAtSeconds
        error            = $_.error
      }
    })
  } catch { $finalSteers = @() }

  $queuePaused = $false
  $queuePauseReason = $null
  $queuePausedIds = @()
  $shouldPauseQueue = ($script:QueuePauseOnFailure -and ([string]$res.status -eq 'error')) -or ($script:QueuePauseOnWriteViolation -and $writeViolation)
  if ($shouldPauseQueue) {
    try {
      # 此时 workerPath 尚未删除，daemon 不会抢走同会话仍在 inbox 排队的后续消息
      $waitingItems = @(Get-QueuedSessionInboxItems -SessionKey $sessionKey)
      if ($waitingItems.Count -gt 0) {
        $queuePausedIds = @($waitingItems | ForEach-Object { [string]$_.id })
        $causeDesc = if ($writeViolation) { '检测到写域/只读违规' } else { ('执行失败（' + $(if ($res.failedPhase) { [string]$res.failedPhase } else { 'error' }) + '）') }
        $queuePauseReason = ("上一轮 {0} {1}，已自动暂停同会话后续 {2} 条排队指令（{3}）；请核查后用 agentmsg.ps1 queue resume 或 queue recall 处理" -f $Id, $causeDesc, $waitingItems.Count, ($queuePausedIds -join '、'))
        Set-SessionQueuePaused -SessionKey $sessionKey -TriggerMsgId $Id -Reason $queuePauseReason -TriggerStatus ([string]$res.status) -TriggerPhase ([string]$res.failedPhase) -WriteViolation $writeViolation -QueuedIds $queuePausedIds | Out-Null
        $queuePaused = $true
        Append-Ledger ([ordered]@{
          ts          = $finishedAt
          event       = 'queue_paused'
          id          = $Id
          sessionKey  = $sessionKey
          queuedCount = $waitingItems.Count
          queuedIds   = $queuePausedIds
          reason      = $queuePauseReason
        })
        Write-MsgLog ("queue auto-paused: session={0} waiting={1} reason={2}" -f $sessionKey, $waitingItems.Count, $queuePauseReason)
      }
    } catch {
      Write-MsgLog ('queue auto-pause warning: ' + $_.Exception.Message)
    }
  }

  $out = [ordered]@{
    id                     = [string]$req.id
    from                   = [string]$req.from
    to                     = [string]$req.to
    type                   = [string]$req.type
    action                 = $(if ($req.action) { [string]$req.action } else { 'task' })
    root                   = [string]$req.root
    parent                 = [string]$req.parent
    depth                  = [int]$req.depth
    maxDepth               = [int]$req.maxDepth
    reworkRound            = $(if ($req.reworkRound) { [int]$req.reworkRound } else { 0 })
    cwd                    = $normCwd
    autoDeclared           = $isAutoDeclared
    poolDeclarationMissing = $isAutoDeclared
    readOnly               = $isReadOnly
    writeScope             = $writeScopeStr
    blind                  = [bool]$req.blind
    blindInputs            = $(if ($req.blindInputs) { @($req.blindInputs) } else { @() })
    denyPaths              = $(if ($req.denyPaths) { @($req.denyPaths) } else { @() })
    baseFiles              = @($reqBaseFiles)
    onBaseDrift            = $driftPolicy
    inputDrifted           = $inputDrifted
    baseDrift              = $baseDrift
    forFile                = $(if ($req.PSObject.Properties['forFile']) { $req.forFile } else { $null })
    memoryFile             = $(if ($req.PSObject.Properties['memoryFile']) { $req.memoryFile } else { $null })
    memoryFileInherited    = $(if ($req.PSObject.Properties['memoryFileInherited']) { [bool]$req.memoryFileInherited } else { $false })
    memoryFileSourceMsgId  = $(if ($req.PSObject.Properties['memoryFileSourceMsgId']) { $req.memoryFileSourceMsgId } else { $null })
    rateLimited            = $(if ($normToken) { [bool]$normToken.rateLimit.hit } else { $false })
    rateLimitHits          = $(if ($normToken) { [int]$normToken.rateLimit.count } else { 0 })
    cacheHitRatio          = $(if ($normToken) { $normToken.cacheHitRatio } else { $null })
    estimatedCostUsd       = $(if ($normToken) { $normToken.estimatedCostUsd } else { $null })
    mergedFrom             = $(if ($req.mergedFrom) { @($req.mergedFrom) } else { @() })
    incompleteBrief        = [bool]$req.incompleteBrief
    brief                  = $(if ($req.brief) { $req.brief } else { $null })
    taskTag                = [string]$req.taskTag
    taskScope              = $taskScope
    callerSession          = [string]$req.callerSession
    timeoutMinutes         = $timeoutMinutes
    handInSeconds          = $handInSeconds
    checkpointMinutes      = $checkpointMinutes
    checkpoint             = $finalCheckpoint
    steersCount            = $finalSteers.Count
    steers                 = @($finalSteers)
    queuePaused            = $queuePaused
    queuePauseReason       = $queuePauseReason
    queuePausedIds         = @($queuePausedIds)
    status                 = [string]$res.status
    phase                  = 'finished'
    failedPhase            = $(if ([string]$res.status -ne 'done') { [string]$res.failedPhase } else { $null })
    sessionId              = $res.sessionId
    reusedSession          = $actualReused
    fallbackRetry          = $fallbackRetry
    sessionKey             = $sessionKey
    sessionTurnCount       = $(if ($sessionEntry) { [int]$sessionEntry.turnCount } else { $null })
    sessionBatch           = $sessionBatch
    autoHandoff            = [bool]$autoHandoff
    handoffReason          = $(if ($autoHandoff) { $handoffReason } else { $null })
    sessionHealthWarning   = $sessionWarn
    writeViolation         = $writeViolation
    violation              = $violationType
    writeVerification      = $writeVerification
    warning                = $warningText
    nativeLogPath          = $res.nativeLogPath
    receiptPath            = $autoReceiptPath
    receipt                = $(if ($autoReceipt) { [ordered]@{ autoGenerated = $true; artifactCount = [int]$autoReceipt.artifactCount; generatedAt = [string]$autoReceipt.generatedAt; outcome = [string]$autoReceipt.outcome; quality = [string]$autoReceipt.quality } } else { $null })
    audit                  = $auditOut
    reply                  = $res.reply
    error                  = $(if ([string]::IsNullOrWhiteSpace([string]$res.error)) { $null } else { [string]$res.error })
    startedAt              = $startedAt
    finishedAt             = $finishedAt
    durationSeconds        = $durationSec
  }
  Write-JsonAtomic (Join-BusIdPath 'queue\outbox' $Id '.json') $out
  Write-MsgLog ("deliver done: status={0} reused={1} fallback={2} dur={3}s session={4} writeViol={5} verif={6} touchSrc={7} touched={8}" -f $out.status, $actualReused, $fallbackRetry, $durationSec, $out.sessionId, $writeViolation, $writeVerification, $touchSource, $touchedFiles.Count)

  $rec = Get-MsgRecord $Id
  if ($rec) {
    $rec | Add-Member -Force -NotePropertyName status -NotePropertyValue ([string]$res.status)
    $rec | Add-Member -Force -NotePropertyName sessionId -NotePropertyValue $res.sessionId
    $rec | Add-Member -Force -NotePropertyName reusedSession -NotePropertyValue $actualReused
    $rec | Add-Member -Force -NotePropertyName fallbackRetry -NotePropertyValue $fallbackRetry
    $rec | Add-Member -Force -NotePropertyName autoDeclared -NotePropertyValue $isAutoDeclared
    $rec | Add-Member -Force -NotePropertyName poolDeclarationMissing -NotePropertyValue $isAutoDeclared
    $rec | Add-Member -Force -NotePropertyName writeViolation -NotePropertyValue $writeViolation
    $rec | Add-Member -Force -NotePropertyName violation -NotePropertyValue $violationType
    $rec | Add-Member -Force -NotePropertyName writeVerification -NotePropertyValue $writeVerification
    $rec | Add-Member -Force -NotePropertyName finishedAt -NotePropertyValue $finishedAt
    $rec | Add-Member -Force -NotePropertyName durationSeconds -NotePropertyValue $durationSec
    $rec | Add-Member -Force -NotePropertyName nativeLogPath -NotePropertyValue $res.nativeLogPath
    $rec | Add-Member -Force -NotePropertyName receiptPath -NotePropertyValue $autoReceiptPath
    $rec | Add-Member -Force -NotePropertyName inputDrifted -NotePropertyValue $inputDrifted
    $rec | Add-Member -Force -NotePropertyName rateLimited -NotePropertyValue $(if ($normToken) { [bool]$normToken.rateLimit.hit } else { $false })
    $rec | Add-Member -Force -NotePropertyName error -NotePropertyValue $out.error
    Save-MsgRecord $rec
  }

  Append-Ledger ([ordered]@{
    ts                     = $finishedAt
    event                  = 'finished'
    id                     = [string]$req.id
    from                   = [string]$req.from
    to                     = [string]$req.to
    action                 = $out.action
    status                 = [string]$res.status
    failedPhase            = $out.failedPhase
    depth                  = [int]$req.depth
    reworkRound            = $out.reworkRound
    root                   = [string]$req.root
    cwd                    = $normCwd
    autoDeclared           = $isAutoDeclared
    poolDeclarationMissing = $isAutoDeclared
    readOnly               = $isReadOnly
    writeScope             = $writeScopeStr
    writeViolation         = $writeViolation
    violation              = $violationType
    writeVerification      = $writeVerification
    inputDrifted           = $inputDrifted
    forFile                = $out.forFile
    rateLimited            = $out.rateLimited
    rateLimitHits          = $out.rateLimitHits
    cacheHitRatio          = $out.cacheHitRatio
    costUsd                = $(if ($normToken) { $normToken.costUsd } else { $null })
    taskTag                = [string]$req.taskTag
    taskScope              = $taskScope
    sessionKey             = $sessionKey
    sessionId              = $res.sessionId
    mergedFromCount        = @($out.mergedFrom).Count
    incompleteBrief        = [bool]$req.incompleteBrief
    timeoutMinutes         = $timeoutMinutes
    checkpointMinutes      = $checkpointMinutes
    steersCount            = $finalSteers.Count
    queuePaused            = $queuePaused
    artifactCount          = @($artifactFiles).Count
    receiptPath            = $autoReceiptPath
    reusedSession          = $actualReused
    sessionTurnCount       = $out.sessionTurnCount
    durationSeconds        = $durationSec
    nativeLogPath          = $res.nativeLogPath
    touchedFiles           = $touchedFiles
  })

  try { Move-Item -LiteralPath $reqPath -Destination (Join-BusIdPath 'queue\done' $Id '.json') -Force } catch { }
} finally {
  try { if (Test-Path -LiteralPath $workerPath) { Remove-Item -LiteralPath $workerPath -Force -ErrorAction SilentlyContinue } } catch { }
}
exit 0
