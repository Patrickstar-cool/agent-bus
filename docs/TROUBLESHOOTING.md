# 排障手册（TROUBLESHOOTING）

> 适用 **AGENT-BUS v2.10.4**（Windows 10/11，PowerShell 5.1 或 7）。先体检，再按症状查表。
> 本文只做诊断与修复；**不要手改** `queue\`、`state\`、`ledger.jsonl`——那会破坏去重、会话与溯源。

## 0. 先做十秒三查

安装器把引擎放在 `%USERPROFILE%\.agent-bus\bin`。开一个 PowerShell 窗口：

```powershell
$bin = Join-Path $env:USERPROFILE '.agent-bus\bin'
$bus = Join-Path $bin 'agentmsg.ps1'

& $bus version   # 引擎版本；应与 doctor 里的 daemon.version 一致
& $bus status    # 守护心跳、队列深度、最近 5 条
& $bus doctor    # overall / issues / warnings
```

下文命令只用这两个变量，不写死路径。`agentmsg.ps1` 没有装守护的子命令，所以守护与自启两条要调同目录的 `install-daemon.ps1`；编码问题必须直接操作文件字节。示例里的 `C:\work\...` 是占位，换成你自己的池目录（见 `bus.config.json`）。

## 1. 症状 → 可能原因 → 怎么办

| 症状（看到什么） | 可能原因 | 怎么办（照抄命令） |
|---|---|---|
| `doctor` 的 `"overall": "ERROR"`，`issues` 非空 | 环境级故障：守护没起、心跳不健康、守护版本与引擎不一致、核心状态 JSON 损坏、缺开机自启、找不到 `claude.exe` / `codex.exe` / `opencode-cli.exe`、Codex runner 不可用、`opencode.cli` 指定路径不存在 | `& $bus doctor` 逐条读 `issues`，中文提示就是修法；按下面对应行处理，修完对比 `& $bus version` 与 `doctor` 里的 `daemon.version` |
| `"overall": "WARN"`，只有 `warnings` | 不拦派单：`PAUSE` 未恢复、DSH 桌面端没开、旧 `dsh-dispatch` / `claude-dispatch` 技能还在、某任务会话已到 40%–50% 交接阈值（连做满 2 批）、日志占用超 100 MB、失败队列有单（配了 `hubDir` 才有看板告警） | `& $bus resume` 解 PAUSE；`& $bus sessions` 看会话批次（到阈值后下一单总线会自动换新会话并带入上一轮节选，无需手动处理；也可在答复末尾写 `handoff: due` 提前触发）；删掉 `%USERPROFILE%\.claude\skills\` 下的 `dsh-dispatch`、`claude-dispatch`；其余按 `warnings` 的中文提示逐条消 |
| `daemon.alive=false`，`daemon.healthReason` 为 `守护进程不存在` | 守护没起、被结束，或计划任务没跑；装完还没登录过 | `& "$bin\install-daemon.ps1"`（幂等：注册自启与看门狗，并拉起守护）→ `& $bus doctor` 确认 `alive=true`、`beatAgeSeconds` 为个位数（安装脚本退出码非 0 时会打出 `healthReason`） |
| `daemon.alive=true` 但 `healthy=false`；`healthReason` 为 `daemon.json 缺失`、`daemon.json 损坏或无法解析`、`心跳已停滞 N 秒` | `state\daemon.json` 没写成功、写到一半被杀，或卡死超过 30 秒健康线 / 90 秒看门狗线 | `& $bus status` 看 `daemon` 段；翻 `%USERPROFILE%\.agent-bus\logs\daemon-YYYYMMDD.log` 末尾；等一个看门狗周期（≤5 分钟）再 `& $bus doctor`——心跳缺失、停滞或版本过期会被受控重启；仍不行按“守护掉线”那行重装；**不要手改或删 `daemon.json`** |
| `autostart.scheduledTask=false`（或 `startupVbs=false`） | 计划任务被删或被安全软件清掉；换过安装目录；注册时无权限建登录触发器，只剩每 5 分钟触发器 | `& "$bin\install-daemon.ps1"` → `& $bus doctor` 确认两项都为 `true`、`taskState` 为 `Ready` 或 `Running` |
| 发往 DSH 的单失败，`failedPhase=dsh_no_pickup`，`error` 说 150 秒内没有接单记录 | DSH 桌面端没开，或 `dsh-external-dispatch` 插件没加载；未认领的投递已被撤回 `%USERPROFILE%\.dsh\dispatch\cancelled\` | `& $bus result -Id <msgId>` 确认；`& $bus doctor` 看 `endpoints.dshRunning`；开好 DSH 后 `& $bus send -From claude -To dsh -Action followup -Parent <msgId> -Cwd C:\work\dsh -Pool 通用任务 -BodyFile .\v2.md -NoWait` |
| 发往 Claude 的单失败，`failedPhase=no_pickup`，`error` 说执行器 180 秒未写回接单状态 | `claude.exe` 没找到（`doctor` 的 `endpoints.claudeExe` 为空）、Claude Code 没登录或 CLI 损坏、`%USERPROFILE%\.claude\dispatch` 写不进、同会话已有单在跑 | `& $bus doctor` 看 `claudeExe`；`& $bus trace -Id <msgId>` 取 `nativeLogPath`；再看 `%USERPROFILE%\.claude\dispatch\logs\<msgId>.log`；修好 CLI 后直接重派（启动失败类会解除去重锁；要换会话加 `-NewSession`；若 `claude` 在终端能跑而 `doctor` 仍报红，是体检只查 VS Code 扩展目录，以 `failedPhase` 与日志为准） |
| 发往 opencode 的单失败（`failedPhase=no_pickup` / `launcher_missing` / `parse`） | `endpoints.opencodeCli` 为空或路径不存在、opencode 未登录/报错、同会话已有单在跑 | `& $bus doctor` 看 `endpoints.opencodeCli`；`& $bus trace -Id <msgId>` 取 `nativeLogPath` 并看 `%USERPROFILE%\.agent-bus\opencode\logs\<msgId>.log` / `.stdout.log`；修好 CLI 或登录后重派（启动失败类会自动解除去重锁） | `python.exe` / `python` / `py.exe` 都不在 PATH；装的是应用商店占位程序；Python 3 没装 | `& $bus doctor` 看 `endpoints.codexRunner.python` / `launcher` / `error`；装 Python 3（勾 Add to PATH）并重启一次电脑让守护带上新 PATH，再 `& $bus doctor` 到 `ok=true`，然后原样重派（失败单已自动解除去重锁） |
| `result -Id <msgId>` 长期 `status=queued` | 同一会话前面还有单（总线按会话串行，不并发）；该会话因上轮失败/越界被自动暂停（v2.8.0）；守护没起；`PAUSE` 未恢复 | `& $bus status -Brief` 与 `& $bus queue list -Brief` 查看是否被自动暂停；若已暂停，核查原因后用 `& $bus queue resume -Id <msgId>` 放行（或加 `-Discard` 撤回积压排队）；全局 PAUSE 用 `& $bus resume`；守护掉了按“守护掉线”那行重装；**不要手删 `queue\inbox`** |
| 长期 `status=running`，不回执 | 长任务（正常）；工具/模型停滞；还没到单轮时限（DSH 30 分钟、Claude/Codex/opencode 90 分钟，可由 `-TimeoutMinutes` 改） | `& $bus watch -Id <msgId> -Brief` 或 `& $bus result -Id <msgId> -Brief` 看停滞四态诊断（`tool_running` / `awaiting_model` / `silent_alive`）；只有 Codex 支持运行中 `& $bus steer -Id <msgId> -From <我> -Body "..."`（Claude/DSH/opencode 会诚实拒绝，可加 `-FallbackAmend` 转排队补丁）；阶段交卷对 Codex 是到点运行中提醒，Claude/DSH/opencode 为信封约定＋写域自动扫描；`& $bus trace -Id <msgId>` 看 `nativeLogPath` 末尾；不要杀掉进程后原样重发 |
| 共享文件基线漂移导致 `status=error`、`failedPhase=base_drift` | 使用了 `-BaseFiles` + `-OnBaseDrift block`，且排队期间目标共享文件已被改动或删除 | 先查看磁盘最新版文件，确认增量修改仍适用后重派（`base_drift` 已自动清除去重锁）；若同会话后续有排队单，用 `& $bus queue list -Brief` 检查并用 `queue resume` 放行或撤回 |
| `doctor` 报 `config.valid=false` 或 `config.unknownKeys` / 配置 `warnings` | `bus.config.json` 存在拼错键名、字符串布尔（如 `"false"`）、阈值冲突、目录不存在、两池撞目录、`pools.work.roots` 为空数组或含对象/数字/嵌套数组等非字符串项、`pools`/`pools.work`/`pools.general`/`pools.general.dirs` 为 `null` 或非对象、`agents` 非字符串数组或含非字符串项、显式池名 `null`/非字符串/空串、路径字段为非字符串、`timeouts`/`opencode`/`session`/`queue`/`monitor`/`guard`/`memory` 写成非对象、`opencode.cli` 路径不存在 | `& $bus doctor` 逐条看 `config.errors` / `config.warnings` / `config.unknownKeys`，按提示修正 `%USERPROFILE%\.agent-bus\bus.config.json`（改完即生效，无需重启守护；v2.10.3 起加载器、校验器与热重载同口径，v2.10.4 补齐显式 `null`/非字符串/非对象等剩余边界） |
| 报 `乒乓熔断拦截` | 同一 `root` 下同一对 Agent 在 5 分钟内交互达 6 条 | 停下整合增量要求，合并为一次清晰的 `amend` 或交由人类拍板；如需调整窗口或上限可改 `bus.config.json` 的 `guard.pingPong*` |
| 超时后 `status=partial` | 到时限被要求交卷，不是失败；`reply` 与 `audit.touchedFiles` 里有半成品；去重锁仍保留 | `& $bus result -Id <msgId>` 读 `reply` / `touchedFiles`；只补缺的：`& $bus send -From claude -To codex -Action amend -Parent <msgId> -TaskTag <原任务标签> -Cwd C:\work\codex -Pool 通用任务 -BodyFile .\patch.md -NoWait`（原单没写 `-TaskTag` 就省掉这一项） |
| 超时后 `status=error`、`failedPhase=timeout` | 到点没交卷且正文为空（干到一半被切断）；会话已记入账本，可续跑 | `& $bus result -Id <msgId>`；`& $bus sessions -For codex` 确认会话在账本；续派：`& $bus send -From claude -To codex -Action followup -Parent <msgId> -TaskTag <原任务标签> -Cwd C:\work\codex -Pool 通用任务 -BodyFile .\next.md -NoWait`；任务太大就拆轮次或调大 `-TimeoutMinutes` |
| 原样重发被拒：`重复投递拦截：5 分钟内已发过完全相同的内容…` | 5 分钟去重锁：同发件人、同收件人、同目录、同动作、同正文；`done` / `partial` / `error+timeout` 都不解锁（防双跑写坏文件） | 等 5 分钟；或改正文再发；或改用 `& $bus send -From claude -To codex -Action followup -Parent <msgId> -Cwd C:\work\codex -Pool 通用任务 -BodyFile .\v2.md -NoWait`；**不要删 `state\seen.json`** |
| 中文乱码，或脚本一跑就报 `Unexpected token`、`缺少 }` 之类语法错 | `.ps1` 存成了 UTF-8 **无 BOM**；PowerShell 5.1 按 GBK 解析中文，字节错位后引号、括号对不上 | 按 §2 检查并补 BOM；所有 `.ps1` 都必须是 UTF-8 with BOM |
| 只有消息正文乱码，收件方看到问号或怪字 | `-BodyFile` 存成了 GBK / ANSI（总线一律按 UTF-8 读），或复制途中编码被改 | 先用 `& $bus send -From claude -To codex -Cwd C:\work\codex -Pool 通用任务 -BodyFile .\task.md -DryRun` 看正文；用编辑器另存为 UTF-8（BOM 可有可无）再发 |

## 2. `.ps1` 丢了 BOM 怎么补

PowerShell 5.1 不会把无 BOM 的文件当 UTF-8：它按系统代码页（简体中文为 GBK）解码，中文注释和字符串被拆成乱字节，常见表现就是语法错或输出乱码。检查与修复：

```powershell
# 1) 看前三字节：正常是 EF-BB-BF
[BitConverter]::ToString([IO.File]::ReadAllBytes((Join-Path $bin 'lib.ps1'))[0..2])

# 2) 确认文件本身是 UTF-8（只是缺 BOM）后，原地补回；可对整个 bin 跑
Get-ChildItem $bin -Filter *.ps1 | ForEach-Object {
  $u8 = [Text.UTF8Encoding]::new($false)
  [IO.File]::WriteAllText($_.FullName, [IO.File]::ReadAllText($_.FullName, $u8), [Text.UTF8Encoding]::new($true))
}
```

- 第 2 步只适用于**本来就是 UTF-8** 的文件；若某个文件曾被存成 GBK，先把中文转回 UTF-8，否则会把乱码固化。
- 编辑器里请选 “UTF-8 with BOM”（VS Code：右下角编码 → Save with Encoding → UTF-8 with BOM），不要选“UTF-8”。
- 修完 `& $bus version` 能正常显示中文，再跑一次 `& $bus doctor`。
- `git pull` 后若发现某个 `.ps1` 的 BOM 丢了，多半是编辑器或合并工具重存过；按上面补回即可。

## 3. 仍然不行时该提供什么

先用 `& $bus doctor -Bundle` 一键导出**已脱敏、不含任务正文与回复**的诊断包 `doctor-bundle-*.zip`，再按需补充下面几项后开 issue（手工贴日志前请先删掉真实目录、任务内容与令牌）：

1. `& $bus doctor` 的完整 JSON 输出，以及 `& $bus version` 的输出；
2. 按症状取对应日志：守护与派单看 `%USERPROFILE%\.agent-bus\logs\daemon-YYYYMMDD.log`；单条投递看 `%USERPROFILE%\.agent-bus\logs\msg-<msgId>.log`；Claude 看 `%USERPROFILE%\.claude\dispatch\logs\<msgId>.log`；Codex 看 `%USERPROFILE%\.agent-bus\codex\logs\<msgId>.log`；DSH 看 `%USERPROFILE%\.dsh\dispatch\`（`cancelled\` 是撤回件）；
3. `& $bus trace -Id <msgId>`（或 rootId）的输出；
4. 环境与复现：Windows 版本、PowerShell 版本、装了哪几个 Agent、发单命令与正文首行、是否改过 `bus.config.json`。

> 只给一句“报错了”通常无法定位；`doctor` + `version` + 对应日志三样齐了，绝大多数问题一次看完。
