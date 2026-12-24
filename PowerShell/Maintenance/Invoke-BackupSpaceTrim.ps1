<#
.SYNOPSIS
    Trims the oldest Windows Backup and Restore (Windows 7) backup sets so the backup drive keeps a target share free.

.DESCRIPTION
    Automates the "Manage space > View backups > Delete" step of Backup and
    Restore (Windows 7). Each run measures free space on the backup drive and,
    while it is below MinimumFreePercent, deletes whole "Backup Set" folders,
    oldest first. The newest MinimumSetsToKeep sets (at least one, the active
    set that receives incremental backups) are never deleted.

    Only folders named "Backup Set YYYY-MM-DD HHMMSS" directly under
    BackupRoot are candidates. The run stops without deleting anything when
    the drive label does not match, the backup root is missing, or a backup
    is running. Deleting a set requires elevation, so the scheduled task runs
    with highest privileges. Use -WhatIf to preview the plan.

    Desktop toasts report deletions and warn when the target cannot be met
    with the sets that remain.

.CONTEXT
    Personal PowerShell profile - backup drive maintenance

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Last Modified: 2026-12-19
    Revision History:
        2026-12-19 - Add NotifyOnEveryRun status toast for quiet runs.
        2026-12-19 - Initial version
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$Register,
    [switch]$Unregister,
    [switch]$NoToast,
    [switch]$HelpersOnly
)

# Keep runtime evidence outside OneDrive; keep the editable settings next to the script.
$StateRoot   = Join-Path $env:LOCALAPPDATA '_BackupSpaceTrim'
$ConfigPath  = Join-Path $PSScriptRoot 'BackupSpaceTrim.json'
$StatusPath  = Join-Path $StateRoot 'status.json'
$LogPath     = Join-Path $StateRoot 'trim.log'
$MarkerPath  = Join-Path $StateRoot 'unmet-alert.txt'
$TaskPath    = '\Custom Tasks\'
$TaskName    = 'Trim Windows Backup Space'
$SetPattern  = '^Backup Set (\d{4})-(\d{2})-(\d{2}) (\d{2})(\d{2})(\d{2})$'

$Main = {
    . $Helpers

    if ($Unregister) { Unregister-BackupSpaceTrimTask; return }

    Confirm-Elevation
    if ($Register) { Register-BackupSpaceTrimTask; return }

    Invoke-BackupSpaceTrim
}

$Helpers = {
    #region PURE LOGIC
    # Functions with no I/O so the trim rules can be unit tested.

    # Parse the start time from a backup set folder name, or return $null.
    function Get-BackupSetStamp([string]$Name) {
        if ($Name -notmatch $SetPattern) { return $null }

        [datetime]::new([int]$Matches[1], [int]$Matches[2], [int]$Matches[3], [int]$Matches[4], [int]$Matches[5], [int]$Matches[6])
    }

    # Compute a free-space percentage rounded to one decimal.
    function Get-FreePercent([double]$FreeBytes, [double]$TotalBytes) {
        [math]::Round(100 * $FreeBytes / $TotalBytes, 1)
    }

    # Choose the oldest sets to delete until free space reaches the target, keeping the newest sets.
    function Get-TrimPlan([object[]]$Sets, [double]$TotalBytes, [double]$FreeBytes, [double]$MinimumFreePercent, [int]$MinimumSetsToKeep) {
        $keep      = [math]::Max(1, $MinimumSetsToKeep)
        $ordered   = @($Sets | Sort-Object Stamp)
        $deletable = @($ordered | Select-Object -First ([math]::Max(0, $ordered.Count - $keep)))
        $delete    = [Collections.Generic.List[object]]::new()
        $free      = $FreeBytes

        # Add the oldest deletable set until the projected free share meets the target.
        foreach ($set in $deletable) {
            if ((Get-FreePercent $free $TotalBytes) -ge $MinimumFreePercent) { break }
            $delete.Add($set)
            $free += $set.Bytes
        }

        [pscustomobject]@{
            Delete               = @($delete)
            CurrentFreePercent   = Get-FreePercent $FreeBytes $TotalBytes
            ProjectedFreePercent = Get-FreePercent $free $TotalBytes
            TargetMet            = (Get-FreePercent $free $TotalBytes) -ge $MinimumFreePercent
        }
    }

    # Test whether any backup set was written recently, which means a backup is in progress.
    function Test-RecentBackupWrite([object[]]$Sets, [datetime]$NowUtc, [double]$Minutes) {
        [bool]($Sets | Where-Object { ($NowUtc - $_.LastWriteUtc).TotalMinutes -lt $Minutes })
    }
    #endregion

    #region TARGET READERS AND GUARDS
    # Read-only functions that find the backup sets and refuse unsafe runs.

    # Stop unless the process is elevated, because the backup folders deny standard users.
    function Confirm-Elevation {
        $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
        if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            throw 'Run this script elevated (for example: sudo pwsh -File .\Invoke-BackupSpaceTrim.ps1 -WhatIf). The backup folders deny standard users.'
        }
    }

    # Read the editable trim settings.
    function Get-BackupSpaceTrimConfig {
        if (-not (Test-Path -LiteralPath $ConfigPath)) { throw "Missing config: $ConfigPath" }
        [Environment]::ExpandEnvironmentVariables((Get-Content -LiteralPath $ConfigPath -Raw)) | ConvertFrom-Json
    }

    # Return the backup volume after checking its label and backup root, or throw.
    function Get-BackupVolume([object]$Config) {
        $letter = $Config.TargetDrive.TrimEnd(':', '\')
        $volume = Get-Volume -DriveLetter $letter -ErrorAction SilentlyContinue
        if (-not $volume) { throw "Backup drive $($Config.TargetDrive) is not connected." }
        if ($volume.FileSystemLabel -ne $Config.ExpectedVolumeLabel) { throw "Drive $($Config.TargetDrive) is labeled '$($volume.FileSystemLabel)', expected '$($Config.ExpectedVolumeLabel)'. Nothing deleted." }

        # The backup root must sit on that drive and carry the Windows Backup media marker.
        $root = $Config.BackupRoot.TrimEnd('\')
        if (-not $root.StartsWith("$letter`:\", [StringComparison]::OrdinalIgnoreCase)) { throw "BackupRoot $root is not on $($Config.TargetDrive)." }
        if (-not (Test-Path -LiteralPath (Join-Path $root 'MediaID.bin'))) { throw "No Windows Backup media marker in $root. Nothing deleted." }

        $volume
    }

    # Test whether Windows Backup is writing now, so a set is never deleted mid-backup.
    # The sdclt and wbengine processes are not used: the Control Panel UI and wbadmin start them too.
    function Test-BackupRunning([object[]]$Sets) {
        $task = Get-ScheduledTask -TaskPath '\Microsoft\Windows\WindowsBackup\' -TaskName 'AutomaticBackup' -ErrorAction SilentlyContinue
        $running = $task -and $task.State -eq 'Running'
        [bool]($running -or (Test-RecentBackupWrite $Sets ([datetime]::UtcNow) 15))
    }

    # List the backup set folders under the backup root with their start time, size, and last write.
    function Get-BackupSet([string]$Root) {
        foreach ($folder in Get-ChildItem -LiteralPath $Root -Directory -Force) {
            $stamp = Get-BackupSetStamp $folder.Name
            if (-not $stamp) { continue }

            $files = @(Get-ChildItem -LiteralPath $folder.FullName -Recurse -File -Force -ErrorAction Stop)
            $bytes = ($files | Measure-Object Length -Sum).Sum
            $last  = ($files | Measure-Object LastWriteTimeUtc -Maximum).Maximum
            [pscustomobject]@{ Name = $folder.Name; Path = $folder.FullName; Stamp = $stamp; Bytes = [double]$bytes; LastWriteUtc = if ($last) { [datetime]$last } else { $folder.LastWriteTimeUtc } }
        }
    }
    #endregion

    #region ACTIONS AND OUTPUT

    # Delete one backup set folder, honoring -WhatIf.
    function Remove-BackupSet {
        [CmdletBinding(SupportsShouldProcess)]
        param([object]$Set)

        $label = '{0} ({1:N1} GB)' -f $Set.Path, ($Set.Bytes / 1GB)
        if (-not $PSCmdlet.ShouldProcess($label, 'Delete backup set')) { return $false }

        Remove-Item -LiteralPath $Set.Path -Recurse -Force -ErrorAction Stop
        if (Test-Path -LiteralPath $Set.Path) { throw "Backup set still present after delete: $($Set.Path)" }
        $true
    }

    # Append a timestamped line to the trim log.
    function Write-TrimLog([string]$Message) {
        New-Item -ItemType Directory -Path $StateRoot -Force | Out-Null
        '{0:o} {1}' -f (Get-Date), $Message | Add-Content -LiteralPath $LogPath -Encoding utf8
    }

    # Persist the latest run result for troubleshooting.
    function Write-TrimStatus([object]$Status) {
        New-Item -ItemType Directory -Path $StateRoot -Force | Out-Null
        $Status | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $StatusPath -Encoding utf8
    }

    # Warn that the target cannot be met, at most once per reminder interval.
    function Send-UnmetTargetAlert([object]$Plan, [object]$Config) {
        $recent = (Test-Path -LiteralPath $MarkerPath) -and ((Get-Date) - (Get-Item -LiteralPath $MarkerPath).LastWriteTime).TotalHours -lt [double]$Config.ReminderHours
        if ($recent) { return }

        New-Item -ItemType Directory -Path $StateRoot -Force | Out-Null
        Set-Content -LiteralPath $MarkerPath -Value (Get-Date).ToString('o')
        Show-BackupSpaceTrimToast 'Backup drive: low space' ("{0} is {1}% free after trimming; target {2}%. Only the newest {3} set(s) remain. Free space by hand or lower MinimumFreePercent." -f $Config.TargetDrive, $Plan.ProjectedFreePercent, $Config.MinimumFreePercent, $Config.MinimumSetsToKeep)
    }

    # Display a Windows toast through a hidden Windows PowerShell host.
    function Show-BackupSpaceTrimToast([string]$Title, [string]$Message) {
        if ($NoToast -or $WhatIfPreference) { return }

        $safeTitle   = [Security.SecurityElement]::Escape($Title)
        $safeMessage = [Security.SecurityElement]::Escape($Message)
        $markup      = "<toast duration='long'><visual><binding template='ToastGeneric'><text>$safeTitle</text><text>$safeMessage</text></binding></visual></toast>"
        $encoded     = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($markup))
        $scriptText  = @'
$null = [Windows.UI.Notifications.ToastNotificationManager,Windows.UI.Notifications,ContentType=WindowsRuntime]
$null = [Windows.Data.Xml.Dom.XmlDocument,Windows.Data,ContentType=WindowsRuntime]
$xml = [Windows.Data.Xml.Dom.XmlDocument]::new()
$xml.LoadXml([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__DATA__')))
[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe').Show([Windows.UI.Notifications.ToastNotification]::new($xml))
'@
        $payload = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($scriptText.Replace('__DATA__', $encoded)))
        $exe     = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        Start-Process -FilePath $exe -ArgumentList @('-NoProfile', '-WindowStyle', 'Hidden', '-EncodedCommand', $payload) -WindowStyle Hidden
    }
    #endregion

    #region ORCHESTRATION

    # Measure the drive, plan the trim, delete the planned sets, and report.
    function Invoke-BackupSpaceTrim {
        $config = Get-BackupSpaceTrimConfig

        # Turn guard failures into a logged, toasted, non-destructive stop.
        try { $volume = Get-BackupVolume $config }
        catch {
            Write-TrimLog "Stopped: $($_.Exception.Message)"
            Show-BackupSpaceTrimToast 'Backup trim stopped' $_.Exception.Message
            throw
        }

        $sets = @(Get-BackupSet $config.BackupRoot)

        # Never delete while Windows Backup is writing to the drive.
        if (Test-BackupRunning $sets) {
            Write-TrimLog 'Skipped: Windows Backup is running.'
            Write-Output 'Windows Backup is running; skipped this run.'
            return
        }

        $plan = Get-TrimPlan $sets $volume.Size $volume.SizeRemaining ([double]$config.MinimumFreePercent) ([int]$config.MinimumSetsToKeep)
        Show-TrimPlan $sets $plan $config

        $deleted = [Collections.Generic.List[string]]::new()
        foreach ($set in $plan.Delete) {
            if (Remove-BackupSet -Set $set) {
                $deleted.Add($set.Name)
                Write-TrimLog ('Deleted {0} ({1:N1} GB).' -f $set.Path, ($set.Bytes / 1GB))
            }
        }

        $after = Get-Volume -DriveLetter $config.TargetDrive.TrimEnd(':', '\')
        $status = [pscustomobject]@{
            TimestampUtc       = [datetime]::UtcNow.ToString('o')
            WhatIf             = [bool]$WhatIfPreference
            FreePercentBefore  = $plan.CurrentFreePercent
            FreePercentAfter   = Get-FreePercent $after.SizeRemaining $after.Size
            TargetFreePercent  = [double]$config.MinimumFreePercent
            Deleted            = @($deleted)
            Remaining          = @($sets | Where-Object { $_.Name -notin $deleted } | ForEach-Object { $_.Name })
            TargetMet          = $plan.TargetMet
        }

        # A preview leaves no trace; a real run records its result.
        if ($WhatIfPreference) { return }

        Write-TrimStatus $status
        if (-not $deleted.Count -and $plan.TargetMet) { Write-TrimLog "No trim needed: $($status.FreePercentAfter)% free." }
        if ($deleted.Count) { Show-BackupSpaceTrimToast 'Backup drive trimmed' ("Deleted {0}. {1} is now {2}% free." -f ($deleted -join ', '), $config.TargetDrive, $status.FreePercentAfter) }

        # Confirm a quiet run when every-run notifications are on.
        if (-not $deleted.Count -and $plan.TargetMet -and $config.NotifyOnEveryRun) {
            Show-BackupSpaceTrimToast 'Backup trim ran' ("{0} is {1}% free (target {2}%). Nothing to delete; {3} set(s) kept." -f $config.TargetDrive, $status.FreePercentAfter, $config.MinimumFreePercent, $sets.Count)
        }
        if (-not $plan.TargetMet) {
            Write-TrimLog "Target not met: $($plan.ProjectedFreePercent)% free with the newest $($config.MinimumSetsToKeep) set(s) kept."
            Send-UnmetTargetAlert $plan $config
        }
    }

    # Print the backup sets and what this run will do.
    function Show-TrimPlan([object[]]$Sets, [object]$Plan, [object]$Config) {
        $Sets |
            Sort-Object Stamp |
            Select-Object Name, @{ n = 'GB'; e = { [math]::Round($_.Bytes / 1GB, 1) } }, @{ n = 'Action'; e = { if ($_.Name -in $Plan.Delete.Name) { 'Delete' } else { 'Keep' } } } |
            Format-Table -AutoSize |
            Out-Host

        Write-Host ("Free now {0}%; after trim {1}%; target {2}%." -f $Plan.CurrentFreePercent, $Plan.ProjectedFreePercent, $Config.MinimumFreePercent)
    }

    # Register a daily elevated task for the current user, before the Sunday 6 AM backup.
    function Register-BackupSpaceTrimTask {
        $exe       = (Get-Command pwsh.exe -ErrorAction Stop).Source
        $user      = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
        $settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 2)
        $trigger   = New-ScheduledTaskTrigger -Daily -At 5am
        $conhost   = Join-Path $env:SystemRoot 'System32\conhost.exe'

        # Launch through a headless console host so no window appears.
        $action = New-ScheduledTaskAction -Execute $conhost -Argument "--headless `"$exe`" -NoProfile -File `"$PSCommandPath`""
        Register-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null

        $task = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction Stop
        if ($task.Principal.RunLevel -ne 'Highest') { throw "Task registered without highest privileges: $TaskPath$TaskName" }
        Write-Host "Registered $TaskPath$TaskName (daily 5:00 AM, elevated)."
    }

    # Remove only this script's task.
    function Unregister-BackupSpaceTrimTask {
        Unregister-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -Confirm:$false -ErrorAction SilentlyContinue
    }
    #endregion
}

# Let tests load the functions without running the trim.
if ($HelpersOnly) { . $Helpers; return }

try {
    Push-Location -Path $PSScriptRoot
    & $Main
}
finally {
    Pop-Location
}
