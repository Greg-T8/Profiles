<#
.SYNOPSIS
    Put VS Code workspace files back into their project folders.

.DESCRIPTION
    Copies the workspace files saved by Export-RebuildCatalog.ps1 to their
    original locations. A file that already exists is never replaced. A file
    whose project folder is missing waits, because creating the folder first
    would make git clone fail. Rerun the script after restoring more projects.
    Use -WhatIf to preview changes.

.CONTEXT
    Workstation rebuild: restore phase, run after projects are restored.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: Restore-RebuildWorkspace.ps1
    Last Modified: 2026-12-24
    Revision History:
        2026-12-24 - Initial version
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$WorkspacePath = (Join-Path $env:USERPROFILE 'OneDrive\Apps\Rebuild\Workspaces'),

    [string]$DestinationPath = (Join-Path $env:USERPROFILE 'LocalCode')
)

$Main = {
    . $Helpers

    Get-ChildItem -Path $WorkspacePath -Filter '*.code-workspace' -Recurse -File -Force -ErrorAction Stop |
        ForEach-Object { Restore-WorkspaceFile -File $_ } |
        Sort-Object Status, Path
}

$Helpers = {
    #region RESTORE
    # Copy workspace files without replacing anything.

    function Restore-WorkspaceFile {
        # Copy one workspace file and return its outcome
        param([IO.FileInfo]$File)

        $relative    = [IO.Path]::GetRelativePath($WorkspacePath, $File.FullName)
        $destination = Join-Path $DestinationPath $relative

        # Leave existing files alone, and wait for missing project folders
        if (Test-Path -LiteralPath $destination) {
            $status = 'Already present'
        }
        elseif (-not (Test-Path -LiteralPath (Split-Path $destination))) {
            $status = 'Waiting: project folder does not exist'
        }
        elseif (-not $PSCmdlet.ShouldProcess($destination, 'Restore workspace file')) {
            $status = 'Preview only'
        }
        else {
            Copy-Item -LiteralPath $File.FullName -Destination $destination -ErrorAction Stop
            $status = 'Restored'
        }

        [pscustomobject]@{ Status = $status; Path = $relative }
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
