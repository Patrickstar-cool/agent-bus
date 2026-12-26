# 配置（bus.config.json）

配置文件在 **`%USERPROFILE%\.agent-bus\bus.config.json`**，不在仓库里。
这样升级（`git pull` + `install.ps1`）永远不会覆盖你的设置。

没有这个文件时，引擎用内置默认值——所以删掉它不会把总线弄坏，只是回到默认目录。

## 1. 完整示例

```json
{
  "version": 1,
  "agents": ["claude", "codex"],
  "pools": {
    "work": {
      "name": "工作任务",
      "dir": "C:\\work\\shared"
    },
    "general": {
      "name": "通用任务",
      "dirs": {
        "dsh": "C:\\work\\dsh",
        "claude": "C:\\work\\claude",
        "codex": "C:\\work\\codex"
      }
    }
  },
  "hubDir": null,
  "timeouts": { "dsh": 30, "claude": 90, "codex": 90 },
  "session": { "warnTurns": 2, "autoNewTurns": 2 },
  "queue": { "pauseOnFailure": true, "pauseOnWriteViolation": true },
  "monitor": { "stallThresholdSeconds": 90 },
  "guard": {
    "pingPongWindowMinutes": 5,
    "pingPongWarnCount": 4,
    "pingPongMaxCount": 6,
    "defaultBaseDriftPolicy": "warn"
  },
  "memory": { "maxHardBytes": 1024 }
}
```

## 2. 字段说明

| 字段 | 类型 | 默认 | 说明 |
|---|---|---|---|
| `version` | int | `1` | 配置格式版本，目前只用 1 |
| `agents` | string[] | 三者全开 | 允许出现在 `-From` / `-To` 里的身份；写进来的必须是你真有的 |
| `pools.work.name` | string | `工作任务` | 共享池的名字，正文首行 `【池】<名字>｜目标目录 <路径>` 要一致 |
| `pools.work.dir` | string | `~\agent-bus\shared` | 共享池的目录：多个 Agent 协作同一批文件时用它 |
| `pools.general.name` | string | `通用任务` | 各 Agent 自己干活的池名 |
| `pools.general.dirs.<agent>` | string | `~\agent-bus\<agent>` | 该 Agent 的通用池目录，`-Cwd` 必须落在这里 |
| `hubDir` | string/null | `null` | 可选：人类控制台/档案目录。留空则 `doctor` 跳过看板相关检查 |
| `timeouts.<agent>` | int | dsh 30 / 其他 90 | 单轮时限（分钟），1–240；`-TimeoutMinutes` 可临时覆盖 |
| `session.warnTurns` | int | `2` | 同一任务同一会话跑满几批标 `health=warn`（交接阈值 40%–50% 的批次数兜底），最小 1 |
| `session.autoNewTurns` | int | `2` | 同一任务同一会话连做满几批后，下一单总线自动换新会话并带入上一轮答复节选；`0` 关闭自动换新（退回只提醒 `-NewSession`） |
| `queue.pauseOnFailure` | bool | `true` | 单轮以 `error` 收口且同会话仍有排队单时，是否自动暂停后续排队（必须写 JSON `true`/`false`，不要加引号） |
| `queue.pauseOnWriteViolation` | bool | `true` | 单轮发生写域/只读违规且同会话仍有排队单时，是否自动暂停后续排队 |
| `monitor.stallThresholdSeconds` | int | `90` | 运行中静默超过多少秒进入停滞四态诊断（最小 `10`） |
| `guard.pingPongWindowMinutes` | int | `5` | 定向乒乓熔断滑动时间窗口（分钟，最小 `1`） |
| `guard.pingPongWarnCount` | int | `4` | 同一 `root` 下同一对 Agent 在窗口内满几条发出预警（建议小于 `pingPongMaxCount`） |
| `guard.pingPongMaxCount` | int | `6` | 同一 `root` 下同一对 Agent 在窗口内满几条直接拒单熔断；`0` 关闭 |
| `guard.defaultBaseDriftPolicy` | string | `warn` | `-BaseFiles` 共享文件开工前漂移的默认策略：`warn`（信封醒目告警照常执行）或 `block`（立即中止防覆盖） |
| `memory.maxHardBytes` | int | `1024` | `-MemoryFile` 硬口径小抄的 UTF-8 字节上限（允许 `128..16384`，建议保持 `1024` 以内） |
| `pricing.<model>` | object | 留空 | 可选本地单价表（每百万 token 美元价：`inputPer1M` / `cacheReadPer1M` / `cacheWritePer1M` / `outputPer1M`）；配置后额外算出 `estimatedCostUsd`，不覆盖原生 `costUsd` |

> **配置预检（v2.9.0 起）**：`agentmsg.ps1 doctor` 内置 `bus.config.json` 合法性预检（输出在 `config` 节点），自动检查 JSON 完整性、未知键拼写错误（`unknownKeys`）、严格布尔值、阈值冲突、目录存在性与两池防撞目录。严重错误入 `issues`（`ERROR`），拼错键/缺目录/阈值风险入 `warnings`（至少 `WARN`）。

## 3. 两个池是什么

总线不让你把任务随便扔到任意目录，必须声明"这活属于哪个池"：

- **共享池（work）**：一个目录，多个 Agent 一起改同一批文件。适合"Claude 写、Codex 审"。
- **通用池（general）**：每个 Agent 一个目录，各干各的。适合互不干扰的任务。

落在哪个体检时会被校验：把通用池的目录写成共享池的名字，会被 `串池拦截` 直接拒单。这是为了防"文件写到一半发现改的不是同一份"。

## 4. 读取顺序

1. 命令行参数（`-TimeoutMinutes` 等）
2. 环境变量 `AGENT_BUS_HOME`（只影响运行态目录，不影响池配置）
3. `bus.config.json`
4. 内置默认值

## 5. 改完怎么生效

- **改配置**：立即生效，不用重启（每次调用都会重新读）。
- **守护进程**：如果改了池目录，不需要重启；改的是 `agents` 名单也不需要。只有换了引擎代码才需要重跑 `install.ps1`。

## 6. 常见配置错误

| 报错 | 原因 | 改法 |
|---|---|---|
| `配置文件解析失败` | JSON 少了逗号/多了注释 | 用编辑器校验；JSON 不支持注释 |
| `未知 Agent 'xxx'` | `agents` 里写了 dsh/claude/codex 之外的值 | 删掉；v0.1 只支持这三个 |
| `agents 至少保留一个` | 数组是空的 | 至少留一个 |
| `池名非法 '...'` | 正文首行池名和配置里的 `name` 不一致 | 统一名字，或用 `-Pool` 让总线自动写 |
| `串池拦截：...` | `-Cwd` 落在另一个池 | 改成对应池目录，或换 `-Pool` |
| 中文变乱码 | 保存成了 GBK / ANSI | 存成 UTF-8 |

## 7. 多套环境（可选）

`AGENT_BUS_HOME` 可以把运行态目录指到别处，用于测试或同时跑两套总线：

```powershell
$env:AGENT_BUS_HOME = 'D:\tmp\bus-sandbox'
& "$env:USERPROFILE\.agent-bus\bin\agentmsg.ps1" version
```

注意：计划任务与守护进程是按机器唯一的，这个变量只适合"只跑命令行、不起守护"的场景。
