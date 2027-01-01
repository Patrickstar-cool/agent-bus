# v2.10.3 — full audit P2 closure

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

### 相对 v2.10.2 的修复（2027-01-01 全量体检 8 项 P2）

- **配置加载/校验严格化**：`pools.work.roots` 必须是 JSON 字符串数组（对象、数字、布尔、嵌套数组、空项、空数组一律报错）；`pools` / `pools.work` / `pools.general` / `pools.general.dirs` 非对象报配置错误；`roots` 有效时 `dir`（含空串）被忽略并给 warning，无 `roots` 时空 `dir` 仍报错；加载器、校验器与守护热重载共用同一判断逻辑。
- **DSH 门厅子目录例外**：`preflight` 与 `send` 统一按真实规则判定——DSH 已登记工作区走通用任务池（包括其门厅子目录）；项目池拒绝门厅子目录的报错文案不再声称“通用池只接受门厅目录本身”。
- **不再输出会二次失败的“修正后的首行”**：门厅子目录、门厅祖先、项目根自身、未登记 DSH 目录等非法 cwd 情形前置报具体目录错误；只有存在合法池时才给出必然能通过 `send` 的首行候选。
- **任务板对齐**：`agentbus-board.ps1` 对“等 X + 显式 msgId”与 `stage-plan` 一致（非空 `msgId` 视为已派单，承认 `queued/running/dispatching`）。
- **看板 `recalled` 下拉**：状态筛选补「已撤回」option，`validStatus` 的每个值都有对应下拉项；旧 `#pool=工作任务` 仍安全回落 `all`。
- **活跃文档补齐**：`docs/PROTOCOL.md`、`docs/TROUBLESHOOTING.md` 及英文对应文档补 opencode 默认 90 分钟、steer 与阶段交卷边界；README、CONFIG、技能同步更新。
- **备份/回滚边界**：新版本备份 manifest 的 `backupFile` 统一为 `files\NN_...` 单反斜杠；历史备份不改；回滚注意事项写入文档（v2.10.0 旧配置目录已删、回退不自动删新增 `run-opencode.ps1`/`opencode\`、第 18 条为会话重放补备份、opensource-sync 仅含 CHANGELOG）。

> v2.10.0–v2.10.2 的新增（opencode 第四席位、任务项目池、按需派单、配置热重载、权限默认拒绝与终态重扫保护等）继续保留，详见 `docs/CHANGELOG.md`。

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

### Fixed since v2.10.2 (full audit, 8 P2 items)

- **Strict, unified config validation**: `pools.work.roots` must be a JSON array of non-empty strings (objects, numbers, booleans, nested arrays, empty items and an empty array are errors); `pools` / `pools.work` / `pools.general` / `pools.general.dirs` must be JSON objects; when `roots` is valid it wins and `dir` (including an empty string) is ignored with a warning, while an empty `dir` without `roots` still errors. Loader, validator and daemon hot reload share the same logic.
- **DSH hall-subdirectory exception**: `preflight` and `send` now agree — a registered DSH workspace is valid for the general pool (including a hall subdirectory); the task-project pool error no longer claims the general pool only accepts the hall directory itself for DSH.
- **No self-defeating "corrected first line"**: invalid cwd cases (hall subdirectories, hall ancestors, the project root itself, unregistered DSH directories) are reported up front with the concrete directory error; a first-line candidate is only printed when a legal pool exists.
- **Board alignment**: `agentbus-board.ps1` matches `stage-plan` on "等 X" + explicit `msgId` (non-empty `msgId` counts as dispatched) and recognizes `queued` / `running` / `dispatching`.
- **Dashboard `recalled` filter**: the status dropdown includes `recalled` ("已撤回") so every normalized value has a matching option; old `#pool=工作任务` still falls back to `all`.
- **Docs parity**: `docs/PROTOCOL.md`, `docs/TROUBLESHOOTING.md` and their English editions now cover opencode's 90-minute default, steer fallback and stage hand-in boundary; README, CONFIG and the skill are updated too.
- **Backup/rollback hygiene**: new backup manifests use normalized `files\NN_...` paths; historical backups are untouched; rollback caveats are documented (the deleted legacy work directory in the v2.10.0 backup, new files not removed by rollback, the replayed backup item, and the CHANGELOG-only opensource-sync backup).

> Additions from v2.10.0–v2.10.2 (opencode fourth seat, task-project pools, on-demand dispatch, config hot reload, default-deny permissions, final rescan protection, etc.) remain in place; see `docs/CHANGELOG.md`.

### Upgrade

```powershell
git pull
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Upgrade
```

Existing `pools.work.dir` configs keep working; new installs generate `pools.work.roots` and detect opencode automatically. State and config are never overwritten.

Known limits: Windows-only, not a sandbox, real model calls cost money.
