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
        2026-12-24 - Add Sysinternals Suite from the Store
        2026-12-24 - Install VS Code for the current user only
        2026-12-24 - Hide WinGet progress animation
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

# Apps with a chosen scope; WinGet decides for the rest
$Scopes = @{
    'Google.Chrome.EXE'          = 'user'
    'Microsoft.VisualStudioCode' = 'user'
}

# Store IDs for kept apps that the catalog could only identify by package name
$StoreIds = @{ 'MSIX\Microsoft.SysinternalsSuite' = '9P7KNL5RWT25' }

# First WinGet version that can turn off progress bars; older ones reject the option
$NoProgressVersion = [version]'1.29'

$Main = {
    . $Helpers

    $options = @(Get-ProgressOption)
    $apps    = Get-KeptApp
    $results = $apps | ForEach-Object { Install-KeptApp -App $_ -Option $options }
    $results | Sort-Object Status, Name
}

$Helpers = {
    #region APPS
    # Read the kept apps and install the ones WinGet can provide.

    function Get-KeptApp {
        # Return apps marked Keep, limited to the requested IDs
        Get-Content -Path $AppsPath -Raw -ErrorAction Stop |
            ConvertFrom-Json |
            Where-Object Decision -EQ 'Keep' |
            ForEach-Object {
                # Use the Store when it offers an app that WinGet did not match
                if ($StoreIds[$_.Key]) { $_.Install, $_.Key = 'msstore', $StoreIds[$_.Key] }
                $_
            } |
            Where-Object { -not $Id -or $_.Key -in $Id }
    }

    function Get-ProgressOption {
        # Return the option that hides progress when this WinGet supports it
        $text = (winget --version) -replace '^v|-.*$'
        if ([version]$text -ge $NoProgressVersion) { '--no-progress' }
    }

    function Install-KeptApp {
        # Install one app and return its outcome
        param($App, [string[]]$Option)

        $status = 'Install manually'
        if ($Scopes[$App.Key]) { $Option += '--scope', $Scopes[$App.Key] }

        # Only WinGet and Store packages can be installed unattended
        if ($App.Install -in 'winget', 'msstore') {
            $status = 'Preview only'

            # Honor -WhatIf, and hide lines that only animate progress
            if ($PSCmdlet.ShouldProcess($App.Name, "Install $($App.Key) from $($App.Install)")) {
                winget install --id $App.Key --exact --source $App.Install --no-upgrade `
                    --accept-package-agreements --accept-source-agreements --disable-interactivity @Option |
                    Where-Object { $_ -match '[A-Za-z]{3}' } |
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
