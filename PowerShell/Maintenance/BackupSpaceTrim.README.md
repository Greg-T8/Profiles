# Backup space trim

Automates **Backup and Restore (Windows 7) > Manage space > View backups > Delete**. Each run deletes the oldest backup sets on the backup drive until it is at least `MinimumFreePercent` free (currently 60%).

## Use

Every command needs an elevated shell, because the backup folders deny standard users (`-Unregister` is the exception).

```powershell
sudo pwsh -File .\Invoke-BackupSpaceTrim.ps1 -WhatIf      # preview: list sets and what would be deleted
sudo pwsh -File .\Invoke-BackupSpaceTrim.ps1              # trim now
sudo pwsh -File .\Invoke-BackupSpaceTrim.ps1 -Register    # create the scheduled task
.\Invoke-BackupSpaceTrim.ps1 -Unregister                  # remove it
```

Task: `\Custom Tasks\Trim Windows Backup Space`. Runs daily at 5:00 AM as the current user with highest privileges, through `conhost --headless` (no window). It runs at the next logon if the PC was off. The Windows Backup schedule is Sundays at 6:00 AM, so the trim runs first.

## Rules

- The unit of deletion is a whole `Backup Set YYYY-MM-DD HHMMSS` folder under `BackupRoot`, oldest first. Each set is one full backup plus its incrementals, so a set is deleted whole or not at all, as Manage Space does.
- The newest `MinimumSetsToKeep` sets (at least 1, the active set) are never deleted.
- Nothing is deleted when the drive label is not `ExpectedVolumeLabel`, `BackupRoot` has no `MediaID.bin`, the `AutomaticBackup` task is running, or any set was written in the last 15 minutes.
- Only backup set folders are touched. Other content on the drive, such as `FileHistory-OldRepo-Safety` and `WindowsImageBackup`, is never deleted.

## Settings

`BackupSpaceTrim.json`: `TargetDrive`, `ExpectedVolumeLabel`, `BackupRoot`, `MinimumFreePercent`, `MinimumSetsToKeep`, `ReminderHours` (how often the "target not met" toast may repeat), `NotifyOnEveryRun` (also toast when a run deletes nothing; useful while confirming the task works, then set to `false`).

## Alerts and evidence

Toasts: a status toast on every run when `NotifyOnEveryRun` is on, one after each deletion, one when a guard stops the run, and a reminder every `ReminderHours` when only the kept sets remain and the drive is still under target. Evidence: `%LOCALAPPDATA%\_BackupSpaceTrim\` (`status.json`, `trim.log`). A `-WhatIf` run writes nothing.

## Limits

Windows has no supported command-line equivalent of Manage Space for file backups (`wbadmin delete backup` is Server-only), so the script deletes the set folders directly. After the first real trim, open Manage space > View backups to confirm the deleted period is gone. System image versions (shadow copies on the drive) are not trimmed. Windows caps them through shadow storage (149 GB maximum on `L:`).

## Tests

`Invoke-Pester .\Invoke-BackupSpaceTrim.Tests.ps1` covers set-name parsing, the trim plan (order, stop point, kept sets, unmet target), and the backup-in-progress window.
