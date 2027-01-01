# AGENT-BUS v2.10.4 Protocol Specification

> AGENT-BUS is a multi-agent message bus that runs locally on Windows. Seats such as DSH, Claude Code, Codex and opencode (the list is configured via `agents`) use the single entry point `agentmsg.ps1` to dispatch tasks to each other, send work back for rework, raise objections, steer running turns, add requirements and query results; the bus dispatches serially per session and keeps full-chain tracing and receipts.
>
> This document describes the public protocol of v2.10.4. If this document disagrees with what the engine in the release package actually validates, the engine's validation prevails.

## 1. Basic Model

- **Single entry point**: all seats call only `agentmsg.ps1`. Do not read or write the bus's queue, state or ledger directories directly, or you will break deduplication, sessions and tracing.
- **Message flow**: the sender calls `send` → the message enters the pending-dispatch queue → the resident daemon dispatches serially per session → the target agent executes → the result is written to the outbox and the ledger. The sender retrieves the result with `wait` / `result`.
- **One message, one ID**: `msgId` looks like `msg-YYYYMMDD-HHmmss-xxxxxx`; `root` identifies the whole task chain, and `parent` points to the immediate predecessor. The first message has no `parent`.
- **Status**: a message moves from the queue (`queued`) into running (`running`), and ends as `done`, `partial` or `error`; merged patches have an additional terminal state, `merged` (see §9), and messages recalled while queued end as `recalled`.
- **What the terminal states mean**: `done` means this round of execution has ended — it does not automatically mean acceptance passed; `partial` means the round was wrapped up at the time limit with half-finished work left behind; `error` means failure. Acceptance is judged on the artifact files, not on the wording of the receipt.

**Target directory and first-line declaration**

`-Cwd` is required and must be an existing directory; the bus does not implicitly inherit the current directory and does not accept a non-existent path. The first line of the body must declare the pool and the target directory:

```text
【池】<pool name>｜目标目录 C:\work\shared
```

> `【池】`, `｜` and `目标目录` are literal keywords the engine matches: keep them in Chinese even in an English setup. Only the pool name and the path are your own values.

A pool is a task category defined by the deployer to isolate workspaces. The pool name, target directory and recipient must all be on the lists the deployment allows, and the directory on the first line must match `-Cwd` exactly, or the order is rejected. Alternatively you can use `-Pool "<pool name>" -Target "<directory>"`, and the bus writes this line at the very front of the body for you, keeping the body title in the second paragraph.

## 2. Messages and Actions

`-Action` determines the meaning of a message. Apart from `task`, every action must carry `-Parent <parent msgId>`:

| Action | Meaning | Key constraints |
|---|---|---|
| `task` | New task; with `-Parent` it means dispatching further downstream | The first message creates a new `root`; a downstream dispatch does `depth + 1`; a task must not be dispatched back to an agent already on the chain |
| `rework` | The dispatcher sends the executor's work back for rework | At most 2 rounds per `root` and per `from->to`; a 3rd round is refused and must be escalated to the human owner |
| `objection` | The receiving party objects to the goal, the interpretation or the path before starting work | Only the recipient of the parent message may raise it back to the sender; limited to 1 per parent message; the dispatcher must respond |
| `followup` | A supplementary question or an additional requirement on the original task | Shares the original `root`, `depth` and session; does not open a separate task chain |
| `amend` | Delivers only the delta patch of the newly added requirements | The recipient only makes local revisions: it does not re-read the original task brief and does not rewrite whole sections |

```powershell
agentmsg.ps1 send -From claude -To codex -Cwd C:\work\codex -BodyFile task.md -NoWait
agentmsg.ps1 send -From codex -To claude -Action rework -Parent msg-20260101-120000-ab12cd -Cwd C:\work\claude -BodyFile rework.md -WriteScope out
agentmsg.ps1 send -From claude -To codex -Action amend -Parent <original msgId> -Cwd C:\work\codex -BodyFile patch.md -TaskTag demo -WriteScope out
```

The body file is UTF-8; see §1 for the first-line declaration. `-NoWait` returns immediately after dispatch; without it the call waits up to `-WaitSeconds` (default 90 seconds), and on timeout returns only the current status, which you can keep retrieving later with `wait` / `result`. `-DryRun` only rehearses and writes nothing to disk: it returns whether the message would be rejected, which session would be reused, the character counts of the body and the envelope, the expected number of rounds, and the items missing from the task brief.

When a `task` is sent, a task-brief completeness check also runs, covering seven items: goal, deliverables, write scope, format and conventions, reference materials, acceptance criteria, and time limit. Missing key items only produce a `briefWarning` hint; they do not block the order.

## 3. Envelope and Message Metadata

The bus automatically prepends an **envelope** to the body, so what the recipient sees is "envelope + original body". The envelope is part of the protocol: recipients must not delete or rewrite its fields.

| Envelope field | Meaning |
|---|---|
| `msg_id` | The ID of this message; used by `wait` / `result` / `progress` / `trace` |
| `发件人` / `收件人` / `动作` (sender / recipient / action) | Identity and `-Action` |
| `工作目录` (working directory) | The normalized absolute path; should match `-Cwd` and the first-line declaration |
| `root` / `parent` | The task-chain root ID and the immediate parent message; `parent` is empty for the first message |
| `层级` (depth) | `depth / maxDepth`; for rework it also appends "rework round: N of 2" |
| `链路` (chain) | The order of agents the message has already passed through, used for loop prevention |
| `任务标签` (task tag) | Optional; keep it the same when the same task is reused across rounds and days |
| `会话键` (session key) | Optional; which execution session this message lands in |
| `会话批次` (session batch) | Batch N of this task's session; includes the 40%–50% handover threshold and auto-new-session note (see §7) |
| `交接提示` / `交接要求` (handover hint / handover requirement) | Normal rounds show the threshold hint; the last round requires the reply to start with the three handover items: where you got to / what comes next / which pitfalls you hit |
| `会话交接` / `交接节选` (session handover / handover excerpt) | Present when the bus auto-opens a new session: the reason, plus an excerpt of the previous session's final reply (preferring the three handover items) |
| `时限` (time limit) | Optional; this round's budget and the point by which the round must be wrapped up and handed in |
| `阶段交卷` (stage hand-in) | Optional; the mid-round checkpoint set by `-CheckpointMinutes` |
| `写权限` / `允许写域` (write permission / allowed write scope) | A read-only declaration, or the subdirectories that may be modified |
| `主导提示` (lead hint) | Optional; warns when the `task` sender does not match the registered lead — warning only, never blocking |
| `盲判模式` / `输入哈希` / `禁止读取` (blind mode / input hashes / do-not-read) | The read-only state, input file hashes and do-not-read list of `-Blind` (see §12) |
| `增量补丁` / `补丁针对` / `定向文件` / `回执要求` (incremental patch / patch target / targeted file / receipt requirement) | The delta constraints, `-ForFile` target file and receipt requirements of `amend` |
| `基线文件` / `基线漂移` (base files / base drift) | `-BaseFiles` optimistic-lock verification passed, or a prominent pre-execution drift alert instructing the executor to re-read the latest file from disk |
| `项目硬口径` (project hard rules) | Compact hard-rules cheat sheet (≤1024 bytes) explicitly attached via `-MemoryFile` or automatically inherited by `-ForFile` |
| `合并投递` (merged delivery) | This message has merged N queued patches of the same chain (see §9) |
| `可再派` / `转发命令` / `异议命令` / `进度自报` / `需人拍板` / `回复方式` (re-dispatchable / forward / objection / progress / needs-you / reply method) | Chain-budget hints, reusable commands, early-exit rule when human approval is needed, and the requirement to return the result as the last reply |

When a message is enqueued, the bus records its metadata in `queue/inbox/<msgId>.json`, mainly: `id`, `from`, `to`, `action`, `root`, `parent`, `depth`, `maxDepth`, `hop`, `cwd`, `taskTag`, `taskScope`, `writeScope`, `readOnly`, `blind`, `blindInputs`, `denyPaths`, `timeoutMinutes`, `checkpointMinutes`, `session`, `status`. The envelope text is rendered from this metadata at delivery time, and the original body is stored in `body`.

Message IDs, `root` and `parent` accept only letters, digits, underscores and hyphens, are 1–128 characters long and must start with a letter or digit; any identifier containing `..`, a path separator or an absolute path is rejected.

## 4. The Chain: Depth, Rework and Loop Prevention

- **root**: created by the first `task`; `rework` / `objection` / `followup` / `amend` share the `root` of their parent message.
- **depth**: 1 for the root task; `+1` when dispatching a `task` downstream; closing actions keep the original depth. `maxDepth` defaults to 2 and can be set to 1–3 with `-MaxDepth`, with a hard ceiling of 3. Once the budget is reached you can no longer dispatch a `task`; you must do the work yourself or raise an objection.
- **Loop prevention**: if the target agent is already in `链路` (the chain), dispatching another `task` to it is refused; when `depth > 1`, the sender must already be on the chain; an agent already dispatched to within the same `root` must not be the recipient of another `task` — use `rework` or `followup` instead.
- **Total per root**: a single `root` is hard-capped at 10 interactions in total; once reached, dispatch stops and the matter goes to the human owner for confirmation.
- **Rework limit**: under the same `root`, the same `from->to` is allowed at most 2 rounds. A 3rd round is refused outright at the entry point, and the parties are required to stop and escalate to the human owner; rework must come with evidence (line numbers, document numbers, links), and a hollow "change it again" is not accepted; a single rework round must not take longer than half of the original task.
- **Objection limit**: only 1 `objection` is allowed per parent message, to avoid endless buck-passing.

## 5. Deduplication and Rate Limiting

| Mechanism | Rule |
|---|---|
| Deduplication | Same sender, same recipient, same directory, same action, same body: a repeat delivery within 5 minutes is refused outright. Execution failures unlock the lock automatically; timeout terminal states do **not** clear the deduplication lock, which prevents an unchanged resend from running twice |
| Rate limiting | A single agent may send at most 20 messages per hour |
| Total per chain | A single `root` may hold at most 10 messages |
| Directional ping-pong breaker | Within the same `root`, the same pair of agents (one-way or back-and-forth) triggers a warning at 4 messages and a hard block at 6 messages within 5 minutes (configurable via `guard.pingPong*`) |
| Body length | A single body is capped at 120,000 characters |
| Pause | After `pause` on the bus every `send` is refused; `resume` restores dispatching |

## 6. Receipts: bus-receipt and receipt.json

The executor should return the result as the **last reply** of the current session rather than sending a separate message; the reply must state the pool and the output paths. Appending a text receipt at the end of the reply is recommended:

```text
【bus-receipt】
outcome: succeeded | partial | failed
quality: pass | warn | fail
files: <artifact paths separated by semicolons; write "none" if there are none>
verification: <how it was verified, one sentence>
blockers: <unfinished or blocked items; write "none" if there are none>
```

- `outcome` decides the result badge and also accepts the Chinese values “成功 / 部分 / 失败”; `quality` is optional.
- Separate multiple `files` with `;` or `；`; `verification` records the re-read check, how many items were spot-checked, comparison against the source files, and so on; `blockers` records what is missing.
- The receipt block ends with a **blank line**; anything after the blank line is not parsed. The parsing side reads only the reply text and does not write back to the outbox / ledger; the authoritative original receipt is `queue/outbox/<msgId>.json`.

When machine verification is needed, add a line `receipt: <json path>` to the reply, pointing to the optional receipt file:

```json
{
  "outcome": "succeeded",
  "quality": "pass",
  "files": [
    { "path": "out/report.md", "sha256": "<64-char SHA256>", "sizeBytes": 16179 }
  ],
  "hashes": { "input.txt": "<64-char SHA256>" },
  "verification": "覆盖 81/81 段；哈希已核",
  "blockers": []
}
```

Elements of `files` may also be plain path strings; `hashes` holds hashes of input or other files. The parsing side reads `receipt.json` first and falls back to the text receipt if reading or parsing fails; the field contract can be validated with a JSON Schema.

**Auto receipt and closing verification (v2.6.0)**: when a round closes, the bus automatically generates `state/receipts/<msgId>.json` from the final files that landed inside the write scope during this round (path, size, SHA256, modified time, record count); the terminal outbox carries `receiptPath` and a `receipt` summary. `agentmsg.ps1 result` attaches `receiptCheck` by default (a shallow check of existence / size / time / record count); `-VerifyFiles` recomputes SHA256 and record counts; a receipt declared in the reply as `receipt: <path>` is cross-checked in the same pass. Any mismatch always prints "回执与产物不一致，请以最终文件为准" (the receipt and the artifacts disagree; trust the final files). Old messages report `verdict=no_receipt` and are never back-filled.

## 7. Sessions and TaskTag

- Session key: `<sender>-><recipient>@<normalized directory>#<taskScope>`. `taskScope` takes `-TaskTag` first, and falls back to the `root` of the message chain if absent.
- The same `-TaskTag` resolves to the same task identity across rounds and days, and follow-up dispatches reuse the original session; different tasks never share a session. `-NewSession` forces a new one, and `-NewRoot` prevents automatic inheritance from the parent message and is used to start a separate new chain.
- `rework` / `objection` / `followup` / `amend` share the `root` and `depth` of their parent message, so they normally land in the same session unless the `TaskTag` or `-NewSession` is explicitly changed.
- The ledger `state/sessions.json` records the `sessionId`, the batches already run, the update time, `lastReplyExcerpt`, `handoffDue` and `handoffFrom` attached to each task; query it with `agentmsg.ps1 sessions [-For <agent>] [-TaskTag "<tag>"]`, whose rows also carry `autoNewOnNext` and `handoffDue`.
- **Handover threshold 40%–50%; the bus switches sessions automatically (v2.7.0)**: the same task and session run at most 2 batches in a row (`session.warnTurns` / `session.autoNewTurns` in `bus.config.json`, default 2; `autoNewTurns=0` turns auto-switch off and falls back to reminding `-NewSession`). After 2 batches the response carries `sessionHealthWarning`; on the next dispatch the **bus automatically opens a new session** and puts an excerpt of the previous session's final reply (`lastReplyExcerpt`, preferring the three handover items) into the new envelope's `交接节选` line — the dispatcher does not need to pass `-NewSession`.
- Every envelope states "会话批次: batch N of this task's session" along with the 40%–50% threshold; on the last round it explicitly asks for the reply to begin with the three handover items: **where you got to, what comes next, and which pitfalls you hit**. An executor that judges it has reached the threshold may also write `handoff: due` on a line by itself at the end of its reply and the bus will switch the session on the next dispatch.
- `amend` delta patches do not trigger an auto-switch (they need the same session's context for local revisions). For an executor that talks to the human owner directly, whether to switch sessions is decided by the human owner; other executors are isolated automatically per task.

## 8. Progress Self-Reporting

While running, the receiving agent proactively reports "what it is doing / where it is stuck", so the waiting party and the task dashboard can tell "running / waiting for a person / stuck" apart.

```powershell
agentmsg.ps1 progress -Id <msgId> -Status working -Comment "已读完材料，正在整理"
agentmsg.ps1 progress -Id <msgId> -Status waiting -Reason answer -Comment "这个口径怎么定？"
agentmsg.ps1 progress -Id <msgId> -Status blocked -Reason tool -Comment "工具报错，路径过长"
agentmsg.ps1 progress -Id <msgId> -Status done -Comment "本轮交付完成"
```

| status | Meaning |
|---|---|
| `working` | Still executing |
| `waiting` | Waiting for a person to answer, authorize or decide |
| `blocked` | A tool failed, waiting on an external file, or the task needs splitting |
| `stage` | **Stage hand-in** (v2.6.0): confirmed work is on disk as a version and the agent keeps going; not the final completion |
| `done` | This round's delivery is complete (the process actually ending remains the final word) |

Reason codes: `approval` (needs authorization), `answer` (needs an answer), `decision` (needs a decision), `tool` (tool failure), `external` (waiting on something external), `split` (needs splitting), `other`.

Constraints: only messages in `running` may report; at most 1 report per message every 60 seconds, and at most 50 per task; `Comment` is capped at 200 characters and line breaks are stripped automatically; identity is checked against environment variables or `-Id` + `-From` + recipient, and impersonation is refused; records go to `state/progress/<msgId>.jsonl` and are neither written to the ledger nor put into the queue.

**Live running snapshot, 4-state stall diagnostics & mid-run steering (v2.6.0 / v2.8.0)**: not only self-reports. While an executor runs, the bus mirrors telemetry into the outbox about every 2 seconds (`status=running` snapshot with `sessionId`, `phase`, `lastActivityAt`, `lastSummary`, `lastProgress`, `recentArtifacts`, `checkpoint`, `stallReason`, `stallLabel`, `activityKind`, `steersCount` and heartbeat); view it with `watch -Id <msgId>` or `result -Id <msgId> -Brief`. Once silent past `monitor.stallThresholdSeconds` (default 90s), the bus classifies the run as `normal`, `tool_running`, `awaiting_model`, or `silent_alive`.

**Needs-you early exit (v2.8.0)**: when human approval, decision, missing material, or login is required, report `progress -Status waiting -Reason decision|answer|approval|external`, then immediately end the round with the pending options/links at the very top of the reply instead of idling until the per-round time limit.

**Mid-run steering `steer` (v2.8.0)**: `agentmsg.ps1 steer -Id <runningMsgId> -From <agent> (-Body "..." | -BodyFile <UTF8>) [-FallbackAmend]`. For Codex, guidance is delivered within ~2s via `state/steer/<msgId>/` and `turn/steer`; Claude / DSH / opencode honestly decline by default or fall back to a queued `amend` when `-FallbackAmend` is passed.

## 9. Queueing, Merging & Failure Auto-Pause

- The same `sessionKey` and the same "target agent + directory" are strictly serialized; concurrent resumes that would tear the context never happen. Different target agents may run in parallel.
- **Failure / violation queue auto-pause (v2.8.0)**: if a round ends with `status=error` (including daemon recovery `interrupted` or `base_drift` abort) or `writeViolation=true` **and** queued follow-ups for the same `sessionKey` exist in `queue/inbox`, the bus pauses that session queue (`state/queue-pauses.json`) to prevent cascading failures; no sticky pause is left when the queue is empty. Manage queues with `agentmsg.ps1 queue list|pause|resume|recall` (`resume -Discard` also recalls queued items as `status=recalled`).
- When a session frees up and the first message is about to be dispatched, the bus merges the `followup` / `amend` messages that are still queued, share the same `root` and sender and are within 5 minutes into that one body, up to 6 of them; merged messages are recorded as `status=merged`, `mergedInto=<root msgId>` and archived.
- Bodies are concatenated in chronological order, each with an "addendum N (msg ID, original time)" separator; the envelope gains one extra `合并投递` line requiring "handle them together and reply only once".
- Merging only happens at the instant of dispatch, and only messages still queued are merged; a message already dispatched is not merged back into a running turn — in that case use `amend` to deliver only the delta. The merge window and the message count are controlled by bus parameters; patches that would exceed the body limit are not merged and are dispatched separately unchanged.

## 10. Per-Round Time Limit and Timeout Rescue

- The time limit is **per round**, not for the whole task. `-TimeoutMinutes` takes 1–240; when omitted, the recipient's default applies: 30 minutes for DSH, 90 minutes for Claude Code / Codex / opencode. The limit is written into the envelope.
- **Stage hand-in (v2.6.0)**: `-CheckpointMinutes` omitted = automatic (for `task` / `rework` with a limit ≥10 minutes, one quarter of the limit, clamped to 5–30 minutes); `0` turns it off explicitly; a positive value must be earlier than the wrap-up window. At that point the executor is asked to first put confirmed work on disk and report a "stage hand-in" with `progress -Status stage`, then keep going. Currently only Codex receives a mid-round reminder at that point (via `turn/steer`); Claude / DSH / opencode rely on the envelope convention, and the bus scans the write scope for newly landed files.
- **Wrap-up window**: 10% of the budget, at least 60 seconds and at most 10 minutes. When "budget − window" is reached, the bus delivers a "wrap up and hand in now" instruction to executors that support the wrap-up mechanism (currently Codex): write the completed content to disk, state a conclusion and end the round. Executors that do not support the mechanism get no wrap-up reminder and still follow their own hard deadline, but they enjoy the rescue and session retention described in the next item just the same; a failed delivery of the wrap-up instruction does not block execution and is only recorded in the audit.
- **Hard-deadline rescue**: at the deadline, half-finished work is no longer discarded. The reply body received so far, the list of changed files and the usage figures are all written to disk: with a body, the message is recorded as `status=partial`; with an empty body, as `status=error` with `failedPhase=timeout`.
- **Session retention**: as long as a `sessionId` was obtained, `done`, `partial` and `error+timeout` are all recorded in the ledger; re-dispatching the same `TaskTag` restores the original session and carries on instead of redoing everything from scratch. The deduplication lock is still kept, so an unchanged resend is blocked.
- **Write-scope fallback**: inside the write-scope directories, files whose modification time falls in the `[start − 3 s, wrap-up]` window are scanned and unioned with the executor's change telemetry; scan-based verification is recorded as `writeVerification=verified_scan`. Anything outside the write scope remains invisible, and the warning in the audit states this limitation.
- `partial` is **not a failure** and is not counted as one; but it **does not mean acceptance passed** either — whatever is missing must be filled in the next round. Split long tasks into rounds and continue the session with the same `TaskTag`.

## 11. Write Scope and Read-Only

- When `-WriteScope` is non-empty, at least one subdirectory must resolve inside `-Cwd`; if any item escapes the bound, is written as an absolute path landing outside the cwd, or all items are invalid, the whole order is rejected — it never falls back to "the entire cwd is writable". On executors that support writable roots, only subdirectories inside the write scope enter the whitelist.
- Write tasks sent to Claude Code must carry `-WriteScope`; read-only tasks use `-ReadOnly`. Claude Code's read-only executor keeps only three tools — Read / Glob / Grep — and cannot run commands, write to disk, reach the network, use subagents or use any MCP.
- Under `-ReadOnly`, Codex uses its native read-only sandbox; write tasks use writable-root restrictions. Isolation is not equally strong everywhere: executors without a native sandbox rely on entry-point validation and post-hoc auditing.
- After execution, `touchedFiles` is verified: a write on a read-only order, or a write task writing outside `-WriteScope`, is flagged `writeViolation=true`. Bash redirection and executors that do not return a change list are recorded as `writeVerification=unverified` — neither wrongly passed as compliant nor directly judged as out of scope.
- Concurrency red line: only one writer is allowed per file at any given moment. In cross-agent collaboration, use `-WriteScope` / `-ReadOnly` to draw clear boundaries; protect shared files with `-BaseFiles`.
- **Shared-file optimistic locking (v2.9.0)**: `send -BaseFiles "<file1>;<file2>" [-OnBaseDrift warn|block]` snapshots each file's SHA256 and size at send time and re-verifies before execution. `warn` (default) injects a prominent drift warning into the envelope requiring the executor to re-read the latest file from disk (`inputDrifted=true`); `block` aborts before launch (`status=error`, `failedPhase=base_drift`), releases the dedup lock, and pauses queued same-session follow-ups.
- **File-targeted patching `-ForFile` (v2.9.0 / v2.9.1)**: `send -ForFile "<artifact>" [-NoInheritMemory]` looks up the latest producer in `state/receipts/*.json` (falling back to outbox `touchedFiles`), defaults to `-Action amend`, auto-fills `Parent / To / Cwd / TaskTag / WriteScope` (also returned in `send` summary JSON), attaches `-BaseFiles`, and automatically inherits the `-MemoryFile` hard-rules sheet from the source message or its same-chain ancestor (explicit `-MemoryFile` overrides; `-NoInheritMemory` opts out; missing/oversized files produce a non-blocking `memoryFileInheritWarning`). Ambiguous cross-directory basenames fail with a candidate list, and self-dispatch is refused.
- **Lightweight two-tier project memory (v2.9.0)**: `send -MemoryFile "<rules.md>"` explicitly injects a compact hard-rules sheet (default UTF-8 ≤ 1024 bytes, configurable via `memory.maxHardBytes`; oversized files are rejected with a hint to split background/lessons into on-demand long-term notes; directories are never auto-scanned).

## 12. Blind Review `-Blind`

Blind review is used where "the executor judges only from the specified inputs and must not look at the reference answer or draft work".

```powershell
agentmsg.ps1 send -From claude -To codex -Cwd C:\work\codex -Pool "<pool name>" -Target C:\work\codex `
  -BodyFile blind.md -TaskTag demo-blind -Blind -InputFiles "input.txt;judgement.md" `
  -DenyPaths "drafts;reference" -NoWait
```

- `-Blind` forces read-only; passing `-WriteScope` at the same time is refused outright.
- `-InputFiles` is required, with multiple files separated by `;` / `；`; the files must exist, and their SHA256 and size are computed at send time and written into the message and the envelope.
- `-DenyPaths` is written into the envelope's `禁止读取` (do-not-read) list. That list is a requirement for the audit and for the receipt declaration, not a technical read block; the executor must honour it faithfully and declare it.
- The receipt's `verification` states "blind review, do-not-read files not read"; if a do-not-read file has been seen, it must be stated truthfully at the beginning. `blind` / `blindInputs` / `denyPaths` land in the outbox and can be queried with `trace`.

## 13. Query Commands: trace / audit / doctor

| Command | Purpose |
|---|---|
| `agentmsg.ps1 trace -Id <msgId or rootId> \| -File "<artifact>"` | View the full call tree (sender/recipient, action, status, native log paths, changed files, merge links), or look up an artifact's provenance, inherited memory source, and current disk hash |
| `agentmsg.ps1 audit -Days 7 -OutDir <directory>` | Generate a Markdown audit report for the last N days: message table, cache hit ratios, per-`TaskTag` cost/cache allocation, `task` vs `amend` cache comparison, HTTP 429 rate-limit breakdown, session health, failures and write violations (native Codex logs omit USD cost and are reported honestly; optional `pricing` computes `estimatedCostUsd`) |
| `agentmsg.ps1 doctor [-Bundle] [-OutDir <directory>]` | Full-chain health check: daemon and autostart, execution channels, `bus.config.json` preflight validation, paused queues, session health, failure queue and core state integrity; `-Bundle` exports a secret-redacted, body-free diagnostic zip |
| `agentmsg.ps1 watch -Id <msgId> [-Brief]` | Live running snapshot: session, phase, last activity, 4-state stall diagnostics, steer count, landed files, stage hand-in state; `result -Id <msgId> -Brief` and `status -Brief` print a one-line plain summary |
| `agentmsg.ps1 steer` / `queue` | Inject mid-run guidance into a running Codex turn (or `-FallbackAmend` for Claude/DSH/opencode); list, pause, resume (`-Discard`), or recall queued messages per session |

Companion commands: `status` shows the heartbeat and queues; `wait -Id` / `result -Id` retrieve results (`result` attaches `receiptCheck`; `-VerifyFiles` does a deep check); `sessions` shows the session ledger (including `autoNewOnNext` and `handoffDue`); `version` shows the bus version; `pause` / `resume` pause and resume dispatching.

## 14. Collaboration Conventions

- All seats are peers under this protocol (the seat list comes from `agents` in the config). The lead agent is the interface the human owner is currently talking to directly, and is responsible for breaking tasks down, keeping task briefs complete, closing out the artifacts and reporting back; it is not the superior of the other agents and has no veto over the human owner.
- **Every order must be reviewed**: before starting, review the goal, the interpretation and the path; if there is a factual conflict or a better path, raise it first with `objection`.
- **Every objection must be answered**: the dispatcher must respond to an objection — accept it, or explain why it is not accepted; silence is not allowed.
- **Tiered fallback**: local mistakes are corrected directly by the dispatcher with a one-line notice; structural mistakes are sent back with `rework` plus evidence; differences of judgement are settled by the dispatcher's ruling.
- **Waiting has a mechanism**: a file landing on disk is completion, and acceptance looks at files rather than at reply messages; on timeout, ask only about status and assign no blame, and the dispatcher must not spin idly.
- **Quality is not authorization**: a review only supplies suggestions and evidence and creates no "pass / do not pass" gate; no agent may use a review or an objection to create a veto for itself; only the human owner can decide to stop, to proceed or to grant an exemption.
- **Closing order**: look at the artifact files and `result` first, then `status`; if the artifact has landed on disk and is later than the dispatch time, the order can be closed — `running` / `queued` only mean the receipt is lagging.

## 15. v2.10.x Additions: Fourth Seat, Task-Project Pool and Config Hot Reload

### 15.1 Seats and the task-project pool

- The seat list comes from `agents` in the config; supported values are `dsh` / `claude` / `codex` / `opencode`. Each seat has its own general-task hall `pools.general.dirs.<agent>`; for Claude/Codex/opencode, `-Cwd` must be exactly that hall directory **itself**, and hall subdirectories are rejected. **DSH exception (clarified in v2.10.3)**: DSH's general pool is validated by "registered DSH workspace", so a registered hall subdirectory is accepted (`preflight` and `send` agree), while the task-project pool still rejects halls and hall subdirectories.
- Since v2.10.0, `pools.work` is the task-project pool: any **concrete project folder** under `pools.work.roots` (an array) can be `-Cwd`. The project root itself cannot be used, nor can a hall directory, a hall subdirectory, or an ancestor directory containing a hall. Legacy `pools.work.dir` is accepted as a single root; if both exist, `roots` wins; an explicit `roots: []` is a config error (loader and validator both reject it since v2.10.2). Since v2.10.3, `roots` must be a strict JSON array of strings (objects, numbers, booleans, nested arrays and empty items are rejected), `pools` / `pools.work` / `pools.general` / `pools.general.dirs` must be JSON objects, and when `roots` is valid `dir` (including an empty string) is ignored with a warning; loader, validator and hot reload share the same decision logic.
- Directories sent to DSH must be registered DSH workspaces in both pools. `Get-DshWorkspaces` derives workspaces from the workspace file and session cache, filters missing and temp directories, and caches in-process for 30 seconds; error messages no longer dump the full workspace list.

### 15.2 The opencode seat

- `engine/run-opencode.ps1` invokes `opencode-cli run --standalone --format json --model <model> [--session <id>] [--auto]`; the task body goes through stdin and events are NDJSON: `step_start` / `text` / `tool_use` / `step_finish` / `retry` / `error`.
- **Read-only**: `OPENCODE_CONFIG` injects a temporary permissions ruleset starting with `{action:"*",resource:"*",effect:"deny"}` plus explicit `external_directory: deny`, then allows only `read / glob / grep / skill`; `--auto` is not passed.
- **Write tasks**: `-WriteScope` is mandatory; `edit` is restricted by the write-scope path allowlist and is fail-closed (any out-of-scope item rejects the whole task); a single-file write scope allows both the exact path and `/*`. `shell` is allowed for commands, but files written via `shell` do not enter `touchedFiles` and the bus write-scope scan only covers inside `-WriteScope`; out-of-scope shell changes are invisible (at most `unverified` / `verified_scan`, same as Claude Bash). After a major opencode upgrade, re-verify the read-only tool list and write-scope allowlist.
- The runner incrementally parses events and does a full `-Final` rescan of `stdout.log` (v2.10.1 fixes the cross-poll cursor off-by-one; since v2.10.2 the final rescan confirms a successful non-empty read before resetting state, otherwise it keeps polled state). Non-zero exit with reply text becomes `partial` / `failedPhase=exit`; only real rate-limit retries count toward `rateLimited`; `failedPhase=resume` is set only when nothing has started yet and the error explicitly says the session is missing.

### 15.3 Config hot reload and validation

- Since v2.10.1 the daemon watches `bus.config.json` every loop and hot-reloads it (including `agents`, both pools and derived `timeouts / session / queue / guard / memory / pricing`). A failed validation rolls back and keeps the previous config, logging a single line instead of spamming. Deleting a key falls back to the built-in default.
- The `doctor` `config` node preflight-validates `bus.config.json`: empty `pools.work.roots`, invalid `agents`, missing `opencode.cli` paths, conflicting thresholds, stringified booleans and pool collisions produce errors or warnings.
- Other v2.10.2 closures: the `stage-plan` / `board` "等 X" scan walks all matches and takes the first known seat name (so an earlier “等 JSON” no longer hides a later “等 codex”); the default fallback pool name is unified to `任务项目`; the dashboard falls back to `all` for unknown legacy hash filter values.
- Other v2.10.3 closures (full audit P2): shared strict config types (see §15.1); `preflight` and `Test-MsgGuard` pre-check invalid cwd cases (hall subdirectory, hall ancestor, project root itself, unregistered DSH directory) and no longer print a "corrected first line" that would fail again — a candidate is only printed when a legal pool exists; `board` aligns with `stage-plan` on "等 X" (a non-empty `msgId` counts as dispatched, and queued/running/dispatching are recognized); the dashboard status dropdown adds `recalled` (withdrawn), and unknown legacy hash values fall back to `all`; active docs now include opencode's default 90 minutes, steer and stage hand-in boundaries.
- Other v2.10.4 closures (independent audit P2): remaining config type edges are aligned across loader/validator/hot reload (explicit `pools.general.dirs: null`, explicit `pools.work.name`/`pools.general.name` that are null/non-string/blank, non-array `agents` or non-string items, non-string `pools.work.dir` or `pools.general.dirs.<agent>` without a valid `roots`, and non-object `timeouts`/`opencode`/`session`/`queue`/`monitor`/`guard`/`memory` when non-null; `dirs.<agent>: ""` still warns and falls back, `hubDir: null` stays valid); `stage-plan`/`board` "等 X" checks the awaited seat `X` (same effective `taskTag`, `dispatch != not_needed`, `agent`/`id` match) for a non-empty `msgId` or an active bus message, instead of the waiting role's own `msgId`; hall subdirectory errors branch by recipient `-To` (only `To=dsh` mentions the DSH exception, non-DSH recipients pointing at a DSH hall subdirectory are told plainly it is unusable, and an exact match on another seat's hall no longer suggests switching pools); `preflight` with `-Pool` deduplicates errors and stops printing a redundant corrected first line on pass; the dashboard `recalled` card uses the grey `queued` style.