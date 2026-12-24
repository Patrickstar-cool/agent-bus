# v2.7.0 — auto session handover, verifiable receipts, live progress

## 中文

**Agent Bus 是一个跑在 Windows 本机的文件队列消息总线**：让 Claude Code、Codex、DSH 这几类编码 Agent 互相派任务、打回返工、提异议、追链路。没有服务器、不开端口、不需要数据库。

### 装

```powershell
git clone https://github.com/Patrickstar-cool/agent-bus.git
cd agent-bus
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

安装器会探测你装了哪些 Agent、问两个目录、写配置、注册守护进程，最后跑一遍 `doctor`。看到 `"overall": "OK"` 就能用。

### 需要

- Windows 10 / 11，PowerShell 5.1 或 7
- 至少一个：Claude Code CLI、Codex CLI（+ Python 3）、DSH 桌面端（需配套插件 [dsh-external-dispatch](https://github.com/Patrickstar-cool/dsh-external-dispatch)）

### 相对 v2.5.0 的新增

- **自动会话交接（v2.7.0）**：同一任务同一会话最多连做 2 批（交接阈值 40%–50%），下一单**总线自动开新会话**，并把上一会话最后答复节选（优先「交接三样：做到哪 / 下一步 / 踩过哪些坑」）写进新信封的「交接节选」。每单信封写明「会话批次」；最后一轮要求写好交接三样；执行方可在答复末尾写 `handoff: due` 提前触发。`bus.config.json` 的 `session.warnTurns` / `session.autoNewTurns` 可调（设 `autoNewTurns: 0` 关闭自动换新）；`amend` 补丁不自动换新。
- **自动回执 + 收口核验（v2.6.0）**：收口时按写域内最终落盘文件自动生成 `state/receipts/<msgId>.json`（路径 / 大小 / SHA256 / 修改时间 / 记录数）；`result` 附 `receiptCheck`，`-VerifyFiles` 重算哈希与记录数；不一致时提示「回执与产物不一致，请以最终文件为准」。
- **运行中实时可见（v2.6.0）**：运行期间约每 2 秒更新 outbox 的 running 快照（会话、阶段、最近活动、最后工具或撰写摘要、已落盘产物、心跳）；新增 `watch -Id <msgId>`、`result -Brief`、`status -Brief`。
- **阶段交卷（v2.6.0）**：`-CheckpointMinutes`（默认按单轮时限 1/4 自动，夹 5–30 分钟；`0` 关闭）与 `progress -Status stage`；Codex 到点收到中途提醒，Claude / DSH 信封约定 + 总线自动扫描写域产物。
- **修复**：任务书标题识别支持 Markdown 编号 / 粗体 / 中文序号；时间字段统一 ISO 输出。

### 保留的既有能力

- **派活**：`send` 支持 task / rework（最多 2 轮）/ objection / followup / amend 五种动作
- **不空等**：非阻塞投递 + `result` / `wait` 取回执；终态区分 `done` / `partial` / `error`
- **不白烧 token**：`-DryRun` 预演、任务书七项检查、增量补丁只投差分、排队补丁自动合并
- **跑得住**：守护进程 + 心跳 + 每 5 分钟看门狗，登录自启、零窗口；`doctor` 一条命令体检
- **查得到**：`trace` 看整棵调用树与原生日志，`audit` 导出审计报告，`sessions` 看会话账本

### 已知限制

- **Windows 专用**（计划任务 + VBS + PowerShell）
- **不是沙箱**：Agent 以你的用户权限执行，队列目录请留在本机
- **会花钱**：每个任务都是真实模型调用
- **协议术语是中文的**（池 / 返工 / 异议），命令本身不受影响

### 升级

```powershell
git pull
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Upgrade
```

配置、队列、账本都在 `%USERPROFILE%\.agent-bus`，不在仓库里，升级不会覆盖。升级后守护进程会按版本差自动重启。

---

## English

**Agent Bus is a local, file-queue message bus for Windows** that lets coding agents (Claude Code, Codex, DSH) hand tasks to each other — with rework, objections, chain tracing and a watchdog. No server, no ports, no database.

```powershell
git clone https://github.com/Patrickstar-cool/agent-bus.git
cd agent-bus
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

Requirements: Windows 10/11, PowerShell 5.1+, and at least one agent CLI. State lives in `%USERPROFILE%\.agent-bus`; upgrades never touch it.

### New since v2.5.0

- **Automatic session handover (v2.7.0)**: the same task and session run at most 2 batches (40%–50% handover threshold); the next dispatch automatically opens a new session and carries an excerpt of the previous final reply (preferring the three handover items) into the new envelope. Every envelope states the batch number; the last round asks for the three handover items; an executor can write `handoff: due` at the end of its reply to trigger early. Tune `session.warnTurns` / `session.autoNewTurns` in `bus.config.json` (`0` disables auto-switch); `amend` patches do not auto-switch.
- **Auto-generated receipts and closing verification (v2.6.0)**: at round close the bus writes `state/receipts/<msgId>.json` from the final files in the write scope (path / size / SHA256 / mtime / record count); `result` attaches `receiptCheck`, `-VerifyFiles` recomputes hashes and record counts.
- **Live progress (v2.6.0)**: while running, the outbox snapshot is refreshed about every 2 seconds (session, phase, last activity, last tool or writing summary, landed files, heartbeat); new `watch -Id <msgId>`, `result -Brief`, `status -Brief`.
- **Stage hand-in (v2.6.0)**: `-CheckpointMinutes` (auto = 1/4 of the time limit, clamped to 5–30 minutes; `0` disables) with `progress -Status stage`; Codex gets a mid-round reminder.
- **Fixes**: task-brief heading detection accepts Markdown numbering / bold / Chinese numerals; timestamps are emitted as ISO strings.

Known limits: Windows-only, not a sandbox, real model calls cost money.
