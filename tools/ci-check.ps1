<#
.SYNOPSIS
  仓库自检：编码、语法、JSON、私人信息、冒烟。
.DESCRIPTION
  在 CI 和发布前各跑一次。任何一项失败都以非零退出码结束。
.EXAMPLE
  pwsh -NoProfile -File .\tools\ci-check.ps1
#>
[CmdletBinding()]
param([string]$RepoRoot = (Split-Path $PSScriptRoot -Parent))

$ErrorActionPreference = 'Stop'
$failures = New-Object System.Collections.Generic.List[string]

function Fail([string]$Msg) { $script:failures.Add($Msg); Write-Host ("FAIL  " + $Msg) -ForegroundColor Red }
function Pass([string]$Msg) { Write-Host ("ok    " + $Msg) -ForegroundColor Green }
function Info([string]$Msg) { Write-Host ("      " + $Msg) -ForegroundColor Gray }

# ---------- 1. .ps1 必须带 UTF-8 BOM ----------
# Windows PowerShell 5.1 读无 BOM 文件按 ANSI/GBK 解码，中文全部变乱码并导致语法错误。
$psFiles = Get-ChildItem -LiteralPath $RepoRoot -Recurse -File -Filter *.ps1 |
  Where-Object { $_.FullName -notmatch '\\\.git\\' }
$bomBad = 0
foreach ($f in $psFiles) {
  $b = [System.IO.File]::ReadAllBytes($f.FullName)
  if ($b.Length -lt 3 -or $b[0] -ne 0xEF -or $b[1] -ne 0xBB -or $b[2] -ne 0xBF) {
    Fail ("缺少 UTF-8 BOM：" + $f.FullName.Substring($RepoRoot.Length + 1)); $bomBad++
  }
}
if ($bomBad -eq 0) { Pass ("UTF-8 BOM：" + $psFiles.Count + " 个 .ps1") }

# ---------- 2. 语法 ----------
$parseBad = 0
foreach ($f in $psFiles) {
  $errs = $null
  [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errs) | Out-Null
  if ($errs -and $errs.Count -gt 0) {
    $parseBad++
    Fail ("语法错误：" + $f.Name + " 第 " + $errs[0].Extent.StartLineNumber + " 行：" + $errs[0].Message)
  }
}
if ($parseBad -eq 0) { Pass 'PowerShell 语法：全部通过' }

# ---------- 3. JSON ----------
$jsonBad = 0
$jsonFiles = Get-ChildItem -LiteralPath $RepoRoot -Recurse -File -Filter *.json |
  Where-Object { $_.FullName -notmatch '\\\.git\\' }
foreach ($f in $jsonFiles) {
  try { $null = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json }
  catch { $jsonBad++; Fail ("JSON 无法解析：" + $f.Name + " — " + $_.Exception.Message) }
}
if ($jsonBad -eq 0) { Pass ("JSON：" + $jsonFiles.Count + " 个文件可解析") }

# ---------- 4. 私人信息 / 密钥 ----------
# 模式在运行时拼接，避免扫描脚本自己撞上自己。
$forbidden = @(
  ('17' + '520'),
  ('拓' + '普丰联'),
  ('DSH' + ' projects'),
  ('Claude code' + ' projects'),
  ('Codex' + ' Projects'),
  ('兰' + '考'),
  ('农业' + '奖补'),
  ('江' + '西'),
  ('实' + '证'),
  ('事' + '故'),
  ('ANTHROPIC_' + 'AUTH_TOKEN'),
  ('ghp' + '_'),
  ('sk-' + '[A-Za-z0-9]{16,}')
)
$self = $PSCommandPath
$hits = 0
$textFiles = Get-ChildItem -LiteralPath $RepoRoot -Recurse -File |
  Where-Object {
    $_.FullName -notmatch '\\\.git\\' -and
    $_.Extension -in @('.ps1', '.md', '.json', '.yml', '.yaml', '.py', '.vbs', '.cmd', '.txt') -and
    $_.FullName -ne $self
  }
foreach ($f in $textFiles) {
  $t = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8)
  foreach ($p in $forbidden) {
    if ($t -match $p) {
      $hits++
      Fail ("疑似私人信息/密钥：" + $f.FullName.Substring($RepoRoot.Length + 1) + " 命中 /" + $p + "/")
    }
  }
}
if ($hits -eq 0) { Pass ("私人信息扫描：" + $textFiles.Count + " 个文本文件干净") }

# ---------- 5. 冒烟：引擎能在空目录里跑起来 ----------
$engine = Join-Path $RepoRoot 'engine\agentmsg.ps1'
if (Test-Path -LiteralPath $engine) {
  $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('bus-ci-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
  New-Item -ItemType Directory -Force -Path $tmp | Out-Null
  try {
    $prev = $env:AGENT_BUS_HOME
    $env:AGENT_BUS_HOME = $tmp
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $engine version 2>&1 | Out-String
    if ($out -match '"version"\s*:\s*"([^"]+)"') {
      Pass ('冒烟：version 返回 ' + $Matches[1])
    } else {
      Fail ('冒烟：version 输出无法解析 — ' + ($out.Trim() -replace "`r?`n", ' '))
    }
    $env:AGENT_BUS_HOME = $prev
  } finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
  }
} else {
  Fail '找不到 engine\agentmsg.ps1'
}

# ---------- 结果 ----------
Write-Host ''
if ($failures.Count -gt 0) {
  Write-Host ("自检失败：" + $failures.Count + " 项") -ForegroundColor Red
  exit 1
}
Write-Host '自检全部通过' -ForegroundColor Green
exit 0
