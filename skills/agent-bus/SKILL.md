---
name: agent-bus
description: 通过本机 AGENT-BUS 消息总线在多个编码 Agent（Claude Code / Codex / DSH / opencode）之间派任务、打回返工、提异议、运行中引导、追链路与收结果。当用户要求"派给另一个 Agent""让 X 做 Y""查一下之前的单子""任务卡住了"时使用。
---

# AGENT-BUS 协作技能

总线装在本机：`%USERPROFILE%\.agent-bus\`，入口 `bin\agentmsg.ps1`。
配置：`%USERPROFILE%\.agent-bus\bus.config.json`（决定有哪些 Agent、任务目录在哪、队列与安全阈值）。
协议细节：仓库 `docs/PROTOCOL.md`。

> 调用一律用 `powershell.exe -NoProfile -ExecutionPolicy Bypass -File "<总线根>\bin\agentmsg.ps1"`，
> 兼容所有终端与沙箱。下文简写为 `agentmsg.ps1`。

## 0. 三条纪律

1. **先看 `doctor` 再派单**：`overall: OK`（或仅有既有会话交接 `WARN`）且 `config.valid: true`、`issues: []` 才说明守护、配置与各端通道都正常。
2. **多收件人一律非阻塞**：`send` 加 `-NoWait`，不要用 `-WaitSeconds` 串行等。
3. **完成判据是产物，不是状态**：文件已落盘且晚于派单时间就可收口；总线仍 `running` 只说明回执滞后。收口时以 `state/receipts/<msgId>.json` 与磁盘最终文件为准。

## 1. 派任务（必填 `-From` / `-To` / `-Cwd`）

长中文正文先写 UTF-8 文件，用 `-BodyFile` 投递：

```powershell
agentmsg.ps1 send -From <claude|codex|dsh|opencode> -To <...> `
  -Cwd "<目标目录>" -BodyFile "<UTF8正文文件>" -Pool "<池名>" `
  [-TaskTag "<任务标签>"] [-WriteScope "<允许改动的目录>"] [-ReadOnly] `
  [-TimeoutMinutes <1..240>] [-CheckpointMinutes <分钟|0>] [-NewSession] [-NoWait] [-DryRun] `
  [-BaseFiles "<共享文件1>;<共享文件2>" [-OnBaseDrift warn|block]] `
  [-ForFile "<产物路径>" [-NoInheritMemory]] [-MemoryFile "<硬口径.md>"]
```

- `-Cwd` 必须符合 `bus.config.json` 的两池规则（见下），否则会被"串池拦截"或边界校验拒单。
- `-Pool` / `-Target` 会自动在正文首行补 `【池】<名字>｜目标目录 <路径>`，省得手写格式。
- `-TaskTag` 是**任务身份**：同一任务跨天续聊用同一个标签；不同任务别共用。
- 首发或大任务前先 `-DryRun`：报给谁、多少字、复用什么会话、队列是否暂停、任务书缺哪几项，不真的派单。
- **共享文件乐观锁（`-BaseFiles`）**：派单时记录 SHA256，开工前二次核验。默认 `-OnBaseDrift warn`（文件有变动则在信封顶部醒目告警要求重读磁盘最新版、outbox 标 `inputDrifted=true`）；关键终稿可加 `-OnBaseDrift block` 一变即中止并暂停同会话后续排队。
- **轻量硬口径记忆（`-MemoryFile`）**：显式挂载项目必守红线小抄（UTF-8 上限 **1024 字节**，超限拒单提示拆进按需查阅的长期笔记；绝不隐式扫目录）。示例见 `examples/project-memory-hard-rules.sample.md`。

### 两个池与 opencode 席位（v2.10.x）

- 席位名单由 `bus.config.json` 的 `agents` 决定，支持 `dsh` / `claude` / `codex` / `opencode`。
- **任务项目池（work）**：`pools.work.roots` 是一个或多个项目根目录，任选根下的**具体项目文件夹**作 `-Cwd`。项目根本身不能直接用；席位门厅、门厅子目录、包含门厅的祖先目录都不能冒充项目目录。配置类型在加载器、校验器与热重载三处同口径严格校验：`roots` 必须是字符串数组、`agents` 必须是字符串数组、显式池名必须是非空字符串、路径字段必须是字符串、`pools`/`pools.work`/`pools.general`/`pools.general.dirs` 必须是对象，`timeouts`/`opencode`/`session`/`queue`/`monitor`/`guard`/`memory` 必须是对象或 `null`，写错类型会报配置错误。
- **通用任务池（general）**：Claude/Codex/opencode 只接受对应席位自己的门厅目录**本身**（精确匹配，不接受门厅子目录）；DSH 按“DSH 已登记工作区”判定，已登记的门厅子目录可以走通用池（但仍不能当项目目录）。
- 发给 DSH 的目录两池都必须在 DSH 已登记工作区里。
- **opencode 只读**：`OPENCODE_CONFIG` 注入权限表首条 `* deny` 默认拒绝 + `external_directory: deny`，仅放行 `read / glob / grep / skill`，不加 `--auto`；其他工具/任意 MCP 全部拒绝。只读没有 shell，无法自报 progress。
- **opencode 写任务**：必须带 `-WriteScope`；`edit` 按写域路径白名单 fail-closed（任一项越界整单拒），单文件写域同时放行精确路径与 `/*`。`shell` 放行以支持跑命令，但 **shell 写文件不进 `touchedFiles`，且写域扫描只覆盖 `-WriteScope` 内部——写域外 shell 改动总线不可见**（最多记 `unverified` / `verified_scan`，与 Claude Bash 同级）。opencode 大版本升级后需复测只读工具表与写域白名单。

### 任务书七项

目标 / 交付物 / 写域 / 格式与口径 / 参考材料 / 验收标准 / 时限。
缺**交付物、验收标准、写域**时收件方大概率要追问，白烧一轮 token。模板见 `examples/task-body.sample.md`。

## 2. 追问、按文件改稿与运行中引导

改一版稿、补一条数据、调一段口径——**用 `-Action amend` 或 `-ForFile`，不要重发新任务**：

```powershell
# 方式 A：显式按父单号发差分补丁
agentmsg.ps1 send -From claude -To codex -Action amend -Parent <原 msgId> `
  -Cwd "<同一目录>" -BodyFile "<只写差分的正文>" -TaskTag "<同一标签>" -WriteScope "<写域>" -NoWait

# 方式 B：直接按产物文件路径反查原产出会话并发定向 amend（推荐）
agentmsg.ps1 send -From claude -ForFile "<产物路径>" -Pool "<池名>" -BodyFile "<只写差分的正文>" -NoWait
```

- `-ForFile` 自动按 `state/receipts/*.json` 反查最新产出单，自动回填 `Parent / To / Cwd / TaskTag / WriteScope`（返回摘要同步显示 `writeScope`），默认走 `amend`，自动把该文件挂入 `-BaseFiles` 防覆盖，并自动继承原任务（及同链祖先）的 `-MemoryFile` 硬口径记忆（显式传 `-MemoryFile` 可覆盖，加 `-NoInheritMemory` 可关闭；原文件缺失/超限时只给 `memoryFileInheritWarning` 不拦单）。
- 同一链、5 分钟内还在排队的多条 amend/followup 会被自动并成一轮（记 `status=merged`，不是失败）。
- **运行中主动引导 `steer`**：如果 **Codex** 任务正在跑，需要中途补一句口径：
  ```powershell
  agentmsg.ps1 steer -Id <runningMsgId> -From claude -Body "第 3 列改成万元口径，不用重算前两章" [-FallbackAmend]
  ```
  Codex 约 2 秒内经 `turn/steer` 注入当前轮次；Claude / DSH / opencode 原生不支持，不加参数诚实拒绝，加 `-FallbackAmend` 自动转为排队 `amend`。
- **定向乒乓熔断**：同一 `root` 下同一对 Agent 5 分钟内满 4 条预警、满 6 条直接熔断拦截。

## 3. 收结果、看停滞与管队列

```powershell
agentmsg.ps1 status [-Brief]                # 守护健康、队列深度（含暂停会话数）、最近 5 条与缓存命中
agentmsg.ps1 result -Id <msgId> [-VerifyFiles] [-Brief]  # 回执 + 产物 + 自动回执核验 receiptCheck
agentmsg.ps1 wait   -Id <msgId> -Seconds 300
agentmsg.ps1 watch  -Id <msgId> [-Brief]    # 运行中实时快照：会话、阶段、停滞诊断、已落盘产物
agentmsg.ps1 queue  list|pause|resume|recall [-SessionKey "<键>"] [-Id <msgId>] [-Discard] [-Brief]
agentmsg.ps1 trace  -Id <msgId> | -File "<产物路径>"     # 整棵调用树，或按产物文件反查历次产出归属
agentmsg.ps1 audit  -Days 7 [-OutDir "<目录>"]           # 含按 TaskTag 成本/缓存分摊、429 限流明细
agentmsg.ps1 doctor [-Bundle] [-OutDir "<目录>"]         # 体检含配置合法性预检；-Bundle 一键打包去敏诊断 zip
agentmsg.ps1 sessions                       # 会话账本（批次、下一单是否自动换新）
```

- **停滞四态诊断**：运行中静默超过 90 秒时，`result -Brief` / `watch` 自动区分 `normal` / `tool_running`（工具命令运行中）/ `awaiting_model`（等模型返回或流停顿）/ `silent_alive`（进程存活无细粒度事件）。
- **需人拍板立即收口**：接单方遇到需要人类拍板、授权、补材料或登录时，先报 `progress -Status waiting -Reason decision|answer|approval|external`，再**立刻结束本轮**并把待决选项/链接放在回复最前面，禁止在轮内空等耗尽时限。
- **失败/越界自动暂停同会话队列**：某轮以 `error` 或写域越界收口且 `queue/inbox` 中仍有同会话排队单时，总线自动暂停该会话防连环翻车；用 `queue list` 查看、`queue resume [-Discard]` 放行或清队、`queue recall -Id <msgId>` 撤回单条未开跑消息。
- **收口核验**：收口时总线按写域最终文件自动生成 `state/receipts/<msgId>.json`，`result` 给出 `receiptCheck`，`-VerifyFiles` 重算 SHA256 与记录数；不一致时以最终文件为准。

终态：

| status | 含义 | 处理 |
|---|---|---|
| `done` | 完成 | 看 `reply` / `touchedFiles` / `receiptCheck` |
| `partial` | 到时限被要求交卷，半成品已回传 | 只补缺的，用 `amend` 续派同一 `-TaskTag` |
| `error` + `failedPhase=timeout` | 干到一半被切断 | 会话已保留，同 `-TaskTag` 续派，不要原样重发 |
| `error` + `failedPhase=base_drift` | `-OnBaseDrift block` 检测到共享文件已变更 | 先核对磁盘最新版，确认后再重派 |
| `merged` | 补丁被并入前一轮 | 不需要处理 |
| `recalled` | 排队中已被 `queue recall` / `resume -Discard` 撤回 | 不需要处理 |

**不要原样重发**：5 分钟去重锁会拦（防双跑写坏文件）。

## 4. 返工与异议

- 局部错：派发方直接改，或 `-Action amend` / `-ForFile` 补要求；
- 结构性错：`-Action rework -Parent <msgId>` 打回，**必须带证据**（哪份产物、哪一行、错在哪）；同一任务最多 2 轮返工，第 3 轮停下来问人类。
- 接单方发现更优方案或事实冲突：`-Action objection -Parent <msgId>` 提异议，派发方必须回应。

## 5. 卡住了查什么

1. `agentmsg.ps1 doctor` → 看 `issues` / `warnings` / `config` / `pausedQueues`；
2. `agentmsg.ps1 queue list -Brief` → 看是不是被上轮失败自动暂停了同会话后续排队；
3. `agentmsg.ps1 trace -Id <msgId>` → 看卡在哪个环节、`nativeLogPath` 在哪；
4. 需要发诊断包求助 → `agentmsg.ps1 doctor -Bundle`（自动剔除正文、回复与密钥）；
5. 仍不通 → `docs/TROUBLESHOOTING.md`。

## 6. 会话卫生

- **同一任务**复用同一会话；不同任务自动隔离，绝不共用会话（`-TaskTag` 是任务身份）。
- **交接阈值 40%–50%**（批次数兜底 2 批）：同一任务同一会话最多连做 2 批；下一单派发时**总线自动开新会话**，并把上一轮答复节选（优先「交接三样」）写进新信封的「交接节选」，不需要手动 `-NewSession`（`bus.config.json` 的 `session.autoNewTurns` 可调，设 0 关闭）。`amend` 增量补丁不自动换新。
- 信封会写明「会话批次：第 N 批」；最后一轮会要求答复开头写「交接三样：做到哪 / 下一步 / 踩过哪些坑」。被派单方自估已到阈值时，可在答复末尾单独一行写 `handoff: due`，总线下一单即换新会话。
- 与人类负责人直接对话的那个 Agent，是否换会话由人类负责人决定。
