<#
.SYNOPSIS
    Monitors Windows File History and raises desktop alerts when it stops saving files.

.DESCRIPTION
    Runs on a schedule and checks that File History is really saving files. The
    main check is a canary file: each run writes a small file into a protected
    folder, and a later run verifies that the repository holds a version of it.
    Other checks cover the service, configuration, exclusions, source count,
    pass cadence, target drive, and recently edited files. An optional hazard
    scan finds file symlinks and Unix sockets that previously broke saving.

    Alerts appear as Windows toasts. Each condition alerts once, repeats as a
    reminder every 6 hours while unresolved, and sends a recovery toast when it
    clears. The monitor never changes File History state, configuration, or the
    repository.

.CONTEXT
    Personal PowerShell profile - File History reliability monitoring
    See Monitor-Handoff.md for the investigation behind this design.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Last Modified: 2026-12-28
    Revision History:
        2026-12-28 - Write the log in CMTrace format so CMTrace Open shows it in columns.
        2026-12-28 - Add an Open alert log button to every toast.
        2026-12-21 - Record C: USN journal position per canary write to test the journal-wrap hypothesis.
        2026-12-19 - Move state folder to _FileHistoryMonitor.
        2026-12-19 - Launch scheduled tasks through conhost --headless to hide the window.
        2026-12-19 - Complete implementation: canary, config checks, dedup alerts, heartbeat watcher.
        2026-12-19 - Persist monitor state alongside status evidence.
        2026-12-19 - Initial File History monitor (incomplete draft)
#>

[CmdletBinding()]
param(
    [switch]$Register,
    [switch]$Unregister,
    [switch]$ScanHazards,
    [switch]$CheckHeartbeat,
    [switch]$TestToast,
    [switch]$NoToast,
    [switch]$HelpersOnly,
    [datetime]$NowUtc = [datetime]::UtcNow
)

# Keep runtime evidence outside OneDrive; keep the editable settings next to the script.
$StateRoot     = Join-Path $env:LOCALAPPDATA '_FileHistoryMonitor'
$ConfigPath    = Join-Path $PSScriptRoot 'FileHistoryMonitor.json'
$StatePath     = Join-Path $StateRoot 'state.json'
$StatusPath    = Join-Path $StateRoot 'status.json'
$LogPath       = Join-Path $StateRoot 'monitor.log'
$LocalConfig   = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\FileHistory\Configuration\Config1.xml'
$TaskPath      = '\Custom Tasks\'
$TaskName      = 'Monitor File History'
$HeartbeatTask = 'Monitor File History Heartbeat'
$HazardTask    = 'Monitor File History Hazards'
$SuggestedFix  = 'Suggested first response: run wfh once (manual File History pass, about 5 minutes).'

# Load the shared CMTrace log writer.
. (Join-Path $PSScriptRoot 'CMTraceLog.ps1')

$Main = {
    . $Helpers

    if ($Unregister)     { Unregister-FileHistoryMonitorTask; return }
    if ($Register)       { Register-FileHistoryMonitorTask; return }
    if ($TestToast)      { Show-FileHistoryMonitorToast 'File History monitor' 'Test notification. Desktop alerts are working.'; return }
    if ($CheckHeartbeat) { Invoke-HeartbeatCheck; return }

    Invoke-FileHistoryMonitorRun
}

$Helpers = {
    #region PURE LOGIC
    # Functions with no I/O so the decision rules can be unit tested.

    # Build one check result record.
    function New-CheckResult([string]$Name, [string]$State, [string]$Message, [string]$Action = '') {
        [pscustomobject]@{ Name = $Name; State = $State; Message = $Message; Action = $Action }
    }

    # Test whether a path is the same as or inside a root, ignoring case.
    function Test-PathUnder([string]$Path, [string]$Root) {
        $candidate = $Path.TrimEnd('\') + '\'
        $parent    = $Root.TrimEnd('\') + '\'
        $candidate.StartsWith($parent, [StringComparison]::OrdinalIgnoreCase)
    }

    # Parse the UTC pass stamp from a repository version name, or return $null.
    function Get-FileHistoryStamp([string]$Name, [string]$Base, [string]$Extension) {
        $pattern = '^{0} \((\d{{4}})_(\d{{2}})_(\d{{2}}) (\d{{2}})_(\d{{2}})_(\d{{2}}) UTC\){1}$' -f [regex]::Escape($Base), [regex]::Escape($Extension)
        if ($Name -notmatch $pattern) { return $null }

        [datetime]::new([int]$Matches[1], [int]$Matches[2], [int]$Matches[3], [int]$Matches[4], [int]$Matches[5], [int]$Matches[6], [DateTimeKind]::Utc)
    }

    # Compute the canary grace period in seconds: max(2 x interval, 20 min) + 5 min.
    function Get-CanaryGraceSeconds([int]$IntervalSeconds) {
        [math]::Max(2 * $IntervalSeconds, 1200) + 300
    }

    # Pick the newest canary write that is old enough to evaluate.
    function Get-CanaryTarget([object[]]$History, [datetime]$NowUtc, [int]$GraceSeconds) {
        $History |
            Where-Object { ($NowUtc - ([datetime]$_.WrittenUtc).ToUniversalTime()).TotalSeconds -ge $GraceSeconds } |
            Sort-Object { [datetime]$_.WrittenUtc } -Descending |
            Select-Object -First 1
    }

    # Decide the canary outcome from the evidence (the F1 decision table).
    function Get-CanaryDecision([bool]$HasTarget, [bool]$VersionFound, [bool]$PassRunning, [bool]$PowerEvent) {
        if (-not $HasTarget)  { return [pscustomobject]@{ State = 'NotEvaluated'; Reason = 'No canary write is older than the grace period yet.' } }
        if ($VersionFound)    { return [pscustomobject]@{ State = 'Healthy';      Reason = 'Repository holds a version with the canary content.' } }
        if ($PassRunning)     { return [pscustomobject]@{ State = 'NotEvaluated'; Reason = 'A File History pass is in progress.' } }
        if ($PowerEvent)      { return [pscustomobject]@{ State = 'NotEvaluated'; Reason = 'The PC slept, shut down, or restarted during the window.' } }

        [pscustomobject]@{ State = 'Failed'; Reason = 'No repository version of the canary exists after the grace period.' }
    }

    # Compare actual exclusions with the expected set.
    function Compare-ExclusionSet([string[]]$Expected, [string[]]$Actual) {
        $expectedSet = @($Expected | ForEach-Object { $_.TrimEnd('\') })
        $actualSet   = @($Actual | ForEach-Object { $_.TrimEnd('\') })

        [pscustomobject]@{
            Added   = @($actualSet | Where-Object { $_ -notin $expectedSet })
            Removed = @($expectedSet | Where-Object { $_ -notin $actualSet })
        }
    }

    # Decide whether a check transition needs a new alert, a reminder, or a recovery.
    function Get-AlertDecision([object]$Previous, [string]$State, [datetime]$NowUtc, [double]$ReminderHours = 6) {
        $bad      = $State -in 'Warning', 'Critical'
        $wasBad   = $Previous -and $Previous.State -in 'Warning', 'Critical'
        $noChange = [pscustomobject]@{ Action = 'None'; Record = $Previous }

        # Not evaluated means no new information, so keep the prior record.
        if ($State -eq 'NotEvaluated') { return $noChange }

        # A bad state that was healthy before is a new alert; escalation alerts again.
        if ($bad -and -not $wasBad) {
            return [pscustomobject]@{ Action = 'Alert'; Record = @{ State = $State; SinceUtc = $NowUtc.ToString('o'); LastAlertUtc = $NowUtc.ToString('o') } }
        }
        if ($bad -and $Previous.State -ne $State) {
            return [pscustomobject]@{ Action = 'Alert'; Record = @{ State = $State; SinceUtc = $Previous.SinceUtc; LastAlertUtc = $NowUtc.ToString('o') } }
        }

        # Still bad: remind only after the reminder interval.
        if ($bad) {
            $due = ($NowUtc - ([datetime]$Previous.LastAlertUtc).ToUniversalTime()).TotalHours -ge $ReminderHours
            if ($due) {
                return [pscustomobject]@{ Action = 'Remind'; Record = @{ State = $State; SinceUtc = $Previous.SinceUtc; LastAlertUtc = $NowUtc.ToString('o') } }
            }
            return $noChange
        }

        # Healthy after a bad state is a recovery; clear the record.
        if ($wasBad) { return [pscustomobject]@{ Action = 'Recover'; Record = $null } }

        $noChange
    }
    #endregion

    #region FILE HISTORY READERS
    # Read-only functions that gather File History evidence.

    # Read the editable monitor settings.
    function Get-FileHistoryMonitorConfig {
        if (-not (Test-Path -LiteralPath $ConfigPath)) { throw "Missing config: $ConfigPath" }
        [Environment]::ExpandEnvironmentVariables((Get-Content -LiteralPath $ConfigPath -Raw)) | ConvertFrom-Json
    }

    # Parse File History settings from a Config1.xml path.
    function Get-FileHistorySetting([string]$Path) {
        $xml       = [xml](Get-Content -LiteralPath $Path -Raw)
        $root      = $xml.DataProtectionUserConfig
        $frequency = [int]$root.DPFrequency

        [pscustomobject]@{
            Status     = [string]$root.DPStatus
            Frequency  = if ($frequency -gt 0) { $frequency } else { 600 }
            Exclusions = @($xml.SelectNodes('//FolderExclude') | ForEach-Object InnerText)
            Sources    = @($xml.SelectNodes('//Folder|//UserFolder') | ForEach-Object InnerText)
        }
    }

    # Read the newest File History pass events (id 100) with decoded state codes.
    function Get-FileHistoryPassEvent {
        $events = Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-FileHistory-Core/WHC'; Id = 100 } -MaxEvents 5 -ErrorAction Stop
        @($events | ForEach-Object {
            [pscustomobject]@{ TimeUtc = $_.TimeCreated.ToUniversalTime(); State = [int]$_.Properties[0].Value }
        })
    }

    # Read the C: USN change journal window (First and Next USN) without elevation.
    function Get-UsnJournalState {
        $text = fsutil usn queryjournal C: 2>&1 | Out-String
        if ($text -notmatch 'First Usn\s*:\s*0x([0-9a-fA-F]+)' ) { return $null }
        $first = [int64]('0x' + $Matches[1])
        if ($text -notmatch 'Next Usn\s*:\s*0x([0-9a-fA-F]+)') { return $null }
        $next = [int64]('0x' + $Matches[1])

        [pscustomobject]@{ First = $first; Next = $next; WindowMB = [math]::Round(($next - $first) / 1MB, 1) }
    }

    # Find sleep, resume, shutdown, or restart events since a time.
    function Get-PowerEvent([datetime]$SinceUtc) {
        $filter = @{ LogName = 'System'; StartTime = $SinceUtc.ToLocalTime(); Id = 41, 42, 107, 506, 507, 6005, 6006, 6008 }
        @(Get-WinEvent -FilterHashtable $filter -ErrorAction SilentlyContinue)
    }

    # List repository versions of a source file saved at or after a modified time.
    function Find-FileHistoryVersion([string]$RepositoryRoot, [string]$SourcePath, [datetime]$ModifiedUtc, [hashtable]$Cache = @{}) {
        $drive  = $SourcePath.Substring(0, 1)
        $folder = Join-Path $RepositoryRoot ('Data\{0}\{1}' -f $drive, (Split-Path $SourcePath.Substring(3) -Parent))

        # Cache one directory listing per repository folder to keep audits fast.
        if (-not $Cache.ContainsKey($folder)) {
            $Cache[$folder] = if (Test-Path -LiteralPath $folder) { @(Get-ChildItem -LiteralPath $folder -File -ErrorAction SilentlyContinue) } else { @() }
        }

        $base      = [IO.Path]::GetFileNameWithoutExtension($SourcePath)
        $extension = [IO.Path]::GetExtension($SourcePath)

        # Keep versions whose pass stamp is at or after the file's last write.
        foreach ($item in $Cache[$folder]) {
            $stamp = Get-FileHistoryStamp $item.Name $base $extension
            if ($stamp -and $stamp -ge $ModifiedUtc.AddSeconds(-1)) {
                [pscustomobject]@{ Path = $item.FullName; StampUtc = $stamp }
            }
        }
    }

    # Walk files under a root, pruning exclusions, .git, and reparse-point directories.
    function Get-WalkedFile([string]$Root, [string[]]$Exclusions, [datetime]$Deadline) {
        $stack = [Collections.Generic.Stack[string]]::new()
        $stack.Push($Root)

        while ($stack.Count -gt 0) {
            if ([datetime]::UtcNow -gt $Deadline) { return }
            $directory = $stack.Pop()

            # Skip excluded folders, OneDrive content, and git internals.
            if ($Exclusions | Where-Object { Test-PathUnder $directory $_ }) { continue }
            if ($directory -like '*\OneDrive*' -or (Split-Path $directory -Leaf) -eq '.git') { continue }

            $entries = try { [IO.DirectoryInfo]::new($directory).EnumerateFileSystemInfos() } catch { @() }
            foreach ($entry in $entries) {
                if ($entry.Attributes -band [IO.FileAttributes]::Directory) {
                    if (-not ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) { $stack.Push($entry.FullName) }
                }
                else { $entry }
            }
        }
    }
    #endregion

    #region CHECKS
    # Each check returns one or more check results and reports what it could not read.

    # Run a check body, turning an exception into a Warning so failures are never silent.
    function Invoke-MonitorCheck([string]$Name, [scriptblock]$Body) {
        try { @(& $Body) }
        catch { New-CheckResult $Name 'Warning' "Could not perform this check: $($_.Exception.Message)" }
    }

    # Check service, configuration, interval, exclusions, source count, and canary coverage.
    function Test-ConfigurationState([object]$Config, [object]$Setting) {
        $service = Get-Service fhsvc -ErrorAction SilentlyContinue
        $running = $service -and $service.Status.ToString() -eq 'Running'
        New-CheckResult 'Service' $(if ($running) { 'Healthy' } else { 'Critical' }) "fhsvc status: $($service.Status)." 'Start the File History Service (fhsvc).'

        $enabled = $Setting.Status -eq 'ENABLED'
        New-CheckResult 'Protection' $(if ($enabled) { 'Healthy' } else { 'Critical' }) "DPStatus=$($Setting.Status); interval=$($Setting.Frequency) seconds." 'File History protection is not enabled. Check File History settings.'

        $diff = Compare-ExclusionSet @($Config.ExpectedExclusions) $Setting.Exclusions
        $drift = $diff.Added.Count + $diff.Removed.Count
        New-CheckResult 'Exclusions' $(if ($drift) { 'Warning' } else { 'Healthy' }) "Exclusions=$($Setting.Exclusions.Count); added=[$($diff.Added -join '; ')]; removed=[$($diff.Removed -join '; ')]." 'If the change is intended, update ExpectedExclusions in FileHistoryMonitor.json.'

        $lowSources = $Setting.Sources.Count -lt [int]$Config.MinimumSourceCount
        New-CheckResult 'SourceCount' $(if ($lowSources) { 'Warning' } else { 'Healthy' }) "Registered sources=$($Setting.Sources.Count); minimum=$($Config.MinimumSourceCount)." 'The source list may have collapsed. Wait one interval; if it persists, run wfh.'

        $covered   = $Setting.Sources | Where-Object { Test-PathUnder $Config.CanaryFolder $_ }
        $excluded  = $Setting.Exclusions | Where-Object { Test-PathUnder $Config.CanaryFolder $_ }
        $inScope   = $covered -and -not $excluded
        New-CheckResult 'CanaryScope' $(if ($inScope) { 'Healthy' } else { 'Critical' }) "Canary folder $($Config.CanaryFolder) in scope=$([bool]$inScope)." 'The canary folder must be a File History source and not excluded.'
    }

    # Check the target drive is present and has free space.
    function Test-TargetState([object]$Config) {
        $drive = Get-PSDrive -Name $Config.TargetDrive.TrimEnd(':') -PSProvider FileSystem -ErrorAction SilentlyContinue
        if (-not $drive) { return New-CheckResult 'Target' 'Critical' "Target drive $($Config.TargetDrive) is missing." 'Reconnect the File History drive.' }

        $percent = [math]::Round(100 * $drive.Free / ($drive.Free + $drive.Used), 1)
        $state   = if ($percent -lt 5) { 'Critical' } elseif ($percent -lt 10) { 'Warning' } else { 'Healthy' }
        New-CheckResult 'Target' $state "Target $($Config.TargetDrive) free=$percent%." 'Free space on the File History drive.'
    }

    # Check the repository config matches the local config on status and exclusion count.
    function Test-TargetConfigState([object]$Config, [object]$Setting) {
        $path = Join-Path $Config.RepositoryRoot 'Configuration\Config1.xml'
        if (-not (Test-Path -LiteralPath $path)) { return New-CheckResult 'TargetConfig' 'Warning' "Target config not found: $path." 'Check the File History drive.' }

        $remote = Get-FileHistorySetting $path
        $match  = $remote.Status -eq $Setting.Status -and $remote.Exclusions.Count -eq $Setting.Exclusions.Count
        New-CheckResult 'TargetConfig' $(if ($match) { 'Healthy' } else { 'Warning' }) "Target status=$($remote.Status), exclusions=$($remote.Exclusions.Count); local status=$($Setting.Status), exclusions=$($Setting.Exclusions.Count)." 'Target and local File History configs disagree.'
    }

    # Check that passes are still running (F2), allowing for sleep.
    function Test-PassCadence([object[]]$Passes, [object]$Setting, [datetime]$NowUtc) {
        $window = 2 * $Setting.Frequency + 300
        $latest = $Passes | Sort-Object TimeUtc -Descending | Select-Object -First 1
        $age    = if ($latest) { ($NowUtc - $latest.TimeUtc).TotalSeconds } else { [double]::MaxValue }
        if ($age -le $window) { return New-CheckResult 'Cadence' 'Healthy' "Latest pass event $([int]($age / 60)) minutes ago." }

        # Late passes during sleep or shutdown are expected.
        $power = Get-PowerEvent $NowUtc.AddSeconds(-($window + $Setting.Frequency))
        if ($power.Count) { return New-CheckResult 'Cadence' 'NotEvaluated' 'Passes are late, but the PC slept or restarted recently.' }

        New-CheckResult 'Cadence' 'Critical' "No File History pass event for $([int]($age / 60)) minutes (limit $([int]($window / 60)))." 'Passes are not running. Check the fhsvc service and File History settings.'
    }

    # Verify an earlier canary write reached the repository, then write a new canary.
    function Test-CanaryState([object]$Config, [object]$Setting, [object[]]$Passes, [hashtable]$State, [datetime]$NowUtc) {
        $canary = Join-Path $Config.CanaryFolder 'canary.txt'
        $grace  = Get-CanaryGraceSeconds $Setting.Frequency
        $target = Get-CanaryTarget @($State.CanaryHistory) $NowUtc $grace
        $result = $null

        # Evaluate the newest write older than the grace period.
        if ($target) {
            $written = ([datetime]$target.WrittenUtc).ToUniversalTime()
            $ids     = @($State.CanaryHistory | Where-Object { ([datetime]$_.WrittenUtc).ToUniversalTime() -ge $written } | ForEach-Object Id)
            $found   = $false
            foreach ($version in Find-FileHistoryVersion $Config.RepositoryRoot $canary $written) {
                $text = Get-Content -LiteralPath $version.Path -Raw -ErrorAction SilentlyContinue
                if ($text -and ($ids | Where-Object { $text -like "*$_*" })) { $found = $true; break }
            }

            $latest      = $Passes | Sort-Object TimeUtc -Descending | Select-Object -First 1
            $running     = $latest -and $latest.State -eq 1023 -and ($NowUtc - $latest.TimeUtc).TotalMinutes -lt 15
            $power       = (Get-PowerEvent $written).Count -gt 0
            $result      = Get-CanaryDecision $true $found $running $power
        }
        else { $result = Get-CanaryDecision $false $false $false $false }

        # Track consecutive failures; only a healthy result resets the count.
        if ($result.State -eq 'Healthy') { $State.ConsecutiveCanaryFailures = 0; $State.LastHealthyUtc = $NowUtc.ToString('o') }
        if ($result.State -eq 'Failed')  { $State.ConsecutiveCanaryFailures = [int]$State.ConsecutiveCanaryFailures + 1 }

        $failures = [int]$State.ConsecutiveCanaryFailures
        $level    = switch ($result.State) { 'Failed' { if ($failures -ge 2) { 'Critical' } else { 'Warning' } } default { $result.State } }
        $detail   = "$($result.Reason) Consecutive failures=$failures; last healthy=$($State.LastHealthyUtc)."

        # On failure, test the journal-wrap hypothesis: did the journal start move past the target write?
        $usn = Get-UsnJournalState
        if ($result.State -eq 'Failed' -and $usn -and $target -and $target.UsnNext) {
            $wrapped = $usn.First -gt [int64]$target.UsnNext
            $detail += " Journal wrapped since the target write=$wrapped (window $($usn.WindowMB) MB)."
        }
        New-CheckResult 'Canary' $level $detail 'File History is not saving files. Run wfh once.'

        # Write a fresh canary and keep only recent history.
        $id = [guid]::NewGuid().ToString()
        New-Item -ItemType Directory -Path $Config.CanaryFolder -Force | Out-Null
        Set-Content -LiteralPath $canary -Value "$id $($NowUtc.ToString('o'))" -Encoding utf8
        $State.CanaryHistory = @(@($State.CanaryHistory) + @{ Id = $id; WrittenUtc = $NowUtc.ToString('o'); UsnNext = $(if ($usn) { $usn.Next } else { $null }) } | Select-Object -Last 12)

        # Record journal growth since the previous run as informational evidence.
        $rate = if ($usn -and $State.LastUsnNext -and $State.LastUsnUtc) { [math]::Round(($usn.Next - [int64]$State.LastUsnNext) / 1MB / [math]::Max(([datetime]$NowUtc - ([datetime]$State.LastUsnUtc).ToUniversalTime()).TotalMinutes, 0.1), 2) } else { $null }
        if ($usn) { $State.LastUsnNext = $usn.Next; $State.LastUsnUtc = $NowUtc.ToString('o') }
        New-CheckResult 'ChangeJournal' 'Healthy' "C: USN journal window=$($usn.WindowMB) MB; growth since last run=$rate MB/min (info only)."
    }

    # Check that files edited 2-24 hours ago have repository versions (partial failure).
    function Test-EditedFileAudit([object]$Config, [object]$Setting, [datetime]$NowUtc) {
        $deadline = [datetime]::UtcNow.AddSeconds([int]$Config.AuditSeconds)
        $recent   = Get-PowerEvent $NowUtc.AddSeconds(-2 * $Setting.Frequency)
        if ($recent.Count) { return New-CheckResult 'EditedFiles' 'NotEvaluated' 'The PC slept or restarted recently.' }

        $cache = @{}
        $total = 0
        $missing = [Collections.Generic.List[string]]::new()
        foreach ($folder in @($Config.WatchedFolders)) {
            foreach ($file in Get-WalkedFile $folder $Setting.Exclusions $deadline) {
                $ageHours = ($NowUtc - $file.LastWriteTimeUtc).TotalHours
                if ($ageHours -lt 2 -or $ageHours -gt 24) { continue }

                $total++
                if (-not (Find-FileHistoryVersion $Config.RepositoryRoot $file.FullName $file.LastWriteTimeUtc $cache | Select-Object -First 1)) { $missing.Add($file.FullName) }
            }
        }

        $truncated = [datetime]::UtcNow -gt $deadline
        $bad       = $missing.Count -gt 10 -or ($total -gt 0 -and $missing.Count / $total -gt 0.05)
        $sample    = ($missing | Select-Object -First 3) -join '; '
        New-CheckResult 'EditedFiles' $(if ($bad) { 'Warning' } else { 'Healthy' }) "Edited files checked=$total; without a version=$($missing.Count); truncated=$truncated. $sample" 'Recently edited files are missing from File History. Run wfh once.'
    }

    # Find file symlinks and sockets in the backup scope that were not seen before.
    function Test-HazardScan([object]$Config, [object]$Setting, [hashtable]$State, [datetime]$NowUtc) {
        $deadline = [datetime]::UtcNow.AddSeconds([int]$Config.HazardScanSeconds)
        $found    = foreach ($source in $Setting.Sources) {
            foreach ($file in Get-WalkedFile $source $Setting.Exclusions $deadline) {
                if (Test-HazardFile $file) { $file.FullName }
            }
        }

        $known = @($State.KnownHazards)
        $new   = @($found | Where-Object { $_ -notin $known })
        $State.KnownHazards = @($found)
        New-CheckResult 'Hazards' $(if ($new.Count) { 'Warning' } else { 'Healthy' }) "Hazard files in scope=$(@($found).Count); new=$($new.Count). $(($new | Select-Object -First 3) -join '; ')" 'Move or exclude the listed symlink or socket paths; do not delete them from this monitor.'
    }

    # Identify a file symlink or socket by its reparse point, skipping OneDrive placeholders.
    function Test-HazardFile([IO.FileSystemInfo]$Entry) {
        if ($Entry.FullName -like '*\OneDrive*') { return $false }
        [bool]($Entry.Attributes -band [IO.FileAttributes]::ReparsePoint)
    }
    #endregion

    #region STATE, ALERTS, AND OUTPUT

    # Load persisted state, or start empty.
    function Read-MonitorState {
        if (Test-Path -LiteralPath $StatePath) { return Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json -AsHashtable }

        @{ CanaryHistory = @(); ConsecutiveCanaryFailures = 0; LastHealthyUtc = 'never'; KnownHazards = @(); Alerts = @{} }
    }

    # Persist state, the latest status, and a log line.
    function Write-MonitorOutput([hashtable]$State, [object[]]$Checks, [datetime]$NowUtc) {
        New-Item -ItemType Directory -Path $StateRoot -Force | Out-Null
        $State | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $StatePath -Encoding utf8
        [pscustomobject]@{ TimestampUtc = $NowUtc.ToString('o'); Checks = $Checks } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $StatusPath -Encoding utf8

        # Log one record per check that needs attention, named after the check, or one line when all is well.
        $time     = [DateTimeOffset]$NowUtc.ToLocalTime()
        $problems = @($Checks | Where-Object State -ne 'Healthy')
        foreach ($check in $problems) {
            $severity = if ($check.State -eq 'Critical') { 'Error' } elseif ($check.State -eq 'Warning') { 'Warning' } else { 'Information' }
            Write-CMTraceLog -Message "$($check.State): $($check.Message)" -Path $LogPath -Component $check.Name -Severity $severity -Time $time
        }
        if (-not $problems.Count) { Write-CMTraceLog -Message 'All checks healthy.' -Path $LogPath -Component 'File History' -Time $time }
    }

    # Apply alert deduplication and send one combined toast for the run.
    function Send-MonitorAlert([hashtable]$State, [object[]]$Checks, [datetime]$NowUtc, [double]$ReminderHours) {
        if (-not $State.Alerts) { $State.Alerts = @{} }
        $lines = [Collections.Generic.List[string]]::new()
        $worst = 'Warning'

        foreach ($check in $Checks) {
            $decision = Get-AlertDecision $State.Alerts[$check.Name] $check.State $NowUtc $ReminderHours
            $State.Alerts[$check.Name] = $decision.Record
            if (-not $decision.Record) { $State.Alerts.Remove($check.Name) }

            if ($decision.Action -in 'Alert', 'Remind') {
                if ($check.State -eq 'Critical') { $worst = 'Critical' }
                $lines.Add("$($check.Name): $($check.Message) $($check.Action)")
            }
            if ($decision.Action -eq 'Recover') { $lines.Add("$($check.Name) recovered.") }
        }

        if ($lines.Count -and -not $NoToast) {
            $title = if ($lines | Where-Object { $_ -notlike '*recovered.' }) { "File History: $worst" } else { 'File History: recovered' }
            Show-FileHistoryMonitorToast $title ($lines -join "`n")
        }
    }

    # Display a Windows toast, with a button that opens the log, through a hidden Windows PowerShell host.
    function Show-FileHistoryMonitorToast([string]$Title, [string]$Message) {
        # Make sure the button has a file to open, even before the first monitor run.
        if (-not (Test-Path -LiteralPath $LogPath)) { New-Item -ItemType File -Path $LogPath -Force | Out-Null }

        # Escape the text and log link, then build the toast.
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

    # Run every check, persist evidence, and alert on transitions.
    function Invoke-FileHistoryMonitorRun {
        $config  = Get-FileHistoryMonitorConfig
        $state   = Read-MonitorState
        $setting = Get-FileHistorySetting $LocalConfig
        $passes  = @(try { Get-FileHistoryPassEvent } catch { @() })
        $checks  = [Collections.Generic.List[object]]::new()

        # Each check is isolated so one unreadable source cannot hide the others.
        $checks.AddRange(@(Invoke-MonitorCheck 'Configuration' { Test-ConfigurationState $config $setting }))
        $checks.AddRange(@(Invoke-MonitorCheck 'Target'        { Test-TargetState $config }))
        $checks.AddRange(@(Invoke-MonitorCheck 'TargetConfig'  { Test-TargetConfigState $config $setting }))
        $checks.AddRange(@(Invoke-MonitorCheck 'Cadence'       { Test-PassCadence $passes $setting $NowUtc }))
        $checks.AddRange(@(Invoke-MonitorCheck 'Canary'        { Test-CanaryState $config $setting $passes $state $NowUtc }))
        $checks.AddRange(@(Invoke-MonitorCheck 'EditedFiles'   { Test-EditedFileAudit $config $setting $NowUtc }))
        if ($ScanHazards) { $checks.AddRange(@(Invoke-MonitorCheck 'Hazards' { Test-HazardScan $config $setting $state $NowUtc })) }

        Send-MonitorAlert $state $checks $NowUtc ([double]$config.ReminderHours)
        Write-MonitorOutput $state $checks $NowUtc
        $checks
    }

    # Alert if the monitor itself stopped running (F7); run by a separate task.
    function Invoke-HeartbeatCheck {
        $config = Get-FileHistoryMonitorConfig
        $last   = if (Test-Path -LiteralPath $StatusPath) { ([datetime](Get-Content -LiteralPath $StatusPath -Raw | ConvertFrom-Json).TimestampUtc).ToUniversalTime() } else { [datetime]::MinValue }
        $limit  = [int]$config.HeartbeatMaxMinutes
        $age    = ($NowUtc - $last).TotalMinutes
        if ($age -le $limit) { return }

        # Skip when the PC was asleep or off, which also stops the monitor.
        if ((Get-PowerEvent $NowUtc.AddMinutes(-($limit + 30))).Count) { return }

        # Remind at most every ReminderHours.
        $marker = Join-Path $StateRoot 'heartbeat-alert.txt'
        if ((Test-Path $marker) -and ($NowUtc - (Get-Item $marker).LastWriteTimeUtc).TotalHours -lt [double]$config.ReminderHours) { return }

        New-Item -ItemType Directory -Path $StateRoot -Force | Out-Null
        Set-Content -LiteralPath $marker -Value $NowUtc.ToString('o')
        Show-FileHistoryMonitorToast 'File History: monitor stopped' "The File History monitor has not run for $([int]$age) minutes. Check the '$TaskName' scheduled task."
    }

    # Register the monitor, heartbeat watcher, and weekly hazard scan tasks for the current user.
    function Register-FileHistoryMonitorTask {
        $exe       = (Get-Command pwsh.exe -ErrorAction Stop).Source
        $user      = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
        $settings  = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
        $frequency = (Get-FileHistorySetting $LocalConfig).Frequency / 60
        $conhost   = Join-Path $env:SystemRoot 'System32\conhost.exe'

        # Launch through a headless console host so no window ever appears.
        $argument  = "--headless `"$exe`" -NoProfile -File `"$PSCommandPath`""

        $definitions = @(
            @{ Name = $TaskName;      Arguments = $argument;                    Trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $frequency) -RandomDelay (New-TimeSpan -Seconds 60) }
            @{ Name = $HeartbeatTask; Arguments = "$argument -CheckHeartbeat";  Trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Minutes 30) }
            @{ Name = $HazardTask;    Arguments = "$argument -ScanHazards";     Trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At 3am }
        )

        # Register each task under the Custom Tasks folder, replacing earlier copies.
        foreach ($definition in $definitions) {
            $action = New-ScheduledTaskAction -Execute $conhost -Argument $definition.Arguments
            Register-ScheduledTask -TaskName $definition.Name -TaskPath $TaskPath -Action $action -Trigger $definition.Trigger -Principal $principal -Settings $settings -Force | Out-Null
        }
    }

    # Remove only this monitor's named tasks.
    function Unregister-FileHistoryMonitorTask {
        foreach ($name in $TaskName, $HeartbeatTask, $HazardTask) {
            Unregister-ScheduledTask -TaskName $name -TaskPath $TaskPath -Confirm:$false -ErrorAction SilentlyContinue
        }
    }
    #endregion
}

# Let tests load the functions without running the monitor.
if ($HelpersOnly) { . $Helpers; return }

try {
    Push-Location -Path $PSScriptRoot
    & $Main
}
finally {
    Pop-Location
}
