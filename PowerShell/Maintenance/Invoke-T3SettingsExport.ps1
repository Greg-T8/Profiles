<#
.SYNOPSIS
    Copy approved T3 Code settings into this public repository, or restore them.

.DESCRIPTION
    Copies the settings approved in T3SettingsExport.json, the keyboard shortcuts,
    and the approved themes from the T3 Code data folder to the "T3 Code" folder of
    this repository. Logs each setting that changed and the files that still wait
    for a manual review. Never commits or pushes.

    Settings that are not on the approved list are never copied. The export stops
    before writing anything when an approved value looks like a credential, an
    email address, or a path or name that identifies the user.

    Use -Restore to merge the shared settings back into T3 Code while it is closed.
    The files it replaces are backed up first. Use -WhatIf to preview a restore.

.CONTEXT
    Windows logon maintenance automation.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Program: Invoke-T3SettingsExport.ps1
    Last Modified: 2026-12-28
    Revision History:
        2026-12-28 - Initial version.
#>
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Export')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Restore')]
    [switch]$Restore,

    [string]$T3Path = (Join-Path $HOME '.t3\userdata'),

    [string]$SharePath = (Join-Path $PSScriptRoot '..\..\T3 Code'),

    [string]$ConfigPath = (Join-Path $PSScriptRoot 'T3SettingsExport.json'),

    [Parameter(ParameterSetName = 'Export')]
    [string]$LogDirectory = (Join-Path $env:LOCALAPPDATA '_UserPackageAndModuleUpdates')
)

# Name the log component and the files handled in full or in part.
$Component      = 'T3 settings'
$SettingsFiles  = 'settings.json', 'client-settings.json'
$KeybindingFile = 'keybindings.json'

# Describe values that must never reach the public repository.
$BlockedPatterns = [ordered]@{
    'a known credential format' = '(?i:\bbearer\s+\S{8,})|\b(sk|pk|rk)[-_][A-Za-z0-9_-]{16,}|\bgh[a-z]_[A-Za-z0-9]{20,}|\bgithub_pat_|\bglpat-|\bxox[a-z]-|\bAKIA[0-9A-Z]{16}|\bAIza[\w-]{30,}|\beyJ[\w-]{10,}\.|-----BEGIN '
    'a credential in a URL'     = '(?i)://[^/\s:@]+:[^/\s@]+@|[?&][\w-]*(token|key|secret|password|sig)='
    'an email address'          = '[\w.+-]+@[\w-]+\.[A-Za-z]{2,}'
    'a user folder or name'     = '(?i)[\\/](Users|home)[\\/]|\b{0}\b' -f [regex]::Escape($env:USERNAME)
}
$RandomTextPattern = '(?=[\w+/=-]*\d)(?=[\w+/=-]*[A-Za-z])[\w+/=-]{32,}'

# Load the shared CMTrace log writer.
. (Join-Path $PSScriptRoot 'CMTraceLog.ps1')

$Main = {
    . $Helpers

    # Route the restore separately from the maintenance export.
    if ($Restore) {
        Restore-T3Setting
        return
    }
    Invoke-T3SettingExport
}

$Helpers = {
    #region JSON
    # Read, write, and compare JSON without changing dates or key order.

    function Read-JsonFile {
        # Parse a JSON file, keeping dates as text and arrays as arrays
        param([string]$Path)

        Get-Content -LiteralPath $Path -Raw -ErrorAction Stop |
            ConvertFrom-Json -AsHashtable -NoEnumerate -DateKind String -ErrorAction Stop
    }

    function ConvertTo-CompactJson {
        # Convert one value to single-line JSON
        param($Value)

        ConvertTo-Json -InputObject $Value -Depth 50 -Compress
    }

    function Get-FlatValue {
        # List every value under its dotted path, treating an array as one value
        param($Value, [string]$Name)

        # Descend only into objects that have content
        if ($Value -is [System.Collections.IDictionary] -and $Value.Count) {
            foreach ($key in $Value.Keys) {
                Get-FlatValue -Value $Value[$key] -Name ($Name ? "$Name.$key" : $key)
            }
            return
        }
        [pscustomobject]@{ Name = $Name; Text = ConvertTo-CompactJson $Value }
    }

    function Get-ShortText {
        # Limit a value to a length that fits on one log line
        param([string]$Text)

        $Text.Length -gt 80 ? $Text.Substring(0, 77) + '...' : $Text
    }
    #endregion

    #region EXPORT
    # Select approved settings, check them, and copy what changed.

    function Get-SharedFile {
        # Build the public content of each file that T3 Code has on disk
        param($Config, [string]$LogPath)

        # Keep only approved settings, in the order the approved list gives them
        foreach ($name in $SettingsFiles) {
            $path = Join-Path $T3Path $name
            if (-not (Confirm-SourceFile -Path $path -Name $name -LogPath $LogPath)) { continue }

            $source = Read-JsonFile $path
            $shared = [ordered]@{}
            foreach ($key in $Config[$name].share) {
                if ($source.Contains($key)) { $shared[$key] = $source[$key] }
            }
            [pscustomobject]@{ Name = $name; Data = $shared; Text = ConvertTo-Json -InputObject $shared -Depth 50 }
        }

        # Write one shortcut per line so a diff shows whole shortcuts
        $path = Join-Path $T3Path $KeybindingFile
        if (Confirm-SourceFile -Path $path -Name $KeybindingFile -LogPath $LogPath) {
            $shortcuts = [ordered]@{}
            $lines     = foreach ($entry in (Read-JsonFile $path)) {
                $rule = [ordered]@{}
                foreach ($field in 'key', 'command', 'when') {
                    if ($entry.Contains($field)) { $rule[$field] = $entry[$field] }
                }
                $line             = ConvertTo-CompactJson $rule
                $shortcuts[$line] = $true
                "  $line"
            }
            [pscustomobject]@{ Name = $KeybindingFile; Data = $shortcuts; Text = "[`n$($lines -join ",`n")`n]" }
        }

        # Copy approved themes in full
        foreach ($theme in $Config.themes) {
            $name = "themes/$theme.json"
            $path = Join-Path $T3Path $name
            if (-not (Confirm-SourceFile -Path $path -Name $name -LogPath $LogPath)) { continue }

            $data = Read-JsonFile $path
            [pscustomobject]@{ Name = $name; Data = $data; Text = ConvertTo-Json -InputObject $data -Depth 50 }
        }
    }

    function Confirm-SourceFile {
        # Report a missing T3 Code file, whose shared copy is then left alone
        param([string]$Path, [string]$Name, [string]$LogPath)

        if (Test-Path -LiteralPath $Path -PathType Leaf) { return $true }
        "WARNING: $Name was not found in T3 Code; its shared copy was left alone." |
            Write-CMTraceLog -Path $LogPath -Component $Component
        $false
    }

    function Get-BlockedValue {
        # Name each value that must not be public, without revealing the value
        param([object[]]$File)

        foreach ($item in $File) {
            foreach ($value in (Get-FlatValue -Value $item.Data)) {
                # Check the name too, because a shortcut is stored as a name
                $text   = "$($value.Name) $($value.Text)".Replace('\\', '\')
                $reason = $BlockedPatterns.Keys |
                    Where-Object { $text -match $BlockedPatterns[$_] } |
                    Select-Object -First 1

                # Theme CSS can hold long embedded images, so skip the random-text check there
                if (-not $reason -and $value.Name -ne 'css' -and $value.Text -cmatch $RandomTextPattern) {
                    $reason = 'long random text'
                }
                if ($reason) {
                    $label = $item.Name -eq $KeybindingFile ? 'a shortcut' : $value.Name
                    "$($item.Name): $label looks like it contains $reason"
                }
            }
        }
    }

    function Get-UnreviewedName {
        # Name settings and themes that are on neither the shared nor the private list
        param($Config)

        foreach ($name in $SettingsFiles) {
            $path = Join-Path $T3Path $name
            if (-not (Test-Path -LiteralPath $path)) { continue }

            $known = @($Config[$name].share) + @($Config[$name].private)
            (Read-JsonFile $path).Keys |
                Where-Object { $_ -notin $known } |
                ForEach-Object { "$name $_" }
        }

        Get-ChildItem -Path (Join-Path $T3Path 'themes') -Filter '*.json' -File -ErrorAction Ignore |
            Where-Object { $_.BaseName -notin $Config.themes } |
            ForEach-Object { "theme $($_.BaseName)" }
    }

    function Get-SettingChange {
        # Describe how a file differs from its shared copy
        param($File, [string]$Destination)

        # Describe a first copy in one line instead of listing every value
        if (-not (Test-Path -LiteralPath $Destination)) { return "Added: $($File.Name)" }

        $oldData = Read-JsonFile $Destination

        # Compare shortcuts as whole entries
        if ($File.Name -eq $KeybindingFile) {
            $old = @($oldData | ForEach-Object { ConvertTo-CompactJson $_ })
            $new = @($File.Data.Keys)
            $new | Where-Object { $_ -cnotin $old } | ForEach-Object { "Added: $($File.Name): $_" }
            $old | Where-Object { $_ -cnotin $new } | ForEach-Object { "Removed: $($File.Name): $_" }
            return
        }

        # Compare every other file value by value
        $old = [ordered]@{}
        $new = [ordered]@{}
        Get-FlatValue -Value $oldData | ForEach-Object { $old[$_.Name] = $_.Text }
        Get-FlatValue -Value $File.Data | ForEach-Object { $new[$_.Name] = $_.Text }
        foreach ($name in $new.Keys) {
            if (-not $old.Contains($name)) {
                "Added: $($File.Name): $name = $(Get-ShortText $new[$name])"
            }
            elseif ($old[$name] -cne $new[$name]) {
                # Long values can look the same once shortened
                $before = Get-ShortText $old[$name]
                $after  = Get-ShortText $new[$name]
                $detail = $before -ceq $after ? 'changed (see the diff)' : "$before -> $after"
                "Updated: $($File.Name): $name $detail"
            }
        }
        $old.Keys | Where-Object { -not $new.Contains($_) } | ForEach-Object { "Removed: $($File.Name): $_" }
    }

    function Export-SharedFile {
        # Write one file when its content changed, and return what changed
        param($File)

        $destination = Join-Path $SharePath $File.Name

        # Ignore line endings, which Git may convert
        if (Test-Path -LiteralPath $destination) {
            $current = (Get-Content -LiteralPath $destination -Raw) -replace '\r\n', "`n"
            if ("$current".TrimEnd() -ceq ($File.Text -replace '\r\n', "`n")) { return }
        }

        $changes = @(Get-SettingChange -File $File -Destination $destination)
        if (-not $changes) { $changes = @("Updated: $($File.Name): order or layout only") }

        $null = New-Item -ItemType Directory -Path (Split-Path $destination) -Force
        Set-Content -LiteralPath $destination -Value ($File.Text -replace '\r\n', "`n") -Encoding utf8NoBOM -ErrorAction Stop
        $changes
    }

    function Write-ReviewStatus {
        # List the shared files that have not been committed yet
        param([string]$LogPath)

        # Do not take Git's index lock from a background task
        $status = & git --no-optional-locks -C $SharePath status --porcelain --untracked-files=all -- . 2>&1
        if ($LASTEXITCODE -ne 0) {
            "WARNING: Git status was not available: $status" | Write-CMTraceLog -Path $LogPath -Component $Component
            return
        }

        $names = @($status | ForEach-Object { "$_".Substring(3).Trim('"') -replace '^.*T3 Code/' })
        $text  = $names ? "$($names.Count) uncommitted files to review: $($names -join ', '). Folder: $SharePath" : 'nothing to review.'
        "Summary: T3 settings: $text" | Write-CMTraceLog -Path $LogPath -Component $Component -Severity Information
    }

    function New-ExportLog {
        # Reserve the next log path and give it to the maintenance controller
        $null  = New-Item -ItemType Directory -Path $LogDirectory -Force
        $date  = Get-Date -Format 'yyyy-MM-dd'
        $index = 1
        do {
            $path = Join-Path $LogDirectory ('{0}-{1:D3}-T3SettingsExport.log' -f $date, $index++)
        } while (Test-Path -LiteralPath $path)

        if ($env:MAINTENANCE_LOG_POINTER) { Set-Content -LiteralPath $env:MAINTENANCE_LOG_POINTER -Value $path }
        $path
    }

    function Invoke-T3SettingExport {
        # Run the export and record each change
        $logPath = New-ExportLog
        'T3 settings export started.' | Write-CMTraceLog -Path $logPath -Component $Component

        # Check everything before writing anything
        try {
            $config  = Read-JsonFile $ConfigPath
            $files   = @(Get-SharedFile -Config $config -LogPath $logPath)
            $blocked = @(Get-BlockedValue -File $files)
            if ($blocked) {
                $blocked | ForEach-Object { "ERROR: $_" } | Write-CMTraceLog -Path $logPath -Component $Component
                throw 'Nothing was copied, because some values must not be public.'
            }

            $changes = @($files | ForEach-Object { Export-SharedFile -File $_ })
            $changes | Write-CMTraceLog -Path $logPath -Component $Component -Severity Information
            "Summary: T3 settings: $($changes.Count) changes copied." |
                Write-CMTraceLog -Path $logPath -Component $Component -Severity Information

            # Point out settings that nobody has approved or rejected yet
            $unreviewed = @(Get-UnreviewedName -Config $config)
            if ($unreviewed) {
                "Summary: T3 settings: not copied until added to $(Split-Path $ConfigPath -Leaf): $($unreviewed -join ', ')" |
                    Write-CMTraceLog -Path $logPath -Component $Component -Severity Information
            }

            Write-ReviewStatus -LogPath $logPath
            'T3 settings export completed.' | Write-CMTraceLog -Path $logPath -Component $Component
        }
        catch {
            "ERROR: $_" | Write-CMTraceLog -Path $logPath -Component $Component
            throw
        }
        finally {
            # Show the result when the script is run by hand
            if (-not $env:MAINTENANCE_LOG_POINTER) {
                Read-CMTraceLog $logPath | ForEach-Object Message
                "Log: $logPath"
            }
        }
    }
    #endregion

    #region RESTORE
    # Merge the shared settings into T3 Code, keeping everything that is not shared.

    function Restore-T3Setting {
        # Restore every shared file while T3 Code is closed
        if (-not $WhatIfPreference -and (Get-Process -Name 'T3 Code*' -ErrorAction Ignore)) {
            throw 'Close T3 Code first, because it can overwrite restored settings.'
        }

        # Merge the settings files so private settings on this PC stay in place
        foreach ($name in $SettingsFiles) {
            $sharedPath = Join-Path $SharePath $name
            if (-not (Test-Path -LiteralPath $sharedPath)) { continue }

            $target  = Join-Path $T3Path $name
            $current = (Test-Path -LiteralPath $target) ? (Read-JsonFile $target) : [ordered]@{}
            $shared  = Read-JsonFile $sharedPath
            foreach ($key in $shared.Keys) { $current[$key] = $shared[$key] }
            Set-T3File -Path $target -Text (ConvertTo-Json -InputObject $current -Depth 50)
        }

        # Replace shortcuts and themes in full
        $whole = @(Get-Item -Path (Join-Path $SharePath $KeybindingFile), (Join-Path $SharePath 'themes\*.json') -ErrorAction Ignore)
        foreach ($file in $whole) {
            $folder = $file.Name -eq $KeybindingFile ? $T3Path : (Join-Path $T3Path 'themes')
            Set-T3File -Path (Join-Path $folder $file.Name) -Text (Get-Content -LiteralPath $file.FullName -Raw).TrimEnd()
        }
    }

    function Set-T3File {
        # Back up one T3 Code file, then replace its content
        param([string]$Path, [string]$Text)

        if (-not $PSCmdlet.ShouldProcess($Path, 'Restore shared settings')) { return }

        # Keep backups outside the themes folder, where T3 Code looks for themes
        $backup = $null
        if (Test-Path -LiteralPath $Path) {
            $folder = Join-Path $T3Path ('settings-backup-{0}' -f $RestoreStamp)
            $null   = New-Item -ItemType Directory -Path $folder -Force
            $backup = Join-Path $folder (Split-Path $Path -Leaf)
            Copy-Item -LiteralPath $Path -Destination $backup -ErrorAction Stop
        }

        $null = New-Item -ItemType Directory -Path (Split-Path $Path) -Force
        Set-Content -LiteralPath $Path -Value $Text -Encoding utf8NoBOM -ErrorAction Stop
        [pscustomobject]@{ Restored = $Path; Backup = $backup }
    }
    #endregion
}

# Resolve the shared folder and give one restore a single backup folder.
$SharePath    = [IO.Path]::GetFullPath($SharePath, $PWD.Path)
$T3Path       = [IO.Path]::GetFullPath($T3Path, $PWD.Path)
$RestoreStamp = Get-Date -Format 'yyyyMMdd-HHmmss'

# Execute from the script directory and restore the caller's location.
try {
    Push-Location -Path $PSScriptRoot
    & $Main
}
finally {
    Pop-Location
}
