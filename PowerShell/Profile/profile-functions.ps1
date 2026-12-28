# ---------------------------------------------------------------------------
# Description   : Provide custom interactive PowerShell profile functions.
# Context       : Personal cross-host PowerShell profile.
# Author        : Greg Tate & coding agent
# Last Modified : 2026-12-28
# Revision History:
#   2026-12-28 - Let the File History wait command start when recent events have no protected time.
#   2026-12-19 - Add Claude Code general-workspace launcher.
#   2026-12-19 - Add Process Explorer settings backup command.
#   2026-12-19 - Add manual File History backup and progress monitoring commands.
#   2026-12-13 - Document File History status parameters and examples.
#   2026-12-13 - Add File History status and optional backup task start.
#   2026-11-11 - Resolve maintenance and WSL scripts from the Profile folder.
#   2026-11-11 - Update timing label for the renamed functions script.
#   2026-11-11 - Measure console-attached startup and first prompt calculation.
#   2026-11-11 - Add per-function profile load timing checkpoints.
# ---------------------------------------------------------------------------

#region PROFILE COMMAND FUNCTIONS
# Commands used by the profile aliases for Git, GitHub, Azure DevOps, and Docker workflows.

# Launch Claude Code from a dedicated workspace and return to the caller's location when it exits.
function claude-chat {
    [CmdletBinding()]
    param(
        [Parameter(ValueFromRemainingArguments)]
        [string[]]$ArgumentList
    )

    # Create the general-purpose workspace if it does not already exist.
    $workspace = Join-Path $HOME 'ClaudeWorkspace'
    New-Item -ItemType Directory -Path $workspace -Force | Out-Null

    Push-Location -Path $workspace
    try {
        # Forward any supplied arguments to Claude Code while using the dedicated workspace.
        & claude @ArgumentList
    }
    finally {
        # Restore the directory from which the user launched the function.
        Pop-Location
    }
}

# Record when this file begins executing after PowerShell has parsed it.
Write-ProfileTime 'profile-functions.ps1 execution started after parsing'

# Remove hidden formatting characters and parse File History event timestamps.
function ConvertFrom-FHProtectedTime {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Value
    )

    # Strip invisible format characters before parsing the event timestamp.
    $cleanValue = $Value -replace '\p{Cf}', ''

    # Events written while a backup is starting or unfinished have no protected time.
    if ([string]::IsNullOrWhiteSpace($cleanValue)) {
        return [datetime]::MinValue
    }

    return [datetime]::Parse(
        $cleanValue.Trim(),
        [Globalization.CultureInfo]::CurrentCulture
    )
}
Write-ProfileTime 'After function: ConvertFrom-FHProtectedTime'

# Launch the File History utility to request an immediate backup.
function Start-FileHistoryBackup {
    [CmdletBinding()]
    param()

    # Resolve the Windows File History manager executable.
    $fileHistoryManager = Join-Path $env:SystemRoot 'System32\FhManagew.exe'

    # Fail clearly when the Windows component is not available at the expected path.
    if (-not (Test-Path -LiteralPath $fileHistoryManager -PathType Leaf)) {
        throw "File History manager was not found: $fileHistoryManager"
    }

    Start-Process -FilePath $fileHistoryManager -ArgumentList '-backupnow' -PassThru
}
Write-ProfileTime 'After function: Start-FileHistoryBackup'

# Trigger a backup and wait until protected time advances and settles.
function Wait-FileHistoryBackup {
    [CmdletBinding()]
    param(
        [ValidateRange(1, 1440)]
        [int]$TimeoutMinutes = 15,
        [ValidateRange(1, 3600)]
        [int]$SettleSeconds = 30,
        [ValidateRange(1, 60)]
        [int]$PollSeconds = 3
    )

    # Capture the start time and most recent successful protection event as a baseline.
    $logName = 'Microsoft-Windows-FileHistory-Core/WHC'
    $startTime = Get-Date
    $deadline = $startTime.AddMinutes($TimeoutMinutes)
    $recent = @(Get-WinEvent -FilterHashtable @{
        LogName = $logName
        Id      = 100
    } -MaxEvents 100 -ErrorAction Stop)
    $baselineRecordId = $recent[0].RecordId

    # Use the latest known protected time, because the newest events may not have one.
    $baselineProtected = $recent |
        ForEach-Object { ConvertFrom-FHProtectedTime $_.Properties[1].Value } |
        Sort-Object -Descending |
        Select-Object -First 1

    Write-Host "`nFile History Backup Monitor" -ForegroundColor Cyan
    Write-Host '---------------------------'
    Write-Host "Started:          $startTime"
    Write-Host "Baseline:         $baselineProtected"
    Write-Host "Baseline Record:  $baselineRecordId"

    # Start a direct backup request and retain its process ID for the user.
    $process = Start-FileHistoryBackup
    Write-Host "`nBackup command launched. PID: $($process.Id)" -ForegroundColor Green

    # Track the newest protection timestamp and the event that produced it.
    $latestProtected = $baselineProtected
    $lastAdvance = $null
    $latestRecordId = $baselineRecordId

    # Poll newer events until protection advances and remains stable or the timeout expires.
    while ((Get-Date) -lt $deadline) {
        # Read events newer than the baseline so older history cannot be mistaken for this run.
        $events = @(
            Get-WinEvent -FilterHashtable @{
                LogName = $logName
                Id      = 100
            } -MaxEvents 100 -ErrorAction SilentlyContinue |
                Where-Object RecordId -gt $baselineRecordId |
                Sort-Object RecordId
        )

        # Advance the observed protection state when a newer event reports a later timestamp.
        foreach ($event in $events) {
            $protected = ConvertFrom-FHProtectedTime $event.Properties[1].Value

            if ($protected -gt $latestProtected) {
                $latestProtected = $protected
                $lastAdvance = Get-Date
                $latestRecordId = $event.RecordId

                Write-Host (
                    '[{0}] Protection advanced: {1}' -f
                    (Get-Date -Format 'HH:mm:ss'),
                    $latestProtected
                ) -ForegroundColor Yellow
            }
        }

        # Return success only after the protected timestamp has advanced and settled.
        if (
            $latestProtected -gt $baselineProtected -and
            $lastAdvance -and
            ((Get-Date) - $lastAdvance).TotalSeconds -ge $SettleSeconds
        ) {
            $completed = Get-Date

            return [PSCustomObject]@{
                Result            = 'Protection advanced; settled'
                Started           = $startTime
                Completed         = $completed
                Elapsed           = $completed - $startTime
                PreviousProtected = $baselineProtected
                CurrentProtected  = $latestProtected
                LastEventRecordId = $latestRecordId
            }
        }

        Start-Sleep -Seconds $PollSeconds
    }

    # Report the last observed state when no settled advance occurs before the deadline.
    $completed = Get-Date
    return [PSCustomObject]@{
        Result            = 'Timed out'
        Started           = $startTime
        Completed         = $completed
        Elapsed           = $completed - $startTime
        PreviousProtected = $baselineProtected
        CurrentProtected  = $latestProtected
        LastEventRecordId = $latestRecordId
    }
}
Write-ProfileTime 'After function: Wait-FileHistoryBackup'

# Report File History backup data, task state, and recent events.
function Check-FileHistoryStatus {
    <#
    .SYNOPSIS
        Reports File History backup data, task state, and recent events.

    .DESCRIPTION
        Measures files in the repository Data directory and reads the File History
        maintenance task and event logs. Returns scan and log availability alongside
        the results. A requested task start does not confirm backup progress.

    .PARAMETER StartFileHistory
        Requests a run of the File History maintenance scheduled task before checking status.

    .PARAMETER Root
        Specifies the repository root containing Data. Defaults to
        K:\FileHistory\<username>\<computer name>.

    .PARAMETER Hours
        Specifies how many hours of events to query. Defaults to 1; range is 1 to 8760.

    .PARAMETER MaxEventsPerLog
        Limits the number of events returned from each log. Defaults to 50; range is 1 to 1000.

    .EXAMPLE
        cfh

        Checks the default repository and events from the past hour.

    .EXAMPLE
        cfh -StartFileHistory

        Requests a maintenance task run and checks the current status.

    .EXAMPLE
        cfh -Root 'K:\FileHistory\gregt\GT-100821'

        Checks a specified repository root.

    .EXAMPLE
        cfh -Hours 24

        Queries events from the past 24 hours.

    .EXAMPLE
        cfh -MaxEventsPerLog 100

        Returns up to 100 events from each log.

    .EXAMPLE
        (cfh -Hours 24).Logs | ForEach-Object { $_.Events } | Format-List

        Displays the event details from the past 24 hours.
    #>
    [CmdletBinding()]
    param(
        [switch]$StartFileHistory,
        [string]$Root = (Join-Path "K:\FileHistory\$env:USERNAME" $env:COMPUTERNAME),
        [ValidateRange(1, 8760)]
        [int]$Hours = 1,
        [ValidateRange(1, 1000)]
        [int]$MaxEventsPerLog = 50
    )

    # Identify the configured maintenance task and request a run only when asked.
    $taskPath = '\Microsoft\Windows\FileHistory\'
    $taskName = 'File History (maintenance mode)'
    $startResult = 'Not requested'
    if ($StartFileHistory) {
        try {
            Start-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction Stop
            $startResult = 'Task start requested; backup progress is not confirmed'
        }
        catch {
            $startResult = "Task start failed: $($_.Exception.Message)"
        }
    }

    # Read scheduler state independently of the backup data and event logs.
    $taskState = try {
        (Get-ScheduledTask -TaskPath $taskPath -TaskName $taskName -ErrorAction Stop).State.ToString()
    }
    catch {
        "Unavailable: $($_.Exception.Message)"
    }

    # Measure actual backup files and flag incomplete or unavailable scans.
    $dataPath = Join-Path $Root 'Data'
    $fileCount = $null
    $sizeBytes = $null
    $scanStatus = 'Complete'
    try {
        $scanErrors = @()
        $stats = Get-ChildItem -LiteralPath $dataPath -Recurse -Force -File -ErrorAction Continue -ErrorVariable +scanErrors |
            Measure-Object -Property Length -Sum
        $fileCount = $stats.Count
        $sizeBytes = if ($null -eq $stats.Sum) { 0 } else { $stats.Sum }
        if ($scanErrors.Count -gt 0) {
            $scanStatus = "Incomplete: $($scanErrors.Count) enumeration error(s); totals may be partial"
        }
    }
    catch {
        $scanStatus = "Unavailable: $($_.Exception.Message)"
    }

    # Query both logs separately so unavailable logs are distinguishable from empty logs.
    $since = (Get-Date).AddHours(-$Hours)
    $logResults = foreach ($log in @('Microsoft-Windows-FileHistory-Engine/BackupLog', 'Microsoft-Windows-FileHistory-Core/WHC')) {
        try {
            $events = @(Get-WinEvent -FilterHashtable @{ LogName = $log; StartTime = $since } -MaxEvents $MaxEventsPerLog -ErrorAction Stop |
                Select-Object TimeCreated, Id, LevelDisplayName, Message, @{ Name = 'EventData'; Expression = { ($_.Properties | ForEach-Object Value) -join ' | ' } })
            [PSCustomObject]@{ LogName = $log; Status = 'OK'; Events = $events }
        }
        catch {
            if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') {
                [PSCustomObject]@{ LogName = $log; Status = 'No events in the selected period'; Events = @() }
            }
            else {
                [PSCustomObject]@{ LogName = $log; Status = "Unavailable: $($_.Exception.Message)"; Events = @() }
            }
        }
    }

    # Return structured values so callers can inspect or filter individual events.
    [PSCustomObject]@{
        Time        = Get-Date
        DataPath    = $dataPath
        ScanStatus  = $scanStatus
        FileCount   = $fileCount
        SizeBytes   = $sizeBytes
        SizeGB      = if ($null -ne $sizeBytes) { [math]::Round($sizeBytes / 1GB, 2) } else { $null }
        TaskState   = $taskState
        StartResult = $startResult
        EventsSince = $since
        Logs        = @($logResults)
    }
}
Write-ProfileTime 'After function: Check-FileHistoryStatus'

# Export the current user's Process Explorer settings to a registry file.
function Backup-ProcessExplorerSettings {
    <#
    .SYNOPSIS
        Exports the current user's Process Explorer settings.

    .DESCRIPTION
        Exports the Sysinternals Process Explorer registry key to a .reg file.
        Process Explorer must be closed so its latest settings are saved first.

    .PARAMETER Path
        Specifies the destination .reg file. Defaults to ProcessExplorer.reg in the user's home directory.

    .EXAMPLE
        Backup-ProcessExplorerSettings

    .EXAMPLE
        Backup-ProcessExplorerSettings -Path 'D:\Backups\ProcessExplorer.reg'
    #>
    [CmdletBinding()]
    param(
        [string]$Path = (Join-Path $HOME 'ProcessExplorer.reg')
    )

    # Resolve and validate the destination directory before exporting settings.
    $destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $destinationDirectory = Split-Path -Path $destination -Parent
    if (-not (Test-Path -LiteralPath $destinationDirectory -PathType Container)) {
        throw "The destination directory does not exist: $destinationDirectory"
    }

    # Prevent an export of stale settings while Process Explorer is running.
    $runningProcess = Get-Process -Name procexp, procexp64 -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($runningProcess) {
        throw 'Close Process Explorer before backing up its settings, then run this command again.'
    }

    # Confirm the settings key and Windows registry utility are available.
    $registryPath = 'HKCU:\Software\Sysinternals\Process Explorer'
    if (-not (Test-Path -LiteralPath $registryPath)) {
        throw "Process Explorer settings were not found at $registryPath"
    }
    $registryUtility = Join-Path $env:SystemRoot 'System32\reg.exe'
    if (-not (Test-Path -LiteralPath $registryUtility -PathType Leaf)) {
        throw "The Windows registry utility was not found: $registryUtility"
    }

    # Export the settings and stop if reg.exe reports a failure.
    & $registryUtility export 'HKCU\Software\Sysinternals\Process Explorer' $destination /y
    if ($LASTEXITCODE -ne 0) {
        throw "Process Explorer settings export failed with exit code $LASTEXITCODE."
    }

    [PSCustomObject]@{
        RegistryKey = 'HKCU\Software\Sysinternals\Process Explorer'
        Path        = $destination
        ExportedAt  = Get-Date
    }
}
Write-ProfileTime 'After function: Backup-ProcessExplorerSettings'

function Set-GitRepoRoot { Set-Location (git rev-parse --show-toplevel) }
Write-ProfileTime 'After function: Set-GitRepoRoot'

function Show-GhFailedRunLog {
	param(
		[Alias('R')]
		[string]$Repository
	)

	[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
	$OutputEncoding = [Console]::OutputEncoding

	[System.Text.Encoding]::RegisterProvider(
		[System.Text.CodePagesEncodingProvider]::Instance
	)

	$cp437 = [System.Text.Encoding]::GetEncoding(437)
	$utf8  = [System.Text.UTF8Encoding]::new($false)

	$ansiPattern = '(?:\x1B\[[0-?]*[ -/]*[@-~]|\^\[\[[0-?]*[ -/]*[@-~])'
	$githubPrefix = '^.*?\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z\s*'

	# Use an explicit repository when the current location is outside a Git worktree.
	$repositoryArgument = if ($Repository) { @('--repo', $Repository) } else { @() }

	$runId = gh run list `
		@repositoryArgument `
		--status failure `
		--limit 1 `
		--json databaseId `
		--jq '.[0].databaseId'

	gh run view $runId @repositoryArgument --log-failed |
		ForEach-Object {
			$line = $_ -replace $ansiPattern, ''
			$line = $line -replace $githubPrefix, ''

			# Repair UTF-8 text that was incorrectly decoded as CP437.
			if ($line -match 'Γ(?:ö|ò)') {
				$line = $utf8.GetString($cp437.GetBytes($line))
			}

			# Optional: remove Terraform box-drawing characters completely.
			$line = $line -replace '[\u2500-\u257F]', ''

			$line.TrimEnd()
		} |
		Select-String `
			-Pattern 'Error:|Planning failed|Process completed with exit code' `
			-Context 5, 15 |
		ForEach-Object {
			# Output plain strings instead of Select-String's > indicators.
			$_.Context.PreContext
			$_.Line
			$_.Context.PostContext
		}
}
Write-ProfileTime 'After function: Show-GhFailedRunLog'

function Show-AdoFailedRunLog {
	[CmdletBinding()]
	param(
		[Parameter(Mandatory)]
		[Alias('O')]
		[string]$Organization,

		[Parameter(Mandatory)]
		[Alias('P')]
		[string]$Project,

		[Alias('D')]
		[int]$PipelineId,

		[switch]$FullLog
	)

	# Confirm the Azure CLI is available before invoking Azure DevOps commands.
	if (-not (Get-Command -Name az -ErrorAction SilentlyContinue)) {
		throw 'Azure CLI is required. Install it from https://aka.ms/installazurecliwindows.'
	}

	# Normalize a short organization name into the Azure DevOps Services URL expected by the CLI.
	$organizationUrl = $Organization.TrimEnd('/')
	if ($organizationUrl -notmatch '^https?://') {
		$organizationUrl = "https://dev.azure.com/$organizationUrl"
	}

	# Restrict the run query to one pipeline only when the caller supplies its ID.
	$pipelineArgument = @()
	if ($PipelineId) {
		$pipelineArgument = @('--pipeline-ids', $PipelineId)
	}

	# Retrieve the most recent failed pipeline run.
	$runOutput = az pipelines runs list `
		--organization $organizationUrl `
		--project $Project `
		@pipelineArgument `
		--status completed `
		--result failed `
		--top 1 `
		--query '[0]' `
		--output json
	if ($LASTEXITCODE -ne 0) {
		throw 'Unable to retrieve Azure DevOps pipeline runs.'
	}

	# Stop cleanly when the filtered run query returned no results.
	if ([string]::IsNullOrWhiteSpace(($runOutput -join [Environment]::NewLine)) -or
		($runOutput -join [Environment]::NewLine) -eq 'null') {
		Write-Warning 'No failed Azure DevOps pipeline runs were found.'
		return
	}

	# Retrieve timeline records so only failed task logs are requested.
	$run = $runOutput | ConvertFrom-Json
	$timelineOutput = az devops invoke `
		--area build `
		--resource timeline `
		--route-parameters "project=$Project" "buildId=$($run.id)" `
		--organization $organizationUrl `
		--api-version 7.1 `
		--output json
	if ($LASTEXITCODE -ne 0) {
		throw "Unable to retrieve the timeline for Azure DevOps run $($run.id)."
	}

	# Select failed timeline records that reference an individual task log.
	$timeline = $timelineOutput | ConvertFrom-Json
	$failedRecord = @(
		$timeline.records |
			Where-Object { $_.result -eq 'failed' -and $_.log.id }
	)
	if (-not $failedRecord) {
		Write-Warning "Run $($run.id) failed, but Azure DevOps did not return a failed task log."
		return
	}

	# Retrieve and display the logs for every failed task.
	foreach ($record in $failedRecord) {
		Write-Host "`n--- Failed task: $($record.name) ---" -ForegroundColor Red

		# Request plain-text content for the failed task's individual build log.
		# Azure CLI requires a file destination for this plain-text REST response.
		$logPath = Join-Path `
			-Path ([System.IO.Path]::GetTempPath()) `
			-ChildPath "ado-run-$($run.id)-log-$($record.log.id)-$([guid]::NewGuid()).log"
		try {
			# Write the failed task log to a unique temporary file.
			$null = az devops invoke `
				--area build `
				--resource logs `
				--route-parameters "project=$Project" "buildId=$($run.id)" "logId=$($record.log.id)" `
				--organization $organizationUrl `
				--api-version 7.1 `
				--accept-media-type text/plain `
				--out-file $logPath

			# Skip a task when its log cannot be retrieved and continue with the next failed task.
			if ($LASTEXITCODE -ne 0) {
				Write-Warning "Unable to retrieve log $($record.log.id) for task '$($record.name)'."
				continue
			}

			# Read the downloaded task log before removing its temporary file.
			$logOutput = Get-Content -LiteralPath $logPath
		}
		finally {
			# Remove the uniquely named temporary log file after every retrieval attempt.
			if (Test-Path -LiteralPath $logPath) {
				Remove-Item -LiteralPath $logPath -Force
			}
		}

		# Strip terminal color codes that may be present in task output.
		$cleanLog = @(
			$logOutput |
				ForEach-Object { $_ -replace '\x1B\[[0-?]*[ -/]*[@-~]', '' }
		)

		# Remove Azure Pipelines UTC timestamps from the beginning of each log line.
		$cleanLog = @(
			$cleanLog |
				ForEach-Object {
					$_ -replace '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z\s*', ''
				}
		)

		# Remove Terraform box-drawing glyphs and their incorrectly decoded equivalents.
		$cleanLog = @(
			$cleanLog |
				ForEach-Object {
					$_ -replace 'Γ(?:ò╖|öé|ò╡)\s?', '' -replace '[\u2500-\u257F]', ''
				}
		)
		if ($FullLog) {
			$cleanLog
			continue
		}

		# Highlight error context, while retaining the full log when no known marker exists.
		$failureContext = $cleanLog |
			Select-String `
				-Pattern '##\[error\]|##vso\[task\.logissue type=error|^ERROR:|Error:|Planning failed|Process completed with exit code' `
				-Context 5, 15
		if ($failureContext) {
			$failureContext |
				ForEach-Object {
					$_.Context.PreContext
					$_.Line
					$_.Context.PostContext
				}
		}
		else {
			$cleanLog
		}

		# Prevent the legacy direct-stream attempt below from running for this task.
		continue
		$logOutput = az devops invoke `
			--area build `
			--resource logs `
			--route-parameters "project=$Project" "buildId=$($run.id)" "logId=$($record.log.id)" `
			--organization $organizationUrl `
			--api-version 7.1 `
			--accept-media-type text/plain `
			--output tsv
		if ($LASTEXITCODE -ne 0) {
			Write-Warning "Unable to retrieve log $($record.log.id) for task '$($record.name)'."
			continue
		}

		# Strip terminal color codes that may be present in task output.
		$cleanLog = @(
			$logOutput |
				ForEach-Object { $_ -replace '\x1B\[[0-?]*[ -/]*[@-~]', '' }
		)
		if ($FullLog) {
			$cleanLog
			continue
		}

		# Highlight error context, while retaining the full log when no known marker exists.
		$failureContext = $cleanLog |
			Select-String `
				-Pattern '##\[error\]|##vso\[task\.logissue type=error|^ERROR:|Error:|Planning failed|Process completed with exit code' `
				-Context 5, 15
		if ($failureContext) {
			$failureContext |
				ForEach-Object {
					$_.Context.PreContext
					$_.Line
					$_.Context.PostContext
				}
		}
		else {
			$cleanLog
		}
	}
}
Write-ProfileTime 'After function: Show-AdoFailedRunLog'

function DockerExec { docker exec -it @args }
Write-ProfileTime 'After function: DockerExec'

function DockerImageList { docker image ls -a --no-trunc @args }
Write-ProfileTime 'After function: DockerImageList'

function DockerContainerList { docker container ls -a --no-trunc @args }
Write-ProfileTime 'After function: DockerContainerList'

function RegCtlCmd { docker run --rm regclient/regctl @args }
Write-ProfileTime 'After function: RegCtlCmd'

#endregion

#region UTILITY FUNCTIONS

# Reverts to the default dir function in cmd.exe
function dir {
    cmd /c dir $args
}
Write-ProfileTime 'After function: dir'


# Converts tab-delimited clipboard data to PowerShell objects (for Excel copy-paste).
function Get-ClipboardExcel {
    Get-Clipboard | ConvertFrom-Csv -Delimiter "`t"
}
Write-ProfileTime 'After function: Get-ClipboardExcel'
# Retrieves the installed Windows edition, release version, build, and architecture.
function Get-WindowsVersion {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param()

    # Read the Windows version values maintained by the operating system.
    try {
        $windowsVersion = Get-ItemProperty `
            -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' `
            -ErrorAction Stop
    }
    catch {
        throw "Unable to read Windows version information. $($_.Exception.Message)"
    }

    # Prefer the modern display version while retaining compatibility with older releases.
    $version = if ($windowsVersion.DisplayVersion) {
        $windowsVersion.DisplayVersion
    }
    elseif ($windowsVersion.ReleaseId) {
        $windowsVersion.ReleaseId
    }
    else {
        $windowsVersion.CurrentVersion
    }

    # Correct the legacy Windows 10 product name retained by some Windows 11 installations.
    $friendlyName = $windowsVersion.ProductName
    $buildNumber = [int]$windowsVersion.CurrentBuildNumber
    if (
        $windowsVersion.InstallationType -eq 'Client' -and
        $buildNumber -ge 22000 -and
        $friendlyName -match '^Windows 10(?<Edition>.*)$'
    ) {
        $friendlyName = "Windows 11$($matches.Edition)"
    }

    # Include the servicing revision only when the operating system provides one.
    $build = [string]$windowsVersion.CurrentBuildNumber
    if ($null -ne $windowsVersion.UBR) {
        $build = "$build.$($windowsVersion.UBR)"
    }

    # Return a compact, pipeline-friendly version summary.
    [PSCustomObject][ordered]@{
        Name         = $friendlyName
        Version      = $version
        Build        = $build
        Architecture = if ([Environment]::Is64BitOperatingSystem) { '64-bit' } else { '32-bit' }
    }
}
Write-ProfileTime 'After function: Get-WindowsVersion'

# Opens VSCode with a temporary user data directory, or cleans up the temp directory if -Clean is specified.
function tempcode {
    param (
        [switch]$Clean
    )
    $tempDir = "$env:TEMP/tempvscode"
    if (-not $Clean) {
        # Open a new VSCode window with the current directory as the working directory
        & code --user-data-dir=$tempDir --extensions-dir="$tempDir/extensions"
        return
    }
    else {
        # Remove the temp VSCode user data and extensions directories
        if (Test-Path -Path $tempDir) {
            Remove-Item -Path $tempDir -Recurse -Force
        }
    }
}
Write-ProfileTime 'After function: tempcode'


# Calculates the elapsed time between two clock values with AM implied unless PM is specified.
function Get-TimeDifference {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [ValidateNotNullOrEmpty()]
        [string]$Start,

        [Parameter(Mandatory, Position = 1)]
        [ValidateNotNullOrEmpty()]
        [string]$End
    )

    # Convert the supported clock syntax into today's DateTime value.
    $convertToTime = {
        param(
            [string]$Value,

            [string]$ParameterName
        )

        # Reject dates, 24-hour values, and explicit AM to keep AM implicit.
        if ($Value -notmatch '^\s*(?<Hour>0?[1-9]|1[0-2])(?::(?<Minute>[0-5][0-9]))?\s*(?<Period>pm)?\s*$') {
            throw "$ParameterName must be H, H:mm, Hpm, or H:mmpm. AM is implicit; use pm for PM."
        }

        # Normalize the captured 12-hour value to its 24-hour equivalent.
        $hour = [int]$matches.Hour
        $minute = if ($matches.Minute) { [int]$matches.Minute } else { 0 }
        if ($matches.Period) {
            $hour = if ($hour -eq 12) { 12 } else { $hour + 12 }
        }
        elseif ($hour -eq 12) {
            $hour = 0
        }

        return [datetime]::Today.AddHours($hour).AddMinutes($minute)
    }

    # Parse both values before determining whether the interval passes midnight.
    $startTime = & $convertToTime -Value $Start -ParameterName 'Start'
    $endTime = & $convertToTime -Value $End -ParameterName 'End'

    # Treat an earlier end time as occurring on the following day.
    if ($endTime -lt $startTime) {
        $endTime = $endTime.AddDays(1)
    }

    # Return a compact duration that retains total hours without wrapping at 24.
    $duration = $endTime - $startTime
    '{0}:{1:D2}' -f [math]::Floor($duration.TotalHours), $duration.Minutes
}
Write-ProfileTime 'After function: Get-TimeDifference'
# Downloads and outputs the Microsoft license catalog as PowerShell objects.
function GetMicrosoftLicenseCatalog {
    [OutputType([PSCustomObject[]])]
    $url = 'https://learn.microsoft.com/en-us/entra/identity/users/licensing-service-plan-reference'
    $response = Invoke-WebRequest -Uri $Url
    $csvLink = $response.Links | Select-Object href | Where-Object { $_ -match 'csv' } |
        Select-Object -ExpandProperty href
    $licenseCatalog = Invoke-RestMethod -Uri $csvLink
    $licenseCatalog = $licenseCatalog | ConvertFrom-Csv
    Write-Output $licenseCatalog
}
Write-ProfileTime 'After function: GetMicrosoftLicenseCatalog'

# Runs Snagit capture cleanup via the dedicated maintenance script.
function CleanUpSnagitFolder {
    $cleanupScriptPath = Join-Path -Path $PSScriptRoot -ChildPath '..\Maintenance\Invoke-SnagitCaptureFolderCleanup.ps1'

    if (-not (Test-Path -Path $cleanupScriptPath)) {
        Write-Error "Cleanup script not found: $cleanupScriptPath"
        return
    }

    & $cleanupScriptPath
}
Write-ProfileTime 'After function: CleanUpSnagitFolder'

# Creates a file if it doesn't exist, or updates its last modified time if it does (like Unix 'touch').
function touch {
    param (
        [Parameter(Mandatory=$true)]
        [string]$Path
    )

    if (Test-Path $Path) {
        # Update last modified time
        (Get-Item $Path).LastWriteTime = Get-Date
    }
    else {
        # Create the file
        New-Item -ItemType File -Path $Path | Out-Null
    }
}
Write-ProfileTime 'After function: touch'

# Retrieves the Windows Experience Index (WEI) score and assessment date.
function Get-WinExperienceIndex {
    [CmdletBinding()]
    param (
        [switch]$Recalculate
    )

    if ($Recalculate) {
        Write-Host 'Running WinSAT assessment... This may take several minutes.' -ForegroundColor Yellow
        winsat formal | Out-Null
    }

    # Retrieve the latest WinSAT data
    $result = Get-CimInstance -ClassName Win32_WinSAT

    if (-not $result) {
        Write-Error 'No WinSAT results found. Try running with -Recalculate.'
        return
    }

    # Get latest assessment date from DataStore
    $dataStore = Get-ChildItem "$env:WinDir\Performance\WinSAT\DataStore" `
        -Filter '*Formal.Assessment*.WinSAT.xml' `
    | Sort-Object LastWriteTime -Descending `
    | Select-Object -First 1

    $assessmentDate = if ($dataStore) { $dataStore.LastWriteTime } else { $null }

    # Output results
    [PSCustomObject]@{
        CPUScore        = $result.CPUScore
        D3DScore        = $result.D3DScore
        DiskScore       = $result.DiskScore
        GraphicsScore   = $result.GraphicsScore
        MemoryScore     = $result.MemoryScore
        WinSPRLevel     = $result.WinSPRLevel
        AssessmentDate  = $assessmentDate
    }
}
Write-ProfileTime 'After function: Get-WinExperienceIndex'

function Get-WinGetUpdates {
    param(
        [switch]$IncludeUnknown
    )

    Get-WinGetPackage |
        Where-Object {
            $_.IsUpdateAvailable -or
            (
                $IncludeUnknown -and
                [string]::Equals("$($_.InstalledVersion)", 'Unknown', [System.StringComparison]::OrdinalIgnoreCase)
            )
        } |
        Select-Object Name, Id, InstalledVersion, IsUpdateAvailable,
            @{n='AvailableVersions'; e={ $_.AvailableVersions | Select-Object -First 1 }}
}
Write-ProfileTime 'After function: Get-WinGetUpdates'

function Measure-ProfileLoad {
    <#
    .SYNOPSIS
        Measures PowerShell profile loading time with detailed metrics.

    .DESCRIPTION
        Measures console-attached PowerShell startup and the first prompt
        calculation, with and without profiles, and uses Measure-Script to
        identify the slowest operations in the profile.

        With -ShowTiming, displays section-by-section timing checkpoints to help
        identify which parts of your profile are slow (module imports, PSReadLine
        configuration, etc.).

    .PARAMETER Iterations
        Number of iterations to run for averaging. Default is 3.

    .PARAMETER ShowTiming
        Shows detailed timing checkpoints for each profile section and the
        first prompt calculation.

    .EXAMPLE
        Measure-ProfileLoad

    .EXAMPLE
        Measure-ProfileLoad -Iterations 5

    .EXAMPLE
        Measure-ProfileLoad -ShowTiming -Iterations 1

    .NOTES
        Run from an interactive console. Each child calculates its prompt once
        and exits; the total includes process startup and shutdown.
    #>
    [CmdletBinding()]
    param(
        [int]$Iterations = 3,
        [switch]$ShowTiming
    )

    # Ensure PSProfiler module is available
    if (-not (Get-Command Measure-Script -ErrorAction SilentlyContinue)) {
        Write-Warning "PSProfiler module not found. Install with: Install-Module PSProfiler"
        Write-Warning "Falling back to basic timing only..."
    }

    Write-Host "`nMeasuring PowerShell profile load times..." -ForegroundColor Cyan
    if ($ShowTiming) {
        Write-Host "Timing mode: Detailed section breakdown enabled" -ForegroundColor Yellow
    }
    Write-Host "Running $Iterations iterations...`n" -ForegroundColor Gray

    # Require a console so the child uses the interactive profile path.
    if ($Host.Name -ne 'ConsoleHost' -or [Console]::IsInputRedirected) {
        throw 'Measure-ProfileLoad requires an interactive console with input attached.'
    }

    # Use the same console-attached startup and prompt calculation for each sample.
    $baselineCommand = '$null = prompt; exit'
    $profileCommand = if ($ShowTiming) {
        "Write-ProfileTime 'Before first prompt calculation'; `$null = prompt; Write-ProfileTime 'After first prompt calculation'; exit"
    }
    else {
        $baselineCommand
    }
    $baselineEncoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($baselineCommand))
    $profileEncoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($profileCommand))
    $previousTiming = $env:PROFILE_TIMING

    try {
        # Keep timing output out of baseline and ordinary profile samples.
        $env:PROFILE_TIMING = $null
        $baselineTimes = 1..$Iterations | ForEach-Object {
            Write-Host "  Baseline $_/$Iterations..." -NoNewline
            $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
            $process = Start-Process -FilePath pwsh -ArgumentList @('-NoProfile', '-NoExit', '-EncodedCommand', $baselineEncoded) -NoNewWindow -Wait -PassThru
            $stopwatch.Stop()
            if ($process.ExitCode -ne 0) { throw "Baseline PowerShell exited with code $($process.ExitCode)." }
            $ms = $stopwatch.Elapsed.TotalMilliseconds
            Write-Host " $([math]::Round($ms, 2))ms" -ForegroundColor Gray
            $ms
        }

        # Include interactive profile setup and one prompt calculation in each sample.
        if ($ShowTiming) { $env:PROFILE_TIMING = '1' }
        $profileTimes = 1..$Iterations | ForEach-Object {
            if ($ShowTiming) {
                Write-Host "`n  Profile $_/$Iterations with section timing:" -ForegroundColor Yellow
            }
            else {
                Write-Host "  Profile $_/$Iterations..." -NoNewline
            }
            $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
            $process = Start-Process -FilePath pwsh -ArgumentList @('-NoExit', '-EncodedCommand', $profileEncoded) -NoNewWindow -Wait -PassThru
            $stopwatch.Stop()
            if ($process.ExitCode -ne 0) { throw "Profile PowerShell exited with code $($process.ExitCode)." }
            $ms = $stopwatch.Elapsed.TotalMilliseconds
            if ($ShowTiming) {
                Write-Host ("  Total (startup, prompt, and exit): {0}ms`n" -f [math]::Round($ms, 2)) -ForegroundColor Gray
            }
            else {
                Write-Host " $([math]::Round($ms, 2))ms" -ForegroundColor Gray
            }
            $ms
        }
    }
    finally {
        # Preserve the caller's timing setting even when a child process fails.
        $env:PROFILE_TIMING = $previousTiming
    }

    $avgBaseline = ($baselineTimes | Measure-Object -Average).Average
    $avgWithProfile = ($profileTimes | Measure-Object -Average).Average
    $avgOverhead = $avgWithProfile - $avgBaseline

    # Get detailed line timing using Measure-Script
    $topOpsTable = $null
    if ((Test-Path $PROFILE.CurrentUserAllHosts) -and (Get-Command Measure-Script -ErrorAction SilentlyContinue)) {
        Write-Host "`n  Analyzing profile with Measure-Script..." -ForegroundColor Gray
        try {
            $queue = [System.Collections.Generic.Queue[string]]::new()
            $seen  = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            $root  = (Resolve-Path $PROFILE.CurrentUserAllHosts).ProviderPath
            $queue.Enqueue($root)

            $allResults = @()

            while ($queue.Count -gt 0) {
                $scriptPath = $queue.Dequeue()
                if (-not (Test-Path $scriptPath)) { continue }
                if (-not $seen.Add($scriptPath)) { continue }

                try {
                    $results = Measure-Script -Path $scriptPath
                    if ($results) {
                        $allResults += $results | ForEach-Object {
                            $_ | Add-Member -NotePropertyName Source -NotePropertyValue $scriptPath -PassThru
                        }
                    }
                }
                catch {
                    Write-Verbose "Measure-Script failed for $scriptPath`: $_"
                }

                try {
                    $dir = Split-Path $scriptPath
                    Get-Content $scriptPath | ForEach-Object {
                        if ($_ -match '^\s*\.\s+(.+?)\s*(#.*)?$') {
                            $raw = $matches[1].Trim().Trim("'`"")
                            if (-not $raw) { return }
                            $expanded = $ExecutionContext.InvokeCommand.ExpandString($raw)
                            $candidate = if (Test-Path $expanded) { $expanded } else { Join-Path $dir $expanded }
                            if (Test-Path $candidate) {
                                $resolved = (Resolve-Path $candidate -ErrorAction SilentlyContinue).ProviderPath
                                if ($resolved) { $queue.Enqueue($resolved) }
                            }
                        }
                    }
                }
                catch {
                    Write-Verbose "Failed to inspect dot-sourced paths in $scriptPath`: $_"
                }
            }

            if ($allResults) {
                $topOps = $allResults |
                    Sort-Object -Property {
                        $et = $_.ExecutionTime
                        if ($et -is [TimeSpan])       { $et.TotalMilliseconds }
                        elseif ($et -is [double])     { [TimeSpan]::FromSeconds($et).TotalMilliseconds }
                        elseif ($et -is [decimal])    { [TimeSpan]::FromSeconds([double]$et).TotalMilliseconds }
                        elseif ($et -is [int] -or $et -is [long]) { [double]$et }
                        else { 0 }
                    } -Descending |
                    Select-Object -First 5

                if ($topOps) {
                    $topOpsTable = $topOps |
                        ForEach-Object {
                            $execution = $_.ExecutionTime
                            $timeSpan =
                                if     ($execution -is [TimeSpan]) { $execution }
                                elseif ($execution -is [double])   { [TimeSpan]::FromSeconds($execution) }
                                elseif ($execution -is [decimal])  { [TimeSpan]::FromSeconds([double]$execution) }
                                elseif ($execution -is [int] -or $execution -is [long]) { [TimeSpan]::FromMilliseconds($execution) }
                                else { [TimeSpan]::Zero }

                            [pscustomobject]@{
                                Line        = ([string]$_.Line).TrimStart()
                                'Time Taken' = $timeSpan.ToString("mm':'ss'.'fffffff")
                                Source      = if ($_.Source) { $_.Source } else { $root }
                            }
                        } |
                        Format-Table -Property Line, 'Time Taken', Source -AutoSize | Out-String
                }
            }
        }
        catch {
            Write-Warning "Measure-Script analysis failed: $_"
        }
    }

    # Display results
    Write-Host "`n=== Profile Load Performance ===" -ForegroundColor Cyan
    Write-Host ("Baseline (no profile):  {0}ms" -f [math]::Round($avgBaseline, 2)) -ForegroundColor Green
    Write-Host ("With profile:           {0}ms" -f [math]::Round($avgWithProfile, 2)) -ForegroundColor Yellow

    $color = if ($avgOverhead -lt 500) { 'Green' } elseif ($avgOverhead -lt 1000) { 'Yellow' } else { 'Red' }
    Write-Host ("Profile overhead:       {0}ms" -f [math]::Round($avgOverhead, 2)) -ForegroundColor $color

    Write-Host "`nNote: Measure-Script only captures executable lines. Missing from timing:" -ForegroundColor Gray
    Write-Host "  • Script parsing/compilation overhead" -ForegroundColor DarkGray
    Write-Host "  • Function definition overhead" -ForegroundColor DarkGray
    Write-Host "  • Module import internal operations" -ForegroundColor DarkGray
    Write-Host "  • PSReadLine configuration (~100-200ms typical)" -ForegroundColor DarkGray
    Write-Host "  • Subexpression evaluation overhead" -ForegroundColor DarkGray

    if ($topOpsTable) {
        Write-Host "`n=== Top 5 Slowest Operations ===" -ForegroundColor Cyan
        Write-Host ($topOpsTable.TrimEnd())
    }
    elseif ((Test-Path $PROFILE.CurrentUserAllHosts) -and (Get-Command Measure-Script -ErrorAction SilentlyContinue)) {
        Write-Host "`n  (Measure-Script returned no data)" -ForegroundColor Gray
    }

    # Return summary
    [PSCustomObject]@{
        BaselineAvg     = [math]::Round($avgBaseline, 2)
        WithProfileAvg  = [math]::Round($avgWithProfile, 2)
        ProfileOverhead = [math]::Round($avgOverhead, 2)
        BaselineTimes   = $baselineTimes | ForEach-Object { [math]::Round($_, 2) }
        ProfileTimes    = $profileTimes  | ForEach-Object { [math]::Round($_, 2) }
    }
}
Write-ProfileTime 'After function: Measure-ProfileLoad'

function Install-WSLDistribution {
    <#
    .SYNOPSIS
        Installs a WSL distribution to a custom location.

    .DESCRIPTION
        Installs a WSL distribution using web-download, then exports and re-imports
        it to a custom location under D:\WSL\<name>. This allows you to store WSL
        distributions on a non-system drive and use custom names.

    .PARAMETER Distribution
        The distribution to install (e.g., Ubuntu, Debian, kali-linux).
        If not provided, you will be prompted to enter it.

    .PARAMETER Name
        The custom name for the distribution (no spaces allowed).
        If not provided, you will be prompted to enter it.

    .PARAMETER BasePath
        The base path where WSL distributions will be stored.
        Defaults to D:\WSL.

    .EXAMPLE
        Install-WSLDistribution -Distribution Ubuntu -Name MyUbuntu

    .EXAMPLE
        Install-WSLDistribution
        # Prompts for distribution and name

    .NOTES
        Requires WSL to be enabled and administrative privileges may be required
        for the initial installation.
    #>
    [CmdletBinding()]
    param(
        [string]$Distribution,
        [string]$Name,
        [string]$BasePath = 'D:\WSL'
    )

    # Prompt for distribution if not provided
    if (-not $Distribution) {
        $Distribution = Read-Host 'Enter the WSL distribution to install (e.g., Ubuntu, Debian, kali-linux)'
    }

    # Prompt for custom name if not provided
    if (-not $Name) {
        $Name = Read-Host 'Enter a custom name for the distribution (no spaces)'
    }

    # Validate name has no spaces
    if ($Name -match '\s') {
        Write-Error 'Distribution name cannot contain spaces. Please use a name without spaces.'
        return
    }

    # Validate distribution name is not empty
    if ([string]::IsNullOrWhiteSpace($Distribution)) {
        Write-Error 'Distribution name cannot be empty.'
        return
    }

    # Validate custom name is not empty
    if ([string]::IsNullOrWhiteSpace($Name)) {
        Write-Error 'Custom name cannot be empty.'
        return
    }

    # Check if the target distribution name already exists
    $existingDistros = wsl --list --quiet
    if ($existingDistros -contains $Name) {
        Write-Error "A distribution named '$Name' already exists. Please choose a different name."
        return
    }

    # Create target directory
    $targetPath = Join-Path $BasePath $Name
    if (-not (Test-Path $targetPath)) {
        Write-Host "Creating directory: $targetPath" -ForegroundColor Cyan
        New-Item -ItemType Directory -Path $targetPath -Force | Out-Null
    }

    # Use a unique temporary name to avoid conflicts
    $tempName = "TEMP_$Distribution_$(Get-Date -Format 'yyyyMMddHHmmss')"

    # Install the distribution with web-download using temporary name
    Write-Host "`nInstalling $Distribution as temporary distribution '$tempName'..." -ForegroundColor Cyan
    try {
        wsl --install -d $Distribution --web-download --name $tempName --no-launch
        if ($LASTEXITCODE -ne 0) {
            Write-Error "Failed to install $Distribution. Exit code: $LASTEXITCODE"
            return
        }
    }
    catch {
        Write-Error "Failed to install $Distribution`: $_"
        return
    }

    # Wait for installation to complete
    Write-Host 'Waiting for installation to complete...' -ForegroundColor Yellow
    Start-Sleep -Seconds 5

    # Export the distribution
    $tarPath = Join-Path $targetPath "$Name.tar"
    Write-Host "`nExporting $tempName to $tarPath..." -ForegroundColor Cyan
    try {
        wsl --export $tempName $tarPath
        if ($LASTEXITCODE -ne 0) {
            Write-Error "Failed to export $tempName. Exit code: $LASTEXITCODE"
            return
        }
    }
    catch {
        Write-Error "Failed to export $tempName`: $_"
        return
    }

    # Unregister the temporary distribution
    Write-Host "`nUnregistering temporary distribution $tempName..." -ForegroundColor Cyan
    try {
        wsl --unregister $tempName
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "Failed to unregister $tempName. Exit code: $LASTEXITCODE"
        }
    }
    catch {
        Write-Warning "Failed to unregister $tempName`: $_"
    }

    # Import to the custom location with custom name
    Write-Host "`nImporting $Name to $targetPath..." -ForegroundColor Cyan
    try {
        wsl --import $Name $targetPath $tarPath
        if ($LASTEXITCODE -ne 0) {
            Write-Error "Failed to import $Name. Exit code: $LASTEXITCODE"
            return
        }
    }
    catch {
        Write-Error "Failed to import $Name`: $_"
        return
    }

    # Success message
    Write-Host "`n✓ Successfully installed $Name to $targetPath" -ForegroundColor Green

    # Run initialization script
    $initScript = "$PSScriptRoot\..\..\Linux\init-wsl.sh"
    if (Test-Path $initScript) {
        Write-Host "`nRunning initialization script..." -ForegroundColor Cyan

        # Convert Windows path to WSL path
        $windowsInitPath = (Resolve-Path $initScript).Path
        $wslInitPath = ($windowsInitPath -replace '\\', '/' -replace '^([A-Z]):', '/mnt/$1').ToLower()

        # Copy script to /tmp and make it executable
        Write-Host "Copying init-wsl.sh to WSL distribution..." -ForegroundColor Cyan
        $bashCmd = "cp '$wslInitPath' /tmp/init-wsl.sh; chmod +x /tmp/init-wsl.sh"
        wsl -d $Name -- bash -c $bashCmd

        # Run the script as root
        Write-Host "Running initialization script as root..." -ForegroundColor Cyan
        wsl -d $Name --user root -- /tmp/init-wsl.sh

        if ($LASTEXITCODE -eq 0) {
            Write-Host "`n✓ Initialization script completed successfully" -ForegroundColor Green

            # Get the default user from the script output
            $defaultUser = wsl -d $Name --user root -- cat /tmp/wsl-default-user.txt 2>$null
            if ($defaultUser) {
                $defaultUser = $defaultUser.Trim()
                Write-Host "Setting default user to: $defaultUser" -ForegroundColor Cyan

                # Set default user in /etc/wsl.conf
                $bashCmd = "echo '[user]' > /etc/wsl.conf; echo 'default=$defaultUser' >> /etc/wsl.conf"
                wsl -d $Name --user root -- bash -c $bashCmd

                # Terminate the distribution to apply settings
                Write-Host "Restarting WSL distribution to apply settings..." -ForegroundColor Cyan
                wsl --terminate $Name
                Start-Sleep -Seconds 2

                Write-Host "`n✓ Default user set to: $defaultUser" -ForegroundColor Green
            }
        } else {
            Write-Warning "Initialization script completed with warnings or errors"
        }
    } else {
        Write-Warning "Initialization script not found at: $initScript"
        Write-Host "Expected location: $initScript" -ForegroundColor Yellow
    }

    Write-Host "`nTo start the distribution, run: wsl -d $Name" -ForegroundColor Yellow
    Write-Host "To set it as default, run: wsl" '--set-default' "$Name" -ForegroundColor Yellow
}
Write-ProfileTime 'After function: Install-WSLDistribution'

#endregion

#region AZURE BILLING FUNCTIONS
# Functions for retrieving Azure billing information from the loaded personal configuration.

# Retrieves billing subscriptions for the configured personal billing account.
function Get-BillingSubscriptions {
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param()

    # Verify the Azure CLI is available before making the billing API request.
    if (-not (Get-Command -Name az -ErrorAction SilentlyContinue)) {
        throw 'Azure CLI is required. Install it from https://aka.ms/installazurecliwindows.'
    }

    # Require the billing account ID supplied by the personal profile configuration.
    if (
        -not $Personal -or
        -not $Personal.ContainsKey('BillingAccountId') -or
        [string]::IsNullOrWhiteSpace($Personal.BillingAccountId)
    ) {
        throw 'Personal.BillingAccountId is not configured. Add it to PersonalConfig.psd1 and reload the profile.'
    }

    # Initialize the billing API request and the accumulated subscription results.
    $billingAccountId = [string]$Personal.BillingAccountId
    $apiVersion = '2024-04-01'
    $requestUrl = "https://management.azure.com/providers/Microsoft.Billing/billingAccounts/$billingAccountId/billingSubscriptions?api-version=$apiVersion"
    $subscriptions = @()

    # Follow each continuation link so the command returns every billing subscription.
    do {
        $restOutput = az rest `
            --method get `
            --url $requestUrl `
            --headers 'x-ms-service-tenant-info=true' `
            --output json 2>&1

        # Stop with Azure CLI details when the billing request fails.
        if ($LASTEXITCODE -ne 0) {
            $details = ($restOutput | Out-String).Trim()
            throw "Unable to retrieve billing subscriptions. $details"
        }

        # Convert the page response before reading its values and continuation link.
        try {
            $response = $restOutput | ConvertFrom-Json -ErrorAction Stop
        }
        catch {
            throw "Unable to parse the billing subscriptions response. $($_.Exception.Message)"
        }

        # Shape each API result into the profile command's stable output contract.
        foreach ($billingSubscription in @($response.value)) {
            if ($null -eq $billingSubscription) {
                continue
            }

            $properties = $billingSubscription.properties
            $subscriptions += [PSCustomObject][ordered]@{
                SubscriptionName  = $properties.displayName
                SubscriptionId    = $properties.subscriptionId
                TenantId          = $properties.provisioningTenantId
                BillingProfile    = $properties.billingProfileDisplayName
                BillingProfileId  = $properties.billingProfileName
                InvoiceSection    = $properties.invoiceSectionDisplayName
                ProductType       = $properties.productType
                Status            = $properties.status
                PurchaseDate      = $properties.purchaseDate
                TermStartDate     = $properties.termStartDate
                TermEndDate       = $properties.termEndDate
                AutoRenew         = $properties.autoRenew
            }
        }

        $requestUrl = $response.nextLink
    }
    while ($requestUrl)

    return $subscriptions | Sort-Object -Property SubscriptionName
}
Write-ProfileTime 'After function: Get-BillingSubscriptions'

#endregion
