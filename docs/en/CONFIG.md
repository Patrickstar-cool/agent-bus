# Configuration (bus.config.json)

The config file is at **`%USERPROFILE%\.agent-bus\bus.config.json`**, not in the repository.
That way an upgrade (`git pull` + `install.ps1`) never overwrites your settings.

Without this file the engine uses built-in defaults — deleting it does not break the bus; it only falls back to the default directories.

## 1. Full example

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

## 2. Field reference

| Field | Type | Default | Description |
|---|---|---|---|
| `version` | int | `1` | Config format version; only 1 is in use today |
| `agents` | string[] | all three enabled | Identities allowed in `-From` / `-To`; list only what you actually have |
| `pools.work.name` | string | `工作任务` | Name of the shared pool; the first line of the body `【池】<pool name>｜目标目录 <path>` must match it |
| `pools.work.dir` | string | `~\agent-bus\shared` | Directory of the shared pool: use it when several agents work on the same batch of files |
| `pools.general.name` | string | `通用任务` | Pool name for each agent's own work |
| `pools.general.dirs.<agent>` | string | `~\agent-bus\<agent>` | General-pool directory for that agent; `-Cwd` must land here |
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

> **Config preflight (v2.9.0+)**: `agentmsg.ps1 doctor` validates `bus.config.json` under the `config` node — catching invalid JSON, misspelled unknown keys (`unknownKeys`), stringified booleans, conflicting thresholds, missing pool directories, and work/general pool collisions.

> `【池】`, `｜` and `目标目录` in the first line of a body are literal keywords the engine matches — keep them in Chinese. Only the pool name and the path are yours.

## 3. What the two pools are

The bus does not let you throw a task into any directory you like; you have to declare "which pool this work belongs to":

- **Shared pool (work)**: one directory, several agents changing the same batch of files. Suits "Claude writes, Codex reviews".
- **General pool (general)**: one directory per agent, each doing its own work. Suits tasks that do not interfere with each other.

The pool a task lands in is validated by the health check: declaring a general-pool directory under the shared pool's name is rejected outright by `串池拦截`. This is to prevent "finding out halfway through writing that it is not the same file".

## 4. Resolution order

1. Command-line parameters (`-TimeoutMinutes` and others)
2. The `AGENT_BUS_HOME` environment variable (affects only the runtime directory, not the pool config)
3. `bus.config.json`
4. Built-in defaults

## 5. How changes take effect

- **Config changes**: take effect immediately, no restart (the file is re-read on every call).
- **The daemon**: if you change pool directories, it needs no restart; neither does a change to the `agents` list. Only swapping the engine code requires re-running `install.ps1`.

## 6. Common configuration errors

| Error | Cause | Fix |
|---|---|---|
| `配置文件解析失败` | A missing comma or an extra comment in the JSON | Validate it in an editor; JSON does not support comments |
| `未知 Agent 'xxx'` | `agents` holds a value other than dsh/claude/codex | Remove it; v0.1 supports only these three |
| `agents 至少保留一个` | The array is empty | Keep at least one |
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
