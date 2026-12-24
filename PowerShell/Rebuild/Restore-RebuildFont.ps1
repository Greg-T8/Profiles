<#
.SYNOPSIS
    Reinstall user fonts and confirm that the fonts apps depend on are available.

.DESCRIPTION
    Copies the font files saved by Backup-RebuildData.ps1 and registers each one
    for the current user, because Windows ignores font files that are only
    copied. It then checks the fonts named in the VS Code, Windows Terminal,
    Herdr, and draw.io settings. Fonts already installed are left alone. Use
    -WhatIf to preview changes. Restart open apps to see restored fonts.

.CONTEXT
    Workstation rebuild: restore phase, run on the new installation.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: Restore-RebuildFont.ps1
    Last Modified: 2026-12-24
    Revision History:
        2026-12-24 - Initial version
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$BackupPath = 'D:\RebuildBackup\Profile\AppData\Local\Microsoft\Windows\Fonts',

    [string]$InventoryPath = (Join-Path $env:USERPROFILE 'OneDrive\Apps\Rebuild\Inventory\fonts.json'),

    [string]$FontPath = (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows\Fonts'),

    [string]$RegistryPath = 'HKCU:\Software\Microsoft\Windows NT\CurrentVersion\Fonts'
)

# Font files that app settings depend on, by the name each app uses
$RequiredFonts = [ordered]@{
    'Fira Code'                    = 'VS Code editor'
    'Cascadia Code'                = 'VS Code editor'
    'Cascadia Mono'                = 'VS Code terminal'
    'CaskaydiaMono Nerd Font Mono' = 'Windows Terminal and Herdr'
    'JetBrains Mono'               = 'Herdr default font'
    'Shantell Sans'                = 'draw.io and VS Code draw.io'
    'Sofia Pro'                    = 'draw.io and VS Code draw.io'
}

# Older Windows interfaces know this font by its short name
$ShortNames = @{ 'CaskaydiaMono Nerd Font Mono' = 'CaskaydiaMono NFM' }

$Main = {
    . $Helpers

    $fonts = Get-Content -Path $InventoryPath -Raw -ErrorAction Stop | ConvertFrom-Json
    $fonts | ForEach-Object { Install-UserFont -Font $_ } | Group-Object Status | Format-Table -Property Count, Name -AutoSize
    Send-FontChange
    Test-RequiredFont | Format-Table -AutoSize
}

$Helpers = {
    #region INSTALL
    # Copy and register font files.

    function Install-UserFont {
        # Install one font for the current user and return its outcome
        param($Font)

        $source      = Join-Path $BackupPath $Font.File
        $destination = Join-Path $FontPath $Font.File
        $registered  = (Get-Item -Path $RegistryPath -ErrorAction Ignore)?.GetValue($Font.Name)
        $status      = 'Installed'

        # Install only when the file or its registration is missing
        if ($registered -eq $destination -and (Test-Path -LiteralPath $destination)) {
            $status = 'Already installed'
        }
        elseif (-not (Test-Path -LiteralPath $source)) {
            $status = "Failed: $($Font.File) is not in the backup"
        }
        elseif (-not $PSCmdlet.ShouldProcess($Font.Name, 'Install font')) {
            $status = 'Preview only'
        }
        else {
            New-Item -ItemType Directory -Path $FontPath -Force | Out-Null

            # A font file in use is already the right one, so do not replace it
            if (-not (Test-Path -LiteralPath $destination)) {
                Copy-Item -LiteralPath $source -Destination $destination -ErrorAction Stop
            }

            # Create the key only when missing, because -Force would clear it
            if (-not (Test-Path $RegistryPath)) { New-Item -Path $RegistryPath -Force | Out-Null }
            New-ItemProperty -Path $RegistryPath -Name $Font.Name -Value $destination -PropertyType String -Force | Out-Null
        }

        [pscustomobject]@{ Status = $status; Name = $Font.Name }
    }

    function Send-FontChange {
        # Load the registered fonts now, so signing out is not needed
        if ($WhatIfPreference) { return }

        Add-Type -Namespace Rebuild -Name FontApi -MemberDefinition @'
[DllImport("gdi32.dll", CharSet = CharSet.Unicode)]
public static extern int AddFontResourceW(string path);
[DllImport("user32.dll")]
public static extern IntPtr SendMessageTimeoutW(IntPtr window, uint message, IntPtr w, IntPtr l, uint flags, uint timeout, out IntPtr result);
'@
        Get-ChildItem -LiteralPath $FontPath -File | ForEach-Object { [Rebuild.FontApi]::AddFontResourceW($_.FullName) | Out-Null }

        # Tell open windows that the font list changed (WM_FONTCHANGE)
        $result = [IntPtr]::Zero
        [Rebuild.FontApi]::SendMessageTimeoutW([IntPtr]0xFFFF, 0x1D, [IntPtr]::Zero, [IntPtr]::Zero, 2, 1000, [ref]$result) | Out-Null
    }
    #endregion

    #region CHECK
    # Confirm that app settings will find their fonts.

    function Test-RequiredFont {
        # Return whether Windows can find each font that apps ask for
        Add-Type -AssemblyName System.Drawing
        $families = [Drawing.Text.InstalledFontCollection]::new().Families.Name

        foreach ($font in $RequiredFonts.Keys) {
            [pscustomobject]@{
                Font      = $font
                UsedBy    = $RequiredFonts[$font]
                Available = $font -in $families -or ($ShortNames[$font] -and $ShortNames[$font] -in $families)
            }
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
