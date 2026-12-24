<#
.SYNOPSIS
    Copy projects, settings, logs, and personal folders to another drive.

.DESCRIPTION
    Mirrors LocalCode, personal folders, the settings of apps being kept, and the
    data folders used by the maintenance scripts. It also exports registry
    settings and the event logs that describe past boots. The settings can hold
    credentials, so keep the backup on an encrypted drive. Caches and other files
    that apps recreate are left out. Rerunning copies only what
    changed and removes backup files that no longer exist in the source. The
    script records which Windows installation made the backup, and refuses to
    run from any other, so a new installation cannot overwrite the old data.
    Use -WhatIf to preview changes.

.CONTEXT
    Workstation rebuild: backup phase, run on the old installation. Run it again
    just before the wipe, with OneDrive, VS Code, and other apps closed. Run
    elevated to include the Diagnostics-Performance log.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: Backup-RebuildData.ps1
    Last Modified: 2026-12-24
    Revision History:
        2026-12-24 - Add PowerShell scripts and the Windows PowerShell folder
        2026-12-24 - Add Azure and Microsoft Graph profile settings
        2026-12-24 - Add app settings, registry settings, and personal folders
        2026-12-24 - Initial version
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$BackupPath = 'D:\RebuildBackup'
)

# Stop on errors so a failed safety check prevents any copying
$ErrorActionPreference = 'Stop'

# Identifies the Windows installation that owns the backup
$MarkerPath = Join-Path $BackupPath 'source-installation.json'

# Folders to mirror, each to its own subfolder of the backup
$Folders = @(
    @{ Source = (Join-Path $env:USERPROFILE 'LocalCode'); Destination = 'LocalCode' }
    @{ Source = (Join-Path $env:LOCALAPPDATA '_BackupSpaceTrim'); Destination = 'MaintenanceLogs\_BackupSpaceTrim' }
    @{ Source = (Join-Path $env:LOCALAPPDATA '_BootTimeAnalysis'); Destination = 'MaintenanceLogs\_BootTimeAnalysis' }
    @{ Source = (Join-Path $env:LOCALAPPDATA '_FileHistoryMonitor'); Destination = 'MaintenanceLogs\_FileHistoryMonitor' }
    @{ Source = (Join-Path $env:LOCALAPPDATA '_StartupOrchestrator'); Destination = 'MaintenanceLogs\_StartupOrchestrator' }
    @{ Source = (Join-Path $env:LOCALAPPDATA '_UserPackageAndModuleUpdates'); Destination = 'MaintenanceLogs\_UserPackageAndModuleUpdates' }
    @{ Source = (Join-Path $env:LOCALAPPDATA 'GregTate'); Destination = 'MaintenanceLogs\GregTate' }
)

# Personal folders and app settings, relative to the user profile
$ProfileFolders = @(
    'Desktop', 'Documents', 'Downloads', 'Music', 'Pictures', 'Videos', 'Saved Games'
    'OneNote Backups', 'Snagit Captures'
    '.agents', '.aws', '.claude', '.codex', '.config', '.copilot', '.kube'
    '.posh\PowerShell\Scripts', '.posh\WindowsPowerShell'
    'AppData\Local\Devolutions'
    'AppData\Local\herdr'
    'AppData\Local\Microsoft\PowerShell\secretmanagement'
    'AppData\Local\Microsoft\PowerToys'
    'AppData\Local\Microsoft\Windows\Fonts'
    'AppData\Local\OpenTokenUsage'
    'AppData\Local\PFU'
    'AppData\Local\Programs\herdr-app'
    'AppData\Local\Programs\herdr-core'
    'AppData\Local\Razer'
    'AppData\Local\TechSmith'
    'AppData\Roaming\Claude'
    'AppData\Roaming\Code\User'
    'AppData\Roaming\com.poweruserz.opentokenusage'
    'AppData\Roaming\draw.io'
    'AppData\Roaming\GitHub CLI'
    'AppData\Roaming\herdr'
    'AppData\Roaming\Microsoft\Document Building Blocks'
    'AppData\Roaming\Microsoft\Internet Explorer\Quick Launch\User Pinned'
    'AppData\Roaming\Microsoft\Signatures'
    'AppData\Roaming\Microsoft\Templates'
    'AppData\Roaming\Microsoft\UProof'
    'AppData\Roaming\Microsoft\Windows\Start Menu'
    'AppData\Roaming\Omnissa'
    'AppData\Roaming\PFU'
    'AppData\Roaming\PowerPanelPersonal'
    'AppData\Roaming\razerappengine'
    'AppData\Roaming\StorageExplorer'
    'AppData\Roaming\TechSmith'
    'AppData\Roaming\TrafficMonitor'
    'AppData\Roaming\Wispr Flow'
)

# Single files that hold settings
$SettingFiles = @(
    (Join-Path $env:USERPROFILE '.claude.json')
    (Join-Path $env:USERPROFILE '.npmrc')
    (Join-Path $env:USERPROFILE '.wslconfig')
    (Join-Path $env:USERPROFILE '.posh\PowerShell\powershell.config.json')
    (Join-Path $env:LOCALAPPDATA 'Microsoft\Office\*.officeUI')
    (Join-Path $env:ProgramFiles 'HWiNFO64\HWiNFO64.INI')
    (Join-Path $env:ProgramFiles 'HWiNFO64\HWiNFO64_KEY.txt')

    # Azure and Graph profiles, without sign-in files that only work on this installation
    (Join-Path $env:USERPROFILE '.azure\config')
    (Join-Path $env:USERPROFILE '.azure\profiles\*\config')
    (Join-Path $env:USERPROFILE '.mg\profiles\*\mg.context.json')
    (Join-Path $env:USERPROFILE 'OneDrive\Apps\PowerShell\PersonalConfig.psd1')
    (Join-Path $env:USERPROFILE 'OneDrive - Quisitive\Code\PowerShell\Config\WorkConfig.psd1')

    (Join-Path $env:SystemRoot 'System32\drivers\etc\hosts')
)

# Registry settings for kept apps, startup, and File Explorer
$RegistryKeys = @(
    'HKCU\Software\7-Zip'
    'HKCU\Software\Brother'
    'HKCU\Software\Devolutions'
    'HKCU\Software\HWiNFO64'
    'HKCU\Software\Omnissa'
    'HKCU\Software\PFU'
    'HKCU\Software\Razer'
    'HKCU\Software\Sysinternals'
    'HKCU\Software\TechSmith'
    'HKCU\Environment'
    'HKCU\Software\Microsoft\Windows\CurrentVersion\Run'
    'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced'
    'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved'
    'HKLM\Software\Microsoft\Windows\CurrentVersion\Run'
)

# Folders that apps rebuild or download again
$ExcludedFolders = @(
    'Cache', 'Code Cache', 'GPUCache', 'CachedData', 'DawnCache', 'DawnGraphiteCache', 'DawnWebGPUCache'
    'WebView2Cache', 'Service Worker', 'Crashpad', 'CrashDumps', 'node_modules'
    (Join-Path $env:USERPROFILE '.codex\packages')
    (Join-Path $env:USERPROFILE '.codex\cache')
    (Join-Path $env:USERPROFILE '.codex\.tmp')
    (Join-Path $env:USERPROFILE '.copilot\pkg')
    (Join-Path $env:APPDATA 'Claude\claude-code')
)

# Event logs that hold boot, sign-in, and reliability history
$EventLogs = @(
    'System'
    'Application'
    'Microsoft-Windows-User Profile Service/Operational'
    'Microsoft-Windows-Shell-Core/Operational'
    'Microsoft-Windows-Diagnostics-Performance/Operational'
)

$Main = {
    . $Helpers

    Confirm-SourceInstallation
    $Folders | ForEach-Object { Copy-Folder -Folder $_ }
    Get-ProfileFolder | ForEach-Object { Copy-Folder -Folder $_ -Exclude $ExcludedFolders }
    $SettingFiles | ForEach-Object { Copy-SettingFile -Path $_ }
    $RegistryKeys | ForEach-Object { Export-RegistryKey -Key $_ }
    $EventLogs | ForEach-Object { Export-EventLog -LogName $_ }
}

$Helpers = {
    #region SAFETY
    # Prevent another installation from replacing the backup.

    function Confirm-SourceInstallation {
        # Record this installation on the first run and require it afterward
        $version = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
        $current = [pscustomobject]@{
            ComputerName = $env:COMPUTERNAME
            InstallDate  = [string]$version.InstallDate
            Build        = '{0}.{1}' -f $version.CurrentBuild, $version.UBR
        }

        # Refuse to continue when a different installation made the backup
        if (Test-Path $MarkerPath) {
            $recorded = Get-Content -Path $MarkerPath -Raw | ConvertFrom-Json

            if ($recorded.InstallDate -ne $current.InstallDate) {
                throw "Another Windows installation made the backup in $BackupPath. Nothing was changed."
            }
        }
        elseif ($PSCmdlet.ShouldProcess($MarkerPath, 'Record this installation')) {
            New-Item -ItemType Directory -Path $BackupPath -Force | Out-Null
            $current | ConvertTo-Json | Set-Content -Path $MarkerPath
        }
    }
    #endregion

    #region BACKUP
    # Mirror folders and export registry settings and event logs.

    function Get-ProfileFolder {
        # Return the profile folders that exist, with their backup locations
        $ProfileFolders |
            Where-Object { Test-Path -LiteralPath (Join-Path $env:USERPROFILE $_) } |
            ForEach-Object {
                @{ Source = (Join-Path $env:USERPROFILE $_); Destination = (Join-Path 'Profile' $_) }
            }
    }

    function Copy-SettingFile {
        # Copy matching files, keeping their path below the drive letter
        param([string]$Path)

        Get-Item -Path $Path -Force -ErrorAction Ignore | ForEach-Object {
            $destination = Join-Path $BackupPath 'Files' ($_.FullName -replace '^[A-Za-z]:\\', '')
            $status      = 'Preview only'

            # Report a failure for this file and let the others continue
            if ($PSCmdlet.ShouldProcess($destination, "Copy $($_.FullName)")) {
                try {
                    New-Item -ItemType Directory -Path (Split-Path $destination) -Force | Out-Null
                    Copy-Item -LiteralPath $_.FullName -Destination $destination -Force
                    $status = 'Backed up'
                }
                catch {
                    $status = "Failed: $($_.Exception.Message)"
                }
            }

            [pscustomobject]@{ Status = $status; Item = $_.FullName; Destination = $destination }
        }
    }

    function Export-RegistryKey {
        # Export one registry key and return its outcome
        param([string]$Key)

        $folder      = Join-Path $BackupPath 'Registry'
        $destination = Join-Path $folder (($Key -replace '[\\ ]', '-') + '.reg')
        $status      = 'Skipped: key does not exist'

        # Export only keys that exist, because some apps never create one
        if (Test-Path "Registry::$Key") {
            $status = 'Preview only'

            if ($PSCmdlet.ShouldProcess($destination, "Export $Key")) {
                New-Item -ItemType Directory -Path $folder -Force | Out-Null
                $output = reg.exe export $Key $destination /y 2>&1
                $status = $LASTEXITCODE -eq 0 ? 'Backed up' : "Failed: $output"
            }
        }

        [pscustomobject]@{ Status = $status; Item = $Key; Destination = $destination }
    }

    function Copy-Folder {
        # Mirror one folder and return its outcome
        param([hashtable]$Folder, [string[]]$Exclude)

        $destination = Join-Path $BackupPath $Folder.Destination
        $status      = 'Preview only'

        # A missing or empty source must never clear an earlier backup
        if (-not (Get-ChildItem -LiteralPath $Folder.Source -Force -ErrorAction Ignore | Select-Object -First 1)) {
            $status = 'Skipped: source is missing or empty'
        }
        elseif ($PSCmdlet.ShouldProcess($destination, "Mirror $($Folder.Source)")) {
            $options = @('/MIR', '/COPY:DAT', '/DCOPY:DAT', '/XJ', '/R:1', '/W:1', '/MT:8', '/NP', '/NDL', '/NJH', '/NJS', '/NS', '/NC')

            # Add exclusions only when there are some
            if ($Exclude) { $options += @('/XD') + $Exclude }
            $output = robocopy $Folder.Source $destination @options

            # Robocopy uses codes of 8 and above for files that failed to copy
            $status = $LASTEXITCODE -lt 8 ? 'Backed up' : "Failed: robocopy code $LASTEXITCODE. $($output | Select-String 'ERROR' | Select-Object -First 3)"
        }

        [pscustomobject]@{ Status = $status; Item = $Folder.Source; Destination = $destination }
    }

    function Export-EventLog {
        # Export one event log and return its outcome
        param([string]$LogName)

        $folder      = Join-Path $BackupPath 'EventLogs'
        $destination = Join-Path $folder (($LogName -replace '[/ ]', '-') + '.evtx')
        $status      = 'Preview only'

        # Replace the previous export, because each one holds the whole log
        if ($PSCmdlet.ShouldProcess($destination, "Export $LogName")) {
            New-Item -ItemType Directory -Path $folder -Force | Out-Null
            $output = wevtutil.exe export-log $LogName $destination /overwrite:true 2>&1
            $status = $LASTEXITCODE -eq 0 ? 'Backed up' : "Failed: $output"
        }

        [pscustomobject]@{ Status = $status; Item = $LogName; Destination = $destination }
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
