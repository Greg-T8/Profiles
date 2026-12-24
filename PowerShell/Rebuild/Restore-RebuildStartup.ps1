<#
.SYNOPSIS
    Recreate personal startup entries and scheduled tasks.

.DESCRIPTION
    Adds the startup entries that no installer creates, then registers the
    scheduled tasks saved by Export-RebuildInventory.ps1 for the current user.
    Tasks that watch Windows backups wait until File History is set up. Existing
    entries and tasks are left alone, so the script can be rerun. Use -WhatIf to
    preview changes.

.CONTEXT
    Workstation rebuild: restore phase, run elevated on the new installation
    after settings and links are restored. Afterward, run
    Invoke-StartupOrchestrator.ps1 -Apply to set the startup order.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: Restore-RebuildStartup.ps1
    Last Modified: 2026-12-24
    Revision History:
        2026-12-24 - Register the event alert fully, and leave ZoomIt to PowerToys
        2026-12-24 - Initial version
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$TaskPath = (Join-Path $env:USERPROFILE 'OneDrive\Apps\Rebuild\Inventory\Tasks'),

    [string]$OldProfilePath = 'C:\Users\gregt'
)

# Startup entries that no installer creates
$RunEntries = @(
    @{ Name = 'TrafficMonitor'; Program = (Join-Path $env:USERPROFILE 'OneDrive\Tools\TrafficMonitor\TrafficMonitor.exe') }
    @{ Name = 'HWiNFOAlertRelay'; Program = (Join-Path $env:USERPROFILE 'LocalCode\Projects\HWiNFO\bin\HWiNFOAlertLauncher.exe'); Arguments = '--relay' }
)

# Startup shortcuts that were customized by hand
$Shortcuts = @(
    @{ Name = 'Chrome.lnk'; Program = (Join-Path $env:LOCALAPPDATA 'Google\Chrome\Application\chrome.exe'); Arguments = '--no-startup-window --profile-directory="Default"' }
    @{ Name = 'Wispr Flow.lnk'; Program = (Join-Path $env:LOCALAPPDATA 'WisprFlow\Wispr Flow.exe'); Arguments = '' }
    @{ Name = 'Send to OneNote.lnk'; Program = (Join-Path $env:ProgramFiles 'Microsoft Office\root\Office16\ONENOTEM.EXE'); Arguments = '/tsr' }
)

# Tasks that would raise false alerts before File History is configured
$BackupTaskPattern     = 'File History|Backup Space'
$FileHistoryConfigPath = Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\FileHistory\Configuration\Config1.xml'

# Tasks whose own script also sets up what they need, such as an event source
$SelfRegisteredTasks = @{
    'CriticalEventAlert' = Join-Path $PSScriptRoot '..\Maintenance\Monitor-CriticalEventAlert.ps1'
}

$RunKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'

$Main = {
    . $Helpers

    $RunEntries | ForEach-Object { Restore-RunEntry -Entry $_ }
    $Shortcuts | ForEach-Object { Restore-StartupShortcut -Shortcut $_ }
    Get-ChildItem -Path $TaskPath -Filter '*.xml' -ErrorAction Stop | ForEach-Object { Restore-Task -File $_ }
}

$Helpers = {
    #region STARTUP
    # Recreate registry entries and shortcuts that start programs at sign-in.

    function Restore-RunEntry {
        # Add one startup command when its program exists
        param([hashtable]$Entry)

        $status = 'Created'

        # Never replace an entry that is already there
        if ((Get-Item -Path $RunKey).GetValue($Entry.Name)) {
            $status = 'Already present'
        }
        elseif (-not (Test-Path -LiteralPath $Entry.Program)) {
            $status = 'Waiting: program not found'
        }
        elseif (-not $PSCmdlet.ShouldProcess($Entry.Name, 'Create startup entry')) {
            $status = 'Preview only'
        }
        else {
            $command = ('"{0}" {1}' -f $Entry.Program, $Entry.Arguments).Trim()
            New-ItemProperty -Path $RunKey -Name $Entry.Name -Value $command -PropertyType String | Out-Null
        }

        [pscustomobject]@{ Status = $status; Type = 'Startup entry'; Name = $Entry.Name }
    }

    function Restore-StartupShortcut {
        # Create one Startup folder shortcut when its program exists
        param([hashtable]$Shortcut)

        $path   = Join-Path ([Environment]::GetFolderPath('Startup')) $Shortcut.Name
        $status = 'Created'

        # Never replace a shortcut that is already there
        if (Test-Path -LiteralPath $path) {
            $status = 'Already present'
        }
        elseif (-not (Test-Path -LiteralPath $Shortcut.Program)) {
            $status = 'Waiting: program not found'
        }
        elseif (-not $PSCmdlet.ShouldProcess($Shortcut.Name, 'Create startup shortcut')) {
            $status = 'Preview only'
        }
        else {
            $link            = (New-Object -ComObject WScript.Shell).CreateShortcut($path)
            $link.TargetPath = $Shortcut.Program
            $link.Arguments  = $Shortcut.Arguments
            $link.Save()
        }

        [pscustomobject]@{ Status = $status; Type = 'Startup shortcut'; Name = $Shortcut.Name }
    }
    #endregion

    #region TASKS
    # Register saved tasks for this user and installation.

    function ConvertTo-LocalTask {
        # Point a task definition at the current user, profile, and PowerShell
        param([string]$Xml)

        $sid  = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $text = $Xml -replace '(?<=<UserId>)[^<]+(?=</UserId>)', $sid

        # Match whole folder names, without treating the path as a pattern
        $text = $text -replace ([regex]::Escape($OldProfilePath) + '(?=\\)'), $env:USERPROFILE.Replace('$', '$$')

        # PowerShell may be installed differently than it was before
        $oldShell = [regex]::Match($text, '[A-Za-z]:\\[^"<>]+\\pwsh\.exe').Value
        if ($oldShell -and -not (Test-Path -LiteralPath $oldShell)) {
            $text = $text.Replace($oldShell, (Get-Command -Name pwsh.exe -ErrorAction Stop).Source)
        }

        $text
    }

    function Get-TaskBlocker {
        # Explain why a task should not be registered yet, or return nothing
        param([string]$Name, [string]$Xml)

        # Backup tasks have nothing to watch until File History exists
        if ($Name -match $BackupTaskPattern -and -not (Test-Path $FileHistoryConfigPath)) {
            return 'Waiting: set up File History first'
        }

        # A task that points at a missing script or program would fail each time
        $files = [regex]::Matches($Xml, '[A-Za-z]:\\[^"<>]+\.(ps1|exe)').Value | Select-Object -Unique
        $lost  = $files | Where-Object { -not (Test-Path -LiteralPath $_) } | Select-Object -First 1
        if ($lost) { return "Waiting: $lost not found" }
    }

    function Restore-Task {
        # Register one saved task and return its outcome
        param([IO.FileInfo]$File)

        $status = 'Created'
        $name   = $File.BaseName

        # Report a failure for this task and let the others continue
        try {
            $xml     = ConvertTo-LocalTask -Xml (Get-Content -LiteralPath $File.FullName -Raw)
            $uri     = ([xml]$xml).Task.RegistrationInfo.URI
            $folder  = $uri ? $uri.Substring(0, $uri.LastIndexOf('\') + 1) : '\'
            $blocker = Get-TaskBlocker -Name $name -Xml $xml

            if (Get-ScheduledTask -TaskName $name -TaskPath $folder -ErrorAction Ignore) {
                $status = 'Already present'
            }
            elseif ($SelfRegisteredTasks[$name]) {
                $status = 'Preview only'
                if ($PSCmdlet.ShouldProcess($name, 'Run its own registration')) {
                    & $SelfRegisteredTasks[$name] -Register -ErrorAction Stop | Out-Host
                    $status = 'Created'
                }
            }
            elseif ($blocker) {
                $status = $blocker
            }
            elseif (-not $PSCmdlet.ShouldProcess($name, 'Register scheduled task')) {
                $status = 'Preview only'
            }
            else {
                Register-ScheduledTask -TaskName $name -TaskPath $folder -Xml $xml -ErrorAction Stop | Out-Null
            }
        }
        catch {
            $status = "Failed: $($_.Exception.Message)"
        }

        [pscustomobject]@{ Status = $status; Type = 'Scheduled task'; Name = $name }
    }
    #endregion
}

try {
    Push-Location -Path $PSScriptRoot
    & $Main
}
finally {
    Pop-Location
}
