<#
.SYNOPSIS
    Prepare a Hyper-V virtual machine for a rebuild rehearsal.

.DESCRIPTION
    Takes a checkpoint of the clean virtual machine, creates a virtual disk with
    the rebuild scripts and a small part of the backup, and attaches it. Only the
    listed folders are copied, which leaves out sign-in tokens, SSH keys,
    certificates, and client files. The physical drives are only read, apart from
    the new virtual disk file. Results are also written to a log file.

.CONTEXT
    Workstation rebuild: rehearsal phase, run elevated on the Hyper-V host.
    Afterward, run Start-RebuildTest.ps1 inside the virtual machine.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: New-RebuildTestDisk.ps1
    Last Modified: 2026-12-28
    Revision History:
        2026-12-28 - Update the Agent-Toolkit path
        2026-12-24 - Initial version
#>

#Requires -RunAsAdministrator

[CmdletBinding()]
param(
    # Defaults to the only running virtual machine
    [string]$VMName,

    [string]$DiskPath = 'D:\RebuildTest\RebuildTest.vhdx',

    [string]$BackupPath = 'D:\RebuildBackup'
)

# Stop on errors so a partial disk is never attached
$ErrorActionPreference = 'Stop'

$CheckpointName = 'Clean Windows, before rebuild test'
$VolumeLabel    = 'RebuildTest'
$DiskSize       = 40GB
$LogPath        = Join-Path $env:LOCALAPPDATA '_RebuildTest\setup.log'

# OneDrive folders to copy, because the test must not sign in to OneDrive
$OneDriveFolders = @('Apps\Profiles', 'Apps\Rebuild', 'Apps\PowerShell', 'Tools\TrafficMonitor')

# Backup items to copy, relative to the backup folder
$BackupItems = @(
    'LocalCode\Projects\Agent-Toolkit'
    'LocalCode\Projects\HWiNFO\bin'
    'Profile\.agents'
    'Profile\.config\herdr-app'
    'Profile\AppData\Local\herdr'
    'Profile\AppData\Local\Microsoft\PowerToys'
    'Profile\AppData\Local\Microsoft\Windows\Fonts'
    'Profile\AppData\Local\Programs\herdr-app'
    'Profile\AppData\Local\Programs\herdr-core'
    'Profile\AppData\Roaming\draw.io'
    'Profile\AppData\Roaming\Microsoft\Templates'
    'Profile\AppData\Roaming\TrafficMonitor'
    'Files\Users\*\.azure'
    'Files\Users\*\.mg'
    'Files\Users\*\AppData\Local\Microsoft\Office'
    'Registry\HKCU-Software-7-Zip.reg'
    'Registry\HKCU-Software-HWiNFO64.reg'
    'Registry\HKCU-Software-Sysinternals.reg'
    'Registry\HKCU-Software-Microsoft-Windows-CurrentVersion-Explorer-Advanced.reg'
)

$Main = {
    . $Helpers

    $vm = Get-TestMachine
    Confirm-DiskAvailable
    New-CleanCheckpoint -VM $vm
    New-TestDisk
    Add-VMHardDiskDrive -VM $vm -ControllerType SCSI -Path $DiskPath
    Write-Host "Ready: the test disk is attached to '$($vm.Name)'." -ForegroundColor Green
}

$Helpers = {
    #region VIRTUAL MACHINE
    # Choose the virtual machine and protect its clean state.

    function Get-TestMachine {
        # Return the named virtual machine, or the only one that is running
        $machines = @($VMName ? (Get-VM -Name $VMName) : (Get-VM | Where-Object State -EQ 'Running'))

        # Never guess between several virtual machines
        if ($machines.Count -ne 1) {
            throw "Found $($machines.Count) running virtual machines ($($machines.Name -join ', ')). Rerun with -VMName."
        }

        # Show the details that affect the test
        $machine = $machines[0]
        Write-Host "Virtual machine: $($machine.Name), generation $($machine.Generation), $($machine.State)"
        Get-VMHardDiskDrive -VM $machine | ForEach-Object {
            $disk = Get-VHD -Path $_.Path
            Write-Host ('Disk: {0}, using {1:N0} of {2:N0} GB' -f $_.Path, ($disk.FileSize / 1GB), ($disk.Size / 1GB))
        }

        $machine
    }

    function New-CleanCheckpoint {
        # Take one checkpoint, and keep it when the script is rerun
        param($VM)

        if (Get-VMSnapshot -VM $VM | Where-Object Name -EQ $CheckpointName) {
            Write-Host "Checkpoint already exists: $CheckpointName"
            return
        }

        Checkpoint-VM -VM $VM -SnapshotName $CheckpointName
        Write-Host "Checkpoint created: $CheckpointName"
    }
    #endregion

    #region DISK
    # Create the virtual disk and copy the approved items to it.

    function Confirm-DiskAvailable {
        # Stop before any change when an earlier test disk exists
        if (Test-Path -LiteralPath $DiskPath) {
            throw "$DiskPath already exists. Nothing was changed."
        }
    }

    function New-TestDisk {
        # Create, format, and fill the disk, and always disconnect it from this PC
        $isComplete = $false
        New-Item -ItemType Directory -Path (Split-Path $DiskPath) -Force | Out-Null
        New-VHD -Path $DiskPath -SizeBytes $DiskSize -Dynamic | Out-Null

        try {
            # Work only with the disk number of the file that was just created
            $disk   = Mount-VHD -Path $DiskPath -Passthru | Get-Disk
            $volume = $disk |
                Initialize-Disk -PartitionStyle GPT -PassThru |
                New-Partition -UseMaximumSize -AssignDriveLetter |
                Format-Volume -FileSystem NTFS -NewFileSystemLabel $VolumeLabel -Confirm:$false

            Copy-TestContent -Root "$($volume.DriveLetter):\"
            $isComplete = $true
        }
        finally {
            Dismount-VHD -Path $DiskPath

            # Remove a partial disk so the script can be rerun
            if (-not $isComplete) { Remove-Item -LiteralPath $DiskPath }
        }
    }

    function Copy-TestContent {
        # Copy the approved folders and the script that starts the test
        param([string]$Root)

        foreach ($folder in $OneDriveFolders) {
            Copy-TestItem -Source (Join-Path $env:USERPROFILE 'OneDrive' $folder) -Destination (Join-Path $Root 'OneDrive' $folder)
        }

        # Resolve wildcards, and keep each item's place in the backup
        foreach ($item in Get-Item -Path ($BackupItems | ForEach-Object { Join-Path $BackupPath $_ }) -Force) {
            $relative = [IO.Path]::GetRelativePath($BackupPath, $item.FullName)
            Copy-TestItem -Source $item.FullName -Destination (Join-Path $Root 'RebuildBackup' $relative)
        }

        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Start-RebuildTest.ps1') -Destination $Root
    }

    function Copy-TestItem {
        # Copy one file or folder and report its outcome
        param([string]$Source, [string]$Destination)

        if (Test-Path -LiteralPath $Source -PathType Leaf) {
            New-Item -ItemType Directory -Path (Split-Path $Destination) -Force | Out-Null
            Copy-Item -LiteralPath $Source -Destination $Destination
        }
        else {
            # Leave out cloud attributes, which mean nothing in the test
            robocopy $Source $Destination /E /COPY:DT /DCOPY:T /XJ /R:1 /W:1 /MT:8 /NFL /NDL /NJH /NJS /NP | Out-Null
            if ($LASTEXITCODE -ge 8) { throw "Could not copy $Source (robocopy code $LASTEXITCODE)." }
        }

        Write-Host "Copied: $Source"
    }
    #endregion
}

try {
    Push-Location -Path $PSScriptRoot
    New-Item -ItemType Directory -Path (Split-Path $LogPath) -Force | Out-Null
    Start-Transcript -Path $LogPath | Out-Null
    & $Main
}
catch {
    Write-Host "Failed: $($_.Exception.Message)" -ForegroundColor Red
}
finally {
    Stop-Transcript | Out-Null
    Pop-Location

    # Sudo can open a window that closes as soon as the script ends
    Read-Host -Prompt 'Press Enter to close' | Out-Null
}
