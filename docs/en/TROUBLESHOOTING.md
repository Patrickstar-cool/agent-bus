# Troubleshooting Guide (TROUBLESHOOTING)

> Applies to **AGENT-BUS v2.10.4** (Windows 10/11, PowerShell 5.1 or 7). Run the health check first, then look up your symptom in the table.
> This document only covers diagnosis and repair; **do not hand-edit** `queue\`, `state\` or `ledger.jsonl` — that breaks deduplication, sessions and tracing.

## 0. Start with the ten-second three-check

The installer puts the engine in `%USERPROFILE%\.agent-bus\bin`. Open a PowerShell window:

```powershell
$bin = Join-Path $env:USERPROFILE '.agent-bus\bin'
$bus = Join-Path $bin 'agentmsg.ps1'

& $bus version   # 引擎版本；应与 doctor 里的 daemon.version 一致
& $bus status    # 守护心跳、队列深度、最近 5 条
& $bus doctor    # overall / issues / warnings
```

The commands below use only these two variables and never hard-code paths. `agentmsg.ps1` has no subcommand for installing the daemon, so the daemon and autostart rows call `install-daemon.ps1` from the same directory; encoding problems must be fixed by operating on the file bytes directly. The `C:\work\...` in the examples is a placeholder — replace it with your own pool directory (see `bus.config.json`).

## 1. Symptom → likely cause → what to do

| Symptom (what you see) | Likely cause | What to do (commands to copy) |
|---|---|---|
| `"overall": "ERROR"` from `doctor`, with `issues` non-empty | Environment-level fault: the daemon is not running, the heartbeat is unhealthy, the daemon version does not match the engine, the core state JSON is corrupt, autostart at boot is missing, `claude.exe` / `codex.exe` / `opencode-cli.exe` cannot be found, `opencode.cli` points to a missing file, or the Codex runner is unavailable | Read the `issues` one by one with `& $bus doctor` — the Chinese hint is the fix; handle them with the matching rows below, and after fixing compare `& $bus version` with `daemon.version` from `doctor` |
| `"overall": "WARN"` with only `warnings` | Does not block dispatching: `PAUSE` has not been resumed, the DSH desktop app is not running, the old `dsh-dispatch` / `claude-dispatch` skills are still present, a task's session has reached the 40%–50% handover threshold (2 batches in a row), logs exceed 100 MB, or the failure queue has entries (dashboard alerts appear only when `hubDir` is configured) | `& $bus resume` clears PAUSE; `& $bus sessions` shows batch counts (once at the threshold, the next dispatch automatically opens a new session and carries the previous reply excerpt — nothing to do manually; an executor can also write `handoff: due` at the end of its reply to trigger it early); delete `dsh-dispatch` and `claude-dispatch` under `%USERPROFILE%\.claude\skills\`; clear the rest one by one following the Chinese hints in `warnings` |
| `daemon.alive=false`, with `daemon.healthReason` set to `守护进程不存在` (the daemon process does not exist) | The daemon is not running, was killed, or the scheduled task did not run; or the machine has not been logged into since installation | `& "$bin\install-daemon.ps1"` (idempotent: registers autostart and the watchdog and brings the daemon up) → `& $bus doctor` to confirm `alive=true` and a single-digit `beatAgeSeconds` (when the installer exits with a non-zero code it prints `healthReason`) |
| `daemon.alive=true` but `healthy=false`; `healthReason` is `daemon.json 缺失` (daemon.json missing), `daemon.json 损坏或无法解析` (daemon.json corrupt or unparsable) or `心跳已停滞 N 秒` (heartbeat stalled for N seconds) | `state\daemon.json` was not written successfully, the process was killed mid-write, or it hung past the 30-second health line / 90-second watchdog line | `& $bus status` to inspect the `daemon` section; check the tail of `%USERPROFILE%\.agent-bus\logs\daemon-YYYYMMDD.log`; wait one watchdog cycle (≤5 minutes) and run `& $bus doctor` again — a missing, stalled or out-of-date heartbeat triggers a controlled restart; if that still fails, reinstall following the "daemon offline" row; **do not hand-edit or delete `daemon.json`** |
| `autostart.scheduledTask=false` (or `startupVbs=false`) | The scheduled task was deleted or removed by security software; the installation directory changed; at registration time there was no permission to create the logon trigger, so only the 5-minute trigger remains | `& "$bin\install-daemon.ps1"` → `& $bus doctor` to confirm both are `true` and `taskState` is `Ready` or `Running` |
| An order sent to DSH fails with `failedPhase=dsh_no_pickup`, and `error` says there was no pickup record within 150 seconds | The DSH desktop app is not running, or the `dsh-external-dispatch` plugin is not loaded; the unclaimed delivery has been withdrawn to `%USERPROFILE%\.dsh\dispatch\cancelled\` | Confirm with `& $bus result -Id <msgId>`; check `endpoints.dshRunning` with `& $bus doctor`; once DSH is running, `& $bus send -From claude -To dsh -Action followup -Parent <msgId> -Cwd C:\work\dsh -Pool 通用任务 -BodyFile .\v2.md -NoWait` |
| An order sent to Claude fails with `failedPhase=no_pickup`, and `error` says the executor did not write back a pickup status within 180 seconds | `claude.exe` was not found (`endpoints.claudeExe` in `doctor` is empty), Claude Code is not logged in or the CLI is damaged, `%USERPROFILE%\.claude\dispatch` is not writable, or another order is already running in the same session | Check `claudeExe` with `& $bus doctor`; get `nativeLogPath` with `& $bus trace -Id <msgId>`; then look at `%USERPROFILE%\.claude\dispatch\logs\<msgId>.log`; once the CLI is fixed, dispatch again directly (startup-failure cases release the deduplication lock; add `-NewSession` to switch sessions; if `claude` runs in a terminal but `doctor` still reports red, it is because the health check only looks at the VS Code extension directory — go by `failedPhase` and the logs) |
| An order sent to opencode fails (`failedPhase=no_pickup` / `launcher_missing` / `parse`) | `endpoints.opencodeCli` is empty or missing, opencode is not logged in / errored, or another order is already running in the same session | Check `endpoints.opencodeCli` with `& $bus doctor`; get `nativeLogPath` with `& $bus trace -Id <msgId>` and inspect `%USERPROFILE%\.agent-bus\opencode\logs\<msgId>.log` / `.stdout.log`; fix the CLI or login and dispatch again (startup failures release the dedup lock) | None of `python.exe` / `python` / `py.exe` is on PATH; only the Microsoft Store placeholder is installed; Python 3 is not installed | Check `endpoints.codexRunner.python` / `launcher` / `error` with `& $bus doctor`; install Python 3 (tick Add to PATH) and reboot once so the daemon picks up the new PATH, then `& $bus doctor` until `ok=true`, and dispatch again unchanged (the failed order has already released the deduplication lock) |
| `result -Id <msgId>` shows `status=queued` for a long time | Earlier orders are ahead in the same session; the session queue was auto-paused after a previous error or write violation (v2.8.0); the daemon is down; or `PAUSE` is active | Run `& $bus status -Brief` and `& $bus queue list -Brief` to check for a paused session queue; after inspecting, unblock with `& $bus queue resume -Id <msgId>` (or add `-Discard` to recall queued items); clear global PAUSE with `& $bus resume`; **do not hand-delete `queue\inbox`** |
| `status=running` for a long time with no receipt | A long task (normal); a tool or model stall; or the per-round time limit has not been reached (DSH 30 minutes; Claude / Codex / opencode 90 minutes; override with `-TimeoutMinutes`) | Run `& $bus watch -Id <msgId> -Brief` or `& $bus result -Id <msgId> -Brief` to inspect 4-state stall diagnostics (`tool_running` / `awaiting_model` / `silent_alive`); only Codex supports live `& $bus steer -Id <msgId> -From <agent> -Body "..."` (Claude / DSH / opencode honestly decline unless `-FallbackAmend` queues a patch); stage hand-in is a mid-run reminder only for Codex, while Claude / DSH / opencode rely on the envelope convention plus automatic write-scope scanning; check `nativeLogPath` via `trace -Id`; do not kill and resend unchanged |
| `status=error` with `failedPhase=base_drift` | `-BaseFiles` with `-OnBaseDrift block` detected that a shared file changed or disappeared while queued | Inspect the latest file on disk and re-dispatch once confirmed (the dedup lock is cleared automatically on `base_drift`); if later items were queued on the same session, check `& $bus queue list -Brief` and resume or recall them |
| `doctor` reports `config.valid=false`, `config.unknownKeys`, or config `warnings` | `bus.config.json` has a typoed key, a quoted boolean like `"false"`, conflicting thresholds, a missing directory, a work/general pool collision, an empty `pools.work.roots` array or non-string items (objects/numbers/nested arrays), a `null` or non-object `pools` / `pools.work` / `pools.general` / `pools.general.dirs`, a non-array `agents` or non-string items, an explicit pool name that is `null`/non-string/blank, non-string path fields, a non-object `timeouts`/`opencode`/`session`/`queue`/`monitor`/`guard`/`memory`, or a missing `opencode.cli` path | Read `config.errors` / `config.warnings` / `config.unknownKeys` from `& $bus doctor` and fix `%USERPROFILE%\.agent-bus\bus.config.json` (changes take effect immediately without restarting the daemon; since v2.10.3 loader, validator and hot reload share the same rules, and v2.10.4 closes the remaining explicit `null` / non-string / non-object edges) |
| Refused with ping-pong circuit breaker error | The same agent pair under the same `root` reached 6 messages within 5 minutes | Consolidate follow-up changes into a single `amend` or escalate to the human owner; tune `guard.pingPong*` in `bus.config.json` if needed |
| `status=partial` after a timeout | It was asked to hand in when the limit was reached, so this is not a failure; `reply` and `audit.touchedFiles` hold the half-finished work; the deduplication lock is still held | Read `reply` / `touchedFiles` with `& $bus result -Id <msgId>`; send only what is missing: `& $bus send -From claude -To codex -Action amend -Parent <msgId> -TaskTag <original task tag> -Cwd C:\work\codex -Pool 通用任务 -BodyFile .\patch.md -NoWait` (drop `-TaskTag` if the original order did not set it) |
| `status=error` with `failedPhase=timeout` after a timeout | The deadline was reached with nothing handed in and an empty body (cut off halfway); the session has been recorded in the ledger and can be resumed | `& $bus result -Id <msgId>`; `& $bus sessions -For codex` to confirm the session is in the ledger; resume with: `& $bus send -From claude -To codex -Action followup -Parent <msgId> -TaskTag <original task tag> -Cwd C:\work\codex -Pool 通用任务 -BodyFile .\next.md -NoWait`; if the task is too big, split it into rounds or raise `-TimeoutMinutes` |
| An unchanged resend is refused: `重复投递拦截：5 分钟内已发过完全相同的内容…` (duplicate delivery blocked: identical content already sent within 5 minutes…) | The 5-minute deduplication lock: same sender, same recipient, same directory, same action, same body; `done` / `partial` / `error+timeout` do not unlock it (to prevent a double run corrupting files) | Wait 5 minutes; or change the body and send again; or use `& $bus send -From claude -To codex -Action followup -Parent <msgId> -Cwd C:\work\codex -Pool 通用任务 -BodyFile .\v2.md -NoWait`; **do not delete `state\seen.json`** |
| Mojibake, or the script fails as soon as it runs with a syntax error such as `Unexpected token` or `缺少 }` (missing `}`) | The `.ps1` was saved as UTF-8 **without BOM**; PowerShell 5.1 parses Chinese as GBK, so the bytes shift and quotes and brackets no longer match | Check and restore the BOM as described in §2; every `.ps1` must be UTF-8 with BOM |
| Only the message body is mojibake; the recipient sees question marks or odd characters | `-BodyFile` was saved as GBK / ANSI (the bus always reads UTF-8), or the encoding was changed while copying | First preview the body with `& $bus send -From claude -To codex -Cwd C:\work\codex -Pool 通用任务 -BodyFile .\task.md -DryRun`; save it as UTF-8 with your editor (BOM optional) and send again |

## 2. How to restore a `.ps1` that lost its BOM

PowerShell 5.1 does not treat a file without a BOM as UTF-8: it decodes it using the system code page (GBK on Simplified Chinese systems), so Chinese comments and strings break into stray bytes — the usual symptoms are syntax errors or garbled output. Check and repair:

```powershell
# 1) 看前三字节：正常是 EF-BB-BF
[BitConverter]::ToString([IO.File]::ReadAllBytes((Join-Path $bin 'lib.ps1'))[0..2])

# 2) 确认文件本身是 UTF-8（只是缺 BOM）后，原地补回；可对整个 bin 跑
Get-ChildItem $bin -Filter *.ps1 | ForEach-Object {
  $u8 = [Text.UTF8Encoding]::new($false)
  [IO.File]::WriteAllText($_.FullName, [IO.File]::ReadAllText($_.FullName, $u8), [Text.UTF8Encoding]::new($true))
}
```

- Step 2 only applies to files that **really are UTF-8**; if a file was ever saved as GBK, convert the Chinese back to UTF-8 first, otherwise you will freeze the mojibake in place.
- In your editor choose "UTF-8 with BOM" (VS Code: encoding in the bottom right → Save with Encoding → UTF-8 with BOM), not "UTF-8".
- After fixing, `& $bus version` should display Chinese correctly; then run `& $bus doctor` once more.
- If a `.ps1` turns out to have lost its BOM after a `git pull`, it was most likely re-saved by an editor or a merge tool; just restore it as described above.

## 3. What to provide if it still does not work

Start by running `& $bus doctor -Bundle` to export a **secret-redacted, body-free** diagnostic archive (`doctor-bundle-*.zip`), then attach any additional items below before opening an issue (strip any real directory paths, task content or tokens from manually copied logs):

1. The full JSON output of `& $bus doctor`, plus the output of `& $bus version`;
2. The log matching your symptom: for the daemon and dispatching, `%USERPROFILE%\.agent-bus\logs\daemon-YYYYMMDD.log`; for a single delivery, `%USERPROFILE%\.agent-bus\logs\msg-<msgId>.log`; for Claude, `%USERPROFILE%\.claude\dispatch\logs\<msgId>.log`; for Codex, `%USERPROFILE%\.agent-bus\codex\logs\<msgId>.log`; for DSH, `%USERPROFILE%\.dsh\dispatch\` (`cancelled\` holds withdrawn deliveries);
3. The output of `& $bus trace -Id <msgId>` (or a rootId);
4. Environment and reproduction: Windows version, PowerShell version, which agents are installed, the send command and the first line of the body, and whether `bus.config.json` has been modified.

> A bare "it errored" usually cannot be located; with `doctor` + `version` + the matching log all three in hand, the vast majority of problems can be resolved in one pass.
