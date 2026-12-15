# v2.5.0 — first public release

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

### 能做什么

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

配置、队列、账本都在 `%USERPROFILE%\.agent-bus`，不在仓库里，升级不会覆盖。

---

## English

**Agent Bus is a local, file-queue message bus for Windows** that lets coding agents (Claude Code, Codex, DSH) hand tasks to each other — with rework, objections, chain tracing and a watchdog. No server, no ports, no database.

```powershell
git clone https://github.com/Patrickstar-cool/agent-bus.git
cd agent-bus
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

Requirements: Windows 10/11, PowerShell 5.1+, and at least one agent CLI. State lives in `%USERPROFILE%\.agent-bus`; upgrades never touch it.

Known limits: Windows-only, not a sandbox, real model calls cost money.
