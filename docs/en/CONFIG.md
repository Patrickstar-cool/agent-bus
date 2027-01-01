# Configuration (bus.config.json)

The config file is at **`%USERPROFILE%\.agent-bus\bus.config.json`**, not in the repository.
That way an upgrade (`git pull` + `install.ps1`) never overwrites your settings.

Without this file the engine uses built-in defaults — deleting it does not break the bus; it only falls back to the default directories.

## 1. Full example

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

## 2. Field reference

| Field | Type | Default | Description |
|---|---|---|---|
| `version` | int | `1` | Config format version; only 1 is in use today |
| `agents` | string[] | all four enabled | Identities allowed in `-From` / `-To`: `dsh` / `claude` / `codex` / `opencode`; list only what you actually have. Since v2.10.4 it must be an array of strings (a string/object/number or non-string items are config errors) |
| `pools.work.name` | string | `任务项目` | Name of the task-project pool; the first line of the body `【池】<pool name>｜目标目录 <path>` must match it. When present it must be a non-empty string (`null`/non-string/blank are errors since v2.10.4) |
| `pools.work.roots` | string[] | — (see below) | Preferred: project-root allowlist (one or more, must be a JSON array of strings; objects, numbers, booleans, nested arrays, empty items and an empty array are config errors). A task cwd must be a concrete **child folder** under one of the roots; the root itself, a seat hall, a hall subdirectory, or an ancestor containing a hall is rejected |
| `pools.work.dir` | string | `~\agent-bus\shared` | Legacy single-root compatibility field (treated as one root). If both `roots` and `dir` exist, `roots` wins (when `roots` is valid, `dir` is ignored even if it is an empty string, with a warning); without a valid `roots`, an explicit `dir: ""` is a config error and the value must be a string (object/number/boolean/array are errors since v2.10.4). Since v2.10.3 the loader, validator and hot reload share the same decision logic |
| `pools.general.name` | string | `通用任务` | Name of the per-seat general-task pool; when present it must be a non-empty string (`null`/non-string/blank are errors since v2.10.4) |
| `pools.general.dirs.<agent>` | string | `~\agent-bus\<agent>` | Hall directory for that agent; `-Cwd` must be the hall directory **itself** (exact match; subdirectories are rejected). `<agent>` supports `dsh` / `claude` / `codex` / `opencode`. Since v2.10.4 the value must be a string (object/number/boolean/array are errors); `""` still warns and falls back to the default directory; `dirs: null` is a config error (loader and validator agree) |
| `hubDir` | string/null | `null` | Optional: directory for the human console / archive. If left empty, `doctor` skips the dashboard checks |
| `timeouts.<agent>` | int | dsh 30 / others 90 | Per-round time limit (minutes), 1–240; `-TimeoutMinutes` overrides it temporarily |
| `session.warnTurns` | int | `2` | Number of batches after which a task's session is marked `health=warn` (batch fallback for the 40%–50% handover threshold); minimum 1 |
| `session.autoNewTurns` | int | `2` | After this many consecutive batches in the same task's session, the next dispatch automatically opens a new session and carries the previous reply excerpt; `0` turns auto-switch off (falls back to reminding `-NewSession`) |
| `queue.pauseOnFailure` | bool | `true` | Auto-pause queued same-session follow-ups when a round ends with `error` (must be JSON `true`/`false`, not quoted strings) |
| `queue.pauseOnWriteViolation` | bool | `true` | Auto-pause queued same-session follow-ups when a write-scope / read-only violation occurs |
| `monitor.stallThresholdSeconds` | int | `90` | Silent duration (seconds) before 4-state stall diagnostics activate (minimum `10`) |
| `guard.pingPongWindowMinutes` | int | `5` | Sliding window (minutes) for directional ping-pong circuit breaker (minimum `1`) |
| `guard.pingPongWarnCount` | int | `4` | Messages between the same agent pair under the same `root` within the window before warning |
| `guard.pingPongMaxCount` | int | `6` | Hard-block threshold within the window (`0` disables the breaker) |
| `guard.defaultBaseDriftPolicy` | string | `warn` | Default `-BaseFiles` pre-execution drift policy: `warn` (envelope warning, still runs) or `block` (abort to prevent overwrite) |
| `memory.maxHardBytes` | int | `1024` | UTF-8 byte ceiling for `-MemoryFile` hard-rules sheets (`128..16384`; keeping ≤1024 is recommended) |
| `pricing.<model>` | object | omitted | Optional local pricing table (USD per 1M tokens: `inputPer1M`, `cacheReadPer1M`, `cacheWritePer1M`, `outputPer1M`); computes separate `estimatedCostUsd` without altering native `costUsd` |
| `opencode.model` | string | `opencode-go/deepseek-v4.1-flash` | Model used by the opencode seat (always passed explicitly to `opencode-cli --model`) |
| `opencode.cli` | string | blank = auto-detect | Path to `opencode-cli.exe`; blank auto-detects the desktop install dir / CLI cache / PATH (no warning when blank) |

> **Config preflight (v2.9.0+; extended in v2.10.x)**: `agentmsg.ps1 doctor` validates `bus.config.json` under the `config` node — invalid JSON, misspelled unknown keys (`unknownKeys`), stringified booleans, conflicting thresholds, missing directories, work/general pool collisions, valid `agents` values (four seats, must be an array of strings), `opencode.model/cli`, `pools.work.roots` must be an array of non-empty strings, `pools` / `pools.work` / `pools.general` / `pools.general.dirs` must be JSON objects (type errors are errors), explicit `pools.work.name` / `pools.general.name` must be non-empty strings, without a valid `roots` `pools.work.dir` and `pools.general.dirs.<agent>` must be strings, and `timeouts` / `opencode` / `session` / `queue` / `monitor` / `guard` / `memory` must be JSON objects when present and non-null (v2.10.4). Errors go into `issues` (`ERROR`); typos, missing directories and threshold risks go into `warnings` (at least `WARN`). Since v2.10.3 `Initialize-BusConfig`, daemon hot reload and `Test-BusConfig` share the same decision logic (v2.10.4 completes the remaining type edges).

> `【池】`, `｜` and `目标目录` in the first line of a body are literal keywords the engine matches — keep them in Chinese. Only the pool name and the path are yours.

## 3. What the two pools are

The bus does not let you throw a task into any directory you like; you have to declare "which pool this work belongs to":

- **Task-project pool (work)**: centered on task project folders (v2.10.0+). `pools.work.roots` is one or more project roots; pick a **concrete project folder** under a root as `-Cwd`. Any selected agents can work together in the same project folder. A root itself cannot be used directly, and seat halls, hall subdirectories or ancestors containing a hall cannot impersonate a project directory.
- **General-task pool (general)**: one hall directory per agent for miscellaneous work. `-Cwd` must be the agent's own hall directory **itself** (exact match; hall subdirectories for Claude/Codex/opencode are explicitly rejected rather than telling you to switch pools). For DSH the directory must be a registered workspace (both pools); **DSH exception (since v2.10.3)**: a registered DSH workspace inside a hall subdirectory is accepted by the general pool (`preflight` and `send` agree), while the task-project pool still rejects it.

Mismatches are rejected at dispatch (`串池拦截` / boundary validation). This prevents "finding out halfway through writing that it is not the same file" or a project directory overlapping a general hall.

## 4. Resolution order

1. Command-line parameters (`-TimeoutMinutes` and others)
2. The `AGENT_BUS_HOME` environment variable (affects only the runtime directory, not the pool config)
3. `bus.config.json`
4. Built-in defaults

## 5. How changes take effect

- **Command line**: re-reads config on every call; immediate.
- **Daemon**: since v2.10.1 the daemon watches `bus.config.json` every loop and hot-reloads it (including `agents`, pool names/dirs, and derived `timeouts / session / queue / guard / memory / pricing`). Invalid config logs one line and keeps the previous config (no log spam). Deleting a key falls back to the built-in default.
- **Engine code**: only `.ps1` / `.py` changes need a daemon restart or re-running `install.ps1`.

## 6. Common configuration errors

| Error | Cause | Fix |
|---|---|---|
| `配置文件解析失败` | A missing comma or an extra comment in the JSON | Validate it in an editor; JSON does not support comments |
| `未知 Agent 'xxx'` | `agents` holds a value other than dsh/claude/codex/opencode | Remove it; only these four are supported |
| `agents 至少保留一个` | The array is empty | Keep at least one |
| `pools.work.roots 不能为空数组` | Explicit `"roots": []` | Provide at least one project root (e.g. `["C:\\work"]`) or omit `roots` to use legacy `dir` |
| `pools.work.roots 必须是路径字符串数组` / `第 N 项必须是路径字符串` | `roots` is an object, number, boolean, nested array, or contains non-string/empty items | Use a plain array of strings, e.g. `["C:\\work"]` |
| `pools 必须是 JSON 对象` / `pools.work 必须是 JSON 对象` / `pools.general 必须是 JSON 对象` / `pools.general.dirs 必须是 JSON 对象` | A pool config (or `dirs`) was written as a string, `null` or other non-object | Restore `pools.work` / `pools.general` / `pools.general.dirs` objects as in the example |
| `pools.work.name 必须是非空字符串` / `pools.general.name 必须是非空字符串` | A pool name was explicitly set to `null`, a number or a blank string | Delete the key to use the default name, or write a non-empty string |
| `agents 必须是非空数组` / `agents 必须是字符串数组` / `第 N 项必须是字符串` | `agents` was written as a string (e.g. `"claude"`), an object, a number, or contains non-string items | Use an array of strings such as `["dsh","claude","codex","opencode"]` |
| `pools.work.dir 必须是字符串路径` / `pools.general.dirs.<agent> 必须是字符串路径` | A path field was written as an object/number/boolean/array (rejected instead of coerced to a weird path) | Use a string path; a hall entry may be `""` to fall back to the default directory |
| `timeouts 必须是 JSON 对象` (and `opencode` / `session` / `queue` / `monitor` / `guard` / `memory`) | Those sections were written as strings or other non-objects | Restore JSON objects as in the example, or omit the key |
| `任务项目池的 -Cwd 必须是项目根之下的具体项目文件夹…` | The root itself was used as cwd | Use a concrete folder under the root |
| `该目录位于 … 门厅目录之内；门厅子目录不能作为 -Cwd` | A hall subdirectory was used as cwd | Use the hall directory itself or a task-project folder |
| `该目录包含 … 门厅目录…不能作为任务项目池 -Cwd` | An ancestor directory containing a hall was chosen | Choose a more specific project folder |
| `池名非法 '...'` | The pool name on the body's first line does not match `name` in the config | Make the names the same, or use `-Pool` and let the bus write it |
| `串池拦截：...` | `-Cwd` lands in another pool | Point it at the matching pool directory, or switch `-Pool` |
| Chinese text turns into mojibake | Saved as GBK / ANSI | Save as UTF-8 |

## 7. Multiple environments (optional)

`AGENT_BUS_HOME` points the runtime directory somewhere else, for testing or for running two buses at once:

```powershell
$env:AGENT_BUS_HOME = 'D:\tmp\bus-sandbox'
& "$env:USERPROFILE\.agent-bus\bin\agentmsg.ps1" version
```

Note: the scheduled task and the daemon are unique per machine, so this variable only suits scenarios where you run the command line and do not start the daemon.