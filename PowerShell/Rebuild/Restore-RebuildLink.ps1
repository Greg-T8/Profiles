<#
.SYNOPSIS
    Recreate the symlinks and junctions recorded before a Windows rebuild.

.DESCRIPTION
    Reads links.json from Export-RebuildCatalog.ps1 and creates each link whose
    target exists. A file or folder already in the way is renamed, never deleted.
    Links that cannot be created yet are reported, so the script can be rerun as
    OneDrive syncs and apps are installed. Use -WhatIf to preview changes.

.CONTEXT
    Workstation rebuild: restore phase, run on the new installation. Needs
    PowerShell 7, and either Developer Mode or an elevated session.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: Restore-RebuildLink.ps1
    Last Modified: 2026-12-24
    Revision History:
        2026-12-24 - Initial version
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$LinksPath = (Join-Path $env:USERPROFILE 'OneDrive\Apps\Rebuild\links.json')
)

# Suffix for anything moved out of the way
$BackupSuffix = '.pre-rebuild-{0}' -f (Get-Date -Format 'yyyyMMdd-HHmmss')

$Main = {
    . $Helpers

    $links   = Get-LinkDefinition
    $results = Restore-LinkSet -Link $links
    Show-Result -Result $results
}

$Helpers = {
    #region INPUT
    # Read link definitions and check what is already in place.

    function Get-LinkDefinition {
        # Load the recorded links with paths expanded for this user
        Get-Content -Path $LinksPath -Raw -ErrorAction Stop |
            ConvertFrom-Json |
            ForEach-Object {
                [pscustomobject]@{
                    LinkType = $_.LinkType
                    Path     = [Environment]::ExpandEnvironmentVariables($_.Path)
                    Target   = [Environment]::ExpandEnvironmentVariables($_.Target)
                }
            }
    }

    function Get-Blocker {
        # Explain why a link cannot be created yet, or return nothing
        param($Link)

        # A link to a missing target would be broken from the start
        if (-not (Test-Path -LiteralPath $Link.Target)) {
            return 'Waiting: target does not exist'
        }

        # Windows must create Store app folders itself, during app installation
        if ($Link.Path -match '^(?<Package>.+\\AppData\\Local\\Packages\\[^\\]+)\\' -and
            -not (Test-Path -LiteralPath $Matches.Package)) {
            return 'Waiting: app is not installed'
        }
    }
    #endregion

    #region RESTORE
    # Create links without discarding anything already on disk.

    function Restore-Link {
        # Create one link, renaming whatever currently occupies its path
        param($Link)

        $existing = Get-Item -LiteralPath $Link.Path -Force -ErrorAction Ignore

        # Leave links alone when they are already correct
        if ($existing.LinkTarget -eq $Link.Target) { return 'Already correct' }

        # Honor -WhatIf before making any change
        if (-not $PSCmdlet.ShouldProcess($Link.Path, "Create $($Link.LinkType) to $($Link.Target)")) {
            return 'Preview only'
        }

        # Report a failure for this link and let the others continue
        try {
            if ($existing) {
                Rename-Item -LiteralPath $Link.Path -NewName ($existing.Name + $BackupSuffix) -Force -ErrorAction Stop
            }

            # Create the parent folder when an app has not made it yet
            New-Item -ItemType Directory -Path (Split-Path $Link.Path) -Force -ErrorAction Stop | Out-Null
            New-Item -ItemType $Link.LinkType -Path $Link.Path -Target $Link.Target -ErrorAction Stop | Out-Null
            $existing ? 'Created; previous item renamed' : 'Created'
        }
        catch {
            "Failed: $($_.Exception.Message)"
        }
    }

    function Restore-LinkSet {
        # Create links in passes, because some targets depend on other links
        param([object[]]$Link)

        $pending = @($Link)

        # Stop when a pass finds nothing more that can be created
        do {
            $ready   = @($pending | Where-Object { -not (Get-Blocker -Link $_) })
            $pending = @($pending | Where-Object { $_ -notin $ready })

            foreach ($item in $ready) {
                [pscustomobject]@{ Status = Restore-Link -Link $item; Path = $item.Path; Target = $item.Target }
            }
        } while ($ready.Count -and $pending.Count)

        # Report what is still waiting so the script can be rerun later
        foreach ($item in $pending) {
            [pscustomobject]@{ Status = Get-Blocker -Link $item; Path = $item.Path; Target = $item.Target }
        }
    }
    #endregion

    #region OUTPUT
    # Report the outcome for every link.

    function Show-Result {
        # Return results grouped by status
        param([object[]]$Result)

        $Result | Sort-Object Status, Path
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
