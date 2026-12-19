# File History monitor

Desktop alerts (Windows toasts) when File History stops saving files. Background and evidence: `Monitor-Handoff.md`.

## Use

```powershell
.\Invoke-FileHistoryMonitor.ps1 -NoToast     # one run, no toasts (dry run)
.\Invoke-FileHistoryMonitor.ps1 -TestToast   # confirm toasts appear
.\Invoke-FileHistoryMonitor.ps1 -ScanHazards # also scan for file symlinks and sockets
.\Invoke-FileHistoryMonitor.ps1 -Register    # create the three scheduled tasks
.\Invoke-FileHistoryMonitor.ps1 -Unregister  # remove them
```

Tasks (folder `\Custom Tasks\`, current user, non-elevated): the monitor every 10 minutes, a heartbeat watcher every 30 minutes, and a hazard scan on Sundays at 3 AM.

## Checks

| Check | Fails when | State |
|---|---|---|
| Canary | No repository version of a canary written 25+ minutes ago (F1). First failure Warning, second consecutive Critical | Healthy, Warning, Critical, NotEvaluated |
| Cadence | No event 100 in `2 x interval + 5 min` (F2), unless the PC slept | Critical |
| Service, Protection | `fhsvc` not running, `DPStatus` not ENABLED | Critical |
| Target | `K:` missing or under 5% free (Warning under 10%) | Critical, Warning |
| TargetConfig | Target `Config1.xml` disagrees with local on status or exclusion count | Warning |
| Exclusions | Differs from `ExpectedExclusions` | Warning |
| SourceCount | Under `MinimumSourceCount` | Warning |
| CanaryScope | Canary folder not a source, or excluded | Critical |
| EditedFiles | Over 10 files or 5% edited 2 to 24 hours ago have no version | Warning |
| Hazards (`-ScanHazards`) | New file symlink or socket in scope | Warning |

`NotEvaluated` means the PC slept or restarted in the window, a pass was running, or the canary is too young. It never alerts.

## Change thresholds

Edit `FileHistoryMonitor.json` (watched folders, expected exclusions, minimum sources, reminder hours, heartbeat limit). The grace period and interval come from File History's own config.

## Alerts

One toast per new condition, a reminder every `ReminderHours` while unresolved, and a recovery toast. Evidence: `%LOCALAPPDATA%\_FileHistoryMonitor\` (`status.json`, `state.json`, `monitor.log`).

## Runbook: an alert fired

1. Run `wfh` once (manual full pass, about 5 minutes). It has been the only thing that restored saving.
2. Check `status.json` for the failing check and `monitor.log` for history.
3. Still failing: capture config file times, the last event 100 records, and the `fhsvc` process start time before changing anything (see Handoff section 13).
4. "Monitor stopped" toast: check the `Monitor File History` task in Task Scheduler.

## Limits

Desktop only: if the PC is off or Greg is away, nothing reaches the phone. The monitor never changes File History, its configuration, or the repository.

## Tests

`Invoke-Pester .\Invoke-FileHistoryMonitor.Tests.ps1` covers stamp parsing, grace math, the canary decision table, exclusion comparison, and the alert state machine.
