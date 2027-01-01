# Changelog

本文件从 **v2.5.0（首次公开）** 开始记录。此前版本是内部迭代，不逐条回溯。

格式：`版本 — 一句话结论`，下面列用户能感知的变化。

## v2.10.4 — independent audit P2 closure

- **Config loader/validator strictness completed**: explicit `pools.general.dirs: null` now reports a config error in `Test-BusConfig` (matching `Initialize-BusConfig`, no more `doctor valid=true` while a new process crashes); explicit `pools.work.name` / `pools.general.name` that are null/non-string/blank, non-array `agents` or non-string array items, non-string `pools.work.dir` (without valid `roots`) and `pools.general.dirs.<agent>`, and non-object `timeouts` / `opencode` / `session` / `queue` / `monitor` / `guard` / `memory` (when present and non-null) are rejected identically by loader, validator and hot reload. `pools.general.dirs.<agent>: ""` still warns and falls back to the default directory; `hubDir: null` remains valid.
- **"等 X" checks the awaited seat**: `agentbus-stage-plan.ps1` and `agentbus-board.ps1` now look for a non-empty `msgId` on the role matching the awaited seat `X` (same effective `taskTag`, `dispatch != not_needed`, `agent` or `id` match) or an active `queued/running/dispatching` message to `X` with the same tag — no longer the waiting role's own `msgId`.
- **Hall subdirectory errors branch by recipient**: `Get-HallSubdirRejectMessage` takes `-To`; only `To=dsh` mentions the DSH exception, while Claude/Codex/opencode pointing at a DSH hall subdirectory is told plainly it cannot be their `-Cwd`. An exact match on another seat's hall with a non-DSH recipient says the directory belongs to that seat's hall and cannot be dispatched to the current recipient, instead of suggesting the general pool.
- **`preflight` with `-Pool` output**: deduplicates `$poolErr` (one message instead of two identical ones), stops printing a redundant "corrected first line" when `-Pool/-Target` writes it, and removes the unused `$hallSubInfo` variable.
- **Dashboard `recalled` card style**: `card(it)` maps `recalled` to the grey `queued` card style instead of falling through to the purple `corrupt` style (dashboard version remains `v0.4.3`).
- **Docs cleanup**: README blockquote line break, AGENTS wording ("无需另抄副本"), and the v2.10.3 acceptance-record file-count erratum noted in the v2.10.4 record without rewriting history.

## v2.10.3 — full audit P2 closure

- **Config loader/validator unified and strict**: `pools.work.roots` must be a JSON array of non-empty strings; objects, numbers, booleans, nested arrays, empty items and an empty array are rejected identically by `Initialize-BusConfig`, daemon hot reload and `Test-BusConfig`. `pools` / `pools.work` / `pools.general` / `pools.general.dirs` must be JSON objects; non-objects are config errors instead of silently falling back to defaults. When `roots` is valid, `roots` wins and `dir` (including an empty string) is ignored with a warning; without `roots`, an explicit empty `dir` still errors.
- **Preflight DSH hall exception and error wording**: `preflight` / `Test-MsgGuard` / `Test-BusPoolTarget` agree that a registered DSH workspace is valid for the general pool (including a hall subdirectory), while task-project pool errors no longer claim the general pool only accepts the hall directory itself for DSH.
- **No more self-defeating "corrected first line"**: `preflight` and `Test-MsgGuard` pre-check invalid cwd cases (hall subdirectories, hall ancestors, the project root itself, unregistered DSH directories) and only suggest a first line when a legal pool exists for the recipient; illegal cwd cases return the concrete directory error without a suggestion that would fail again.
- **Board `等 X` + `msgId` alignment**: `agentbus-board.ps1` now treats a non-empty role `msgId` as proof of dispatch, matching `stage-plan`, and recognizes `queued` / `running` / `dispatching`.
- **Dashboard `recalled` filter**: the status dropdown includes `recalled` ("已撤回") so `#status=recalled` no longer leaves the select blank; old `#pool=工作任务` still safely falls back to `all`.
- **Active docs opencode parity**: `docs/PROTOCOL.md`, `docs/TROUBLESHOOTING.md` and their English editions now list opencode's 90-minute default, steer fallback and stage hand-in boundary; runtime README and skills updated to match.
- **Backup/rollback hygiene**: this release's backup manifest uses normalized `files\NN_...` paths; prior backups were not rewritten; rollback notes cover the deleted legacy work directory, new files not removed by rollback, the replayed backup item and CHANGELOG-only opensource sync backup.

## v2.10.2 — independent verification P2 closure

- **`stage-plan` / `board` "等 X" scan**: now walks every match and takes the first name that is a configured seat (an earlier "等 JSON" no longer hides a later "等 codex").
- **Config loader and validator aligned**: an explicit `pools.work.roots: []`, empty item or invalid root value now makes `Initialize-BusConfig` throw, matching `Test-BusConfig` instead of silently falling back to legacy `dir`; an explicit empty `pools.work.dir` also errors (v2.10.3 completes this with strict JSON array/item type checks and non-object pool checks).
- **Hall boundary and errors**: hall subdirectories are rejected cleanly in both pools (the work-pool error no longer tells you to switch to general only to be rejected there); task-project pool now also rejects any ancestor directory containing a seat hall.
- **Defaults and dashboard filters**: built-in fallback pool name changed from the legacy name to `任务项目`; dashboard `readHash` normalizes unknown agent/status/pool values to `all` so old bookmarks do not produce a blank filter or empty board.
- **opencode final rescan hardening**: `Read-TextShared` reports read success; `-Final` resets and rescans only after a successful non-empty read, otherwise it keeps polled state and logs a warning.

## v2.10.1 — hardening after independent review

- **NDJSON parsing fix**: polling cursor no longer wastes the trailing empty split slot; final parse resets state and rescans `stdout.log` from the start, eliminating dropped events across polls.
- **opencode permissions**: temporary permissions ruleset starts with `{action:"*",resource:"*",effect:"deny"}` plus explicit `external_directory: deny`; read-only allows only `read/glob/grep/skill`; write tasks require `-WriteScope`, `edit` is fail-closed (single-file scopes allow exact path + `/*`); any out-of-scope item rejects the whole task before launch.
- **resume safety**: removed bare `not found`; `failedPhase=resume` only when nothing started and the error explicitly says the session is missing; `deliver-one` trusts only that phase for opencode.
- **DSH validation for both pools**: task-project pool now validates DSH workspaces too; `Get-DshWorkspaces` filters missing and temp directories, caches in-process for 30s and no longer dumps the full workspace list in errors.
- **Task-project pool boundaries**: project root itself cannot be `-Cwd` in roots mode; hall directories and their subdirectories are blocked by prefix containment; config hot reload added to `bus-daemon` with transactional rollback on invalid config; config preflight adds `roots: []` error, blank `opencode.cli` no longer warns, roots+dir precedence is consistent.
- **opencode runner edges**: non-zero exit with reply text becomes `partial/exit`; only real rate-limit retries count as `rateLimited`; fast non-zero empty-stdout exits skip the 12-second terminal wait; timeout kill flushes 200ms; temp config/prompt files always cleaned; `touchedFiles` accepts `file_path`; docs note `tool_use` is reported only after a tool finishes.

## v2.10.0 — opencode fourth seat, task-project pool & on-demand dispatch

- **opencode seat**: new `engine/run-opencode.ps1` runs `opencode-cli run --standalone --format json --model ... [--session ...] [--auto]`; task body via stdin, NDJSON events (`step_start` / `text` / `tool_use` / `step_finish` / `retry` / `error`), session resume, timeout partial salvage, token/cache/429 audit. Read-only and write-scope isolation is injected via `OPENCODE_CONFIG` without touching project directories. `deliver-one.ps1`, `lib.ps1`, `agentmsg.ps1`, `doctor` and installer detect `opencode` / `opencode.cli` / `opencode.model`.
- **Task-project pool**: `pools.work` becomes `task-project pool` driven by `pools.work.roots` (array of project roots; concrete project folders under a root are valid `-Cwd`). Legacy `pools.work.dir` is still accepted as a single root. Seat halls live in `pools.general.dirs` and are exact-match targets for general tasks.
- **On-demand dispatch**: work packages are the unit of planning; only seats actually needed are dispatched (no requirement to fill every seat). `dependsOn` can link work-package ids while remaining compatible with legacy seat-name dependencies.
- **Docs and installer**: config example, presets (new `full-4-agents.json`), installer agent detection, bilingual docs and the public agent skill updated for the fourth seat and the two-pool model.
## v2.9.1 — 收口 `-ForFile` 写域回显与硬口径记忆自动继承

相对 v2.9.0，用户能感知的变化：

- **`send` 返回摘要补齐 `writeScope`**：`send -NoWait` 及 `send -ForFile` 的返回 JSON 同步包含 `writeScope` 字段，与 `-DryRun` 及 outbox 保持一致。
- **`-ForFile` 自动继承原任务硬口径记忆**：使用 `send -ForFile` 且未显式传 `-MemoryFile`、未加 `-NoInheritMemory` 时，自动沿来源单及同链祖先向上查找原任务挂载的 `-MemoryFile` 并重读最新版注入信封（跨自动换新会话也不丢硬红线）；显式 `-MemoryFile` 优先覆盖；原文件缺失或超限时只返回 `memoryFileInheritWarning`，不阻断发单。`trace -File` 同步暴露 `memoryFile` / `memoryFileSourceMsgId`。
- **修复**：修复 PowerShell 5.1 下 `-DryRun` 预演与信封字数统计在字典对象上的字段读取；使用 `AGENT_BUS_HOME` 独立沙箱目录时不再尝试唤醒本机全局计划任务。

## v2.9.0 — 共享文件防覆盖、按文件定向补丁、零代理成本与 429 精算、配置预检与双层记忆

- **共享文件乐观锁（`-BaseFiles` / `-OnBaseDrift`）**：派单记录文件 SHA256，开工前二次核验；默认 `warn` 在信封醒目告警要求重读磁盘最新版（`inputDrifted=true`），`block` 直接中止（`failedPhase=base_drift`）并联动暂停同会话后续排队。
- **按产物文件定向补丁（`send -ForFile` / `trace -File`）**：优先按 `state/receipts/*.json`（兜底 outbox `touchedFiles`）反查最新产出会话，默认走 `amend` 并自动回填 `Parent / To / Cwd / TaskTag / WriteScope` 且自动挂入 `-BaseFiles`；跨目录同名命中多条直接报错列候选、绝不猜错。
- **零代理原生日志成本、缓存命中率与 429 限流精算**：直接解析 Claude / Codex 原生日志与协议事件，统一缓存读/写与命中率口径；Codex 续聊按本轮增量（`turn_delta`）记账避免跨单重复统计；捕获中途 `willRetry` 与终态 429/529 限流；Codex 原生无美元金额不伪造，支持 `bus.config.json` 可选 `pricing.<model>` 单价表另算 `estimatedCostUsd`。`audit` 新增按 `TaskTag` 成本与缓存分摊、`task` vs `amend` 缓存对照和 429 限流明细。
- **`bus.config.json` 合法性预检**：`doctor` 新增 `config` 节点，校验 JSON 完整性、未知键（防拼错键名静默回退）、严格布尔值、阈值冲突、目录存在性与两池防撞目录。
- **轻量双层项目记忆（`-MemoryFile`）**：显式挂载必守硬口径小抄（默认 UTF-8 ≤ 1024 字节，超限拒单提示拆进按需查阅的长期笔记；绝不隐式扫目录），新增 `examples/project-memory-*.sample.md` 模板。

## v2.8.0 — 失败队列熔断、运行中引导 `steer`、停滞四态诊断、乒乓熔断与去敏诊断包

- **失败/越界自动暂停同会话排队 + `queue` 管理命令**：某轮以 `error` 或写域越界收口且 `queue/inbox` 仍有同会话后续排队时，自动暂停该会话防连环翻车；新增 `queue list|pause|resume|recall`（`-Discard` 同步清队，撤回单归档 `status=recalled`），`doctor` 新增 `pausedQueues`。
- **运行中主动引导 `steer`**：`steer -Id <runningMsgId> -Body "..." [-FallbackAmend]`，Codex 约 2 秒内经 `turn/steer` 注入当前轮次；Claude / DSH 原生不支持，不加参数诚实拒绝，加 `-FallbackAmend` 自动转为排队 `amend`。
- **停滞四态细分 + 需人拍板立即收口**：运行中静默超过 `monitor.stallThresholdSeconds`（默认 90 秒）时细分为 `normal` / `tool_running` / `awaiting_model` / `silent_alive`；信封新增「需人拍板」规范，遇需人类决策/授权先报 `progress -Status waiting` 并立刻结束本轮把待决项置顶。
- **定向乒乓熔断**：同一 `root` 下同一对 Agent 5 分钟内满 4 条预警、满 6 条直接熔断拦截（可在 `bus.config.json` 的 `guard.*` 调整）。
- **`doctor -Bundle` 一键去敏诊断包**：导出 `doctor-bundle-YYYYMMDD-HHmmss.zip`，自动剔除任务正文、回复与交接节选并对凭据脱敏。

## v2.7.0 — 自动会话交接 + 收口可信度 + 长任务可见性

相对 v2.5.0，用户能感知的变化：

- **自动会话交接**：同一任务同一会话最多连做 2 批（交接阈值 **40%–50%**）；第 3 单派发时总线自动开新会话，并把上一会话最后答复节选（优先「交接三样：做到哪 / 下一步 / 踩过哪些坑」）写进新信封的「交接节选」。信封新增「会话批次」「交接提示 / 交接要求」「会话交接 / 交接节选」；被派单方可在答复末尾写 `handoff: due` 提前触发；`amend` 不自动换新。`bus.config.json` 新增 `session.warnTurns` / `session.autoNewTurns`（默认 2，`autoNewTurns=0` 关闭自动换新）。`sessions` 每行新增 `autoNewOnNext` / `handoffDue`。
- **自动回执与收口核验**：收口时按写域内本轮落盘的最终文件自动生成 `state/receipts/<msgId>.json`（路径、大小、SHA256、修改时间、记录数）；`result` 附 `receiptCheck`（浅核验），`-VerifyFiles` 深核验（重算哈希与记录数）。回执与产物不一致时提示「回执与产物不一致，请以最终文件为准」。
- **运行中实时可见**：执行器运行期间约每 2 秒更新总线 outbox 的 running 快照（`sessionId`、阶段、最近活动、最后工具摘要、最近落盘产物、心跳）。新增 `watch -Id <msgId>`、`result -Brief`、`status -Brief`。
- **阶段交卷**：新增 `-CheckpointMinutes`（不写=按单轮时限 1/4 自动，夹 5–30 分钟；`0` 关闭）与 `progress -Status stage`。Codex 到点由总线中途提醒先交阶段版；Claude/DSH 写入信封约定，总线自动扫描写域内新落盘产物。
- **修复**：任务书标题识别支持 Markdown 编号、粗体、中文序号（如 `## 4.6 验收标准`）；`agentmsg.ps1` 时间字段统一输出 ISO 字符串；`audit` 报告会话健康列改按新交接阈值标记。

## v2.6.0 — 内部迭代（已并入 v2.7.0）

v2.6.0 的改动（自动回执、实时快照、阶段交卷、标题识别修复）随 v2.7.0 一并公开；v2.6.0 未单独发布。

## v2.5.0 — 首次公开

首个公开版本。相对内部 v2.4.0，主要做了三件事：

- **配置外置**：`%USERPROFILE%\.agent-bus\bus.config.json` 决定 Agent 名单、两个任务池的名字与目录、单轮时限、可选的档案目录（`hubDir`）。没有配置文件时用内置默认，行为与旧版一致。
- **一键安装**：`install.ps1` 探测环境 → 问两个目录 → 写配置 → 复制引擎 → 注册守护 → 跑体检；支持 `-Upgrade`（幂等升级）、`-Uninstall`、`-DryRun`、`-NoDaemon`。
- **发布工程**：CI 自检（UTF-8 BOM / 语法 / JSON / 私人信息扫描 / 冒烟）、文档拆分（QUICKSTART / PROTOCOL / CONFIG / TROUBLESHOOTING，中英双语，英文在 `docs/en/`）、任务书样例、Agent 技能文件。

### 已包含的既有能力（v2.4.0 及更早）

- **任务书完整性检查**：按七项（目标 / 交付物 / 写域 / 格式口径 / 参考材料 / 验收标准 / 时限）打分，缺关键项只提醒、不拦单。
- **增量补丁 `-Action amend`**：追问只投差分，收件方只做局部修订，不重读原文。
- **排队补丁合并**：同一消息链、5 分钟内仍在排队的多条 `amend`/`followup` 并成一轮（`status=merged`）。
- **发送预演 `-DryRun`**：报给谁、多少字、复用哪个会话、预计几轮、任务书缺哪几项；不写队列、不占单号。
- **消息动作**：`task` / `rework`（最多 2 轮）/ `objection` / `followup` / `amend`；深度上限、去重锁、限流。
- **会话隔离**：任务级会话键（`-TaskTag`）、同会话串行排队、交接提醒、`sessions` 账本（v2.7.0 起改为 40%–50% 阈值与自动换新）。
- **单轮时限与超时抢救**：到点前要求收尾交卷；真超时落 `partial` 并回传改动文件，会话保留可续派。
- **运维面**：守护进程 + 心跳 + 每 5 分钟看门狗（登录自启、零窗口）、`trace` 全链路溯源、`audit` 审计报告、`doctor` 全链路体检。
