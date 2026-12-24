<#
.SYNOPSIS
    Rehearse the Hyper-V export and restore with a throwaway virtual machine.

.DESCRIPTION
    Creates a small virtual machine with a virtual TPM, a checkpoint, a switch,
    and a NAT network. It exports them with the rebuild scripts, removes them and
    the TPM keys to imitate a wiped system drive, restores them, and checks that
    the virtual machine starts. It refuses to run on a physical PC, and stops if
    any other virtual machine exists.

.CONTEXT
    Workstation rebuild: rehearsal phase, run elevated inside the test virtual
    machine with the Hyper-V feature on.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: Test-RebuildHyperV.ps1
    Last Modified: 2026-12-24
    Revision History:
        2026-12-24 - Initial version
#>

#Requires -RunAsAdministrator

[CmdletBinding()]
param(
    [string]$TestPath = 'D:\HyperVTest'
)

# Stop on errors so the wipe is never imitated without a complete export
$ErrorActionPreference = 'Stop'

$MachineName     = 'Rebuild Test Machine'
$SwitchName      = 'Rebuild Test Switch'
$NetworkName     = 'RebuildTestNAT'
$MachinePath     = Join-Path $TestPath 'Machines'
$SavedPath       = Join-Path $TestPath 'Saved'
$CertificatePath = Join-Path $TestPath 'Certificates'
$InventoryPath   = Join-Path $TestPath 'hyperv.json'
$GuardianStore   = 'Cert:\LocalMachine\Shielded VM Local Certificates'

$Main = {
    . $Helpers

    Confirm-TestEnvironment
    New-TestMachine

    Write-Host 'Step 1 of 3: exporting. Choose any test password.' -ForegroundColor Cyan
    & (Join-Path $PSScriptRoot 'Export-RebuildHyperV.ps1') -OutputPath $InventoryPath
    & (Join-Path $PSScriptRoot 'Export-RebuildCertificate.ps1') -OutputPath $CertificatePath
    Confirm-Export

    Write-Host 'Step 2 of 3: removing everything that a wipe would erase.' -ForegroundColor Cyan
    Remove-SystemState

    Write-Host 'Step 3 of 3: restoring. Enter the same password.' -ForegroundColor Cyan
    & (Join-Path $PSScriptRoot 'Restore-RebuildHyperV.ps1') -InventoryPath $InventoryPath -CertificatePath $CertificatePath
    Test-Restore
}

$Helpers = {
    #region SETUP
    # Protect real systems, then create something to restore.

    function Confirm-TestEnvironment {
        # Allow only a virtual machine that has no Hyper-V content of its own
        $model = (Get-CimInstance -ClassName Win32_ComputerSystem).Model
        if ($model -ne 'Virtual Machine') { throw "This is not a test virtual machine ($model). Nothing was changed." }

        # Stop when Hyper-V is off, or holds anything this test did not create
        if (-not (Get-Service -Name vmms -ErrorAction Ignore)) { throw 'Turn on the Hyper-V feature and restart first.' }
        if (Get-VM) { throw 'This system already has virtual machines. Nothing was changed.' }
        if (Test-Path -LiteralPath $TestPath) { throw "$TestPath already exists. Nothing was changed." }
    }

    function New-TestMachine {
        # Create the network, then a machine that uses each feature to restore
        New-VMSwitch -Name $SwitchName -SwitchType Internal | Out-Null
        New-NetIPAddress -InterfaceAlias "vEthernet ($SwitchName)" -IPAddress '192.168.250.1' -PrefixLength 24 | Out-Null
        New-NetNat -Name $NetworkName -InternalIPInterfaceAddressPrefix '192.168.250.0/24' | Out-Null

        # Keep every file in one folder, like the real virtual machines
        $folder = Join-Path $MachinePath $MachineName
        New-VM -Name $MachineName -Generation 2 -MemoryStartupBytes 512MB -Path $MachinePath -SwitchName $SwitchName `
            -NewVHDPath (Join-Path $folder 'Virtual Hard Disks\Test.vhdx') -NewVHDSizeBytes 1GB | Out-Null
        Set-VM -Name $MachineName -SnapshotFileLocation $folder -AutomaticCheckpointsEnabled $false

        # The virtual TPM creates the keys that the certificate export saves
        Set-VMKeyProtector -VMName $MachineName -NewLocalKeyProtector
        Enable-VMTPM -VMName $MachineName
        Checkpoint-VM -Name $MachineName -SnapshotName 'Test checkpoint'
        Write-Host "Created: $MachineName"
    }
    #endregion

    #region WIPE
    # Imitate losing the system drive while the data drive survives.

    function Confirm-Export {
        # Continue only when the list and both keys were saved
        $inventory = Get-Content -Path $InventoryPath -Raw | ConvertFrom-Json
        $keys      = @(Get-ChildItem -Path $CertificatePath -Filter '*.pfx' -ErrorAction Ignore)

        if ($inventory.Machines.Count -ne 1 -or $keys.Count -lt 2 -or $keys.Count -ne $inventory.Certificates.Count) {
            throw "The export is incomplete ($($keys.Count) keys). Nothing was removed."
        }
    }

    function Remove-SystemState {
        # Removing a machine deletes its settings, so set its files aside first
        Copy-Item -LiteralPath $MachinePath -Destination $SavedPath -Recurse
        Remove-VM -Name $MachineName -Force
        Remove-Item -LiteralPath $MachinePath -Recurse -Force
        Move-Item -LiteralPath $SavedPath -Destination $MachinePath

        # Remove the network and keys, which Windows keeps on the system drive
        Remove-NetNat -Name $NetworkName -Confirm:$false
        Remove-VMSwitch -Name $SwitchName -Force
        Get-ChildItem -Path $GuardianStore | ForEach-Object { Remove-Item -Path (Join-Path $GuardianStore $_.Thumbprint) -DeleteKey }

        # A new installation has no record of the old key owner either
        if (Get-Command -Name Remove-HgsGuardian -ErrorAction Ignore) {
            Get-HgsGuardian | ForEach-Object { Remove-HgsGuardian -Name $_.Name }
        }
    }
    #endregion

    #region CHECK
    # Prove that the restored machine works.

    function Test-Restore {
        # Return the state of each restored item
        $machine = Get-VM -Name $MachineName
        Start-VM -VM $machine

        [pscustomobject]@{
            Machine    = (Get-VM -Name $MachineName).State
            HasTpm     = (Get-VMSecurity -VM $machine).TpmEnabled
            Checkpoint = (Get-VMSnapshot -VM $machine).Name
            Switch     = (Get-VMNetworkAdapter -VM $machine).SwitchName
            Gateway    = (Get-NetIPAddress -InterfaceAlias "vEthernet ($SwitchName)" -AddressFamily IPv4).IPAddress
            Network    = (Get-NetNat -Name $NetworkName).InternalIPInterfaceAddressPrefix
        } | Format-List | Out-Host

        # Nothing is installed in the machine, so it can be turned off
        Stop-VM -VM $machine -TurnOff -Force
        Write-Host 'Passed: the restored virtual machine started.' -ForegroundColor Green
    }
    #endregion
}

try {
    Push-Location -Path $PSScriptRoot
    & $Main
}
catch {
    Write-Host "Failed: $($_.Exception.Message)" -ForegroundColor Red
}
finally {
    Pop-Location
}
