# v2.10.4 — independent audit P2 closure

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

### 相对 v2.10.3 的修复（2027-01-01 Antigravity 独立体检 6 项 P2）

- **配置加载/校验补齐严格类型**：`pools.general.dirs: null` 在 `Test-BusConfig` 报配置 error（不再出现 `doctor valid=true` 但新进程加载崩溃）；显式 `pools.work.name` / `pools.general.name` 为 null/非字符串/空串、`agents` 非字符串数组或数组项非字符串时加载器与校验器同口径报错；无有效 `roots` 时 `pools.work.dir` 与 `pools.general.dirs.<agent>` 必须是字符串（`dirs.<agent>: ""` 仍 warning 回退默认、`hubDir: null` 仍合法）；`timeouts` / `opencode` / `session` / `queue` / `monitor` / `guard` / `memory` 显式存在且非 null 时必须是 JSON 对象。
- **「等 X」查被等席位的派单证据**：`agentbus-stage-plan.ps1` 与 `agentbus-board.ps1` 不再拿等待者自己的 `msgId` 顶替——检查计划中同有效 `taskTag`、`dispatch != not_needed` 且 `agent`/`id` 命中 `X` 的角色是否有非空 `msgId`，或总线存在发给 `X` 的 `queued/running/dispatching` 同标签消息。
- **门厅子目录报错按收件方分流**：仅发给 DSH（`To=dsh`）时提示“DSH 例外：若已登记为 DSH 工作区，通用任务池允许，但任务项目池仍拒”；发给 Claude/Codex/opencode 指向别席位门厅子目录时明确该子目录不能作为其 `-Cwd`；精确命中他席位门厅且收件方不是该席位也不是 DSH 时，直接说明该目录属于该席位门厅、不能派给当前收件方，不再误导改写「通用任务」。
- **`preflight` 传 `-Pool` 输出修正**：非法门厅子目录 + `-Pool` 时错误去重（不再打印两条完全一样的报错）；使用 `-Pool/-Target` 自动写首行且预检通过时不再多印“修正后的首行”；删除未使用的死变量 `$hallSubInfo`。
- **看板 `recalled` 卡片样式**：`card(it)` 为 `it.status === 'recalled'` 显式映射为 `queued` 灰底样式，不再落入 `corrupt` 紫色损坏样式；看板版本仍 `v0.4.3`。
- **文档清理**：README 引用块断行修正；AGENTS 措辞修正；v2.10.3 验收记录“13 文件（实为 12 文件）”不改历史报告，在 v2.10.4 验收记录注明勘误。

> v2.10.0–v2.10.3 的新增（opencode 第四席位、任务项目池、按需派单、配置热重载与严格类型、DSH 门厅子目录例外、权限默认拒绝与终态重扫保护等）继续保留，详见 `docs/CHANGELOG.md`。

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

Requirements: Windows 10/11, PowerShell 5.1+, and at least one agent CLI (Claude Code CLI, Codex + Python 3, DSH desktop with the companion plugin, or opencode desktop/CLI). State lives in `%USERPROFILE%\.agent-bus`; upgrades never touch it.

### Fixed since v2.10.3 (independent audit, 6 P2 items)

- **Strict config types completed**: explicit `pools.general.dirs: null` is now a config error in `Test-BusConfig` (no more `doctor valid=true` while a new process crashes on load); an explicit `pools.work.name` / `pools.general.name` that is null/non-string/blank, and a non-array `agents` or non-string items, are rejected identically by the loader and validator; without a valid `roots`, `pools.work.dir` and `pools.general.dirs.<agent>` must be strings (`dirs.<agent>: ""` still warns and falls back to default, `hubDir: null` remains valid); `timeouts` / `opencode` / `session` / `queue` / `monitor` / `guard` / `memory` must be JSON objects when present and non-null.
- **"等 X" checks the awaited seat's dispatch evidence**: `agentbus-stage-plan.ps1` and `agentbus-board.ps1` no longer substitute the waiting role's own `msgId`; they check whether the role matching `X` (same effective `taskTag`, `dispatch != not_needed`, `agent` or `id` match) has a non-empty `msgId`, or whether the bus has an active `queued/running/dispatching` message to `X` with the same tag.
- **Hall subdirectory errors branch by recipient**: only `To=dsh` mentions the DSH exception ("registered DSH workspace is allowed by the general pool, but the task-project pool still rejects"); `To=claude|codex|opencode` pointing at a DSH hall subdirectory states plainly that it cannot be its `-Cwd`; an exact match on another seat's hall with a non-DSH recipient no longer suggests switching to the general pool (which would fail again) and instead says the directory belongs to that seat's hall.
- **`preflight` with `-Pool` output fixes**: duplicate error messages are deduplicated; a passing preflight no longer prints a redundant "corrected first line" when `-Pool/-Target` writes it; removed the unused `$hallSubInfo` variable.
- **Dashboard `recalled` card style**: `card(it)` maps `it.status === 'recalled'` to the grey `queued` style instead of falling through to the purple `corrupt` style; dashboard version stays `v0.4.3`.
- **Docs cleanup**: README blockquote line break fixed; AGENTS wording fixed; the v2.10.3 acceptance record's "13 files (actually 12)" typo is not edited in place and is noted as an erratum in the v2.10.4 acceptance record.

> Additions from v2.10.0–v2.10.3 (opencode fourth seat, task-project pools, on-demand dispatch, config hot reload and strict types, DSH hall-subdirectory exception, default-deny permissions, final rescan protection, etc.) remain in place; see `docs/CHANGELOG.md`.

### Upgrade

```powershell
git pull
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Upgrade
```

Existing `pools.work.dir` configs keep working; new installs generate `pools.work.roots` and detect opencode automatically. State and config are never overwritten.

Known limits: Windows-only, not a sandbox, real model calls cost money.
