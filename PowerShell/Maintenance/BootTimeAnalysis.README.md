# Boot time analysis

Measures how long each boot takes, from kernel start until the desktop has settled, and records which processes ran along the way. The goal is to show *which part* of startup is slow so you can decide what to optimize.

## Use

```powershell
sudo pwsh -File .\Invoke-BootTimeAnalysis.ps1 -Register   # once: register the logon task (needs an elevated shell)
.\Invoke-BootTimeAnalysis.ps1                              # show the latest boot report and a trend of recent boots
.\Invoke-BootTimeAnalysis.ps1 -Last 20                     # longer trend
.\Invoke-BootTimeAnalysis.ps1 -Collect -NoWait             # one immediate snapshot of the current boot (no waiting)
.\Invoke-BootTimeAnalysis.ps1 -Unregister                  # remove the task; saved records stay
```

Task: `\Custom Tasks\Analyze Boot Time`. Runs `-Collect` at logon with **highest privileges** (no UAC prompt at logon) through `conhost --headless` (no window). It is elevated because Windows' own boot analysis (Diagnostics-Performance events) can only be read by an administrator. Registering it needs one elevated shell; that single prompt is expected.

## What a boot record holds

One record per boot in `%LOCALAPPDATA%\_BootTimeAnalysis\boots\` (`boot-<start>.json` and a readable `.txt`), plus `history.csv` for the trend. The newest 60 records are kept.

**Watching a run.** The record is written only after the desktop settles, which can take several minutes. As soon as the task starts it creates `%LOCALAPPDATA%\_BootTimeAnalysis\status.json`, updated every sample with the state (`Starting`, `Sampling`, `WaitingForWindows`, `Complete`, or `Failed` with the error) and the latest CPU and disk numbers. Running `.\Invoke-BootTimeAnalysis.ps1` shows an unfinished or failed run above the last report, and warns if the status has not updated for 5 minutes (the task may have stopped).

| Section | Source | Needs elevation |
|---|---|---|
| **Timeline**: kernel start, Session Manager (`smss`), `wininit`, sign-in, user profile loaded, shell logon tasks, Explorer, Startup Orchestrator, maintenance controller, first interactive PowerShell (this is where the profile runs), desktop settled | System, User Profile Service, and Shell-Core logs plus process start times | No |
| **Windows boot analysis**: total boot, main path, post boot, kernel, drivers, devices, session manager, critical services, user and machine profile processing, Explorer, startup app count, and the apps, drivers, and services Windows flagged as slow | `Microsoft-Windows-Diagnostics-Performance/Operational`, events 100-110 | **Yes** |
| **Processes**: top 20 by CPU time, top 10 by I/O, and everything launched after sign-in that did real work, in launch order. Shared `svchost.exe` hosts are labeled with the services they run | One CIM snapshot of every process each 5 seconds | No |
| **Samples**: CPU and disk activity per 5-second interval | Process times, physical disk counters | No |

Every timeline row shows seconds from kernel start (`At`) and the gap since the previous milestone (`Step`). A large `Step` is where the time went.

## How "settled" is decided

The collector samples every 5 seconds from logon. The desktop has **settled** when CPU is at or below `-StableCpuPercent` (default 10%) **and** the physical disk is at or below `-StableDiskPercent` busy (default 10%) for `-StableSeconds` (default 30). The reported moment is the *start* of that quiet stretch. If that never happens within `-MaxWaitSeconds` (default 15 minutes), the report says so instead of guessing.

- **Maintenance and this script are excluded from CPU.** Anything started by `Invoke-MaintenanceController.ps1` (WinGet, module and npm updates, which begin two minutes after logon) or by this script is left out, so updates do not hide the moment the desktop became usable.
- **Disk is not judged while maintenance runs.** Disk busy is system-wide and cannot be split by process, so any interval in which the maintenance controller exists is judged on CPU alone (each sample records `MaintenanceRunning`). If maintenance does heavy disk work while boot work is also running, that boot's settle time can come out early; the CPU list still names what ran.
- CPU is the share of *all* logical cores, so 10% on a 24-core PC is about 2.4 cores.
- The per-sample numbers are stored in the record, so you can judge different thresholds later without a new boot.
- A collector that starts more than `-LateStartSeconds` (default 15 minutes) after boot cannot see the startup. It takes one snapshot and the report says "not measured".

After the desktop settles, an elevated collector keeps polling (up to `-MaxWaitSeconds` from its start) for Windows' own analysis, which Windows writes a few minutes after boot, then rewrites the record with it. If Windows has not logged an event 100 in the last 30 days, the collector says so in the record and stops waiting instead of polling for nothing.

**On this PC (Windows 11 build 26300) Windows last logged an event 100 on 2025-08-27**, so the "Windows boot analysis" section is empty and the report names that date. The August 2025 events remain readable in Event Viewer (`Microsoft-Windows-Diagnostics-Performance/Operational`) as a baseline: the Session Manager phase (`BootSmssInitTime`) was 13.8-15.3 s on every recorded boot, which matches the gap the timeline shows between `smss.exe` and `wininit`.

## Reading the result

- **Big step before `wininit` or sign-in**: kernel, drivers, and the Session Manager. Check the Windows boot analysis for kernel, driver, and device init, and for flagged drivers.
- **Big step between sign-in and Explorer**: user profile load, Group Policy, shell logon tasks.
- **Big step between Explorer and settled**: startup apps and services. The "launched after sign-in" and CPU lists name them; compare with the tiers in `StartupOrchestrator.json`.
- **Windows security tools** (Defender and its sensors), the search indexer, and cloud sync clients are common sources of long post-boot CPU. They show up by name in the CPU list.

## Limits

- Processes that start and exit between two samples are not captured. For a complete trace, record a Windows Performance Recorder boot trace; this script is the always-on, low-effort view.
- The per-process "I/O" figure counts every read and write a process makes, including cached, pipe, and network I/O. Use it to compare processes, not as disk load. The settle test uses the physical disk counters instead.
- Time before the kernel starts (firmware and boot loader) is not measured.
- With Fast Startup on, shutting down and powering on is a hybrid boot, so kernel phases are shorter than after a restart. The record states the boot type.
- The Windows boot analysis fields are read by name from the event, and the raw fields are not discarded when a name is missing, so a different Windows build shows blanks rather than failing.

## Tests

`Invoke-Pester .\Invoke-BootTimeAnalysis.Tests.ps1` covers event parsing, the settle rule, CPU and disk activity math, exclusion of the maintenance tree, milestone ordering, service labels, the process report, and saving a record with its history row.
