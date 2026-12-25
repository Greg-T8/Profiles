# Usage recorder

Records how much of this PC is used through the day, so that hardware needs can be shown with measurements.

## Use

```powershell
sudo pwsh -File .\Invoke-UsageRecorder.ps1 -Register     # create the sign-in task
.\Invoke-UsageRecorder.ps1                               # summary so far
.\Measure-ScreenCapture.ps1                              # time a screenshot of every monitor
.\Invoke-UsageRecorder.ps1 -Report                       # write the HTML report to share
sudo pwsh -File .\Invoke-UsageRecorder.ps1 -Unregister   # stop and remove the task; data stays
```

Task: `\Custom Tasks\Record PC Usage`. Starts 2 minutes after sign-in as the current user, without elevation and without a window. It uses about 0.3% of the processor and 130 MB of memory (measured 2026-12-25).

## What is recorded

- Every minute: average and peak use of the processor, memory, graphics card, graphics memory, and disks, and the resolution and refresh rate of each monitor.
- Every 15 minutes: the same for each program that uses a noticeable amount, by program name.
- Not recorded: window titles, websites, file names, keystrokes, and screen contents. Nothing is sent anywhere.

A minute counts as active when there was keyboard or mouse input in the last `IdleMinutes`. The report uses only active minutes, so watching a long meeting without touching the PC is not counted.

## Report

`-Report` names only the programs listed in `ReportPrograms`; the rest are combined as "Other programs" and listed in the console, never in the report. It leaves out the computer name and user name. It is marked preliminary until `MinimumDays` days are recorded. Read it before sharing it.

The memory suggestion is the level that 5% of active minutes exceed, plus 20% free, rounded up to a common size. Processor and graphics percentages are shares of the current hardware and do not convert to other models.

## Screenshot test

`Measure-ScreenCapture.ps1` works alone, in Windows PowerShell 5.1 or later, without administrator rights. Copy it to another computer, connect the same monitors, and compare. It uses the standard Windows capture method, so Snagit's own times can differ. The images stay in memory and are discarded.

## Settings and records

`UsageRecorder.json`: `IntervalSeconds`, `IdleMinutes`, `MinimumDays`, `ReportPrograms`. Restart the task after changing the first two.

`%LOCALAPPDATA%\_UsageRecorder\`: `minutes-YYYY-MM.csv`, `programs-YYYY-MM.csv`, `screen-capture.csv`, `recorder.log`, and the reports.

## Notes

- `Get-Counter` with wildcards took more than 50 seconds for five readings on this PC, so the script reads whole counter categories directly (about 20 ms each time).
- `Environment.TickCount` did not count time asleep here, but the Windows input time does, so idle time uses `GetTickCount`.

## Tests

`Invoke-Pester .\Invoke-UsageRecorder.Tests.ps1` covers percentiles, memory sizes, averages and peaks, active minutes, program grouping, and monitor text.
