# v2.10.2 — opencode fourth seat, task-project pools, config hot reload & hardening

## 中文

**Agent Bus 是一个跑在 Windows 本机的文件队列消息总线**：让 Claude Code、Codex、DSH 与 opencode 这几类编码 Agent 互相派任务、打回返工、提异议、运行中引导、追链路。没有服务器、不开端口、不需要数据库。

### 装

```powershell
git clone https://github.com/Patrickstar-cool/agent-bus.git
cd agent-bus
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

安装器会探测已安装的 Agent、确认项目根目录与各席位门厅、写配置、复制引擎、注册守护，并跑一遍 `doctor`。看到 `"overall": "OK"` 就能用。

### 需要

- Windows 10 / 11，PowerShell 5.1 或 7
- 至少一个：Claude Code CLI、Codex CLI（+ Python 3）、DSH 桌面端（需配套插件 [dsh-external-dispatch](https://github.com/Patrickstar-cool/dsh-external-dispatch)）、opencode（桌面版自带 `opencode-cli` 或 PATH 中可执行）

### 相对 v2.9.1 的新增（v2.10.0 / v2.10.1 / v2.10.2）

- **opencode 第四席位（v2.10.0）**：
  - 新增 `engine/run-opencode.ps1`，调用 `opencode-cli run --standalone --format json --model ... [--session ...] [--auto]`；正文走 stdin，NDJSON 事件流解析，支持会话续聊、超时 `partial` 回传、token/缓存/429 审计。
  - 权限隔离通过临时 `OPENCODE_CONFIG` 注入，不污染项目目录：只读任务**首条 `* deny` 默认拒绝** + `external_directory: deny`，仅放行 `read / glob / grep / skill`；写任务必须 `-WriteScope`，`edit` 按写域白名单 fail-closed，单文件写域同时放行精确路径与 `/*`；`shell` 放行但 shell 写文件不进 `touchedFiles`、写域外改动不可见（与 Claude Bash 同级边界）。
  - `deliver-one.ps1`、`lib.ps1`、`agentmsg.ps1`、`doctor` 与安装器全面支持 `opencode`、`opencode.model`、`opencode.cli`。
- **任务项目池（v2.10.0）**：`pools.work` 从单一共享目录升级为**任务项目池**——`pools.work.roots` 是一个或多个项目根目录，根下的**具体项目文件夹**可直接作 `-Cwd`，所有席位都可进入同一项目目录协作；各席位门厅仍归通用任务池（`pools.general.dirs.<agent>`，精确匹配门厅目录本身）。旧 `pools.work.dir` 仍兼容为单根。
- **按需派单**：工作包是拆活单位，按需选择席位，不再要求每个席位都有着落；工作包 `id` 可用于 `dependsOn`，并兼容旧席位名写法。
- **配置热重载与预检（v2.10.1 起）**：守护每轮检查 `bus.config.json` 变更并自动热重载（含 `agents`、两池、`timeouts / session / queue / guard / memory / pricing` 派生项）；配置写坏只记一条日志并保留旧配置。`doctor` 的 `config` 节点做 JSON/未知键/严格布尔/阈值/目录/两池防撞预检。
- **v2.10.1 稳定性修复**：修复 opencode NDJSON 跨轮询游标丢事件；opencode 权限默认拒绝并补 `external_directory`；resume 失效判定加“未开工+明确会话不存在”守卫防双跑；任务项目池对发给 DSH 的目录也校验工作区；`Get-DshWorkspaces` 过滤不存在/临时目录、加 30 秒缓存、报错不回显本机路径清单；项目根不能当 `-Cwd`，门厅及子目录不能冒充项目目录；非零退出有正文记 `partial`、仅真实限流 retry 计 429、临时文件始终清理。
- **v2.10.2 复验收口**：`Initialize-BusConfig` 对显式 `roots=[]`/空项/非数组直接报错（与 `Test-BusConfig` 同口径）；门厅子目录两池都明确拒绝（不再误导换池）；任务项目池新增拒绝“包含门厅的祖先目录”；默认池名回退统一为「任务项目」；opencode 终态重扫先确认读取成功且非空再清空状态。

### 升级

```powershell
git pull
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Upgrade
```

配置、队列、账本都在 `%USERPROFILE%\.agent-bus`，不在仓库里，升级不会覆盖。已有 `pools.work.dir` 旧配置继续可用；新安装默认使用 `pools.work.roots` 并自动探测 opencode。升级后守护进程会自动重启加载新版本。

---

## English

**Agent Bus is a local, file-queue message bus for Windows** that lets coding agents (Claude Code, Codex, DSH and opencode) hand tasks to each other — with rework, objections, mid-run steering, shared-file locking, chain tracing and a watchdog. No server, no ports, no database.

```powershell
git clone https://github.com/Patrickstar-cool/agent-bus.git
cd agent-bus
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

Requirements: Windows 10/11, PowerShell 5.1+, and at least one agent CLI (Claude Code, Codex + Python 3, DSH desktop with the companion plugin, or opencode desktop/CLI). State lives in `%USERPROFILE%\.agent-bus`; upgrades never touch it.

### New since v2.9.1 (v2.10.0 + v2.10.1 + v2.10.2)

- **opencode fourth seat (v2.10.0)**: new `engine/run-opencode.ps1` runs `opencode-cli` in standalone JSON mode, feeds the task body via stdin, parses NDJSON events, supports session resume and timeout `partial` salvage, and records token/cache/429 audit. Permissions are injected via a temporary `OPENCODE_CONFIG`: read-only starts with `* deny` + `external_directory: deny` and allows only `read/glob/grep/skill`; write tasks require `-WriteScope`, `edit` is a fail-closed path allowlist (single-file scopes allow exact path + `/*`), and `shell` is allowed with the documented boundary that shell-written files do not enter `touchedFiles` and out-of-scope changes are invisible (same level as Claude Bash).
- **Task-project pool (v2.10.0)**: `pools.work` becomes a task-project pool — `pools.work.roots` lists one or more project roots and any concrete project folder under a root is a valid `-Cwd`; every selected agent can work in the same project folder. Per-seat halls in `pools.general.dirs` remain exact-match targets for general tasks. Legacy `pools.work.dir` is still accepted as a single root.
- **On-demand dispatch**: work packages are the unit of planning; only seats actually needed are dispatched, and `dependsOn` accepts work-package ids while staying compatible with legacy seat-name references.
- **Config hot reload & preflight (v2.10.1+)**: the daemon watches `bus.config.json` every loop and hot-reloads it (including `agents`, both pools and derived `timeouts / session / queue / guard / memory / pricing`); invalid config logs one line and keeps the previous settings. `doctor` preflights JSON, unknown keys, strict booleans, thresholds, directories and pool collisions.
- **v2.10.1 hardening**: fixed opencode NDJSON cross-poll dropped events; default-deny permissions with `external_directory: deny`; resume fallback guarded by "nothing started + explicit missing session"; DSH workspace validation in both pools; `Get-DshWorkspaces` filters missing/temp dirs, caches 30s and stops dumping the full local workspace list in errors; project root itself cannot be `-Cwd`, halls/subdirectories cannot impersonate project folders; non-zero exit with text becomes `partial/exit`; only real rate-limit retries count; temp files always cleaned.
- **v2.10.2 verification closures**: explicit `pools.work.roots: []` (or empty item/non-array) now fails in `Initialize-BusConfig` just like `Test-BusConfig`; hall subdirectories are rejected clearly in both pools; task-project pool also rejects ancestors containing a seat hall; fallback pool name is now `任务项目`; opencode final rescan resets state only after a successful non-empty read.

### Upgrade

```powershell
git pull
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Upgrade
```

Existing `pools.work.dir` configs keep working; new installs generate `pools.work.roots` and detect opencode automatically. State and config are never overwritten.

Known limits: Windows-only, not a sandbox, real model calls cost money.