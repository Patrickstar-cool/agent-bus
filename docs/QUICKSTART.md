# Quickstart（5 分钟）

> 这份文档假设你已经在用 Claude Code、Codex、DSH 或 opencode 中的至少一个，并且它们能正常跑。
> 还没装 Agent 也能装总线，只是没活可派。

## 1. 需要什么

| 项 | 要求 |
|---|---|
| 系统 | Windows 10 / 11 |
| PowerShell | 5.1（系统自带）或 7.x |
| Agent | Claude Code CLI / Codex CLI（+ Python 3）/ DSH 桌面端 / opencode（桌面版自带 `opencode-cli` 或 PATH 中可执行），至少一个 |
| 网络 | 安装时不需要；Agent 自己调用模型时需要 |

## 2. 安装

```powershell
git clone https://github.com/Patrickstar-cool/agent-bus.git
cd agent-bus
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

没有 git 的话，在 GitHub 页面点 **Code → Download ZIP**，解压后进目录跑同一条命令。

安装器会问你两个问题（直接回车用默认）：

1. **启用哪些 Agent** —— 它已经自动探测过，回车即可；
2. **项目根目录** —— 默认 `%USERPROFILE%\agent-bus\projects`。正式项目在它下面建具体文件夹作 `-Cwd`（项目根目录本身不能直接用）。

它做的事：写配置 → 复制引擎到 `%USERPROFILE%\.agent-bus\bin` → 建项目根目录与各席位通用任务门厅 → 注册计划任务 `AGENT-BUS-Daemon`（登录自启 + 每 5 分钟看门狗）→ 跑 `doctor`。

不想交互：`.\install.ps1 -Yes`；只想看看会做什么：`.\install.ps1 -DryRun`。

## 3. 确认健康

```powershell
& "$env:USERPROFILE\.agent-bus\bin\agentmsg.ps1" doctor
```

看到 `"overall": "OK"` 就成了。若是 `WARN`，看 `warnings` 里的中文提示；排障见 [TROUBLESHOOTING.md](TROUBLESHOOTING.md)。

## 4. 发第一条任务

先写正文（UTF-8 文件，不含 BOM 也行）：

```markdown
把 README 的「安装」一节改成三段式，并补一条卸载说明。

交付物：README.md
验收标准：三节能独立读懂；卸载命令可直接复制运行。
```

正文首行建议写池声明；用 `-Pool` 参数时总线会自动补，不用手写：

```powershell
$bus = "$env:USERPROFILE\.agent-bus\bin\agentmsg.ps1"

# 先预演：报给谁、多少字、复用哪个会话、任务书缺哪几项
& $bus send -From claude -To codex -Cwd "$env:USERPROFILE\agent-bus\codex" `
      -Pool 通用任务 -BodyFile .\task.md -DryRun

# 正式派单（-NoWait = 投完立即返回）
& $bus send -From claude -To codex -Cwd "$env:USERPROFILE\agent-bus\codex" `
      -Pool 通用任务 -BodyFile .\task.md -NoWait
```

`-From` / `-To` 的合法取值由 `bus.config.json` 的 `agents` 决定（`dsh` / `claude` / `codex` / `opencode`）。上面的例子走**通用任务池**（各席位门厅）；正式项目可在项目根目录下新建项目文件夹，用 `-Pool 任务项目` 派单。

## 5. 收结果

```powershell
& $bus status                     # 队列与最近消息
& $bus result -Id <msgId>         # 回执 + 产物
& $bus trace  -Id <msgId>         # 整棵调用树 + 原生日志
```

终态含义：

| status | 含义 | 你该做什么 |
|---|---|---|
| `done` | 干完了 | 看 `reply` 与 `touchedFiles` |
| `partial` | 到时限被要求交卷，半成品已回传 | 只补缺的部分，用 `-Action amend` |
| `error` | 失败 | 看 `error` 与 `failedPhase`，判断是重派还是修环境 |

## 6. 升级与卸载

```powershell
# 升级：拉代码后重跑安装器，配置与历史都不会被覆盖
git pull
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Upgrade

# 卸载：移除计划任务与自启，队列/账本/配置保留
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Uninstall
```

## 7. 下一步

- 想让 Agent 自己会派活 → 把 [skills/agent-bus/SKILL.md](../skills/agent-bus/SKILL.md) 放进 Agent 的技能目录；
- 想改目录 / 加 Agent → [CONFIG.md](CONFIG.md)；
- 想知道协议细节（返工、异议、合并、超时） → [PROTOCOL.md](PROTOCOL.md)。
