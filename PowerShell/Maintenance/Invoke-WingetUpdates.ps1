<#
.SYNOPSIS
    Updates WinGet packages with indexed logs for login automation.

.DESCRIPTION
    Runs WinGet upgrades using the Microsoft.WinGet.Client module and writes
    structured, date-indexed log files under a script-local logs\ folder.
    Each run receives a unique log file. After a successful update pass, the
    log is opened automatically. Old log files are pruned according to the
    configured retention policy.

.PARAMETER RetentionDays
    Number of days to retain indexed WinGet log files. Accepts 0 (delete all
    existing logs before the current run) through 3650. A value of -1 (the
    default) uses the retention period defined in $LogRetentionConfig (30 days).

.PARAMETER TestToast
    Displays a sample WinGet failure toast without running WinGet or changing
    the 24-hour failure-notification suppression state.

.PARAMETER Register
    Creates or updates the current-user logon task for WinGet updates.

.PARAMETER Unregister
    Removes only this maintenance task.

.PARAMETER PinWinGetClient
    Downgrades the WinGet utility and Microsoft.WinGet.Client module to 1.29.280,
    then pins both maintenance paths without updating other packages.

.PARAMETER UnpinWinGetClient
    Removes the WinGet utility pin and allows future PowerShell module
    maintenance to update Microsoft.WinGet.Client again.

.PARAMETER TaskPath
    Task Scheduler folder path used with -Register or -Unregister. Defaults to \Custom Tasks\.

.PARAMETER UserScopeUpdate
    Internal mode started by the on-demand 'Update WinGet User-Scope Apps' task. Upgrades
    the packages named in the request file at normal user privileges, because WinGet refuses
    to change user-scope portable packages from an elevated process (0x8A15007D).

.EXAMPLE
    .\Invoke-WingetUpdates.ps1 -Register

.EXAMPLE
    .\Invoke-WingetUpdates.ps1 -Unregister

.EXAMPLE
    .\Invoke-WingetUpdates.ps1
    Runs WinGet updates using the default 30-day log retention policy.

.EXAMPLE
    .\Invoke-WingetUpdates.ps1 -RetentionDays 7
    Runs WinGet updates and retains only logs from the past 7 days.

.EXAMPLE
    .\Invoke-WingetUpdates.ps1 -RetentionDays 0
    Runs WinGet updates and deletes all existing logs before the run.

.EXAMPLE
    .\Invoke-WingetUpdates.ps1 -TestToast
    Displays a sample failure toast without running WinGet.

.EXAMPLE
    .\Invoke-WingetUpdates.ps1 -PinWinGetClient
    Downgrades and pins the WinGet utility and PowerShell client at 1.29.280.

.EXAMPLE
    .\Invoke-WingetUpdates.ps1 -UnpinWinGetClient
    Removes the temporary WinGet pins after a verified upstream fix.

.CONTEXT
    User login maintenance automation (Windows Task Scheduler)

.AUTHOR
    Greg Tate & coding agent

.NOTES
    Last Modified: 2026-12-29
    Revision History:
        2026-12-29 - Update App Installer last and finish its registration, because WinGet cannot replace itself while its server is running.
        2026-12-28 - Write the log in CMTrace format so CMTrace Open shows it in columns.
        2026-12-22 - Upgrade user-scope portable packages through an unelevated on-demand task (WinGet 1.30 rejects them when elevated).
        2026-12-22 - Wait up to 30 seconds for the installed version to change, because some installers finish after WinGet returns.
        2026-12-23 - Wait for the old program instance to exit before deciding to restart it; installers such as Squirrel return before they close it.
        2026-12-22 - Restart programs that were running before their package upgrade, launched unelevated.
        2026-12-21 - Move the shared log folder from Roaming to Local AppData.
        2026-12-21 - Count a package as updated only when WinGet reports success and the installed version changes.
        2026-11-25 - Support controller log reporting and presentation.
#>

[CmdletBinding(DefaultParameterSetName = 'Maintenance')]
param(
    [Parameter(ParameterSetName = 'Maintenance')]
    [ValidateRange(0, 3650)]
    [int]$RetentionDays = -1,

    [Parameter(ParameterSetName = 'Maintenance')]
    [switch]$TestToast,

    [Parameter(Mandatory, ParameterSetName = 'PinWinGetClient')]
    [switch]$PinWinGetClient,

    [Parameter(Mandatory, ParameterSetName = 'UnpinWinGetClient')]
    [switch]$UnpinWinGetClient,

    [Parameter(Mandatory, ParameterSetName = 'Register')]
    [switch]$Register,

    [Parameter(Mandatory, ParameterSetName = 'Unregister')]
    [switch]$Unregister,

    [Parameter(Mandatory, ParameterSetName = 'UserScopeUpdate')]
    [switch]$UserScopeUpdate,

    [Parameter(ParameterSetName = 'Register')]
    [Parameter(ParameterSetName = 'Unregister')]
    [ValidateNotNullOrEmpty()]
    [string]$TaskPath = '\Custom Tasks\'
)

# Configure log retention for indexed update log files.
$LogRetentionConfig = @{
    Enabled       = $true
    RetentionDays = 30
}
$WinGetToastStatePath = Join-Path -Path $env:LOCALAPPDATA -ChildPath 'GregTate\WinGetUpdateAlert\state.json'
$WinGetClientConfig = @{
    ModuleName      = 'Microsoft.WinGet.Client'
    PackageId       = 'Microsoft.AppInstaller'
    AppxPackageName = 'Microsoft.DesktopAppInstaller'
    AppxFamilyName  = 'Microsoft.DesktopAppInstaller_8wekyb3d8bbwe'
    RequiredVersion = '1.29.280'
    InstallerUrl    = 'https://github.com/microsoft/winget-cli/releases/download/v1.29.280/Microsoft.DesktopAppInstaller_8wekyb3d8bbwe.msixbundle'
    InstallerSha256 = '0809FA9F52E395D6E7DE692331DCE847AC991952675116BB4D8AAE2DDCC20946'
    PinStatePath    = Join-Path -Path $env:LOCALAPPDATA -ChildPath 'GregTate\WinGetClientPin\state.json'
}

# Task and file locations used to hand user-scope portable packages to an unelevated task.
$UserScopeConfig = @{
    TaskName       = 'Update WinGet User-Scope Apps'
    TaskPath       = '\Custom Tasks\'
    ScriptPath     = $PSCommandPath
    RequestPath    = Join-Path -Path $env:LOCALAPPDATA -ChildPath 'GregTate\WinGetUserScope\request.json'
    ResultPath     = Join-Path -Path $env:LOCALAPPDATA -ChildPath 'GregTate\WinGetUserScope\result.json'
    TimeoutMinutes = 15
}

# Capture input values for the Main orchestration block.
$RunUserScopeUpdate = $UserScopeUpdate.IsPresent
$ConfiguredRetentionDays = $RetentionDays
$RunToastTest = $TestToast.IsPresent
$SetWinGetClientPin = $PinWinGetClient.IsPresent
$RemoveWinGetClientPin = $UnpinWinGetClient.IsPresent

# Task identity and parameters used only when registering or unregistering this maintenance task.
$TaskName = 'Update WinGet Apps At Logon'
$InvokeScriptName = 'Invoke-WingetUpdates.ps1'
$TaskArguments = ''
$RegisterTask = $Register.IsPresent
$UnregisterTask = $Unregister.IsPresent
# Load the shared CMTrace log writer.
. (Join-Path $PSScriptRoot 'CMTraceLog.ps1')

$Main = {
    . $Helpers

    # Route task lifecycle requests away from the normal WinGet update flow.
    if ($RegisterTask -or $UnregisterTask) {
        . $RegistrationHelpers
        Confirm-TaskPlatformSupport
        $context = Get-TaskRegistrationContext

        if ($UnregisterTask) {
            Unregister-MaintenanceTask -Context $context
            Unregister-MaintenanceTask -Context $context -Name $UserScopeConfig.TaskName
            return
        }

        Confirm-TaskRegistrationPrerequisite -Context $context
        Register-MaintenanceTask -Context $context
        Register-UserScopeTask -TaskPath $context.TaskPath -ScriptPath $context.ScriptPath
        Confirm-MaintenanceTask -Context $context
        Show-TaskRegistrationResult -Context $context
        Show-UserScopeTaskResult -Context $context
        return
    }

    # Run the unelevated worker that the elevated update pass starts for user-scope portable packages.
    if ($RunUserScopeUpdate) {
        Invoke-UserScopeUpdateRequest
        return
    }

    $logContext = New-UpdateLogContext -LogRetentionConfig $LogRetentionConfig -RetentionDaysOverride $ConfiguredRetentionDays

    # Apply an explicit pin or recovery request without updating unrelated packages.
    if ($SetWinGetClientPin) {
        Set-WinGetClientPin -WinGetLogPath $logContext.WinGetLogPath
        return
    }

    if ($RemoveWinGetClientPin) {
        Remove-WinGetClientPin -WinGetLogPath $logContext.WinGetLogPath
        return
    }

    # Run a delivery-only sample when requested; normal invocations continue to update packages.
    if ($RunToastTest) {
        Invoke-WinGetToastTest -WinGetLogPath $logContext.WinGetLogPath
    }
    else {
        # Identify the exact log for the controller before starting the update.
        if ($env:MAINTENANCE_LOG_POINTER) { Set-Content -LiteralPath $env:MAINTENANCE_LOG_POINTER -Value $logContext.WinGetLogPath }
        $wingetChanged = Invoke-WinGetUpdate -WinGetLogPath $logContext.WinGetLogPath
        if (-not $env:MAINTENANCE_LOG_POINTER) { Open-UpdateLog -WinGetLogPath $logContext.WinGetLogPath -WingetChanged:$wingetChanged }
    }
}

$Helpers = {
    function New-UpdateLogContext {
        <#
        .SYNOPSIS
            Creates a dated, indexed log-file context for a WinGet update run.

        .DESCRIPTION
            Ensures the script-local logs\ directory exists, applies the log
            retention policy, then generates a unique log file path using a
            yyyy-MM-dd-NNN naming scheme where NNN increments per run per day.

        .PARAMETER LogRetentionConfig
            Hashtable with Enabled (bool) and RetentionDays (int) keys that
            control whether old log files are pruned and how old they must be.

        .PARAMETER RetentionDaysOverride
            When >= 0, overrides the RetentionDays value from LogRetentionConfig.
            Defaults to -1 (use LogRetentionConfig.RetentionDays).

        .OUTPUTS
            PSCustomObject with LogDirectory and WinGetLogPath properties.
        #>
        [CmdletBinding(SupportsShouldProcess)]
        param(
            [Parameter(Mandatory)]
            [hashtable]$LogRetentionConfig,

            [int]$RetentionDaysOverride = -1
        )

        # Create and return update log path under the shared AppData log folder used by Invoke-PowerShellModuleUpdates.
        $logDirectory = Join-Path -Path $env:LOCALAPPDATA -ChildPath '_UserPackageAndModuleUpdates'
        if (-not (Test-Path -Path $logDirectory)) {
            if ($PSCmdlet.ShouldProcess($logDirectory, 'Create log directory')) {
                New-Item -Path $logDirectory -ItemType Directory -Force | Out-Null
            }
        }

        # Apply retention policy before determining the next same-day index.
        if ($LogRetentionConfig.Enabled) {
            $effectiveRetentionDays = if ($RetentionDaysOverride -ge 0) { $RetentionDaysOverride } else { [int]$LogRetentionConfig.RetentionDays }
            if ($effectiveRetentionDays -gt 0) {
                Remove-OldUpdateLog -LogDirectory $logDirectory -RetentionDays $effectiveRetentionDays
            }
        }

        # Prefix log file names with the run date.
        $datePrefix = Get-Date -Format 'yyyy-MM-dd'

        # Derive next same-day index so each run gets a unique log.
        $existingIndices = Get-ChildItem -Path $logDirectory -File -Filter "$datePrefix-*-WinGetUpdates.log" -ErrorAction SilentlyContinue |
            ForEach-Object {
                if ($_.BaseName -match "^$datePrefix-(\d+)-WinGetUpdates$") {
                    [int]$Matches[1]
                }
            } |
            Where-Object { $_ -is [int] }

        [int]$nextIndex = if ($existingIndices) { ($existingIndices | Measure-Object -Maximum).Maximum + 1 } else { 1 }
        $indexPrefix = $nextIndex.ToString('D3')

        # Return log file context.
        [PSCustomObject]@{
            LogDirectory  = $logDirectory
            WinGetLogPath = Join-Path -Path $logDirectory -ChildPath "$datePrefix-$indexPrefix-WinGetUpdates.log"
        }
    }

    function Remove-OldUpdateLog {
        <#
        .SYNOPSIS
            Removes indexed WinGet log files older than the retention threshold.

        .DESCRIPTION
            Scans LogDirectory for files matching the yyyy-MM-dd-NNN-WinGetUpdates.log
            pattern and deletes any whose LastWriteTime predates the computed cutoff.

        .PARAMETER LogDirectory
            Full path to the directory that contains the indexed log files.

        .PARAMETER RetentionDays
            Age threshold in days. Log files older than this value are deleted.
            Must be between 1 and 3650.
        #>
        [CmdletBinding(SupportsShouldProcess)]
        param(
            [Parameter(Mandatory)]
            [string]$LogDirectory,

            [Parameter(Mandatory)]
            [ValidateRange(1, 3650)]
            [int]$RetentionDays
        )

        # Remove indexed winget log files older than the configured retention period.
        $cutoff = (Get-Date).AddDays(-$RetentionDays)
        $logsToRemove = Get-ChildItem -Path $LogDirectory -File -ErrorAction SilentlyContinue |
            Where-Object {
                $_.Name -match '^\d{4}-\d{2}-\d{2}-\d{3}-WinGetUpdates\.log$' -and
                $_.LastWriteTime -lt $cutoff
            }

        foreach ($logFile in $logsToRemove) {
            if ($PSCmdlet.ShouldProcess($logFile.FullName, 'Remove old WinGet log')) {
                Remove-Item -Path $logFile.FullName -Force -ErrorAction SilentlyContinue
            }
        }
    }

    # Show an in-session toast without requiring a third-party PowerShell module.
    function Show-WinGetFailureNotification {
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)]
            [psobject]$Candidate,

            [ref]$FailureReason,

            [string]$LogPath,

            [string]$Title = 'Critical Windows reliability event',

            [string]$Reference
        )

        # Skip toast delivery when the task runs outside an interactive user session.
        if (-not [Environment]::UserInteractive) {
            if ($PSBoundParameters.ContainsKey('FailureReason')) {
                $FailureReason.Value = 'The PowerShell process is not running in an interactive user session.'
            }

            return $false
        }

        # Escape event text before inserting it into the toast XML document.
        $title = [Security.SecurityElement]::Escape($Title)
        $detail = [Security.SecurityElement]::Escape(
            ('{0}: {1}' -f $Candidate.Classification, $Candidate.Device)
        )
        if ($PSBoundParameters.ContainsKey('Reference')) {
            $referenceText = $Reference
        }
        else {
            $referenceText = 'Event Viewer - System / {0} / ID {1}' -f $Candidate.ProviderName, $Candidate.EventId
        }
        $reference = [Security.SecurityElement]::Escape($referenceText)
        $logAction = ''

        if ($LogPath) {
            $logUri = 'file:///' + ($LogPath -replace '\\', '/')
            $escapedLogUri = [Security.SecurityElement]::Escape($logUri)
            $logAction = @"
  <actions>
    <action content="Open alert log" activationType="protocol" arguments="$escapedLogUri" />
  </actions>
"@
        }

        $toastMarkup = @"
<toast scenario="reminder">
  <visual>
    <binding template="ToastGeneric">
      <text>$title</text>
      <text>$detail</text>
      <text>$reference</text>
    </binding>
  </visual>
  $logAction
</toast>
"@

        # Use Windows PowerShell 5.1 as the WinRT bridge because PowerShell 7 does not
        # project the built-in Windows.Data and Windows.UI.Notifications types.
        try {
            $windowsPowerShellPath = Join-Path -Path $env:SystemRoot -ChildPath 'System32\WindowsPowerShell\v1.0\powershell.exe'

            if (-not (Test-Path -LiteralPath $windowsPowerShellPath -PathType Leaf)) {
                throw "Windows PowerShell 5.1 was not found: $windowsPowerShellPath"
            }

            $encodedMarkup = [Convert]::ToBase64String(
                [Text.Encoding]::UTF8.GetBytes($toastMarkup)
            )
            $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
            $toastScript = @'
$ErrorActionPreference = 'Stop'
$toastMarkup = [Text.Encoding]::UTF8.GetString(
    [Convert]::FromBase64String('__TOAST_MARKUP__')
)
$appId = '__APP_ID__'
$null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
$null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data, ContentType = WindowsRuntime]
$toastXml = [Windows.Data.Xml.Dom.XmlDocument]::new()
$toastXml.LoadXml($toastMarkup)
$toast = [Windows.UI.Notifications.ToastNotification]::new($toastXml)
[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show($toast)
'@
            $toastScript = $toastScript.Replace('__TOAST_MARKUP__', $encodedMarkup)
            $toastScript = $toastScript.Replace('__APP_ID__', $appId)
            $encodedCommand = [Convert]::ToBase64String(
                [Text.Encoding]::Unicode.GetBytes($toastScript)
            )
            $processArguments = @(
                '-NoLogo'
                '-NoProfile'
                '-WindowStyle'
                'Hidden'
                '-ExecutionPolicy'
                'Bypass'
                '-EncodedCommand'
                $encodedCommand
            )
            $childOutput = & $windowsPowerShellPath @processArguments 2>&1

            if ($LASTEXITCODE -ne 0) {
                throw (($childOutput | Out-String).Trim())
            }

            return $true
        }
        catch {
            if ($PSBoundParameters.ContainsKey('FailureReason')) {
                $FailureReason.Value = $_.Exception.Message
            }

            return $false
        }
    }

    # Display a WinGet failure toast and suppress repeats for 24 hours after successful delivery.
    function Show-WinGetFailureToast {
        [CmdletBinding()]
        param(
            [Parameter(Mandatory)]
            [string]$FailureSummary,

            [Parameter(Mandatory)]
            [string]$WinGetLogPath,

            [switch]$Force
        )

        # Suppress repeated failure notifications while the prior alert is less than 24 hours old.
        if (-not $Force -and (Test-Path -LiteralPath $WinGetToastStatePath -PathType Leaf)) {
            try {
                $toastState = Get-Content -LiteralPath $WinGetToastStatePath -Raw | ConvertFrom-Json -ErrorAction Stop
                $lastToastUtc = [datetime]::new(
                    [long]$toastState.LastFailureToastUtcTicks,
                    [DateTimeKind]::Utc
                )

                $hoursSinceLastToast = ([datetime]::UtcNow - $lastToastUtc).TotalHours

                # Suppress only timestamps within the cooldown window, not future clock values.
                if ($hoursSinceLastToast -ge 0 -and $hoursSinceLastToast -lt 24) {
                    "WinGet failure toast suppressed; previous toast was displayed at $($lastToastUtc.ToString('o'))." | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
                    return $false
                }
            }
            catch {
                "WinGet failure toast suppression state could not be read; notification will be attempted. Reason=$($_.Exception.Message)" | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
            }
        }

        # Keep long exception text out of the toast while preserving the complete error in the run log.
        if ($FailureSummary.Length -gt 180) {
            $FailureSummary = $FailureSummary.Substring(0, 177) + '...'
        }

        # Use the self-contained toast transport with WinGet-specific title and repair guidance.
        try {
            $candidate = [pscustomobject]@{
                Classification = 'WinGet update failed'
                Device         = $FailureSummary
            }
            $failureReason = $null
            $toastParameters = @{
                Candidate     = $candidate
                FailureReason = [ref]$failureReason
                LogPath       = $WinGetLogPath
                Title         = 'WinGet update needs attention'
                Reference     = 'Suggested repair: Repair-WinGetPackageManager -Force -Latest'
            }
            $toastShown = Show-WinGetFailureNotification @toastParameters

            if (-not $toastShown) {
                "WinGet failure toast was not displayed. Reason=$failureReason" | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
                return $false
            }
        }
        catch {
            "WinGet failure toast delivery failed. Reason=$($_.Exception.Message)" | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
            return $false
        }

        # Persist the cooldown only after Windows reports that the toast was displayed.
        if (-not $Force) {
            try {
                $stateDirectory = Split-Path -Path $WinGetToastStatePath -Parent
                if (-not (Test-Path -LiteralPath $stateDirectory -PathType Container)) {
                    New-Item -Path $stateDirectory -ItemType Directory -Force | Out-Null
                }

                @{
                    LastFailureToastUtcTicks = [datetime]::UtcNow.Ticks
                } | ConvertTo-Json | Set-Content -LiteralPath $WinGetToastStatePath -Encoding UTF8
            }
            catch {
                "WinGet failure toast was displayed, but suppression state could not be saved. Reason=$($_.Exception.Message)" | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
            }
        }

        'WinGet failure toast displayed.' | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
        return $true
    }

    # Display a sample WinGet failure toast without invoking WinGet or changing suppression state.
    function Invoke-WinGetToastTest {
        param(
            [Parameter(Mandatory)]
            [string]$WinGetLogPath
        )

        'WinGet toast test started; WinGet package operations were skipped.' | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
        $toastParameters = @{
            FailureSummary = 'Manual toast test; no WinGet operation was attempted.'
            WinGetLogPath  = $WinGetLogPath
            Force          = $true
        }
        $toastShown = Show-WinGetFailureToast @toastParameters

        # Fail explicit toast tests when Windows could not display the notification.
        if (-not $toastShown) {
            throw 'The WinGet toast test did not display a notification.'
        }

        'WinGet toast test completed.' | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
    }

    function Get-WinGetClientPinState {
        # Read the durable recovery state; an absent state defaults to the temporary safety pin.
        $defaultState = [pscustomobject]@{
            PinEnabled      = $true
            RequiredVersion = $WinGetClientConfig.RequiredVersion
        }

        if (-not (Test-Path -LiteralPath $WinGetClientConfig.PinStatePath -PathType Leaf)) {
            return $defaultState
        }

        try {
            $state = Get-Content -LiteralPath $WinGetClientConfig.PinStatePath -Raw -ErrorAction Stop |
                ConvertFrom-Json -ErrorAction Stop

            if ($null -eq $state.PSObject.Properties['PinEnabled']) {
                throw 'The PinEnabled property is missing.'
            }

            return $state
        }
        catch {
            throw "WinGet client pin state could not be read: $($_.Exception.Message)"
        }
    }

    function Set-WinGetClientPinState {
        param(
            [Parameter(Mandatory)]
            [bool]$PinEnabled
        )

        # Persist the selected pin mode so the separate module maintenance task honors recovery.
        $stateDirectory = Split-Path -Path $WinGetClientConfig.PinStatePath -Parent
        if (-not (Test-Path -LiteralPath $stateDirectory -PathType Container)) {
            New-Item -Path $stateDirectory -ItemType Directory -Force -ErrorAction Stop | Out-Null
        }

        [pscustomobject]@{
            PinEnabled      = $PinEnabled
            RequiredVersion = $WinGetClientConfig.RequiredVersion
            UpdatedAtUtc    = [datetime]::UtcNow.ToString('o')
        } |
            ConvertTo-Json |
            Set-Content -LiteralPath $WinGetClientConfig.PinStatePath -Encoding UTF8 -ErrorAction Stop
    }

    function Set-MaintenanceClientPinCatalogEntry {
        param(
            [Parameter(Mandatory)]
            [bool]$PinEnabled
        )

        # Keep the generic pin catalog aligned so the separate module updater honors this client pin.
        $catalogPath = Join-Path -Path $env:LOCALAPPDATA -ChildPath 'GregTate\MaintenancePins\pins.json'
        $catalogDirectory = Split-Path -Path $catalogPath -Parent
        if (-not (Test-Path -LiteralPath $catalogDirectory -PathType Container)) {
            New-Item -Path $catalogDirectory -ItemType Directory -Force -ErrorAction Stop | Out-Null
        }

        if (Test-Path -LiteralPath $catalogPath -PathType Leaf) {
            $catalog = Get-Content -LiteralPath $catalogPath -Raw -ErrorAction Stop |
                ConvertFrom-Json -ErrorAction Stop
        }
        else {
            $catalog = [pscustomobject]@{
                ModulePins  = @()
                PackagePins = @()
            }
        }

        $catalog.ModulePins = @($catalog.ModulePins |
                Where-Object { $_.Name -ne $WinGetClientConfig.ModuleName })
        $catalog.PackagePins = @($catalog.PackagePins |
                Where-Object { $_.Id -ne $WinGetClientConfig.PackageId })
        if ($PinEnabled) {
            $catalog.ModulePins += [pscustomobject]@{
                Name    = $WinGetClientConfig.ModuleName
                Version = $WinGetClientConfig.RequiredVersion
            }
            $catalog.PackagePins += [pscustomobject]@{
                Id      = $WinGetClientConfig.PackageId
                Version = '{0}.0' -f $WinGetClientConfig.RequiredVersion
                Source  = 'winget'
            }
        }

        [pscustomobject]@{
            ModulePins   = @($catalog.ModulePins)
            PackagePins  = @($catalog.PackagePins)
            UpdatedAtUtc = [datetime]::UtcNow.ToString('o')
        } |
            ConvertTo-Json -Depth 4 |
            Set-Content -LiteralPath $catalogPath -Encoding UTF8 -ErrorAction Stop
    }

    function Get-InstalledWinGetUtility {
        # Return the current App Installer package, which supplies winget.exe.
        return Get-AppxPackage -Name $WinGetClientConfig.AppxPackageName -ErrorAction SilentlyContinue |
            Sort-Object -Property Version -Descending |
            Select-Object -First 1
    }

    function Confirm-WinGetUtilityVersion {
        # Verify that App Installer resolves to the required 1.29.280 servicing version.
        $package = Get-InstalledWinGetUtility
        $expectedVersion = '{0}.0' -f $WinGetClientConfig.RequiredVersion

        if (-not $package -or "$($package.Version)" -ne $expectedVersion) {
            $actualVersion = if ($package) { "$($package.Version)" } else { 'not installed' }
            throw "WinGet utility version is '$actualVersion'; required version is '$expectedVersion'."
        }
    }

    function Install-RequiredWinGetUtility {
        param(
            [Parameter(Mandatory)]
            [string]$WinGetLogPath
        )

        # Install the source-verified App Installer release only when the current package differs.
        $package = Get-InstalledWinGetUtility
        $expectedVersion = '{0}.0' -f $WinGetClientConfig.RequiredVersion
        if ($package -and "$($package.Version)" -eq $expectedVersion) {
            "WinGet utility already uses required version $expectedVersion." |
                Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
            return
        }

        $wingetCommand = Get-Command -Name 'winget.exe' -ErrorAction SilentlyContinue
        if (-not $wingetCommand) {
            throw 'winget.exe was not found; the App Installer package cannot be downgraded automatically.'
        }

        "Installing WinGet utility version $expectedVersion." |
            Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
        $wingetArguments = @(
            'install'
            '--id'
            $WinGetClientConfig.PackageId
            '--version'
            $expectedVersion
            '--exact'
            '--source'
            'winget'
            '--force'
            '--accept-package-agreements'
            '--accept-source-agreements'
            '--disable-interactivity'
        )
        $installOutput = & $wingetCommand.Source @wingetArguments 2>&1
        $installOutput |
            Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'

        if ($LASTEXITCODE -ne 0) {
            "WinGet utility installation returned exit code $LASTEXITCODE; using the verified bundle fallback." |
                Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
            Install-RequiredWinGetUtilityFromBundle -WinGetLogPath $WinGetLogPath
        }

        Confirm-WinGetUtilityVersion
    }

    function Install-RequiredWinGetUtilityFromBundle {
        param(
            [Parameter(Mandatory)]
            [string]$WinGetLogPath
        )

        # Stage and hash the official release before replacing the installed App Installer package.
        $bundlePath = Join-Path -Path $env:TEMP -ChildPath 'Microsoft.DesktopAppInstaller_1.29.280.0.msixbundle'
        Invoke-WebRequest `
            -Uri $WinGetClientConfig.InstallerUrl `
            -OutFile $bundlePath `
            -ErrorAction Stop
        $actualHash = (Get-FileHash -LiteralPath $bundlePath -Algorithm SHA256 -ErrorAction Stop).Hash
        if ($actualHash -ne $WinGetClientConfig.InstallerSha256) {
            throw "Downloaded App Installer bundle hash did not match the WinGet manifest. Actual=$actualHash"
        }

        $currentPackage = Get-InstalledWinGetUtility
        $currentVersion = if ($currentPackage) { "$($currentPackage.Version)" } else { 'not installed' }
        "Replacing App Installer $currentVersion with the verified 1.29.280.0 bundle." |
            Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
        Add-AppxPackage `
            -Path $bundlePath `
            -ForceTargetApplicationShutdown `
            -ForceUpdateFromAnyVersion `
            -ErrorAction Stop
    }

    function Install-RequiredWinGetClientModule {
        param(
            [Parameter(Mandatory)]
            [string]$WinGetLogPath
        )

        # Install the required client release into the CurrentUser module scope used by maintenance.
        $requiredVersion = [version]$WinGetClientConfig.RequiredVersion
        $installedModule = Get-Module -ListAvailable -Name $WinGetClientConfig.ModuleName -ErrorAction SilentlyContinue |
            Where-Object { $_.Version -eq $requiredVersion } |
            Select-Object -First 1

        if (-not $installedModule) {
            "Installing PowerShell module $($WinGetClientConfig.ModuleName) $requiredVersion." |
                Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
            Install-Module `
                -Name $WinGetClientConfig.ModuleName `
                -RequiredVersion $WinGetClientConfig.RequiredVersion `
                -Scope CurrentUser `
                -Force `
                -AllowClobber `
                -ErrorAction Stop
        }

        $userModuleRoots = @(
            (Join-Path -Path $HOME -ChildPath 'Documents\PowerShell\Modules'),
            (Join-Path -Path $HOME -ChildPath 'Documents\WindowsPowerShell\Modules')
        )
        $unwantedModules = Get-Module -ListAvailable -Name $WinGetClientConfig.ModuleName -ErrorAction SilentlyContinue |
            Where-Object {
                $module = $_
                $moduleBase = "$($module.ModuleBase)"
                $isCurrentUserModule = $false
                foreach ($userModuleRoot in $userModuleRoots) {
                    if ($moduleBase -like "$userModuleRoot*") {
                        $isCurrentUserModule = $true
                        break
                    }
                }

                $module.Version -ne $requiredVersion -and $isCurrentUserModule
            } |
            Sort-Object -Property Version -Descending

        # Remove other CurrentUser client releases so implicit module discovery cannot select the regression.
        foreach ($module in $unwantedModules) {
            "Removing PowerShell module $($WinGetClientConfig.ModuleName) $($module.Version)." |
                Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
            Uninstall-Module `
                -Name $WinGetClientConfig.ModuleName `
                -RequiredVersion $module.Version `
                -Force `
                -ErrorAction Stop
        }

        $verifiedModule = Get-Module -ListAvailable -Name $WinGetClientConfig.ModuleName -ErrorAction SilentlyContinue |
            Where-Object { $_.Version -eq $requiredVersion } |
            Select-Object -First 1
        if (-not $verifiedModule) {
            throw "PowerShell module $($WinGetClientConfig.ModuleName) $requiredVersion was not found after installation."
        }
    }

    function Add-WinGetUtilityPin {
        param(
            [Parameter(Mandatory)]
            [string]$WinGetLogPath
        )

        # Replace any prior App Installer pin with the exact required servicing version.
        $wingetCommand = Get-Command -Name 'winget.exe' -ErrorAction SilentlyContinue
        if (-not $wingetCommand) {
            throw 'winget.exe was not found; the App Installer package cannot be pinned.'
        }

        $removeArguments = @(
            'pin'
            'remove'
            '--id'
            $WinGetClientConfig.PackageId
            '--exact'
            '--disable-interactivity'
        )
        $null = & $wingetCommand.Source @removeArguments 2>$null

        $pinVersion = '{0}.0' -f $WinGetClientConfig.RequiredVersion
        $addArguments = @(
            'pin'
            'add'
            '--id'
            $WinGetClientConfig.PackageId
            '--version'
            $pinVersion
            '--exact'
            '--source'
            'winget'
            '--accept-source-agreements'
            '--disable-interactivity'
            '--force'
        )
        $pinOutput = & $wingetCommand.Source @addArguments 2>&1
        $pinOutput |
            Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
        if ($LASTEXITCODE -ne 0) {
            throw "WinGet utility pinning failed with exit code $LASTEXITCODE."
        }

        $pinListOutput = & $wingetCommand.Source pin list --disable-interactivity 2>&1
        $pinIsPresent = @($pinListOutput | Where-Object {
                "$_" -match [regex]::Escape($WinGetClientConfig.PackageId) -and
                "$_" -match [regex]::Escape($pinVersion)
            }).Count -gt 0
        if (-not $pinIsPresent) {
            throw "WinGet utility pin for $($WinGetClientConfig.PackageId) $pinVersion was not found after creation."
        }
    }

    function Set-WinGetClientPin {
        param(
            [Parameter(Mandatory)]
            [string]$WinGetLogPath
        )

        # Establish both client-version controls before package maintenance starts.
        "Applying WinGet client pin $($WinGetClientConfig.RequiredVersion)." |
            Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
        Install-RequiredWinGetUtility -WinGetLogPath $WinGetLogPath
        Install-RequiredWinGetClientModule -WinGetLogPath $WinGetLogPath
        Add-WinGetUtilityPin -WinGetLogPath $WinGetLogPath
        Set-WinGetClientPinState -PinEnabled $true
        Set-MaintenanceClientPinCatalogEntry -PinEnabled $true
        "WinGet client pin $($WinGetClientConfig.RequiredVersion) is active." |
            Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
    }

    function Remove-WinGetClientPin {
        param(
            [Parameter(Mandatory)]
            [string]$WinGetLogPath
        )

        # Remove the temporary App Installer pin and allow module maintenance to resume normal updates.
        $wingetCommand = Get-Command -Name 'winget.exe' -ErrorAction SilentlyContinue
        if (-not $wingetCommand) {
            throw 'winget.exe was not found; the App Installer pin cannot be removed.'
        }

        $removeOutput = & $wingetCommand.Source pin remove --id $WinGetClientConfig.PackageId --exact --disable-interactivity 2>&1
        $removeOutput |
            Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
        if ($LASTEXITCODE -ne 0 -and "$removeOutput" -notmatch 'No pins found') {
            throw "WinGet utility unpinning failed with exit code $LASTEXITCODE."
        }

        Set-WinGetClientPinState -PinEnabled $false
        Set-MaintenanceClientPinCatalogEntry -PinEnabled $false
        'WinGet client pins are removed; the next module maintenance run may update Microsoft.WinGet.Client.' |
            Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
    }

    # Find a package's install folder from its uninstall registry entry; returns $null when it cannot be determined.
    function Get-PackageInstallLocation {
        param(
            [Parameter(Mandatory)]
            [psobject]$Package
        )

        try {
            # Compare names without spaces or punctuation because WinGet and the uninstall entry can differ ("WisprFlow" vs "Wispr Flow").
            $packageNames = @($Package.Name, ("$($Package.Id)" -split '\.')[-1]) |
                ForEach-Object { ("$_" -replace '[^A-Za-z0-9]', '').ToLowerInvariant() } |
                Where-Object { $_ }

            $uninstallKeys = @(
                'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'
                'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*'
                'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
            )
            $entries = @(Get-ItemProperty -Path $uninstallKeys -ErrorAction SilentlyContinue |
                    Where-Object { $_.InstallLocation })

            # Never treat a shared parent folder as one package's install folder.
            $sharedFolders = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA, $env:SystemRoot) |
                Where-Object { $_ } |
                ForEach-Object { $_.TrimEnd('\') }

            foreach ($entry in $entries) {
                $entryNames = @("$($entry.DisplayName)", "$($entry.PSChildName)") |
                    ForEach-Object { ($_ -replace '[^A-Za-z0-9]', '').ToLowerInvariant() }
                $location = "$($entry.InstallLocation)".Trim().Trim('"').TrimEnd('\')

                if (-not ($entryNames | Where-Object { $_ -in $packageNames })) {
                    continue
                }

                if ($location.Length -gt 3 -and $location -notin $sharedFolders -and (Test-Path -LiteralPath $location -PathType Container)) {
                    return $location
                }
            }
        }
        catch {
            # Restart handling is best effort and must never block the upgrade itself.
        }

        return $null
    }

    # Return the running processes whose executable lives under an install folder.
    function Get-ProcessInInstallLocation {
        param(
            [string]$InstallLocation
        )

        if ([string]::IsNullOrWhiteSpace($InstallLocation)) {
            return @()
        }

        # Match on a folder boundary so "C:\Apps\Foo" does not also match "C:\Apps\FooBar".
        $rootPrefix = $InstallLocation.TrimEnd('\') + '\'
        return @(Get-CimInstance -ClassName Win32_Process -ErrorAction Stop |
                Where-Object {
                    $_.ExecutablePath -and
                    $_.ExecutablePath.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)
                })
    }

    # Identify one process instance by id and start time so a reused process id is never mistaken for the old process.
    function ConvertTo-ProcessKey {
        param(
            [Parameter(Mandatory)]
            [object]$Process
        )

        return '{0}|{1}' -f $Process.ProcessId, $Process.CreationDate.ToFileTimeUtc()
    }

    # List the top-level programs a package currently has running, with a path that still works after an upgrade.
    function Get-RunningPackageProgram {
        param(
            [string]$InstallLocation
        )

        try {
            $processes = @(Get-ProcessInInstallLocation -InstallLocation $InstallLocation)
            $processIds = @($processes | ForEach-Object { $_.ProcessId })

            # Keep only the parent process of each program, not its helper and renderer children.
            $programs = foreach ($process in ($processes | Where-Object { $_.ParentProcessId -notin $processIds })) {
                $launchPath = $process.ExecutablePath
                $executableFolder = Split-Path -Path $launchPath -Parent

                # Squirrel apps run from a versioned app-* folder that the upgrade replaces; launch the stable stub in the install root instead.
                if ((Split-Path -Path $executableFolder -Leaf) -match '^app-\d') {
                    $stubPath = Join-Path -Path (Split-Path -Path $executableFolder -Parent) -ChildPath (Split-Path -Path $launchPath -Leaf)
                    if (Test-Path -LiteralPath $stubPath -PathType Leaf) {
                        $launchPath = $stubPath
                    }
                }

                [pscustomobject]@{
                    Name       = $process.Name
                    LaunchPath = $launchPath
                    ProcessKey = ConvertTo-ProcessKey -Process $process
                }
            }

            return @($programs | Sort-Object -Property LaunchPath -Unique)
        }
        catch {
            return @()
        }
    }

    # Report whether the current process runs with administrator rights.
    function Test-ElevatedSession {
        $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()

        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }

    # Report whether a package is a portable app in the current user's scope, which WinGet refuses to change from an elevated process.
    function Test-UserScopePortablePackage {
        param(
            [Parameter(Mandatory)]
            [psobject]$Package
        )

        # WinGet registers portable packages under HKCU as "<PackageId>_<SourceIdentifier>" with an installer type of portable.
        $idPrefix = "$($Package.Id)_"
        $entry = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
            Where-Object {
                $_.PSChildName.StartsWith($idPrefix, [StringComparison]::OrdinalIgnoreCase) -and
                $_.WinGetInstallerType -eq 'portable'
            } |
            Select-Object -First 1

        return [bool]$entry
    }

    # Start a program as the signed-in desktop user so an elevated maintenance task does not make it run as administrator.
    function Start-ProgramUnelevated {
        param(
            [Parameter(Mandatory)]
            [string]$Path
        )

        # Hand the launch to Explorer when elevated, because it starts programs at the desktop user's normal level.
        if (Test-ElevatedSession) {
            $explorerPath = Join-Path -Path $env:SystemRoot -ChildPath 'explorer.exe'
            Start-Process -FilePath $explorerPath -ArgumentList "`"$Path`""
        }
        else {
            Start-Process -FilePath $Path -WorkingDirectory (Split-Path -Path $Path -Parent)
        }
    }

    # Relaunch programs that were running before a package upgrade and are no longer running afterward.
    function Restore-RunningPackageProgram {
        param(
            [object[]]$Program,

            [string]$InstallLocation,

            [Parameter(Mandatory)]
            [string]$WinGetLogPath,

            [int]$CloseTimeoutSeconds = 60,

            [int]$RestartTimeoutSeconds = 2
        )

        foreach ($item in @($Program)) {
            try {
                # Some installers return before the install finishes and close the old program afterward, so wait for the old instance to exit.
                $closeDeadline = (Get-Date).AddSeconds($CloseTimeoutSeconds)
                do {
                    $oldIsRunning = @(Get-ProcessInInstallLocation -InstallLocation $InstallLocation |
                            Where-Object { (ConvertTo-ProcessKey -Process $_) -eq $item.ProcessKey }).Count -gt 0
                    if (-not $oldIsRunning) {
                        break
                    }

                    Start-Sleep -Seconds 1
                } while ((Get-Date) -lt $closeDeadline)

                # Leave a program alone when the upgrade never closed it, since it is still running.
                if ($oldIsRunning) {
                    "Restart skipped: $($item.Name) was still running the old version $CloseTimeoutSeconds seconds after the upgrade." | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
                    continue
                }

                # Allow a few seconds for an installer that restarts its own app before launching a second copy.
                $restartDeadline = (Get-Date).AddSeconds($RestartTimeoutSeconds)
                do {
                    $newIsRunning = @(Get-ProcessInInstallLocation -InstallLocation $InstallLocation |
                            Where-Object { $_.Name -eq $item.Name -and (ConvertTo-ProcessKey -Process $_) -ne $item.ProcessKey }).Count -gt 0
                    if ($newIsRunning) {
                        break
                    }

                    Start-Sleep -Seconds 1
                } while ((Get-Date) -lt $restartDeadline)

                # Skip the launch when a new instance is already up, or when its launcher no longer exists.
                if ($newIsRunning) {
                    "Restart not needed: $($item.Name) was restarted by its installer." | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
                    continue
                }

                if (-not (Test-Path -LiteralPath $item.LaunchPath -PathType Leaf)) {
                    "Restart skipped: $($item.LaunchPath) was not found after the upgrade." | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
                    continue
                }

                Start-ProgramUnelevated -Path $item.LaunchPath
                "Restarted $($item.Name) after the upgrade: $($item.LaunchPath)" | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
            }
            catch {
                "Restart failed for $($item.Name): $($_.Exception.Message)" | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
            }
        }
    }

    # Wait for a package's installed version to change, because some installers finish in the background after WinGet returns.
    function Wait-InstalledVersionChange {
        param(
            [Parameter(Mandatory)]
            [psobject]$Package,

            [int]$TimeoutSeconds = 30
        )

        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)

        # Re-read the installed version until it differs from the pre-upgrade version or the wait expires.
        do {
            $installedAfter = @(Get-WinGetPackage -Id $Package.Id -MatchOption Equals -ErrorAction Stop) |
                Select-Object -First 1
            if ($installedAfter -and "$($installedAfter.InstalledVersion)" -ne "$($Package.InstalledVersion)") {
                return $installedAfter
            }

            Start-Sleep -Seconds 2
        } while ((Get-Date) -lt $deadline)

        return $null
    }

    # Upgrade one package, restart the programs it had running, and return its log line with a success flag.
    function Update-PackageWithRestart {
        param(
            [Parameter(Mandatory)]
            [psobject]$Package,

            [Parameter(Mandatory)]
            [string]$WinGetLogPath
        )

        # Remember which of this package's programs are running so they can be restarted after the upgrade.
        $installLocation = Get-PackageInstallLocation -Package $Package
        $runningPrograms = @(Get-RunningPackageProgram -InstallLocation $installLocation)

        try {
            $updateResult = $Package | Update-WinGetPackage -Mode Silent -Confirm:$false -ErrorAction Stop

            # The module can return a failed status without throwing, so surface it as an error.
            if ($updateResult -and $updateResult.PSObject.Properties['Status'] -and "$($updateResult.Status)" -ne 'Ok') {
                throw "WinGet reported status '$($updateResult.Status)' (extended error code $($updateResult.ExtendedErrorCode))."
            }

            # Confirm the installed version changed, since failed portable upgrades can leave it untouched.
            $installedAfter = Wait-InstalledVersionChange -Package $Package
            if (-not $installedAfter) {
                throw "Installed version is still $($Package.InstalledVersion) after the upgrade; the package was not updated."
            }

            if ($Package.AvailableVersions -and $Package.AvailableVersions.Count -gt 0) {
                $availableVersion = $Package.AvailableVersions[0]
            }
            else {
                $availableVersion = '?'
            }

            $result = [pscustomobject]@{
                Succeeded = $true
                Line      = "  - $($Package.Name) [$($Package.Id)] ($($Package.InstalledVersion) -> $availableVersion)"
            }
        }
        catch {
            # Capture the failure so the remaining packages still run.
            $result = [pscustomobject]@{
                Succeeded = $false
                Line      = "  - $($Package.Name) [$($Package.Id)] (error: $($_.Exception.Message))"
            }
        }
        finally {
            # Restart programs the upgrade closed, whether or not the upgrade succeeded.
            Restore-RunningPackageProgram -Program $runningPrograms -InstallLocation $installLocation -WinGetLogPath $WinGetLogPath
        }

        return $result
    }

    # Return the newest App Installer version that is on disk but not yet registered for the current user.
    function Get-StagedWinGetUtilityVersion {
        param(
            [Parameter(Mandatory)]
            [version]$InstalledVersion
        )

        # Listing staged packages needs elevation; without it, report nothing so the original error stands.
        if (-not (Test-ElevatedSession)) {
            return $null
        }

        return Get-AppxPackage -AllUsers -Name $WinGetClientConfig.AppxPackageName -ErrorAction Stop |
            ForEach-Object { [version]"$($_.Version)" } |
            Where-Object { $_ -gt $InstalledVersion } |
            Sort-Object -Descending |
            Select-Object -First 1
    }

    # Report whether a WinGet process that this run did not start is active.
    function Test-OtherWinGetClient {
        $processes = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='winget.exe' OR Name='WindowsPackageManagerServer.exe'" -ErrorAction Stop)
        $runStartedAt = (Get-Process -Id $PID).StartTime

        # This run has no winget.exe left by now, and any server older than this process belongs to another client.
        return @($processes | Where-Object { $_.Name -eq 'winget.exe' -or $_.CreationDate -lt $runStartedAt }).Count -gt 0
    }

    # Update App Installer, then register the staged version when WinGet's own server blocked the switch.
    function Update-WinGetUtility {
        param(
            [Parameter(Mandatory)]
            [psobject]$Package,

            [Parameter(Mandatory)]
            [string]$WinGetLogPath
        )

        $result = Update-PackageWithRestart -Package $Package -WinGetLogPath $WinGetLogPath
        if ($result.Succeeded) {
            return $result
        }

        $stagedVersion = $null
        try {
            # Keep the original error when no newer version was staged, because there is nothing to finish.
            $installedVersion = [version]"$((Get-InstalledWinGetUtility).Version)"
            $stagedVersion = Get-StagedWinGetUtilityVersion -InstalledVersion $installedVersion
            if (-not $stagedVersion) {
                return $result
            }

            # Closing the server would interrupt another client's install, so leave the switch for later.
            if (Test-OtherWinGetClient) {
                throw 'Another WinGet client is running.'
            }

            # The server stays up until this process exits, so close it as part of the registration.
            "Registering staged App Installer $stagedVersion; the WinGet server will be closed." |
                Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
            Add-AppxPackage `
                -RegisterByFamilyName `
                -MainPackage $WinGetClientConfig.AppxFamilyName `
                -ForceTargetApplicationShutdown `
                -ErrorAction Stop

            # Trust the registered version rather than the absence of an error.
            $registeredVersion = [version]"$((Get-InstalledWinGetUtility).Version)"
            if ($registeredVersion -lt $stagedVersion) {
                throw "The registered version is still $registeredVersion."
            }

            return [pscustomobject]@{
                Succeeded = $true
                Line      = "  - $($Package.Name) [$($Package.Id)] ($installedVersion -> $registeredVersion)"
            }
        }
        catch {
            # Report the original failure alongside the reason when the staged version could not be determined.
            if (-not $stagedVersion) {
                "WARNING: Could not check for a staged App Installer version: $($_.Exception.Message)" |
                    Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
                return $result
            }

            return [pscustomobject]@{
                Succeeded = $false
                Line      = "WARNING: $($Package.Name) [$($Package.Id)] $stagedVersion is staged, registration pending: $($_.Exception.Message)"
            }
        }
    }

    # Load the pinned WinGet client release when the pin is active, otherwise the newest installed release.
    function Import-WinGetClientModule {
        $pinState = Get-WinGetClientPinState
        $importParameters = @{
            Name        = $WinGetClientConfig.ModuleName
            ErrorAction = 'Stop'
        }
        if ($pinState.PinEnabled) {
            $importParameters.RequiredVersion = $WinGetClientConfig.RequiredVersion
        }

        Import-Module @importParameters
    }

    # Upgrade the packages named in the request file at normal user privileges and publish one result per package.
    function Invoke-UserScopeUpdateRequest {
        $request = Get-Content -LiteralPath $UserScopeConfig.RequestPath -Raw -ErrorAction Stop |
            ConvertFrom-Json -ErrorAction Stop
        $results = [System.Collections.Generic.List[object]]::new()
        $originalProgressPreference = $ProgressPreference

        try {
            $ProgressPreference = 'SilentlyContinue'
            Import-WinGetClientModule
            Assert-WinGetPackageManager -ErrorAction Stop | Out-Null

            # Upgrade each requested package that still has an update available.
            foreach ($packageId in @($request.PackageIds)) {
                $package = @(Get-WinGetPackage -Id $packageId -MatchOption Equals -ErrorAction Stop) |
                    Where-Object { $_.IsUpdateAvailable } |
                    Select-Object -First 1

                if (-not $package) {
                    $results.Add([pscustomobject]@{
                            Id        = $packageId
                            Succeeded = $false
                            Line      = "  - $packageId [$packageId] (error: No update was available when the unelevated task ran.)"
                        })
                    continue
                }

                $updateResult = Update-PackageWithRestart -Package $package -WinGetLogPath $request.LogPath
                $results.Add([pscustomobject]@{
                        Id        = $packageId
                        Succeeded = $updateResult.Succeeded
                        Line      = $updateResult.Line
                    })
            }
        }
        catch {
            # Report every package that did not finish so the elevated pass can log it.
            $failureMessage = $_.Exception.Message
            $reportedIds = @($results | ForEach-Object { $_.Id })
            foreach ($packageId in @($request.PackageIds | Where-Object { $_ -notin $reportedIds })) {
                $results.Add([pscustomobject]@{
                        Id        = $packageId
                        Succeeded = $false
                        Line      = "  - $packageId [$packageId] (error: $failureMessage)"
                    })
            }
        }
        finally {
            $ProgressPreference = $originalProgressPreference
        }

        # Publish the results atomically so the elevated pass never reads a partial file.
        $temporaryPath = "$($UserScopeConfig.ResultPath).tmp"
        [pscustomobject]@{ Results = @($results) } |
            ConvertTo-Json -Depth 4 |
            Set-Content -LiteralPath $temporaryPath -Encoding UTF8 -ErrorAction Stop
        Move-Item -LiteralPath $temporaryPath -Destination $UserScopeConfig.ResultPath -Force -ErrorAction Stop
    }

    # Hand user-scope portable packages to the unelevated task and return one result per package.
    function Invoke-UserScopePackageUpdate {
        param(
            [Parameter(Mandatory)]
            [psobject[]]$Package,

            [Parameter(Mandatory)]
            [string]$WinGetLogPath
        )

        $failureReason = $null
        $packageIds = @($Package | ForEach-Object { $_.Id })

        try {
            # Create the on-demand unelevated task the first time it is needed.
            $existingTask = Get-ScheduledTask -TaskPath $UserScopeConfig.TaskPath -TaskName $UserScopeConfig.TaskName -ErrorAction SilentlyContinue
            if (-not $existingTask) {
                . $RegistrationHelpers
                Register-UserScopeTask -TaskPath $UserScopeConfig.TaskPath -ScriptPath $UserScopeConfig.ScriptPath
            }

            # Publish the request and clear any result left by an earlier run.
            $requestDirectory = Split-Path -Path $UserScopeConfig.RequestPath -Parent
            New-Item -Path $requestDirectory -ItemType Directory -Force -ErrorAction Stop | Out-Null
            Remove-Item -LiteralPath $UserScopeConfig.ResultPath -Force -ErrorAction SilentlyContinue
            [pscustomobject]@{
                LogPath    = $WinGetLogPath
                PackageIds = $packageIds
            } |
                ConvertTo-Json |
                Set-Content -LiteralPath $UserScopeConfig.RequestPath -Encoding UTF8 -ErrorAction Stop

            "Handing user-scope portable packages to the unelevated task: $($packageIds -join ', ')" |
                Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
            Start-ScheduledTask -TaskPath $UserScopeConfig.TaskPath -TaskName $UserScopeConfig.TaskName -ErrorAction Stop

            # Wait for the worker to publish results, or for its task to end without doing so.
            $startedAt = Get-Date
            $deadline = $startedAt.AddMinutes($UserScopeConfig.TimeoutMinutes)
            $sawRunning = $false
            do {
                Start-Sleep -Seconds 2
                if (Test-Path -LiteralPath $UserScopeConfig.ResultPath -PathType Leaf) {
                    break
                }

                $taskState = (Get-ScheduledTask -TaskPath $UserScopeConfig.TaskPath -TaskName $UserScopeConfig.TaskName -ErrorAction Stop).State
                if ($taskState -eq 'Running') {
                    $sawRunning = $true
                }
                elseif ($sawRunning -or ((Get-Date) - $startedAt).TotalSeconds -gt 30) {
                    break
                }
            } while ((Get-Date) -lt $deadline)

            if (-not (Test-Path -LiteralPath $UserScopeConfig.ResultPath -PathType Leaf)) {
                throw 'The unelevated task ended without publishing results.'
            }

            $published = Get-Content -LiteralPath $UserScopeConfig.ResultPath -Raw -ErrorAction Stop |
                ConvertFrom-Json -ErrorAction Stop

            return @($published.Results)
        }
        catch {
            $failureReason = $_.Exception.Message
        }

        # Report every package as failed when the hand-off itself broke.
        return @($Package | ForEach-Object {
                [pscustomobject]@{
                    Id        = $_.Id
                    Succeeded = $false
                    Line      = "  - $($_.Name) [$($_.Id)] (error: User-scope upgrade through the unelevated task failed: $failureReason)"
                }
            })
    }

    function Invoke-WinGetUpdate {
        <#
        .SYNOPSIS
            Runs WinGet package upgrades via Microsoft.WinGet.Client and logs results.

        .DESCRIPTION
            Imports the Microsoft.WinGet.Client module, discovers all installed
            packages that have updates available, applies each upgrade silently,
            and records structured output to the provided log file. Returns $true
            when at least one package was successfully updated, $false otherwise.

        .PARAMETER WinGetLogPath
            Full path to the log file where run output should be appended.

        .OUTPUTS
            System.Boolean - $true if one or more packages were updated; otherwise $false.
        #>
        param(
            [Parameter(Mandatory)]
            [string]$WinGetLogPath
        )

        # Write a run header for this WinGet update pass.
        $runHeader = "`n===== WinGet update started: $(Get-Date -Format s) ====="
        $runHeader | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
        'Scope: All installed WinGet packages' | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'

        # Enforce the temporary client pin before attempting any package discovery or update.
            $originalProgressPreference = $ProgressPreference
            $successfulUpdates = 0
            $installedPackageCount = 0
            $updatedPackageLines = [System.Collections.Generic.List[string]]::new()
            $pinnedPackageLines = [System.Collections.Generic.List[string]]::new()
            $skippedPackageLines = [System.Collections.Generic.List[string]]::new()
            try {
                # Suppress progress records so logs remain text/object focused.
                $ProgressPreference = 'SilentlyContinue'

                # Apply the requested pin unless the explicit recovery mode has disabled it.
                $pinState = Get-WinGetClientPinState
                $importParameters = @{
                    Name        = $WinGetClientConfig.ModuleName
                    ErrorAction = 'Stop'
                }
                if ($pinState.PinEnabled) {
                    Set-WinGetClientPin -WinGetLogPath $WinGetLogPath
                    $importParameters.RequiredVersion = $WinGetClientConfig.RequiredVersion
                }

                # Load the pinned client when active, then verify the package manager is ready.
                Import-Module @importParameters
                Assert-WinGetPackageManager -ErrorAction Stop | Out-Null

                # Discover all installed packages and compute pending updates from that set.
                $installedPackages = @(Get-WinGetPackage -ErrorAction Stop)
                $installedPackageCount = $installedPackages.Count
                $availableUpdates = @($installedPackages | Where-Object { $_.IsUpdateAvailable })

                # Read pinned package metadata from winget CLI output.
                if (Get-Command -Name winget -ErrorAction SilentlyContinue) {
                    $pinListOutput = @(winget pin list --disable-interactivity 2>$null)
                    if ($LASTEXITCODE -eq 0 -and $pinListOutput) {
                        $pinListOutput | ForEach-Object {
                            $line = "$($_)".Trim()
                            if (-not $line) {
                                return
                            }

                            if ($line -match '^Name\s+Id\s+Version\s+Source\s+Pin type$') {
                                return
                            }

                            if ($line -match '^-{3,}$') {
                                return
                            }

                            $columns = @($line -split '\s{2,}')
                            if ($columns.Count -ge 2) {
                                $pinnedPackageLines.Add("  - $($columns[0]) [$($columns[1])] (pinned)")
                            }
                        }
                    }
                }

                # Record up-to-date packages in a compact, line-oriented format.
                $installedPackages |
                    Where-Object { -not $_.IsUpdateAvailable } |
                    ForEach-Object {
                        $skippedPackageLines.Add("  - $($_.Name) [$($_.Id)] (up-to-date)")
                    }

                # Exit cleanly when there are no upgrades to apply.
                if (-not $availableUpdates) {
                    "Summary: $installedPackageCount packages checked, 0 updated, $($skippedPackageLines.Count) skipped." | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
                    "===== WinGet update completed: $(Get-Date -Format s) =====" | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
                    return $false
                }

                # An elevated process cannot change user-scope portable packages, so route them to the unelevated task.
                $userScopePackages = @()
                if (Test-ElevatedSession) {
                    $userScopePackages = @($availableUpdates | Where-Object { Test-UserScopePortablePackage -Package $_ })
                }
                $userScopeIds = @($userScopePackages | ForEach-Object { $_.Id })

                # Apply upgrades one package at a time to preserve per-package status logging.
                $packageResults = [System.Collections.Generic.List[object]]::new()
                foreach ($package in $availableUpdates) {
                    if ($package.Id -in $userScopeIds -or $package.Id -eq $WinGetClientConfig.PackageId) {
                        continue
                    }

                    $packageResults.Add((Update-PackageWithRestart -Package $package -WinGetLogPath $WinGetLogPath))
                }

                # Collect the unelevated task's results after the elevated upgrades finish.
                if ($userScopePackages.Count -gt 0) {
                    foreach ($userScopeResult in @(Invoke-UserScopePackageUpdate -Package $userScopePackages -WinGetLogPath $WinGetLogPath)) {
                        $packageResults.Add($userScopeResult)
                    }
                }

                # Update App Installer last, because finishing its update closes the WinGet server the other upgrades use.
                $utilityPackage = $availableUpdates |
                    Where-Object { $_.Id -eq $WinGetClientConfig.PackageId } |
                    Select-Object -First 1
                if ($utilityPackage) {
                    $packageResults.Add((Update-WinGetUtility -Package $utilityPackage -WinGetLogPath $WinGetLogPath))
                }

                # Sort every package result into the updated or skipped groups for the summary.
                foreach ($packageResult in $packageResults) {
                    if ($packageResult.Succeeded) {
                        $successfulUpdates += 1
                        $updatedPackageLines.Add($packageResult.Line)
                    }
                    else {
                        $skippedPackageLines.Add($packageResult.Line)
                    }
                }

                # Write compact summary and grouped package result lines.
                "Summary: $installedPackageCount packages checked, $successfulUpdates updated, $($skippedPackageLines.Count) skipped." | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'

                # Record individual failures and pending registrations so the controller can report partial results.
                $skippedPackageLines | Where-Object { $_ -match '\(error:|^WARNING:' } | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'

                if ($updatedPackageLines.Count -gt 0) {
                    'Updated packages:' | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
                    $updatedPackageLines | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
                }

                "===== WinGet update completed: $(Get-Date -Format s) =====" | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
                return ($successfulUpdates -gt 0)
            }
            catch {
                $failureSummary = $_.Exception.Message
                "WinGet module update failed: $failureSummary" | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
                Show-WinGetFailureToast -FailureSummary $failureSummary -WinGetLogPath $WinGetLogPath | Out-Null
                "===== WinGet update completed: $(Get-Date -Format s) =====" | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
                return $false
            }
            finally {
                $ProgressPreference = $originalProgressPreference
            }

        $failureSummary = 'Microsoft.WinGet.Client module was not found.'
        $failureSummary | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
        Show-WinGetFailureToast -FailureSummary $failureSummary -WinGetLogPath $WinGetLogPath | Out-Null
        "===== WinGet update completed: $(Get-Date -Format s) =====" | Write-CMTraceLog -Path $WinGetLogPath -Component 'WinGet'
        return $false
    }

    function Open-UpdateLog {
        <#
        .SYNOPSIS
            Opens the WinGet log file when package updates were applied.

        .DESCRIPTION
            Invokes the default handler for WinGetLogPath only when WingetChanged
            is set and the log file exists, so the log is surfaced after a run
            that produced actual changes.

        .PARAMETER WinGetLogPath
            Full path to the WinGet log file to open.

        .PARAMETER WingetChanged
            Switch indicating that at least one WinGet package was updated during
            the current run. The log is opened only when this switch is present.
        #>
        param(
            [Parameter(Mandatory)]
            [string]$WinGetLogPath,

            [switch]$WingetChanged
        )

        # Launch WinGet log only when package updates were actually applied.
        if ($WingetChanged -and (Test-Path -Path $WinGetLogPath)) {
            Invoke-Item -Path $WinGetLogPath
        }
    }
}

$RegistrationHelpers = {
    # Ensure the script runs on Windows where ScheduledTasks is available.
    function Confirm-TaskPlatformSupport {
        if (-not $IsWindows) {
            throw 'This script requires Windows and the ScheduledTasks module.'
        }
    }

    # Normalize a Task Scheduler path with leading and trailing backslashes.
    function ConvertTo-NormalizedTaskPath {
        param(
            [Parameter(Mandatory)]
            [ValidateNotNullOrEmpty()]
            [string]$Path
        )

        $normalizedPath = $Path.Trim()
        if (-not $normalizedPath.StartsWith('\')) {
            $normalizedPath = "\$normalizedPath"
        }

        if (-not $normalizedPath.EndsWith('\')) {
            $normalizedPath = "$normalizedPath\"
        }

        return $normalizedPath
    }

    # Create the task context used by registration and verification.
    function Get-TaskRegistrationContext {
        $pwshCommand = Get-Command -Name 'pwsh.exe' -ErrorAction SilentlyContinue

        [PSCustomObject]@{
            ScriptRoot      = $PSScriptRoot
            ScriptPath      = Join-Path -Path $PSScriptRoot -ChildPath $InvokeScriptName
            ScriptArguments = $TaskArguments
            CurrentUser     = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
            PwshPath        = if ($pwshCommand) { $pwshCommand.Source } else { $null }
            TaskName        = $TaskName
            TaskPath        = ConvertTo-NormalizedTaskPath -Path $TaskPath
        }
    }

    # Confirm the target script and PowerShell executable exist before registration.
    function Confirm-TaskRegistrationPrerequisite {
        param(
            [Parameter(Mandatory)]
            [pscustomobject]$Context
        )

        if (-not (Test-Path -LiteralPath $Context.ScriptPath -PathType Leaf)) {
            throw "Script not found: $($Context.ScriptPath)"
        }

        if ([string]::IsNullOrWhiteSpace($Context.PwshPath)) {
            throw 'pwsh.exe was not found on PATH.'
        }
    }

    # Remove a task when present and report when it is already absent; defaults to the context's task name.
    function Unregister-MaintenanceTask {
        param(
            [Parameter(Mandatory)]
            [pscustomobject]$Context,

            [string]$Name
        )

        if (-not $Name) {
            $Name = $Context.TaskName
        }

        $task = Get-ScheduledTask `
            -TaskPath $Context.TaskPath `
            -TaskName $Name `
            -ErrorAction SilentlyContinue

        if (-not $task) {
            Write-Host "Task not found: $($Context.TaskPath)$Name" -ForegroundColor Yellow
            return
        }

        Unregister-ScheduledTask `
            -TaskPath $Context.TaskPath `
            -TaskName $Name `
            -Confirm:$false
        Write-Host "Task unregistered: $($Context.TaskPath)$Name" -ForegroundColor Yellow
    }

    # Create the requested Task Scheduler folder when it does not exist.
    function New-MaintenanceTaskFolder {
        param(
            [Parameter(Mandatory)]
            [ValidateNotNullOrEmpty()]
            [string]$Path
        )

        $normalizedPath = ConvertTo-NormalizedTaskPath -Path $Path
        $folderName = $normalizedPath.Trim('\')
        if ([string]::IsNullOrWhiteSpace($folderName)) {
            return
        }

        $scheduleService = New-Object -ComObject 'Schedule.Service'
        $scheduleService.Connect()

        try {
            $null = $scheduleService.GetFolder("\$folderName")
        }
        catch {
            try {
                $null = $scheduleService.GetFolder('\').CreateFolder($folderName)
            }
            catch {
                if ($_.Exception.Message -match '0x800700B7') {
                    return
                }

                throw
            }
        }
    }

    # Register one logon task with the established profile maintenance settings.
    function Register-MaintenanceTask {
        param(
            [Parameter(Mandatory)]
            [pscustomobject]$Context
        )

        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $Context.CurrentUser
        $principal = New-ScheduledTaskPrincipal `
            -UserId $Context.CurrentUser `
            -LogonType Interactive `
            -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet `
            -Compatibility Win8 `
            -AllowStartIfOnBatteries `
            -StartWhenAvailable `
            -IdleDuration (New-TimeSpan -Minutes 10) `
            -IdleWaitTimeout (New-TimeSpan -Hours 1) `
            -MultipleInstances IgnoreNew `
            -Priority 7 `
            -ExecutionTimeLimit (New-TimeSpan -Hours 72)

        # Ensure the requested Task Scheduler folder exists before registration.
        New-MaintenanceTaskFolder -Path $Context.TaskPath

        # Build the hidden PowerShell action and append task-specific arguments.
        $arguments = '-NoProfile -WindowStyle Hidden -File "{0}"' -f $Context.ScriptPath
        if (-not [string]::IsNullOrWhiteSpace($Context.ScriptArguments)) {
            $arguments = '{0} {1}' -f $arguments, $Context.ScriptArguments
        }

        $action = New-ScheduledTaskAction `
            -Execute $Context.PwshPath `
            -Argument $arguments `
            -WorkingDirectory $Context.ScriptRoot
        $taskDefinition = New-ScheduledTask `
            -Action $action `
            -Principal $principal `
            -Trigger $trigger `
            -Settings $settings

        Register-ScheduledTask `
            -TaskPath $Context.TaskPath `
            -TaskName $Context.TaskName `
            -InputObject $taskDefinition `
            -Force |
            Out-Null
    }

    # Register the on-demand task that upgrades user-scope portable packages at normal user privileges.
    function Register-UserScopeTask {
        param(
            [Parameter(Mandatory)]
            [ValidateNotNullOrEmpty()]
            [string]$TaskPath,

            [Parameter(Mandatory)]
            [ValidateNotNullOrEmpty()]
            [string]$ScriptPath
        )

        $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        $pwshCommand = Get-Command -Name 'pwsh.exe' -CommandType Application -ErrorAction Stop |
            Select-Object -First 1
        $normalizedPath = ConvertTo-NormalizedTaskPath -Path $TaskPath

        # Run limited so WinGet sees a normal user token, with no trigger because the elevated pass starts it.
        $principal = New-ScheduledTaskPrincipal `
            -UserId $currentUser `
            -LogonType Interactive `
            -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet `
            -Compatibility Win8 `
            -AllowStartIfOnBatteries `
            -DontStopIfGoingOnBatteries `
            -MultipleInstances IgnoreNew `
            -ExecutionTimeLimit (New-TimeSpan -Hours 1)

        # Launch through a headless console host so no console window flashes.
        $conhostPath = Join-Path -Path $env:SystemRoot -ChildPath 'System32\conhost.exe'
        $arguments = '--headless "{0}" -NoProfile -File "{1}" -UserScopeUpdate' -f $pwshCommand.Source, $ScriptPath
        $action = New-ScheduledTaskAction `
            -Execute $conhostPath `
            -Argument $arguments `
            -WorkingDirectory (Split-Path -Path $ScriptPath -Parent)
        $taskDefinition = New-ScheduledTask `
            -Action $action `
            -Principal $principal `
            -Settings $settings

        New-MaintenanceTaskFolder -Path $normalizedPath
        Register-ScheduledTask `
            -TaskPath $normalizedPath `
            -TaskName $UserScopeConfig.TaskName `
            -InputObject $taskDefinition `
            -Force `
            -ErrorAction Stop |
            Out-Null
    }

    # Display the registered user-scope task identity and run level for review.
    function Show-UserScopeTaskResult {
        param(
            [Parameter(Mandatory)]
            [pscustomobject]$Context
        )

        $task = Get-ScheduledTask `
            -TaskPath $Context.TaskPath `
            -TaskName $UserScopeConfig.TaskName `
            -ErrorAction Stop
        Write-Host "Task registered: $($task.TaskName)" -ForegroundColor Green
        Write-Host "Run level: $($task.Principal.RunLevel)" -ForegroundColor Gray
    }

    # Verify the registered task matches the expected action and profile settings.
    function Confirm-MaintenanceTask {
        param(
            [Parameter(Mandatory)]
            [pscustomobject]$Context
        )

        $registeredTask = Get-ScheduledTask `
            -TaskPath $Context.TaskPath `
            -TaskName $Context.TaskName `
            -ErrorAction Stop

        if ($registeredTask.Actions.Count -ne 1) {
            throw "Task does not have exactly one action: $($Context.TaskPath)$($Context.TaskName)"
        }

        $expectedArguments = '-NoProfile -WindowStyle Hidden -File "{0}"' -f $Context.ScriptPath
        if (-not [string]::IsNullOrWhiteSpace($Context.ScriptArguments)) {
            $expectedArguments = '{0} {1}' -f $expectedArguments, $Context.ScriptArguments
        }

        if ($registeredTask.Actions[0].Execute -ne $Context.PwshPath -or
            $registeredTask.Actions[0].Arguments -ne $expectedArguments -or
            $registeredTask.Actions[0].WorkingDirectory -ne $Context.ScriptRoot) {
            throw "Task action does not match the requested script: $($Context.TaskPath)$($Context.TaskName)"
        }

        if (-not $registeredTask.Triggers -or
            $registeredTask.Triggers.Count -ne 1 -or
            $registeredTask.Triggers[0].CimClass.CimClassName -ne 'MSFT_TaskLogonTrigger' -or
            -not $registeredTask.Triggers[0].Enabled -or
            $registeredTask.Triggers[0].UserId -ne $Context.CurrentUser) {
            throw "Task does not have the expected current-user logon trigger: $($Context.TaskPath)$($Context.TaskName)"
        }

        if (-not $registeredTask.Settings.Enabled -or
            $registeredTask.Principal.RunLevel -ne 'Highest' -or
            $registeredTask.Principal.LogonType -ne 'Interactive') {
            throw "Task enabled state or principal differs from the existing task: $($Context.TaskPath)$($Context.TaskName)"
        }

        $taskSettings = $registeredTask.Settings
        if ($taskSettings.DisallowStartIfOnBatteries -or
            -not $taskSettings.StopIfGoingOnBatteries -or
            -not $taskSettings.StartWhenAvailable -or
            $taskSettings.MultipleInstances -ne 'IgnoreNew' -or
            -not $taskSettings.UseUnifiedSchedulingEngine -or
            $taskSettings.IdleSettings.IdleDuration -ne 'PT10M' -or
            $taskSettings.IdleSettings.WaitTimeout -ne 'PT1H' -or
            -not $taskSettings.IdleSettings.StopOnIdleEnd -or
            $taskSettings.IdleSettings.RestartOnIdle) {
            throw "Task settings differ from the existing profile task: $($Context.TaskPath)$($Context.TaskName)"
        }
    }

    # Display the registered task identity and action for review.
    function Show-TaskRegistrationResult {
        param(
            [Parameter(Mandatory)]
            [pscustomobject]$Context
        )

        $task = Get-ScheduledTask `
            -TaskPath $Context.TaskPath `
            -TaskName $Context.TaskName `
            -ErrorAction Stop
        Write-Host "Task registered: $($task.TaskName)" -ForegroundColor Green
        Write-Host "Task path: $($task.TaskPath)" -ForegroundColor Gray
        Write-Host "Runs as: $($task.Principal.UserId)" -ForegroundColor Gray
        Write-Host "Run level: $($task.Principal.RunLevel)" -ForegroundColor Gray

        $task.Actions |
            ForEach-Object {
                Write-Host "Action: $($_.Execute) $($_.Arguments)" -ForegroundColor Gray
            }
    }
}


try {
    Push-Location -Path $PSScriptRoot
    & $Main
}
finally {
    Pop-Location
}
