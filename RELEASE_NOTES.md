# v2.9.1 — queue safety, mid-run steering, shared-file locking, native cost/429 accounting & config preflight

## 中文

**Agent Bus 是一个跑在 Windows 本机的文件队列消息总线**：让 Claude Code、Codex、DSH 这几类编码 Agent 互相派任务、打回返工、提异议、运行中引导、追链路。没有服务器、不开端口、不需要数据库。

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

### 相对 v2.7.0 的新增（含 v2.8.0 / v2.9.0 / v2.9.1）

- **共享文件乐观锁与按文件定向补丁（v2.9.0 / v2.9.1）**：
  - `send -BaseFiles "<文件>" [-OnBaseDrift warn|block]`：派单时记录 SHA256，开工前二次核验防覆盖；默认 `warn` 在信封醒目告警要求重读磁盘最新版（`inputDrifted=true`），`block` 直接中止（`failedPhase=base_drift`）并暂停同会话后续排队。
  - `send -ForFile "<产物路径>" [-NoInheritMemory]` 与 `trace -File`：基于 `state/receipts/*.json` 自动反查原产出会话并发定向 `amend`，自动回填 `Parent / To / Cwd / TaskTag / WriteScope`（返回摘要同步显示 `writeScope`）、自动挂 `-BaseFiles`，并自动继承原任务及同链祖先挂载的 `-MemoryFile` 硬口径记忆（原文件缺失或超限时只给 `memoryFileInheritWarning` 不拦单）。
- **零代理成本、缓存命中率与 429 限流精算（v2.9.0）**：
  - 直接解析 Claude / Codex 原生日志与协议事件，统一缓存读/写与命中率口径；修正 Codex 续聊按本轮增量（`turn_delta`）统计、不再把 thread 累计值跨单重复记账；捕获中途 `willRetry` 与终态 429/529 限流。
  - 坚持真实花费口径：Codex 原生无美元金额时不伪造，支持在 `bus.config.json` 显式配置可选 `pricing.<model>` 单价表另算 `estimatedCostUsd`。`audit` 新增按 `TaskTag` 成本与缓存分摊表、`task` vs `amend` 缓存对照及 429 限流明细。
- **`bus.config.json` 合法性预检（v2.9.0）**：`doctor` 新增 `config` 节点，校验 JSON 完整性、未知键（防拼错键名静默失效）、严格布尔值（拦 `"false"` 字符串）、阈值冲突、池目录存在性与两池防撞目录。
- **轻量双层项目记忆（v2.9.0）**：`send -MemoryFile "<硬口径.md>"` 显式挂载必守红线小抄（UTF-8 上限 1024 字节，超限拒单提示拆分至按需查阅的长期笔记；绝不隐式扫目录）；附 `examples/project-memory-*.sample.md` 模板。
- **失败队列熔断与队列管理（v2.8.0）**：单轮失败或写域越界且同会话仍有排队时，自动暂停后续排队防连环翻车；新增 `queue list|pause|resume|recall`（支持 `-Discard` 清队、`recalled` 归档）。
- **运行中主动引导 `steer`（v2.8.0）**：`steer -Id <runningMsgId> -Body "..." [-FallbackAmend]`——Codex 约 2 秒内经 `turn/steer` 注入运行中轮次；Claude / DSH 诚实拒绝或自动转为排队 `amend`。
- **停滞四态诊断 + 需人拍板立即收口 + 乒乓熔断 + 一键去敏诊断包（v2.8.0）**：
  - 静默超 90 秒自动细分为 `normal` / `tool_running` / `awaiting_model` / `silent_alive`；信封新增「需人拍板」立即收口规范；
  - 同 `root` 同对 Agent 5 分钟内 4 条预警 / 6 条熔断；
  - `doctor -Bundle` 一键导出脱敏诊断 zip（零正文、零回复、零密钥）。

### 升级

```powershell
git pull
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Upgrade
```

配置、队列、账本都在 `%USERPROFILE%\.agent-bus`，不在仓库里，升级不会覆盖。升级后守护进程会自动重启加载新版本。

---

## English

**Agent Bus is a local, file-queue message bus for Windows** that lets coding agents (Claude Code, Codex, DSH) hand tasks to each other — with rework, objections, mid-run steering, shared-file locking, chain tracing and a watchdog. No server, no ports, no database.

```powershell
git clone https://github.com/Patrickstar-cool/agent-bus.git
cd agent-bus
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

Requirements: Windows 10/11, PowerShell 5.1+, and at least one agent CLI. State lives in `%USERPROFILE%\.agent-bus`; upgrades never touch it.

### New since v2.7.0 (v2.8.0 + v2.9.0 + v2.9.1)

- **Shared-file optimistic locking & file-targeted patching (v2.9.0 / v2.9.1)**:
  - `send -BaseFiles "<file>" [-OnBaseDrift warn|block]` records SHA256 at dispatch time and re-verifies before execution: `warn` (default) injects a prominent drift warning into the envelope (`inputDrifted=true`); `block` aborts (`failedPhase=base_drift`) and pauses queued follow-ups on the same session.
  - `send -ForFile "<artifact>" [-NoInheritMemory]` and `trace -File` look up the original producer from `state/receipts/*.json`, auto-fill `Parent / To / Cwd / TaskTag / WriteScope` (also returned in `send` JSON summary), default to `-Action amend`, attach `-BaseFiles`, and automatically inherit the original/ancestor task's `-MemoryFile` hard-rules sheet (with graceful `memoryFileInheritWarning` if missing or oversized).
- **Proxy-free native cost, cache-hit & HTTP 429 accounting (v2.9.0)**:
  - Parses native Claude & Codex logs/protocol events directly, normalizing cache read/write/hit ratios, computing per-turn Codex deltas (`turn_delta`) instead of double-counting cumulative thread totals, and capturing mid-turn `willRetry` and terminal 429/529 rate limits.
  - Never fabricates dollar amounts when Codex native logs omit `costUsd`; optional `pricing.<model>` rates in `bus.config.json` compute a separate `estimatedCostUsd`. `audit` adds per-`TaskTag` allocation, `task` vs `amend` cache comparison, and 429 breakdowns.
- **`bus.config.json` preflight validation (v2.9.0)**: `doctor` validates JSON integrity, unknown keys, strict booleans, threshold conflicts, pool directory existence and work/general pool collisions.
- **Lightweight two-tier project memory (v2.9.0)**: `send -MemoryFile "<rules.md>"` explicitly attaches a compact hard-rules sheet (UTF-8 ≤ 1024 bytes; oversized files are rejected with a hint to split long-term notes); never scans directories implicitly.
- **Failure queue circuit-breaker & queue controls (v2.8.0)**: automatically pauses queued same-session follow-ups after an error or write-scope violation; adds `queue list|pause|resume|recall` (`-Discard`, `recalled`).
- **Mid-run steering `steer` (v2.8.0)**: injects live guidance into a running Codex turn within ~2s via `turn/steer`; Claude/DSH honestly decline or fall back to queued `amend` with `-FallbackAmend`.
- **4-state stall diagnostics, needs-you early exit, ping-pong breaker & `doctor -Bundle` (v2.8.0)**: classifies silent runs (>90s) into `normal` / `tool_running` / `awaiting_model` / `silent_alive`, caps same-pair chatter (warn at 4 / block at 6 in 5 min), and exports a secret-redacted, body-free diagnostic zip.

Known limits: Windows-only, not a sandbox, real model calls cost money.
