<#
.SYNOPSIS
    Recreate Microsoft Edge profiles with only their names and colors.

.DESCRIPTION
    Reads browser-profiles.csv from Export-RebuildInventory.ps1 and adds each
    named or colored profile to the same Edge edition: Stable, Beta, Dev, or
    Canary. No account, favorite, password, or history is copied, so sign in to
    each profile afterward. Existing profiles are left alone, and the Edge
    profile list is copied before it is changed. Editions that are open or not
    installed wait, so the script can be rerun. Use -WhatIf to preview changes.

.CONTEXT
    Workstation rebuild: restore phase, run on the new installation after apps
    are installed and with every Edge edition closed.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: Restore-RebuildEdgeProfile.ps1
    Last Modified: 2026-12-24
    Revision History:
        2026-12-24 - Initial version
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ProfileListPath = (Join-Path $env:USERPROFILE 'OneDrive\Apps\Rebuild\Inventory\browser-profiles.csv'),

    # Folder that holds the Edge data folders, which a test can redirect
    [string]$DataPath = (Join-Path $env:LOCALAPPDATA 'Microsoft')
)

# Stop on errors so a partly read profile list is never saved
$ErrorActionPreference = 'Stop'

# Edge editions, with the folder that holds each program and its data
$Editions = [ordered]@{
    'Edge'        = @{ Folder = 'Edge'; Program = (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe') }
    'Edge Beta'   = @{ Folder = 'Edge Beta'; Program = (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge Beta\Application\msedge.exe') }
    'Edge Dev'    = @{ Folder = 'Edge Dev'; Program = (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge Dev\Application\msedge.exe') }
    'Edge Canary' = @{ Folder = 'Edge SxS'; Program = (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge SxS\Application\msedge.exe') }
}

# Suffix for the copy of each Edge profile list
$BackupSuffix = '.pre-rebuild-{0}' -f (Get-Date -Format 'yyyyMMdd-HHmmss')

$Main = {
    . $Helpers

    # A profile with no color is the unused one that Edge creates by itself
    $profiles = Import-Csv -Path $ProfileListPath | Where-Object Color

    foreach ($edition in $Editions.Keys) {
        $wanted = @($profiles | Where-Object Browser -EQ $edition)
        if ($wanted) { Restore-Edition -Edition $edition -Wanted $wanted }
    }
}

$Helpers = {
    #region EDITION
    # Add the missing profiles to one Edge edition.

    function Restore-Edition {
        # Add each missing profile and return its outcome
        param([string]$Edition, [object[]]$Wanted)

        # Edge rewrites its profile list when it closes, which would undo the change
        $program = $Editions[$Edition].Program
        $blocker = if (-not (Test-Path -LiteralPath $program)) { 'Waiting: not installed' }
        elseif (Get-Process -Name msedge -ErrorAction Ignore | Where-Object Path -EQ $program) { 'Waiting: close this Edge edition' }

        if ($blocker) {
            $Wanted | ForEach-Object { New-Result -Status $blocker -Edition $Edition -Name $_.Name }
            return
        }

        $root    = Join-Path $DataPath $Editions[$Edition].Folder 'User Data'
        $state   = Get-EdgeState -Root $root
        $changed = $false

        foreach ($item in $Wanted) {
            $status = 'Already present'

            # Match by name, because folder names differ between installations
            if ($item.Name -notin @($state.profile.info_cache.Values | ForEach-Object { $_.name })) {
                $status = 'Preview only'
                if ($PSCmdlet.ShouldProcess("$Edition - $($item.Name)", 'Create profile')) {
                    Add-EdgeProfile -Root $root -State $state -Item $item
                    $changed = $true
                    $status  = 'Created'
                }
            }
            New-Result -Status $status -Edition $Edition -Name $item.Name
        }

        if ($changed) { Save-EdgeState -Root $root -State $state }
    }

    function New-Result {
        # Return one outcome in the same shape for every profile
        param([string]$Status, [string]$Edition, [string]$Name)

        [pscustomobject]@{ Status = $Status; Edition = $Edition; Name = $Name }
    }
    #endregion

    #region PROFILE LIST
    # Read and write the list that Edge keeps for each edition.

    function Get-EdgeState {
        # Load the profile list, or start one when Edge was never opened
        param([string]$Root)

        $path  = Join-Path $Root 'Local State'
        $state = [ordered]@{}

        # Keep dates as text so saving does not change them
        if (Test-Path -LiteralPath $path) {
            $state = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable -DateKind String
        }

        # Add the parts that this script fills in
        if (-not $state.Contains('profile')) { $state['profile'] = [ordered]@{} }
        if (-not $state.profile.Contains('info_cache')) { $state.profile['info_cache'] = [ordered]@{} }
        $state
    }

    function Save-EdgeState {
        # Save the profile list after copying the previous one
        param([string]$Root, $State)

        $path = Join-Path $Root 'Local State'
        if (Test-Path -LiteralPath $path) { Copy-Item -LiteralPath $path -Destination "$path$BackupSuffix" }
        $State | ConvertTo-Json -Depth 100 -Compress | Set-Content -LiteralPath $path -NoNewline
    }

    function Add-EdgeProfile {
        # Create one profile folder and add it to the list
        param([string]$Root, $State, $Item)

        # Keep the original folder, because taskbar shortcuts open profiles by folder
        $number = $Item.Folder -match '^Profile (\d+)$' ? [int]$Matches[1] : 1

        # Otherwise use the next number that neither the list nor the disk uses
        while ($State.profile.info_cache.Contains("Profile $number") -or (Test-Path -LiteralPath (Join-Path $Root "Profile $number"))) {
            $number++
        }
        $folder = "Profile $number"

        # Edge stores colors as signed integers with an opaque top byte
        $color = [Convert]::ToInt32('FF' + $Item.Color.TrimStart('#'), 16)

        # The older theme type shows the chosen color itself, not a pastel version
        $settings = [ordered]@{
            autogenerated = @{ theme = @{ color = $color } }
            extensions    = @{ theme = @{ id = 'autogenerated_theme_id' } }
            profile       = @{ name = $Item.Name }
        }
        New-Item -ItemType Directory -Path (Join-Path $Root $folder) -Force | Out-Null
        $settings | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $Root $folder 'Preferences')

        # Edge fills in the remaining details when the profile first opens
        $State.profile.info_cache[$folder] = [ordered]@{
            name                    = $Item.Name
            is_using_default_name   = $false
            avatar_icon             = 'chrome://theme/IDR_PROFILE_AVATAR_20'
            profile_color_seed      = $color
            profile_highlight_color = $color
        }
        $State.profile['profiles_order']   = @($State.profile['profiles_order']) + $folder | Where-Object { $_ }
        $State.profile['profiles_created'] = [math]::Max([int]$State.profile['profiles_created'], $number + 1)
        if (-not $State.profile['last_used']) { $State.profile['last_used'] = $folder }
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
