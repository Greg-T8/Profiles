<#
.SYNOPSIS
    Install the apps marked Keep in the rebuild catalog.

.DESCRIPTION
    Reads apps.json from Export-RebuildCatalog.ps1 and installs the current
    version of each Keep app from WinGet or the Microsoft Store. Apps with no
    package source are reported for manual installation. Apps already installed
    are left alone, so the script can be rerun. Use -WhatIf to preview changes.

.CONTEXT
    Workstation rebuild: restore phase, run on the new installation.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: Restore-RebuildApp.ps1
    Last Modified: 2026-12-24
    Revision History:
        2026-12-24 - Initial version
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$AppsPath = (Join-Path $env:USERPROFILE 'OneDrive\Apps\Rebuild\apps.json'),

    # Limit the run to specific package IDs, such as for a first test
    [string[]]$Id
)

# WinGet exit code for a package that is already installed
$AlreadyInstalledCode = -1978335135

$Main = {
    . $Helpers

    $apps    = Get-KeptApp
    $results = $apps | ForEach-Object { Install-KeptApp -App $_ }
    $results | Sort-Object Status, Name
}

$Helpers = {
    #region APPS
    # Read the kept apps and install the ones WinGet can provide.

    function Get-KeptApp {
        # Return apps marked Keep, limited to the requested IDs
        Get-Content -Path $AppsPath -Raw -ErrorAction Stop |
            ConvertFrom-Json |
            Where-Object { $_.Decision -eq 'Keep' -and (-not $Id -or $_.Key -in $Id) }
    }

    function Install-KeptApp {
        # Install one app and return its outcome
        param($App)

        $status = 'Install manually'

        # Only WinGet and Store packages can be installed unattended
        if ($App.Install -in 'winget', 'msstore') {
            $status = 'Preview only'

            # Honor -WhatIf before making any change
            if ($PSCmdlet.ShouldProcess($App.Name, "Install $($App.Key) from $($App.Install)")) {
                winget install --id $App.Key --exact --source $App.Install --no-upgrade `
                    --accept-package-agreements --accept-source-agreements --disable-interactivity |
                    Out-Host

                $status = switch ($LASTEXITCODE) {
                    0 { 'Installed' }
                    $AlreadyInstalledCode { 'Already installed' }
                    default { 'Failed: exit code 0x{0:X8}' -f $_ }
                }
            }
        }

        [pscustomobject]@{ Status = $status; Name = $App.Name; Id = $App.Key; Notes = $App.Notes }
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
