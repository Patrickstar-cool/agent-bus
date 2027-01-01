<#
.SYNOPSIS
  AGENT-BUS 安装器：把引擎装到 %USERPROFILE%\.agent-bus，生成配置，装常驻守护，跑体检。

.DESCRIPTION
  幂等：重复运行 = 升级（保留现有 bus.config.json、队列与账本）。
  卸载：.\install.ps1 -Uninstall（移除计划任务与启动项，保留历史队列）。

.EXAMPLE
  .\install.ps1

.EXAMPLE
  .\install.ps1 -Yes            # 全默认，不问问题

.EXAMPLE
  .\install.ps1 -NoDaemon       # 只装文件与配置，不注册守护（调试用 / CI 用）

.EXAMPLE
  .\install.ps1 -DryRun         # 只打印将要做什么，不落盘
#>
[CmdletBinding()]
param(
  [string]$BusRoot,
  [string[]]$Agents,
  [string]$WorkDir,
  [string]$GeneralRoot,
  [switch]$Yes,
  [switch]$Upgrade,
  [switch]$Force,
  [switch]$NoDaemon,
  [switch]$DryRun,
  [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-Step([string]$Text) { Write-Host ''; Write-Host ("== " + $Text) -ForegroundColor Cyan }
function Write-Ok([string]$Text) { Write-Host ("   [ok] " + $Text) -ForegroundColor Green }
function Write-Warn2([string]$Text) { Write-Host ("   [warn] " + $Text) -ForegroundColor Yellow }
function Write-Info([string]$Text) { Write-Host ("   " + $Text) -ForegroundColor Gray }

function Test-Cmd([string]$Name) {
  $c = Get-Command $Name -ErrorAction SilentlyContinue
  return ($null -ne $c)
}

function Find-VsCodeExt([string]$Prefix) {
  $root = Join-Path $env:USERPROFILE '.vscode\extensions'
  if (-not (Test-Path -LiteralPath $root)) { return $null }
  $hit = Get-ChildItem -LiteralPath $root -Directory -Filter ($Prefix + '-*') -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if ($hit) { return $hit.FullName }
  return $null
}

function Find-OpencodeCli {
  foreach ($n in @('opencode-cli', 'opencode-cli.exe', 'opencode')) {
    $cmd = Get-Command $n -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source -PathType Leaf)) { return $cmd.Source }
  }
  $cands = @()
  if ($env:LOCALAPPDATA) { $cands += (Join-Path $env:LOCALAPPDATA 'Programs\ai.opencode.desktop\opencode-cli.exe') }
  if ($env:APPDATA) {
    $stage = Join-Path $env:APPDATA 'rune-opencode.stable\cli'
    if (Test-Path -LiteralPath $stage) {
      foreach ($d in @(Get-ChildItem -LiteralPath $stage -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending)) {
        $cands += (Join-Path $d.FullName 'opencode-cli.exe')
      }
    }
  }
  foreach ($c in $cands) { if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return $c } }
  return $null
}

# 升级时旧守护进程不会自动加载新代码（计划任务只保证"活着"），所以先按 pid 停掉它。
function Stop-BusDaemonIfAny([string]$Root) {
  $stateFile = Join-Path $Root 'state\daemon.json'
  if (-not (Test-Path -LiteralPath $stateFile)) { return $false }
  try { $d = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return $false }
  $procId = 0
  if (-not [int]::TryParse([string]$d.pid, [ref]$procId)) { return $false }
  if ($procId -le 0) { return $false }
  $proc = Get-CimInstance Win32_Process -Filter ("ProcessId=" + $procId) -ErrorAction SilentlyContinue
  if (-not $proc) { return $false }
  if ([string]$proc.CommandLine -notmatch 'bus-daemon\.ps1') { return $false }
  Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
  Start-Sleep -Milliseconds 600
  return $true
}

# ---------------- 0. 环境 ----------------
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
  throw '本安装器只支持 Windows（总线依赖计划任务与 VBS 无窗口启动）。'
}
if ($PSVersionTable.PSVersion.Major -lt 5) {
  throw ('需要 PowerShell 5.1 或更高，当前 ' + $PSVersionTable.PSVersion)
}

if (-not $BusRoot) {
  $BusRoot = if ($env:AGENT_BUS_HOME) { $env:AGENT_BUS_HOME } else { Join-Path $env:USERPROFILE '.agent-bus' }
}
$BusRoot = [System.IO.Path]::GetFullPath($BusRoot)
$binDir = Join-Path $BusRoot 'bin'
$cfgPath = Join-Path $BusRoot 'bus.config.json'
$engineSrc = Join-Path $PSScriptRoot 'engine'

if (-not (Test-Path -LiteralPath (Join-Path $engineSrc 'agentmsg.ps1'))) {
  throw ("找不到引擎：{0}。请在仓库根目录运行本脚本。" -f $engineSrc)
}

Write-Host ''
Write-Host 'AGENT-BUS 安装器' -ForegroundColor White
Write-Info ("目标目录：" + $BusRoot)

# ---------------- 卸载分支 ----------------
if ($Uninstall) {
  $un = Join-Path $binDir 'uninstall-daemon.ps1'
  if (-not (Test-Path -LiteralPath $un)) { throw ("没找到卸载脚本：{0}（可能没装过）" -f $un) }
  if ($DryRun) { Write-Info ('将运行：' + $un); return }
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $un
  Write-Ok '守护与自启已移除；队列、账本、配置都还在（要彻底删除请自行删除目录）。'
  return
}

# ---------------- 1. 探测能力 ----------------
Write-Step '1/6 探测本机有哪些 Agent'
$hasClaude = (Test-Cmd 'claude') -or [bool](Find-VsCodeExt 'anthropic.claude-code')
$hasCodex  = (Test-Cmd 'codex')  -or [bool](Find-VsCodeExt 'openai.chatgpt')
$hasDsh    = Test-Path -LiteralPath (Join-Path $env:USERPROFILE '.dsh')
$opencodeCliFound = Find-OpencodeCli
$hasOpencode = [bool]$opencodeCliFound
$hasPython = (Test-Cmd 'python') -or (Test-Cmd 'python3') -or (Test-Cmd 'py')

if ($hasClaude) { Write-Ok 'Claude Code：找到' } else { Write-Warn2 'Claude Code：未找到（装好后需重跑本安装器再启用）' }
if ($hasCodex)  { Write-Ok 'Codex：找到' } else { Write-Warn2 'Codex：未找到（装好后需重跑本安装器再启用）' }
if ($hasDsh)    { Write-Ok 'DSH：找到用户目录 ~\.dsh' } else { Write-Warn2 'DSH：未找到（可选组件）' }
if ($hasOpencode) { Write-Ok ('opencode：找到 ' + $opencodeCliFound) } else { Write-Warn2 'opencode：未找到（可选组件；装好桌面版/CLI 后重跑本安装器再启用）' }
if ($hasPython) { Write-Ok 'Python：找到（Codex 执行器需要）' } else { Write-Warn2 'Python：未找到（Codex 执行器需要 Python 3）' }

$detected = @()
if ($hasDsh)      { $detected += 'dsh' }
if ($hasClaude)   { $detected += 'claude' }
if ($hasCodex)    { $detected += 'codex' }
if ($hasOpencode) { $detected += 'opencode' }

$dshPlugin = Join-Path $env:USERPROFILE '.dsh\plugins\dsh-external-dispatch'
$dshPluginMissing = $hasDsh -and (-not (Test-Path -LiteralPath $dshPlugin))

# ---------------- 2. 读旧配置 ----------------
$existing = $null
if (Test-Path -LiteralPath $cfgPath) {
  try {
    $existing = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
    Write-Info ('已发现配置：' + $cfgPath)
  } catch {
    throw ("现有 bus.config.json 无法解析：{0}`n请修正或删除后重试。" -f $_.Exception.Message)
  }
}

# ---------------- 3. 决定配置值 ----------------
Write-Step '2/6 确认配置'
$defaultGeneralRoot = if ($GeneralRoot) { $GeneralRoot } else { Join-Path $env:USERPROFILE 'agent-bus' }
$selAgents = @($detected)
if ($existing -and $existing.agents) { $selAgents = @($existing.agents) }
if ($Agents) { $selAgents = @($Agents) }

$nonInteractive = ($Upgrade -or $Yes -or $DryRun)
if (-not $nonInteractive) {
  $ans = Read-Host ('   启用的 Agent（逗号分隔，可选 dsh/claude/codex/opencode；直接回车 = ' + (($selAgents -join ',')) + '）')
  if (-not [string]::IsNullOrWhiteSpace($ans)) {
    $selAgents = @($ans -split '[,，\s]+' | Where-Object { $_ })
  }
}

$selAgents = @($selAgents | ForEach-Object { ([string]$_).Trim().ToLowerInvariant() } | Where-Object { $_ } | Select-Object -Unique)
if ($selAgents.Count -eq 0) {
  # 什么都没检测到：先按最常见的组合写配置，等 Agent 装好再重跑本安装器
  $selAgents = @('claude', 'codex')
  Write-Warn2 '没有检测到任何 Agent，先按 claude + codex 写配置；装好 Agent 后重跑本安装器即可。'
}
if ($selAgents.Count -eq 0) { throw '至少选择一个 Agent（dsh / claude / codex / opencode）。' }
foreach ($a in $selAgents) {
  if (@('dsh', 'claude', 'codex', 'opencode') -notcontains $a) { throw ("未知 Agent '{0}'：只允许 dsh / claude / codex / opencode" -f $a) }
}

$workPoolName    = '任务项目'
$generalPoolName = '通用任务'
$workRootFinal   = if ($WorkDir) { $WorkDir } else { Join-Path $defaultGeneralRoot 'projects' }
$generalDirsFinal = [ordered]@{}
foreach ($a in @('dsh', 'claude', 'codex', 'opencode')) {
  if ($existing -and $existing.pools -and $existing.pools.general -and $existing.pools.general.dirs) {
    $p = $existing.pools.general.dirs.PSObject.Properties[$a]
    if ($p) { $generalDirsFinal[$a] = [string]$p.Value; continue }
  }
  $generalDirsFinal[$a] = Join-Path $defaultGeneralRoot $a
}
if ($existing -and -not $WorkDir -and $existing.pools -and $existing.pools.work) {
  $ew = $existing.pools.work
  if ($ew.PSObject.Properties['roots'] -and @($ew.roots).Count -gt 0) {
    $workRootFinal = [string]@($ew.roots)[0]
  } elseif ($ew.PSObject.Properties['dir'] -and $ew.dir) {
    $workRootFinal = [string]$ew.dir
  }
}
if ($existing -and -not $WorkDir -and $existing.pools -and $existing.pools.work -and $existing.pools.work.name) {
  $workPoolName = [string]$existing.pools.work.name
}
if ($existing -and -not $WorkDir -and $existing.pools -and $existing.pools.general -and $existing.pools.general.name) {
  $generalPoolName = [string]$existing.pools.general.name
}
$opencodeModelFinal = 'opencode-go/deepseek-v4.1-flash'
$opencodeCliFinal = ''
if ($existing -and $existing.PSObject.Properties['opencode'] -and $existing.opencode) {
  if ($existing.opencode.PSObject.Properties['model'] -and $existing.opencode.model) { $opencodeModelFinal = [string]$existing.opencode.model }
  if ($existing.opencode.PSObject.Properties['cli'] -and $null -ne $existing.opencode.cli) { $opencodeCliFinal = [string]$existing.opencode.cli }
}

if (-not $nonInteractive) {
  $ans = Read-Host ('   项目根目录（项目文件夹放其下，不能直接用根目录本身；直接回车 = ' + $workRootFinal + '）')
  if (-not [string]::IsNullOrWhiteSpace($ans)) { $workRootFinal = $ans }
}

$cfg = [ordered]@{
  version = 1
  agents  = @($selAgents)
  pools   = [ordered]@{
    work    = [ordered]@{ name = $workPoolName; roots = @($workRootFinal) }
    general = [ordered]@{ name = $generalPoolName; dirs = $generalDirsFinal }
  }
  hubDir   = $null
  timeouts = [ordered]@{ dsh = 30; claude = 90; codex = 90; opencode = 90 }
  opencode = [ordered]@{ model = $opencodeModelFinal; cli = $opencodeCliFinal }
}

Write-Host ''
Write-Info ('Agent        ：' + ($selAgents -join ' / '))
Write-Info ('项目池根目录 ：' + $workRootFinal)
foreach ($a in $selAgents) { Write-Info ('通用池/' + $a + ' ：' + $generalDirsFinal[$a]) }
Write-Info ('运行态目录   ：' + $BusRoot)

# ---------------- 4. 预览 ----------------
Write-Step '3/6 将要执行的操作'
$plan = @(
  ('写入配置：' + $cfgPath),
  ('复制引擎：' + $engineSrc + ' → ' + $binDir),
  '创建任务池目录（不存在则创建）'
)
if (-not $NoDaemon) {
  $plan += '注册计划任务 AGENT-BUS-Daemon（登录自启 + 每 5 分钟看门狗）'
  $plan += '启动守护进程并做健康检查'
}
foreach ($p in $plan) { Write-Info ('- ' + $p) }

if ($DryRun) {
  Write-Host ''
  Write-Host '当前是 -DryRun，已停止，没有改动任何文件。' -ForegroundColor Yellow
  return
}

if (-not $nonInteractive) {
  $go = Read-Host '   继续？(Y/n)'
  if ($go -and $go.Trim().ToLowerInvariant() -notin @('y', 'yes', '是', '')) {
    Write-Host '已取消。' -ForegroundColor Yellow
    return
  }
}

# ---------------- 5. 落盘 ----------------
Write-Step '4/6 写配置与文件'
New-Item -ItemType Directory -Force -Path $BusRoot | Out-Null

if ((Test-Path -LiteralPath $cfgPath) -and -not $Force -and -not $Upgrade -and -not $existing) {
  # 理论到不了这里；防止误覆盖
  throw ('配置已存在，未覆盖：' + $cfgPath + '（要强制重写请加 -Force）')
}
if (-not (Test-Path -LiteralPath $cfgPath) -or $Force) {
  [System.IO.File]::WriteAllText($cfgPath, ($cfg | ConvertTo-Json -Depth 6), $utf8NoBom)
  Write-Ok ('配置已写入：' + $cfgPath)
} else {
  Write-Ok '配置已存在，保持不动（升级不会覆盖你的设置）'
}

if (-not (Test-Path -LiteralPath $binDir)) { New-Item -ItemType Directory -Force -Path $binDir | Out-Null }
Copy-Item -Path (Join-Path $engineSrc '*') -Destination $binDir -Force -Recurse
Write-Ok ('引擎已复制到：' + $binDir)

foreach ($d in @($workRootFinal) + @($generalDirsFinal.Values)) {
  if (-not [string]::IsNullOrWhiteSpace($d) -and -not (Test-Path -LiteralPath $d)) {
    New-Item -ItemType Directory -Force -Path $d | Out-Null
    Write-Ok ('已创建任务目录：' + $d)
  }
}

# ---------------- 6. 守护 + 体检 ----------------
if ($NoDaemon) {
  Write-Step '5/6 跳过守护（-NoDaemon）'
} else {
  Write-Step '5/6 安装守护与自启'
  if (Stop-BusDaemonIfAny -Root $BusRoot) {
    Write-Ok '已停止旧守护进程（升级后需要重启才能加载新代码）'
  }
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $binDir 'install-daemon.ps1')
  if ($LASTEXITCODE -ne 0) {
    Write-Warn2 ('守护安装未完全成功（exit=' + $LASTEXITCODE + '）。可稍后重跑：' + (Join-Path $binDir 'install-daemon.ps1'))
  }
}

Write-Step '6/6 体检'
$doctorOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $binDir 'agentmsg.ps1') doctor 2>&1
$doctorText = ($doctorOut | Out-String)
Write-Host $doctorText
$overall = ''
try { $overall = (($doctorText | ConvertFrom-Json)).overall } catch { }
if ($overall -eq 'OK') { Write-Ok '体检通过：overall = OK' }
else { Write-Warn2 ('体检结果：overall = ' + $(if ($overall) { $overall } else { '无法解析（见上面的输出）' })) }

# ---------------- 7. 收尾 ----------------
Write-Host ''
Write-Host '下一步：' -ForegroundColor White
Write-Info ('1) 发第一条任务：' + (Join-Path $binDir 'agentmsg.ps1') + ' send -From claude -To codex -Cwd "' + $generalDirsFinal['codex'] + '" -BodyFile task.md -DryRun')
Write-Info ('2) 看队列状态：' + (Join-Path $binDir 'agentmsg.ps1') + ' status')
Write-Info '3) 说明文档：docs\QUICKSTART.md（5 分钟）与 docs\CONFIG.md（改配置）'
if ($dshPluginMissing) {
  Write-Host ''
  Write-Warn2 '你装了 DSH，但没找到 dsh-external-dispatch 插件：发往 dsh 的任务不会被接收。'
  Write-Info '   安装：见 README 的「DSH 接入（可选）」一节。'
}
Write-Host ''
