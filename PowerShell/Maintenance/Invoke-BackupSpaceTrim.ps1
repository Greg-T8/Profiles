<#
.SYNOPSIS
    Trims the oldest Windows Backup and Restore (Windows 7) backup sets and system images so the backup drive keeps a target share free.

.DESCRIPTION
    Automates the "Manage space > View backups > Delete" step of Backup and
    Restore (Windows 7). Each run measures free space on the backup drive and,
    while it is below MinimumFreePercent, deletes whole "Backup Set" folders,
    oldest first. The newest MinimumSetsToKeep sets (at least one, the active
    set that receives incremental backups) are never deleted.

    System images are trimmed with "wbadmin delete backup", one version at a
    time, oldest first, for this computer only, and only while the drive is
    below MinimumFreePercent, down to MinimumImagesToKeep. A
    MaximumImagesToKeep above 0 also caps the count when space is fine.
    The newest image is never deleted.

    Only folders named "Backup Set YYYY-MM-DD HHMMSS" directly under
    BackupRoot are candidates. The run stops without deleting anything when
    the drive label does not match, the backup root is missing, or a backup
    is running. Deleting a set requires elevation, so the scheduled task runs
    with highest privileges. Use -WhatIf to preview the plan.

    Desktop toasts report deletions and failures, warn once when free space
    falls below WarningFreePercent, and warn when the target cannot be met
    with the backups that remain.

    Each run also checks Windows Backup itself, and sends a toast when the
    last backup failed, was canceled, skipped files, or never finished, or
    when the newest image is older than MaximumImageAgeHours.

.CONTEXT
    Personal PowerShell profile - backup drive maintenance

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Last Modified: 2026-12-31
    Revision History:
        2026-12-31 - Alert when the last Windows Backup run failed or the newest image is too old.
        2026-12-31 - Warn once when free space nears the target; toast every failure.
        2026-12-31 - Trim images only when space is low unless a maximum is set; log why each backup is deleted.
        2026-12-28 - Write the log in CMTrace format so CMTrace Open shows it in columns.
        2026-12-28 - Add an Open alert log button to every toast.
        2026-12-24 - Trim old system images; allow a drive that holds only images.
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
$WarningPath = Join-Path $StateRoot 'space-warning.txt'
$TaskPath    = '\Custom Tasks\'
$TaskName    = 'Trim Windows Backup Space'
$SetPattern  = '^Backup Set (\d{4})-(\d{2})-(\d{2}) (\d{2})(\d{2})(\d{2})$'

# Load the shared CMTrace log writer.
. (Join-Path $PSScriptRoot 'CMTraceLog.ps1')

$Main = {
    . $Helpers

    if ($Unregister) { Unregister-BackupSpaceTrimTask; return }

    Confirm-Elevation
    if ($Register) { Register-BackupSpaceTrimTask; return }

    # Log and toast any failure, then let the scheduled task report it too.
    try { Invoke-BackupSpaceTrim }
    catch {
        Write-TrimLog "Failed: $($_.Exception.Message)"
        Show-BackupSpaceTrimToast 'Backup trim failed' $_.Exception.Message
        throw
    }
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

    # Parse the version identifiers (UTC) from "wbadmin get versions" output.
    function ConvertFrom-WbadminVersion([string[]]$Text) {
        foreach ($match in [regex]::Matches(($Text -join "`n"), '(?m)\b(\d{2}/\d{2}/\d{4}-\d{2}:\d{2})\s*$')) {
            $id = $match.Groups[1].Value
            [pscustomobject]@{ Id = $id; Stamp = [datetime]::ParseExact($id, 'MM/dd/yyyy-HH:mm', [cultureinfo]::InvariantCulture) }
        }
    }

    # Choose the next image to delete, or return $null when the remaining images should stay.
    # A maximum of 0 means no count limit, so images are deleted only when space is low.
    function Get-NextImageToTrim([object[]]$Images, [double]$FreePercent, [double]$MinimumFreePercent, [int]$MaximumImagesToKeep, [int]$MinimumImagesToKeep) {
        $minimum = [math]::Max(1, $MinimumImagesToKeep)
        $maximum = if ($MaximumImagesToKeep -gt 0) { [math]::Max($minimum, $MaximumImagesToKeep) } else { [int]::MaxValue }
        $limit   = if ($FreePercent -lt $MinimumFreePercent) { $minimum } else { $maximum }
        if (@($Images).Count -le $limit) { return $null }

        @($Images | Sort-Object Stamp)[0]
    }

    # Describe why an image is deleted: low space, or more images than the maximum.
    function Get-ImageTrimReason([double]$FreePercent, [double]$MinimumFreePercent, [int]$MaximumImagesToKeep) {
        if ($FreePercent -lt $MinimumFreePercent) { return "low space: $FreePercent% free, target $MinimumFreePercent%" }

        "image limit: more than $MaximumImagesToKeep images, $FreePercent% free"
    }

    # List what is wrong with Windows Backup: a bad or unfinished last run, or an image that is too old.
    function Get-BackupProblem([object[]]$Events, [object[]]$Images, [datetime]$NowUtc, [double]$MaximumImageAgeHours) {
        $ordered = @($Events | Sort-Object RecordId)
        $start   = $ordered | Where-Object Id -eq 4097 | Select-Object -Last 1
        $results = @($ordered | Where-Object { $_.Id -in 4098, 4099, 4100, 4101, 4102, 4103, 4104 -and (-not $start -or $_.RecordId -gt $start.RecordId) })
        $skipped = $ordered | Where-Object { $_.Id -eq 4106 -and (-not $start -or $_.RecordId -gt $start.RecordId) } | Select-Object -Last 1

        # Judge the last run by its final result, or by its start time when it has none.
        if ($results.Count -and $results[-1].Id -ne 4098) {
            'Last backup failed ({0:MMM d h:mm tt}): {1}' -f $results[-1].TimeCreated, "$($results[-1].Message)".Trim()
        }
        elseif ($skipped) {
            'Last backup is incomplete ({0:MMM d h:mm tt}): {1}' -f $skipped.TimeCreated, "$($skipped.Message)".Trim()
        }
        elseif ($start -and -not $results.Count -and ($NowUtc - $start.TimeCreated.ToUniversalTime()).TotalHours -ge 6) {
            'The backup that started {0:MMM d h:mm tt} never finished.' -f $start.TimeCreated
        }

        # An age limit of 0 turns the age check off.
        if ($MaximumImageAgeHours -le 0) { return }
        $newest = $Images | Sort-Object Stamp | Select-Object -Last 1
        if (-not $newest) { return 'No system image of this computer was found.' }

        $age = ($NowUtc - $newest.Stamp).TotalHours
        if ($age -gt $MaximumImageAgeHours) { 'The newest system image is {0:N0} hours old (limit {1:N0}).' -f $age, $MaximumImageAgeHours }
    }

    # Test whether free space is near the target: below the warning line but not below the target.
    function Test-SpaceNearTarget([double]$FreePercent, [double]$MinimumFreePercent, [double]$WarningFreePercent) {
        $FreePercent -ge $MinimumFreePercent -and $FreePercent -lt $WarningFreePercent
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

        # The backup root must sit on that drive. File backup sets or this computer's images must carry the media marker.
        $root = $Config.BackupRoot.TrimEnd('\')
        if (-not $root.StartsWith("$letter`:\", [StringComparison]::OrdinalIgnoreCase)) { throw "BackupRoot $root is not on $($Config.TargetDrive)." }
        $markers = (Join-Path $root 'MediaID.bin'), (Join-Path (Get-ImageRoot $Config) 'MediaId')
        if (-not ($markers | Where-Object { Test-Path -LiteralPath $_ })) { throw "No Windows Backup media marker in $root or $(Get-ImageRoot $Config). Nothing deleted." }

        $volume
    }

    # Return the folder that holds this computer's system images.
    function Get-ImageRoot([object]$Config) {
        '{0}\WindowsImageBackup\{1}' -f $Config.TargetDrive.TrimEnd('\'), $env:COMPUTERNAME
    }

    # Run wbadmin and return its output, or throw when it reports a failure.
    function Invoke-Wbadmin([string[]]$ArgumentList) {
        $output = & (Join-Path $env:SystemRoot 'System32\wbadmin.exe') @ArgumentList 2>&1 | ForEach-Object { "$_" }
        if ($LASTEXITCODE -ne 0) { throw "wbadmin $($ArgumentList -join ' ') failed ($LASTEXITCODE): $(($output | Where-Object { $_ -match '\S' } | Select-Object -Last 2) -join ' ')" }
        $output
    }

    # List this computer's image versions on the backup drive.
    function Get-ImageVersion([object]$Config) {
        if (-not (Test-Path -LiteralPath (Get-ImageRoot $Config))) { return }
        ConvertFrom-WbadminVersion (Invoke-Wbadmin @('get', 'versions', "-backupTarget:$($Config.TargetDrive)", "-machine:$env:COMPUTERNAME"))
    }

    # Read the Windows Backup start and result events; an empty log is not an error.
    function Get-BackupEvent {
        try { Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'Windows Backup' } -MaxEvents 50 -ErrorAction Stop }
        catch { if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { throw } }
    }

    # Test whether this computer's image files were written recently, which means an image is in progress.
    function Test-RecentImageWrite([object]$Config, [double]$Minutes) {
        $root = Get-ImageRoot $Config
        if (-not (Test-Path -LiteralPath $root)) { return $false }

        $writes = @(Get-ChildItem -LiteralPath $root -Recurse -File -Force -ErrorAction Stop | ForEach-Object { [pscustomobject]@{ LastWriteUtc = $_.LastWriteTimeUtc } })
        Test-RecentBackupWrite $writes ([datetime]::UtcNow) $Minutes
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
        if (-not (Test-Path -LiteralPath $Root)) { return }

        # Measure each backup set folder.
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

    # Delete one image version of this computer and confirm that it is gone, honoring -WhatIf.
    function Remove-ImageVersion {
        [CmdletBinding(SupportsShouldProcess)]
        param([object]$Image, [object]$Config)

        if (-not $PSCmdlet.ShouldProcess("$env:COMPUTERNAME image $($Image.Id) UTC on $($Config.TargetDrive)", 'Delete system image')) { return $false }

        Invoke-Wbadmin @('delete', 'backup', "-version:$($Image.Id)", "-backupTarget:$($Config.TargetDrive)", "-machine:$env:COMPUTERNAME", '-quiet') | Out-Null
        if ($Image.Id -in @(Get-ImageVersion $Config).Id) { throw "Image still present after delete: $($Image.Id)" }
        $true
    }

    # Append a timestamped line to the trim log.
    function Write-TrimLog([string]$Message) {
        New-Item -ItemType Directory -Path $StateRoot -Force | Out-Null
        Write-CMTraceLog -Message $Message -Path $LogPath -Component 'Backup trim'
    }

    # Persist the latest run result for troubleshooting.
    function Write-TrimStatus([object]$Status) {
        New-Item -ItemType Directory -Path $StateRoot -Force | Out-Null
        $Status | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $StatusPath -Encoding utf8
    }

    # Warn that the target cannot be met, at most once per reminder interval.
    function Send-UnmetTargetAlert([double]$FreePercent, [object]$Config) {
        $recent = (Test-Path -LiteralPath $MarkerPath) -and ((Get-Date) - (Get-Item -LiteralPath $MarkerPath).LastWriteTime).TotalHours -lt [double]$Config.ReminderHours
        if ($recent) { return }

        New-Item -ItemType Directory -Path $StateRoot -Force | Out-Null
        Set-Content -LiteralPath $MarkerPath -Value (Get-Date).ToString('o')
        Show-BackupSpaceTrimToast 'Backup drive: low space' ("{0} is {1}% free after trimming; target {2}%. Only the newest backups remain. Free space by hand or lower MinimumFreePercent." -f $Config.TargetDrive, $FreePercent, $Config.MinimumFreePercent)
    }

    # Warn once when free space nears the target, and re-arm after it recovers above the warning line.
    function Send-SpaceWarning([double]$FreePercent, [object]$Config, [bool]$AlreadyNotified) {
        if ($FreePercent -ge [double]$Config.WarningFreePercent) {
            Remove-Item -LiteralPath $WarningPath -Force -ErrorAction SilentlyContinue
            return
        }
        if (-not (Test-SpaceNearTarget $FreePercent $Config.MinimumFreePercent $Config.WarningFreePercent)) { return }
        if (Test-Path -LiteralPath $WarningPath) { return }

        # Record the warning; a deletion toast in the same run already reported the free space.
        Set-Content -LiteralPath $WarningPath -Value (Get-Date).ToString('o')
        if ($AlreadyNotified) { return }

        Write-TrimLog "Space warning: $FreePercent% free, target $($Config.MinimumFreePercent)%."
        Show-BackupSpaceTrimToast 'Backup drive: space getting low' ("{0} is {1}% free. The oldest backups are deleted once it falls below {2}%." -f $Config.TargetDrive, $FreePercent, $Config.MinimumFreePercent)
    }

    # Check Windows Backup, report any problem, and return the problems found.
    function Invoke-BackupHealthCheck([object]$Config) {
        $problems = @(Get-BackupProblem @(Get-BackupEvent) @(Get-ImageVersion $Config) ([datetime]::UtcNow) ([double]$Config.MaximumImageAgeHours))
        Write-Host ("Windows Backup: {0}" -f $(if ($problems) { $problems -join ' ' } else { 'healthy.' }))

        # A preview only prints the result.
        if ($problems -and -not $WhatIfPreference) {
            New-Item -ItemType Directory -Path $StateRoot -Force | Out-Null
            foreach ($problem in $problems) { Write-CMTraceLog -Message "Backup problem: $problem" -Path $LogPath -Component 'Backup check' -Severity Error }
            Show-BackupSpaceTrimToast 'Windows Backup needs attention' ($problems -join ' ')
        }
        $problems
    }

    # Display a Windows toast, with a button that opens the log, through a hidden Windows PowerShell host.
    function Show-BackupSpaceTrimToast([string]$Title, [string]$Message) {
        if ($NoToast -or $WhatIfPreference) { return }

        $safeTitle   = [Security.SecurityElement]::Escape($Title)
        $safeMessage = [Security.SecurityElement]::Escape($Message)
        $safeLogUri  = [Security.SecurityElement]::Escape(([uri]$LogPath).AbsoluteUri)
        $markup      = "<toast duration='long'><visual><binding template='ToastGeneric'><text>$safeTitle</text><text>$safeMessage</text></binding></visual><actions><action content='Open alert log' activationType='protocol' arguments='$safeLogUri'/></actions></toast>"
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

    # Delete old images one at a time, measuring free space again after each, and return the deleted identifiers.
    function Invoke-ImageTrim([object]$Config) {
        $images = @(Get-ImageVersion $Config)

        # Stop when the remaining images should stay, or when a delete is only previewed or declined.
        while ($true) {
            $volume = Get-Volume -DriveLetter $Config.TargetDrive.TrimEnd(':', '\')
            $free   = Get-FreePercent $volume.SizeRemaining $volume.Size
            $next   = Get-NextImageToTrim $images $free ([double]$Config.MinimumFreePercent) ([int]$Config.MaximumImagesToKeep) ([int]$Config.MinimumImagesToKeep)
            if (-not $next) { break }

            # Record each confirmed deletion before looking for the next one.
            if (-not (Remove-ImageVersion -Image $next -Config $Config)) { break }
            $reason = Get-ImageTrimReason $free ([double]$Config.MinimumFreePercent) ([int]$Config.MaximumImagesToKeep)
            Write-TrimLog "Deleted image $($next.Id) UTC of $env:COMPUTERNAME ($reason)."
            $next.Id
            $images = @($images | Where-Object Id -ne $next.Id)
        }
    }

    # Measure the drive, plan the trim, delete the planned sets and images, and report.
    function Invoke-BackupSpaceTrim {
        $config = Get-BackupSpaceTrimConfig

        $volume = Get-BackupVolume $config

        # Check backup health first, so a hung backup is reported even though it blocks the trim.
        $problems = @(Invoke-BackupHealthCheck $config)
        $sets     = @(Get-BackupSet $config.BackupRoot)

        # Never delete while Windows Backup is writing to the drive.
        if ((Test-BackupRunning $sets) -or (Test-RecentImageWrite $config 15)) {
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
                Write-TrimLog ('Deleted {0} ({1:N1} GB; low space: {2}% free before the trim, target {3}%).' -f $set.Path, ($set.Bytes / 1GB), $plan.CurrentFreePercent, $config.MinimumFreePercent)
            }
        }

        # Trim images after the file backup sets, then measure the result.
        $images        = @(Get-ImageVersion $config)
        $deletedImages = @(Invoke-ImageTrim $config)
        $maximumText = if ([int]$config.MaximumImagesToKeep -gt 0) { $config.MaximumImagesToKeep } else { 'no limit' }
        Write-Host ("Images of {0}: {1} found, {2} deleted; minimum {3}, maximum {4}." -f $env:COMPUTERNAME, $images.Count, $deletedImages.Count, $config.MinimumImagesToKeep, $maximumText)
        foreach ($name in $deletedImages) { $deleted.Add("image $name") }

        $after = Get-Volume -DriveLetter $config.TargetDrive.TrimEnd(':', '\')
        $freeAfter = Get-FreePercent $after.SizeRemaining $after.Size
        $targetMet = $freeAfter -ge [double]$config.MinimumFreePercent
        $status = [pscustomobject]@{
            TimestampUtc       = [datetime]::UtcNow.ToString('o')
            WhatIf             = [bool]$WhatIfPreference
            FreePercentBefore  = $plan.CurrentFreePercent
            FreePercentAfter   = $freeAfter
            TargetFreePercent  = [double]$config.MinimumFreePercent
            Deleted            = @($deleted)
            Remaining          = @($sets | Where-Object { $_.Name -notin $deleted } | ForEach-Object { $_.Name })
            RemainingImages    = @($images.Id | Where-Object { $_ -notin $deletedImages })
            TargetMet          = $targetMet
            BackupProblems     = $problems
        }

        # A preview leaves no trace; a real run records its result.
        if ($WhatIfPreference) { return }

        Write-TrimStatus $status
        if (-not $deleted.Count -and $targetMet) { Write-TrimLog "No trim needed: $($status.FreePercentAfter)% free." }
        if ($deleted.Count) { Show-BackupSpaceTrimToast 'Backup drive trimmed' ("Deleted {0}. {1} is now {2}% free." -f ($deleted -join ', '), $config.TargetDrive, $status.FreePercentAfter) }

        Send-SpaceWarning $freeAfter $config ($deleted.Count -gt 0)

        # Confirm a quiet run when every-run notifications are on.
        if (-not $deleted.Count -and $targetMet -and $config.NotifyOnEveryRun) {
            Show-BackupSpaceTrimToast 'Backup trim ran' ("{0} is {1}% free (target {2}%). Nothing to delete; {3} set(s) and {4} image(s) kept." -f $config.TargetDrive, $status.FreePercentAfter, $config.MinimumFreePercent, $sets.Count, $images.Count)
        }
        if (-not $targetMet) {
            Write-TrimLog "Target not met: $freeAfter% free with the newest backups kept."
            Send-UnmetTargetAlert $freeAfter $config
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
