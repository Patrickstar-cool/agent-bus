---
name: agent-bus
description: 通过本机 AGENT-BUS 消息总线在多个编码 Agent（Claude Code / Codex / DSH）之间派任务、打回返工、提异议、追链路与收结果。当用户要求"派给另一个 Agent""让 X 做 Y""查一下之前的单子""任务卡住了"时使用。
---

# AGENT-BUS 协作技能

总线装在本机：`%USERPROFILE%\.agent-bus\`，入口 `bin\agentmsg.ps1`。
配置：`%USERPROFILE%\.agent-bus\bus.config.json`（决定有哪些 Agent、任务目录在哪）。
协议细节：仓库 `docs/PROTOCOL.md`。

> 调用一律用 `powershell.exe -NoProfile -ExecutionPolicy Bypass -File "<总线根>\bin\agentmsg.ps1"`，
> 兼容所有终端与沙箱。下文简写为 `agentmsg.ps1`。

## 0. 三条纪律

1. **先看 `doctor` 再派单**：`overall: OK` 才说明守护、队列、各端通道都正常。
2. **多收件人一律非阻塞**：`send` 加 `-NoWait`，不要用 `-WaitSeconds` 串行等。
3. **完成判据是产物，不是状态**：文件已落盘且晚于派单时间就可收口；总线仍 `running` 只说明回执滞后。

## 1. 派任务（必填 `-From` / `-To` / `-Cwd`）

长中文正文先写 UTF-8 文件，用 `-BodyFile` 投递：

```powershell
agentmsg.ps1 send -From <claude|codex|dsh> -To <...> `
  -Cwd "<目标目录>" -BodyFile "<UTF8正文文件>" -Pool "<池名>" `
  [-TaskTag "<任务标签>"] [-WriteScope "<允许改动的目录>"] [-ReadOnly] `
  [-TimeoutMinutes <1..240>] [-CheckpointMinutes <分钟|0>] [-NewSession] [-NoWait] [-DryRun]
```

- `-Cwd` 必须落在该 Agent 的池目录里（见 `bus.config.json`），否则会被"串池拦截"。
- `-Pool` / `-Target` 会自动在正文首行补 `【池】<名字>｜目标目录 <路径>`，省得手写格式。
- `-TaskTag` 是**任务身份**：同一任务跨天续聊用同一个标签；不同任务别共用。
- 首发或大任务前先 `-DryRun`：报给谁、多少字、复用什么会话、任务书缺哪几项，不真的派单。

### 任务书七项

目标 / 交付物 / 写域 / 格式与口径 / 参考材料 / 验收标准 / 时限。
缺**交付物、验收标准、写域**时收件方大概率要追问，白烧一轮 token。模板见 `examples/task-body.sample.md`。

## 2. 追问用 `-Action amend`，不要重发新任务

改一版稿、补一条数据、调一段口径：

```powershell
agentmsg.ps1 send -From claude -To codex -Action amend -Parent <原 msgId> `
  -Cwd "<同一目录>" -BodyFile "<只写差分的正文>" -TaskTag "<同一标签>" -NoWait
```

信封会告诉收件方：**这只是差分**，不要重读原任务书、不要整章重写。
同一链、5 分钟内还在排队的多条 amend/followup 会被自动并成一轮（记 `status=merged`，不是失败）。

## 3. 收结果

```powershell
agentmsg.ps1 status                  # 队列深度、守护健康、最近消息
agentmsg.ps1 result -Id <msgId>      # 回执 + 产物 + 自动回执核验 receiptCheck
agentmsg.ps1 wait   -Id <msgId> -TimeoutSeconds 300
agentmsg.ps1 watch  -Id <msgId>      # 运行中实时快照：会话、阶段、最近活动、已落盘产物
agentmsg.ps1 trace  -Id <msgId>      # 整棵调用树 + 各端原生日志
agentmsg.ps1 sessions                # 会话账本（谁跟谁在哪个目录聊了几轮、下一单是否自动换新）
```

- 运行中看进度：`result -Id <msgId> -Brief`（一行白话）或 `watch -Id <msgId>`；即使收件方一次 `progress` 都没报，也会显示执行器心跳、最近工具摘要和写域内新落盘文件。
- 收口核验：v2.6.0 起总线按写域最终落盘文件自动生成 `state/receipts/<msgId>.json`，`result` 会给出 `receiptCheck`；加 `-VerifyFiles` 重算 SHA256 与记录数。不一致时以最终文件为准。

终态：

| status | 含义 | 处理 |
|---|---|---|
| `done` | 完成 | 看 `reply` / `touchedFiles` / `verification` |
| `partial` | 到时限被要求交卷，半成品已回传 | 只补缺的，用 `amend` 续派同一 `-TaskTag` |
| `error` + `failedPhase=timeout` | 干到一半被切断 | 会话已保留，同 `-TaskTag` 续派，不要原样重发 |
| `merged` | 补丁被并入前一轮 | 不需要处理 |

**不要原样重发**：5 分钟去重锁会拦（防双跑写坏文件）。

## 4. 返工与异议

- 局部错：派发方直接改，或 `-Action amend` 补要求；
- 结构性错：`-Action rework -Parent <msgId>` 打回，**必须带证据**（哪份产物、哪一行、错在哪）；同一任务最多 2 轮返工，第 3 轮停下来问人类。
- 接单方发现更优方案或事实冲突：`-Action objection -Parent <msgId>` 提异议，派发方必须回应。

## 5. 卡住了查什么

1. `agentmsg.ps1 doctor` → 看 `issues` / `warnings`；
2. `agentmsg.ps1 trace -Id <msgId>` → 看卡在哪个环节、`nativeLogPath` 在哪；
3. 收件方是 DSH：确认 DSH 桌面端开着、`dsh-external-dispatch` 插件已加载；
4. 收件方是 Claude/Codex：确认 CLI 能单独跑、Codex 需要 Python 3；
5. 仍不通 → `docs/TROUBLESHOOTING.md`。

## 6. 会话卫生

- **同一任务**复用同一会话；不同任务自动隔离，绝不共用会话（`-TaskTag` 是任务身份）。
- **交接阈值 40%–50%**（批次数兜底 2 批）：同一任务同一会话最多连做 2 批；下一单派发时**总线自动开新会话**，并把上一轮答复节选（优先「交接三样」）写进新信封的「交接节选」，不需要手动 `-NewSession`（`bus.config.json` 的 `session.autoNewTurns` 可调，设 0 关闭）。`amend` 增量补丁不自动换新。
- 信封会写明「会话批次：第 N 批」；最后一轮会要求答复开头写「交接三样：做到哪 / 下一步 / 踩过哪些坑」。被派单方自估已到阈值时，可在答复末尾单独一行写 `handoff: due`，总线下一单即换新会话。
- 与人类负责人直接对话的那个 Agent，是否换会话由人类负责人决定。
