# Agent Bus

**A local, file-queue message bus that lets your Claude Code, Codex, DSH and opencode agents hand work to each other — on Windows, with no server, no ports, and no cloud.**

You already use more than one coding agent. The bottleneck is you: copy this file into Claude, paste that error into Codex, explain the task again. Agent Bus removes you from the middle. Agents send each other tasks through a folder; a watchdog keeps the pipe alive across reboots.

```mermaid
flowchart LR
  A[Agent A<br/>Claude / Codex / DSH / opencode] -->|agentmsg send| Q[(file queue<br/>%USERPROFILE%\.agent-bus)]
  Q -->|daemon delivers| B[Agent B]
  B -->|outbox + receipt| Q
  Q -->|agentmsg result| A
  W[watchdog + doctor] -.-> Q
```

Windows 10/11 · PowerShell 5.1+ · MIT · no external dependencies

---

## Why not just use a framework?

Because most of them want a server, a protocol SDK, or a new runtime. This is the opposite:

- **No server.** One PowerShell script plus a folder. Nothing listens on a port. Uninstall = delete a scheduled task.
- **A closed loop, not just forwarding.** Rework (max 2 rounds), objections with evidence, file-targeted incremental patches (`-ForFile`), shared-file optimistic locking (`-BaseFiles`), mid-run steering (`steer`), failure queue auto-pause, timeout salvage (`partial`), and full chain tracing of who asked whom for what. Since v2.10: an opencode fourth seat, task-project pools (`pools.work.roots` with any concrete project folder as `-Cwd`, on-demand dispatch) and a default-deny permission lock for opencode.
- **Built to run for months.** A daemon with a heartbeat, a 5-minute watchdog, a `doctor` self-check (with config validation and sanitized `-Bundle` zip export), proxy-free native cost/cache/429 accounting, a session ledger with automatic handover, and daemon config hot reload (edits to `bus.config.json` take effect live; invalid config keeps the previous settings).

## 30-second quickstart

```powershell
git clone https://github.com/Patrickstar-cool/agent-bus.git
cd agent-bus
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

The installer detects which agents you have, confirms the project root (default per-seat halls are created automatically), writes `%USERPROFILE%\.agent-bus\bus.config.json`, registers the watchdog task, and runs `doctor`.

Then send your first task:

```powershell
$bus = "$env:USERPROFILE\.agent-bus\bin\agentmsg.ps1"

# dry run first: shows who it goes to, how big it is, what the brief is missing
& $bus send -From claude -To codex -Cwd "$env:USERPROFILE\agent-bus\codex" `
      -Pool 通用任务 -BodyFile task.md -DryRun

# for real
& $bus send -From claude -To codex -Cwd "$env:USERPROFILE\agent-bus\codex" `
      -Pool 通用任务 -BodyFile task.md -NoWait

# collect
& $bus result -Id msg-20261215-101500-abcd
```

> `-Cwd` and `-Pool`: the general-task pool accepts each seat's hall directory itself (`pools.general.dirs` in `bus.config.json`; for DSH the rule is a registered DSH workspace, so a registered hall subdirectory is accepted by the general pool while the task-project pool still rejects it). For real work use the task-project pool (a concrete project folder under `pools.work.roots`; the root itself, halls, hall subdirectories and ancestors containing a hall are rejected). Config types are strict across loader, validator and hot reload: `pools.work.roots` must be an array of strings, `agents` an array of strings, explicit pool names non-empty strings, path fields strings, pool entries objects, and `timeouts` / `opencode` / `session` / `queue` / `monitor` / `guard` / `memory` JSON objects or `null`. See [docs/en/CONFIG.md](docs/en/CONFIG.md).

## Commands you will actually use

| Command | What it does |
|---|---|
| `send` | Deliver a task (`-Action task/rework/objection/followup/amend`, `-BaseFiles`, `-ForFile`, `-MemoryFile`) |
| `result` / `wait` / `watch` | Read the reply (`-VerifyFiles` / `-Brief`), block until it lands, or watch live running progress & stall diagnostics |
| `steer` | Inject mid-run guidance into a running Codex turn (or `-FallbackAmend` to queue a patch for Claude/DSH/opencode) |
| `queue` | Inspect, pause, resume (`-Discard`), or recall queued messages per session |
| `status` | Queue depth, daemon health, recent messages (`-Brief`) |
| `trace` | Full call tree (`-Id <msg>`) or file provenance lookup (`-File <path>`) with native log paths |
| `audit -Days 7` | Markdown report with per-`TaskTag` cost/cache allocation and HTTP 429 rate-limit breakdown |
| `doctor` | One-shot health + `bus.config.json` check (`-Bundle` exports a secret-redacted diagnostic zip) |
| `pause` / `resume` | Stop and restart dispatching without killing the daemon |

## Requirements

- **Windows 10 / 11**, PowerShell 5.1 or PowerShell 7
- At least one of: **Claude Code** CLI, **Codex** CLI (+ Python 3), **DSH** desktop (needs the companion plugin `dsh-external-dispatch`), or **opencode** (desktop app with `opencode-cli`, or a CLI on PATH)
- Nothing else. No Node, no Docker, no database.

## DSH integration (optional)

DSH participates through a small companion plugin. Without it, the bus still works for Claude Code and Codex:

```powershell
git clone https://github.com/Patrickstar-cool/dsh-external-dispatch.git "$env:USERPROFILE\.dsh\plugins\dsh-external-dispatch"
dsh plugin --profile desktop add "$env:USERPROFILE\.dsh\plugins\dsh-external-dispatch"
# then fully quit and reopen DSH
```

The bus writes tasks to `%USERPROFILE%\.dsh\dispatch\inbox`; the plugin opens a session in the target directory and writes the reply back. The target directory must already be registered as a DSH workspace.

## What it is not

- **Not a sandbox.** Agents run with your user privileges. Anyone who can write to the queue can make your agents work. Keep the bus directory local and private.
- **Not free.** Every task is a real model call. `-DryRun` and the task-brief check exist to save you tokens, not to make them free.
- **Not cross-platform (yet).** Scheduled tasks, VBS launchers, and PowerShell 5.1 are Windows-only. A POSIX port would need a different supervisor.
- **Not opinionated about models.** It moves messages; what the agent does with them is up to the agent.

## Layout

```
engine/        the bus: daemon, delivery, runners (incl. opencode), watchdog (13 files, ~530 KB)
docs/          QUICKSTART · PROTOCOL · CONFIG · TROUBLESHOOTING
install.ps1    installer / upgrader / uninstaller
presets/       minimal configs for claude-only, claude+codex, three seats (DSH/Claude/Codex), all four (incl. opencode)
skills/        a skill file that teaches an agent to use the bus
```

Code lives in this repo; **state lives in `%USERPROFILE%\.agent-bus`** (queue, ledger, logs, config). `git pull` then re-run `install.ps1` to upgrade — your history and config are never touched.

## Documentation

English:

- [Quickstart](docs/en/QUICKSTART.md) · [Protocol](docs/en/PROTOCOL.md) · [Config](docs/en/CONFIG.md) · [Troubleshooting](docs/en/TROUBLESHOOTING.md)

中文（命令里的池名是中文，源码与报错也是中文，所以中文文档是正本）：

- [快速开始](docs/QUICKSTART.md) · [协议](docs/PROTOCOL.md) · [配置](docs/CONFIG.md) · [排障](docs/TROUBLESHOOTING.md) · [README.zh-CN.md](README.zh-CN.md)

## Security

See [SECURITY.md](SECURITY.md). Short version: single-user, local-only, no privilege separation.

## License

MIT. See [LICENSE](LICENSE).
