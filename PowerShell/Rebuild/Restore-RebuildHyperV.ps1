<#
.SYNOPSIS
    Reconnect Hyper-V virtual machines from their existing folders.

.DESCRIPTION
    Recreates the virtual switches and NAT networks, imports the keys that open
    virtual TPMs, and registers each virtual machine where it already is. No disk
    is copied or moved. A virtual machine that Hyper-V reports a problem with is
    left unregistered and listed. Items already present are left alone, so the
    script can be rerun. Use -Name to limit the virtual machines, and -WhatIf to
    preview changes.

.CONTEXT
    Workstation rebuild: restore phase, run elevated on the new installation with
    the Hyper-V feature on. Creating the external switch briefly interrupts the
    network connection.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: Restore-RebuildHyperV.ps1
    Last Modified: 2026-12-24
    Revision History:
        2026-12-24 - Initial version
#>

#Requires -RunAsAdministrator

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$InventoryPath = (Join-Path $env:USERPROFILE 'OneDrive\Apps\Rebuild\Inventory\hyperv.json'),

    [string]$CertificatePath = 'D:\RebuildBackup\Certificates',

    # Limit the run to virtual machines that match any of these patterns
    [string[]]$Name = '*'
)

# Stop on errors so virtual machines are not registered without their network
$ErrorActionPreference = 'Stop'

$GuardianStoreName = 'Shielded VM Local Certificates'

$Main = {
    . $Helpers

    Confirm-HyperV
    $inventory = Get-Content -Path $InventoryPath -Raw | ConvertFrom-Json
    Import-GuardianCertificate -Thumbprint $inventory.Certificates
    $inventory.Switches | ForEach-Object { Restore-Switch -Switch $_ }
    $inventory.Networks | ForEach-Object { Restore-Network -Network $_ }
    $inventory.Machines | Where-Object { Test-Selected $_.Name } | ForEach-Object { Restore-Machine -Machine $_ }
}

$Helpers = {
    #region SHARED
    # Check inputs and report outcomes in one shape.

    function Confirm-HyperV {
        # Stop with a clear instruction when Hyper-V is not ready
        if (-not (Get-Service -Name vmms -ErrorAction Ignore)) {
            throw 'Turn on the Hyper-V feature and restart first: dism.exe /Online /Enable-Feature /FeatureName:Microsoft-Hyper-V /All'
        }
    }

    function Test-Selected {
        # Check whether a name matches the requested patterns
        param([string]$Item)

        @($Name | Where-Object { $Item -like $_ }).Count -gt 0
    }

    function New-Result {
        # Return one outcome
        param([string]$Status, [string]$Type, [string]$Item)

        [pscustomobject]@{ Status = $Status; Type = $Type; Name = $Item }
    }
    #endregion

    #region HOST
    # Restore the keys and networks that virtual machines depend on.

    function Import-GuardianCertificate {
        # Import the keys that open virtual TPMs from the old installation
        param([string[]]$Thumbprint)

        # Opening the store for writing creates it when it does not exist yet
        $store = [Security.Cryptography.X509Certificates.X509Store]::new($GuardianStoreName, 'LocalMachine')
        $store.Open($WhatIfPreference ? 'ReadOnly' : 'ReadWrite')
        $present = @($store.Certificates.Thumbprint)
        $store.Close()

        # Ask for the password only when something is missing
        $missing = @($Thumbprint | Where-Object { $_ -and $_ -notin $present })
        $Thumbprint | Where-Object { $_ -in $present } | ForEach-Object { New-Result 'Already present' 'TPM key' $_ }
        if (-not $missing) { return }

        if (-not $PSCmdlet.ShouldProcess($missing -join ', ', 'Import TPM keys')) {
            return $missing | ForEach-Object { New-Result 'Preview only' 'TPM key' $_ }
        }

        $password = Read-Host -Prompt 'Password for the PFX files' -AsSecureString
        foreach ($value in $missing) {
            Import-PfxCertificate -FilePath (Join-Path $CertificatePath "$value.pfx") -Password $password `
                -CertStoreLocation "Cert:\LocalMachine\$GuardianStoreName" -Exportable | Out-Null
            New-Result 'Imported' 'TPM key' $value
        }
    }

    function Restore-Switch {
        # Create one virtual switch and set this PC's address on it
        param($Switch)

        if (Get-VMSwitch -Name $Switch.Name -ErrorAction Ignore) {
            return New-Result 'Already present' 'Switch' $Switch.Name
        }

        # An external switch needs the same physical network adapter
        $options = @{ Name = $Switch.Name }
        if ($Switch.Type -eq 'External') {
            $adapter = Get-NetAdapter -Physical | Where-Object InterfaceDescription -EQ $Switch.Adapter
            if (-not $adapter) { return New-Result "Waiting: adapter not found: $($Switch.Adapter)" 'Switch' $Switch.Name }
            $options += @{ NetAdapterName = $adapter.Name; AllowManagementOS = $Switch.AllowManagementOS }
        }
        else {
            $options.SwitchType = $Switch.Type
        }

        # Honor -WhatIf before making any change
        if (-not $PSCmdlet.ShouldProcess($Switch.Name, "Create $($Switch.Type) switch")) {
            return New-Result 'Preview only' 'Switch' $Switch.Name
        }

        New-VMSwitch @options | Out-Null

        # Virtual machines use this address as their gateway
        if ($Switch.Type -eq 'Internal' -and $Switch.IPAddress) {
            New-NetIPAddress -InterfaceAlias "vEthernet ($($Switch.Name))" -IPAddress $Switch.IPAddress -PrefixLength $Switch.PrefixLength | Out-Null
        }

        New-Result 'Created' 'Switch' $Switch.Name
    }

    function Restore-Network {
        # Create one NAT network, which gives internal machines internet access
        param($Network)

        $status = 'Already present'

        if (-not (Get-NetNat -Name $Network.Name -ErrorAction Ignore)) {
            $status = 'Preview only'

            if ($PSCmdlet.ShouldProcess($Network.Name, 'Create NAT network')) {
                New-NetNat -Name $Network.Name -InternalIPInterfaceAddressPrefix $Network.InternalIPInterfaceAddressPrefix | Out-Null
                $status = 'Created'
            }
        }

        New-Result $status 'NAT network' $Network.Name
    }
    #endregion

    #region MACHINES
    # Register virtual machines without copying their files.

    function Restore-Machine {
        # Register one virtual machine in place
        param($Machine)

        $files = @($Machine.ConfigFile) + $Machine.Disks
        $lost  = $files | Where-Object { -not (Test-Path -LiteralPath $_) } | Select-Object -First 1

        # Check the simple reasons to leave this machine alone
        if (Get-VM -Id $Machine.Id -ErrorAction Ignore) { return New-Result 'Already present' 'Machine' $Machine.Name }
        if ($lost) { return New-Result "Waiting: $lost not found" 'Machine' $Machine.Name }
        if (-not $PSCmdlet.ShouldProcess($Machine.Name, 'Register virtual machine')) { return New-Result 'Preview only' 'Machine' $Machine.Name }

        # Report a failure for this machine and let the others continue
        try {
            # Ask Hyper-V about problems before registering anything
            $report = Compare-VM -Path $Machine.ConfigFile -Register
            if ($report.Incompatibilities) {
                return New-Result "Needs attention: $($report.Incompatibilities.Message -join '; ')" 'Machine' $Machine.Name
            }

            Import-VM -CompatibilityReport $report | Out-Null
            New-Result 'Registered' 'Machine' $Machine.Name
        }
        catch {
            New-Result "Failed: $($_.Exception.Message)" 'Machine' $Machine.Name
        }
    }
    #endregion
}

try {
    Push-Location -Path $PSScriptRoot
    & $Main | Format-Table -AutoSize -Wrap | Out-Host
}
catch {
    Write-Host "Failed: $($_.Exception.Message)" -ForegroundColor Red
}
finally {
    Pop-Location

    # Sudo can open a window that closes as soon as the script ends
    Read-Host -Prompt 'Press Enter to close' | Out-Null
}
