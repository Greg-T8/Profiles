# Startup monitor

Tracks what starts by itself on this PC and how much memory and processor time it uses. Autoruns says what starts; this script adds the comparison between scans and the measurements.

## Use

```powershell
.\Invoke-StartupMonitor.ps1                               # show the impact now and the latest changes; saves nothing
sudo pwsh -File .\Invoke-StartupMonitor.ps1               # the same, with services credited correctly
sudo pwsh -File .\Invoke-StartupMonitor.ps1 -Register     # create the scheduled task
sudo pwsh -File .\Invoke-StartupMonitor.ps1 -Collect      # scan, compare, save, and notify now
sudo pwsh -File .\Invoke-StartupMonitor.ps1 -Unregister   # remove the task; records stay
```

Task: `\Custom Tasks\Monitor Startup Items`. Runs `DelayMinutes` after sign-in as the current user with highest privileges, through `conhost --headless` (no window). A run takes about 20 seconds.

## What shows a toast

- An item that runs by itself (sign-in app, service, driver, scheduled task, or Store app startup task) is new, re-enabled, or points to a different program.
- A startup program uses at least `MemoryRiseMB` and `MemoryRisePercent` more than its median over the last 10 collections. This needs `MinimumSamples` earlier collections.
- The first run, once, and any failed run.

Everything else is only logged: items signed as part of Windows, other Autoruns categories such as File Explorer add-ons and codecs, and items that were removed or turned off. Version numbers, task identifiers, driver folders, and per-user service suffixes are ignored in the comparison, so ordinary updates are not reported.

## Settings

`StartupMonitor.json`: `DelayMinutes` (run `-Register` again after changing it), `MinimumSamples`, `MemoryRiseMB`, `MemoryRisePercent`, and `MemoryAlertExclude` (programs whose memory depends on use, such as browsers).

## Records

`%LOCALAPPDATA%\_StartupMonitor\`: `snapshot.json` (last scan), `changes.csv` (every difference), `impact.csv` (measurements from each collection), `monitor.log` (a summary of each collection, then a line for each change and memory alert; the ones that caused a toast are warnings). The RAM figure in the summary is the whole PC's physical memory in use at that moment, not only that of startup programs.

## Limits

- Memory is each program's private memory. Shared memory, drivers, and Windows itself are not credited to any item, so the totals are lower than the amount in use.
- A program is credited to a startup item when it runs that item's program or was started by it. Programs opened by hand count too if they are the same program, such as a browser.
- Autoruns does not read the switches in Settings > Apps > Startup, so entries that Startup Orchestrator turned off still show as enabled.
- `-m` must not be added to the Autoruns command: together with `-s` it hides every signed program, not only Microsoft's (checked with version 14.31 on 2026-12-25).

## Tests

`Invoke-Pester .\Invoke-StartupMonitor.Tests.ps1` covers name matching, which items are watched, the comparison, the incomplete-scan guard, crediting programs to startup items, and the memory alert.
