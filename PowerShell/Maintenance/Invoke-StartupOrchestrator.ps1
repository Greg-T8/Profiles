<#
.SYNOPSIS
    Staggers logon startup apps into delay tiers from a JSON file so priority apps, such as Wispr Flow, start first.

.DESCRIPTION
    Windows starts Run-key and Startup-folder apps together, a few seconds after
    the desktop loads, in no guaranteed order. This script takes over that
    launch. StartupOrchestrator.json assigns every startup entry to a tier
    (Tier 0, 1, 2 ... each with a delay in seconds), to Off (never launched),
    or to Leave (Windows keeps launching it as it does today).

    A single scheduled task, \Custom Tasks\Startup Orchestrator, runs -Launch at
    logon without elevation. It re-asserts the Windows "disabled" flag on the
    managed entries, then starts each app when its tier delay (plus an optional
    per-app OffsetSeconds) elapses. The app's own launch-at-login setting can
    stay on: the script disables the entry through the same StartupApproved flag
    that Settings > Apps > Startup uses, and it reads each command at launch
    time, so updated install paths keep working.

    Modes:
      (default)     Report every startup entry, its tier, and what is unassigned.
      -Apply        Disable the Windows flag on managed entries, register the
                    logon task, and remove the old Wispr Flow task. Machine-wide
                    (HKLM and all-users) entries need an elevated shell once.
      -Launch       What the logon task runs. With -WhatIf, prints the timeline.
      -Adopt        Add every unassigned entry to the JSON as Leave.
      -Unregister   Remove the task and re-enable the entries this script disabled.

    Scheduled tasks and Store (packaged) app startup tasks are listed and
    tracked for new entries, but they are not changed by this script.

    Some apps, such as Bitwarden, show their window even when started with a
    "start hidden" flag. An entry with MinimizeWindowSeconds watches for that
    app's window after launch and minimizes it once, without taking focus. The
    watch runs while later launches wait, and the log records the processes
    that started in the 20 seconds before the window appeared.

.CONTEXT
    Personal PowerShell profile - logon startup maintenance

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Last Modified: 2026-12-28
    Revision History:
        2026-12-28 - Write the log in CMTrace format so CMTrace Open shows it in columns.
        2026-12-28 - Add an Open alert log button to every toast.
        2026-12-22 - Watch for windows during launch waits and log the processes started around each window
        2026-12-21 - Add MinimizeWindowSeconds to minimize an app window after launch
        2026-12-21 - Initial version
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$Apply,
    [switch]$Launch,
    [switch]$Adopt,
    [switch]$Unregister,
    [switch]$NoToast,
    [switch]$HelpersOnly,
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'StartupOrchestrator.json')
)

# Keep runtime evidence outside OneDrive; the editable settings live next to the script.
$StateRoot  = Join-Path $env:LOCALAPPDATA '_StartupOrchestrator'
$StatePath  = Join-Path $StateRoot 'state.json'
$LogPath    = Join-Path $StateRoot 'launch.log'
$TaskPath   = '\Custom Tasks\'
$TaskName   = 'Startup Orchestrator'
$LegacyTask = @{ Path = '\'; Name = 'Wispr Flow - Priority Startup' }

# Describe every place Windows reads startup entries, and where each one's enabled flag lives.
$Version    = 'Software\Microsoft\Windows\CurrentVersion'
$Sources    = @(
    [pscustomobject]@{ Id = 'HKCU-Run';     Kind = 'RunKey';        Admin = $false; Path = "HKCU:\$Version\Run";                              FlagPath = "HKCU:\$Version\Explorer\StartupApproved\Run" }
    [pscustomobject]@{ Id = 'HKLM-Run';     Kind = 'RunKey';        Admin = $true;  Path = "HKLM:\$Version\Run";                              FlagPath = "HKLM:\$Version\Explorer\StartupApproved\Run" }
    [pscustomobject]@{ Id = 'HKLM-Run32';   Kind = 'RunKey';        Admin = $true;  Path = "HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run"; FlagPath = "HKLM:\$Version\Explorer\StartupApproved\Run32" }
    [pscustomobject]@{ Id = 'Startup-User'; Kind = 'StartupFolder'; Admin = $false; Path = (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup');     FlagPath = "HKCU:\$Version\Explorer\StartupApproved\StartupFolder" }
    [pscustomobject]@{ Id = 'Startup-All';  Kind = 'StartupFolder'; Admin = $true;  Path = (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\StartUp'); FlagPath = "HKLM:\$Version\Explorer\StartupApproved\StartupFolder" }
)

# Load the shared CMTrace log writer.
. (Join-Path $PSScriptRoot 'CMTraceLog.ps1')

$Main = {
    . $Helpers

    if ($Unregister) { Unregister-StartupOrchestrator; return }
    if ($Adopt)      { Add-UnassignedEntry; return }
    if ($Apply)      { Invoke-StartupApply; return }
    if ($Launch)     { Invoke-StartupLaunch; return }

    Show-StartupReport
}

$Helpers = {
    #region PURE LOGIC
    # Functions with no I/O so the tier rules can be unit tested.

    # Read the Windows enabled/disabled state from a StartupApproved flag value.
    function Get-FlagState([byte[]]$Bytes) {
        if (-not $Bytes -or $Bytes.Count -lt 1) { return 'Enabled' }
        if ($Bytes[0] -band 1) { 'Disabled' } else { 'Enabled' }
    }

    # Build a 12-byte StartupApproved value: 03 means disabled, 02 means enabled, then a FILETIME.
    function New-FlagBytes([bool]$Disabled, [long]$FileTime = 0) {
        $head = if ($Disabled) { 3 } else { 2 }
        [byte[]](@($head, 0, 0, 0) + [BitConverter]::GetBytes($FileTime))
    }

    # Split a Run-key command line into the program path and its arguments.
    function Split-CommandLine([string]$CommandLine) {
        $text = [Environment]::ExpandEnvironmentVariables($CommandLine).Trim()

        # A quoted program path wins; otherwise take everything up to the first executable extension.
        if ($text -match '^"([^"]+)"\s*(.*)$') {
            return [pscustomobject]@{ Path = $Matches[1]; Arguments = $Matches[2].Trim() }
        }
        if ($text -match '^(.+?\.(?:exe|bat|cmd|com))(?:\s+(.*))?$') {
            return [pscustomobject]@{ Path = $Matches[1]; Arguments = "$($Matches[2])".Trim() }
        }

        [pscustomobject]@{ Path = $text; Arguments = '' }
    }

    # Format the config as readable JSON: one tier or entry per line, with a blank line between tier groups.
    function ConvertTo-StartupConfigJson([object]$Config) {
        $lines = [Collections.Generic.List[string]]::new()
        $lines.Add('{')
        $lines.Add("  `"NotifyOnNewEntries`": $(([bool]$Config.NotifyOnNewEntries).ToString().ToLowerInvariant()),")

        # Tiers are short, so each one stays on a single line.
        $lines.Add('  "Tiers": [')
        $tiers = @($Config.Tiers)
        for ($i = 0; $i -lt $tiers.Count; $i++) {
            $comma = if ($i -lt $tiers.Count - 1) { ',' } else { '' }
            $lines.Add('    ' + ($tiers[$i] | ConvertTo-Json -Compress) + $comma)
        }
        $lines.Add('  ],')

        # Entries stay one per line; a blank line marks each change of tier.
        $lines.Add('  "Entries": [')
        $entries = @($Config.Entries)
        for ($i = 0; $i -lt $entries.Count; $i++) {
            if ($i -gt 0 -and "$($entries[$i].Tier)" -ne "$($entries[$i - 1].Tier)") { $lines.Add('') }
            $comma = if ($i -lt $entries.Count - 1) { ',' } else { '' }
            $lines.Add('    ' + ($entries[$i] | ConvertTo-Json -Compress) + $comma)
        }
        $lines.Add('  ]')
        $lines.Add('}')

        $lines -join [Environment]::NewLine
    }

    # Return the problems found in a config object; an empty result means it is valid.
    function Test-StartupConfig([object]$Config) {
        $problems    = [Collections.Generic.List[string]]::new()
        $tierNumbers = @($Config.Tiers | ForEach-Object { [int]$_.Tier })

        # Tiers must exist, be unique, and have a non-negative delay.
        if (-not $tierNumbers.Count) { $problems.Add('No tiers are defined.') }
        if ($tierNumbers.Count -ne @($tierNumbers | Select-Object -Unique).Count) { $problems.Add('Tier numbers must be unique.') }
        foreach ($tier in $Config.Tiers) {
            if ([double]$tier.DelaySeconds -lt 0) { $problems.Add("Tier $($tier.Tier) has a negative DelaySeconds.") }
        }

        # Each entry needs a unique key, a known tier, and a non-negative offset.
        $seen = @{}
        foreach ($entry in $Config.Entries) {
            if (-not $entry.Key) { $problems.Add('An entry has no Key.'); continue }
            if ($seen.ContainsKey($entry.Key)) { $problems.Add("Duplicate entry: $($entry.Key)") }
            $seen[$entry.Key] = $true

            if ($entry.Tier -is [string]) {
                if ($entry.Tier -notin 'Off', 'Leave') { $problems.Add("$($entry.Key): Tier '$($entry.Tier)' must be a tier number, Off, or Leave.") }
            }
            elseif ([int]$entry.Tier -notin $tierNumbers) { $problems.Add("$($entry.Key): Tier $($entry.Tier) is not defined.") }

            if ($null -ne $entry.OffsetSeconds -and [double]$entry.OffsetSeconds -lt 0) { $problems.Add("$($entry.Key): OffsetSeconds cannot be negative.") }
            if ($null -ne $entry.MinimizeWindowSeconds -and [double]$entry.MinimizeWindowSeconds -lt 0) { $problems.Add("$($entry.Key): MinimizeWindowSeconds cannot be negative.") }
        }

        @($problems)
    }

    # Order the managed, present entries by when each should launch after the task starts.
    function Get-LaunchPlan([object]$Config, [object[]]$Present) {
        $byKey = @{}
        foreach ($item in $Present) { $byKey[$item.Key] = $item }

        $tiers = @{}
        foreach ($tier in $Config.Tiers) { $tiers[[int]$tier.Tier] = $tier }

        # Keep entries that sit in a numbered tier and still exist in a source this script can launch.
        $plan = foreach ($entry in $Config.Entries) {
            if ($entry.Tier -is [string]) { continue }

            $item = $byKey[$entry.Key]
            if (-not $item -or -not $item.Managed) { continue }

            $tier   = $tiers[[int]$entry.Tier]
            $offset = if ($null -ne $entry.OffsetSeconds) { [double]$entry.OffsetSeconds } else { 0 }
            $watch  = if ($null -ne $entry.MinimizeWindowSeconds) { [double]$entry.MinimizeWindowSeconds } else { 0 }
            [pscustomobject]@{ Key = $entry.Key; Name = $item.Name; Tier = [int]$entry.Tier; TierName = $tier.Name; DueSeconds = [double]$tier.DelaySeconds + $offset; MinimizeSeconds = $watch; Entry = $item }
        }

        @($plan | Sort-Object DueSeconds, Tier, Key)
    }

    # Name the process whose window should be minimized: the program a Run-key entry starts, or $null for shortcuts.
    function Get-LaunchProcessName([object]$Entry) {
        if ($Entry.Kind -ne 'RunKey') { return $null }

        $path = (Split-CommandLine $Entry.Command).Path
        if (-not $path) { return $null }

        [IO.Path]::GetFileNameWithoutExtension($path)
    }

    # Find entries present on the PC but missing from the config, and config entries that no longer exist.
    function Compare-StartupEntry([object]$Config, [object[]]$Present) {
        $configKeys  = @($Config.Entries | ForEach-Object { $_.Key })
        $presentKeys = @($Present | ForEach-Object { $_.Key })

        [pscustomobject]@{
            Unassigned = @($Present | Where-Object { $_.Key -notin $configKeys })
            Missing    = @($configKeys | Where-Object { $_ -notin $presentKeys })
        }
    }

    # Decide which Windows flags to change: disable managed entries, and re-enable ones this script disabled but are now Leave.
    function Get-FlagAction([object]$Config, [object[]]$Present, [string[]]$DisabledByUs) {
        $byKey = @{}
        foreach ($item in $Present) { $byKey[$item.Key] = $item }

        foreach ($entry in $Config.Entries) {
            $item = $byKey[$entry.Key]
            if (-not $item -or -not $item.Managed) { continue }

            # Numbered tiers and Off both mean Windows must not launch the entry itself.
            $windowsMustSkip = ($entry.Tier -isnot [string]) -or ($entry.Tier -eq 'Off')

            if ($windowsMustSkip -and $item.State -eq 'Enabled') {
                [pscustomobject]@{ Key = $entry.Key; Entry = $item; Action = 'Disable' }
            }
            elseif (-not $windowsMustSkip -and $item.State -eq 'Disabled' -and $entry.Key -in $DisabledByUs) {
                [pscustomobject]@{ Key = $entry.Key; Entry = $item; Action = 'Enable' }
            }
        }
    }
    #endregion

    #region DISCOVERY AND STATE
    # Read-only functions that find startup entries and load saved state.

    # Test whether the current process is elevated.
    function Test-Elevation {
        $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
        $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }

    # Read and validate the editable tier settings.
    function Get-StartupConfig {
        if (-not (Test-Path -LiteralPath $ConfigPath)) { throw "Missing config: $ConfigPath" }

        $config   = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
        $problems = @(Test-StartupConfig $config)
        if ($problems.Count) { throw ("Invalid config {0}:`n  {1}" -f $ConfigPath, ($problems -join "`n  ")) }

        $config
    }

    # Read the raw StartupApproved flag bytes for one entry, or $null when no flag exists.
    function Get-FlagBytes([string]$FlagPath, [string]$Name) {
        $key = Get-Item -LiteralPath $FlagPath -ErrorAction SilentlyContinue
        if (-not $key) { return $null }

        $key.GetValue($Name)
    }

    # Build the record for one Run-key value or Startup-folder file.
    function New-EntryRecord([object]$Source, [string]$Name, [string]$Command) {
        [pscustomobject]@{
            Key      = "$($Source.Id):$Name"
            Name     = $Name
            Source   = $Source.Id
            Kind     = $Source.Kind
            Command  = $Command
            FlagPath = $Source.FlagPath
            Admin    = $Source.Admin
            State    = Get-FlagState (Get-FlagBytes $Source.FlagPath $Name)
            Managed  = $true
        }
    }

    # List the entries of one Run key or Startup folder.
    function Get-SourceEntry([object]$Source) {
        if ($Source.Kind -eq 'RunKey') {
            $key = Get-Item -LiteralPath $Source.Path -ErrorAction SilentlyContinue
            if (-not $key) { return }

            foreach ($name in $key.Property) { New-EntryRecord $Source $name ([string]$key.GetValue($name)) }
            return
        }

        if (-not (Test-Path -LiteralPath $Source.Path)) { return }
        foreach ($file in Get-ChildItem -LiteralPath $Source.Path -File) { New-EntryRecord $Source $file.Name $file.FullName }
    }

    # List enabled non-Microsoft logon tasks, which this script reports but does not change.
    function Get-TaskEntry {
        $tasks = Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object {
            $_.TaskPath -notlike '\Microsoft\*' -and
            $_.State -ne 'Disabled' -and
            ($_.Triggers | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger' })
        }

        foreach ($task in $tasks) {
            # Skip this script's own task and the old Wispr Flow task it replaces.
            $isSelf   = $task.TaskPath -eq $TaskPath -and $task.TaskName -eq $TaskName
            $isLegacy = $task.TaskPath -eq $LegacyTask.Path -and $task.TaskName -eq $LegacyTask.Name
            if ($isSelf -or $isLegacy) { continue }

            $action = $task.Actions | Select-Object -First 1
            [pscustomobject]@{
                Key      = "Task:$($task.TaskPath)$($task.TaskName)"
                Name     = $task.TaskName
                Source   = 'Task'
                Kind     = 'Task'
                Command  = "$($action.Execute) $($action.Arguments)".Trim()
                FlagPath = $null
                Admin    = $false
                State    = 'Enabled'
                Managed  = $false
            }
        }
    }

    # List Store (packaged) app startup tasks that are enabled (State 2 or 4).
    function Get-PackagedEntry {
        $root = 'HKCU:\Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData'
        if (-not (Test-Path -LiteralPath $root)) { return }

        foreach ($app in Get-ChildItem -LiteralPath $root) {
            foreach ($task in Get-ChildItem -LiteralPath $app.PSPath -ErrorAction SilentlyContinue) {
                $state = (Get-ItemProperty -LiteralPath $task.PSPath -ErrorAction SilentlyContinue).State
                if ($state -notin 2, 4) { continue }

                [pscustomobject]@{
                    Key      = "Packaged:$($app.PSChildName):$($task.PSChildName)"
                    Name     = "$($app.PSChildName) / $($task.PSChildName)"
                    Source   = 'Packaged'
                    Kind     = 'Packaged'
                    Command  = '(toggle in Settings > Apps > Startup)'
                    FlagPath = $null
                    Admin    = $false
                    State    = 'Enabled'
                    Managed  = $false
                }
            }
        }
    }

    # List startup entries; -ManagedOnly skips the slower task and packaged-app scans.
    function Get-StartupEntry([switch]$ManagedOnly) {
        foreach ($source in $Sources) { Get-SourceEntry $source }
        if ($ManagedOnly) { return }

        Get-TaskEntry
        Get-PackagedEntry
    }

    # Load saved state: when entries were first seen, which flags this script disabled, and which entries were announced.
    function Get-OrchestratorState {
        $state = @{ FirstSeen = @{}; DisabledByUs = @(); Notified = @() }
        if (-not (Test-Path -LiteralPath $StatePath)) { return $state }

        # A damaged state file only costs history, so fall back to an empty state.
        try {
            $saved = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json -AsHashtable
            foreach ($name in @($state.Keys)) {
                if ($saved.ContainsKey($name) -and $null -ne $saved[$name]) { $state[$name] = $saved[$name] }
            }
        }
        catch { Write-StartupLog "State file unreadable, starting fresh: $($_.Exception.Message)" }

        $state
    }
    #endregion

    #region ACTIONS AND OUTPUT

    # Persist saved state, except during a -WhatIf preview.
    function Save-OrchestratorState([hashtable]$State) {
        if ($WhatIfPreference) { return }

        New-Item -ItemType Directory -Path $StateRoot -Force | Out-Null
        $State | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $StatePath -Encoding utf8
    }

    # Append a timestamped line to the launch log.
    function Write-StartupLog([string]$Message) {
        if ($WhatIfPreference) { return }

        New-Item -ItemType Directory -Path $StateRoot -Force | Out-Null
        Write-CMTraceLog -Message $Message -Path $LogPath -Component 'Startup orchestrator'
    }

    # Record the first time each discovered entry was seen.
    function Update-FirstSeen([hashtable]$State, [object[]]$Present) {
        foreach ($item in $Present) {
            if (-not $State.FirstSeen.ContainsKey($item.Key)) { $State.FirstSeen[$item.Key] = [datetime]::UtcNow.ToString('o') }
        }
    }

    # Write one entry's StartupApproved flag.
    function Set-EntryFlag([object]$Entry, [bool]$Disabled) {
        if (-not (Test-Path -LiteralPath $Entry.FlagPath)) { New-Item -Path $Entry.FlagPath -Force | Out-Null }

        $time = if ($Disabled) { [datetime]::UtcNow.ToFileTimeUtc() } else { 0 }
        Set-ItemProperty -LiteralPath $Entry.FlagPath -Name $Entry.Name -Value (New-FlagBytes $Disabled $time) -Type Binary
    }

    # Bring Windows flags in line with the config, skipping machine-wide entries when not elevated.
    function Sync-EntryFlag {
        [CmdletBinding(SupportsShouldProcess)]
        param([object]$Config, [object[]]$Present, [hashtable]$State)

        $isAdmin    = Test-Elevation
        $actions    = @(Get-FlagAction $Config $Present @($State.DisabledByUs))
        $needsAdmin = [Collections.Generic.List[string]]::new()
        $changed    = [Collections.Generic.List[string]]::new()

        foreach ($action in $actions) {
            # Machine-wide flags need an elevated shell; report them instead of failing.
            if ($action.Entry.Admin -and -not $isAdmin) { $needsAdmin.Add($action.Key); continue }
            if (-not $PSCmdlet.ShouldProcess($action.Key, "$($action.Action) Windows startup flag")) { continue }

            $disable = $action.Action -eq 'Disable'
            Set-EntryFlag $action.Entry $disable
            $changed.Add("$($action.Action) $($action.Key)")

            # Remember what this script disabled so Leave and -Unregister can undo exactly that.
            if ($disable -and $action.Key -notin @($State.DisabledByUs)) { $State.DisabledByUs = @($State.DisabledByUs) + $action.Key }
            if (-not $disable) { $State.DisabledByUs = @($State.DisabledByUs | Where-Object { $_ -ne $action.Key }) }
        }

        [pscustomobject]@{ Planned = $actions.Count; Changed = @($changed); NeedsElevation = @($needsAdmin) }
    }

    # Start one entry the way Windows would: the shortcut itself, or the Run command with its arguments.
    function Start-StartupEntry([object]$Entry) {
        if ($Entry.Kind -eq 'StartupFolder') { Start-Process -FilePath $Entry.Command; return }

        $parts  = Split-CommandLine $Entry.Command
        $params = @{ FilePath = $parts.Path }
        if ($parts.Arguments) { $params.ArgumentList = $parts.Arguments }

        # Run from the program's own folder so no process holds the OneDrive script folder open.
        $folder = Split-Path -Path $parts.Path -Parent
        if ($folder -and (Test-Path -LiteralPath $folder)) { $params.WorkingDirectory = $folder }

        Start-Process @params
    }

    # Load the small Win32 helper that finds and minimizes top-level windows.
    function Initialize-WindowApi {
        if ('StartupOrchestrator.WindowApi' -as [type]) { return }

        Add-Type -Namespace StartupOrchestrator -Name WindowApi -MemberDefinition @'
            private delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
            [System.Runtime.InteropServices.DllImport("user32.dll")] private static extern bool EnumWindows(EnumProc proc, IntPtr lParam);
            [System.Runtime.InteropServices.DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
            [System.Runtime.InteropServices.DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hWnd);
            [System.Runtime.InteropServices.DllImport("user32.dll")] private static extern int GetWindowTextLength(IntPtr hWnd);
            [System.Runtime.InteropServices.DllImport("user32.dll")] private static extern IntPtr GetWindow(IntPtr hWnd, uint command);
            [System.Runtime.InteropServices.DllImport("user32.dll")] private static extern bool ShowWindow(IntPtr hWnd, int command);
            [System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
            [System.Runtime.InteropServices.DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();

            // Process id that owns the window in the foreground, or 0 when there is none.
            public static uint ForegroundProcessId() {
                uint owner = 0;
                GetWindowThreadProcessId(GetForegroundWindow(), out owner);
                return owner;
            }

            // Visible, titled, unowned top-level windows that belong to any of the given processes.
            public static IntPtr[] FindWindows(uint[] processIds) {
                var found = new System.Collections.Generic.List<IntPtr>();
                EnumWindows((hWnd, lParam) => {
                    uint owner;
                    GetWindowThreadProcessId(hWnd, out owner);
                    if (Array.IndexOf(processIds, owner) >= 0 && IsWindowVisible(hWnd) && GetWindowTextLength(hWnd) > 0 && GetWindow(hWnd, 4) == IntPtr.Zero) { found.Add(hWnd); }
                    return true;
                }, IntPtr.Zero);
                return found.ToArray();
            }

            // SW_SHOWMINNOACTIVE: minimize without activating the window or stealing focus.
            public static void Minimize(IntPtr hWnd) { ShowWindow(hWnd, 7); }
'@
    }

    # List processes that started within the last few seconds, for the log.
    function Get-RecentProcess([double]$WithinSeconds) {
        $cutoff = (Get-Date).AddSeconds(-$WithinSeconds)

        # Protected processes refuse to report a start time; skip them.
        Get-Process -ErrorAction SilentlyContinue | ForEach-Object {
            try { if ($_.StartTime -ge $cutoff) { [pscustomobject]@{ Name = $_.ProcessName; StartTime = $_.StartTime } } }
            catch { }
        }
    }

    # Summarize processes by name: how many started and when the first did, in seconds on the launch clock.
    function Format-RecentProcess([object[]]$Process, [datetime]$ClockStart) {
        $parts = $Process |
            Sort-Object StartTime |
            Group-Object Name |
            ForEach-Object { '{0} x{1} @{2:N1}s' -f $_.Name, $_.Count, ($_.Group[0].StartTime - $ClockStart).TotalSeconds }

        $parts -join '; '
    }

    # Name of the process that owns the foreground window, or 'none'.
    function Get-ForegroundProcessName {
        $id = [StartupOrchestrator.WindowApi]::ForegroundProcessId()
        if (-not $id) { return 'none' }

        $name = (Get-Process -Id $id -ErrorAction SilentlyContinue).ProcessName
        if ($name) { $name } else { "pid $id" }
    }

    # Check each pending target once: minimize its window if it opened, or drop the target when its watch time is over.
    function Step-WindowWatch([Collections.Generic.List[object]]$Pending, [Diagnostics.Stopwatch]$Clock) {
        foreach ($target in @($Pending)) {
            $ids     = @(Get-Process -Name $target.ProcessName -ErrorAction SilentlyContinue | ForEach-Object { [uint32]$_.Id })
            $windows = @([StartupOrchestrator.WindowApi]::FindWindows($ids) | Where-Object { -not [StartupOrchestrator.WindowApi]::IsIconic($_) })

            # Minimize any window that is showing normally, log what was starting around then, and stop watching this app.
            if ($windows.Count) {
                $foreground = Get-ForegroundProcessName
                $windows | ForEach-Object { [StartupOrchestrator.WindowApi]::Minimize($_) }

                $seen = $Clock.Elapsed.TotalSeconds
                Write-StartupLog ('Minimized {0} window (at {1:N1}s, {2:N1}s after launch)' -f $target.Key, $seen, ($seen - $target.LaunchedAt))

                $recent = Format-RecentProcess @(Get-RecentProcess 20) ((Get-Date) - $Clock.Elapsed)
                Write-StartupLog ('  Window context: foreground was {0}; started in the last 20s: {1}' -f $foreground, $recent)
                [void]$Pending.Remove($target)
            }
            elseif ($Clock.Elapsed.TotalSeconds -ge $target.Deadline) {
                Write-StartupLog "No window to minimize for $($target.Key) before its watch time ended."
                [void]$Pending.Remove($target)
            }
        }
    }

    # Wait until a launch is due, checking the watch list every quarter second so windows are caught as they open.
    function Wait-UntilDue([double]$DueSeconds, [Diagnostics.Stopwatch]$Clock, [Collections.Generic.List[object]]$Pending) {
        while (($remaining = $DueSeconds - $Clock.Elapsed.TotalSeconds) -gt 0) {
            if ($Pending.Count) { Step-WindowWatch $Pending $Clock }
            Start-Sleep -Milliseconds ([int][math]::Min(250, [math]::Ceiling($remaining * 1000)))
        }
    }

    # Keep watching after the last launch until every target's window is minimized or its watch time runs out.
    function Invoke-WindowMinimize([Collections.Generic.List[object]]$Pending, [Diagnostics.Stopwatch]$Clock) {
        # Poll every quarter second; a window is minimized a single time so a deliberate reopen is left alone.
        while ($Pending.Count) {
            Step-WindowWatch $Pending $Clock
            if ($Pending.Count) { Start-Sleep -Milliseconds 250 }
        }
    }

    # Display a Windows toast, with a button that opens the log, through a hidden Windows PowerShell host.
    function Show-StartupToast([string]$Title, [string]$Message) {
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

    # Print the launch timeline.
    function Show-LaunchPlan([object[]]$Plan) {
        if (-not $Plan.Count) { Write-Host 'No entries are assigned to a tier.'; return }

        $Plan |
            Select-Object @{ n = 'Due (s)'; e = { $_.DueSeconds } }, @{ n = 'Tier'; e = { "$($_.Tier) $($_.TierName)" } }, Name, @{ n = 'Source'; e = { $_.Entry.Source } }, @{ n = 'Windows flag'; e = { $_.Entry.State } } |
            Format-Table -AutoSize |
            Out-Host
    }
    #endregion

    #region ORCHESTRATION

    # Print the tier timeline, off and leave counts, and anything unassigned or missing.
    function Show-StartupReport {
        $config  = Get-StartupConfig
        $present = @(Get-StartupEntry)
        $state   = Get-OrchestratorState
        $diff    = Compare-StartupEntry $config $present
        $plan    = Get-LaunchPlan $config $present

        Write-Host "`nLaunch timeline (seconds after the task starts at logon)" -ForegroundColor Cyan
        Show-LaunchPlan $plan

        # Off entries stay disabled, Leave entries are unmanaged; show both so nothing is hidden.
        $off   = @($config.Entries | Where-Object { $_.Tier -is [string] -and $_.Tier -eq 'Off' })
        $leave = @($config.Entries | Where-Object { $_.Tier -is [string] -and $_.Tier -eq 'Leave' })
        Write-Host "Off ($($off.Count)): never launched" -ForegroundColor Cyan
        $off | ForEach-Object { Write-Host ("  {0}  {1}" -f $_.Key, $_.Note) }
        Write-Host "`nLeave ($($leave.Count)): Windows or the vendor keeps launching these" -ForegroundColor Cyan
        $leave | ForEach-Object { Write-Host ("  {0}" -f $_.Key) }

        # Unassigned entries are new apps; they still start the way Windows starts them until assigned.
        Write-Host "`nUnassigned ($($diff.Unassigned.Count)): not in the config yet" -ForegroundColor Cyan
        foreach ($item in $diff.Unassigned) {
            $seen = if ($state.FirstSeen.ContainsKey($item.Key)) { ([datetime]$state.FirstSeen[$item.Key]).ToLocalTime().ToString('yyyy-MM-dd') } else { 'not recorded yet' }
            Write-Host ("  {0}  [{1}, first seen {2}]" -f $item.Key, $item.State, $seen)
        }
        if ($diff.Unassigned.Count) { Write-Host '  Run with -Adopt to add them as Leave, then edit their Tier.' }

        # Missing entries were uninstalled or renamed; they are skipped at launch.
        Write-Host "`nMissing ($($diff.Missing.Count)): in the config but not found" -ForegroundColor Cyan
        $diff.Missing | ForEach-Object { Write-Host "  $_" }

        # Pending flag changes show what -Apply would do.
        $pending = @(Get-FlagAction $config $present @($state.DisabledByUs))
        Write-Host "`nPending flag changes: $($pending.Count) (run with -Apply)" -ForegroundColor Cyan
        $pending | ForEach-Object { Write-Host ("  {0} {1}{2}" -f $_.Action, $_.Key, $(if ($_.Entry.Admin) { '  (needs an elevated shell)' } else { '' })) }
    }

    # Disable the Windows flags, register the logon task, and retire the old Wispr Flow task.
    function Invoke-StartupApply {
        [CmdletBinding(SupportsShouldProcess)]
        param()

        $config  = Get-StartupConfig
        $present = @(Get-StartupEntry)
        $state   = Get-OrchestratorState

        # Register the task first so a failure leaves Windows launching everything as before.
        Register-StartupOrchestratorTask
        $result = Sync-EntryFlag -Config $config -Present $present -State $state
        Remove-LegacyTask

        Update-FirstSeen $state $present
        Save-OrchestratorState $state

        Write-Host "Flag changes: $($result.Changed.Count) of $($result.Planned) planned."
        $result.Changed | ForEach-Object { Write-Host "  $_" }

        # Machine-wide entries need one elevated pass; say which ones were skipped.
        if ($result.NeedsElevation.Count) {
            Write-Host "`n$($result.NeedsElevation.Count) machine-wide entries need an elevated shell:" -ForegroundColor Yellow
            $result.NeedsElevation | ForEach-Object { Write-Host "  $_" }
            Write-Host "Run: sudo pwsh -File `"$PSCommandPath`" -Apply" -ForegroundColor Yellow
        }
    }

    # Launch each managed entry when its tier delay elapses, then announce any new entries.
    function Invoke-StartupLaunch {
        [CmdletBinding(SupportsShouldProcess)]
        param()

        $clock   = [Diagnostics.Stopwatch]::StartNew()
        $config  = Get-StartupConfig
        $present = @(Get-StartupEntry -ManagedOnly)
        $state   = Get-OrchestratorState
        $plan    = Get-LaunchPlan $config $present

        # A preview prints the timeline and starts nothing.
        if ($WhatIfPreference) { Show-LaunchPlan $plan; return }

        # Re-assert disabled flags first so Windows does not start managed apps itself.
        $sync = Sync-EntryFlag -Config $config -Present $present -State $state
        if ($sync.NeedsElevation.Count) { Write-StartupLog "Flags need an elevated -Apply: $($sync.NeedsElevation -join ', ')" }
        Write-StartupLog "Launch started: $($plan.Count) entries, $($sync.Changed.Count) flag(s) re-asserted."

        # Start each entry at its due time; one failure never blocks the rest.
        $watchList = [Collections.Generic.List[object]]::new()
        foreach ($item in $plan) {
            Wait-UntilDue $item.DueSeconds $clock $watchList

            try {
                Start-StartupEntry $item.Entry
                Write-StartupLog ('Started {0} (tier {1}, due {2}s, at {3:N1}s)' -f $item.Key, $item.Tier, $item.DueSeconds, $clock.Elapsed.TotalSeconds)
            }
            catch { Write-StartupLog "FAILED $($item.Key): $($_.Exception.Message)"; continue }

            # Queue entries that ask for their window to be minimized; the watching happens after every launch is done.
            if ($item.MinimizeSeconds -le 0) { continue }

            $processName = Get-LaunchProcessName $item.Entry
            if (-not $processName) { Write-StartupLog "MinimizeWindowSeconds needs a Run-key entry: $($item.Key)"; continue }

            # Watching starts now, during the waits for later launches, so the window is caught when it opens.
            Initialize-WindowApi
            $launchedAt = $clock.Elapsed.TotalSeconds
            $watchList.Add([pscustomobject]@{ Key = $item.Key; ProcessName = $processName; LaunchedAt = $launchedAt; Deadline = $launchedAt + $item.MinimizeSeconds })
        }

        # Scan everything last, so the slower task scan never delays a launch.
        $all   = @(Get-StartupEntry)
        $diff  = Compare-StartupEntry $config $all
        $fresh = @($diff.Unassigned | Where-Object { $_.Key -notin @($state.Notified) })
        Update-FirstSeen $state $all

        if ($fresh.Count -and $config.NotifyOnNewEntries) {
            $names = ($fresh | Select-Object -First 5 | ForEach-Object { $_.Name }) -join ', '
            Show-StartupToast 'New startup entries' "$($fresh.Count) not in StartupOrchestrator.json: $names. Run Invoke-StartupOrchestrator.ps1 to review."
            Write-StartupLog "New unassigned entries: $(($fresh | ForEach-Object { $_.Key }) -join '; ')"
            $state.Notified = @($state.Notified) + @($fresh | ForEach-Object { $_.Key })
        }

        Save-OrchestratorState $state

        # Finish watching last: it can wait for a slow app to open its window without delaying the saved state.
        Invoke-WindowMinimize $watchList $clock
    }

    # Add every unassigned entry to the JSON as Leave so only the tier needs editing.
    function Add-UnassignedEntry {
        [CmdletBinding(SupportsShouldProcess)]
        param()

        $config  = Get-StartupConfig
        $present = @(Get-StartupEntry)
        $diff    = Compare-StartupEntry $config $present

        if (-not $diff.Unassigned.Count) { Write-Host 'No unassigned entries.'; return }

        # Append each unassigned entry as Leave, noting when it was adopted.
        $today = (Get-Date).ToString('yyyy-MM-dd')
        $added = foreach ($item in $diff.Unassigned) { [pscustomobject]@{ Key = $item.Key; Tier = 'Leave'; Note = "Adopted $today" } }
        $config.Entries = @($config.Entries) + @($added)

        if ($PSCmdlet.ShouldProcess($ConfigPath, "Add $(@($added).Count) entries as Leave")) {
            ConvertTo-StartupConfigJson $config | Set-Content -LiteralPath $ConfigPath -Encoding utf8
        }
        $added | ForEach-Object { Write-Host "Adopted $($_.Key)" }
    }

    # Register the logon task for the current user, unelevated so launched apps are not elevated.
    function Register-StartupOrchestratorTask {
        [CmdletBinding(SupportsShouldProcess)]
        param()

        $exe       = (Get-Command pwsh.exe -ErrorAction Stop).Source
        $user      = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $conhost   = Join-Path $env:SystemRoot 'System32\conhost.exe'
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
        $trigger   = New-ScheduledTaskTrigger -AtLogOn -User $user

        # No time limit: Task Scheduler stops everything a task launched when its limit expires.
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)

        # Launch through a headless console host so no window appears.
        $action = New-ScheduledTaskAction -Execute $conhost -Argument "--headless `"$exe`" -NoProfile -File `"$PSCommandPath`" -Launch"
        if (-not $PSCmdlet.ShouldProcess("$TaskPath$TaskName", 'Register logon task')) { return }

        Register-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null

        $task = Get-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -ErrorAction Stop
        if ($task.Principal.RunLevel -ne 'Limited') { throw "Task registered with elevated rights: $TaskPath$TaskName" }
        Write-Host "Registered $TaskPath$TaskName (at logon, not elevated)."
    }

    # Remove the dedicated Wispr Flow task now that the orchestrator starts it.
    function Remove-LegacyTask {
        [CmdletBinding(SupportsShouldProcess)]
        param()

        $task = Get-ScheduledTask -TaskPath $LegacyTask.Path -TaskName $LegacyTask.Name -ErrorAction SilentlyContinue
        if (-not $task) { return }

        if ($PSCmdlet.ShouldProcess("$($LegacyTask.Path)$($LegacyTask.Name)", 'Remove replaced task')) {
            Unregister-ScheduledTask -TaskPath $LegacyTask.Path -TaskName $LegacyTask.Name -Confirm:$false
            Write-Host "Removed $($LegacyTask.Path)$($LegacyTask.Name)."
        }
    }

    # Remove the task and put back the flags this script disabled.
    function Unregister-StartupOrchestrator {
        [CmdletBinding(SupportsShouldProcess)]
        param()

        $state   = Get-OrchestratorState
        $present = @(Get-StartupEntry -ManagedOnly)
        $isAdmin = Test-Elevation

        # Re-enable only entries this script disabled; ones already off before it stay off.
        foreach ($key in @($state.DisabledByUs)) {
            $item = $present | Where-Object { $_.Key -eq $key }
            if (-not $item) { continue }
            if ($item.Admin -and -not $isAdmin) { Write-Host "Needs an elevated shell to re-enable: $key" -ForegroundColor Yellow; continue }

            if ($PSCmdlet.ShouldProcess($key, 'Re-enable Windows startup flag')) {
                Set-EntryFlag $item $false
                $state.DisabledByUs = @($state.DisabledByUs | Where-Object { $_ -ne $key })
            }
        }

        if ($PSCmdlet.ShouldProcess("$TaskPath$TaskName", 'Unregister logon task')) {
            Unregister-ScheduledTask -TaskPath $TaskPath -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
        }
        Save-OrchestratorState $state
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
