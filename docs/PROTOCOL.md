# AGENT-BUS v2.10.4 协议说明

> AGENT-BUS 是 Windows 本机的多 Agent 消息总线。DSH、Claude Code、Codex、opencode 等席位通过统一入口 `agentmsg.ps1` 互派任务、打回返工、提出异议、运行中引导、补充要求和查询结果；席位名单以配置为准。总线按会话串行分派，并留存全链路溯源与回执。
>
> 本文描述 v2.10.4 的对外协议。若本文与发布包引擎的实际校验不一致，以引擎的校验结果为准。

## 1. 基本模型

- **唯一入口**：所有席位都只调用 `agentmsg.ps1`。不要直接读写总线的队列、状态或账本目录，否则会破坏去重、会话与溯源。
- **消息流**：发送方 `send` → 消息进入待派队列 → 常驻守护进程按会话串行分派 → 目标 Agent 执行 → 结果写入 outbox 与账本。发送方用 `wait` / `result` 取结果。
- **一条消息一个编号**：`msgId` 形如 `msg-YYYYMMDD-HHmmss-xxxxxx`；`root` 标识整条任务链，`parent` 指向直接上文。首条消息没有 `parent`。
- **状态**：消息从排队（`queued`）进入运行（`running`），最终为 `done`、`partial` 或 `error`；被合并的补丁另有 `merged` 终态（见 §9），在排队中撤回的消息记为 `recalled`。
- **终态含义**：`done` 表示本轮执行结束，不自动等于验收通过；`partial` 表示到时限被收尾、留有半成品；`error` 表示失败。验收看产物文件，不看回执文案。

**目标目录与首行声明**

`-Cwd` 必填，且必须是已存在的目录；总线不会隐式继承当前目录，也不接受不存在的路径。正文首行必须声明池与目标目录：

```text
【池】<池名>｜目标目录 C:\work\shared
```

池是部署方划定的任务类别，用于隔离工作区。池名、目标目录与收件方必须落在部署允许的清单内，且首行目录与 `-Cwd` 完全一致，否则拒单。也可以改用 `-Pool "<池名>" -Target "<目录>"`，由总线在正文最前面代写这一行，正文标题保持在第二段。

## 2. 消息与动作

`-Action` 决定一条消息的语义。除 `task` 外，其余动作都必须带 `-Parent <父 msgId>`：

| 动作 | 语义 | 关键约束 |
|---|---|---|
| `task` | 新任务；带 `-Parent` 时表示向下游转派 | 首条消息新建 root；转派时 `depth + 1`；不得把 task 派回链路上已有的 Agent |
| `rework` | 派发方打回执行方返工 | 同一 root、同一 `from->to` 最多 2 轮；第 3 轮拒单，须上报人类负责人 |
| `objection` | 接单方在开工前对目标、口径或路径提出异议 | 只能由父消息的收件人回给发件人；每条父消息限 1 次；派发方必须回应 |
| `followup` | 对原任务的补充追问或追加要求 | 共享原 root、depth 与会话；不另开任务链 |
| `amend` | 只投递新增要求的差分补丁 | 收件方只做局部修订，不重读原任务书、不整章重写 |

```powershell
agentmsg.ps1 send -From claude -To codex -Cwd C:\work\codex -BodyFile task.md -NoWait
agentmsg.ps1 send -From codex -To claude -Action rework -Parent msg-20260101-120000-ab12cd -Cwd C:\work\claude -BodyFile rework.md -WriteScope out
agentmsg.ps1 send -From claude -To codex -Action amend -Parent <原任务 msgId> -Cwd C:\work\codex -BodyFile patch.md -TaskTag demo -WriteScope out
```

正文文件使用 UTF-8；首行声明见 §1。`-NoWait` 表示投递后立即返回；不加时最多等待 `-WaitSeconds`（默认 90 秒），超时只返回当前状态，后续可用 `wait` / `result` 继续取。`-DryRun` 只预演、不落盘：返回是否会被拒、复用哪个会话、正文与信封字数、预计轮次，以及任务书缺项。

`task` 发送时还会做一次任务书完整性检查，七项为：目标、交付物、写域、格式与口径、参考材料、验收标准、时限。缺少关键项只产生 `briefWarning` 提示，不拦单。

## 3. 信封与消息元数据

总线会在正文前自动加一段**信封**，收件方看到的是“信封 + 原始正文”。信封是协议的一部分，收件方不要删除或改写其中的字段。

| 信封字段 | 含义 |
|---|---|
| `msg_id` | 本条消息编号；`wait` / `result` / `progress` / `trace` 都用它 |
| `发件人` / `收件人` / `动作` | 身份与 `-Action` |
| `工作目录` | 规范化后的绝对路径；应与 `-Cwd` 及首行声明一致 |
| `root` / `parent` | 任务链根号与直接父消息；首条消息的 `parent` 为空 |
| `层级` | `depth / maxDepth`；返工时附“返工轮次: 第 N / 2 轮” |
| `链路` | 已流经的 Agent 顺序，用于防回环 |
| `任务标签` | 可选；同一任务跨轮、跨天复用时保持一致 |
| `会话键` | 可选；本条落到哪个执行会话 |
| `会话批次` | 本任务同会话第 N 批；附 40%–50% 交接阈值与自动换新说明（见 §7） |
| `交接提示` / `交接要求` | 普通轮提示阈值；最后一轮明确要求答复开头写「交接三样：做到哪 / 下一步 / 踩过哪些坑」 |
| `会话交接` / `交接节选` | 自动换新会话时给出原因，并带上一会话最后答复节选（优先「交接三样」）供衔接 |
| `时限` | 可选；本轮预算及要求收尾交卷的时间点 |
| `阶段交卷` | 可选；`-CheckpointMinutes` 设定的中途先交一版时间点 |
| `写权限` / `允许写域` | 只读声明，或允许改动的子目录 |
| `主导提示` | 可选；`task` 发件人与登记主导不一致时提示，只警告不拦单 |
| `盲判模式` / `输入哈希` / `禁止读取` | `-Blind` 的只读、输入文件哈希与禁读清单（见 §12） |
| `增量补丁` / `补丁针对` / `定向文件` / `回执要求` | `amend` 的差分约束、`-ForFile` 定向文件与回执要求 |
| `基线文件` / `基线漂移` | `-BaseFiles` 共享文件乐观锁核验通过，或开工前发现文件已漂移的醒目警告（要求先重读磁盘最新版） |
| `项目硬口径` | `-MemoryFile` 显式挂载（或 `-ForFile` 自动继承）的硬口径红线小抄（≤1024 字节） |
| `合并投递` | 本条已并入 N 条排队中的同链补丁（见 §9） |
| `可再派` / `转发命令` / `异议命令` / `进度自报` / `需人拍板` / `回复方式` | 链路预算提示、可直接复用的命令、遇需人类拍板立即收口的规范，以及“把结果作为最后一条答复返回”的要求 |

消息入队时，总线在 `queue/inbox/<msgId>.json` 记录元数据，主要包括：`id`、`from`、`to`、`action`、`root`、`parent`、`depth`、`maxDepth`、`hop`、`cwd`、`taskTag`、`taskScope`、`writeScope`、`readOnly`、`blind`、`blindInputs`、`denyPaths`、`timeoutMinutes`、`checkpointMinutes`、`session`、`status`。信封文本由这些元数据在投递时渲染，原始正文保存在 `body`。

消息编号、`root`、`parent` 只允许字母、数字、下划线和短横线，长度 1–128，且必须以字母或数字开头；包含 `..`、路径分隔符或绝对路径的标识一律拒单。

## 4. 链路：深度、返工与防回环

- **root**：首条 `task` 生成；`rework` / `objection` / `followup` / `amend` 共享父消息的 root。
- **depth**：根任务为 1；向下游转派 `task` 时 `+1`；闭环动作保持原 depth。`maxDepth` 默认 2，可由 `-MaxDepth` 设为 1–3，硬顶 3。达到预算后不能再转派 task，必须自己做或提异议。
- **防回环**：目标 Agent 已在 `链路` 中时，拒绝再派 `task`；`depth > 1` 时，发件人必须已在链路上；同一 root 已派过的 Agent，不得再作为 `task` 的收件人，应改用 `rework` 或 `followup`。
- **root 总量**：同一 root 累计交互硬顶 10 条，达到后停单，交人类负责人确认。
- **返工上限**：同一 root 下同一 `from->to` 最多 2 轮。第 3 轮入口直接拒单，要求停下来上报人类负责人；返工必须带证据（行号、文号、链接），不接受“再改改”；单轮返工耗时不超过原任务的一半。
- **异议上限**：每条父消息只允许 1 次 `objection`，避免来回踢皮球。

## 5. 去重与限流

| 机制 | 规则 |
|---|---|
| 去重 | 同一发件人、同一收件人、同一目录、同一动作、同一正文，5 分钟内重复投递直接拒单。执行失败会自动解锁；超时终态**不清除**去重锁，防止原样重发造成双跑 |
| 限流 | 单个 Agent 每小时最多 20 条 |
| 链路总量 | 单个 root 最多 10 条 |
| 定向乒乓熔断 | 同一 `root` 下同一对 Agent（含单向连发与双向互发）在 5 分钟内满 4 条预警、满 6 条直接熔断拒单（`guard.pingPong*` 可调） |
| 正文长度 | 单条正文上限 120,000 字符 |
| 暂停 | 总线 `pause` 后所有 `send` 拒单，`resume` 恢复 |

## 6. 回执：bus-receipt 与 receipt.json

执行方应把结果作为本轮会话的**最后一条答复**返回，不再单独发一条消息；回信需标明池与产出路径。建议在答复末尾附文本回执：

```text
【bus-receipt】
outcome: succeeded | partial | failed
quality: pass | warn | fail
files: <产物路径，分号分隔；无产物写“无”>
verification: <怎么验的，一句话>
blockers: <未完成/阻塞项；无写“无”>
```

- `outcome` 决定结果徽标，也接受中文“成功 / 部分 / 失败”；`quality` 可选。
- `files` 多个用 `;` 或 `；` 分隔；`verification` 写重读校验、抽查件数、对比源文件等；`blockers` 写缺什么。
- 回执块以**空行**结束，空行之后的内容不参与解析。解析方只读答复文本，不回写 outbox / ledger；原始回执以 `queue/outbox/<msgId>.json` 为准。

需要机器校验时，在答复里加一行 `receipt: <json 路径>`，指向可选的回执文件：

```json
{
  "outcome": "succeeded",
  "quality": "pass",
  "files": [
    { "path": "out/report.md", "sha256": "<64 位 SHA256>", "sizeBytes": 16179 }
  ],
  "hashes": { "input.txt": "<64 位 SHA256>" },
  "verification": "覆盖 81/81 段；哈希已核",
  "blockers": []
}
```

`files` 的元素也可以是纯路径字符串；`hashes` 放输入或其他文件的哈希。解析方优先读 `receipt.json`，读取或解析失败时回退文本回执；字段约定可用 JSON Schema 校验。

**自动回执与收口核验（v2.6.0 起）**：总线在收口时按写域内本轮落盘的最终文件自动生成 `state/receipts/<msgId>.json`（路径、大小、SHA256、修改时间、记录数）；outbox 终态带 `receiptPath` 与 `receipt` 摘要。`agentmsg.ps1 result` 默认附 `receiptCheck` 做浅核验（存在性 / 大小 / 时间 / 记录数），加 `-VerifyFiles` 重算 SHA256 与记录数；答复里 `receipt: <路径>` 声明的回执同场对照。任何不一致固定提示「回执与产物不一致，请以最终文件为准」；旧消息记 `verdict=no_receipt`，不补造。

## 7. 会话与 TaskTag

- 会话键：`<发件人>-><收件人>@<规范化目录>#<taskScope>`。`taskScope` 优先取 `-TaskTag`，没有则取消息链的 `root`。
- 同一 `-TaskTag` 跨轮、跨天都落到同一任务身份，续派时复用原会话；不同任务绝不共用会话。`-NewSession` 强制新开，`-NewRoot` 阻止自动继承父消息、用于另起新链。
- `rework` / `objection` / `followup` / `amend` 共享父消息的 root 与 depth，因此通常落在同一会话，除非显式换 `TaskTag` 或 `-NewSession`。
- 账本 `state/sessions.json` 记录每个任务挂的 sessionId、已跑批次、更新时间、`lastReplyExcerpt`、`handoffDue`、`handoffFrom`；`agentmsg.ps1 sessions [-For <agent>] [-TaskTag "<标签>"]` 可查，每行带 `autoNewOnNext`、`handoffDue`。
- **交接阈值 40%–50%，总线自动换新（v2.7.0）**：同一任务同一会话最多连做 2 批（`bus.config.json` 的 `session.warnTurns` / `session.autoNewTurns`，默认 2；`autoNewTurns=0` 关闭自动换新，退回只提醒 `-NewSession`）。达到 2 批后返回 `sessionHealthWarning`；再派下一单时**总线自动开新会话**，并把上一会话最后答复节选（`lastReplyExcerpt`，优先从「交接三样」起截取）写进新信封的「交接节选」，派单方无需手动 `-NewSession`。
- 信封写明「会话批次：本任务同会话第 N 批」与 40%–50% 阈值；最后一轮明确要求答复开头写「交接三样：做到哪 / 下一步 / 踩过哪些坑」。被派单方自估已到阈值时，可在答复末尾单独一行写 `handoff: due`，总线下一单即换新会话。
- `amend` 增量补丁不自动换新（需要同一会话上下文做局部修订）。与人类负责人直接对话的执行方，是否换会话由人类负责人决定；其他执行方按任务自动隔离。

## 8. 进度自报

接单 Agent 在运行中主动报“正在做什么 / 卡在哪”，等待方与任务看板据此区分“在跑 / 等人 / 卡住”。

```powershell
agentmsg.ps1 progress -Id <msgId> -Status working -Comment "已读完材料，正在整理"
agentmsg.ps1 progress -Id <msgId> -Status waiting -Reason answer -Comment "这个口径怎么定？"
agentmsg.ps1 progress -Id <msgId> -Status blocked -Reason tool -Comment "工具报错，路径过长"
agentmsg.ps1 progress -Id <msgId> -Status done -Comment "本轮交付完成"
```

| status | 含义 |
|---|---|
| `working` | 还在执行 |
| `waiting` | 等人回答、授权或拍板 |
| `blocked` | 工具失败、等外部文件或需要拆分 |
| `stage` | **阶段交付**（v2.6.0）：先把已确认成果落盘一版、还会继续做；不是最终完成 |
| `done` | 本轮交付完成（最终仍以进程结束为准） |

原因码：`approval`（要授权）、`answer`（要回答）、`decision`（要拍板）、`tool`（工具失败）、`external`（等外部）、`split`（要拆分）、`other`。

约束：只有 `running` 的消息能报；同一消息 60 秒最多 1 条，单任务最多 50 条；`Comment` 最多 200 字并自动去换行；身份按环境变量或 `-Id + -From + 收件人` 核对，冒用拒单；记录落 `state/progress/<msgId>.jsonl`，不写 ledger、不进队列。

**运行中实时快照、停滞四态诊断与运行中引导（v2.6.0 / v2.8.0）**：不只手报。执行器运行期间，总线约每 2 秒把执行器遥测镜像到 outbox（`status=running` 快照，含 `sessionId`、`phase`、`lastActivityAt`、`lastSummary`、`lastProgress`、`recentArtifacts`、`checkpoint`、`stallReason`、`stallLabel`、`activityKind`、`steersCount`、心跳），并用 `watch -Id <msgId>`、`result -Id <msgId> -Brief` 查看。运行中静默超过 `monitor.stallThresholdSeconds`（默认 90 秒）时，自动区分为 `normal` / `tool_running`（工具命令运行中）/ `awaiting_model`（等待模型响应或流停顿）/ `silent_alive`（进程存活无细粒度事件）。

**需人拍板立即收口（v2.8.0）**：遇需人类拍板、授权、补材料或登录时，先报 `progress -Status waiting -Reason decision|answer|approval|external`，再立刻结束本轮并把待决选项/链接放在回复最前面，禁止在轮内空耗单轮时限。

**运行中主动引导 `steer`（v2.8.0）**：`agentmsg.ps1 steer -Id <runningMsgId> -From <agent> (-Body "..." | -BodyFile <UTF8文件>) [-FallbackAmend]`。Codex 通过 `state/steer/<msgId>/` 在约 2 秒内经 `turn/steer` 注入当前运行轮次；Claude / DSH / opencode 原生不支持，不加参数诚实拒绝，加 `-FallbackAmend` 自动转为同会话排队的 `amend` 补丁。

## 9. 排队、合并与失败自动暂停

- 同一 `sessionKey`、同一“目标 Agent + 目录”严格串行，绝不并发 resume 撕裂上下文；不同目标 Agent 可并行。
- **失败/越界自动暂停同会话队列（v2.8.0）**：某条消息以 `status=error`（含守护回收 `interrupted` 或 `base_drift` 阻断）或写域违规（`writeViolation=true`）收口，**且** `queue/inbox` 中仍有同一 `sessionKey` 排队单时，总线自动暂停该会话队列（记在 `state/queue-pauses.json`）防止连环翻车；若出错时后面没有排队单，则不留粘性暂停。用 `agentmsg.ps1 queue list|pause|resume|recall` 管理（`resume -Discard` 可一并撤回积压排队，撤回单记 `status=recalled` 归档）。
- 会话空出来、正要派第一条时，总线会把仍在排队、同 root、同发件人、5 分钟内的 `followup` / `amend` 合并进这一条正文，最多 6 条；被合并的单记 `status=merged`、`mergedInto=<主单号>` 并归档。
- 正文按时间顺序拼接，每条带“追补 N（单号，原时间）”分隔；信封多一行 `合并投递`，要求“一并处理、只回一次”。
- 合并只发生在派单瞬间，且只并还在排队的消息；已经派出去的单不会被并回正在跑的 turn，这种情况用 `amend` 只投差分。合并窗口与条数由总线参数控制，超过正文上限的补丁不并、原样单独派。

## 10. 单轮时限与超时抢救

- 时限是**单轮**的，不是整个任务的。`-TimeoutMinutes` 取 1–240；不写时按收件方默认：DSH 30 分钟，Claude Code / Codex / opencode 90 分钟。时限会写进信封。
- **阶段交卷（v2.6.0）**：`-CheckpointMinutes` 不写=自动（`task` / `rework` 且时限 ≥10 分钟时取时限 1/4，夹 5–30 分钟）；`0` 显式关闭；正整数必须早于收尾窗口起点。到点时要求执行方先把已确认成果落盘并用 `progress -Status stage` 报一次「阶段交付」，再继续做完。当前只有 Codex 会在到点收到运行中提醒（`turn/steer`）；Claude / DSH / opencode 以信封约定为主，总线自动扫描写域内新落盘产物。
- **收尾窗口**：预算的 10%，最少 60 秒、最多 10 分钟。到达“预算 − 窗口”时，总线向支持收尾机制的执行端（当前为 Codex）投递“立即收尾交卷”：把已完成内容落盘、给出结论、结束本轮。不支持该机制的端没有收尾提醒，仍按各自的硬截止处理，但同样享有下条的抢救与会话保留；收尾指令投递失败不阻断执行，只记录在审计里。
- **硬截止抢救**：到点后不再丢弃半成品。已收到的答复正文、改动文件清单与用量一并落盘：有正文记 `status=partial`；正文为空记 `status=error` 且 `failedPhase=timeout`。
- **会话保留**：只要拿到 sessionId，`done`、`partial`、`error+timeout` 都会记入账本；续派同一 `TaskTag` 会恢复原会话接着干，而不是从零重做。去重锁仍然保留，原样重发会被拦住。
- **写域兜底**：写域目录内按修改时间扫描 `[开工 − 3 秒, 收尾]` 窗口内的文件，与执行器的改动遥测取并集；扫描核验记 `writeVerification=verified_scan`。写域之外仍不可见，审计里的 warning 会写明这一限制。
- `partial` **不是失败**，不计入失败；但也**不等于验收通过**，缺什么要在下一轮补齐。长任务请拆轮次，用同一 `TaskTag` 续会话。

## 11. 写域与只读

- `-WriteScope` 非空时，必须能在 `-Cwd` 内解析出至少一个子目录；任一项越界、写成绝对路径落到 cwd 外，或全部无效，整单拒单，不会回退成“整个 cwd 可写”。在支持可写根的执行端，只有写域内的子目录会进入白名单。
- 发给 Claude Code 的写任务必须带 `-WriteScope`；只读任务用 `-ReadOnly`。Claude Code 的只读执行器只保留 Read / Glob / Grep 三项工具，跑命令、写盘、联网、子代理与全部 MCP 均不可用。
- Codex 在 `-ReadOnly` 下使用原生只读沙箱；写任务使用可写根限制。各端隔离强度不同，未使用原生沙箱的执行端依靠入口校验与事后审计。
- 执行后核验 `touchedFiles`：只读单出现写入，或写任务写到 `-WriteScope` 之外，标 `writeViolation=true`。Bash 重定向、未回传改动清单的执行端记为 `writeVerification=unverified`，不误判为合规，也不直接判越界。
- 并发红线：同一文件同一时间只允许一个写入方。跨 Agent 协作时用 `-WriteScope` / `-ReadOnly` 划清边界；共享文件可用 `-BaseFiles` 启用乐观锁。
- **共享文件防覆盖乐观锁（v2.9.0）**：`send -BaseFiles "<文件1>;<文件2>" [-OnBaseDrift warn|block]` 在派单时记录每个文件的 SHA256 与大小，开工前二次实算核验：`warn`（默认）在信封顶部注入醒目告警要求重读磁盘最新版，outbox 标 `inputDrifted=true`；`block` 直接中止执行（`status=error`、`failedPhase=base_drift`）、清去重锁并联动暂停同会话后续排队。
- **按产物文件反查原产出会话并发定向补丁（v2.9.0 / v2.9.1）**：`send -ForFile "<产物路径>" [-NoInheritMemory]` 优先按 `state/receipts/*.json`（兜底 outbox `touchedFiles`）反查最新产出单，未显式传 `-Action` 时自动走 `amend`，自动回填 `Parent / To / Cwd / TaskTag / WriteScope`（`send` 返回摘要同步包含 `writeScope`），自动将该文件挂入 `-BaseFiles`，并自动沿来源单及同链祖先向上继承原任务挂载的 `-MemoryFile` 硬口径记忆（显式传 `-MemoryFile` 优先覆盖，加 `-NoInheritMemory` 关闭，原文件缺失/超限时只返回 `memoryFileInheritWarning` 不阻断发单）。跨目录同名命中多条时直接报错列候选，原产出方与发件人相同时直接防呆拒绝。
- **轻量双层项目记忆（v2.9.0）**：`send -MemoryFile "<硬口径.md>"` 显式挂载项目必守硬口径小抄（默认 UTF-8 ≤ 1024 字节，可在 `memory.maxHardBytes` 调整；超限直接拒单提示拆进按需查阅的长期笔记，绝不隐式扫目录）。长期背景、避坑日志与已完成流水放在独立 Markdown 笔记中由执行方按需查阅，永不自动注入信封。

## 12. 盲判 `-Blind`

盲判用于“执行方只依据指定输入作判断，不得看参考答案或过程稿”的场景。

```powershell
agentmsg.ps1 send -From claude -To codex -Cwd C:\work\codex -Pool "<池名>" -Target C:\work\codex `
  -BodyFile blind.md -TaskTag demo-blind -Blind -InputFiles "input.txt;judgement.md" `
  -DenyPaths "drafts;reference" -NoWait
```

- `-Blind` 强制只读；同时传 `-WriteScope` 直接拒单。
- `-InputFiles` 必填，多个用 `;` / `；` 分隔；文件必须存在，发送时计算 SHA256 与大小，写进消息与信封。
- `-DenyPaths` 写进信封“禁止读取”清单。该清单是审计与回执声明要求，不是技术级读禁；执行方须如实遵守并声明。
- 回执的 `verification` 写“盲判且未读取禁读件”；如已看到禁读件，必须在开头如实写明。`blind` / `blindInputs` / `denyPaths` 会落到 outbox，可用 `trace` 查询。

## 13. 查询命令：trace / audit / doctor

| 命令 | 用途 |
|---|---|
| `agentmsg.ps1 trace -Id <msgId或rootId> \| -File "<产物路径>"` | 查看整棵调用链（收发方、动作、状态、原生日志路径、改动文件、合并关系），或按产物文件反查历次产出归属、原任务记忆来源与当前磁盘哈希是否已变 |
| `agentmsg.ps1 audit -Days 7 -OutDir <目录>` | 生成最近 N 天的协作审计摘要（Markdown）：消息表、缓存命中率、按 `TaskTag` 成本与缓存分摊、`task` vs `amend` 缓存对照、429 限流明细、会话健康、失败单与越界写（Codex 原生无美元金额不伪造，可选配置 `pricing` 另算 `estimatedCostUsd`） |
| `agentmsg.ps1 doctor [-Bundle] [-OutDir <目录>]` | 全链路体检：守护进程与自启、各席位执行通道、`bus.config.json` 合法性预检、暂停队列、会话健康、失败队列、核心状态完整性；加 `-Bundle` 一键导出剔除正文与凭据的去敏诊断 zip |
| `agentmsg.ps1 watch -Id <msgId> [-Brief]` | 运行中实时快照：会话、阶段、最近活动、停滞四态诊断、引导计数、已落盘产物、阶段交卷状态；`result -Id <msgId> -Brief` 与 `status -Brief` 给一行白话摘要 |
| `agentmsg.ps1 steer` / `queue` | 运行中向 Codex 注入中途引导（其他端可 `-FallbackAmend`）；查看、暂停、放行（`-Discard`）或撤回同会话排队消息 |

配套命令：`status` 看心跳与队列；`wait -Id` / `result -Id` 取结果（`result` 自动附 `receiptCheck`，`-VerifyFiles` 深核验）；`sessions` 看会话账本（含 `autoNewOnNext`、`handoffDue`）；`version` 看总线版本；`pause` / `resume` 暂停与恢复派单。

## 14. 协作约定

- 各席位在协议上平级（席位名单以配置的 `agents` 为准）。主导 Agent 是人类负责人当前直接对接的接口人，负责拆任务、保证任务书完整、收口产物并汇报；它不是其他 Agent 的上级，也没有对人类负责人的否决权。
- **接单必审**：开工前审目标、口径与路径；有事实冲突或更优路径，先用 `objection` 提出。
- **异议必回**：派发方收到异议必须回应，采纳或说明不采纳的理由，不许沉默。
- **分级兜底**：局部错由派发方直接改并一句话回告；结构性错用 `rework` 带证据打回；判断分歧由派发方定口径。
- **等待有机制**：文件落盘即完成，验收看文件不看回信；超时只问状态、不追责，派发方不空转。
- **质量不是授权**：复核只提供建议与证据，不创设“放行 / 不放行”的门；任何 Agent 都不能用复核或异议给自己创设否决权；只有人类负责人能决定停、走或豁免。
- **收口顺序**：先看产物文件与 `result`，再看 `status`；产物落盘且晚于派单时间即可收口，`running` / `queued` 只表示回执滞后。

## 15. v2.10.x 新增：第四席位、任务项目池与配置热重载

### 15.1 席位与任务项目池

- 席位名单以配置的 `agents` 为准，默认可选 `dsh` / `claude` / `codex` / `opencode`。每个席位在通用任务池有自己的门厅目录 `pools.general.dirs.<agent>`；Claude/Codex/opencode 的 `-Cwd` 必须精确等于自己的门厅目录**本身**，门厅子目录会被拒绝。**DSH 例外（v2.10.3 明确）**：DSH 走通用任务池按“DSH 已登记工作区”判定，已登记的门厅子目录可以通过（`preflight` 与 `send` 一致），但项目池仍拒绝门厅及其子目录。
- `pools.work` 自 v2.10.0 起为任务项目池：`pools.work.roots`（数组）下任意**具体项目文件夹**可作 `-Cwd`；项目根本身不能直接用，不能是门厅目录、门厅子目录或包含门厅的祖先目录。旧 `pools.work.dir` 作为单根兼容；两者并存时以 `roots` 为准；显式 `roots: []` 是配置错误（v2.10.2 起加载器与校验器一致直接报错）。v2.10.3 起 `roots` 必须是严格 JSON 字符串数组（拒对象/数字/布尔/嵌套数组/空项），`pools` / `pools.work` / `pools.general` / `pools.general.dirs` 非对象直接报错；`roots` 有效时 `dir`（含空串）被忽略并给 warning；加载器、校验器与热重载共用判断逻辑。
- 发给 DSH 的目录两池都必须在 DSH 已登记工作区里；`Get-DshWorkspaces` 从工作区文件与会话缓存反推，过滤已不存在目录与临时目录并做 30 秒进程内缓存，报错不回显全量工作区清单。

### 15.2 opencode 席位

- 执行器 `engine/run-opencode.ps1` 调用 `opencode-cli run --standalone --format json --model <model> [--session <id>] [--auto]`；任务正文走 stdin，事件为 NDJSON：`step_start` / `text` / `tool_use` / `step_finish` / `retry` / `error`。
- **只读**：用 `OPENCODE_CONFIG` 注入临时权限表，首条 `{action:"*",resource:"*",effect:"deny"}` 默认拒绝 + 显式 `external_directory: deny`，仅白名单放行 `read / glob / grep / skill`；不加 `--auto`。
- **写任务**：必须 `-WriteScope`；`edit` 按写域路径白名单硬限制且 fail-closed（任一项越界整单拒）；单文件写域同时放行精确路径与 `/*`。`shell` 放行以支持命令执行，但 `shell` 写文件不进 `touchedFiles`，总线写域扫描只覆盖 `-WriteScope` 内部，写域外 shell 改动不可见（最多记 `unverified` / `verified_scan`，与 Claude Bash 同级）。opencode 大版本升级后需复测只读工具表与写域白名单。
- 执行器增量解析事件 + `-Final` 全量重扫 `stdout.log`（v2.10.1 修复跨轮询游标丢事件；v2.10.2 起终态重扫先确认读取成功且非空再清空状态，读取失败保留轮询已收集状态）；非零退出但有正文记 `partial` / `failedPhase=exit`；仅真实 429/限流 retry 计入 `rateLimited`；`resume` 失效仅在“未开工且明确会话不存在”时才记 `failedPhase=resume`。

### 15.3 配置热重载与校验

- v2.10.1 起守护进程每轮检查 `bus.config.json` 变更并自动热重载（含 `agents`、两池、`timeouts / session / queue / guard / memory / pricing` 派生配置）；校验失败会回滚并保留旧配置，日志只记一条不刷屏。删掉某个配置键会回到内置默认。
- `doctor` 的 `config` 节点做合法性预检：`pools.work.roots=[]`、`agents` 非法、`opencode.cli` 路径不存在、阈值冲突、字符串布尔、两池撞目录等会报错或警告。
- v2.10.2 其他收口：`stage-plan` / `board` 的「等 X」扫描遍历全部匹配并取第一个真实席位名（混合文本先出现“等 JSON”也不会漏掉后文“等 codex”）；默认池名回退统一为 `任务项目`；看板对未知旧 hash 筛选值统一回落 `all`。
- v2.10.3 全量体检 P2 收口：配置加载/校验严格类型统一（见 §15.1）；`preflight` 与 `Test-MsgGuard` 对非法 cwd（门厅子目录、门厅祖先、项目根自身、未登记 DSH 目录）前置报错，不再输出会二次失败的“修正后的首行”，有合法池时才给出必然通过的首行候选；`board` 的「等 X」与 `stage-plan` 对齐（角色填非空 `msgId` 视为已派单，承认 queued/running/dispatching）；看板状态下拉补 `recalled`（已撤回），旧 hash 未知值回落 `all`；活跃文档补齐 opencode 默认 90 分钟、steer 与阶段交卷边界。
- v2.10.4 独立体检 P2 收口：配置加载/校验剩余类型边界补齐（显式 `pools.general.dirs: null`、显式 `pools.work.name`/`pools.general.name` 为 null/非字符串/空串、`agents` 非字符串数组或数组项非字符串、无有效 `roots` 时 `pools.work.dir` 与 `pools.general.dirs.<agent>` 非字符串、`timeouts`/`opencode`/`session`/`queue`/`monitor`/`guard`/`memory` 显式非 null 非对象均在加载/校验/热重载同口径报错；`dirs.<agent>: ""` 仍 warning 回退默认、`hubDir: null` 仍合法）；`stage-plan`/`board` 的「等 X」改查被等席位 X（同有效 `taskTag`、`dispatch != not_needed`、`agent`/`id` 命中）的非空 `msgId` 或总线活跃消息，不再拿等待者自身 `msgId` 顶替；门厅子目录报错按收件方 `-To` 分流（仅 `To=dsh` 提示 DSH 例外，非 DSH 收件方指向 DSH 门厅子目录明确不可用；精确命中他席位门厅且非 DSH 收件方不再建议改写通用池）；`preflight` 传 `-Pool` 时错误去重、预检通过不再多印“修正后的首行”；看板 `recalled` 卡片用 `queued` 灰底样式。