<#
.SYNOPSIS
    Records how much of this PC's processor, memory, graphics, and disk is used, and reports it for hardware planning.

.DESCRIPTION
    A background recorder reads the Windows performance counters every few
    seconds and saves one line a minute with the average and the peak, plus a
    summary for each program every 15 minutes. Minutes without keyboard or
    mouse input for a while are marked inactive and left out of the report.

    Only numbers, program names, and the monitor layout are recorded. Window
    titles, websites, file names, and keystrokes are never read, and nothing
    leaves this PC.

    Modes:
      (none)        Print a summary of what has been recorded.
      -Record       Record until stopped. The task runs this.
      -Report       Write an HTML report to share, and list the programs that it does not name.
      -Register     Create the sign-in task (needs an elevated shell).
      -Unregister   Stop and remove the task. Recorded data stays.

.CONTEXT
    Personal PowerShell profile - hardware and utilization evidence

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Last Modified: 2026-12-28
    Revision History:
        2026-12-28 - Write the log in CMTrace format so CMTrace Open shows it in columns.
        2026-12-25 - Initial version
#>

[CmdletBinding()]
param(
    [switch]$Record,
    [switch]$Report,
    [switch]$Register,
    [switch]$Unregister,
    [switch]$HelpersOnly,
    [double]$StopAfterMinutes = 0
)

# Keep recorded data outside OneDrive; keep the editable settings next to the script.
$StateRoot   = Join-Path $env:LOCALAPPDATA '_UsageRecorder'
$ConfigPath  = Join-Path $PSScriptRoot 'UsageRecorder.json'
$LogPath     = Join-Path $StateRoot 'recorder.log'
$CapturePath = Join-Path $StateRoot 'screen-capture.csv'
$TaskPath    = '\Custom Tasks\'
$TaskName    = 'Record PC Usage'
$Category    = 'Processor Information', 'Memory', 'PhysicalDisk', 'GPU Engine', 'GPU Adapter Memory', 'GPU Process Memory', 'Process V2'

# Load the shared CMTrace log writer.
. (Join-Path $PSScriptRoot 'CMTraceLog.ps1')

$Main = {
    . $Helpers

    if ($Unregister) { Unregister-UsageRecorderTask; return }
    if ($Register) { Register-UsageRecorderTask; return }
    if ($Record) { Start-UsageRecording; return }
    if ($Report) { New-UsageReport; return }

    Show-UsageSummary
}

$Helpers = {
    #region PURE LOGIC
    # Functions with no I/O so the arithmetic can be unit tested.

    # Return the value that the given percentage of the numbers do not exceed.
    function Get-Percentile([double[]]$Value, [double]$Percent) {
        if (-not $Value.Count) { return 0 }
        $sorted = [double[]]($Value | Sort-Object)
        $sorted[[math]::Max(0, [math]::Ceiling($Percent / 100 * $sorted.Count) - 1)]
    }

    # Return the smallest common memory size that leaves a fifth of it free.
    function Get-MemoryTier([double]$NeededGB) {
        $tier = 16, 32, 48, 64, 96, 128 | Where-Object { $_ * 0.8 -ge $NeededGB } | Select-Object -First 1
        if ($tier) { $tier } else { 192 }
    }

    # Add one reading to a running average and peak.
    function Add-Reading([hashtable]$Total, [string]$Name, [double]$Value) {
        $Total["$Name.Sum"] += $Value
        if ($Value -gt [double]$Total["$Name.Peak"]) { $Total["$Name.Peak"] = $Value }
    }

    # Turn one minute of readings into a row to save.
    function ConvertTo-MinuteRow([hashtable]$Total, [int]$Count, [datetime]$Time, [bool]$Active, [string]$Display) {
        $row = [ordered]@{ Time = $Time.ToString('yyyy-MM-dd HH:mm'); Active = $Active; Readings = $Count }
        foreach ($name in 'CpuPercent', 'MemoryGB', 'CommittedGB', 'GpuPercent', 'GpuMemoryGB', 'DiskMBs') {
            $row["$name.Average"] = [math]::Round($Total["$name.Sum"] / $Count, 1)
            $row["$name.Peak"]    = [math]::Round([double]$Total["$name.Peak"], 1)
        }
        $row.Displays = $Display
        [pscustomobject]$row
    }

    # Turn the totals of each program into rows, leaving out the ones that use almost nothing.
    function ConvertTo-ProgramRow([hashtable]$Program, [int]$Count, [datetime]$Time) {
        foreach ($name in $Program.Keys | Sort-Object) {
            $total = $Program[$name]
            if ([double]$total['CpuPercent.Peak'] -lt 1 -and [double]$total['MemoryMB.Peak'] -lt 200 -and [double]$total['GpuPercent.Peak'] -lt 1 -and [double]$total['GpuMemoryMB.Peak'] -lt 100) { continue }

            $row = [ordered]@{ Time = $Time.ToString('yyyy-MM-dd HH:mm'); Program = $name; Readings = $Count }
            foreach ($measure in 'CpuPercent', 'MemoryMB', 'GpuPercent', 'GpuMemoryMB') {
                $row["$measure.Average"] = [math]::Round([double]$total["$measure.Sum"] / $Count, 1)
                $row["$measure.Peak"]    = [math]::Round([double]$total["$measure.Peak"], 1)
            }
            [pscustomobject]$row
        }
    }

    # Summarize the active minutes: typical, busy, and highest values, and how often the PC was busy.
    function Measure-Usage([object[]]$Minute) {
        $active = @($Minute | Where-Object Active -eq 'True')
        $result = [ordered]@{
            ActiveHours = [math]::Round($active.Count / 60, 1)
            Days        = @($active | ForEach-Object { $_.Time.Substring(0, 10) } | Sort-Object -Unique).Count
            First       = if ($active) { $active[0].Time }
            Last        = if ($active) { $active[-1].Time }
        }

        # Typical is the middle minute; busy is exceeded in 5% of minutes.
        foreach ($name in 'CpuPercent', 'MemoryGB', 'CommittedGB', 'GpuPercent', 'GpuMemoryGB', 'DiskMBs') {
            $average = [double[]]@($active | ForEach-Object { $_."$name.Average" })
            $peak    = [double[]]@($active | ForEach-Object { $_."$name.Peak" })
            $result[$name] = [pscustomobject]@{ Typical = Get-Percentile $average 50; Busy = Get-Percentile $average 95; Highest = Get-Percentile $peak 100 }
        }

        $result.BusyCpuShare = if ($active) { [math]::Round(100 * @($active | Where-Object { [double]$_.'CpuPercent.Peak' -ge 50 }).Count / $active.Count) } else { 0 }
        $result.Displays     = ($active | Where-Object Displays | Group-Object Displays | Sort-Object Count -Descending | Select-Object -First 1).Name
        [pscustomobject]$result
    }

    # Combine the program rows, naming only the approved programs.
    function Measure-Program([object[]]$Row, [object]$Approved) {
        $names = @{}
        foreach ($property in $Approved.PSObject.Properties) { $names[$property.Name.ToLowerInvariant()] = $property.Value }

        $Row |
            Group-Object { if ($names.ContainsKey($_.Program)) { $names[$_.Program] } else { 'Other programs' } } |
            ForEach-Object {
                # Add programs that share a label at each point in time, then find the busiest point.
                $points = $_.Group | Group-Object Time | ForEach-Object {
                    [pscustomobject]@{ Memory = ($_.Group | Measure-Object 'MemoryMB.Average' -Sum).Sum; GpuMemory = ($_.Group | Measure-Object 'GpuMemoryMB.Average' -Sum).Sum }
                }
                [pscustomobject]@{
                    Name        = $_.Name
                    MemoryGB    = [math]::Round((Get-Percentile ([double[]]$points.Memory) 95) / 1024, 1)
                    CpuPeak     = [math]::Round(($_.Group | ForEach-Object { [double]$_.'CpuPercent.Peak' } | Measure-Object -Maximum).Maximum)
                    GpuPeak     = [math]::Round(($_.Group | ForEach-Object { [double]$_.'GpuPercent.Peak' } | Measure-Object -Maximum).Maximum)
                    GpuMemoryGB = [math]::Round((Get-Percentile ([double[]]$points.GpuMemory) 95) / 1024, 1)
                }
            } |
            Sort-Object @{ Expression = { $_.Name -eq 'Other programs' } }, @{ Expression = 'MemoryGB'; Descending = $true }
    }

    # Describe a monitor layout such as "3840x2160@60; 3840x2160@120" in words.
    function ConvertTo-DisplayText([string]$Display) {
        if (-not $Display) { return 'not recorded' }
        ($Display -split '; ' | Group-Object | Sort-Object Count -Descending | ForEach-Object { '{0} at {1} Hz' -f "$($_.Count) x $(($_.Name -split '@')[0])", ($_.Name -split '@')[1] }) -join ', '
    }
    #endregion

    #region READERS
    # Functions that read counters, settings, and saved data.

    # Load the small Win32 helper that reads the idle time and the monitor layout.
    function Initialize-UsageApi {
        if ('UsageRecorder.Native' -as [type]) { return }

        Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
namespace UsageRecorder {
    public static class Native {
        [StructLayout(LayoutKind.Sequential)] struct LastInput { public uint Size; public uint Time; }
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct Device {
            public int Size;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Name;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Text;
            public int Flags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Id;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Key;
        }
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] struct Mode {
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Name;
            public short SpecVersion, DriverVersion, Size, DriverExtra;
            public int Fields, X, Y, Orientation, FixedOutput;
            public short Color, Duplex, YResolution, TTOption, Collate;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string Form;
            public short LogPixels;
            public int BitsPerPel, Width, Height, Flags, Frequency, IcmMethod, IcmIntent, MediaType, DitherType, Reserved1, Reserved2, PanningWidth, PanningHeight;
        }
        [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LastInput info);
        [DllImport("kernel32.dll")] static extern uint GetTickCount();
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplayDevices(string device, uint index, ref Device info, uint flags);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplaySettings(string device, int mode, ref Mode info);

        // Seconds since the last keyboard or mouse input. The input itself is not read.
        // GetTickCount counts sleep, as the input time does; Environment.TickCount does not.
        public static double IdleSeconds() {
            var info = new LastInput(); info.Size = (uint)Marshal.SizeOf(info);
            GetLastInputInfo(ref info);
            return unchecked(GetTickCount() - info.Time) / 1000.0;
        }

        // Resolution and refresh rate of every monitor in use.
        public static string Displays() {
            var found = new List<string>();
            for (uint i = 0; ; i++) {
                var device = new Device(); device.Size = Marshal.SizeOf(device);
                if (!EnumDisplayDevices(null, i, ref device, 0)) { break; }
                if ((device.Flags & 1) == 0) { continue; }
                var mode = new Mode(); mode.Size = (short)Marshal.SizeOf(mode);
                if (EnumDisplaySettings(device.Name, -1, ref mode)) { found.Add(mode.Width + "x" + mode.Height + "@" + mode.Frequency); }
            }
            found.Sort();
            return string.Join("; ", found);
        }
    }
}
'@
    }

    # Read the editable settings.
    function Get-UsageConfig {
        if (-not (Test-Path -LiteralPath $ConfigPath)) { throw "Missing config: $ConfigPath" }
        Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
    }

    # Read every counter group in one call each, which is far faster than Get-Counter with wildcards.
    function Read-Counter([hashtable]$Reader) {
        $data = @{}
        foreach ($name in $Category) { $data[$name] = $Reader[$name].ReadCategory() }
        $data
    }

    # Return the value of one counter instance between two readings, or 0 when it is new.
    function Get-CounterValue([object]$Before, [object]$After, [string]$Instance) {
        if (-not $Before -or -not $Before.Contains($Instance)) { return 0 }
        [Diagnostics.CounterSample]::Calculate($Before[$Instance].Sample, $After[$Instance].Sample)
    }

    # Work out the use of the whole PC between two readings.
    function Get-SystemReading([hashtable]$Before, [hashtable]$After, [double]$TotalGB) {
        # The graphics figure is the busiest engine, as in Task Manager.
        $engines = @{}
        $use     = $After['GPU Engine']['Utilization Percentage']
        foreach ($instance in $use.Keys) { $engines[$instance.Substring($instance.IndexOf('luid'))] += Get-CounterValue $Before['GPU Engine']['Utilization Percentage'] $use $instance }

        [double]$video = 0
        foreach ($sample in $After['GPU Adapter Memory']['Dedicated Usage'].Values) { $video = [math]::Max($video, [double]$sample.RawValue) }

        @{
            CpuPercent  = [math]::Min(100, (Get-CounterValue $Before['Processor Information']['% Processor Utility'] $After['Processor Information']['% Processor Utility'] '_Total'))
            MemoryGB    = $TotalGB - @($After['Memory']['Available MBytes'].Values)[0].RawValue / 1024
            CommittedGB = @($After['Memory']['Committed Bytes'].Values)[0].RawValue / 1GB
            GpuPercent  = [math]::Min(100, [double]($engines.Values | Measure-Object -Maximum).Maximum)
            GpuMemoryGB = $video / 1GB
            DiskMBs     = (Get-CounterValue $Before['PhysicalDisk']['Disk Bytes/sec'] $After['PhysicalDisk']['Disk Bytes/sec'] '_Total') / 1MB
        }
    }

    # Work out the use of each program between two readings, adding up its processes.
    function Get-ProgramReading([hashtable]$Before, [hashtable]$After) {
        $names    = @{}
        $programs = @{}
        $cpu      = $After['Process V2']['% Processor Time']
        $memory   = $After['Process V2']['Working Set - Private']

        # Processor time is given for one thread, so divide it by the number of threads.
        foreach ($instance in $cpu.Keys) {
            $split = $instance.LastIndexOf(':')
            if ($split -lt 1) { continue }
            $name = $instance.Substring(0, $split)
            if ($name -in 'idle', '_total') { continue }

            $names[$instance.Substring($split + 1)] = $name
            if (-not $programs.ContainsKey($name)) { $programs[$name] = @{ CpuPercent = 0.0; MemoryMB = 0.0; GpuPercent = 0.0; GpuMemoryMB = 0.0 } }
            $programs[$name].CpuPercent += (Get-CounterValue $Before['Process V2']['% Processor Time'] $cpu $instance) / [Environment]::ProcessorCount
            if ($memory.Contains($instance)) { $programs[$name].MemoryMB += $memory[$instance].RawValue / 1MB }
        }

        # Graphics counters carry only the process id.
        $use = $After['GPU Engine']['Utilization Percentage']
        foreach ($instance in $use.Keys) {
            $name = $names[($instance -split '_', 3)[1]]
            if ($name) { $programs[$name].GpuPercent += Get-CounterValue $Before['GPU Engine']['Utilization Percentage'] $use $instance }
        }
        $video = $After['GPU Process Memory']['Dedicated Usage']
        foreach ($instance in $video.Keys) {
            $name = $names[($instance -split '_', 3)[1]]
            if ($name) { $programs[$name].GpuMemoryMB += $video[$instance].RawValue / 1MB }
        }

        $programs
    }

    # Load every saved file of one kind, oldest first.
    function Import-UsageData([string]$Kind) {
        Get-ChildItem -LiteralPath $StateRoot -Filter "$Kind-*.csv" -ErrorAction SilentlyContinue |
            Sort-Object Name |
            ForEach-Object { Import-Csv -LiteralPath $_.FullName }
    }

    # Describe the hardware of this PC, without its name or serial numbers.
    function Get-HardwareFact {
        $cpu     = Get-CimInstance Win32_Processor | Select-Object -First 1
        $memory  = Get-CimInstance Win32_PhysicalMemory
        $classes = Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}' -ErrorAction SilentlyContinue |
            ForEach-Object { Get-ItemProperty -LiteralPath $_.PSPath -ErrorAction SilentlyContinue } |
            Where-Object { $_.'HardwareInformation.qwMemorySize' } |
            Sort-Object DriverDesc -Unique

        [ordered]@{
            'Processor' = '{0}, {1} cores, {2} threads' -f ($cpu.Name.Trim() -replace '\s+\d+-Core Processor$'), $cpu.NumberOfCores, $cpu.NumberOfLogicalProcessors
            'Memory'    = '{0} GB' -f [math]::Round(($memory | Measure-Object Capacity -Sum).Sum / 1GB)
            'Graphics'  = ($classes | ForEach-Object { '{0}, {1} GB' -f $_.DriverDesc, [math]::Round($_.'HardwareInformation.qwMemorySize' / 1GB) }) -join '; '
            'Storage'   = (Get-PhysicalDisk | Group-Object MediaType, { [math]::Round($_.Size / 1TB, 1) } | ForEach-Object { '{0} x {1} TB {2}' -f $_.Count, [math]::Round($_.Group[0].Size / 1TB, 1), $_.Group[0].MediaType }) -join '; '
        }
    }
    #endregion

    #region RECORDING

    # Append a timestamped line to the log.
    function Write-RecorderLog([string]$Message) {
        Write-CMTraceLog -Message $Message -Path $LogPath -Component 'Usage recorder'
    }

    # Append rows to this month's file.
    function Save-UsageRow([string]$Kind, [object[]]$Row) {
        if (-not $Row) { return }
        $Row | Export-Csv -LiteralPath (Join-Path $StateRoot ('{0}-{1:yyyy-MM}.csv' -f $Kind, (Get-Date))) -Append -Encoding utf8
    }

    # Read the counters until stopped, saving a row each minute and program totals every 15 minutes.
    function Start-UsageRecording {
        New-Item -ItemType Directory -Path $StateRoot -Force | Out-Null
        $config = Get-UsageConfig
        Initialize-UsageApi

        # Allow one recorder at a time, so no minute is counted twice.
        $lock = [Threading.Mutex]::new($false, 'Local\UsageRecorder')
        $held = try { $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $true }
        if (-not $held) { Write-Host 'The recorder is already running.'; return }

        try {
            Write-RecorderLog 'Recording started.'
            Invoke-RecordingLoop $config
        }
        catch { Write-RecorderLog "FAILED: $($_.Exception.Message)"; throw }
        finally { $lock.ReleaseMutex(); $lock.Dispose() }
    }

    # Take readings at a fixed interval and hand complete minutes and quarter hours over for saving.
    function Invoke-RecordingLoop([object]$Config) {
        $reader = @{}
        foreach ($name in $Category) { $reader[$name] = [Diagnostics.PerformanceCounterCategory]::new($name) }

        $totalGB   = (Get-CimInstance Win32_OperatingSystem).TotalVisibleMemorySize / 1MB
        $before    = Read-Counter $reader
        $started   = Get-Date
        $last      = $started
        $minute    = @{ Start = $started; Count = 0; Active = 0; Total = @{} }
        $programs  = @{ Start = $started; Count = 0; Total = @{} }

        try {
            while (-not $StopAfterMinutes -or ((Get-Date) - $started).TotalMinutes -lt $StopAfterMinutes) {
                Start-Sleep -Milliseconds ([int](1000 * $Config.IntervalSeconds))
                $now   = Get-Date
                $after = Read-Counter $reader

                # Skip a reading that spans sleep or a long stall, because it describes neither side.
                if (($now - $last).TotalSeconds -gt 10 * $Config.IntervalSeconds) { $before = $after; $last = $now; continue }

                # Add the reading to the minute, and to the programs while the PC is in use.
                $active = [UsageRecorder.Native]::IdleSeconds() -lt 60 * $Config.IdleMinutes
                $system = Get-SystemReading $before $after $totalGB
                foreach ($name in $system.Keys) { Add-Reading $minute.Total $name $system[$name] }
                $minute.Count++
                if ($active) { $minute.Active++; Add-ProgramReading $programs (Get-ProgramReading $before $after) }
                $before = $after
                $last   = $now

                # Save each finished minute and quarter hour.
                if ($now.ToString('HHmm') -ne $minute.Start.ToString('HHmm')) {
                    Save-UsageRow 'minutes' (ConvertTo-MinuteRow $minute.Total $minute.Count $minute.Start ($minute.Active * 2 -ge $minute.Count) ([UsageRecorder.Native]::Displays()))
                    $minute = @{ Start = $now; Count = 0; Active = 0; Total = @{} }
                }
                if (($now - $programs.Start).TotalMinutes -ge 15) {
                    Save-ProgramTotal $programs
                    $programs = @{ Start = $now; Count = 0; Total = @{} }
                }
            }
        }
        finally { Save-ProgramTotal $programs }
    }

    # Add one reading of every program to the running totals.
    function Add-ProgramReading([hashtable]$Store, [hashtable]$Reading) {
        $Store.Count++
        foreach ($name in $Reading.Keys) {
            if (-not $Store.Total.ContainsKey($name)) { $Store.Total[$name] = @{} }
            foreach ($measure in $Reading[$name].Keys) { Add-Reading $Store.Total[$name] $measure $Reading[$name][$measure] }
        }
    }

    # Save the program totals, if the PC was in use at all.
    function Save-ProgramTotal([hashtable]$Store) {
        if ($Store.Count) { Save-UsageRow 'programs' @(ConvertTo-ProgramRow $Store.Total $Store.Count $Store.Start) }
    }
    #endregion

    #region REPORTING

    # Print what has been recorded so far.
    function Show-UsageSummary {
        $usage = Measure-Usage @(Import-UsageData 'minutes')
        if (-not $usage.Days) { Write-Host "No active time recorded yet in $StateRoot."; return }

        Write-Host ('{0} active hours on {1} day(s), {2} to {3}. Monitors: {4}.' -f $usage.ActiveHours, $usage.Days, $usage.First, $usage.Last, (ConvertTo-DisplayText $usage.Displays))
        'CpuPercent', 'MemoryGB', 'GpuPercent', 'GpuMemoryGB', 'DiskMBs' |
            ForEach-Object { [pscustomobject]@{ Measure = $_; Typical = $usage.$_.Typical; Busy = $usage.$_.Busy; Highest = $usage.$_.Highest } } |
            Format-Table -AutoSize |
            Out-Host
    }

    # Write an HTML table from objects, escaping every value.
    function ConvertTo-HtmlTable([string[]]$Heading, [object[]]$Row) {
        $head = ($Heading | ForEach-Object { "<th>$([Net.WebUtility]::HtmlEncode($_))</th>" }) -join ''
        $body = foreach ($line in $Row) { '<tr>' + (($line | ForEach-Object { "<td>$([Net.WebUtility]::HtmlEncode("$_"))</td>" }) -join '') + '</tr>' }
        "<table><thead><tr>$head</tr></thead><tbody>$($body -join '')</tbody></table>"
    }

    # List the hardware that the measurements call for.
    function Get-RequirementRow([object]$Usage) {
        $shared = $Usage.MemoryGB.Busy + $Usage.GpuMemoryGB.Busy
        , @('Monitors', "Runs $(ConvertTo-DisplayText $Usage.Displays) at the same time, at full resolution and refresh rate, including through any dock")
        , @('Memory with a separate graphics card', "$(Get-MemoryTier $Usage.MemoryGB.Busy) GB (busy use is $($Usage.MemoryGB.Busy) GB, plus 20% free)")
        , @('Memory with built-in graphics', "$(Get-MemoryTier $shared) GB (built-in graphics share main memory, so busy use would be about $([math]::Round($shared, 1)) GB)")
        , @('Graphics memory', "At least $([math]::Ceiling($Usage.GpuMemoryGB.Busy)) GB (busy use is $($Usage.GpuMemoryGB.Busy) GB)")
        , @('Processor', "Short bursts to $($Usage.CpuPercent.Highest)% of the current processor; $($Usage.BusyCpuShare)% of active minutes reach 50% or more")
    }

    # Write the report to share, naming only approved programs, and tell the user what was left out.
    function New-UsageReport {
        $config  = Get-UsageConfig
        $usage   = Measure-Usage @(Import-UsageData 'minutes')
        if (-not $usage.Days) { throw 'Nothing has been recorded yet.' }
        $rows     = @(Import-UsageData 'programs')
        $programs = @(if ($rows) { Measure-Program $rows $config.ReportPrograms })
        $capture  = if (Test-Path -LiteralPath $CapturePath) { Import-Csv -LiteralPath $CapturePath | Select-Object -Last 1 }
        $facts    = Get-HardwareFact
        $facts['Monitors'] = ConvertTo-DisplayText $usage.Displays

        # Say plainly when there is too little data to decide on.
        $notice = if ($usage.Days -lt $config.MinimumDays) { "<p class='notice'><b>Preliminary.</b> This covers $($usage.Days) of the $($config.MinimumDays) days planned.</p>" }
        $labels = [ordered]@{ CpuPercent = 'Processor (%)'; MemoryGB = 'Memory (GB)'; GpuPercent = 'Graphics (%)'; GpuMemoryGB = 'Graphics memory (GB)'; DiskMBs = 'Disk traffic (MB/s)' }

        $html = @(
            '<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>PC usage report</title><style>'
            'body{font:16px/1.5 "Segoe UI",sans-serif;max-width:900px;margin:40px auto;padding:0 20px;color:#1b1b1b;background:#fff}h1{font-size:28px;margin-bottom:0}h2{font-size:20px;margin-top:32px}'
            'table{border-collapse:collapse;width:100%}th,td{text-align:left;padding:8px 10px;border-bottom:1px solid #d0d0d0;vertical-align:top}th{background:#f1f4f8}.notice{background:#fff4ce;padding:10px 14px}.small{color:#555;font-size:14px}</style></head><body>'
            "<h1>PC usage report</h1><p>$($usage.ActiveHours) hours of active use on $($usage.Days) day(s), $($usage.First.Substring(0, 10)) to $($usage.Last.Substring(0, 10)).</p>$notice"
            '<h2>What a replacement needs</h2>' + (ConvertTo-HtmlTable 'Part', 'Requirement' @(Get-RequirementRow $usage))
            '<h2>Measured use</h2>' + (ConvertTo-HtmlTable 'Measure', 'Typical', 'Busy', 'Highest' @(foreach ($name in $labels.Keys) { , @($labels[$name], $usage.$name.Typical, $usage.$name.Busy, $usage.$name.Highest) }))
            '<p class="small">Typical is the middle minute. Busy is the level that 5% of minutes exceed. Highest is the highest single reading.</p>'
            if ($programs) { '<h2>Software</h2>' + (ConvertTo-HtmlTable 'Program', 'Memory, busy (GB)', 'Processor, highest (%)', 'Graphics, highest (%)', 'Graphics memory, busy (GB)' @(foreach ($program in $programs) { , @($program.Name, $program.MemoryGB, $program.CpuPeak, $program.GpuPeak, $program.GpuMemoryGB) })) }
            if ($capture) { '<h2>Screenshot test</h2>' + (ConvertTo-HtmlTable 'Monitors', 'Pixels (millions)', 'Capture, middle (ms)', 'Capture, slowest (ms)', 'Save as PNG, middle (ms)' @(, @((ConvertTo-DisplayText $capture.Displays), $capture.Megapixels, $capture.CaptureMs, $capture.CaptureSlowestMs, $capture.EncodeMs))) + '<p class="small">Time to capture every monitor at once. Run Measure-ScreenCapture.ps1 on another computer with the same monitors to compare.</p>' }
            '<h2>Current hardware</h2>' + (ConvertTo-HtmlTable 'Part', 'Installed' @(foreach ($name in $facts.Keys) { , @($name, $facts[$name]) }))
            "<h2>How this was measured</h2><p>Windows performance counters were read every $($config.IntervalSeconds) seconds. Only time with keyboard or mouse input in the last $($config.IdleMinutes) minutes is counted. Window titles, websites, file names, and keystrokes were not recorded. Percentages are shares of the current hardware, so they do not convert directly to other processors or graphics cards.</p></body></html>"
        ) -join "`n"

        $path = Join-Path $StateRoot ('usage-report-{0:yyyy-MM-dd}.html' -f (Get-Date))
        Set-Content -LiteralPath $path -Value $html -Encoding utf8
        Write-Host "Report: $path"

        # Name the grouped programs here only, so the user can decide which to add.
        $named = @($config.ReportPrograms.PSObject.Properties.Name)
        $other = @($rows | Where-Object { $_.Program -notin $named } | Group-Object Program | Sort-Object { ($_.Group | ForEach-Object { [double]$_.'MemoryMB.Peak' } | Measure-Object -Maximum).Maximum } -Descending | Select-Object -First 20 -ExpandProperty Name)
        if ($other) { Write-Host "Shown in the report only as 'Other programs': $($other -join ', '). Add work programs to ReportPrograms in UsageRecorder.json to name them." }
    }
    #endregion

    #region TASK

    # Create the sign-in task. The recorder needs no elevation, but creating a sign-in task does.
    function Register-UsageRecorderTask {
        $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
        if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw "Registering this task needs an elevated shell. Run: sudo pwsh -File `"$PSCommandPath`" -Register" }

        $exe       = (Get-Command pwsh.exe -ErrorAction Stop).Source
        $user      = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $conhost   = Join-Path $env:SystemRoot 'System32\conhost.exe'
        $account   = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
        $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit ([timespan]::Zero) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 5)
        $trigger   = New-ScheduledTaskTrigger -AtLogOn -User $user

        # Start after the other sign-in programs, through a headless console host so no window appears.
        $trigger.Delay = 'PT2M'
        $action = New-ScheduledTaskAction -Execute $conhost -Argument "--headless `"$exe`" -NoProfile -File `"$PSCommandPath`" -Record"
        Register-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -Action $action -Trigger $trigger -Principal $account -Settings $settings -Force | Out-Null
        Write-Host "Registered $TaskPath$TaskName (2 minutes after sign-in, no window)."
    }

    # Stop and remove only this script's task; recorded data stays.
    function Unregister-UsageRecorderTask {
        Stop-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -Confirm:$false -ErrorAction SilentlyContinue
    }
    #endregion
}

# Let tests load the functions without recording.
if ($HelpersOnly) { . $Helpers; return }

try {
    Push-Location -Path $PSScriptRoot
    & $Main
}
finally {
    Pop-Location
}
