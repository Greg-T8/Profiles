<#
.SYNOPSIS
    Catalog installed apps and configuration links before a Windows rebuild.

.DESCRIPTION
    Writes RebuildCatalog.xlsx, where each app can be marked Keep, Drop, or Auto,
    plus the files that the Restore-Rebuild scripts read: apps.json, links.json,
    wsl.json, and copies of VS Code workspace files. Rerunning keeps existing
    decisions and notes, and archives the previous files in the History folder.
    Run it again after changing decisions, so apps.json matches the workbook.
    Links with a missing target are reported but not exported. The script only
    reads system state.

.CONTEXT
    Workstation rebuild: catalog phase, run on the old installation.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: Export-RebuildCatalog.ps1
    Last Modified: 2026-12-24
    Revision History:
        2026-12-24 - Export app decisions, WSL distributions, and workspace files
        2026-12-24 - Initial version
#>

[CmdletBinding()]
param(
    [string]$OutputPath = (Join-Path $env:USERPROFILE 'OneDrive\Apps\Rebuild')
)

# Stop on errors so a partial catalog never replaces a good one
$ErrorActionPreference = 'Stop'

# Output file locations
$WorkbookPath = Join-Path $OutputPath 'RebuildCatalog.xlsx'
$AppsPath     = Join-Path $OutputPath 'apps.json'
$LinksPath    = Join-Path $OutputPath 'links.json'
$WslPath      = Join-Path $OutputPath 'wsl.json'
$HistoryPath  = Join-Path $OutputPath 'History'

# Workspace files are copied from here, keeping their relative paths
$WorkspaceSource = Join-Path $env:USERPROFILE 'LocalCode'
$WorkspacePath   = Join-Path $OutputPath 'Workspaces'

# Worktrees and package folders hold only duplicate workspace files
$IgnoredWorkspacePattern = '\\node_modules\\|\.worktrees\\|\\_claude-worktrees\\|\\\.claude\\worktrees\\'

# Folders to search for links, with the depth that reaches known configuration
$ScanRoots = @(
    @{ Path = $env:USERPROFILE; Depth = 3 }
    @{ Path = $env:APPDATA; Depth = 4 }
    @{ Path = $env:LOCALAPPDATA; Depth = 4 }
    @{ Path = (Join-Path $env:USERPROFILE 'LocalCode'); Depth = 3 }
)

# Links that apps recreate themselves, or that point at transient content
$IgnoredLinkPattern = '\\node_modules\\|\\Temp\\|\\\.cache\\|\\WinGet\\Links\\|\\\.claude\\debug\\|\\\.codex\\packages\\'

# Only links that lead to personal configuration are worth restoring
$PersonalTargetPattern = '\\OneDrive( - [^\\]+)?\\|\\LocalCode\\|\\\.posh\\|\\\.agents\\|\\\.claude\\|\\\.codex\\'

# Packages that Windows, drivers, or other installers bring in
$AutomaticPattern = @(
    '^Microsoft\.(VCRedist|VCLibs|UI\.Xaml|WindowsAppRuntime|DirectX|GameInput|AppInstaller|DotNet\.(DesktopRuntime|Native))'
    'Redistributable|\.Net Native|UI\.Xaml|WindowsAppRuntime|WinAppRuntime|Windows App Runtime|Desktop Runtime'
    'Windows Package Manager Source|Video Extension|Image Extension|Media Extensions|Handwriting|Speech Pack'
    'Engagement Framework|SlimCoreVdi|Teams VDI|Experience Host|Experience Pack|Widgets Platform|Identity Provider'
    'Maintenance Service|Genuine Service|Meeting Add-in|vs_CoreEditorFonts|Compatibility (Fix|Enhancements)'
    'PushNotificationsUtility|Office\.ActionsServer|OneNote Virtual Printer|WSLg Preview|Subsystem for Linux Update'
    'Midi gm\.dls|Windows Security|^Microsoft Defender$|Xbox TCUI|Game Speech Window|PowerToys(\.SparseApp| PowerRename)'
) -join '|'

$Main = {
    . $Helpers

    Initialize-OutputFolder
    $decisions = Get-SavedDecision
    $apps      = Get-AppRecord -Decision $decisions
    $links     = Get-LinkRecord
    $distros   = Get-WslRecord

    Backup-PreviousCatalog
    Export-JsonFile -Record $apps -Path $AppsPath
    Export-JsonFile -Record ($links | Where-Object TargetExists) -Path $LinksPath
    Export-JsonFile -Record $distros -Path $WslPath
    $workspaces = Copy-WorkspaceFile
    $refreshed  = Export-Workbook -App $apps -Link $links
    Show-Result -App $apps -Link $links -Distro $distros -Workspace $workspaces -WorkbookRefreshed $refreshed
}

$Helpers = {
    #region PREPARATION
    # Validate prerequisites and carry forward earlier choices.

    function Initialize-OutputFolder {
        # Confirm required modules exist and the output folder is ready
        Import-Module ImportExcel, Microsoft.WinGet.Client
        New-Item -ItemType Directory -Path $OutputPath, $HistoryPath -Force | Out-Null
    }

    function Get-SavedDecision {
        # Read earlier decisions and notes so a rerun never discards them
        $saved = @{}

        # Read a copy, because Excel locks the workbook while it is open
        if (Test-Path $WorkbookPath) {
            $copy = Join-Path ([IO.Path]::GetTempPath()) "RebuildCatalog-$PID.xlsx"
            Copy-SharedFile -Path $WorkbookPath -Destination $copy
            Import-Excel -Path $copy -WorksheetName 'Apps' |
                Where-Object Key |
                ForEach-Object { $saved[$_.Key] = $_ }
            Remove-Item -Path $copy
        }

        $saved
    }

    function Copy-SharedFile {
        # Copy a file even while another program has it open
        param([string]$Path, [string]$Destination)

        $reader = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')

        # Release both files even if the copy fails
        try {
            $writer = [IO.File]::Create($Destination)
            $reader.CopyTo($writer)
        }
        finally {
            if ($writer) { $writer.Dispose() }
            $reader.Dispose()
        }
    }

    function Backup-PreviousCatalog {
        # Archive the previous files before they are replaced
        $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

        # Copy each file that exists under a timestamped name
        foreach ($file in $WorkbookPath, $AppsPath, $LinksPath, $WslPath) {
            if (Test-Path $file) {
                $name = '{0}-{1}' -f $stamp, (Split-Path $file -Leaf)
                Copy-SharedFile -Path $file -Destination (Join-Path $HistoryPath $name)
            }
        }
    }
    #endregion

    #region APPS
    # Collect installed apps and suggest how each one is handled.

    function Get-AppKey {
        # Build an identifier that stays the same when an app updates
        param($Package)

        # Source packages have stable IDs; others embed versions that must go
        if ($Package.Source) { return $Package.Id }
        if ($Package.Id -like 'MSIX\*') { return ($Package.Id -split '_')[0] }
        'ARP\' + ($Package.Name -replace '\s+(version\s+)?v?\d+(\.\d+)+.*$', '')
    }

    function Get-AppRecord {
        # Return one row for each installed app
        param([hashtable]$Decision)

        $packages    = @(Get-WinGetPackage)
        $sourceNames = @($packages | Where-Object Source | Select-Object -ExpandProperty Name)

        # Hide Store entries that duplicate an app WinGet already manages
        $packages |
            Where-Object { $_.Source -or $_.Name -notin $sourceNames } |
            Group-Object { Get-AppKey -Package $_ } |
            ForEach-Object {
                $package   = $_.Group[0]
                $previous  = $Decision[$_.Name]
                $automatic = "$($package.Id)`n$($package.Name)" -match "(?m)$AutomaticPattern"

                [pscustomobject]@{
                    Decision = $previous ? $previous.Decision : ($automatic ? 'Auto' : $null)
                    Name     = $package.Name
                    Install  = $package.Source ? $package.Source : ($package.Id -like 'MSIX\*' ? 'Store or built in' : 'Manual')
                    Notes    = $previous.Notes
                    Version  = ($_.Group.InstalledVersion | Select-Object -Unique) -join ', '
                    Key      = $_.Name
                }
            } |
            Sort-Object { $_.Decision -eq 'Auto' }, Install, Name
    }
    #endregion

    #region LINKS
    # Collect symlinks and junctions in a form that works on another PC.

    function ConvertTo-PortablePath {
        # Replace the profile folder so links work under another user name
        param([string]$Path)

        # Match the whole folder name, not another profile that starts the same
        $Path -replace ('^' + [regex]::Escape($env:USERPROFILE) + '(?=\\|$)'), '%USERPROFILE%'
    }

    function Get-LinkRecord {
        # Return the links that lead to personal configuration
        $found = $ScanRoots | ForEach-Object -ThrottleLimit 4 -Parallel {
            Get-ChildItem -Path $_.Path -Depth $_.Depth -Recurse -Force -Attributes ReparsePoint -ErrorAction Ignore |
                Where-Object { $_.LinkType -in 'SymbolicLink', 'Junction' -and $_.LinkTarget }
        }

        # Keep one record for each link and note whether it works today
        $found |
            Sort-Object FullName -Unique |
            Where-Object { $_.FullName -notmatch $IgnoredLinkPattern -and "$($_.LinkTarget)\" -match $PersonalTargetPattern } |
            ForEach-Object {
                [pscustomobject]@{
                    LinkType     = $_.LinkType
                    Path         = ConvertTo-PortablePath $_.FullName
                    Target       = ConvertTo-PortablePath $_.LinkTarget
                    IsDirectory  = $_.PSIsContainer
                    TargetExists = Test-Path -LiteralPath $_.LinkTarget
                }
            }
    }
    #endregion

    #region WSL AND WORKSPACES
    # Collect what is needed to reattach WSL disks and restore workspace files.

    function Get-WslRecord {
        # Return each registered distribution with its disk and default user
        $root    = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'
        $default = (Get-ItemProperty -Path $root -ErrorAction Ignore).DefaultDistribution

        Get-ChildItem -Path $root -ErrorAction Ignore |
            Get-ItemProperty |
            Where-Object DistributionName |
            ForEach-Object {
                $folder = $_.BasePath -replace '^\\\\\?\\', ''
                $disk   = $_.VhdFileName ? $_.VhdFileName : 'ext4.vhdx'

                [pscustomobject]@{
                    Name       = $_.DistributionName
                    DiskPath   = Join-Path $folder $disk
                    DefaultUid = $_.DefaultUid
                    IsDefault  = $_.PSChildName -eq $default
                }
            }
    }

    function Copy-WorkspaceFile {
        # Copy workspace files, which Git often ignores, and return their paths
        $options = [IO.EnumerationOptions]@{
            RecurseSubdirectories = $true
            IgnoreInaccessible    = $true
            AttributesToSkip      = 'ReparsePoint'
        }

        # Keep relative paths so each file can return to its own folder
        [IO.Directory]::EnumerateFiles($WorkspaceSource, '*.code-workspace', $options) |
            Where-Object { $_ -notmatch $IgnoredWorkspacePattern } |
            ForEach-Object {
                $relative    = [IO.Path]::GetRelativePath($WorkspaceSource, $_)
                $destination = Join-Path $WorkspacePath $relative
                New-Item -ItemType Directory -Path (Split-Path $destination) -Force | Out-Null
                Copy-SharedFile -Path $_ -Destination $destination
                $relative
            }
    }
    #endregion

    #region OUTPUT
    # Write the catalog and report what needs attention.

    function Export-JsonFile {
        # Save records in a format that needs no extra modules to read
        param([object[]]$Record, [string]$Path)

        ConvertTo-Json -InputObject @($Record) | Set-Content -Path $Path
    }

    function Export-Workbook {
        # Write the workbook with decision dropdowns, and return whether it was replaced
        param([object[]]$App, [object[]]$Link)

        # Build a new file so rows for removed apps do not linger
        $draft = Join-Path $OutputPath 'RebuildCatalog.draft.xlsx'
        Remove-Item -Path $draft -ErrorAction Ignore
        $App | Export-Excel -Path $draft -WorksheetName 'Apps' -AutoSize -AutoFilter -FreezeTopRow -BoldTopRow
        $package = $Link | Export-Excel -Path $draft -WorksheetName 'Links' -AutoSize -AutoFilter -FreezeTopRow -BoldTopRow -PassThru

        # Limit decisions to known values and color them for quick review
        $sheet = $package.Workbook.Worksheets['Apps']
        $range = "A2:A$($App.Count + 1)"
        Add-ExcelDataValidationRule -Worksheet $sheet -Range $range -ValidationType List -ValueSet 'Keep', 'Drop', 'Auto' -ShowErrorMessage -ErrorTitle 'Decision' -ErrorBody 'Choose Keep, Drop, or Auto.'
        Add-ConditionalFormatting -Worksheet $sheet -Range $range -RuleType Equal -ConditionValue 'Keep' -BackgroundColor LightGreen
        Add-ConditionalFormatting -Worksheet $sheet -Range $range -RuleType Equal -ConditionValue 'Drop' -BackgroundColor LightCoral
        Add-ConditionalFormatting -Worksheet $sheet -Range $range -RuleType Equal -ConditionValue 'Auto' -BackgroundColor LightGray
        $sheet.Column(1).Width = 12
        $sheet.Column(4).Width = 40
        Close-ExcelPackage $package

        # Replace the live workbook only after the draft is complete
        try {
            Move-Item -Path $draft -Destination $WorkbookPath -Force
            $true
        }
        catch [IO.IOException] {
            Remove-Item -Path $draft
            Write-Warning 'The workbook is open, so it was not refreshed. Close Excel and rerun to update it.'
            $false
        }
    }

    function Show-Result {
        # Summarize the catalog and list links that are already broken
        param([object[]]$App, [object[]]$Link, [object[]]$Distro, [string[]]$Workspace, [bool]$WorkbookRefreshed)

        [pscustomobject]@{
            Workbook    = $WorkbookPath
            Refreshed   = $WorkbookRefreshed
            Undecided   = @($App | Where-Object { -not $_.Decision }).Count
            Keep        = @($App | Where-Object Decision -EQ 'Keep').Count
            Drop        = @($App | Where-Object Decision -EQ 'Drop').Count
            Auto        = @($App | Where-Object Decision -EQ 'Auto').Count
            Distros     = $Distro.Count
            Workspaces  = $Workspace.Count
            Links       = @($Link | Where-Object TargetExists).Count
            BrokenLinks = @($Link | Where-Object { -not $_.TargetExists }).Path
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
