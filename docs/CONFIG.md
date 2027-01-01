# 配置（bus.config.json）

配置文件在 **`%USERPROFILE%\.agent-bus\bus.config.json`**，不在仓库里。
这样升级（`git pull` + `install.ps1`）永远不会覆盖你的设置。

没有这个文件时，引擎用内置默认值——所以删掉它不会把总线弄坏，只是回到默认目录。

## 1. 完整示例

```json
{
  "version": 1,
  "agents": ["dsh", "claude", "codex", "opencode"],
  "pools": {
    "work": {
      "name": "任务项目",
      "roots": ["C:\\work"]
    },
    "general": {
      "name": "通用任务",
      "dirs": {
        "dsh": "C:\\work\\dsh",
        "claude": "C:\\work\\claude",
        "codex": "C:\\work\\codex",
        "opencode": "C:\\work\\opencode"
      }
    }
  },
  "hubDir": null,
  "timeouts": { "dsh": 30, "claude": 90, "codex": 90, "opencode": 90 },
  "session": { "warnTurns": 2, "autoNewTurns": 2 },
  "queue": { "pauseOnFailure": true, "pauseOnWriteViolation": true },
  "monitor": { "stallThresholdSeconds": 90 },
  "guard": {
    "pingPongWindowMinutes": 5,
    "pingPongWarnCount": 4,
    "pingPongMaxCount": 6,
    "defaultBaseDriftPolicy": "warn"
  },
  "memory": { "maxHardBytes": 1024 },
  "opencode": { "model": "opencode-go/deepseek-v4.1-flash", "cli": "" }
}
```

## 2. 字段说明

| 字段 | 类型 | 默认 | 说明 |
|---|---|---|---|
| `version` | int | `1` | 配置格式版本，目前只用 1 |
| `agents` | string[] | 四者全开 | 允许出现在 `-From` / `-To` 里的身份：`dsh` / `claude` / `codex` / `opencode`；写进来的必须是你真有的。v2.10.4 起必须是字符串数组（字符串/对象/数字或数组项非字符串都报配置错误） |
| `pools.work.name` | string | `任务项目` | 任务项目池的名字，正文首行 `【池】<名字>｜目标目录 <路径>` 要一致；显式存在时必须是非空字符串（`null`/非字符串/空串报错，v2.10.4） |
| `pools.work.roots` | string[] | —（见下） | 首选：项目根白名单（可多个，必须是 JSON 字符串数组；对象、数字、布尔、嵌套数组、空项、空数组都报配置错误）。项目目录必须是某个根之下的**具体子文件夹**；**不能直接用项目根本身**，也不能是门厅/门厅子目录/包含任一门厅的祖先目录 |
| `pools.work.dir` | string | `~\agent-bus\shared` | 旧版单根兼容字段（视为单根）；同时写 `roots` 与 `dir` 时以 `roots` 为准（`roots` 有效时 `dir` 即使是空串也被忽略并给 warning）；没有有效 `roots` 时显式 `dir: ""` 报配置错误，且值必须是字符串（对象/数字/布尔/数组报错，v2.10.4）。v2.10.3 起加载器、校验器与热重载共用同一判断逻辑 |
| `pools.general.name` | string | `通用任务` | 各 Agent 通用任务池的名字；显式存在时必须是非空字符串（`null`/非字符串/空串报错，v2.10.4） |
| `pools.general.dirs.<agent>` | string | `~\agent-bus\<agent>` | 该 Agent 的通用任务门厅目录；`-Cwd` 必须是门厅目录**本身**（精确匹配，不接受门厅子目录）。`<agent>` 支持 `dsh` / `claude` / `codex` / `opencode`。v2.10.4 起值必须是字符串（对象/数字/布尔/数组报错）；`""` 仍给 warning 并回退默认目录；`dirs: null` 报配置错误（加载器与校验器一致） |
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
| `opencode.model` | string | `opencode-go/deepseek-v4.1-flash` | opencode 席位使用的模型（必须显式传给 `opencode-cli --model`） |
| `opencode.cli` | string | 留空自动查找 | `opencode-cli.exe` 路径；留空按桌面版安装目录 / CLI 缓存 / PATH 自动查找（可留空，不再报 warning） |

> **配置预检（v2.9.0 起；v2.10.x 扩展）**：`agentmsg.ps1 doctor` 在 `config` 节点校验 `bus.config.json`：JSON 完整性、未知键（`unknownKeys`）、严格布尔值、阈值冲突、目录存在性、两池防撞、`agents` 合法值（四席位，必须是字符串数组且项为字符串）、`opencode.model/cli`、`pools.work.roots` 必须是字符串数组且每项为非空字符串，`pools` / `pools.work` / `pools.general` / `pools.general.dirs` 必须是 JSON 对象（类型错误直接入 error），显式 `pools.work.name` / `pools.general.name` 必须是非空字符串，无有效 `roots` 时 `pools.work.dir` 与 `pools.general.dirs.<agent>` 必须是字符串，`timeouts` / `opencode` / `session` / `queue` / `monitor` / `guard` / `memory` 显式且非 `null` 时必须是 JSON 对象（v2.10.4）。严重错误入 `issues`（`ERROR`），拼错键/缺目录/阈值风险入 `warnings`（至少 `WARN`）。`Initialize-BusConfig` / 守护热重载与 `Test-BusConfig` 共用同一判断逻辑（v2.10.3 起，v2.10.4 补齐剩余类型边界）。

> `【池】`、`｜` 和 `目标目录` 是引擎逐字匹配的关键字，必须保留中文；只有池名和路径由你决定。

## 3. 两个池是什么

总线不让你把任务随便扔到任意目录，必须声明"这活属于哪个池"：

- **任务项目池（work）**：以任务项目文件夹为中心（v2.10.0 起）。`pools.work.roots` 是一个或多个项目根目录，任选根下的一个**具体项目文件夹**作为 `-Cwd`；所有被选中的 Agent 都可以在同一个项目目录里协作。项目根本身不能直接用，门厅目录/门厅子目录/包含门厅的祖先目录也不能冒充项目目录。
- **通用任务池（general）**：每个 Agent 一个门厅目录，各干各的杂活。`-Cwd` 必须是自己的门厅目录**本身**（精确匹配；Claude/Codex/opencode 的门厅子目录会被明确拒绝，不会误导你换池）。DSH 的目标目录须为已登记工作区（两池皆同）；**DSH 例外（v2.10.3 起）**：DSH 走通用任务池时已登记的门厅子目录也可以（`preflight` 与 `send` 一致放行），但项目池仍拒绝。

落在哪个池会被校验：把门厅目录写成任务项目池的名字、把项目目录写成通用池的名字，都会被 `串池拦截` 或边界校验直接拒单。这是为了防"文件写到一半发现改的不是同一份"或"项目目录覆盖了通用门厅"。

## 4. 读取顺序

1. 命令行参数（`-TimeoutMinutes` 等）
2. 环境变量 `AGENT_BUS_HOME`（只影响运行态目录，不影响池配置）
3. `bus.config.json`
4. 内置默认值

## 5. 改完怎么生效

- **命令行**：每次调用都会重新读配置，立即生效。
- **守护进程**：v2.10.1 起守护每轮检测 `bus.config.json` 变更并自动热重载（含 `agents`、两池名与目录、`timeouts / session / queue / guard / memory / pricing` 等派生配置）；配置校验失败会记一条日志并保留旧配置，不刷屏。删掉某个键会回到内置默认。
- **引擎代码**：只有换了 `.ps1` / `.py` 代码才需要重启守护或重跑 `install.ps1`。

## 6. 常见配置错误

| 报错 | 原因 | 改法 |
|---|---|---|
| `配置文件解析失败` | JSON 少了逗号/多了注释 | 用编辑器校验；JSON 不支持注释 |
| `未知 Agent 'xxx'` | `agents` 里写了 `dsh`/`claude`/`codex`/`opencode` 之外的值 | 删掉；目前只支持这四个 |
| `agents 至少保留一个` | 数组是空的 | 至少留一个 |
| `pools.work.roots 不能为空数组` | 显式写了 `"roots": []` | 写至少一个项目根目录（如 `["C:\\work"]`），或删掉 `roots` 使用旧 `dir` |
| `pools.work.roots 必须是路径字符串数组` / `第 N 项必须是路径字符串` | `roots` 写成了对象、数字、布尔、嵌套数组，或数组里混入非字符串/空项 | 改成纯字符串数组，如 `["C:\\work"]` |
| `pools 必须是 JSON 对象` / `pools.work 必须是 JSON 对象` / `pools.general 必须是 JSON 对象` / `pools.general.dirs 必须是 JSON 对象` | 把池配置写成了字符串、`null` 等非对象类型 | 按示例恢复为 `pools.work` / `pools.general` / `pools.general.dirs` 对象 |
| `pools.work.name 必须是非空字符串` / `pools.general.name 必须是非空字符串` | 显式把池名写成 `null`、数字或空串 | 删掉该键用默认名，或写成非空字符串 |
| `agents 必须是非空数组` / `agents 必须是字符串数组` / `第 N 项必须是字符串` | `agents` 写成字符串（如 `"claude"`）、对象、数字或数组里混入非字符串 | 写成字符串数组，如 `["dsh","claude","codex","opencode"]` |
| `pools.work.dir 必须是字符串路径` / `pools.general.dirs.<agent> 必须是字符串路径` | 路径字段写成对象/数字/布尔/数组（会被拒，不再强转成怪路径） | 改成字符串路径；门厅可写 `""` 回退默认目录 |
| `timeouts 必须是 JSON 对象`（及 `opencode` / `session` / `queue` / `monitor` / `guard` / `memory`） | 这些配置节写成字符串等非对象类型 | 按示例改回 JSON 对象或删掉该键 |
| `任务项目池的 -Cwd 必须是项目根之下的具体项目文件夹…` | 把项目根本身当项目目录 | 写根下面的具体项目文件夹 |
| `该目录位于 … 门厅目录之内；门厅子目录不能作为 -Cwd` | 把门厅子目录当 cwd | 改用门厅目录本身或任务项目目录 |
| `该目录包含 … 门厅目录…不能作为任务项目池 -Cwd` | 选了包含门厅的祖先目录 | 改选更具体的项目文件夹 |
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