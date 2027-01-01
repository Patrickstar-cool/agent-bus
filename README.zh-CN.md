# Agent Bus（传话台）

**一条跑在 Windows 本机的文件队列消息总线：让 Claude Code、Codex、DSH、opencode 互相派活，不需要服务器、不开端口、不上云。**

你已经在用多个编码 Agent 了。真正卡住你的不是它们的能力，而是**你自己**：把这段代码贴给 Claude，再把报错贴给 Codex，第三遍还要重新解释背景。Agent Bus 把你从中间拿掉——Agent 之间通过一个文件夹互相派任务，看门狗保证重启之后这条线还通。

```mermaid
flowchart LR
  A[Agent A<br/>Claude / Codex / DSH / opencode] -->|agentmsg send| Q[(文件队列<br/>%USERPROFILE%\.agent-bus)]
  Q -->|守护进程投递| B[Agent B]
  B -->|回执 + outbox| Q
  Q -->|agentmsg result| A
  W[看门狗 + doctor 体检] -.-> Q
```

Windows 10/11 · PowerShell 5.1+ · MIT · 零外部依赖

---

## 它和那些"多 Agent 框架"有什么不一样

大多数框架要求你起一个服务、装一套协议 SDK、或者换一个运行时。这个反过来：

- **没有服务端**：一个 PowerShell 脚本 + 一个文件夹。没有端口在监听，卸载 = 删掉一个计划任务。
- **有闭环，不只是转发**：返工（最多 2 轮）、带证据的异议、按文件定向增量补丁（`-ForFile`）、共享文件防覆盖乐观锁（`-BaseFiles`）、运行中主动引导（`steer`）、失败队列熔断、超时抢救成 `partial`、全链路 `trace`——谁把活派给了谁、原生日志在哪，都能查。v2.10 起新增 opencode 第四席位、任务项目池（`pools.work.roots` 下任意具体项目文件夹可作 `-Cwd`，按需派单）与 opencode 默认拒绝式权限硬锁。
- **按"能长期跑"设计**：守护进程 + 心跳 + 每 5 分钟看门狗 + `doctor` 体检（含配置预检与 `-Bundle` 去敏诊断包）+ 零代理原生日志成本/缓存/429 精算 + 自动会话交接账本 + 守护配置热重载（改 `bus.config.json` 立即生效，坏配置保留旧值），重启不丢。

## 30 秒装好

```powershell
git clone https://github.com/Patrickstar-cool/agent-bus.git
cd agent-bus
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

安装器会：探测你装了哪些 Agent → 确认项目根目录（默认自动生成各席位门厅）→ 写 `%USERPROFILE%\.agent-bus\bus.config.json` → 注册计划任务与自启 → 跑一遍 `doctor`。

然后发第一条任务：

```powershell
$bus = "$env:USERPROFILE\.agent-bus\bin\agentmsg.ps1"

# 先预演：只报给谁、多少字、任务书缺什么，不真的派单
& $bus send -From claude -To codex -Cwd "$env:USERPROFILE\agent-bus\codex" `
      -Pool 通用任务 -BodyFile task.md -DryRun

# 真的派
& $bus send -From claude -To codex -Cwd "$env:USERPROFILE\agent-bus\codex" `
      -Pool 通用任务 -BodyFile task.md -NoWait

# 取结果
& $bus result -Id msg-20261215-101500-abcd
```

> `-Cwd` 与 `-Pool`：通用任务池接受各席位门厅目录本身（见 `bus.config.json` 的 `pools.general.dirs`；DSH 例外：按已登记工作区判定，已登记的门厅子目录可走通用池，但任务项目池仍拒绝）；正式项目用任务项目池（`pools.work.roots` 下的具体项目文件夹，根本身/门厅/门厅子目录/含门厅的祖先目录都不行）。配置类型在加载器、校验器与热重载三处同口径严格校验：`pools.work.roots` 必须是字符串数组、`agents` 必须是字符串数组、显式池名必须是非空字符串、路径字段必须是字符串、池配置必须是对象，`timeouts` / `opencode` / `session` / `queue` / `monitor` / `guard` / `memory` 必须是 JSON 对象或 `null`。详见 [CONFIG.md](docs/CONFIG.md)。

## 常用命令

| 命令 | 作用 |
|---|---|
| `send` | 派任务（`-Action task/rework/objection/followup/amend`，支持 `-BaseFiles`、`-ForFile`、`-MemoryFile`） |
| `result` / `wait` / `watch` | 读回执（`-VerifyFiles` / `-Brief`）、阻塞等回执，或持续盯运行快照与停滞四态诊断 |
| `steer` | 向运行中的 Codex 轮次注入中途引导（Claude/DSH/opencode 可加 `-FallbackAmend` 自动转为排队补丁） |
| `queue` | 查看、暂停、放行（`-Discard`）或撤回同会话排队消息 |
| `status` | 队列深度、守护健康、最近消息（`-Brief`） |
| `trace` | 整棵调用树（`-Id <msg>`）或按产物文件反查历次产出归属（`-File <path>`） |
| `audit -Days 7` | 导出 Markdown 审计报告（含按 `TaskTag` 成本/缓存分摊、429 限流明细） |
| `doctor` | 一键体检与 `bus.config.json` 合法性预检（`-Bundle` 一键打包去敏诊断 zip） |
| `pause` / `resume` | 暂停/恢复派单，不杀守护 |

## 前置条件

- **Windows 10 / 11**，PowerShell 5.1 或 PowerShell 7
- 至少一个：**Claude Code** CLI、**Codex** CLI（另需 Python 3）、**DSH** 桌面端（需配套插件 `dsh-external-dispatch`）、**opencode**（桌面版自带 `opencode-cli` 或 PATH 中可执行）
- 别的都不用。不需要 Node、Docker、数据库。

## DSH 接入（可选）

DSH 需要通过一个配套插件参与；不装它，总线照样能给 Claude Code 和 Codex 用：

```powershell
git clone https://github.com/Patrickstar-cool/dsh-external-dispatch.git "$env:USERPROFILE\.dsh\plugins\dsh-external-dispatch"
dsh plugin --profile desktop add "$env:USERPROFILE\.dsh\plugins\dsh-external-dispatch"
# 然后完全退出 DSH 再打开
```

总线把任务写进 `%USERPROFILE%\.dsh\dispatch\inbox`，插件让 DSH 在目标目录里开新会话执行，再把答复写回。**目标目录必须已经登记为 DSH 工作区**，否则插件会拒单。

## 它不是什么

- **不是沙箱**。Agent 以你的用户权限执行；能往队列里写字的人，就能让你的 Agent 干活。队列目录请留在本机、不要放共享盘。
- **不免费**。每个任务都是真实模型调用；`-DryRun` 和任务书检查是为了省 token，不是让 token 免费。
- **暂时不跨平台**。计划任务、VBS 启动器、PowerShell 5.1 都是 Windows 专有；POSIX 版本需要换一套守护方式。
- **不绑定模型**。它只负责传话和排队，Agent 怎么干由 Agent 决定。

## 目录结构

```
engine/        总线本体：守护、投递、执行器（含 opencode）、看门狗（13 个文件，约 530 KB）
docs/          QUICKSTART · PROTOCOL · CONFIG · TROUBLESHOOTING
install.ps1    安装 / 升级 / 卸载
presets/       最小配置：只有 Claude、Claude+Codex、三席位（DSH/Claude/Codex）、四席位全开（含 opencode）
skills/        教 Agent 用总线的技能文件
```

**代码在仓库里，状态在 `%USERPROFILE%\.agent-bus`**（队列、账本、日志、配置）。升级就是 `git pull` 后重跑 `install.ps1`——你的历史和配置不会被覆盖。

## 文档

- [快速开始](docs/QUICKSTART.md) · [协议](docs/PROTOCOL.md) · [配置](docs/CONFIG.md) · [排障](docs/TROUBLESHOOTING.md)
- English: [README.md](README.md) · [Quickstart](docs/en/QUICKSTART.md) · [Protocol](docs/en/PROTOCOL.md) · [Config](docs/en/CONFIG.md) · [Troubleshooting](docs/en/TROUBLESHOOTING.md)

## 安全

见 [SECURITY.md](SECURITY.md)。一句话：单用户、本机、不做权限隔离。

## 许可

MIT，见 [LICENSE](LICENSE)。
