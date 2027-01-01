# Quickstart (5 minutes)

> This document assumes you already use at least one of Claude Code, Codex, DSH or opencode, and that it works properly.
> You can install the bus without any agent installed; there will be nothing to dispatch yet.

## 1. What you need

| Item | Requirement |
|---|---|
| System | Windows 10 / 11 |
| PowerShell | 5.1 (shipped with Windows) or 7.x |
| Agent | Claude Code CLI / Codex CLI (+ Python 3) / DSH desktop / opencode (desktop app with `opencode-cli`, or a CLI on PATH), at least one |
| Network | Not needed to install; needed when the agent calls the model itself |

## 2. Install

```powershell
git clone https://github.com/Patrickstar-cool/agent-bus.git
cd agent-bus
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

Without git, click **Code → Download ZIP** on the GitHub page, unzip it, enter the directory, and run the same command.

The installer asks two questions (press Enter to take the defaults):

1. **Which agents to enable** — it has already probed for them; press Enter;
2. **Project root directory** — defaults to `%USERPROFILE%\agent-bus\projects`. Create concrete project folders under it and use those as `-Cwd` (the root itself cannot be used directly).

What it does: write the config → copy the engine to `%USERPROFILE%\.agent-bus\bin` → create the project root and per-seat general-task halls → register the scheduled task `AGENT-BUS-Daemon` (autostart on logon + watchdog every 5 minutes) → run `doctor`.

Non-interactive: `.\install.ps1 -Yes`; to see what it would do: `.\install.ps1 -DryRun`.

## 3. Confirm it is healthy

```powershell
& "$env:USERPROFILE\.agent-bus\bin\agentmsg.ps1" doctor
```

Seeing `"overall": "OK"` means you are done. If it is `WARN`, read the Chinese messages under `warnings`; for troubleshooting see [TROUBLESHOOTING.md](TROUBLESHOOTING.md).

## 4. Send your first task

First write the body (a UTF-8 file; without a BOM is fine):

```markdown
Rewrite the "Install" section of README into three subsections, and add an uninstall note at the end.

Deliverable: README.md
Acceptance: each of the three subsections reads on its own; the uninstall command can be copied and run directly.
```

The first line of the body should declare the pool; with the `-Pool` parameter the bus fills it in for you, so you do not write it by hand:

```powershell
$bus = "$env:USERPROFILE\.agent-bus\bin\agentmsg.ps1"

# dry run: who it goes to, how big it is, which session it reuses, what the brief is missing
& $bus send -From claude -To codex -Cwd "$env:USERPROFILE\agent-bus\codex" `
      -Pool 通用任务 -BodyFile .\task.md -DryRun

# dispatch for real (-NoWait = return as soon as it is queued)
& $bus send -From claude -To codex -Cwd "$env:USERPROFILE\agent-bus\codex" `
      -Pool 通用任务 -BodyFile .\task.md -NoWait
```

The valid values for `-From` / `-To` come from `agents` in `bus.config.json` (`dsh` / `claude` / `codex` / `opencode`). The example above uses the **general-task pool** (per-seat halls); for real projects create a folder under the project root and pass `-Pool 任务项目`.

## 5. Collect the result

```powershell
& $bus status                     # queue depth and recent messages
& $bus result -Id <msgId>         # receipt + artifacts
& $bus trace  -Id <msgId>         # the whole call tree + native log paths
```

Terminal states:

| status | Meaning | What you do |
|---|---|---|
| `done` | Finished | Read `reply` and `touchedFiles` |
| `partial` | Hit the time limit and was asked to hand in; the partial result has come back | Patch only the missing part with `-Action amend` |
| `error` | Failed | Read `error` and `failedPhase` and decide whether to resend or fix the environment |

## 6. Upgrade and uninstall

```powershell
# upgrade: pull, then re-run the installer; config and history are left alone
git pull
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Upgrade

# uninstall: removes the scheduled task and autostart; queue, ledger and config are kept
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -Uninstall
```

## 7. Next steps

- Want the agent to dispatch work on its own → put [skills/agent-bus/SKILL.md](../../skills/agent-bus/SKILL.md) into the agent's skills directory;
- Want to change directories or add an agent → [CONFIG.md](CONFIG.md);
- Want the protocol details (rework, objection, merging, timeouts) → [PROTOCOL.md](PROTOCOL.md).
