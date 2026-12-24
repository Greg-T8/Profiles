<#
.SYNOPSIS
    Reattach existing WSL distributions from their current disk files.

.DESCRIPTION
    Reads wsl.json from Export-RebuildCatalog.ps1 and registers each disk where
    it already is, so nothing is downloaded or copied. It then restores each
    default user and the default distribution. Distributions that are already
    registered are left alone. Use -WhatIf to preview changes.

.CONTEXT
    Workstation rebuild: restore phase, run on the new installation after WSL
    is installed and the drive that holds the disks is unlocked. Run elevated,
    as the user who will use WSL, because the disk files may only grant access
    to the previous Windows account.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: Restore-RebuildWsl.ps1
    Last Modified: 2026-12-24
    Revision History:
        2026-12-24 - Initial version
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$WslPath = (Join-Path $env:USERPROFILE 'OneDrive\Apps\Rebuild\wsl.json'),

    # Limit the run to specific distributions, such as for a first test
    [string[]]$Name
)

# Make wsl.exe return text that PowerShell reads correctly
$env:WSL_UTF8 = 1

# WSL records registered distributions here for each user
$RegistryRoot = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'

$Main = {
    . $Helpers

    $distros = Get-DistroDefinition
    $distros | ForEach-Object { Restore-Distro -Distro $_ }
    Restore-DefaultDistro -Distro $distros
}

$Helpers = {
    #region INPUT
    # Read recorded distributions and check what is already registered.

    function Get-DistroDefinition {
        # Return recorded distributions, limited to the requested names
        Get-Content -Path $WslPath -Raw -ErrorAction Stop |
            ConvertFrom-Json |
            Where-Object { -not $Name -or $_.Name -in $Name }
    }

    function Test-DistroRegistered {
        # Check whether this user already has the distribution
        param([string]$DistroName)

        $registered = Get-ChildItem -Path $RegistryRoot -ErrorAction Ignore | Get-ItemProperty
        $DistroName -in $registered.DistributionName
    }
    #endregion

    #region RESTORE
    # Register disks in place and restore their settings.

    function Invoke-Wsl {
        # Run wsl.exe and turn a failure into an error
        param([string[]]$Argument)

        $output = & wsl.exe @Argument 2>&1
        if ($LASTEXITCODE -ne 0) { throw "wsl.exe $($Argument[0]) failed: $output" }
        $output
    }

    function Grant-DiskAccess {
        # Give the current account access that the old installation's account had
        param([string]$Path)

        $account = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        $output  = & icacls.exe $Path /grant "${account}:(F)" 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Could not grant access; run elevated. $output" }
    }

    function Restore-Distro {
        # Register one distribution and return its outcome
        param($Distro)

        $status = 'Registered'

        # Check for anything that makes registration unnecessary or impossible
        if (Test-DistroRegistered -DistroName $Distro.Name) {
            $status = 'Already registered'
        }
        elseif (-not (Test-Path -LiteralPath $Distro.DiskPath)) {
            $status = 'Waiting: disk file not found'
        }
        elseif (-not $PSCmdlet.ShouldProcess($Distro.Name, "Register $($Distro.DiskPath) in place")) {
            $status = 'Preview only'
        }
        else {
            # Report a failure for this distribution and let the others continue
            try {
                Grant-DiskAccess -Path $Distro.DiskPath
                Invoke-Wsl '--import-in-place', $Distro.Name, $Distro.DiskPath | Out-Null
                Restore-DefaultUser -Distro $Distro
            }
            catch {
                $status = "Failed: $($_.Exception.Message)"
            }
        }

        [pscustomobject]@{ Status = $status; Name = $Distro.Name; DiskPath = $Distro.DiskPath }
    }

    function Restore-DefaultUser {
        # Set the default user, because an imported disk starts as root
        param($Distro)

        # Root needs no change
        if ($Distro.DefaultUid -eq 0) { return }

        # WSL expects a user name, so look it up inside the distribution
        $entry = Invoke-Wsl '-d', $Distro.Name, '-u', 'root', '--', 'getent', 'passwd', "$($Distro.DefaultUid)"
        $user  = ("$entry" -split ':')[0]
        Invoke-Wsl '--manage', $Distro.Name, '--set-default-user', $user | Out-Null
    }

    function Restore-DefaultDistro {
        # Set the default distribution once it is registered
        param([object[]]$Distro)

        $default = $Distro | Where-Object IsDefault

        # Skip when the default was not requested or is not available yet
        if ($default -and (Test-DistroRegistered -DistroName $default.Name) -and
            $PSCmdlet.ShouldProcess($default.Name, 'Set as default distribution')) {
            Invoke-Wsl '--set-default', $default.Name | Out-Null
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
