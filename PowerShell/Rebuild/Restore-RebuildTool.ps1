<#
.SYNOPSIS
    Reinstall VS Code and Azure CLI extensions, modules, npm tools, and PATH entries.

.DESCRIPTION
    Reads the lists from Export-RebuildInventory.ps1 and installs the current
    version of anything that is missing. PATH entries are added only when their
    folder exists, and WinGet package folders are left to WinGet. Delete a line
    from a list to leave that item out. Items already present are left alone, so
    the script can be rerun. Use -WhatIf to preview changes.

.CONTEXT
    Workstation rebuild: restore phase, run on the new installation after apps
    and links are restored, so modules go to the linked PowerShell folder.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: Restore-RebuildTool.ps1
    Last Modified: 2026-12-24
    Revision History:
        2026-12-24 - Add Azure CLI extensions for each profile
        2026-12-24 - Initial version
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$InventoryPath = (Join-Path $env:USERPROFILE 'OneDrive\Apps\Rebuild\Inventory'),

    [ValidateSet('Extension', 'Npm', 'Module', 'AzureCli', 'Path')]
    [string[]]$Type = @('Extension', 'Npm', 'Module', 'AzureCli', 'Path')
)

$Main = {
    . $Helpers

    if ('Extension' -in $Type) { Restore-CodeExtension }
    if ('Npm' -in $Type) { Restore-NpmPackage }
    if ('Module' -in $Type) { Restore-UserModule }
    if ('AzureCli' -in $Type) { Restore-AzureCliExtension }
    if ('Path' -in $Type) { Restore-PathEntry }
}

$Helpers = {
    #region SHARED
    # Read lists and run installers in one consistent way.

    function Get-InventoryList {
        # Return the entries in one inventory list
        param([string]$Name)

        Get-Content -Path (Join-Path $InventoryPath "$Name.json") -Raw -ErrorAction Stop | ConvertFrom-Json
    }

    function Install-Item {
        # Install one missing item and return its outcome
        param([string]$Kind, [string]$Name, [bool]$Present, [scriptblock]$Action)

        $status = 'Already installed'

        # Report a failure for this item and let the others continue
        if (-not $Present) {
            $status = 'Preview only'

            if ($PSCmdlet.ShouldProcess($Name, "Install $Kind")) {
                try {
                    & $Action | Out-Host
                    $status = 'Installed'
                }
                catch {
                    $status = "Failed: $($_.Exception.Message)"
                }
            }
        }

        [pscustomobject]@{ Status = $status; Type = $Kind; Name = $Name }
    }

    function Confirm-ExitCode {
        # Turn a failed command into an error
        if ($LASTEXITCODE -ne 0) { throw "exit code $LASTEXITCODE" }
    }
    #endregion

    #region TOOLS
    # Restore each kind of developer tool.

    function Restore-CodeExtension {
        # Install missing VS Code extensions
        $installed = @(code --list-extensions)

        foreach ($id in Get-InventoryList -Name 'vscode-extensions') {
            Install-Item -Kind 'Extension' -Name $id -Present ($id -in $installed) -Action {
                code --install-extension $id
                Confirm-ExitCode
            }
        }
    }

    function Restore-NpmPackage {
        # Install missing global npm packages, except npm itself
        $installed = (npm ls --global --depth=0 --json | ConvertFrom-Json).dependencies.PSObject.Properties.Name

        foreach ($package in Get-InventoryList -Name 'npm-packages' | Where-Object Name -NE 'npm') {
            Install-Item -Kind 'Npm' -Name $package.Name -Present ($package.Name -in $installed) -Action {
                npm install --global $package.Name
                Confirm-ExitCode
            }
        }
    }

    function Restore-UserModule {
        # Install missing PowerShell modules for the current user
        $installed = @((Get-Module -ListAvailable).Name | Select-Object -Unique)

        foreach ($module in Get-InventoryList -Name 'powershell-modules') {
            Install-Item -Kind 'Module' -Name $module.Name -Present ($module.Name -in $installed) -Action {
                Install-PSResource -Name $module.Name -Repository PSGallery -Scope CurrentUser -TrustRepository -AcceptLicense -ErrorAction Stop
            }
        }
    }

    function Restore-AzureCliExtension {
        # Install missing Azure CLI extensions in the profile that used them
        $root     = Join-Path $env:USERPROFILE '.azure'
        $previous = $env:AZURE_CONFIG_DIR

        # Azure CLI keeps separate extensions for each configuration folder
        try {
            foreach ($extension in Get-InventoryList -Name 'azure-cli-extensions') {
                $folder = $extension.Profile ? (Join-Path $root 'profiles' $extension.Profile) : $root
                $label  = '{0} ({1})' -f $extension.Name, ($extension.Profile ? $extension.Profile : 'default')
                $env:AZURE_CONFIG_DIR = $folder

                Install-Item -Kind 'AzureCli' -Name $label -Present (Test-Path (Join-Path $folder 'cliextensions' $extension.Name)) -Action {
                    az extension add --name $extension.Name --only-show-errors
                    Confirm-ExitCode
                }
            }
        }
        finally {
            $env:AZURE_CONFIG_DIR = $previous
        }
    }

    function Restore-PathEntry {
        # Add missing PATH entries whose folders exist on this installation
        $key     = Get-Item -Path 'HKCU:\Environment'
        $current = @($key.GetValue('Path', '', 'DoNotExpandEnvironmentNames') -split ';' | Where-Object { $_ })
        $known   = $current | ForEach-Object { [Environment]::ExpandEnvironmentVariables($_).TrimEnd('\') }

        # Skip folders that belong to WinGet or no longer exist
        $missing = @(
            (Get-InventoryList -Name 'path-entries').Path |
                Where-Object {
                    $_ -notmatch '\\WinGet\\Packages\\' -and
                    $_.TrimEnd('\') -notin $known -and
                    (Test-Path -LiteralPath $_)
                }
        )

        # Save once, keeping any variables in the existing entries
        if ($missing -and $PSCmdlet.ShouldProcess('User PATH', "Add $($missing -join ', ')")) {
            Set-ItemProperty -Path 'HKCU:\Environment' -Name 'Path' -Value (($current + $missing) -join ';') -Type ExpandString
        }

        foreach ($entry in $missing) {
            [pscustomobject]@{ Status = $WhatIfPreference ? 'Preview only' : 'Added; sign out to apply'; Type = 'Path'; Name = $entry }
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
