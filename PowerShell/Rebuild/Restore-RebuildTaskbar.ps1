<#
.SYNOPSIS
    Restore pinned taskbar apps, separators, and Edge profiles in their order.

.DESCRIPTION
    Reads the pins saved by Export-RebuildInventory.ps1, puts their shortcuts in
    a Start menu folder, and writes a taskbar layout file. It then sets the
    Windows Start Layout policy for the current user, which replaces the pins at
    the next sign-in. Pins can be moved or removed afterward. A pin whose program
    is missing waits, so rerun the script after installing it. Use -LayoutOnly to
    create the files without applying them, and -WhatIf to preview changes.

.CONTEXT
    Workstation rebuild: restore phase, run elevated on the new installation
    after apps, projects, and Edge profiles are restored.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: Restore-RebuildTaskbar.ps1
    Last Modified: 2026-12-24
    Revision History:
        2026-12-24 - Find shortcuts in the backup when OneDrive did not sync them
        2026-12-24 - Initial version
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$PinPath = (Join-Path $env:USERPROFILE 'OneDrive\Apps\Rebuild\Inventory\Taskbar'),

    # Backup copy of the pins, because OneDrive may not sync shortcut files
    [string]$BackupPath = 'D:\RebuildBackup\Profile\AppData\Roaming\Microsoft\Internet Explorer\Quick Launch\User Pinned',
    [string]$ShortcutPath = (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Taskbar Pins'),
    [string]$LayoutPath = (Join-Path $env:LOCALAPPDATA 'GregTate\TaskbarLayout\taskbar.xml'),

    # Create the shortcuts and layout file without applying them
    [switch]$LayoutOnly
)

# Stop on errors so an incomplete layout is never applied
$ErrorActionPreference = 'Stop'

# Programs that moved because they are now installed for one user
$MovedPrograms = @{
    (Join-Path $env:ProgramFiles 'Google\Chrome\Application\chrome.exe') = (Join-Path $env:LOCALAPPDATA 'Google\Chrome\Application\chrome.exe')
    (Join-Path $env:ProgramFiles 'Microsoft VS Code\Code.exe')           = (Join-Path $env:LOCALAPPDATA 'Programs\Microsoft VS Code\Code.exe')
}

# Taskbar IDs that include a code unique to each installation
$InstallationIds = '^(MSEdgeCanary|Chrome)(\.|$)'

$StartMenus = @(
    (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs')
    (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs')
)
$PolicyPath = 'HKCU:\Software\Policies\Microsoft\Windows\Explorer'

$Main = {
    . $Helpers

    # Setting a policy needs elevation, so check before changing anything
    if (-not $LayoutOnly -and -not $WhatIfPreference) { Confirm-Elevation }

    $shell   = New-Object -ComObject WScript.Shell
    $pins    = Get-Content -LiteralPath (Join-Path $PinPath 'taskbar.json') -Raw | ConvertFrom-Json
    $results = @($pins | ForEach-Object { Restore-Pin -Pin $_ })

    # Apply only the pins that work on this installation
    $entries = @($results | Where-Object Entry | ForEach-Object Entry)
    if ($entries -and $PSCmdlet.ShouldProcess($LayoutPath, "Write a layout with $($entries.Count) pins")) {
        Save-Layout -Entry $entries
        if (-not $LayoutOnly) { Set-LayoutPolicy }
    }
    $results | Select-Object Status, Name
}

$Helpers = {
    #region PINS
    # Turn each saved pin into one layout entry.

    function Confirm-Elevation {
        # Stop when the session cannot write a policy
        $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
        if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            throw 'Run this script in an administrator window.'
        }
    }

    function Restore-Pin {
        # Return one pin with its status and layout entry
        param($Pin)

        # Store apps and File Explorer are pinned by ID and need no shortcut
        if (-not $Pin.Link) {
            $isInstalled = Get-AppxPackage | Where-Object PackageFamilyName -EQ ($Pin.AppId -split '!')[0]
            if (-not $isInstalled) { return New-Result -Status 'Waiting: app not installed' -Name $Pin.Name }
            return New-Result -Status 'Ready' -Name $Pin.Name -Entry "<taskbar:UWA AppUserModelID=`"$($Pin.AppId)`" PinGeneration=`"1`"/>"
        }
        if ($Pin.AppId -eq 'Microsoft.Windows.Explorer') {
            return New-Result -Status 'Ready' -Name $Pin.Name -Entry '<taskbar:DesktopApp DesktopApplicationID="Microsoft.Windows.Explorer" PinGeneration="1"/>'
        }

        # Follow programs that are now installed in a different folder
        $target = [Environment]::ExpandEnvironmentVariables($Pin.Target)
        if (-not (Test-Path -LiteralPath $target) -and $MovedPrograms[$target]) { $target = $MovedPrograms[$target] }
        if (-not (Test-Path -LiteralPath $target)) { return New-Result -Status 'Waiting: program not found' -Name $Pin.Name }

        # Use the saved shortcut, or the one in the backup
        $source = @(
            Get-Item -LiteralPath (Join-Path $PinPath $Pin.Link) -ErrorAction Ignore
            Get-ChildItem -LiteralPath $BackupPath -Recurse -File -Force -ErrorAction Ignore | Where-Object Name -EQ $Pin.Link
        ) | Select-Object -First 1
        if (-not $source) { return New-Result -Status 'Waiting: shortcut not found' -Name $Pin.Name }

        # Honor -WhatIf before making any change
        $path = Join-Path $ShortcutPath $Pin.Link
        if (-not $PSCmdlet.ShouldProcess($path, 'Create shortcut')) { return New-Result -Status 'Preview only' -Name $Pin.Name }

        Save-Shortcut -Pin $Pin -Source $source.FullName -Target $target -Path $path
        $escaped = [Security.SecurityElement]::Escape($path)
        New-Result -Status 'Ready' -Name $Pin.Name -Entry "<taskbar:DesktopApp DesktopApplicationLinkPath=`"$escaped`" PinGeneration=`"1`"/>"
    }

    function New-Result {
        # Return one outcome in the same shape for every pin
        param([string]$Status, [string]$Name, [string]$Entry)

        [pscustomobject]@{ Status = $Status; Name = $Name; Entry = $Entry }
    }
    #endregion

    #region SHORTCUTS
    # Recreate each shortcut for this installation.

    function Save-Shortcut {
        # Copy one shortcut, then correct its paths, icon, and taskbar ID
        param($Pin, [string]$Source, [string]$Target, [string]$Path)

        New-Item -ItemType Directory -Path $ShortcutPath -Force | Out-Null
        Copy-Item -LiteralPath $Source -Destination $Path -Force

        $icon = [Environment]::ExpandEnvironmentVariables($Pin.Icon)
        $file = $icon -replace ',-?\d+$'
        Restore-ProfileIcon -Pin $Pin -Path $file

        # Use the icon inside the program when the saved icon is not available
        $link = $shell.CreateShortcut($Path)
        $link.TargetPath       = $Target
        $link.Arguments        = [Environment]::ExpandEnvironmentVariables($Pin.Arguments)
        $link.WorkingDirectory = Split-Path $Target
        $link.IconLocation     = ($file -and (Test-Path -LiteralPath $file)) ? $icon : "$Target,0"
        $link.Save()

        # Windows groups an open window with its pin by this ID
        if ($Pin.AppId -match $InstallationIds) {
            $id = Get-InstallationId -Target $Target
            if ($id) {
                $profileId = [regex]::Match($Pin.AppId, '\.UserData\..+$').Value
                [Rebuild.ShortcutId]::Set($Path, "$id$profileId")
            }
        }
    }

    function Restore-ProfileIcon {
        # Put back an Edge profile icon that Edge has not created yet
        param($Pin, [string]$Path)

        $saved = Join-Path $PinPath "$([IO.Path]::GetFileNameWithoutExtension($Pin.Link)).ico"
        if ($Path -like '*\Edge Profile.ico' -and (Test-Path -LiteralPath $saved) -and
            (Test-Path -LiteralPath (Split-Path $Path)) -and -not (Test-Path -LiteralPath $Path)) {
            Copy-Item -LiteralPath $saved -Destination $Path
        }
    }

    function Get-InstallationId {
        # Return the taskbar ID that this installation gave a program
        param([string]$Target)

        $reader = New-Object -ComObject Shell.Application
        Get-ChildItem -LiteralPath $StartMenus -Filter '*.lnk' -File -Recurse -ErrorAction Ignore |
            Where-Object { $_.DirectoryName -ne $ShortcutPath } |
            Where-Object { $shell.CreateShortcut($_.FullName).TargetPath -eq $Target } |
            ForEach-Object { $reader.NameSpace($_.DirectoryName).ParseName($_.Name).ExtendedProperty('System.AppUserModel.ID') } |
            Where-Object { $_ -match $InstallationIds } |
            ForEach-Object { $_ -replace '\.UserData\..+$' } |
            Select-Object -First 1
    }

    # PowerShell has no command that sets the taskbar ID of a shortcut
    if (-not ('Rebuild.ShortcutId' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace Rebuild
{
    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    public struct PropertyKey { public Guid Format; public uint Id; }

    [StructLayout(LayoutKind.Sequential)]
    public struct PropVariant { public ushort Type; public ushort R1, R2, R3; public IntPtr Value; public IntPtr Extra; }

    [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    public interface IPropertyStore
    {
        void GetCount(out uint count);
        void GetAt(uint index, out PropertyKey key);
        void GetValue(ref PropertyKey key, out PropVariant value);
        void SetValue(ref PropertyKey key, ref PropVariant value);
        void Commit();
    }

    public static class ShortcutId
    {
        [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
        private static extern void SHGetPropertyStoreFromParsingName(string path, IntPtr context, int flags, ref Guid id, out IPropertyStore store);

        public static void Set(string path, string appId)
        {
            // 2 opens the shortcut for writing; 31 marks the value as Unicode text
            Guid id = typeof(IPropertyStore).GUID;
            PropertyKey key = new PropertyKey { Format = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3"), Id = 5 };
            PropVariant value = new PropVariant { Type = 31, Value = Marshal.StringToCoTaskMemUni(appId) };
            IPropertyStore store = null;
            try
            {
                SHGetPropertyStoreFromParsingName(path, IntPtr.Zero, 2, ref id, out store);
                store.SetValue(ref key, ref value);
                store.Commit();
            }
            finally
            {
                Marshal.FreeCoTaskMem(value.Value);
                if (store != null) Marshal.ReleaseComObject(store);
            }
        }
    }
}
'@
    }
    #endregion

    #region LAYOUT
    # Write the layout file and tell Windows to use it.

    function Save-Layout {
        # Write the pins in the format that Windows reads
        param([string[]]$Entry)

        $lines = @(
            '<?xml version="1.0" encoding="utf-8"?>'
            '<LayoutModificationTemplate'
            '    xmlns="http://schemas.microsoft.com/Start/2014/LayoutModification"'
            '    xmlns:defaultlayout="http://schemas.microsoft.com/Start/2014/FullDefaultLayout"'
            '    xmlns:start="http://schemas.microsoft.com/Start/2014/StartLayout"'
            '    xmlns:taskbar="http://schemas.microsoft.com/Start/2014/TaskbarLayout"'
            '    Version="1">'
            '  <CustomTaskbarLayoutCollection PinListPlacement="Replace">'
            '    <defaultlayout:TaskbarLayout>'
            '      <taskbar:TaskbarPinList>'
            $Entry | ForEach-Object { "        $_" }
            '      </taskbar:TaskbarPinList>'
            '    </defaultlayout:TaskbarLayout>'
            '  </CustomTaskbarLayoutCollection>'
            '</LayoutModificationTemplate>'
        )

        # Reading the text as XML first catches a damaged layout
        [void][xml]($lines -join "`n")
        New-Item -ItemType Directory -Path (Split-Path $LayoutPath) -Force | Out-Null
        Set-Content -LiteralPath $LayoutPath -Value $lines
    }

    function Set-LayoutPolicy {
        # Point the Start Layout policy at the layout file
        if (-not (Test-Path -Path $PolicyPath)) { New-Item -Path $PolicyPath -Force | Out-Null }
        Set-ItemProperty -Path $PolicyPath -Name 'LockedStartLayout' -Value 1 -Type DWord
        Set-ItemProperty -Path $PolicyPath -Name 'StartLayoutFile' -Value $LayoutPath -Type ExpandString
        Write-Host 'Sign out and back in to see the restored taskbar.' -ForegroundColor Cyan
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
