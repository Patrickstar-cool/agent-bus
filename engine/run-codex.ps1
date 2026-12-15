# run-codex.ps1 — AGENT-BUS Codex worker entrypoint.
# The actual protocol implementation lives in run-codex-appserver.py.
# It creates a fresh source=vscode thread through Codex app-server so every
# inter-agent Codex conversation is visible in the VS Code Codex history.
param(
  [Parameter(Mandatory = $true)][string]$Id
)

$ErrorActionPreference = 'Stop'
if ($Id -notmatch '^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$') {
  throw "非法消息 id '$Id'：只允许字母、数字、下划线、短横线，长度 1-128，且必须以字母或数字开头"
}
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$py = Join-Path $here 'run-codex-appserver.py'
if (-not (Test-Path -LiteralPath $py)) { throw "缺少执行器：$py" }

# 优先 python.exe / python；若 PATH 里只有 py.exe 启动器，
# 回退到 `py -3`，由 Python Launcher 选择最新的 Python 3。
$pythonExe = $null
$pythonArgs = @()
$pythonCmd = Get-Command python.exe -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $pythonCmd) { $pythonCmd = Get-Command python -ErrorAction SilentlyContinue | Select-Object -First 1 }
if ($pythonCmd) {
  $pythonExe = $pythonCmd.Source
} else {
  $pyCmd = Get-Command py.exe -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $pyCmd) { $pyCmd = Get-Command py -ErrorAction SilentlyContinue | Select-Object -First 1 }
  if ($pyCmd) {
    $pythonExe = $pyCmd.Source
    $pythonArgs = @('-3')
  }
}
if (-not $pythonExe) {
  throw '找不到 Python 解释器（python.exe / python / py.exe 均不可用），无法启动 Codex app-server 执行器'
}

& $pythonExe @pythonArgs -u $py --id $Id
exit $LASTEXITCODE
