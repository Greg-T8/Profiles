<#
.SYNOPSIS
    Restore projects, personal folders, and app settings from the rebuild backup.

.DESCRIPTION
    Copies folders and files saved by Backup-RebuildData.ps1 back into the user
    profile, then imports registry settings for the kept apps. Personal folders
    and projects only gain missing files. App settings replace the defaults that
    a fresh installation created, and those defaults are renamed, never deleted.
    An app folder that was already restored is skipped, so the script can be
    rerun. Use -Name to restore selected items, and -WhatIf to preview changes.

.CONTEXT
    Workstation rebuild: restore phase, run on the new installation after apps
    are installed and closed, and before links are restored.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: Restore-RebuildSetting.ps1
    Last Modified: 2026-12-24
    Revision History:
        2026-12-24 - Leave out a taskbar value that Windows protects
        2026-12-24 - Initial version
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$BackupPath = 'D:\RebuildBackup',

    # Limit the run to items whose path matches any of these wildcard patterns
    [string[]]$Name = '*',

    [string]$ProfilePath = $env:USERPROFILE
)

# Folders that hold the user's own files, where existing files always win
$MergedFolders = @(
    'Desktop', 'Documents', 'Downloads', 'Music', 'Pictures', 'Videos', 'Saved Games'
    'OneNote Backups', 'Snagit Captures', 'LocalCode', 'AppData\Local\GregTate'
)

# Backed up for reference, but restored by another script or by hand
$SkippedFolders = @(
    'AppData\Local\Microsoft\Windows\Fonts'
    'AppData\Roaming\Microsoft\Internet Explorer\Quick Launch\User Pinned'
    'AppData\Roaming\Microsoft\Windows\Start Menu'
)

# Registry files that are safe to import on a new installation
$RegistryFiles = @(
    '7-Zip', 'Brother', 'Devolutions', 'HWiNFO64', 'Omnissa', 'PFU', 'Razer', 'Sysinternals', 'TechSmith'
    'Microsoft-Windows-CurrentVersion-Explorer-Advanced'
)

# Taskbar value that Windows blocks scripts from setting, which fails the import
$ProtectedValue = '"TaskbarDa"='

# Records completed app folders, so a rerun does not replace newer settings
$MarkerPath = Join-Path $ProfilePath 'AppData\Local\GregTate\rebuild-restored.txt'

# Suffix for defaults that are moved out of the way
$BackupSuffix = '.pre-rebuild-{0}' -f (Get-Date -Format 'yyyyMMdd-HHmmss')

$Main = {
    . $Helpers

    Get-FolderDefinition | ForEach-Object { Restore-Folder -Folder $_ }
    Get-FileDefinition | ForEach-Object { Restore-File -File $_ }
    Get-RegistryDefinition | ForEach-Object { Import-RegistryFile -File $_ }
}

$Helpers = {
    #region INPUT
    # Find what the backup holds.

    function Test-Selected {
        # Check whether an item matches the requested names
        param([string]$Item)

        @($Name | Where-Object { $Item -like $_ }).Count -gt 0
    }

    function Get-FolderDefinition {
        # Return each backed-up folder with its destination
        $source = Join-Path $PSScriptRoot 'Backup-RebuildData.ps1'
        $tokens = $null
        $errors = $null

        # Read the folder list from the backup script, so the two always agree
        $syntax     = [Management.Automation.Language.Parser]::ParseFile($source, [ref]$tokens, [ref]$errors)
        $assignment = $syntax.Find({
                param($node)
                $node -is [Management.Automation.Language.AssignmentStatementAst] -and "$($node.Left)" -eq '$ProfileFolders'
            }, $true)
        $relative = $assignment.Right.FindAll({ param($node) $node -is [Management.Automation.Language.StringConstantExpressionAst] }, $true).Value

        # LocalCode and script state are stored outside the Profile folder
        $folders = @(
            [pscustomobject]@{ Name = 'LocalCode'; Source = Join-Path $BackupPath 'LocalCode' }
            [pscustomobject]@{ Name = 'AppData\Local\GregTate'; Source = Join-Path $BackupPath 'MaintenanceLogs\GregTate' }
        )
        $folders += $relative |
            Where-Object { $_ -notin $SkippedFolders } |
            ForEach-Object { [pscustomobject]@{ Name = $_; Source = Join-Path $BackupPath 'Profile' $_ } }

        $folders | Where-Object { (Test-Path -LiteralPath $_.Source) -and (Test-Selected $_.Name) }
    }

    function Get-FileDefinition {
        # Return single files that belong in the user profile, except those OneDrive syncs

        # The backup holds one user folder, whose name may differ from the new one
        $root = (Get-ChildItem -LiteralPath (Join-Path $BackupPath 'Files\Users') -Directory | Select-Object -First 1).FullName
        if (-not $root) { return }

        Get-ChildItem -LiteralPath $root -Recurse -File -Force -ErrorAction Ignore |
            ForEach-Object { [pscustomobject]@{ Name = [IO.Path]::GetRelativePath($root, $_.FullName); Source = $_.FullName } } |
            Where-Object { $_.Name -notlike 'OneDrive*' -and (Test-Selected $_.Name) }
    }

    function Get-RegistryDefinition {
        # Return registry files for the kept apps
        $RegistryFiles |
            ForEach-Object { Join-Path $BackupPath 'Registry' "HKCU-Software-$_.reg" } |
            Where-Object { (Test-Path -LiteralPath $_) -and (Test-Selected (Split-Path $_ -Leaf)) }
    }
    #endregion

    #region RESTORE
    # Put files and settings back without deleting anything.

    function New-Result {
        # Return one outcome in the same shape for every item type
        param([string]$Status, [string]$Item)

        [pscustomobject]@{ Status = $Status; Item = $Item }
    }

    function Restore-Folder {
        # Restore one folder by merging it or by replacing app defaults
        param($Folder)

        $destination = Join-Path $ProfilePath $Folder.Name
        $isMerged    = $Folder.Name -in $MergedFolders
        $options     = @('/E', '/COPY:DAT', '/DCOPY:DAT', '/XJ', '/R:1', '/W:1', '/MT:8', '/NP', '/NDL', '/NJH', '/NJS', '/NS', '/NC')

        # Replacing settings twice would discard changes made since the first time
        if (-not $isMerged -and $Folder.Name -in (Get-Content -Path $MarkerPath -ErrorAction Ignore)) {
            return New-Result -Status 'Already restored' -Item $Folder.Name
        }

        # Honor -WhatIf before making any change
        if (-not $PSCmdlet.ShouldProcess($destination, ($isMerged ? 'Add missing files' : 'Replace default settings'))) {
            return New-Result -Status 'Preview only' -Item $Folder.Name
        }

        # A rename fails while the app is running, which protects its files
        if ($isMerged) {
            $options += '/XC', '/XN', '/XO'
        }
        elseif (Test-Path -LiteralPath $destination) {
            try {
                Rename-Item -LiteralPath $destination -NewName ((Split-Path $destination -Leaf) + $BackupSuffix) -ErrorAction Stop
            }
            catch {
                return New-Result -Status 'Failed: close the app and rerun' -Item $Folder.Name
            }
        }

        $output = robocopy $Folder.Source $destination @options

        # Robocopy uses codes of 8 and above for files that failed to copy
        if ($LASTEXITCODE -ge 8) {
            return New-Result -Status "Failed: $($output | Select-String 'ERROR' | Select-Object -First 1)" -Item $Folder.Name
        }

        # Remember app folders so a rerun leaves them alone
        if (-not $isMerged) {
            New-Item -ItemType Directory -Path (Split-Path $MarkerPath) -Force | Out-Null
            Add-Content -Path $MarkerPath -Value $Folder.Name
        }

        New-Result -Status 'Restored' -Item $Folder.Name
    }

    function Restore-File {
        # Restore one settings file unless the new installation already has it
        param($File)

        $destination = Join-Path $ProfilePath $File.Name

        # Keep whatever the new installation already uses
        if (Test-Path -LiteralPath $destination) {
            return New-Result -Status 'Skipped: file already exists' -Item $File.Name
        }

        # Honor -WhatIf before making any change
        if (-not $PSCmdlet.ShouldProcess($destination, 'Restore file')) {
            return New-Result -Status 'Preview only' -Item $File.Name
        }

        New-Item -ItemType Directory -Path (Split-Path $destination) -Force | Out-Null
        Copy-Item -LiteralPath $File.Source -Destination $destination -ErrorAction Stop
        New-Result -Status 'Restored' -Item $File.Name
    }

    function Import-RegistryFile {
        # Import one registry file, which adds to or updates existing values
        param([string]$File)

        $item = Split-Path $File -Leaf

        # Honor -WhatIf before making any change
        if (-not $PSCmdlet.ShouldProcess($item, 'Import registry settings')) {
            return New-Result -Status 'Preview only' -Item $item
        }

        # Import a temporary copy that leaves out the protected value
        $copy = New-TemporaryFile
        try {
            Get-Content -LiteralPath $File |
                Where-Object { -not $_.StartsWith($ProtectedValue) } |
                Set-Content -LiteralPath $copy -Encoding unicode
            $output = reg.exe import $copy 2>&1
            New-Result -Status ($LASTEXITCODE -eq 0 ? 'Restored' : "Failed: $output") -Item $item
        }
        finally {
            Remove-Item -LiteralPath $copy
        }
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
