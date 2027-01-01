# bus-daemon.ps1 — AGENT-BUS v2 常驻投递者
# 职责：
#   1. 单实例保活（命名互斥锁 + PID 命令行核验）
#   2. 轮询 queue\inbox，登记 state\msgs 与 ledger.jsonl（唯一账本写入者）
#   3. 严格按 (sessionKey / target@cwd) 串行排单，杜绝并发 resume 撕裂同一会话
#   4. 派生 deliver-one.ps1 并追踪活跃 worker；定期回收僵死任务（完整更新 outbox/msgs/ledger）
#   5. PAUSE 仅在状态切换时记录日志，避免刷屏

param(
  [int]$IntervalMs = 1000
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib.ps1')
Ensure-BusDirs

# ---------- 严格单实例（命名互斥锁 + 锁文件） ----------
$singletonMutex = New-Object System.Threading.Mutex($false, 'Local\AgentBus_DaemonSingleton')
$hasSingleton = $false
try {
  try {
    $hasSingleton = $singletonMutex.WaitOne(0)
  } catch [System.Threading.AbandonedMutexException] {
    $hasSingleton = $true
  }
  if (-not $hasSingleton) { exit 0 }

  # 二次保险：若已有其他 bus-daemon.ps1 进程在跑，安静退出
  $others = @(Get-BusDaemonProcesses)
  if ($others.Count -gt 0) { exit 0 }

  $lockFile = Join-Bus 'state\daemon.lock'
  Write-TextAtomic $lockFile ([string]$PID)

  $script:startedAt     = (Get-Date).ToString('o')
  $script:activeWorkers = @{}   # msgId -> @{ pid, sessionKey, scopeKey, to, startedAt }
  $script:mergedAway = @{}      # v2.4.0：已被合并进别条的消息文件名，本轮扫描直接跳过
  $script:loggedPausedSessions = @{} # v2.8.0：已记过“会话队列暂停”日志的 sessionKey，避免刷屏
  $script:wasPaused     = $false
  $script:lastSweep     = (Get-Date).AddMinutes(-5)

  # v2.10.1（P1-3）：bus.config.json 热重载——主循环跟踪文件 LastWriteTimeUtc + 长度，变化时重载配置（失败保留旧配置）
  $script:cfgWatchPath = Join-Bus 'bus.config.json'
  function Get-BusConfigStamp {
    try {
      if (Test-Path -LiteralPath $script:cfgWatchPath -PathType Leaf) {
        $fi = Get-Item -LiteralPath $script:cfgWatchPath
        return ([string]$fi.LastWriteTimeUtc.Ticks + ':' + [string]$fi.Length)
      }
      return 'missing'
    } catch { return 'error' }
  }
  $script:cfgStamp = Get-BusConfigStamp
  function Update-BusConfigHotReload {
    $nowStamp = Get-BusConfigStamp
    if ($nowStamp -eq $script:cfgStamp) { return }
    $script:cfgStamp = $nowStamp
    try {
      Invoke-BusConfigReload
      Write-DaemonLog ("CONFIG reloaded: agents={0} workPool={1} roots={2} generalPool={3} timeouts.dsh={4}" -f ($script:Agents -join '/'), $script:WorkPoolName, (@($script:WorkPoolRoots) -join ' / '), $script:GeneralPoolName, [int]$script:DefaultTimeoutMinutes['dsh'])
    } catch {
      Write-DaemonLog ('CONFIG reload failed, kept previous config: ' + $_.Exception.Message)
    }
  }

  function Write-Heartbeat {
    $pausedSessCnt = 0
    try { $pausedSessCnt = (Read-SessionQueuePauses -AllowCorrupt).pauses.Count } catch { $pausedSessCnt = 0 }
    $hb = [ordered]@{
      version        = $script:BusVersion
      pid            = $PID
      startedAt      = $script:startedAt
      lastBeat       = (Get-Date).ToString('o')
      intervalMs     = $IntervalMs
      host           = $env:COMPUTERNAME
      activeWorkers  = $script:activeWorkers.Count
      paused         = (Test-Pause)
      pausedSessions = $pausedSessCnt
    }
    Write-JsonAtomic (Join-Bus 'state\daemon.json') $hb
  }

  # v2.3.5（F-02）：字段类型畸形不得抛异常打断整轮扫描，一律回落默认值
  function ConvertTo-SafeInt {
    param($Val, [int]$Default = 0)
    if ($null -eq $Val) { return $Default }
    try { return [int]$Val } catch { return $Default }
  }

  function Move-ToFailed {
    param([string]$Path, [string]$Reason)
    $name = [System.IO.Path]::GetFileName($Path)
    $dest = Join-Bus ('queue\failed\' + $name)
    if (Test-Path -LiteralPath $dest) {
      $stem = [System.IO.Path]::GetFileNameWithoutExtension($name)
      $dest = Join-Bus ('queue\failed\' + $stem + '.' + (Get-Date -Format 'yyyyMMddHHmmss') + '.json')
    }
    try { Move-Item -LiteralPath $Path -Destination $dest -Force } catch { }
    Write-DaemonLog ("REJECT {0} :: {1}" -f $name, $Reason)
  }

  function Ensure-SentRecorded {
    param($Req)
    if (-not $Req -or -not $Req.id) { return }
    $id = [string]$Req.id
    if (-not (Test-SafeBusId $id)) { return }
    $msgPath = Join-BusIdPath 'state\msgs' $id '.json'
    if (-not (Test-Path -LiteralPath $msgPath)) {
      Save-MsgRecord $Req
      Append-Ledger ([ordered]@{
        ts                     = $(if ($Req.created) { Format-BusTimestamp $Req.created } else { (Get-Date).ToString('o') })
        event                  = 'sent'
        id                     = $id
        from                   = [string]$Req.from
        to                     = [string]$Req.to
        action                 = $(if ($Req.action) { [string]$Req.action } else { 'task' })
        depth                  = (ConvertTo-SafeInt $Req.depth 0)
        maxDepth               = (ConvertTo-SafeInt $Req.maxDepth 0)
        root                   = [string]$Req.root
        parent                 = [string]$Req.parent
        cwd                    = (Normalize-BusPath ([string]$Req.cwd))
        autoDeclared           = [bool]$Req.autoDeclared
        poolDeclarationMissing = [bool]$Req.poolDeclarationMissing
        readOnly               = [bool]$Req.readOnly
        writeScope             = [string]$Req.writeScope
        taskTag                = [string]$Req.taskTag
        callerSession          = [string]$Req.callerSession
        type                   = [string]$Req.type
      })
    }
  }

  function Write-RejectOutbox {
    param($Req, [string]$Reason)
    if (-not $Req -or -not $Req.id) { return }
    $id = [string]$Req.id
    if (-not (Test-SafeBusId $id)) {
      $safeId = (($id -replace '[\r\n]', ' ').Trim())
      if ($safeId.Length -gt 120) { $safeId = $safeId.Substring(0, 120) + '…' }
      Write-DaemonLog ("REJECT invalid-id :: {0} :: {1}" -f $safeId, $Reason)
      return
    }
    $now = (Get-Date).ToString('o')
    $out = [ordered]@{
      id = $id; from = [string]$Req.from; to = [string]$Req.to
      type = [string]$Req.type
      action = $(if ($Req.action) { [string]$Req.action } else { 'task' })
      root = [string]$Req.root; parent = [string]$Req.parent
      depth = (ConvertTo-SafeInt $Req.depth 0); maxDepth = (ConvertTo-SafeInt $Req.maxDepth 0)
      cwd = (Normalize-BusPath ([string]$Req.cwd))
      taskTag = [string]$Req.taskTag
      status = 'error'; phase = 'finished'; failedPhase = 'guard'; sessionId = $null
      reply = $null; error = ('投递被拒：' + $Reason)
      startedAt = $now; finishedAt = $now
    }
    Write-JsonAtomic (Join-BusIdPath 'queue\outbox' $id '.json') $out
    $rec = Get-MsgRecord $id
    if ($rec) {
      $rec | Add-Member -Force -NotePropertyName status -NotePropertyValue 'rejected'
      $rec | Add-Member -Force -NotePropertyName error -NotePropertyValue $Reason
      $rec | Add-Member -Force -NotePropertyName finishedAt -NotePropertyValue $now
      Save-MsgRecord $rec
    }
    Append-Ledger ([ordered]@{
      ts = $now; event = 'rejected'; id = $id
      from = [string]$Req.from; to = [string]$Req.to
      action = $(if ($Req.action) { [string]$Req.action } else { 'task' })
      root = [string]$Req.root; reason = $Reason
    })
  }

  function Test-WorkerProcessAlive {
    param([int]$PidVal, $StartedAt)
    if ($PidVal -le 0) { return $false }
    $proc = Get-Process -Id $PidVal -ErrorAction SilentlyContinue
    if (-not $proc) { return $false }
    if ($proc.ProcessName -notmatch '^(pwsh|powershell)$') { return $false }
    if ($StartedAt) {
      try {
        $wStart = ConvertTo-BusDateTime $StartedAt
        # 若该 PID 的启动时间晚于 worker 登记时间 15 秒以上，说明原 worker 已退出且 PID 被复用
        if ($proc.StartTime -gt $wStart.AddSeconds(15)) { return $false }
      } catch { }
    }
    return $true
  }

  function Sync-ActiveWorkers {
    # 清理已退出的 worker 记录（含 PID 复用防护）
    $keys = @($script:activeWorkers.Keys)
    foreach ($k in $keys) {
      $w = $script:activeWorkers[$k]
      $alive = Test-WorkerProcessAlive -PidVal ([int]$w.pid) -StartedAt $w.startedAt
      $stillInProc = Test-Path -LiteralPath (Join-Bus ("queue\processing\$k.json"))
      if ((-not $alive) -or (-not $stillInProc)) {
        $script:activeWorkers.Remove($k)
      }
    }
    # 合并磁盘 state\workers\*.json（覆盖守护重启后仍在跑的 deliver-one）
    $wFiles = Get-ChildItem -LiteralPath (Join-Bus 'state\workers') -Filter '*.json' -File -ErrorAction SilentlyContinue
    foreach ($wf in $wFiles) {
      $info = Read-JsonFile $wf.FullName
      if (-not $info -or -not $info.id) { continue }
      $wid = [string]$info.id
      $wpid = [int]$info.pid
      $wStarted = Format-BusTimestamp $info.startedAt
      $alive = Test-WorkerProcessAlive -PidVal $wpid -StartedAt $wStarted
      if ($alive) {
        $script:activeWorkers[$wid] = @{
          pid        = $wpid
          sessionKey = [string]$info.sessionKey
          scopeKey   = [string]$info.scopeKey
          to         = [string]$info.to
          startedAt  = $wStarted
        }
      } else {
        try { Remove-Item -LiteralPath $wf.FullName -Force -ErrorAction SilentlyContinue } catch { }
      }
    }
  }

  function Test-ScopeBusy {
    param([string]$SessionKey, [string]$ScopeKey)
    foreach ($w in $script:activeWorkers.Values) {
      if ($w.sessionKey -eq $SessionKey -or $w.scopeKey -eq $ScopeKey) {
        return $true
      }
    }
    return $false
  }

  function Recover-StaleProcessing {
    $stale = Get-ChildItem -LiteralPath (Join-Bus 'queue\processing') -Filter '*.json' -File -ErrorAction SilentlyContinue
    foreach ($s in $stale) {
      $id = [System.IO.Path]::GetFileNameWithoutExtension($s.Name)
      if (-not (Test-SafeBusId $id)) {
        Move-ToFailed $s.FullName '非法消息 id'
        continue
      }
      if ($script:activeWorkers.ContainsKey($id)) { continue }

      $req = Read-JsonFile $s.FullName
      $rec = Get-MsgRecord $id
      $refTime = $null
      if ($rec -and $rec.acceptedAt) {
        try { $refTime = ConvertTo-BusDateTime $rec.acceptedAt } catch { }
      }
      if (-not $refTime -and $req -and $req.created) {
        try { $refTime = ConvertTo-BusDateTime $req.created } catch { }
      }
      if (-not $refTime) { $refTime = $s.LastWriteTime }

      # 给刚派生、还没写出 state\workers\<id>.json 的进程留 45 秒宽限期
      $ageSec = (Get-Date).Subtract($refTime).TotalSeconds
      if ($ageSec -lt 45) { continue }

      # 再检查有没有 deliver-one.ps1 正在处理这个 id
      $runningDeliver = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        ($_.Name -match '^(powershell|pwsh)(\.exe)?$') -and
        $_.CommandLine -and
        ($_.CommandLine -match '(?i)(?:^|\s)-File\s+["'']?[^"'']*deliver-one\.ps1') -and
        ($_.CommandLine -match [regex]::Escape($id))
      })
      if ($runningDeliver.Count -gt 0) { continue }

      $now = (Get-Date).ToString('o')
      $reason = "投递进程已中断或异常退出（无存活 deliver-one worker，已停留 $([math]::Round($ageSec,0)) 秒）"
      Write-DaemonLog ("RECOVER {0} :: {1}" -f $id, $reason)

      # 若 outbox 已经 finished，直接挪到 done 即可；否则完整写 interrupted 错误闭环
      $existingOut = Read-JsonFile (Join-BusIdPath 'queue\outbox' $id '.json')
      if ($existingOut -and ([string]$existingOut.status -ne 'running')) {
        try { Move-Item -LiteralPath $s.FullName -Destination (Join-Bus ("queue\done\$($s.Name)")) -Force } catch { }
        continue
      }

      if ($req) {
        $out = [ordered]@{
          id = $id; from = [string]$req.from; to = [string]$req.to
          type = [string]$req.type
          action = $(if ($req.action) { [string]$req.action } else { 'task' })
          root = [string]$req.root; parent = [string]$req.parent
          depth = (ConvertTo-SafeInt $req.depth 0); maxDepth = (ConvertTo-SafeInt $req.maxDepth 0)
          cwd = (Normalize-BusPath ([string]$req.cwd))
          taskTag = [string]$req.taskTag
          status = 'error'; phase = 'interrupted'; failedPhase = 'worker_lost'; sessionId = $null
          reply = $null; error = $reason
          startedAt = $(if ($rec -and $rec.acceptedAt) { Format-BusTimestamp $rec.acceptedAt } else { $now })
          finishedAt = $now
        }
        Write-JsonAtomic (Join-BusIdPath 'queue\outbox' $id '.json') $out
        Clear-SeenDedup $req
        # v2.8.0：异常中断回收时，若同会话还有排队指令，自动暂停防连环翻车
        if ($script:QueuePauseOnFailure) {
          try {
            $recScope = Get-SessionTaskScope ([string]$req.taskTag) ([string]$req.root)
            $recSKey = Get-SessionKey ([string]$req.from) ([string]$req.to) (Normalize-BusPath ([string]$req.cwd)) $recScope
            $waiting = @(Get-QueuedSessionInboxItems -SessionKey $recSKey)
            if ($waiting.Count -gt 0) {
              $qpReason = ("上一轮 {0} 异常中断（worker_lost），已自动暂停同会话后续 {1} 条排队指令；请核查后用 queue resume 或 queue recall 处理" -f $id, $waiting.Count)
              Set-SessionQueuePaused -SessionKey $recSKey -TriggerMsgId $id -Reason $qpReason -TriggerStatus 'error' -TriggerPhase 'worker_lost' -QueuedIds @($waiting | ForEach-Object { $_.id }) | Out-Null
              Append-Ledger ([ordered]@{ ts = $now; event = 'queue_paused'; id = $id; sessionKey = $recSKey; queuedCount = $waiting.Count; reason = $qpReason })
              Write-DaemonLog ("QUEUE PAUSED (recover) session={0} trigger={1} waiting={2}" -f $recSKey, $id, $waiting.Count)
            }
          } catch { }
        }
      }
      if ($rec) {
        $rec | Add-Member -Force -NotePropertyName status -NotePropertyValue 'interrupted'
        $rec | Add-Member -Force -NotePropertyName error -NotePropertyValue $reason
        $rec | Add-Member -Force -NotePropertyName finishedAt -NotePropertyValue $now
        Save-MsgRecord $rec
      }
      Append-Ledger ([ordered]@{
        ts = $now; event = 'interrupted'; id = $id
        from = $(if ($req) { [string]$req.from } else { '' })
        to = $(if ($req) { [string]$req.to } else { '' })
        root = $(if ($req) { [string]$req.root } else { '' })
        reason = $reason
      })
      Move-ToFailed $s.FullName $reason
    }
  }

  # v2.4.0：同链补丁合并。
  # 场景：一条 task 还在跑，期间又投了 2~3 条 followup/amend（报告里 10:57:46 / 10:57:48 那种）。
  # 这些单本来会各占一轮（收件方要退回重做两次）；现在在会话空出来、正要派第一条时，
  # 把窗口内还在排队、同 root 的补丁并进这一条正文，其余记 status=merged 并归档。
  function Merge-QueuedFollowups {
    param($Req, [System.IO.FileInfo]$SelfFile, [string]$SessionKey)
    if ($script:FollowupMergeMinutes -le 0) { return $null }
    if (@('followup', 'amend') -notcontains [string]$Req.action) { return $null }
    $inbox = Join-Bus 'queue\inbox'
    if (-not (Test-Path -LiteralPath $inbox)) { return $null }
    try { $selfCreated = ConvertTo-BusDateTime ([string]$Req.created) } catch { $selfCreated = $SelfFile.LastWriteTime }

    $cands = @()
    foreach ($g in (Get-ChildItem -LiteralPath $inbox -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
      if ($g.FullName -eq $SelfFile.FullName) { continue }
      if ($script:mergedAway.ContainsKey($g.Name)) { continue }
      $r = $null
      try { $r = Read-JsonFile $g.FullName } catch { continue }
      if (-not $r) { continue }
      if (@('followup', 'amend') -notcontains [string]$r.action) { continue }
      if ([string]$r.root -ne [string]$Req.root) { continue }
      if ([string]$r.from -ne [string]$Req.from) { continue }
      try { $c = ConvertTo-BusDateTime ([string]$r.created) } catch { $c = $g.LastWriteTime }
      if ([math]::Abs(($c - $selfCreated).TotalMinutes) -gt $script:FollowupMergeMinutes) { continue }
      $cands += [pscustomobject]@{ file = $g; req = $r; created = $c }
    }
    if ($cands.Count -eq 0) { return $null }
    $cands = @($cands | Sort-Object created)
    if ($cands.Count -gt $script:FollowupMergeMaxCount) {
      $cands = @($cands | Select-Object -First $script:FollowupMergeMaxCount)
    }

    $additions = @()
    foreach ($c in $cands) {
      $additions += [ordered]@{
        id           = [string]$c.req.id
        body         = [string]$c.req.body
        createdLabel = $c.created.ToString('HH:mm:ss')
      }
    }
    $merged = New-MergedBody -HeadBody ([string]$Req.body) -Additions $additions -MaxChars $script:BodyMaxChars
    $applied = @($merged.applied)
    if ($applied.Count -eq 0) { return $null }

    $Req | Add-Member -Force -NotePropertyName body -NotePropertyValue ([string]$merged.body)
    $Req | Add-Member -Force -NotePropertyName mergedFrom -NotePropertyValue @($applied)
    $Req | Add-Member -Force -NotePropertyName mergedAt -NotePropertyValue ((Get-Date).ToString('o'))

    $now = (Get-Date).ToString('o')
    foreach ($mid in $applied) {
      $c = $cands | Where-Object { [string]$_.req.id -eq $mid } | Select-Object -First 1
      if (-not $c) { continue }
      $script:mergedAway[$c.file.Name] = $true
      Ensure-SentRecorded $c.req | Out-Null
      $rec2 = Get-MsgRecord $mid
      if ($rec2) {
        $rec2 | Add-Member -Force -NotePropertyName status -NotePropertyValue 'merged'
        $rec2 | Add-Member -Force -NotePropertyName mergedInto -NotePropertyValue ([string]$Req.id)
        $rec2 | Add-Member -Force -NotePropertyName finishedAt -NotePropertyValue $now
        Save-MsgRecord $rec2 | Out-Null
      }
      Write-JsonAtomic (Join-BusIdPath 'queue\outbox' $mid '.json') ([ordered]@{
        id              = $mid
        from            = [string]$c.req.from
        to              = [string]$c.req.to
        type            = [string]$c.req.type
        action          = [string]$c.req.action
        root            = [string]$c.req.root
        parent          = [string]$c.req.parent
        cwd             = (Normalize-BusPath ([string]$c.req.cwd))
        taskTag         = [string]$c.req.taskTag
        sessionKey      = $SessionKey
        status          = 'merged'
        phase           = 'finished'
        failedPhase     = $null
        sessionId       = $null
        reply           = $null
        mergedInto      = [string]$Req.id
        error           = ('已合并进 ' + [string]$Req.id + '：同链补丁在 ' + $script:FollowupMergeMinutes + ' 分钟内排队，总线并成一轮派单，避免收件方退回重做两次')
        startedAt       = $now
        finishedAt      = $now
        durationSeconds = 0
      }) | Out-Null
      Append-Ledger ([ordered]@{
        ts         = $now
        event      = 'merged'
        id         = $mid
        mergedInto = [string]$Req.id
        root       = [string]$c.req.root
        sessionKey = $SessionKey
      }) | Out-Null
      try {
        Move-Item -LiteralPath $c.file.FullName -Destination (Join-Bus ('queue\done\' + $c.file.Name)) -Force -ErrorAction Stop
      } catch {
        $script:mergedAway.Remove($c.file.Name)
        continue
      }
      Write-DaemonLog ("MERGE {0} -> {1}  action={2}" -f $mid, [string]$Req.id, [string]$c.req.action)
    }
    if (@($Req.mergedFrom).Count -eq 0) { return $null }
    return $Req
  }

  function Invoke-Scan {
    Sync-ActiveWorkers
    $inbox = Join-Bus 'queue\inbox'
    $files = @()
    try {
      $files = Get-ChildItem -LiteralPath $inbox -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime, Name
    } catch { return }

    foreach ($f in $files) {
      $name = $f.Name
      if ($name.StartsWith('.')) { continue }
      if ($script:mergedAway.ContainsKey($name)) { continue }

      # v2.3.5（F-02）：逐文件异常隔离 —— 单条畸形消息只能坏它自己
      try {
      $req = Read-JsonFile $f.FullName
      if (-not $req) {
        Move-ToFailed $f.FullName 'JSON 无法解析'
        continue
      }

      $id = [string]$req.id
      if (-not (Test-SafeBusId $id)) {
        Write-RejectOutbox $req '非法消息 id'
        Move-ToFailed $f.FullName '非法消息 id'
        continue
      }
      if (($id + '.json') -ne $name) {
        Write-RejectOutbox $req 'id 与文件名不一致'
        Move-ToFailed $f.FullName 'id 与文件名不一致'
        continue
      }

      # 统一规范化 cwd 与首行池声明标记（兼容未经过 agentmsg.ps1 的原始投递）
      $normCwd = Normalize-BusPath ([string]$req.cwd)
      $req | Add-Member -Force -NotePropertyName cwd -NotePropertyValue $normCwd
      if (-not $req.action) { $req | Add-Member -Force -NotePropertyName action -NotePropertyValue 'task' }
      $declCheck = Get-BodyDeclaredDir ([string]$req.body)
      $isAutoDecl = [string]::IsNullOrWhiteSpace($declCheck)
      $req | Add-Member -Force -NotePropertyName autoDeclared -NotePropertyValue $isAutoDecl
      $req | Add-Member -Force -NotePropertyName poolDeclarationMissing -NotePropertyValue $isAutoDecl

      # 首次见到即落盘 state\msgs 并写 sent 账本
      Ensure-SentRecorded $req

      # 串行锁检查：同一 (sessionKey) 或同一 (to@cwd) 有活跃任务时留在 inbox 排队，不抢单也不拒单
      # v2.2.0：sessionKey 升任务级（TaskTag 优先，否则 root），不同任务不共用会话
      $taskScope = Get-SessionTaskScope ([string]$req.taskTag) ([string]$req.root)
      $sKey = Get-SessionKey ([string]$req.from) ([string]$req.to) $normCwd $taskScope
      $scopeKey = Get-TargetScopeKey ([string]$req.to) $normCwd
      if (Test-ScopeBusy -SessionKey $sKey -ScopeKey $scopeKey) {
        continue
      }

      # v2.8.0：同会话队列暂停检查（上一轮失败/写域越界或手工暂停时，后续排队单留在 inbox 等人工确认）
      $qPause = Get-SessionQueuePause -SessionKey $sKey
      if ($qPause) {
        if (-not $script:loggedPausedSessions.ContainsKey($sKey)) {
          $script:loggedPausedSessions[$sKey] = $true
          Write-DaemonLog ("QUEUE PAUSED hold {0}  session={1}  reason={2}" -f $id, $sKey, [string]$qPause.reason)
        }
        continue
      } elseif ($script:loggedPausedSessions.ContainsKey($sKey)) {
        $script:loggedPausedSessions.Remove($sKey)
      }

      $err = Test-MsgGuard $req
      if ($err) {
        Write-RejectOutbox $req $err
        Move-ToFailed $f.FullName $err
        continue
      }

      # v2.4.0：同链排队补丁合并（只在会话已空、马上要派单时做；被合并的单记 status=merged）
      try {
        $mergedReq = Merge-QueuedFollowups -Req $req -SelfFile $f -SessionKey $sKey
        if ($mergedReq -and ($mergedReq -is [System.Collections.IDictionary])) { $req = $mergedReq }
      } catch {
        Write-DaemonLog ("MERGE ERROR {0} :: {1}" -f $id, $_.Exception.Message)
      }

      # 抢单：移到 processing
      $dest = Join-Bus ('queue\processing\' + $name)
      try {
        Move-Item -LiteralPath $f.FullName -Destination $dest -Force -ErrorAction Stop
      } catch {
        continue
      }

      # 计算返工轮次写入记录与请求文件
      if ([string]$req.action -eq 'rework') {
        $rootStatePre = Read-JsonFile (Join-BusIdPath 'state\roots' ([string]$req.root) '.json')
        $pk = "$([string]$req.from)->$([string]$req.to)"
        $used = 0
        if ($rootStatePre -and $rootStatePre.reworkCounts) {
          $prop = $rootStatePre.reworkCounts.PSObject.Properties[$pk]
          if ($prop) { $used = [int]$prop.Value }
        }
        $req | Add-Member -Force -NotePropertyName reworkRound -NotePropertyValue ($used + 1)
        Write-JsonAtomic $dest $req
      }
      # 合并过的正文要落盘写回，否则 deliver-one 读到的还是被合并前的原文
      if ($req.mergedFrom) { Write-JsonAtomic $dest $req }

      Register-Accepted $req

      $now = (Get-Date).ToString('o')
      $rec = Get-MsgRecord $id
      if ($rec) {
        $rec | Add-Member -Force -NotePropertyName cwd -NotePropertyValue $normCwd
        $rec | Add-Member -Force -NotePropertyName status -NotePropertyValue 'accepted'
        $rec | Add-Member -Force -NotePropertyName acceptedAt -NotePropertyValue $now
        if ($req.reworkRound) { $rec | Add-Member -Force -NotePropertyName reworkRound -NotePropertyValue ([int]$req.reworkRound) }
        Save-MsgRecord $rec
      }
      Append-Ledger ([ordered]@{
        ts = $now; event = 'accepted'; id = $id
        from = [string]$req.from; to = [string]$req.to
        action = [string]$req.action; depth = (ConvertTo-SafeInt $req.depth 0)
        root = [string]$req.root; sessionKey = $sKey; taskScope = $taskScope
      })

      Write-JsonAtomic (Join-BusIdPath 'queue\outbox' $id '.json') ([ordered]@{
        id = $id; from = [string]$req.from; to = [string]$req.to
        type = [string]$req.type; action = [string]$req.action
        root = [string]$req.root; parent = [string]$req.parent
        depth = (ConvertTo-SafeInt $req.depth 0); maxDepth = (ConvertTo-SafeInt $req.maxDepth 0)
        cwd = $normCwd; taskTag = [string]$req.taskTag
        sessionKey = $sKey
        taskScope = $taskScope
        status = 'running'; phase = 'dispatching'; sessionId = $null
        reply = $null; error = $null
        startedAt = $now; finishedAt = $null
      })

      try {
        $proc = Start-HiddenWorker (Join-Path $PSScriptRoot 'deliver-one.ps1') @('-Id', $id)
        $script:activeWorkers[$id] = @{
          pid        = $proc.Id
          sessionKey = $sKey
          scopeKey   = $scopeKey
          to         = [string]$req.to
          startedAt  = $now
        }
        Write-DaemonLog ("DISPATCH {0}  {1} -> {2}  action={3}  depth={4}  pid={5}" -f $id, $req.from, $req.to, $req.action, $req.depth, $proc.Id)
      } catch {
        $msg = '派生投递进程失败：' + $_.Exception.Message
        Clear-SeenDedup $req
        Write-JsonAtomic (Join-BusIdPath 'queue\outbox' $id '.json') ([ordered]@{
          id = $id; from = [string]$req.from; to = [string]$req.to
          type = [string]$req.type; action = [string]$req.action
          root = [string]$req.root; parent = [string]$req.parent
          depth = (ConvertTo-SafeInt $req.depth 0); maxDepth = (ConvertTo-SafeInt $req.maxDepth 0)
          cwd = $normCwd; taskTag = [string]$req.taskTag
          sessionKey = $sKey; taskScope = $taskScope
          status = 'error'; phase = 'finished'; failedPhase = 'spawn'; sessionId = $null
          reply = $null; error = $msg
          startedAt = $now; finishedAt = (Get-Date).ToString('o')
        })
        Move-ToFailed $dest $msg
        Write-DaemonLog ("FAIL {0} :: {1}" -f $id, $msg)
      }
      } catch {
        # v2.3.5（F-02）：捕获后立即隔离，绝不打断整轮扫描、也不冻结心跳
        $scanErr = $_.Exception.Message
        Write-DaemonLog ("POISON/SCAN ERROR file={0} :: {1}" -f $name, $scanErr)
        try {
          if (Test-Path -LiteralPath $f.FullName -PathType Leaf) {
            $poisonId = if ($req -and $req.id) { [string]$req.id } else { [System.IO.Path]::GetFileNameWithoutExtension($name) }
            if (Test-SafeBusId $poisonId) {
              $nowIso = (Get-Date).ToString('o')
              Write-JsonAtomic (Join-BusIdPath 'queue\outbox' $poisonId '.json') ([ordered]@{
                id = $poisonId
                from = $(if ($req) { [string]$req.from } else { $null })
                to = $(if ($req) { [string]$req.to } else { $null })
                type = $(if ($req) { [string]$req.type } else { $null })
                action = $(if ($req -and $req.action) { [string]$req.action } else { 'task' })
                root = $(if ($req) { [string]$req.root } else { $null })
                parent = $(if ($req) { [string]$req.parent } else { $null })
                depth = 0; maxDepth = 0
                cwd = $(if ($req) { Normalize-BusPath ([string]$req.cwd) } else { $null })
                taskTag = $(if ($req) { [string]$req.taskTag } else { $null })
                status = 'error'; phase = 'finished'; failedPhase = 'daemon_parse'
                sessionId = $null; reply = $null
                error = ('消息格式异常，已被守护隔离（未执行）：' + $scanErr)
                startedAt = $nowIso; finishedAt = $nowIso
              })
            }
            Move-ToFailed $f.FullName ('扫描异常已隔离：' + $scanErr)
          }
        } catch {
          Write-DaemonLog ("POISON ISOLATION FAILED file={0} :: {1}" -f $name, $_.Exception.Message)
        }
      }
    }
  }

  # ---------- 启动初始化 ----------
  Write-DaemonLog ("daemon v$($script:BusVersion) start pid=$PID interval=$IntervalMs")
  # v2.3.5（F-02/F-28 部分）：拿到单实例锁后立刻落心跳，冷启动不再留空窗
  try { Write-Heartbeat } catch { Write-DaemonLog ('HEARTBEAT ERROR (startup): ' + $_.Exception.Message) }
  try {
    Sync-ActiveWorkers
    Recover-StaleProcessing
  } catch {
    Write-DaemonLog ('STARTUP RECOVERY ERROR: ' + $_.Exception.Message)
  }

  # ---------- 主循环 ----------
  # v2.3.5（F-02）：扫描 / 僵死回收 / 心跳各自独立 try，任一环出错都不许拖垮其余两环
  while ($true) {
    # v2.10.1（P1-3）：每轮检查 bus.config.json 是否变更并热重载（改配置立即生效，不用重启守护）
    try { Update-BusConfigHotReload } catch { Write-DaemonLog ('CONFIG watch error: ' + $_.Exception.Message) }

    try {
      $isPaused = Test-Pause
      if ($isPaused) {
        if (-not $script:wasPaused) {
          Write-DaemonLog 'paused (PAUSE exists) - suspend scanning until resumed'
          $script:wasPaused = $true
        }
      } else {
        if ($script:wasPaused) {
          Write-DaemonLog 'resumed (PAUSE cleared) - scanning active'
          $script:wasPaused = $false
        }
        Invoke-Scan
      }
    } catch {
      Write-DaemonLog ('SCAN LOOP ERROR: ' + $_.Exception.Message)
    }

    try {
      if ((Get-Date).Subtract($script:lastSweep).TotalSeconds -ge 60) {
        $script:lastSweep = Get-Date
        Sync-ActiveWorkers
        Recover-StaleProcessing
      }
    } catch {
      Write-DaemonLog ('SWEEP ERROR: ' + $_.Exception.Message)
    }

    try {
      Write-Heartbeat
    } catch {
      Write-DaemonLog ('HEARTBEAT ERROR: ' + $_.Exception.Message)
    }

    Start-Sleep -Milliseconds $IntervalMs
  }
} finally {
  if ($hasSingleton) {
    try { $singletonMutex.ReleaseMutex() } catch { }
  }
  try { $singletonMutex.Dispose() } catch { }
}
