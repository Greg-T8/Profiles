<#
.SYNOPSIS
    Measures boot time from kernel start to a settled desktop and records which processes ran along the way.

.DESCRIPTION
    A logon task, \Custom Tasks\Analyze Boot Time, runs -Collect as soon as the
    user signs in. It samples every process while the desktop starts up and
    keeps sampling until the PC is quiet (low CPU and low I/O for a stretch of
    time) or the wait limit passes. It then saves one record per boot:

      - A timeline of milestones, each measured from kernel start: session
        manager, wininit, sign-in, user profile load, shell logon tasks,
        Explorer, the Startup Orchestrator, the maintenance controller, the
        first interactive PowerShell session (which runs the profile), and the
        moment the desktop settled.
      - The processes that used the most CPU or I/O, and the ones launched
        between sign-in and settling, each with its start offset.
      - When elevated, Windows' own boot analysis (Diagnostics-Performance
        events 100-110): total boot, main path, post boot, kernel, drivers,
        profile processing, Explorer, plus the drivers, services, and apps it
        flagged as slow.

    Maintenance and this script are left out of the "settled" measurement, so
    WinGet and npm updates that start two minutes after logon do not hide the
    moment the desktop became usable.

    Modes:
      (default)     Show the latest boot report and a trend of recent boots.
      -Collect      What the logon task runs. Add -NoWait for one immediate
                    snapshot of the current boot instead of waiting to settle.
                    A collector that starts more than -LateStartSeconds after
                    boot (default 15 minutes) cannot see the startup, so it
                    takes one snapshot and says so.
      -Register     Register the logon task (needs an elevated shell once).
      -Unregister   Remove the logon task. Saved records stay.

.CONTEXT
    Personal PowerShell profile - logon startup maintenance

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Last Modified: 2026-12-21
    Revision History:
        2026-12-21 - Write a live status file at start; skip the disk test while maintenance runs.
        2026-12-21 - Add verified event 100 fields; stop waiting when Windows no longer logs boot analysis.
        2026-12-21 - Initial version
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$Collect,
    [switch]$Register,
    [switch]$Unregister,
    [switch]$NoWait,
    [int]$Last = 10,
    [int]$SampleSeconds = 5,
    [int]$StableSeconds = 30,
    [double]$StableCpuPercent = 10,
    [double]$StableDiskPercent = 10,
    [int]$MaxWaitSeconds = 900,
    [int]$LateStartSeconds = 900,
    [switch]$HelpersOnly
)

# Keep runtime evidence outside OneDrive, next to the other maintenance state folders.
$StateRoot   = Join-Path $env:LOCALAPPDATA '_BootTimeAnalysis'
$BootsPath   = Join-Path $StateRoot 'boots'
$HistoryPath = Join-Path $StateRoot 'history.csv'
$StatusPath  = Join-Path $StateRoot 'status.json'
$TaskPath    = '\Custom Tasks\'
$TaskName    = 'Analyze Boot Time'
$KeepRecords = 60

# The maintenance controller and what it starts are left out of CPU, and disk is not judged while it runs.
$MaintenancePatterns = @('Invoke-MaintenanceController.ps1')

# Keep these processes (and everything they start) out of the settle measurement.
$ExcludePatterns = @($MaintenancePatterns) + 'Invoke-BootTimeAnalysis.ps1'

# Name script-launched processes on the timeline when their command line contains the pattern.
$ProcessMarkers = @(
    @{ Key = 'Orchestrator'; Name = 'Startup Orchestrator launched';    Pattern = 'Invoke-StartupOrchestrator.ps1' }
    @{ Key = 'Maintenance';  Name = 'Maintenance controller launched';  Pattern = 'Invoke-MaintenanceController.ps1' }
)

# A pwsh.exe without these switches is an interactive session, so it ran the profile.
$NonInteractivePattern = '(?i)\s-(noprofile|nop|file|f|command|c|encodedcommand|ec)(\s|$)'

$BootLog = 'Microsoft-Windows-Diagnostics-Performance/Operational'

$Main = {
    . $Helpers

    if ($Unregister) { Unregister-BootTimeTask; return }
    if ($Register)   { Register-BootTimeTask; return }
    if ($Collect)    { Invoke-BootCollection; return }

    Show-BootReport
}

$Helpers = {
    #region PURE LOGIC
    # Functions with no I/O so the measurement rules can be unit tested.

    # Name the boot type code reported by the Kernel-Boot provider.
    function Get-BootTypeName([int]$Code) {
        switch ($Code) {
            0       { 'Cold boot' }
            1       { 'Fast startup (hybrid boot)' }
            2       { 'Resume from hibernation' }
            default { "Unknown boot type ($Code)" }
        }
    }

    # Show a number of seconds as seconds, or minutes and seconds past a minute.
    function Format-Duration($Seconds) {
        if ($null -eq $Seconds) { return 'n/a' }

        $value = [double]$Seconds
        if ($value -ge 60) { return ('{0}m {1:00.0}s' -f [math]::Floor($value / 60), ($value % 60)) }

        '{0:N1}s' -f $value
    }

    # Turn event XML into a name-to-text map of its EventData fields.
    function ConvertTo-EventDataMap([string]$Xml) {
        $map = [ordered]@{}
        $doc = [xml]$Xml

        # Event XML uses a default namespace, so match by local name.
        foreach ($node in $doc.SelectNodes("//*[local-name()='EventData']/*[local-name()='Data']")) {
            $name = $node.GetAttribute('Name')
            if ($name) { $map[$name] = $node.InnerText }
        }

        $map
    }

    # Read one millisecond field from an event map as seconds, or $null when it is absent.
    function ConvertTo-FieldSecond([System.Collections.IDictionary]$Map, [string]$Name) {
        $value = 0.0
        if (-not $Map.Contains($Name)) { return $null }
        if (-not [double]::TryParse([string]$Map[$Name], [ref]$value)) { return $null }

        [math]::Round($value / 1000, 1)
    }

    # Summarize Windows' boot performance event (id 100) into seconds per boot phase.
    function Get-BootPerformance([System.Collections.IDictionary]$Map) {
        $startups = 0
        [void][int]::TryParse([string]$Map['BootNumStartupApps'], [ref]$startups)

        [pscustomobject][ordered]@{
            TotalBoot          = ConvertTo-FieldSecond $Map 'BootTime'
            MainPath           = ConvertTo-FieldSecond $Map 'MainPathBootTime'
            PostBoot           = ConvertTo-FieldSecond $Map 'BootPostBootTime'
            KernelInit         = ConvertTo-FieldSecond $Map 'BootKernelInitTime'
            DriverInit         = ConvertTo-FieldSecond $Map 'BootDriverInitTime'
            DevicesInit        = ConvertTo-FieldSecond $Map 'BootDevicesInitTime'
            SessionManagerInit = ConvertTo-FieldSecond $Map 'BootSmssInitTime'
            CriticalServices   = ConvertTo-FieldSecond $Map 'BootCriticalServicesInitTime'
            UserProfile        = ConvertTo-FieldSecond $Map 'BootUserProfileProcessingTime'
            MachineProfile     = ConvertTo-FieldSecond $Map 'BootMachineProfileProcessingTime'
            ExplorerInit       = ConvertTo-FieldSecond $Map 'BootExplorerInitTime'
            OsLoader           = ConvertTo-FieldSecond $Map 'OSLoaderDuration'
            PnpInit            = ConvertTo-FieldSecond $Map 'BootPNPInitDuration'
            Session0Init       = ConvertTo-FieldSecond $Map 'Session0InitDuration'
            Session1Init       = ConvertTo-FieldSecond $Map 'Session1InitDuration'
            SessionInitOther   = ConvertTo-FieldSecond $Map 'SessionInitOtherDuration'
            WinlogonStart      = ConvertTo-FieldSecond $Map 'WinLogonStartTimeMS'
            UserLogonWait      = ConvertTo-FieldSecond $Map 'UserLogonWaitDuration'
            StartupApps        = $startups
        }
    }

    # Decide whether Windows has stopped writing boot analysis events, so waiting for one is pointless.
    function Test-BootAnalysisStale([object]$LastEventUtc, [datetime]$BootStartUtc, [int]$StaleDays = 30) {
        if ($null -eq $LastEventUtc) { return $true }

        ($BootStartUtc - ([datetime]$LastEventUtc).ToUniversalTime()).TotalDays -gt $StaleDays
    }

    # Describe one item Windows flagged as slow (an app, driver, or service) from its event map.
    function Get-FlaggedItem([int]$Id, [System.Collections.IDictionary]$Map) {
        $name = if ($Map.Contains('FriendlyName') -and $Map['FriendlyName']) { $Map['FriendlyName'] } elseif ($Map.Contains('Name')) { $Map['Name'] } else { '(unnamed)' }

        [pscustomobject]@{
            EventId            = $Id
            Name               = [string]$name
            TotalSeconds       = ConvertTo-FieldSecond $Map 'TotalTime'
            DegradationSeconds = ConvertTo-FieldSecond $Map 'DegradationTime'
        }
    }

    # Test whether a process is a PowerShell host running a script, not just a process that mentions its name.
    function Test-ScriptProcess([object]$Process, [string]$ScriptName) {
        if ($Process.Name -notin 'pwsh.exe', 'powershell.exe' -or -not $Process.CommandLine) { return $false }

        $Process.CommandLine -match ('(?i)\s-f(ile)?\s+"?[^"]*' + [regex]::Escape($ScriptName))
    }

    # Return the ids of PowerShell hosts running the named scripts (and any extra root ids), plus everything they started.
    function Get-ExcludedProcessId([object[]]$Snapshot, [string[]]$Patterns, [int[]]$RootIds = @()) {
        $excluded = [Collections.Generic.HashSet[int]]::new()
        $children = @{}

        # Index children by parent so the walk below visits each process once.
        foreach ($p in $Snapshot) {
            $parent = [int]$p.ParentProcessId
            if (-not $children.ContainsKey($parent)) { $children[$parent] = [Collections.Generic.List[int]]::new() }
            $children[$parent].Add([int]$p.ProcessId)
        }

        # Start from every PowerShell host running an excluded script, plus any ids given outright.
        $queue = [Collections.Generic.Queue[int]]::new()
        foreach ($p in $Snapshot) {
            $matched = $Patterns | Where-Object { Test-ScriptProcess $p $_ }
            if ($matched -and $excluded.Add([int]$p.ProcessId)) { $queue.Enqueue([int]$p.ProcessId) }
        }
        foreach ($id in $RootIds) { if ($excluded.Add($id)) { $queue.Enqueue($id) } }

        # Walk down the tree so descendants, such as WinGet under the controller, are excluded too.
        while ($queue.Count) {
            $id = $queue.Dequeue()
            if (-not $children.ContainsKey($id)) { continue }
            foreach ($child in $children[$id]) { if ($excluded.Add($child)) { $queue.Enqueue($child) } }
        }

        , $excluded
    }

    # Merge one process snapshot into the ledger and return the CPU activity since the previous one.
    function Update-ProcessLedger([hashtable]$Ledger, [object[]]$Snapshot, [datetime]$NowUtc, [object]$PreviousUtc, [int]$Cores) {
        $skip        = Get-ExcludedProcessId $Snapshot $ExcludePatterns @($PID)
        $maintenance = Get-ExcludedProcessId $Snapshot $MaintenancePatterns
        $cpuDelta    = 0.0

        foreach ($p in $Snapshot) {
            if (-not $p.CreationDate -or [int]$p.ProcessId -eq 0) { continue }

            $key = '{0}|{1}' -f $p.ProcessId, $p.CreationDate.Ticks
            $cpu = ([double]$p.KernelModeTime + [double]$p.UserModeTime) / 1e7
            $io  = [double]$p.ReadTransferCount + [double]$p.WriteTransferCount

            # A process seen for the first time starts at zero, so its first delta is its whole cost so far.
            $entry = $Ledger[$key]
            if (-not $entry) {
                $entry = [pscustomobject]@{
                    ProcessId = [int]$p.ProcessId; ParentProcessId = [int]$p.ParentProcessId; Name = [string]$p.Name
                    Start = $p.CreationDate.ToUniversalTime(); CommandLine = [string]$p.CommandLine
                    CpuSeconds = 0.0; IoBytes = 0.0; Excluded = $false; Label = [string]$p.Name
                }
                $Ledger[$key] = $entry
            }
            if ($skip.Contains([int]$p.ProcessId)) { $entry.Excluded = $true }

            # Count only boot activity: skip excluded trees and the WMI host that answers our own queries.
            if (-not $entry.Excluded -and $p.Name -ne 'WmiPrvSE.exe') { $cpuDelta += $cpu - $entry.CpuSeconds }

            $entry.CpuSeconds = $cpu
            $entry.IoBytes    = $io
        }

        # The first snapshot has nothing to compare with.
        if ($null -eq $PreviousUtc) { return $null }

        $seconds = [math]::Max(([datetime]$NowUtc - [datetime]$PreviousUtc).TotalSeconds, 0.1)
        [pscustomobject]@{
            DurationSeconds    = [math]::Round($seconds, 2)
            CpuPercent         = [math]::Round(100 * $cpuDelta / ($seconds * [math]::Max($Cores, 1)), 2)
            MaintenanceRunning = [bool]$maintenance.Count
        }
    }

    # Turn two raw physical-disk counter readings into how busy the disk was and how much it moved.
    function Get-DiskActivity([object]$Previous, [object]$Current) {
        $ticks = $Current.TimestampTicks - $Previous.TimestampTicks
        if ($ticks -le 0) { return [pscustomobject]@{ BusyPercent = 0.0; MBPerSecond = 0.0 } }

        $idle = 100 * ($Current.IdleTicks - $Previous.IdleTicks) / $ticks
        [pscustomobject]@{
            BusyPercent = [math]::Round([math]::Min([math]::Max(100 - $idle, 0), 100), 2)
            MBPerSecond = [math]::Round(($Current.Bytes - $Previous.Bytes) / 1MB / ($ticks / 1e7), 2)
        }
    }

    # Find when the desktop settled: the start of the first quiet stretch that lasts long enough.
    function Find-SettledOffset([object[]]$Samples, [double]$MaxCpu, [double]$MaxDisk, [double]$StableSeconds) {
        $runStart = $null

        foreach ($sample in $Samples) {
            # Disk busy is system-wide and cannot be split by process, so skip it while maintenance runs.
            $diskQuiet = $sample.MaintenanceRunning -or $sample.DiskBusyPercent -le $MaxDisk
            $quiet     = $sample.CpuPercent -le $MaxCpu -and $diskQuiet

            # Any busy sample ends the quiet stretch.
            if (-not $quiet) { $runStart = $null; continue }

            if ($null -eq $runStart) { $runStart = $sample.OffsetSeconds - $sample.DurationSeconds }
            if ($sample.OffsetSeconds - $runStart -ge $StableSeconds) { return [math]::Round($runStart, 1) }
        }

        $null
    }

    # Build one timeline milestone, or nothing when the time is unknown.
    function New-Milestone([string]$Key, [string]$Name, [object]$TimeUtc, [datetime]$BootStartUtc, [string]$Source) {
        if ($null -eq $TimeUtc) { return }

        $utc = ([datetime]$TimeUtc).ToUniversalTime()
        [pscustomobject]@{
            Key           = $Key
            Name          = $Name
            TimeUtc       = $utc.ToString('o')
            OffsetSeconds = [math]::Round(($utc - $BootStartUtc).TotalSeconds, 1)
            Source        = $Source
        }
    }

    # Order milestones by time and add the gap from the one before each.
    function Get-PhaseTable([object[]]$Milestones) {
        $previous = 0.0

        foreach ($m in @($Milestones | Where-Object { $_ } | Sort-Object OffsetSeconds)) {
            [pscustomobject]@{
                Key           = $m.Key
                Name          = $m.Name
                OffsetSeconds = $m.OffsetSeconds
                StepSeconds   = [math]::Round($m.OffsetSeconds - $previous, 1)
                Source        = $m.Source
            }
            $previous = $m.OffsetSeconds
        }
    }

    # Find the earliest ledger process that satisfies a test.
    function Get-FirstProcess([object[]]$Entries, [scriptblock]$Predicate) {
        $Entries |
            Where-Object -FilterScript $Predicate |
            Sort-Object Start |
            Select-Object -First 1
    }

    # Group service names by the process that hosts them.
    function Get-ServiceMap([object[]]$Services) {
        $map = @{}

        foreach ($service in $Services) {
            if ([int]$service.ProcessId -le 0) { continue }
            if (-not $map.ContainsKey([int]$service.ProcessId)) { $map[[int]$service.ProcessId] = [Collections.Generic.List[string]]::new() }
            $map[[int]$service.ProcessId].Add([string]$service.Name)
        }

        $map
    }

    # Label a shared service host with the services it runs, since "svchost.exe" alone says nothing.
    function Get-ProcessLabel([string]$Name, [int]$ProcessId, [hashtable]$ServiceMap) {
        if ($Name -ne 'svchost.exe' -or -not $ServiceMap.ContainsKey($ProcessId)) { return $Name }

        $names = @($ServiceMap[$ProcessId])
        $shown = ($names | Select-Object -First 3) -join ', '
        if ($names.Count -gt 3) { $shown += ", +$($names.Count - 3)" }

        "$Name [$shown]"
    }

    # Build one report row for a process.
    function New-ProcessRow([object]$Entry, [datetime]$BootStartUtc, [hashtable]$ByProcessId) {
        $parent = $ByProcessId[$Entry.ParentProcessId]

        [pscustomobject]@{
            Process      = $Entry.Label
            ProcessId    = $Entry.ProcessId
            StartSeconds = [math]::Round(($Entry.Start - $BootStartUtc).TotalSeconds, 1)
            CpuSeconds   = [math]::Round($Entry.CpuSeconds, 1)
            IoMB         = [math]::Round($Entry.IoBytes / 1MB, 1)
            Parent       = if ($parent) { $parent.Name } else { '?' }
        }
    }

    # Pick the heaviest and the startup-window processes from the ledger.
    function Get-ProcessReport([object[]]$Entries, [datetime]$BootStartUtc, [object]$SignInOffset) {
        $counted    = @($Entries | Where-Object { -not $_.Excluded })
        $byId       = @{}
        foreach ($entry in $Entries) { $byId[$entry.ProcessId] = $entry }
        $windowFrom = if ($null -ne $SignInOffset) { [double]$SignInOffset } else { 0.0 }

        # Rank by cumulative cost since each process started.
        $topCpu = $counted | Sort-Object CpuSeconds -Descending | Select-Object -First 20
        $topIo  = $counted | Sort-Object IoBytes -Descending | Select-Object -First 10

        # List what launched after sign-in and did real work, in launch order.
        $window = $counted |
            Where-Object { ($_.Start - $BootStartUtc).TotalSeconds -ge $windowFrom -and ($_.CpuSeconds -ge 0.5 -or $_.IoBytes -ge 10MB) } |
            Sort-Object Start |
            Select-Object -First 40

        [pscustomobject]@{
            TopCpu        = @($topCpu | ForEach-Object { New-ProcessRow $_ $BootStartUtc $byId })
            TopIo         = @($topIo | ForEach-Object { New-ProcessRow $_ $BootStartUtc $byId })
            StartupWindow = @($window | ForEach-Object { New-ProcessRow $_ $BootStartUtc $byId })
        }
    }

    # Flatten a boot record into one row of the history trend.
    function Get-HistoryRow([object]$Record) {
        $at = { param($key) ($Record.Timeline | Where-Object Key -eq $key | Select-Object -First 1).OffsetSeconds }

        [pscustomobject][ordered]@{
            BootStart    = $Record.BootStartLocal
            BootType     = $Record.BootType
            SignedIn     = & $at 'SignIn'
            Explorer     = & $at 'Explorer'
            Settled      = $Record.SettledOffsetSeconds
            WindowsBoot  = $Record.Windows.Summary.TotalBoot
            MainPath     = $Record.Windows.Summary.MainPath
            PostBoot     = $Record.Windows.Summary.PostBoot
            Complete     = [bool]($null -ne $Record.SettledOffsetSeconds -and -not $Record.Late)
        }
    }

    # Turn rows into aligned text lines.
    function ConvertTo-TableLine([object[]]$Rows) {
        if (-not $Rows.Count) { return @('  (none)') }

        $text = $Rows | Format-Table -AutoSize | Out-String -Width 200
        @($text.TrimEnd() -split "\r?\n")
    }

    # Describe an unfinished or failed collection, or return nothing when the last one completed.
    function Format-CollectionStatus([object]$Status, [datetime]$NowUtc) {
        if (-not $Status -or $Status.State -eq 'Complete') { return }

        $age  = ($NowUtc - ([datetime]$Status.UpdatedUtc).ToUniversalTime()).TotalSeconds
        $text = "Collection $($Status.State) (updated $(Format-Duration $age) ago)"

        # Add what is known in each state.
        if ($Status.State -eq 'Sampling') {
            $note  = if ($Status.MaintenanceRunning) { ', maintenance running so disk is not judged' } else { '' }
            $text += ": CPU $($Status.CpuPercent)%, disk $($Status.DiskBusyPercent)% busy$note; $($Status.SampleCount) samples so far"
        }
        if ($Status.State -eq 'Failed') { $text += ": $($Status.Error)" }

        # A run that stopped updating usually means the task died or the PC shut down.
        if ($age -gt 300 -and $Status.State -in 'Starting', 'Sampling', 'WaitingForWindows') { $text += '. No update for over 5 minutes; the task may have stopped.' }

        $text
    }

    # Build the readable report for one boot record.
    function Format-BootReport([object]$Record) {
        $lines = [Collections.Generic.List[string]]::new()
        $fast  = if ($Record.FastStartupEnabled) { 'on' } else { 'off' }
        $lines.Add("Boot started $($Record.BootStartLocal) - $($Record.BootType); Fast Startup $fast; collected $(if ($Record.Elevated) { 'elevated' } else { 'without elevation' })")

        # State the headline result first: how long until the desktop settled.
        if ($Record.Late) {
            $lines.Add("Settled: not measured - the collector started $(Format-Duration $Record.CollectorStartSeconds) after boot, too late to see the startup.")
        }
        elseif ($Record.Snapshot) {
            $lines.Add('Settled: not measured - this record is a single snapshot taken with -NoWait.')
        }
        elseif ($null -ne $Record.SettledOffsetSeconds) {
            $lines.Add("Settled: $(Format-Duration $Record.SettledOffsetSeconds) after kernel start (CPU <= $($Record.Criteria.CpuPercent)% and disk busy <= $($Record.Criteria.DiskPercent)% for $($Record.Criteria.StableSeconds)s; maintenance and this script excluded from CPU, and disk not judged while maintenance ran).")
        }
        else {
            $lines.Add("Settled: not reached within the wait limit ($(Format-Duration $Record.Criteria.MaxWaitSeconds)); the PC kept working above the quiet thresholds.")
        }

        # Show the milestone timeline with the gap before each step.
        $lines.Add('')
        $lines.Add('Timeline (seconds from kernel start)')
        $steps = $Record.Timeline | ForEach-Object { [pscustomobject]@{ 'At (s)' = $_.OffsetSeconds; 'Step (s)' = $_.StepSeconds; Milestone = $_.Name; Source = $_.Source } }
        $lines.AddRange([string[]](ConvertTo-TableLine @($steps)))

        # Add Windows' own phase breakdown when it was readable.
        $lines.Add('')
        $lines.Add("Windows boot analysis (Diagnostics-Performance event 100)")
        if ($Record.Windows) {
            $summary = $Record.Windows.Summary
            $rows    = $summary.PSObject.Properties | ForEach-Object { [pscustomobject]@{ Phase = $_.Name; Value = $_.Value } }
            $lines.AddRange([string[]](ConvertTo-TableLine @($rows)))

            $lines.Add('')
            $lines.Add("Windows flagged as slow ($(@($Record.Windows.Flagged).Count))")
            $lines.AddRange([string[]](ConvertTo-TableLine @($Record.Windows.Flagged)))
        }
        else { $lines.Add("  $($Record.WindowsNote)") }

        # List the heaviest processes and what started during the logon window.
        $lines.Add('')
        $lines.Add('Top processes by CPU time since they started')
        $lines.AddRange([string[]](ConvertTo-TableLine @($Record.Processes.TopCpu)))
        $lines.Add('')
        $lines.Add('Top processes by I/O transfer since they started (counts cached, pipe, and network I/O, so it is not disk load)')
        $lines.AddRange([string[]](ConvertTo-TableLine @($Record.Processes.TopIo)))
        $lines.Add('')
        $lines.Add('Launched after sign-in with real work (CPU >= 0.5s or I/O >= 10 MB), in launch order')
        $lines.AddRange([string[]](ConvertTo-TableLine @($Record.Processes.StartupWindow)))

        # Record what this measurement cannot see.
        $lines.Add('')
        foreach ($note in @($Record.Notes)) { $lines.Add("Note: $note") }

        @($lines)
    }
    #endregion

    #region DISCOVERY
    # Read-only functions that gather boot evidence from the PC.

    # Test whether the current process is elevated.
    function Test-Elevation {
        $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
        $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }

    # Read when this boot started, what kind of boot it was, and whether Fast Startup is on.
    function Get-BootInfo {
        $started = Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-General'; Id = 12 } -MaxEvents 1 -ErrorAction SilentlyContinue
        $startUtc = if ($started) { $started.TimeCreated.ToUniversalTime() } else { (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime() }

        # The Kernel-Boot event written at this boot says cold, fast startup, or hibernate resume.
        $typeEvent = Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Boot'; Id = 27 } -MaxEvents 1 -ErrorAction SilentlyContinue
        $code      = if ($typeEvent -and $typeEvent.Message -match '0x([0-9a-fA-F]+)') { [Convert]::ToInt32($Matches[1], 16) } else { -1 }
        $power     = Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power' -ErrorAction SilentlyContinue

        [pscustomobject]@{
            StartUtc    = $startUtc
            TypeName    = if ($code -ge 0) { Get-BootTypeName $code } else { 'Unknown boot type' }
            FastStartup = [bool]$power.HiberbootEnabled
        }
    }

    # Find the first event in a log, after a time, whose message matches a pattern.
    function Get-FirstLogEvent([string]$LogName, [int[]]$Id, [datetime]$SinceUtc, [string]$Pattern) {
        $filter = @{ LogName = $LogName; Id = $Id; StartTime = $SinceUtc.ToLocalTime() }

        Get-WinEvent -FilterHashtable $filter -ErrorAction SilentlyContinue |
            Where-Object { -not $Pattern -or $_.Message -match $Pattern } |
            Sort-Object TimeCreated |
            Select-Object -First 1
    }

    # Take one snapshot of every process: identity, command line, CPU time, and I/O bytes.
    function Get-ProcessSnapshot {
        $properties = 'ProcessId', 'ParentProcessId', 'Name', 'CreationDate', 'KernelModeTime', 'UserModeTime', 'ReadTransferCount', 'WriteTransferCount', 'CommandLine'
        @(Get-CimInstance Win32_Process -Property $properties)
    }

    # Read the raw physical-disk counters (all disks combined); these need no elevation.
    function Get-DiskCounter {
        $disk = Get-CimInstance Win32_PerfRawData_PerfDisk_PhysicalDisk -Filter "Name='_Total'" -ErrorAction SilentlyContinue
        if (-not $disk) { return $null }

        [pscustomobject]@{ TimestampTicks = [double]$disk.Timestamp_Sys100NS; IdleTicks = [double]$disk.PercentIdleTime; Bytes = [double]$disk.DiskBytesPersec }
    }

    # Read Windows' boot performance events for this boot, or nothing when none are logged yet.
    function Get-WindowsBootData([datetime]$SinceUtc) {
        $filter = @{ LogName = $BootLog; Id = 100..110; StartTime = $SinceUtc.ToLocalTime() }

        try { $events = @(Get-WinEvent -FilterHashtable $filter -ErrorAction Stop) }
        catch {
            # An empty log is not an error; anything else (such as access denied) is.
            if ($_.Exception.Message -match 'No events were found') { return $null }
            throw
        }

        $boot = $events | Where-Object Id -eq 100 | Sort-Object TimeCreated | Select-Object -First 1
        if (-not $boot) { return $null }

        # Keep the raw fields so nothing is lost if a field name differs on another Windows build.
        $map     = ConvertTo-EventDataMap $boot.ToXml()
        $flagged = foreach ($item in ($events | Where-Object Id -ne 100)) { Get-FlaggedItem $item.Id (ConvertTo-EventDataMap $item.ToXml()) }

        [pscustomobject]@{ Summary = Get-BootPerformance $map; Flagged = @($flagged | Sort-Object DegradationSeconds -Descending); Raw = $map }
    }
    #endregion

    #region RECORDING

    # Sample processes until the desktop settles, the wait limit passes, or one snapshot is enough.
    function Invoke-BootSampling([datetime]$BootStartUtc, [bool]$SingleSnapshot) {
        $ledger   = @{}
        $samples  = [Collections.Generic.List[object]]::new()
        $cores    = [Environment]::ProcessorCount
        $deadline = [datetime]::UtcNow.AddSeconds($MaxWaitSeconds)
        $previous = $null
        $disk     = $null
        $settled  = $null

        while ($true) {
            $snapshot    = Get-ProcessSnapshot
            $diskCounter = Get-DiskCounter
            $now         = [datetime]::UtcNow
            $activity    = Update-ProcessLedger $ledger $snapshot $now $previous $cores
            $diskNow     = if ($disk -and $diskCounter) { Get-DiskActivity $disk $diskCounter } else { $null }

            # Store each interval so the thresholds can be re-judged later from the record.
            if ($activity) {
                $sample = [pscustomobject]@{
                    OffsetSeconds      = [math]::Round(($now - $BootStartUtc).TotalSeconds, 1)
                    DurationSeconds    = $activity.DurationSeconds
                    CpuPercent         = $activity.CpuPercent
                    DiskBusyPercent    = $diskNow.BusyPercent
                    DiskMBPerSecond    = $diskNow.MBPerSecond
                    MaintenanceRunning = $activity.MaintenanceRunning
                }
                $samples.Add($sample)
                Write-CollectionStatus 'Sampling' @{ SampleCount = $samples.Count; OffsetSeconds = $sample.OffsetSeconds; CpuPercent = $sample.CpuPercent; DiskBusyPercent = $sample.DiskBusyPercent; MaintenanceRunning = $sample.MaintenanceRunning }
                $settled = Find-SettledOffset @($samples) $StableCpuPercent $StableDiskPercent $StableSeconds
            }

            if ($SingleSnapshot -or $null -ne $settled -or $now -ge $deadline) { break }

            # Wait out the rest of the interval; the snapshot itself takes a moment.
            $wait = $SampleSeconds - ([datetime]::UtcNow - $now).TotalSeconds
            if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]($wait * 1000)) }
            $previous = $now
            $disk     = $diskCounter
        }

        [pscustomobject]@{ Ledger = $ledger; Samples = @($samples); SettledOffset = $settled }
    }

    # Build the timeline from process start times and the logon event logs.
    function Get-BootMilestone([datetime]$BootStartUtc, [object[]]$Entries, [datetime]$CollectorStartUtc, [object]$SettledOffset) {
        $milestones = [Collections.Generic.List[object]]::new()
        $add        = { param($m) if ($m) { $milestones.Add($m) } }

        & $add (New-Milestone 'Kernel' 'Kernel started' $BootStartUtc $BootStartUtc 'System log')

        # Early boot stages show up as processes the Session Manager and wininit create.
        $smss     = Get-FirstProcess $Entries { $_.Name -eq 'smss.exe' }
        $wininit  = Get-FirstProcess $Entries { $_.Name -eq 'wininit.exe' }
        $explorer = Get-FirstProcess $Entries { $_.Name -eq 'explorer.exe' }
        & $add (New-Milestone 'Smss' 'Session Manager (smss.exe) started' $smss.Start $BootStartUtc 'Process start')
        & $add (New-Milestone 'Wininit' 'Wininit started (services and logon screen follow)' $wininit.Start $BootStartUtc 'Process start')

        # Sign-in, profile load, and shell logon tasks are logged by the logon components.
        $profileLog = 'Microsoft-Windows-User Profile Service/Operational'
        $signIn     = Get-FirstLogEvent $profileLog 1 $BootStartUtc 'session [1-9]'
        & $add (New-Milestone 'SignIn' 'Signed in (profile load begins)' $signIn.TimeCreated $BootStartUtc 'User Profile Service log')

        if ($signIn) {
            $loaded = Get-FirstLogEvent $profileLog 2 $signIn.TimeCreated.ToUniversalTime() 'session [1-9]'
            & $add (New-Milestone 'ProfileLoaded' 'User profile loaded' $loaded.TimeCreated $BootStartUtc 'User Profile Service log')
        }

        $shell = Get-FirstLogEvent 'Microsoft-Windows-Shell-Core/Operational' 62171 $BootStartUtc "'AllLogonTasks' finished"
        & $add (New-Milestone 'ShellTasks' 'Shell logon tasks finished' $shell.TimeCreated $BootStartUtc 'Shell-Core log')
        & $add (New-Milestone 'Explorer' 'Explorer started (desktop appears)' $explorer.Start $BootStartUtc 'Process start')

        # Mark when this repository's logon scripts and the first profile-running terminal began.
        foreach ($marker in $ProcessMarkers) {
            $pattern = $marker.Pattern
            $found   = Get-FirstProcess $Entries { Test-ScriptProcess $_ $pattern }
            & $add (New-Milestone $marker.Key $marker.Name $found.Start $BootStartUtc 'Process start')
        }
        $interactive = Get-FirstProcess $Entries { $_.Name -eq 'pwsh.exe' -and $_.CommandLine -and -not $_.Excluded -and $_.CommandLine -notmatch $NonInteractivePattern }
        & $add (New-Milestone 'Profile' 'First interactive PowerShell started (profile runs)' $interactive.Start $BootStartUtc 'Process start')

        & $add (New-Milestone 'Collector' 'Boot analysis started sampling' $CollectorStartUtc $BootStartUtc 'This script')
        if ($null -ne $SettledOffset) { & $add (New-Milestone 'Settled' 'Desktop settled (quiet CPU and I/O)' $BootStartUtc.AddSeconds([double]$SettledOffset) $BootStartUtc 'Sampling') }

        @(Get-PhaseTable @($milestones))
    }

    # Assemble the saved record for this boot.
    function New-BootRecord([object]$Boot, [object]$Sampling, [datetime]$CollectorStartUtc, [bool]$Late, [object]$Windows, [string]$WindowsNote) {
        $entries   = @($Sampling.Ledger.Values)
        $timeline  = Get-BootMilestone $Boot.StartUtc $entries $CollectorStartUtc $Sampling.SettledOffset
        $signIn    = $timeline | Where-Object Key -eq 'SignIn' | Select-Object -First 1
        $serviceMap = Get-ServiceMap @(Get-CimInstance Win32_Service -Property Name, ProcessId -ErrorAction SilentlyContinue)

        # Label shared service hosts before ranking so the report names the services behind them.
        foreach ($entry in $entries) { $entry.Label = Get-ProcessLabel $entry.Name $entry.ProcessId $serviceMap }
        $processes = Get-ProcessReport $entries $Boot.StartUtc $signIn.OffsetSeconds

        $notes = [Collections.Generic.List[string]]::new()
        $notes.Add('Processes that start and exit between samples are not captured; use a Windows Performance Recorder boot trace for a full trace.')
        $notes.Add('Firmware time before the kernel starts is not measured.')
        if ($Boot.FastStartup) { $notes.Add('Fast Startup is on: a shutdown and power-on is a hybrid boot, so its kernel phases are shorter than a restart.') }
        if (-not $Windows -and $WindowsNote) { $notes.Add($WindowsNote) }

        [pscustomobject][ordered]@{
            Version               = 1
            BootStartUtc          = $Boot.StartUtc.ToString('o')
            BootStartLocal        = $Boot.StartUtc.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss')
            BootType              = $Boot.TypeName
            FastStartupEnabled    = $Boot.FastStartup
            Elevated              = Test-Elevation
            Late                  = $Late
            Snapshot              = [bool]($NoWait -and -not $Late)
            CollectorStartSeconds = [math]::Round(($CollectorStartUtc - $Boot.StartUtc).TotalSeconds, 1)
            SettledOffsetSeconds  = $Sampling.SettledOffset
            Criteria              = [ordered]@{ CpuPercent = $StableCpuPercent; DiskPercent = $StableDiskPercent; StableSeconds = $StableSeconds; MaxWaitSeconds = $MaxWaitSeconds; SampleSeconds = $SampleSeconds }
            Timeline              = $timeline
            Windows               = $Windows
            WindowsNote           = $WindowsNote
            Processes             = $processes
            Samples               = $Sampling.Samples
            Notes                 = @($notes)
        }
    }

    # Save the record, its text report, and the history row; then drop the oldest records.
    function Save-BootRecord([object]$Record) {
        $stem = 'boot-' + ([datetime]$Record.BootStartLocal).ToString('yyyyMMdd-HHmmss')
        New-Item -ItemType Directory -Path $BootsPath -Force | Out-Null

        $Record | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $BootsPath "$stem.json") -Encoding utf8
        Format-BootReport $Record | Set-Content -LiteralPath (Join-Path $BootsPath "$stem.txt") -Encoding utf8

        # Replace this boot's history row so a rewritten record never duplicates it.
        $row  = Get-HistoryRow $Record
        $rows = @(if (Test-Path -LiteralPath $HistoryPath) { Import-Csv -LiteralPath $HistoryPath | Where-Object BootStart -ne $row.BootStart })
        @($rows) + $row | Select-Object -Last 200 | Export-Csv -LiteralPath $HistoryPath -Encoding utf8

        # Keep only the newest records.
        foreach ($extension in 'json', 'txt') {
            Get-ChildItem -LiteralPath $BootsPath -Filter "boot-*.$extension" |
                Sort-Object Name -Descending |
                Select-Object -Skip $KeepRecords |
                Remove-Item -ErrorAction SilentlyContinue
        }
    }

    # Write a small status file so a run in progress is visible before any boot record exists.
    function Write-CollectionStatus([string]$State, [hashtable]$Detail = @{}) {
        New-Item -ItemType Directory -Path $StateRoot -Force | Out-Null

        $status = [ordered]@{ State = $State; UpdatedUtc = [datetime]::UtcNow.ToString('o'); ProcessId = $PID; Elevated = (Test-Elevation) }
        foreach ($key in $Detail.Keys) { $status[$key] = $Detail[$key] }

        $status | ConvertTo-Json | Set-Content -LiteralPath $StatusPath -Encoding utf8
    }

    # Read Windows' event 100 once, returning the data and a note explaining its absence.
    function Read-WindowsBootData([datetime]$SinceUtc) {
        if (-not (Test-Elevation)) { return [pscustomobject]@{ Data = $null; Note = 'Windows boot analysis (event 100) needs an elevated shell; the logon task runs elevated.' } }

        $stale = $false

        try {
            $data = Get-WindowsBootData $SinceUtc
            $note = ''

            # No event yet: either Windows is still analyzing this boot, or it stopped writing them long ago.
            if (-not $data) {
                $last  = Get-WinEvent -FilterHashtable @{ LogName = $BootLog; Id = 100 } -MaxEvents 1 -ErrorAction SilentlyContinue
                $stale = Test-BootAnalysisStale $(if ($last) { $last.TimeCreated.ToUniversalTime() } else { $null }) $SinceUtc

                # Say which case applies so the report explains the empty section.
                if ($stale -and $last) { $note = "Windows has not logged a boot analysis (event 100) since $($last.TimeCreated.ToString('yyyy-MM-dd')), so none will appear for this boot." }
                elseif ($stale)        { $note = 'Windows has never logged a boot analysis (event 100) on this PC.' }
                else                   { $note = 'Windows has not logged its boot analysis (event 100) yet.' }
            }
        }
        catch { $data = $null; $note = "Windows boot analysis could not be read: $($_.Exception.Message)" }

        [pscustomobject]@{ Data = $data; Note = $note; Stale = $stale }
    }
    #endregion

    #region ORCHESTRATION

    # Measure this boot: sample until settled, save the record, then wait for Windows' own analysis.
    function Invoke-BootCollection {
        $collectorStart = [datetime]::UtcNow
        $boot           = Get-BootInfo
        $late           = ($collectorStart - $boot.StartUtc).TotalSeconds -gt $LateStartSeconds
        $single         = [bool]($NoWait -or $late)

        # Show a run in progress right away; the first record only exists once the desktop settles.
        Write-CollectionStatus 'Starting' @{ BootStartLocal = $boot.StartUtc.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss'); Late = $late; SingleSnapshot = $single }

        try {
            # Sample the startup until the PC is quiet; a late start can only take one snapshot.
            $sampling = Invoke-BootSampling $boot.StartUtc $single
            $windows  = Read-WindowsBootData $boot.StartUtc
            $record   = New-BootRecord $boot $sampling $collectorStart $late $windows.Data $windows.Note
            Save-BootRecord $record

            # Windows logs its own analysis a few minutes after boot, so poll for it and rewrite the record.
            $deadline = $collectorStart.AddSeconds($MaxWaitSeconds)
            $polling  = -not $single -and -not $windows.Data -and -not $windows.Stale -and (Test-Elevation)
            if ($polling) { Write-CollectionStatus 'WaitingForWindows' @{ RecordSaved = $true; SettledOffsetSeconds = $sampling.SettledOffset } }

            while ($polling -and -not $windows.Data -and [datetime]::UtcNow -lt $deadline) {
                Start-Sleep -Seconds 15
                $windows = Read-WindowsBootData $boot.StartUtc
                if ($windows.Data) { Save-BootRecord (New-BootRecord $boot $sampling $collectorStart $late $windows.Data $windows.Note) }
            }

            Write-CollectionStatus 'Complete' @{ BootStartLocal = $record.BootStartLocal; SettledOffsetSeconds = $sampling.SettledOffset; WindowsAnalysis = [bool]$windows.Data }
        }
        catch {
            # Leave the reason where Show-BootReport can find it, then fail the task as before.
            Write-CollectionStatus 'Failed' @{ Error = $_.Exception.Message }
            throw
        }

        Write-Host "Saved boot record for $($record.BootStartLocal) to $BootsPath"
    }

    # Print the latest boot report and a trend of recent boots.
    function Show-BootReport {
        # A collection still running (or failed) is shown first, since its record may not exist yet.
        $status = if (Test-Path -LiteralPath $StatusPath) { Get-Content -LiteralPath $StatusPath -Raw | ConvertFrom-Json } else { $null }
        $busy   = Format-CollectionStatus $status ([datetime]::UtcNow)
        if ($busy) { Write-Host $busy -ForegroundColor Yellow }

        $latest = Get-ChildItem -LiteralPath $BootsPath -Filter 'boot-*.txt' -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -Last 1
        if (-not $latest) { Write-Host "No finished boot record yet in $BootsPath. Run with -Collect, or register the logon task with -Register."; return }

        Write-Host "`n$($latest.Name)" -ForegroundColor Cyan
        Get-Content -LiteralPath $latest.FullName | Out-Host

        if (Test-Path -LiteralPath $HistoryPath) {
            Write-Host "`nRecent boots (seconds from kernel start)" -ForegroundColor Cyan
            Import-Csv -LiteralPath $HistoryPath | Select-Object -Last $Last | Format-Table -AutoSize | Out-Host
        }
    }

    # Register the logon task: elevated so Windows' boot analysis is readable, with no UAC prompt at logon.
    function Register-BootTimeTask {
        [CmdletBinding(SupportsShouldProcess)]
        param()

        if (-not (Test-Elevation)) { throw "Registering a highest-privilege task needs an elevated shell. Run: sudo pwsh -File `"$PSCommandPath`" -Register" }

        $exe       = (Get-Command pwsh.exe -ErrorAction Stop).Source
        $user      = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $conhost   = Join-Path $env:SystemRoot 'System32\conhost.exe'
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
        $trigger   = New-ScheduledTaskTrigger -AtLogOn -User $user
        $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 45)

        # Launch through a headless console host so no window appears.
        $action = New-ScheduledTaskAction -Execute $conhost -Argument "--headless `"$exe`" -NoProfile -File `"$PSCommandPath`" -Collect"
        if (-not $PSCmdlet.ShouldProcess("$TaskPath$TaskName", 'Register logon task')) { return }

        Register-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null

        $task = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction Stop
        if ($task.Principal.RunLevel -ne 'Highest') { throw "Task was not registered with highest privileges: $TaskPath$TaskName" }
        Write-Host "Registered $TaskPath$TaskName (at logon, highest privileges, no window)."
    }

    # Remove the logon task; saved records stay.
    function Unregister-BootTimeTask {
        [CmdletBinding(SupportsShouldProcess)]
        param()

        if ($PSCmdlet.ShouldProcess("$TaskPath$TaskName", 'Unregister logon task')) {
            Unregister-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
        }
    }
    #endregion
}

# Let tests load the functions without running anything.
if ($HelpersOnly) { . $Helpers; return }

try {
    Push-Location -Path $PSScriptRoot
    & $Main
}
finally {
    Pop-Location
}
