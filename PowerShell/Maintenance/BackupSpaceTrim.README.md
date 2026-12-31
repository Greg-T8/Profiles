# Backup space trim

Automates **Backup and Restore (Windows 7) > Manage space > View backups > Delete**. Each run deletes the oldest backup sets on the backup drive until it is at least `MinimumFreePercent` free (currently 20%).

## Use

Every command needs an elevated shell, because the backup folders deny standard users (`-Unregister` is the exception).

```powershell
sudo pwsh -File .\Invoke-BackupSpaceTrim.ps1 -WhatIf      # preview: list sets and what would be deleted
sudo pwsh -File .\Invoke-BackupSpaceTrim.ps1              # trim now
sudo pwsh -File .\Invoke-BackupSpaceTrim.ps1 -Register    # create the scheduled task
.\Invoke-BackupSpaceTrim.ps1 -Unregister                  # remove it
```

Task: `\Custom Tasks\Trim Windows Backup Space`. Runs daily at 5:00 AM as the current user with highest privileges, through `conhost --headless` (no window). It runs at the next logon if the PC was off. The Windows Backup schedule is daily at 7:00 AM (checked 2026-12-31), so the trim runs first.

## Rules

- The unit of deletion is a whole `Backup Set YYYY-MM-DD HHMMSS` folder under `BackupRoot`, oldest first. Each set is one full backup plus its incrementals, so a set is deleted whole or not at all, as Manage Space does.
- The newest `MinimumSetsToKeep` sets (at least 1, the active set) are never deleted.
- Nothing is deleted when the drive label is not `ExpectedVolumeLabel`, neither `BackupRoot` nor this computer's image folder has the Windows Backup media marker, the `AutomaticBackup` task is running, or any set or image was written in the last 15 minutes.
- System images are trimmed after the backup sets, oldest first, one at a time, with `wbadmin delete backup`. They are deleted only while the drive is below `MinimumFreePercent`, down to `MinimumImagesToKeep` (currently 2). The newest image is never deleted. To also cap the count when space is fine, set `MaximumImagesToKeep` above 0; 0 (the current value) means no limit.
- Only images of this computer are touched. Images of other computers and all other content on the drive are never deleted.

## Backup check

Before trimming, each run checks Windows Backup itself and sends one toast listing any problem. It repeats on every run until fixed.

- The last run failed, was canceled, or skipped files. This comes from the `Windows Backup` events in the Application log: 4097 start, 4098 success, 4099 to 4104 canceled or failed, 4106 files skipped.
- The last run started at least 6 hours ago and has no result.
- The newest system image is missing or older than `MaximumImageAgeHours` (48, for a daily backup; raise it if the backup schedule becomes less frequent, or set 0 to turn this check off).

The check runs with the trim at 5:00 AM and the backup runs at 7:00 AM, so a failure is reported up to 22 hours later. After the PC has been off for more than two days, the age alert can appear once before the catch-up backup finishes.

## Settings

`BackupSpaceTrim.json`: `TargetDrive`, `ExpectedVolumeLabel`, `BackupRoot`, `MinimumFreePercent`, `WarningFreePercent` (warn once when free space falls below this; keep it above `MinimumFreePercent`), `MinimumSetsToKeep`, `MaximumImagesToKeep`, `MinimumImagesToKeep`, `MaximumImageAgeHours`, `ReminderHours` (how often the "target not met" toast may repeat), `NotifyOnEveryRun` (also toast when a run deletes nothing; useful while confirming the task works; currently `false`).

## Alerts and evidence

Toasts: a status toast on every run when `NotifyOnEveryRun` is on, one after a run that deletes backups, one when a run fails or a guard stops it, one when free space falls below `WarningFreePercent` (not repeated until it recovers above that line), and a reminder every `ReminderHours` when only the kept sets remain and the drive is still under target. Evidence: `%LOCALAPPDATA%\_BackupSpaceTrim\` (`status.json`, `trim.log`). The log gives the reason for each deletion: low space or the image limit. A `-WhatIf` run writes nothing.

## Limits

Windows has no supported command-line equivalent of Manage Space for file backups, so the script deletes the set folders directly. After the first real trim, open Manage space > View backups to confirm the deleted period is gone. `wbadmin delete backup` was Server-only in older Windows versions; it is present in Windows 11 26H2 (checked 2026-12-24). A backup runs before the next trim, so the drive can briefly dip below the free-space target, or hold one image more than the maximum if one is set.

## Tests

`Invoke-Pester .\Invoke-BackupSpaceTrim.Tests.ps1` covers set-name parsing, the trim plan (order, stop point, kept sets, unmet target), the image rules (low space, optional maximum, minimum), the backup check, and the backup-in-progress window.
