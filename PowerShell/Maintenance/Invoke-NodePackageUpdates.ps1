<#
.SYNOPSIS
    Update globally installed npm packages.

.DESCRIPTION
    Updates global npm packages, compares before-and-after versions, and opens an
    indexed maintenance log. Then updates the global agent skills managed by the
    skills CLI: updates every installed skill, installs skills not yet installed
    (discover) only from the repositories listed under discoverSources in
    Invoke-NodePackageUpdates.json, and removes skills deleted upstream (prune),
    logging each skill that was added, updated, or pruned. A skill installed from
    an unlisted repository is updated on its own, without the rest of that
    repository. Register or unregister the current user's Windows logon task with
    the supplied switches.

.CONTEXT
    Windows logon maintenance automation.

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Last Modified: 2026-12-28
    Revision History:
        2026-12-28 - Write the log in CMTrace format so CMTrace Open shows it in columns.
        2026-12-28 - Discover new skills only from the repositories listed in Invoke-NodePackageUpdates.json.
        2026-12-22 - Discover newly published skills and prune skills deleted upstream, logging each one.
        2026-12-22 - Update global agent skills with the skills CLI and log each skill that changed.
        2026-12-21 - Move the shared log folder from Roaming to Local AppData.
        2026-11-25 - Support controller log reporting and presentation.
        2026-11-25 - Distinguish npm install counts from version comparison results.
        2026-11-25 - Log global dependency version changes around npm updates.
        2026-11-24 - Save and open indexed logs in the shared maintenance folder.
        2026-11-24 - Allow Puppeteer browser installation during updates.
        2026-11-24 - Initial version.
#>
[CmdletBinding(DefaultParameterSetName = 'Run')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Register')]
    [switch]$Register,

    [Parameter(Mandatory, ParameterSetName = 'Unregister')]
    [switch]$Unregister,

    [Parameter(ParameterSetName = 'Register')]
    [Parameter(ParameterSetName = 'Unregister')]
    [string]$TaskPath = '\Custom Tasks\'
)

# Keep the task identity consistent across registration and removal.
$TaskName = 'Update Node Packages At Logon'

# List the repositories whose new skills are installed automatically.
$SkillConfigPath = Join-Path $PSScriptRoot 'Invoke-NodePackageUpdates.json'

# Load the shared CMTrace log writer.
. (Join-Path $PSScriptRoot 'CMTraceLog.ps1')

$Main = {
    . $Helpers

    # Route task management separately from package maintenance.
    if ($Register -or $Unregister) {
        Set-NodeUpdateTask
        return
    }
    Invoke-NodePackageUpdate
}

$Helpers = {
    function Set-NodeUpdateTask {
        # Register or remove the current user's logon task.
        $normalizedPath = '\' + $TaskPath.Trim(' ', '\') + '\'
        if ($TaskPath.Trim(' ', '\').Length -eq 0) { $normalizedPath = '\' }

        # Remove only the named maintenance task when requested.
        if ($Unregister) {
            $existing = Get-ScheduledTask -TaskPath $normalizedPath -TaskName $TaskName -ErrorAction SilentlyContinue
            if ($existing) {
                Unregister-ScheduledTask -TaskPath $normalizedPath -TaskName $TaskName -Confirm:$false
            }
            return
        }

        # Resolve the actual executable and require an existing task folder.
        $pwsh = (Get-Process -Id $PID).Path
        if ($PSVersionTable.PSEdition -ne 'Core') { throw 'Register this task from PowerShell 7.' }
        $user = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        $service = New-Object -ComObject Schedule.Service
        $service.Connect()
        $folderPath = if ($normalizedPath -eq '\') { '\' } else { $normalizedPath.TrimEnd('\') }
        $null = $service.GetFolder($folderPath)
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet -Compatibility Win8 -AllowStartIfOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -Priority 7 -ExecutionTimeLimit (New-TimeSpan -Hours 2)
        $arguments = '-NoProfile -WindowStyle Hidden -File "{0}"' -f $PSCommandPath
        $action = New-ScheduledTaskAction -Execute $pwsh -Argument $arguments -WorkingDirectory $PSScriptRoot
        $definition = New-ScheduledTask -Action $action -Principal $principal -Trigger $trigger -Settings $settings
        Register-ScheduledTask -TaskPath $normalizedPath -TaskName $TaskName -InputObject $definition -Force -ErrorAction Stop | Out-Null
        Get-ScheduledTask -TaskPath $normalizedPath -TaskName $TaskName -ErrorAction Stop
    }

    function Get-GlobalPackageSnapshot {
        # Capture every installed global package and its dependency versions.
        param(
            [Parameter(Mandatory)]
            [string]$NpmPath
        )

        $jsonOutput = & $NpmPath list --global --all --json --loglevel=error 2>$null
        $packageTree = ($jsonOutput -join [Environment]::NewLine) | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        $snapshot = @{}
        Add-DependencyVersion -Dependencies $packageTree.dependencies -Snapshot $snapshot
        return $snapshot
    }

    function Add-DependencyVersion {
        # Collect each installed package version from a nested npm dependency tree.
        param(
            [Parameter(Mandatory)]
            [System.Collections.IDictionary]$Dependencies,

            [Parameter(Mandatory)]
            [hashtable]$Snapshot
        )

        # Walk each dependency entry to build the package-version inventory.
        foreach ($dependency in $Dependencies.GetEnumerator()) {
            $packageName = [string]$dependency.Key
            $package = $dependency.Value

            # Keep every observed version when the tree contains duplicates.
            if ($package.version) {
                if (-not $Snapshot.ContainsKey($packageName)) {
                    $Snapshot[$packageName] = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                }
                $null = $Snapshot[$packageName].Add([string]$package.version)
            }

            # Include nested dependencies as well as top-level global packages.
            if ($package.dependencies -is [System.Collections.IDictionary]) {
                Add-DependencyVersion -Dependencies $package.dependencies -Snapshot $Snapshot
            }
        }
    }

    function Write-GlobalPackageChanges {
        # Write added, removed, and version-changed global packages to the run log.
        param(
            [Parameter(Mandatory)]
            [hashtable]$Before,

            [Parameter(Mandatory)]
            [hashtable]$After,

            [Parameter(Mandatory)]
            [string]$LogPath
        )

        $changedPackageCount = 0
        $packageNames = @($Before.Keys + $After.Keys | Sort-Object -Unique)

        # Compare the installed version set for every package name in either snapshot.
        foreach ($packageName in $packageNames) {
            $beforeVersions = if ($Before.ContainsKey($packageName)) { @($Before[$packageName]) } else { @() }
            $afterVersions = if ($After.ContainsKey($packageName)) { @($After[$packageName]) } else { @() }
            $beforeText = $beforeVersions -join ', '
            $afterText = $afterVersions -join ', '

            # Report package names that were added or removed from the global tree.
            if ($beforeVersions.Count -eq 0) {
                "Added: $packageName@$afterText" | Write-CMTraceLog -Path $LogPath -Component 'Node packages'
                $changedPackageCount++
            }
            elseif ($afterVersions.Count -eq 0) {
                "Removed: $packageName@$beforeText" | Write-CMTraceLog -Path $LogPath -Component 'Node packages'
                $changedPackageCount++
            }
            elseif ($beforeText -ne $afterText) {
                if ($beforeVersions.Count -eq 1 -and $afterVersions.Count -eq 1) {
                    "Updated: $packageName $beforeText -> $afterText" | Write-CMTraceLog -Path $LogPath -Component 'Node packages'
                }
                else {
                    "Dependency versions changed: $packageName (before: $beforeText; after: $afterText)" | Write-CMTraceLog -Path $LogPath -Component 'Node packages'
                }
                $changedPackageCount++
            }
        }

        # Label the comparison result separately from npm's install summary.
        if ($changedPackageCount -eq 0) {
            'Version comparison: no installed global package versions changed.' | Write-CMTraceLog -Path $LogPath -Component 'Node packages'
        }
        else {
            "Version comparison: $changedPackageCount package names were added, removed, or changed version." | Write-CMTraceLog -Path $LogPath -Component 'Node packages'
        }
    }

    function Get-AgentSkillSnapshot {
        # Read each globally installed agent skill's source and content hash from the skills lock file.
        param(
            [string]$LockPath = (Join-Path $HOME '.agents\.skill-lock.json')
        )

        $snapshot = @{}

        # A missing lock file means no skills are installed yet.
        if (-not (Test-Path -LiteralPath $LockPath -PathType Leaf)) {
            return $snapshot
        }

        $lock = Get-Content -LiteralPath $LockPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        foreach ($entry in $lock.skills.PSObject.Properties) {
            $snapshot[$entry.Name] = [pscustomobject]@{
                Source = [string]$entry.Value.source
                Hash   = [string]$entry.Value.skillFolderHash
            }
        }

        return $snapshot
    }

    function Write-AgentSkillChanges {
        # Write added, pruned, and updated agent skills to the run log in the controller's evidence format.
        param(
            [Parameter(Mandatory)]
            [hashtable]$Before,

            [Parameter(Mandatory)]
            [hashtable]$After,

            [Parameter(Mandatory)]
            [string]$LogPath
        )

        $addedCount = 0
        $prunedCount = 0
        $updatedCount = 0
        $skillNames = @($Before.Keys + $After.Keys | Sort-Object -Unique)

        # Compare each skill's content hash between the two snapshots.
        foreach ($skillName in $skillNames) {
            if (-not $Before.ContainsKey($skillName)) {
                "Added: skill $skillName ($($After[$skillName].Source)) - newly discovered" | Write-CMTraceLog -Path $LogPath -Component 'Agent skills'
                $addedCount++
            }
            elseif (-not $After.ContainsKey($skillName)) {
                "Removed: skill $skillName ($($Before[$skillName].Source)) - deleted upstream, pruned" | Write-CMTraceLog -Path $LogPath -Component 'Agent skills'
                $prunedCount++
            }
            elseif ($Before[$skillName].Hash -ne $After[$skillName].Hash) {
                $beforeHash = $Before[$skillName].Hash.Substring(0, [Math]::Min(7, $Before[$skillName].Hash.Length))
                $afterHash = $After[$skillName].Hash.Substring(0, [Math]::Min(7, $After[$skillName].Hash.Length))
                "Updated: skill $skillName ($($After[$skillName].Source)) $beforeHash -> $afterHash" | Write-CMTraceLog -Path $LogPath -Component 'Agent skills'
                $updatedCount++
            }
        }

        "Summary: agent skills: $($After.Count) installed, $addedCount added, $prunedCount pruned, $updatedCount updated." | Write-CMTraceLog -Path $LogPath -Component 'Agent skills'
    }

    function Get-DeletedUpstreamSkill {
        # Ask the skills CLI which installed global skills no longer exist in their source repository.
        param(
            [Parameter(Mandatory)]
            [string]$SkillsPath
        )

        $output = & $SkillsPath check --global --json 2>$null | Out-String
        if ($LASTEXITCODE -ne 0) {
            throw "skills check exited with code $LASTEXITCODE."
        }

        # The JSON array follows a few progress lines; it starts at the first line that begins with a bracket.
        $arrayStart = [regex]::Match($output, '(?m)^\[')
        if (-not $arrayStart.Success) {
            return @()
        }

        $results = $output.Substring($arrayStart.Index) | ConvertFrom-Json -ErrorAction Stop
        return @($results | Where-Object { $_.status -eq 'skipped' -and $_.reason -eq 'Deleted upstream' })
    }

    function Test-AgentSkillModifiedLocally {
        # Report whether a skill's files changed after the CLI installed it, so a local edit is never pruned.
        param(
            [Parameter(Mandatory)]
            [string]$Name,

            [string]$LockPath = (Join-Path $HOME '.agents\.skill-lock.json'),

            [string]$SkillsRoot = (Join-Path $HOME '.agents\skills')
        )

        $folder = Join-Path -Path $SkillsRoot -ChildPath $Name
        if (-not (Test-Path -LiteralPath $folder -PathType Container)) {
            return $false
        }

        # Compare the newest file time with the install time recorded in the lock file.
        $lock = Get-Content -LiteralPath $LockPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        $installedAt = $lock.skills.$Name.updatedAt
        if ($installedAt -is [datetime]) {
            $installedAtUtc = $installedAt.ToUniversalTime()
        }
        else {
            $installedAtUtc = [datetimeoffset]::Parse([string]$installedAt).UtcDateTime
        }

        $newestFile = Get-ChildItem -LiteralPath $folder -Recurse -File -Force |
            Measure-Object -Property LastWriteTimeUtc -Maximum

        # Allow two minutes of slack because the CLI writes files and the lock entry moments apart.
        return ($null -ne $newestFile.Maximum -and $newestFile.Maximum -gt $installedAtUtc.AddMinutes(2))
    }

    function Remove-DeletedUpstreamSkill {
        # Remove skills deleted upstream unless edited locally; the lock file comparison reports what was removed.
        param(
            [Parameter(Mandatory)]
            [string]$SkillsPath,

            [Parameter(Mandatory)]
            [string]$LogPath
        )

        $deletedSkills = @(Get-DeletedUpstreamSkill -SkillsPath $SkillsPath)
        if ($deletedSkills.Count -gt 0) {
            'Agent skills: the CLI skips deletion for global skills in non-interactive mode, so the script prunes these with skills remove.' | Write-CMTraceLog -Path $LogPath -Component 'Agent skills'
        }

        # Handle each deleted-upstream skill separately so one failure does not block the rest.
        foreach ($skill in $deletedSkills) {
            $skillName = [string]$skill.name

            # Reject unexpected names because the value becomes a folder path and a command argument.
            if ($skillName -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
                "WARNING: Not pruning skill '$skillName': the name is not a plain skill name." | Write-CMTraceLog -Path $LogPath -Component 'Agent skills'
                continue
            }

            if (Test-AgentSkillModifiedLocally -Name $skillName) {
                "WARNING: Not pruning skill $skillName ($($skill.source)): it was deleted upstream, but its files changed after installation." | Write-CMTraceLog -Path $LogPath -Component 'Agent skills'
                continue
            }

            $removeOutput = & $SkillsPath remove $skillName --global --yes 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0) {
                "WARNING: Could not prune skill $skillName ($($skill.source)): skills remove exited with code $LASTEXITCODE. $($removeOutput.Trim())" | Write-CMTraceLog -Path $LogPath -Component 'Agent skills'
            }
        }
    }

    function Get-SkillDiscoverySource {
        # Read the repositories whose new skills may be installed; without a usable file, discover nothing.
        param(
            [Parameter(Mandatory)]
            [string]$ConfigPath,

            [Parameter(Mandatory)]
            [string]$LogPath
        )

        # Treat a missing or unreadable file as no discovery so installed skills still update.
        try {
            $config = Get-Content -LiteralPath $ConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        }
        catch {
            "WARNING: Could not read '$ConfigPath'; no new agent skills will be discovered: $_" | Write-CMTraceLog -Path $LogPath -Component 'Agent skills'
            return
        }

        # Accept only owner/repo names because each value becomes a command argument.
        foreach ($source in @($config.discoverSources | Where-Object { $_ } | Select-Object -Unique)) {
            if ($source -match '^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$') {
                $source
            }
            else {
                "WARNING: Ignoring discovery source '$source': expected the form owner/repo." | Write-CMTraceLog -Path $LogPath -Component 'Agent skills'
            }
        }
    }

    function Invoke-SkillsUpdateCommand {
        # Run one skills update command, log its readable output, and return its exit code.
        param(
            [Parameter(Mandatory)]
            [string]$SkillsPath,

            [Parameter(Mandatory)]
            [string[]]$ArgumentList,

            [Parameter(Mandatory)]
            [string]$LogPath
        )

        "Agent skills: running skills $($ArgumentList -join ' ')" | Write-CMTraceLog -Path $LogPath -Component 'Agent skills'
        $cliOutput = & $SkillsPath @ArgumentList 2>&1 | Out-String
        $exitCode = $LASTEXITCODE

        # Drop the CLI's terminal escape codes and spinner frames so the log keeps only readable progress lines.
        $cliOutput -replace '\x1B\[[0-9;?]*[A-Za-z]', "`n" -split '\r?\n' |
            Where-Object { $_.Trim() -and $_ -notmatch '^\s*[\u25D0-\u25D3]\s+Downloading' } |
            Write-CMTraceLog -Path $LogPath -Component 'Agent skills'

        return $exitCode
    }

    function Invoke-AgentSkillUpdate {
        # Update global agent skills and log what changed; return $false when the update fails.
        param(
            [Parameter(Mandatory)]
            [string]$LogPath
        )

        # The skills CLI is itself a global npm package; log a warning and skip when it is absent.
        $skillsCommand = Get-Command skills.cmd -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $skillsCommand) {
            'WARNING: The skills CLI was not found; agent skill updates were skipped.' | Write-CMTraceLog -Path $LogPath -Component 'Agent skills'
            return $true
        }

        # Capture the installed skills before updating so changes can be reported.
        $beforeSnapshot = $null
        try {
            $beforeSnapshot = Get-AgentSkillSnapshot
        }
        catch {
            "WARNING: Could not read the agent skill lock file before updating: $_" | Write-CMTraceLog -Path $LogPath -Component 'Agent skills'
        }

        # Update every installed skill without adding others from the same repositories.
        $updateArguments = @('update', '--global', '--yes')
        $exitCode = Invoke-SkillsUpdateCommand -SkillsPath $skillsCommand.Source -ArgumentList $updateArguments -LogPath $LogPath

        # Install new skills only from the configured repositories, keeping the first failure's exit code.
        foreach ($source in @(Get-SkillDiscoverySource -ConfigPath $SkillConfigPath -LogPath $LogPath)) {
            $discoverArguments = $updateArguments + @('--discover', '--source', $source)
            $discoverExitCode = Invoke-SkillsUpdateCommand -SkillsPath $skillsCommand.Source -ArgumentList $discoverArguments -LogPath $LogPath
            if ($exitCode -eq 0) { $exitCode = $discoverExitCode }
        }

        # Prune after updating; the CLI's own --prune cannot remove global skills, so the script does it.
        if ($exitCode -eq 0) {
            try {
                Remove-DeletedUpstreamSkill -SkillsPath $skillsCommand.Source -LogPath $LogPath
            }
            catch {
                "WARNING: Could not check for skills deleted upstream: $_" | Write-CMTraceLog -Path $LogPath -Component 'Agent skills'
            }
        }

        # Compare the lock file with the captured inventory to name each changed skill.
        if ($null -ne $beforeSnapshot) {
            try {
                Write-AgentSkillChanges -Before $beforeSnapshot -After (Get-AgentSkillSnapshot) -LogPath $LogPath
            }
            catch {
                "WARNING: Could not read the agent skill lock file after updating: $_" | Write-CMTraceLog -Path $LogPath -Component 'Agent skills'
            }
        }

        if ($exitCode -ne 0) {
            "ERROR: skills update exited with code $exitCode." | Write-CMTraceLog -Path $LogPath -Component 'Agent skills'
            return $false
        }

        return $true
    }

    function Invoke-NodePackageUpdate {
        # Record npm output and preserve a failure exit code for Task Scheduler.
        $logDirectory = Join-Path $env:LOCALAPPDATA '_UserPackageAndModuleUpdates'
        $null = New-Item -ItemType Directory -Path $logDirectory -Force
        $datePrefix = Get-Date -Format 'yyyy-MM-dd'
        $index = 1
        do {
            $logPath = Join-Path $logDirectory ('{0}-{1:D3}-NodePackageUpdates.log' -f $datePrefix, $index)
            $index++
        } while (Test-Path -LiteralPath $logPath)
        # Report the exact log to the controller when orchestrated.
        if ($env:MAINTENANCE_LOG_POINTER) { Set-Content -LiteralPath $env:MAINTENANCE_LOG_POINTER -Value $logPath }
        "===== npm global update started: $(Get-Date -Format s) =====" | Write-CMTraceLog -Path $logPath -Component 'Node packages'

        # Capture both npm diagnostics and the native process exit status.
        try {
            $npm = Get-Command npm.cmd -CommandType Application -ErrorAction Stop | Select-Object -First 1

            # Capture the installed dependency tree before npm changes it.
            $beforeSnapshot = $null
            try {
                $beforeSnapshot = Get-GlobalPackageSnapshot -NpmPath $npm.Source
            }
            catch {
                "WARNING: Could not capture the pre-update package list: $_" | Write-CMTraceLog -Path $logPath -Component 'Node packages'
            }

            'The npm summary below reports its installation result; version comparison is recorded separately.' | Write-CMTraceLog -Path $logPath -Component 'Node packages'
            & $npm.Source update --global --no-fund --no-audit --allow-scripts=puppeteer 2>&1 | Write-CMTraceLog -Path $logPath -Component 'Node packages'
            $exitCode = $LASTEXITCODE

            # Compare the resulting dependency tree with the captured inventory.
            if ($null -ne $beforeSnapshot) {
                try {
                    $afterSnapshot = Get-GlobalPackageSnapshot -NpmPath $npm.Source
                    Write-GlobalPackageChanges -Before $beforeSnapshot -After $afterSnapshot -LogPath $logPath
                }
                catch {
                    "WARNING: Could not capture or compare the post-update package list: $_" | Write-CMTraceLog -Path $logPath -Component 'Node packages'
                }
            }

            if ($exitCode -ne 0) {
                throw "npm exited with code $exitCode."
            }

            # Update agent skills after npm so the skills CLI itself is already current.
            $skillUpdateSucceeded = Invoke-AgentSkillUpdate -LogPath $logPath
            "===== npm global update completed: $(Get-Date -Format s) =====" | Write-CMTraceLog -Path $logPath -Component 'Node packages'
            if (-not $skillUpdateSucceeded) {
                throw 'The agent skill update failed.'
            }
        }
        catch {
            "ERROR: $_" | Write-CMTraceLog -Path $logPath -Component 'Node packages'
            throw
        }
        finally {
            # Present the run log even when npm reports a failure.
            try {
                if (-not $env:MAINTENANCE_LOG_POINTER) { Invoke-Item -LiteralPath $logPath -ErrorAction Stop }
            }
            catch {
                Write-Warning "Could not open update log '$logPath': $_"
            }
        }
    }
}

# Execute from the script directory and restore the caller's location.
try {
    Push-Location -Path $PSScriptRoot
    & $Main
}
finally {
    Pop-Location
}
