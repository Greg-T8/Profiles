<#
.SYNOPSIS
    Record Hyper-V virtual machines, switches, and NAT networks.

.DESCRIPTION
    Saves where each virtual machine keeps its settings and disks, plus the
    virtual switches and NAT networks, which Windows stores on the system drive.
    Restore-RebuildHyperV.ps1 uses the list to reconnect everything in place. The
    script only reads Hyper-V state, and reports any virtual machine that is
    running, saved, or has files on the drive that will be wiped.

.CONTEXT
    Workstation rebuild: catalog phase, run elevated on the old installation. Run
    it again just before the wipe, with every virtual machine shut down.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: Export-RebuildHyperV.ps1
    Last Modified: 2026-12-24
    Revision History:
        2026-12-24 - Initial version
#>

#Requires -RunAsAdministrator

[CmdletBinding()]
param(
    [string]$OutputPath = (Join-Path $env:USERPROFILE 'OneDrive\Apps\Rebuild\Inventory\hyperv.json')
)

# Stop on errors so an incomplete list is noticed
$ErrorActionPreference = 'Stop'

# Windows creates these switches itself
$BuiltInSwitches = @('Default Switch', 'WSL*')

$GuardianStore = 'Cert:\LocalMachine\Shielded VM Local Certificates'

$Main = {
    . $Helpers

    $inventory = [ordered]@{
        Machines     = @(Get-VM | Sort-Object Name | ForEach-Object { Get-MachineRecord -VM $_ })
        Switches     = @(Get-VMSwitch | ForEach-Object { Get-SwitchRecord -Switch $_ })
        Networks     = @(Get-NetNat -ErrorAction Ignore | Select-Object Name, InternalIPInterfaceAddressPrefix)
        Certificates = @((Get-ChildItem -Path $GuardianStore -ErrorAction Ignore | Where-Object HasPrivateKey).Thumbprint)
    }

    ConvertTo-Json -InputObject $inventory -Depth 6 | Set-Content -Path $OutputPath
    Show-Inventory -Inventory $inventory
}

$Helpers = {
    #region RECORDS
    # Describe each item with what is needed to recreate it.

    function Get-MachineRecord {
        # Return where one virtual machine keeps its files
        param($VM)

        # Include checkpoints, because their disks are needed too
        $disks = @((Get-VMHardDiskDrive -VM $VM).Path) +
            @(Get-VMSnapshot -VM $VM | ForEach-Object { (Get-VMHardDiskDrive -VMSnapshot $_).Path })

        [pscustomobject]@{
            Name       = $VM.Name
            Id         = [string]$VM.Id
            State      = [string]$VM.State
            ConfigFile = Join-Path $VM.ConfigurationLocation 'Virtual Machines' "$($VM.Id).vmcx"
            Snapshots  = $VM.SnapshotFileLocation
            Disks      = @($disks | Where-Object { $_ } | Select-Object -Unique)
            Switches   = @((Get-VMNetworkAdapter -VM $VM).SwitchName | Where-Object { $_ } | Select-Object -Unique)
            HasTpm     = (Get-VMSecurity -VM $VM).TpmEnabled
        }
    }

    function Get-SwitchRecord {
        # Return one custom switch with this PC's address on it
        param($Switch)

        # Leave out the switches that Windows creates
        if ($BuiltInSwitches | Where-Object { $Switch.Name -like $_ }) { return }

        $address = Get-NetIPAddress -InterfaceAlias "vEthernet ($($Switch.Name))" -AddressFamily IPv4 -ErrorAction Ignore |
            Where-Object PrefixOrigin -EQ 'Manual' |
            Select-Object -First 1

        [pscustomobject]@{
            Name              = $Switch.Name
            Type              = [string]$Switch.SwitchType
            Adapter           = $Switch.NetAdapterInterfaceDescription
            AllowManagementOS = $Switch.AllowManagementOS
            IPAddress         = $address.IPAddress
            PrefixLength      = $address.PrefixLength
        }
    }
    #endregion

    #region REPORT
    # Show what was saved and what needs attention before the wipe.

    function Show-Inventory {
        # List each item and any problem
        param($Inventory)

        $Inventory.Machines | Select-Object Name, State, HasTpm, @{ Name = 'Attention'; Expression = { Get-MachineWarning -Machine $_ } } |
            Format-Table -AutoSize -Wrap | Out-Host
        $Inventory.Switches | Format-Table -Property Name, Type, Adapter, IPAddress, PrefixLength -AutoSize | Out-Host
        $Inventory.Networks | Format-Table -AutoSize | Out-Host
        Write-Host "Saved: $OutputPath" -ForegroundColor Green
    }

    function Get-MachineWarning {
        # Return what must change before this virtual machine is safe
        param($Machine)

        # Anything on the system drive would be erased
        $files    = @($Machine.ConfigFile, $Machine.Snapshots) + $Machine.Disks
        $warnings = @($files | Where-Object { $_ -like "$env:SystemDrive*" } | ForEach-Object { "On the drive to be wiped: $_" })

        if (-not (Test-Path -LiteralPath $Machine.ConfigFile)) { $warnings += 'Settings file not found' }
        if ($Machine.State -ne 'Off') { $warnings += 'Shut down before the wipe' }
        $warnings -join '; '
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

    # Sudo can open a window that closes as soon as the script ends
    Read-Host -Prompt 'Press Enter to close' | Out-Null
}
