<#
.SYNOPSIS
    Set up a virtual machine so the rebuild scripts can be tested in it.

.DESCRIPTION
    Gives the test disk drive letter D, copies the OneDrive folders to the user
    profile, and installs PowerShell 7. It refuses to run on a physical PC. The
    OneDrive folder is a plain copy, so do not sign in to OneDrive in the virtual
    machine. The script can be rerun.

.CONTEXT
    Workstation rebuild: rehearsal phase, run elevated in Windows PowerShell 5.1
    inside the virtual machine, before the restore scripts.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: Start-RebuildTest.ps1
    Last Modified: 2026-12-24
    Revision History:
        2026-12-24 - Initial version
#>

#Requires -RunAsAdministrator

[CmdletBinding()]
param()

# Stop on errors so the test never starts half prepared
$ErrorActionPreference = 'Stop'

$VolumeLabel = 'RebuildTest'

$Main = {
    . $Helpers

    Confirm-VirtualMachine
    Set-TestDriveLetter
    Copy-OneDriveFolder
    Install-PowerShell
    Write-Host 'Ready. Close this window and open PowerShell 7 as administrator.' -ForegroundColor Green
}

$Helpers = {
    #region SETUP
    # Make the virtual machine look like the new installation.

    function Confirm-VirtualMachine {
        # Prevent the test setup from changing a physical PC
        $model = (Get-CimInstance -ClassName Win32_ComputerSystem).Model
        if ($model -ne 'Virtual Machine') { throw "This is not a Hyper-V virtual machine ($model). Nothing was changed." }
    }

    function Set-TestDriveLetter {
        # Give the test disk the same letter as the real backup drive
        $test = Get-CimInstance -ClassName Win32_Volume -Filter "Label='$VolumeLabel'"
        if (-not $test) { throw "The $VolumeLabel disk was not found." }
        if ($test.DriveLetter -eq 'D:') { return }

        # Move whatever uses the letter now, which is usually the DVD drive
        $current = Get-CimInstance -ClassName Win32_Volume -Filter "DriveLetter='D:'"
        if ($current) { $current | Set-CimInstance -Property @{ DriveLetter = 'R:' } }

        $test | Set-CimInstance -Property @{ DriveLetter = 'D:' }
        Write-Host 'The test disk is now drive D.'
    }

    function Copy-OneDriveFolder {
        # Copy the OneDrive folders to where the scripts expect them
        robocopy 'D:\OneDrive' (Join-Path $env:USERPROFILE 'OneDrive') /E /R:1 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
        if ($LASTEXITCODE -ge 8) { throw "Could not copy the OneDrive folders (robocopy code $LASTEXITCODE)." }
        Write-Host 'The OneDrive folders are in place.'
    }

    function Install-PowerShell {
        # Install PowerShell 7, which the restore scripts need
        if (Get-Command -Name pwsh.exe -ErrorAction SilentlyContinue) { return }

        winget install --id Microsoft.PowerShell --exact --source winget --accept-source-agreements --accept-package-agreements
        if ($LASTEXITCODE -ne 0) { throw "PowerShell 7 was not installed (winget code $LASTEXITCODE)." }
    }
    #endregion
}

try {
    & $Main
}
catch {
    Write-Host "Failed: $($_.Exception.Message)" -ForegroundColor Red
}
