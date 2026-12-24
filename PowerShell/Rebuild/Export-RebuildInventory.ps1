<#
.SYNOPSIS
    Record developer tools, startup entries, scheduled tasks, and fonts.

.DESCRIPTION
    Writes small text and JSON lists of the items that are easier to recreate
    than to copy: VS Code extensions, PowerShell modules, npm tools, startup
    entries, user PATH entries, fonts, printers, and unexpired certificates that
    have a private key. Edge and Chrome profile names and accounts are saved as
    CSV. Custom scheduled tasks are saved as XML definitions. The
    script only reads system state, and never exports private keys.

.CONTEXT
    Workstation rebuild: catalog phase, run on the old installation.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: Export-RebuildInventory.ps1
    Last Modified: 2026-12-24
    Revision History:
        2026-12-24 - Add taskbar pins and browser profile folders
        2026-12-24 - Add Azure CLI extensions for each profile
        2026-12-24 - Add browser profile names, accounts, and colors
        2026-12-24 - Initial version
#>

[CmdletBinding()]
param(
    [string]$OutputPath = (Join-Path $env:USERPROFILE 'OneDrive\Apps\Rebuild\Inventory')
)

# Stop on errors so an incomplete list is noticed
$ErrorActionPreference = 'Stop'

# Tasks to save: every custom task, plus app tasks that hold user choices
$TaskFolder = '\Custom Tasks\'
$ExtraTasks = @('HWiNFO')

# Browser data folders, relative to local app data
$Browsers = [ordered]@{
    'Edge'        = 'Microsoft\Edge\User Data'
    'Edge Beta'   = 'Microsoft\Edge Beta\User Data'
    'Edge Dev'    = 'Microsoft\Edge Dev\User Data'
    'Edge Canary' = 'Microsoft\Edge SxS\User Data'
    'Chrome'      = 'Google\Chrome\User Data'
}

$Main = {
    . $Helpers

    New-Item -ItemType Directory -Path (Join-Path $OutputPath 'Tasks') -Force | Out-Null
    Save-List -Name 'vscode-extensions' -Item (Get-CodeExtension)
    Save-List -Name 'powershell-modules' -Item (Get-UserModule)
    Save-List -Name 'npm-packages' -Item (Get-NpmPackage)
    Save-List -Name 'azure-cli-extensions' -Item (Get-AzureCliExtension)
    Save-List -Name 'startup-entries' -Item (Get-StartupEntry)
    Save-List -Name 'path-entries' -Item (Get-PathEntry)
    Save-List -Name 'fonts' -Item (Get-UserFont)
    Save-List -Name 'printers' -Item (Get-Printer | Select-Object Name, DriverName, PortName)
    Save-List -Name 'certificates' -Item (Get-KeyCertificate)
    Save-BrowserProfile
    Save-TaskbarPin
    Save-ScheduledTask
}

$Helpers = {
    #region OUTPUT
    # Save each list and report how many items it holds.

    function Save-List {
        # Write one list as JSON and return its count
        param([string]$Name, [object[]]$Item)

        $path = Join-Path $OutputPath "$Name.json"
        ConvertTo-Json -InputObject @($Item) -Depth 4 | Set-Content -Path $path
        [pscustomobject]@{ Item = $Name; Count = @($Item).Count; Path = $path }
    }

    function Save-ScheduledTask {
        # Save task definitions and return their count
        $tasks = @(Get-ScheduledTask -TaskPath $TaskFolder) +
            @(Get-ScheduledTask -TaskPath '\' | Where-Object TaskName -In $ExtraTasks)

        # Name each file after its task
        foreach ($task in $tasks) {
            $path = Join-Path $OutputPath 'Tasks' "$($task.TaskName).xml"
            Export-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath | Set-Content -Path $path
        }

        [pscustomobject]@{ Item = 'scheduled-tasks'; Count = $tasks.Count; Path = (Join-Path $OutputPath 'Tasks') }
    }
    #endregion

    #region BROWSERS
    # List browser profiles so they can be recreated by hand.

    function Save-BrowserProfile {
        # Write browser profiles as CSV and return their count
        $path     = Join-Path $OutputPath 'browser-profiles.csv'
        $profiles = @($Browsers.Keys | ForEach-Object { Get-BrowserProfile -Browser $_ })
        $profiles | Export-Csv -Path $path
        [pscustomobject]@{ Item = 'browser-profiles'; Count = $profiles.Count; Path = $path }
    }

    function Get-BrowserProfile {
        # Return the name, account, color, last use, and favorites count of each profile
        param([string]$Browser)

        $root      = Join-Path $env:LOCALAPPDATA $Browsers[$Browser]
        $statePath = Join-Path $root 'Local State'

        # Skip browsers that are not installed
        if (-not (Test-Path $statePath)) { return }

        $state = Get-Content -Path $statePath -Raw | ConvertFrom-Json -AsHashtable
        $state.profile.info_cache.GetEnumerator() |
            ForEach-Object {
                $bookmarks = Join-Path $root $_.Key 'Bookmarks'
                $lastUsed  = [DateTimeOffset]::FromUnixTimeSeconds([long]$_.Value.active_time).LocalDateTime

                [pscustomobject]@{
                    Browser   = $Browser
                    Name      = $_.Value.name
                    Folder    = $_.Key
                    Account   = $_.Value.user_name
                    Color     = Get-ProfileColor -Path (Join-Path $root $_.Key 'Preferences')
                    LastUsed  = $lastUsed.ToString('yyyy-MM-dd')
                    Favorites = (Test-Path $bookmarks) ? @(Select-String -Path $bookmarks -Pattern '"type": "url"').Count : 0
                }
            } |
            Sort-Object Name
    }

    function Get-ProfileColor {
        # Return the chosen theme color as hex, or nothing for the default theme
        param([string]$Path)

        # A profile that was never opened has no preferences
        if (-not (Test-Path $Path)) { return }

        # Newer themes use user_color2; older ones use the autogenerated color
        $settings = Get-Content -Path $Path -Raw | ConvertFrom-Json -AsHashtable
        $color    = $settings.browser.theme.user_color2 ?? $settings.autogenerated.theme.color

        # Colors are signed integers with transparency in the top byte
        if ($null -ne $color) { '#{0:X6}' -f ([long]$color -band 0xFFFFFF) }
    }
    #endregion

    #region TASKBAR
    # Save the pinned apps in order, with their shortcuts.

    function Save-TaskbarPin {
        # Copy pinned shortcuts, write their order, and return their count
        $folder = Join-Path $OutputPath 'Taskbar'
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
        Get-ChildItem -LiteralPath $folder -File | Remove-Item

        $shell = New-Object -ComObject WScript.Shell
        $pins  = @(foreach ($pin in Get-TaskbarPin) {
                if (-not $pin.File) {
                    [pscustomobject]@{ Name = $pin.AppId; AppId = $pin.AppId; Link = $null; Target = $null; Arguments = $null; Icon = $null }
                    continue
                }

                # Keep the profile picture icon, which Edge stores beside each profile
                $link = $shell.CreateShortcut($pin.File.FullName)
                $icon = $link.IconLocation -replace ',-?\d+$'
                if ($icon -like '*\Edge Profile.ico' -and (Test-Path -LiteralPath $icon)) {
                    Copy-Item -LiteralPath $icon -Destination (Join-Path $folder "$($pin.File.BaseName).ico")
                }
                Copy-Item -LiteralPath $pin.File.FullName -Destination $folder

                $item = (New-Object -ComObject Shell.Application).NameSpace($pin.File.DirectoryName).ParseName($pin.File.Name)
                [pscustomobject]@{
                    Name      = $pin.File.BaseName
                    AppId     = $item.ExtendedProperty('System.AppUserModel.ID')
                    Link      = $pin.File.Name
                    Target    = $link.TargetPath.Replace($env:USERPROFILE, '%USERPROFILE%')
                    Arguments = $link.Arguments.Replace($env:USERPROFILE, '%USERPROFILE%')
                    Icon      = $link.IconLocation.Replace($env:USERPROFILE, '%USERPROFILE%')
                }
            })

        $path = Join-Path $folder 'taskbar.json'
        ConvertTo-Json -InputObject $pins | Set-Content -LiteralPath $path
        [pscustomobject]@{ Item = 'taskbar'; Count = $pins.Count; Path = $path }
    }

    function Get-TaskbarPin {
        # Return pinned shortcuts and Store apps in taskbar order
        $data = (Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Taskband').Favorites
        $root = Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned'

        # Names are stored as two-byte text that can start on an odd or even byte
        $found = foreach ($offset in 0, 1) {
            $text = [Text.Encoding]::Unicode.GetString($data, $offset, ($data.Length - $offset) -band -2)

            foreach ($file in Get-ChildItem -LiteralPath $root -Filter '*.lnk' -File -Recurse -Force) {
                $index = $text.IndexOf($file.Name, [StringComparison]::Ordinal)
                if ($index -ge 0) { [pscustomobject]@{ Position = 2 * $index + $offset; Key = $file.FullName; File = $file; AppId = $null } }
            }
            foreach ($match in [regex]::Matches($text, '[A-Za-z0-9.\-]+_[a-z0-9]{13}![A-Za-z0-9.]+')) {
                [pscustomobject]@{ Position = 2 * $match.Index + $offset; Key = $match.Value; File = $null; AppId = $match.Value }
            }
        }

        # Store apps are recorded more than once, so keep the first of each
        $found | Sort-Object Position | Group-Object Key | ForEach-Object { $_.Group[0] } | Sort-Object Position
    }
    #endregion

    #region DEVELOPER TOOLS
    # List extensions, modules, and packages by the names used to install them.

    function Get-CodeExtension {
        # Return installed VS Code extension IDs
        code --list-extensions
    }

    function Get-UserModule {
        # Return user modules with their newest installed version
        Get-ChildItem -Path (Join-Path $env:USERPROFILE '.posh\PowerShell\Modules') -Directory |
            ForEach-Object {
                $versions = Get-ChildItem -Path $_.FullName -Directory |
                    Where-Object { $_.Name -as [version] } |
                    Sort-Object { [version]$_.Name }

                [pscustomobject]@{ Name = $_.Name; Version = $versions[-1].Name }
            }
    }

    function Get-NpmPackage {
        # Return global npm packages and versions
        $packages = (npm ls --global --depth=0 --json | ConvertFrom-Json).dependencies

        $packages.PSObject.Properties |
            ForEach-Object { [pscustomobject]@{ Name = $_.Name; Version = $_.Value.version } }
    }
    #endregion

    #region WINDOWS
    # List startup, environment, font, and certificate details.

    function Get-AzureCliExtension {
        # Return the extensions in the default Azure profile and each named profile
        $root    = Join-Path $env:USERPROFILE '.azure'
        $folders = @(Get-Item -Path $root -Force) + @(Get-ChildItem -Path (Join-Path $root 'profiles') -Directory)

        # An empty profile name means the default profile
        foreach ($folder in $folders) {
            Get-ChildItem -Path (Join-Path $folder.FullName 'cliextensions') -Directory -ErrorAction Ignore |
                ForEach-Object {
                    [pscustomobject]@{ Profile = $folder.FullName -eq $root ? '' : $folder.Name; Name = $_.Name }
                }
        }
    }

    function Get-StartupEntry {
        # Return startup commands from the registry and the Startup folders
        $keys = @(
            'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
            'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run'
            'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'
        )

        foreach ($key in $keys) {
            $item = Get-Item -Path $key
            foreach ($name in $item.Property) {
                [pscustomobject]@{ Source = $key; Name = $name; Command = $item.GetValue($name); Arguments = $null }
            }
        }

        # Shortcuts keep their program and arguments separately
        $shell   = New-Object -ComObject WScript.Shell
        $folders = [Environment]::GetFolderPath('Startup'), [Environment]::GetFolderPath('CommonStartup')
        Get-ChildItem -Path $folders -Filter '*.lnk' | ForEach-Object {
            $shortcut = $shell.CreateShortcut($_.FullName)
            [pscustomobject]@{ Source = $_.DirectoryName; Name = $_.Name; Command = $shortcut.TargetPath; Arguments = $shortcut.Arguments }
        }
    }

    function Get-PathEntry {
        # Return unique user PATH entries and whether each folder exists
        [Environment]::GetEnvironmentVariable('Path', 'User') -split ';' |
            Where-Object { $_ } |
            Select-Object -Unique |
            ForEach-Object { [pscustomobject]@{ Path = $_; Exists = Test-Path -LiteralPath $_ } }
    }

    function Get-UserFont {
        # Return the registered name and file of each font installed for this user
        $key = Get-Item -Path 'HKCU:\Software\Microsoft\Windows NT\CurrentVersion\Fonts'

        $key.Property | ForEach-Object {
            [pscustomobject]@{ Name = $_; File = Split-Path $key.GetValue($_) -Leaf }
        }
    }

    function Get-KeyCertificate {
        # Return unexpired certificates that have a private key
        Get-ChildItem -Path Cert:\CurrentUser\My, Cert:\LocalMachine\My |
            Where-Object { $_.HasPrivateKey -and $_.NotAfter -gt (Get-Date) } |
            Select-Object Subject, Issuer, Thumbprint,
                @{ Name = 'Expires'; Expression = { $_.NotAfter.ToString('yyyy-MM-dd') } },
                @{ Name = 'Store'; Expression = { $_.PSParentPath -replace '.*::', '' } }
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
