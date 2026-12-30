<#
.SYNOPSIS
    Tracks what starts by itself on this PC and how much memory and processor time it uses.

.DESCRIPTION
    Each collection scans every autostart location with Autoruns (autorunsc),
    compares the result with the previous scan, and logs every difference.
    Then it measures the running programs and credits each one to the startup
    item that started it.

    A toast appears only for items that run by themselves (sign-in apps,
    services, drivers, scheduled tasks, and Store app startup tasks) when one
    is new, re-enabled, or points to a different program, and when a startup
    program uses much more memory than usual. Items that ship with Windows,
    other Autoruns categories, removals, and version updates are only logged.

    Modes:
      (none)        Show the current impact and the latest logged changes. Saves nothing.
      -Collect      Scan, compare, measure, save, and notify. The task runs this.
      -Register     Create the sign-in task (needs an elevated shell).
      -Unregister   Remove the task. Saved records stay.

.CONTEXT
    Personal PowerShell profile - startup item monitoring

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Last Modified: 2026-12-30
    Revision History:
        2026-12-30 - Name each change and memory alert in the log, and label the memory figure.
        2026-12-28 - Write the log in CMTrace format so CMTrace Open shows it in columns.
        2026-12-28 - Add an Open alert log button to every toast.
        2026-12-25 - Initial version
#>

[CmdletBinding()]
param(
    [switch]$Collect,
    [switch]$Register,
    [switch]$Unregister,
    [switch]$NoToast,
    [switch]$HelpersOnly
)

# Keep runtime evidence outside OneDrive; keep the editable settings next to the script.
$StateRoot    = Join-Path $env:LOCALAPPDATA '_StartupMonitor'
$ConfigPath   = Join-Path $PSScriptRoot 'StartupMonitor.json'
$SnapshotPath = Join-Path $StateRoot 'snapshot.json'
$ChangePath   = Join-Path $StateRoot 'changes.csv'
$ImpactPath   = Join-Path $StateRoot 'impact.csv'
$LogPath      = Join-Path $StateRoot 'monitor.log'
$TaskPath     = '\Custom Tasks\'
$TaskName     = 'Monitor Startup Items'

# Categories whose items run without being opened, and the exact signers of Windows' own files.
$SelfRunning    = 'Logon', 'Services', 'Drivers', 'Scheduled Tasks', 'Packaged Apps'
$WindowsSigner  = '^\(Verified\) Microsoft Windows( Publisher| Hardware Abstraction Layer Publisher)?$'

# Windows programs that only run something else, so their signature says nothing about the item.
$HostProgram = 'conhost.exe', 'cmd.exe', 'powershell.exe', 'pwsh.exe', 'wscript.exe', 'cscript.exe', 'mshta.exe', 'rundll32.exe', 'regsvr32.exe', 'msiexec.exe', 'svchost.exe'

# Load the shared CMTrace log writer.
. (Join-Path $PSScriptRoot 'CMTraceLog.ps1')

$Main = {
    . $Helpers

    if ($Unregister) { Unregister-StartupMonitorTask; return }
    if ($Register) { Register-StartupMonitorTask; return }
    if ($Collect) { Invoke-StartupCollection; return }

    Show-StartupReport
}

$Helpers = {
    #region PURE LOGIC
    # Functions with no I/O so the comparison and impact rules can be unit tested.

    # Replace the parts of a name or path that change with every update or sign-in.
    function Get-StableText([string]$Text, [string]$Category) {
        $stable = $Text -replace '\{[0-9a-fA-F-]{36}\}', '{id}'
        $stable = $stable -replace '(?<=\.inf_amd64_)[0-9a-f]+', '*' -replace '\\u\d+(?=\.inf_)', '\u*' -replace '\\B\d{5,}(?=\\)', '\B*'
        $stable = $stable -replace '\d+(\.\d+){2,}', '*'

        # Drivers carry build numbers, and per-user services a random suffix for each sign-in.
        if ($Category -eq 'Drivers') { $stable = $stable -replace '-\d{5,}-[0-9a-f]{8}$', '-*' -replace '_\d+(?=$|\.sys$)', '_*' }
        if ($Category -eq 'Services') { $stable = $stable -replace '_[0-9a-f]{4,8}$', '_*' }
        $stable
    }

    # Test whether an item runs by itself and is not simply part of Windows.
    function Test-WatchedItem([object]$Row) {
        if ($Row.Category -notin $SelfRunning) { return $false }
        if ($Row.Signer -notmatch $WindowsSigner) { return $true }

        # A Windows host program outside Windows' own task folder is running something that was added.
        $leaf = ($Row.'Image Path' -split '\\')[-1]
        ($leaf -in $HostProgram) -and -not $Row.Entry.StartsWith('\Microsoft\Windows\', [StringComparison]::OrdinalIgnoreCase)
    }

    # Turn Autoruns rows into one record for each distinct item.
    function ConvertTo-StartupItem([object[]]$Row) {
        $groups = $Row |
            Where-Object { $_.Entry } |
            Group-Object { '{0}|{1}|{2}' -f $_.Category, $_.'Entry Location', (Get-StableText $_.Entry $_.Category) }

        # Merge rows that share a key, such as a task with several actions.
        foreach ($group in $groups) {
            $first = $group.Group[0]
            [pscustomobject]@{
                Key      = $group.Name
                Name     = $first.Entry
                Category = $first.Category
                Enabled  = [bool]($group.Group | Where-Object Enabled -eq 'enabled')
                Watched  = [bool]($group.Group | Where-Object { Test-WatchedItem $_ })
                Signer   = $first.Signer
                Path     = $first.'Image Path'
                Target   = (@($group.Group | ForEach-Object { Get-StableText $_.'Image Path' $_.Category }) | Sort-Object -Unique) -join '; '
            }
        }
    }

    # List the differences between two scans, marking the ones worth a toast.
    function Compare-StartupItem([object[]]$Before, [object[]]$After) {
        $old = @{}
        $new = @{}
        foreach ($item in $Before) { $old[$item.Key] = $item }
        foreach ($item in $After) { $new[$item.Key] = $item }

        # Report items that are new or different now.
        foreach ($item in $After) {
            $was    = $old[$item.Key]
            $change = if (-not $was) { 'Added' }
            elseif ($item.Enabled -and -not $was.Enabled) { 'Enabled' }
            elseif ($was.Enabled -and -not $item.Enabled) { 'Disabled' }
            elseif ($item.Target -ne $was.Target) { 'Target changed' }
            if (-not $change) { continue }

            $notify = $item.Watched -and $item.Enabled
            [pscustomobject]@{ Change = $change; Notify = $notify; Category = $item.Category; Name = $item.Name; Path = $item.Path; Signer = $item.Signer }
        }

        # Report items that are gone.
        foreach ($item in $Before) {
            if ($new.ContainsKey($item.Key)) { continue }
            [pscustomobject]@{ Change = 'Removed'; Notify = $false; Category = $item.Category; Name = $item.Name; Path = $item.Path; Signer = $item.Signer }
        }
    }

    # Test whether a scan is far smaller than the last one, which means that it did not finish properly.
    function Test-IncompleteScan([int]$BeforeCount, [int]$AfterCount) {
        $AfterCount -eq 0 -or $AfterCount -lt ($BeforeCount * 0.7)
    }

    # Find the startup item behind a process: its own program first, then the nearest parent's.
    function Find-StartupOwner([object]$Process, [hashtable]$ProcessById, [hashtable]$ItemByPath, [object[]]$FolderItem) {
        $current = $Process
        $visited = [Collections.Generic.HashSet[int]]::new()

        while ($current -and $visited.Add([int]$current.Id)) {
            if ($current.Path) {
                $match = $ItemByPath[$current.Path.ToLowerInvariant()]
                if ($match) { return $match }

                # Store apps are listed by folder. Some launchers start a program of the same name in a version folder below.
                $leaf  = ($current.Path -split '\\')[-1]
                $match = $FolderItem | Where-Object { (-not $_.Leaf -or $_.Leaf -eq $leaf) -and $current.Path.StartsWith($_.Folder, [StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
                if ($match) { return $match.Name }
            }

            # A process id can be reused, so a real parent must have started first.
            $parent  = $ProcessById[[int]$current.ParentId]
            $current = if ($parent -and $parent.Started -le $current.Started) { $parent }
        }
    }

    # Add up memory, processor time, and disk use for each startup program and for everything else.
    function Measure-StartupImpact([object[]]$Item, [object[]]$Process) {
        $byId       = @{}
        $byPath     = @{}
        $folderItem = [Collections.Generic.List[object]]::new()
        foreach ($entry in $Process) { $byId[[int]$entry.Id] = $entry }

        # Index the watched items by program, leaving out host programs that many items share.
        foreach ($entry in $Item | Where-Object { $_.Watched -and $_.Path }) {
            $leaf = ($entry.Path -split '\\')[-1]
            if ($leaf -in $HostProgram) { continue }
            if ($entry.Category -eq 'Packaged Apps') { $folderItem.Add([pscustomobject]@{ Folder = $entry.Path.TrimEnd('\') + '\'; Leaf = $null; Name = $entry.Name }) }
            elseif (-not $byPath.ContainsKey($entry.Path.ToLowerInvariant())) {
                $byPath[$entry.Path.ToLowerInvariant()] = $leaf
                $folderItem.Add([pscustomobject]@{ Folder = $entry.Path.Substring(0, $entry.Path.Length - $leaf.Length); Leaf = $leaf; Name = $leaf })
            }
        }

        # Credit each process to its startup item, or to its own name when it has none.
        $credited = foreach ($entry in $Process) {
            $owner = Find-StartupOwner $entry $byId $byPath $folderItem
            [pscustomobject]@{ Name = if ($owner) { $owner } else { $entry.Name }; Startup = [bool]$owner; Entry = $entry }
        }

        $credited |
            Group-Object Startup, Name |
            ForEach-Object {
                [pscustomobject]@{
                    Name       = $_.Group[0].Name
                    Startup    = $_.Group[0].Startup
                    Processes  = $_.Count
                    MemoryMB   = [math]::Round(($_.Group.Entry | Measure-Object Memory -Sum).Sum / 1MB)
                    CpuSeconds = [math]::Round(($_.Group.Entry | Measure-Object Cpu -Sum).Sum, 1)
                    DiskMB     = [math]::Round(($_.Group.Entry | Measure-Object Disk -Sum).Sum / 1MB)
                }
            } |
            Sort-Object MemoryMB -Descending
    }

    # Return the middle value of a list.
    function Get-Median([double[]]$Value) {
        $sorted = @($Value | Sort-Object)
        $middle = [math]::Floor($sorted.Count / 2)
        if ($sorted.Count % 2) { $sorted[$middle] } else { ($sorted[$middle - 1] + $sorted[$middle]) / 2 }
    }

    # List startup programs that use much more memory than their usual amount in recent collections.
    function Find-MemoryIncrease([object[]]$Impact, [object[]]$History, [object]$Config) {
        foreach ($program in $Impact | Where-Object Startup) {
            if ($program.Name -in $Config.MemoryAlertExclude) { continue }

            $past = @($History | Where-Object { $_.Name -eq $program.Name -and $_.Startup -eq 'True' } | Select-Object -Last 10)
            if ($past.Count -lt [int]$Config.MinimumSamples) { continue }

            # Require both a large absolute rise and a large relative one.
            $usual = Get-Median ([double[]]$past.MemoryMB)
            $rise  = $program.MemoryMB - $usual
            if ($rise -lt [double]$Config.MemoryRiseMB -or $program.MemoryMB -lt $usual * (1 + [double]$Config.MemoryRisePercent / 100)) { continue }
            [pscustomobject]@{ Name = $program.Name; MemoryMB = $program.MemoryMB; UsualMB = [math]::Round($usual) }
        }
    }

    # List the log lines for one collection: a summary, then each change and memory alert.
    function New-CollectionLogEntry([object[]]$Item, [object[]]$Change, [object[]]$Increase, [object]$Memory) {
        $changes = @($Change | Where-Object { $_ })
        $summary = 'Collected {0} items ({1} watched), {2} change(s), {3} for a toast; RAM in use at scan time: {4} of {5} GB.' -f $Item.Count, @($Item | Where-Object Watched).Count, $changes.Count, @($changes | Where-Object Notify).Count, $Memory.UsedGB, $Memory.TotalGB
        [pscustomobject]@{ Severity = 'Information'; Message = $summary }

        # Put the changes that caused the toast first, and mark them as warnings so they stand out.
        foreach ($entry in @($changes | Where-Object Notify) + @($changes | Where-Object { -not $_.Notify })) {
            $severity = if ($entry.Notify) { 'Warning' } else { 'Information' }
            [pscustomobject]@{ Severity = $severity; Message = '{0}: {1} ({2}) - {3}' -f $entry.Change, $entry.Name, $entry.Category, $entry.Path }
        }

        # Memory alerts also cause a toast.
        foreach ($entry in $Increase | Where-Object { $_ }) {
            [pscustomobject]@{ Severity = 'Warning'; Message = 'Memory increase: {0} uses {1:N0} MB (usually {2:N0} MB)' -f $entry.Name, $entry.MemoryMB, $entry.UsualMB }
        }
    }

    # Write the toast text, or return $null when nothing needs attention.
    function New-AlertText([object[]]$Change, [object[]]$Increase) {
        $lines = @(
            $Change | Where-Object Notify | ForEach-Object { '{0}: {1} ({2})' -f $_.Change, $_.Name, $_.Category }
            $Increase | Where-Object { $_ } | ForEach-Object { '{0} uses {1:N0} MB (usually {2:N0} MB)' -f $_.Name, $_.MemoryMB, $_.UsualMB }
        )
        if (-not $lines.Count) { return $null }

        # Keep the toast short; the log has the full list.
        $text = ($lines | Select-Object -First 3) -join "`n"
        if ($lines.Count -gt 3) { $text += "`n...and $($lines.Count - 3) more" }
        $text
    }
    #endregion

    #region READERS
    # Read-only functions that scan the PC and load saved records.

    # Test whether this process runs as administrator.
    function Test-Elevation {
        $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
        $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }

    # Read the editable settings.
    function Get-StartupMonitorConfig {
        if (-not (Test-Path -LiteralPath $ConfigPath)) { throw "Missing config: $ConfigPath" }
        Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
    }

    # Run Autoruns and return its rows. Signatures are checked on this PC only; nothing is uploaded.
    function Get-AutorunsRow {
        $exe = (Get-Command autorunsc64.exe, autorunsc.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
        if (-not $exe) { throw 'autorunsc was not found. Install the Sysinternals Suite from the Microsoft Store.' }

        $output = Join-Path ([IO.Path]::GetTempPath()) "startup-monitor-$PID.csv"
        try {
            # Do not add -m: together with -s it hides every signed program, not only Microsoft's.
            $process = Start-Process -FilePath $exe -ArgumentList '-accepteula', '-nobanner', '-a', '*', '-s', '-c' -RedirectStandardOutput $output -WindowStyle Hidden -PassThru
            $null    = $process.Handle
            if (-not $process.WaitForExit(180000)) { $process.Kill(); throw 'Autoruns did not finish within 3 minutes.' }
            if ($process.ExitCode -ne 0) { throw "Autoruns failed with exit code $($process.ExitCode)." }

            Get-Content -LiteralPath $output -Encoding unicode | ConvertFrom-Csv
        }
        finally { Remove-Item -LiteralPath $output -Force -ErrorAction SilentlyContinue }
    }

    # Return the full path, expanding old-style short names such as C:\PROGRA~2.
    function Get-LongPath([string]$Path) {
        if ($Path -match '^[A-Za-z]:\\') { [IO.Path]::GetFullPath($Path) } else { $Path }
    }

    # Scan the PC and return its startup items with full program paths.
    function Get-StartupItem {
        foreach ($item in ConvertTo-StartupItem @(Get-AutorunsRow)) {
            $item.Path = Get-LongPath $item.Path
            $item
        }
    }

    # List running processes with their parent, private memory, processor time, and disk traffic.
    function Get-ProcessUsage {
        $memory = @{}
        Get-CimInstance Win32_PerfRawData_PerfProc_Process -Property IDProcess, WorkingSetPrivate, Name |
            Where-Object Name -ne '_Total' |
            ForEach-Object { $memory[[int]$_.IDProcess] = [double]$_.WorkingSetPrivate }

        foreach ($process in Get-CimInstance Win32_Process) {
            if ($process.ProcessId -eq 0) { continue }
            [pscustomobject]@{
                Id       = [int]$process.ProcessId
                ParentId = [int]$process.ParentProcessId
                Name     = $process.Name
                Path     = Get-LongPath $process.ExecutablePath
                Started  = $process.CreationDate
                Memory   = [double]$memory[[int]$process.ProcessId]
                Cpu      = ($process.KernelModeTime + $process.UserModeTime) / 1e7
                Disk     = [double]($process.ReadTransferCount + $process.WriteTransferCount)
            }
        }
    }

    # Return total and used memory in GB.
    function Get-MemoryTotal {
        $system = Get-CimInstance Win32_OperatingSystem
        [pscustomobject]@{
            TotalGB = [math]::Round($system.TotalVisibleMemorySize / 1MB, 1)
            UsedGB  = [math]::Round(($system.TotalVisibleMemorySize - $system.FreePhysicalMemory) / 1MB, 1)
        }
    }

    # Load the previous scan, or nothing on the first run.
    function Get-Snapshot {
        if (Test-Path -LiteralPath $SnapshotPath) { Get-Content -LiteralPath $SnapshotPath -Raw | ConvertFrom-Json }
    }
    #endregion

    #region OUTPUT
    # Functions that save records, notify, and print.

    # Append a timestamped line to the log.
    function Write-MonitorLog([string]$Message, [string]$Severity = 'Auto') {
        Write-CMTraceLog -Message $Message -Path $LogPath -Component 'Startup monitor' -Severity $Severity
    }

    # Replace the saved scan in one step, so an interrupted run cannot leave half a file.
    function Save-Snapshot([object[]]$Item) {
        $temporary = "$SnapshotPath.new"
        ConvertTo-Json -InputObject @($Item) -Depth 4 | Set-Content -LiteralPath $temporary -Encoding utf8
        Move-Item -LiteralPath $temporary -Destination $SnapshotPath -Force
    }

    # Display a Windows toast, with a button that opens the log, through a hidden Windows PowerShell host.
    function Show-StartupMonitorToast([string]$Title, [string]$Message) {
        if ($NoToast) { return }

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

    # Print the memory total, the startup programs, and the largest other programs.
    function Show-Impact([object[]]$Impact, [object]$Memory) {
        $startup = @($Impact | Where-Object Startup)
        $other   = @($Impact | Where-Object { -not $_.Startup })
        $columns = 'Name', 'Processes', 'MemoryMB', 'CpuSeconds', 'DiskMB'

        Write-Host ("Memory in use: {0} of {1} GB. Startup programs: {2:N1} GB. Other programs: {3:N1} GB. The rest is shared memory, drivers, and Windows." -f $Memory.UsedGB, $Memory.TotalGB, (($startup | Measure-Object MemoryMB -Sum).Sum / 1024), (($other | Measure-Object MemoryMB -Sum).Sum / 1024))
        Write-Host "`nStartup programs, including what they started" -ForegroundColor Cyan
        $startup | Select-Object -First 25 | Format-Table $columns -AutoSize | Out-Host
        Write-Host 'Largest other programs' -ForegroundColor Cyan
        $other | Select-Object -First 10 | Format-Table $columns -AutoSize | Out-Host
    }
    #endregion

    #region ORCHESTRATION

    # Scan, compare, measure, save, and notify. Log a failure and show it, so the monitor never stops silently.
    function Invoke-StartupCollection {
        New-Item -ItemType Directory -Path $StateRoot -Force | Out-Null

        try {
            $config = Get-StartupMonitorConfig
            $before = @(Get-Snapshot)
            $items  = @(Get-StartupItem)
            if (Test-IncompleteScan $before.Count $items.Count) { throw "Autoruns returned $($items.Count) items, against $($before.Count) last time. The scan was not saved." }

            # Measure before saving, so a failure leaves the previous scan as the comparison point.
            $impact   = @(Measure-StartupImpact $items @(Get-ProcessUsage))
            $memory   = Get-MemoryTotal
            $history  = if (Test-Path -LiteralPath $ImpactPath) { @(Import-Csv -LiteralPath $ImpactPath) } else { @() }
            $changes  = if ($before.Count) { @(Compare-StartupItem $before $items) } else { @() }
            $increase = @(Find-MemoryIncrease $impact $history $config)
            Save-Collection $items $changes $increase $impact $memory

            # Report the first run once; after that, speak up only when something needs attention.
            $alert = New-AlertText $changes $increase
            if (-not $before.Count) { Show-StartupMonitorToast 'Startup Monitor is on' "Saved $(@($items | Where-Object Watched).Count) startup items to compare with from now on." }
            elseif ($alert) { Show-StartupMonitorToast 'Startup items changed' $alert }
        }
        catch {
            Write-MonitorLog "FAILED: $($_.Exception.Message)"
            Show-StartupMonitorToast 'Startup Monitor failed' $_.Exception.Message
            throw
        }
    }

    # Save the changes, the measurements, and the new scan.
    function Save-Collection([object[]]$Item, [object[]]$Change, [object[]]$Increase, [object[]]$Impact, [object]$Memory) {
        $stamp = (Get-Date).ToString('s')
        $Change |
            Where-Object { $_ } |
            Select-Object @{ n = 'Time'; e = { $stamp } }, Change, Notify, Category, Name, Path, Signer |
            Export-Csv -LiteralPath $ChangePath -Append -Encoding utf8

        # Keep every startup program and the largest others.
        @($Impact | Where-Object Startup) + @($Impact | Where-Object { -not $_.Startup } | Select-Object -First 15) |
            Select-Object @{ n = 'Time'; e = { $stamp } }, Name, Startup, Processes, MemoryMB, CpuSeconds, DiskMB, @{ n = 'TotalUsedGB'; e = { $Memory.UsedGB } } |
            Export-Csv -LiteralPath $ImpactPath -Append -Encoding utf8

        Save-Snapshot $Item
        foreach ($entry in New-CollectionLogEntry $Item $Change $Increase $Memory) { Write-MonitorLog $entry.Message $entry.Severity }
    }

    # Show the impact now and the latest logged changes, without saving anything.
    function Show-StartupReport {
        if (-not (Test-Elevation)) { Write-Host 'Not elevated: services are listed under other programs. Run with sudo for the full picture.' -ForegroundColor Yellow }
        Write-Host 'Scanning startup items; this takes about 20 seconds...'
        Show-Impact @(Measure-StartupImpact @(Get-StartupItem) @(Get-ProcessUsage)) (Get-MemoryTotal)

        Write-Host 'Latest logged changes to items that run by themselves' -ForegroundColor Cyan
        $changes = if (Test-Path -LiteralPath $ChangePath) { @(Import-Csv -LiteralPath $ChangePath | Where-Object Category -in $SelfRunning | Select-Object -Last 15) }
        if ($changes) { $changes | Format-Table Time, Change, Category, Name, Path | Out-Host } else { Write-Host "None yet. Records are kept in $StateRoot." }
    }

    # Create the sign-in task: elevated so every process can be measured, with no UAC prompt.
    function Register-StartupMonitorTask {
        if (-not (Test-Elevation)) { throw "Registering this task needs an elevated shell. Run: sudo pwsh -File `"$PSCommandPath`" -Register" }

        $config    = Get-StartupMonitorConfig
        $exe       = (Get-Command pwsh.exe -ErrorAction Stop).Source
        $user      = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $conhost   = Join-Path $env:SystemRoot 'System32\conhost.exe'
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
        $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10)

        # Wait after sign-in so that the startup programs have settled.
        $trigger       = New-ScheduledTaskTrigger -AtLogOn -User $user
        $trigger.Delay = "PT$([int]$config.DelayMinutes)M"

        # Launch through a headless console host so no window appears.
        $action = New-ScheduledTaskAction -Execute $conhost -Argument "--headless `"$exe`" -NoProfile -File `"$PSCommandPath`" -Collect"
        Register-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null

        $task = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction Stop
        if ($task.Principal.RunLevel -ne 'Highest') { throw "Task registered without highest privileges: $TaskPath$TaskName" }
        Write-Host "Registered $TaskPath$TaskName ($($config.DelayMinutes) minutes after sign-in, elevated, no window)."
    }

    # Remove only this script's task; saved records stay.
    function Unregister-StartupMonitorTask {
        Unregister-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -Confirm:$false -ErrorAction SilentlyContinue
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
